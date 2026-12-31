// insulation-extras | 温控模式守护（root LaunchDaemon，1.3.1）
//
// 1.3.0 起 CPU 模式统一由原包 `thermalPowerMode` 三档驱动，不再有独立的
// 「性能优先」开关：
//   off       → 苹果原生温控，CLPC 配置档交还系统，不写预算；
//   lowPower  → 模拟低电频率，持续维护 `pkg-low-power-target`（Q24 预算）；
//   fullPower → 防止温控降频，CLPC 配置档置 1 + 不限频预算（-16777216）；
//               机身临界高温或电池温度过高时自动让路，降温后自动恢复。
//
// 守护每 2 秒补写一次，并把当前状态写到越狱根内偏好目录的
// com.be-huge.insulation-extras.thermal-status.plist，设置页「查看温控状态」
// 只读这份文件；状态文件与 CLPC 写入都在 root 进程里完成。
//
// 1.3.1 另提供两个维护子命令：
//   cleanup-legacy → 还原 1.3.0 的 powerexperienced 低电满频覆盖、删除旧偏好键
//                    thermalUnlockPowerWall / lpmFullCPU、CLPC 配置档交还系统；
//   lpm-restore    → 卸载时只做 powerexperienced 覆盖还原。
#include "../include/INSBase.h"
#include <IOKit/IOKitLib.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>
#include <spawn.h>
#include <sys/wait.h>

extern char **environ;

extern kern_return_t INSRegistrySetCFProperty(io_registry_entry_t, CFStringRef, CFTypeRef)
    __asm("_IORegistryEntrySetCFProperty");

#define kINSMasterPort 0

#define kINSThermalPrefsDomain "com.be-huge.insulation-prefs"
#define kINSThermalPowerModeKey "thermalPowerMode"
#define kINSLowPowerBudgetKey "thermalLowPowerBudgetQ24"
#define kINSLegacyUnlockKey "thermalUnlockPowerWall"
#define kINSLegacyLPMFullKey "lpmFullCPU"

#define kINSLowPowerDefaultQ24 8388608          // 0.5（Q24）
#define kINSUnrestrictedQ24 (-16777216)         // -1.0：不限
#define kINSBudgetFloorQ24 4194304              // 0.25：再低掉进断崖
#define kINSBudgetCeilingQ24 16777216           // 1.0：再高等于不限
#define kINSBatteryCriticalC 45.0               // 电池温度让路阈值

static const char *const kINSStatusFileName = "com.be-huge.insulation-extras.thermal-status.plist";
static const char *const kINSBackupFileName = "com.be-huge.insulation-extras.lpm-backup.plist";
static const char *const kINSLPMStatusFileName = "com.be-huge.insulation-extras.lpm-status.plist";
// 面板按钮发出请求（notify state 写当前时间戳），由 root 守护按需重启 backboardd。
static const char *const kINSRestartBackboarddNotify = "com.be-huge.insulation-extras.restart-backboardd";

static const char *const kINSLPMFiles[] = {
    "/private/var/root/Library/Preferences/com.apple.powerexperienced.test.devicecontext.plist",
    "/private/var/root/Library/Preferences/com.apple.powerexperienced.testdevicecontext.plist",
};

static int64_t INSCLPCGet(CFStringRef key, BOOL *found) {
    if (found) *found = NO;
    io_registry_entry_t service = IOServiceGetMatchingService(kINSMasterPort, IOServiceMatching("AppleCLPC"));
    if (!service) return 0;
    CFTypeRef value = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    IOObjectRelease(service);
    if (!value) return 0;
    int64_t raw = 0;
    BOOL ok = NO;
    if (CFGetTypeID(value) == CFNumberGetTypeID())
        ok = CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &raw);
    CFRelease(value);
    if (found) *found = ok;
    return ok ? raw : 0;
}

static BOOL INSCLPCSet(CFStringRef key, int64_t value) {
    io_registry_entry_t service = IOServiceGetMatchingService(kINSMasterPort, IOServiceMatching("AppleCLPC"));
    if (!service) return NO;
    CFNumberRef number = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &value);
    kern_return_t kr = INSRegistrySetCFProperty(service, key, number);
    CFRelease(number);
    IOObjectRelease(service);
    return kr == KERN_SUCCESS;
}

static void INSRestoreProfile(void) {
    CFStringRef key = CFSTR("#clpc-profile-level");
    if (INSCLPCGet(key, NULL) != 0) INSCLPCSet(key, 0);
}

// 原包偏好域：cfprefsd、越狱根镜像与真实根依次回退（真实根会被 Dopamine var 清理删掉）。
static NSString *INSThermalMode(void) {
    CFPropertyListRef cached = CFPreferencesCopyValue(CFSTR(kINSThermalPowerModeKey),
                                                      CFSTR(kINSThermalPrefsDomain),
                                                      kCFPreferencesCurrentUser,
                                                      kCFPreferencesAnyHost);
    NSString *result = nil;
    if (cached) {
        if (CFGetTypeID(cached) == CFStringGetTypeID()) result = [(__bridge NSString *)cached copy];
        CFRelease(cached);
        if (result) return result;
    }
    NSString *mirror = INSMirrorPrefsPath(S(kINSThermalPrefsDomain));
    for (NSString *path in @[mirror ?: @"",
                             INSJailbreakPath(@"/var/mobile/Library/Preferences/com.be-huge.insulation-prefs.plist") ?: @"",
                             @"/var/mobile/Library/Preferences/com.be-huge.insulation-prefs.plist"]) {
        if (!path.length) continue;
        id stored = [NSDictionary dictionaryWithContentsOfFile:path][S(kINSThermalPowerModeKey)];
        if ([stored isKindOfClass:[NSString class]]) return [stored copy];
    }
    return nil;
}

static int64_t INSLowPowerBudget(void) {
    NSDictionary *prefs = INSReadPrefs();
    id raw = prefs[S(kINSLowPowerBudgetKey)];
    if (![raw respondsToSelector:@selector(longLongValue)]) return kINSLowPowerDefaultQ24;
    int64_t value = [raw longLongValue];
    if (value < kINSBudgetFloorQ24) value = kINSBudgetFloorQ24;
    if (value > kINSBudgetCeilingQ24) value = kINSBudgetCeilingQ24;
    return value;
}

static double INSBatteryCelsius(void) {
    io_registry_entry_t service = IOServiceGetMatchingService(kINSMasterPort, IOServiceMatching("AppleSmartBattery"));
    if (!service) return -1.0;
    CFTypeRef value = IORegistryEntryCreateCFProperty(service, CFSTR("Temperature"), kCFAllocatorDefault, 0);
    IOObjectRelease(service);
    if (!value) return -1.0;
    double raw = 0;
    BOOL ok = NO;
    if (CFGetTypeID(value) == CFNumberGetTypeID())
        ok = CFNumberGetValue((CFNumberRef)value, kCFNumberDoubleType, &raw);
    CFRelease(value);
    if (!ok || raw <= 0) return -1.0;
    // AppleSmartBattery 的 Temperature 是 0.01°C 整数（真机 3600 → 36.0°C）。
    // 旧版按 /10 算成 360°C，触发电池过烫让路，fullPower 永远不生效。
    double celsius = raw / 100.0;
    // 超出合理电池温区的读数当作未知，避免再被错误单位/异常值锁死在让路状态。
    if (celsius < -20.0 || celsius > 120.0) return -1.0;
    return celsius;
}

static int64_t INSNotifyState(const char *name) {
    int token = 0;
    if (notify_register_check(name, &token) != NOTIFY_STATUS_OK) return 0;
    uint64_t state = 0;
    int status = notify_get_state(token, &state);
    notify_cancel(token);
    return status == NOTIFY_STATUS_OK ? (int64_t)state : 0;
}

static NSString *INSStatusFilePath(void) {
    NSString *logical = [@"/var/mobile/Library/Preferences" stringByAppendingPathComponent:S(kINSStatusFileName)];
    NSString *resolved = INSJailbreakPath(logical);
    if (resolved.length) return resolved;
    if ([[NSFileManager defaultManager] fileExistsAtPath:[@"/var/jb" stringByAppendingPathComponent:logical]])
        return [@"/var/jb" stringByAppendingPathComponent:logical];
    return logical;
}

static void INSWriteStatus(NSDictionary *status) {
    // 每 2 秒无条件原子写文件纯属浪费：内容（除 updatedAt/电池温度）没变
    // 且距上次写不到 30 秒就跳过，面板看到的新鲜度仍在 30 秒内。
    static NSDictionary *lastWritten = nil;
    static NSTimeInterval lastWriteAt = 0;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (lastWritten && now - lastWriteAt < 30) {
        BOOL same = YES;
        for (NSString *key in @[S("mode"), S("action"), S("yielding"),
                                S("budgetQ24"), S("budgetFound")]) {
            if (![status[key] isEqual:lastWritten[key]]) { same = NO; break; }
        }
        if (same) return;
    }
    lastWritten = [status copy];
    lastWriteAt = now;
    NSString *path = INSStatusFilePath();
    [status writeToFile:path atomically:YES];
    chmod(path.fileSystemRepresentation, 0644);
    if (geteuid() == 0) chown(path.fileSystemRepresentation, 501, 501);
}

static void INSApplyThermal(void) {
    @autoreleasepool {
        NSString *mode = INSThermalMode();
        NSString *normalized = mode.lowercaseString ?: @"off";
        BOOL isLow = [normalized containsString:@"low"];
        BOOL isFull = [normalized containsString:@"full"];
        // 状态文件统一写规范驼峰值，面板直接按它显示；否则 lowercase 后的
        // "fullpower" 与面板比较的 "fullPower" 不匹配，会误显示成原生温控。
        NSString *canonicalMode = isLow ? @"lowPower" : (isFull ? @"fullPower" : @"off");
        NSInteger thermalState = [NSProcessInfo processInfo].thermalState;
        double battery = INSBatteryCelsius();
        int64_t pressure = INSNotifyState("com.apple.system.thermalpressurelevel");
        if (!pressure) pressure = INSNotifyState("com.apple.system.thermalpressure");
        CFStringRef budgetKey = CFSTR("`pkg-low-power-target");
        BOOL budgetFound = NO;
        int64_t currentBudget = INSCLPCGet(budgetKey, &budgetFound);
        int64_t wantedBudget = currentBudget;
        NSString *action = @"native";
        BOOL yielding = NO;
        BOOL wroteThisRound = NO;

        if (isLow) {
            action = @"lowPower-budget";
            wantedBudget = INSLowPowerBudget();
            INSRestoreProfile();
        } else if (isFull) {
            // 临界高温、电池过烫或系统热压力高时让路；降温后下一轮自动恢复。
            if (thermalState >= NSProcessInfoThermalStateCritical
                || (battery > 0 && battery >= kINSBatteryCriticalC)
                || pressure >= 2) {
                action = @"yield-critical";
                yielding = YES;
                INSRestoreProfile();
                static NSTimeInterval sLastWarn = 0;
                NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
                if (now - sLastWarn > 60) {
                    sLastWarn = now;
                    INSDiag(@"[thermal] 临界高温让路 thermalState=%ld battery=%.1fC pressure=%lld",
                            (long)thermalState, battery, (long long)pressure);
                }
            } else {
                action = @"fullPower-unrestricted";
                wantedBudget = kINSUnrestrictedQ24;
                if (INSCLPCGet(CFSTR("#clpc-profile-level"), NULL) != 1)
                    wroteThisRound = INSCLPCSet(CFSTR("#clpc-profile-level"), 1) || wroteThisRound;
            }
        } else {
            INSRestoreProfile();
        }

        if (!yielding && !isLow && !isFull) {
            // 原生温控不主动写预算，仅交还配置档。
        } else if (!budgetFound || currentBudget != wantedBudget) {
            wroteThisRound = INSCLPCSet(budgetKey, wantedBudget) || wroteThisRound;
            INSDiag(@"[thermal] mode=%@ 预算补写 %lld -> %lld (%.3f) thermalState=%ld battery=%.1fC pressure=%lld",
                    mode ?: @"off", (long long)currentBudget, (long long)wantedBudget,
                    wantedBudget / 16777216.0, (long)thermalState, battery, (long long)pressure);
        }

        NSDictionary *status = @{
            S("mode"): canonicalMode,
            S("action"): action,
            S("yielding"): @(yielding),
            S("thermalState"): @(thermalState),
            S("batteryCelsius"): @(battery),
            S("thermalPressure"): @(pressure),
            S("budgetQ24"): @(wantedBudget),
            S("budgetFound"): @(budgetFound),
            S("wroteThisRound"): @(wroteThisRound),
            S("updatedAt"): [NSDate date],
        };
        INSWriteStatus(status);
    }
}

// 还原 1.3.0 对 powerexperienced 的覆盖：优先按备份恢复，没有备份则删除覆盖文件。
static void INSLPMRestore(void) {
    @autoreleasepool {
        NSString *backupPath = INSJailbreakPath(
            [@"/var/mobile/Library/Preferences" stringByAppendingPathComponent:S(kINSBackupFileName)]);
        NSDictionary *backup = backupPath.length
            ? [NSDictionary dictionaryWithContentsOfFile:backupPath] : nil;
        NSFileManager *manager = [NSFileManager defaultManager];
        for (size_t i = 0; i < sizeof(kINSLPMFiles) / sizeof(kINSLPMFiles[0]); i++) {
            NSString *path = S(kINSLPMFiles[i]);
            NSDictionary *entry = [backup[path] isKindOfClass:[NSDictionary class]] ? backup[path] : nil;
            BOOL existed = entry ? [entry[S("existed")] boolValue] : NO;
            id contents = entry[S("contents")];
            if (existed && contents) {
                NSData *data = [contents isKindOfClass:[NSData class]] ? contents
                    : [NSPropertyListSerialization dataWithPropertyList:contents
                                                                 format:NSPropertyListXMLFormat_v1_0
                                                                options:0 error:NULL];
                [data writeToFile:path options:0 error:NULL];
            } else {
                [manager removeItemAtPath:path error:NULL];
            }
        }
        if (backupPath.length) [manager removeItemAtPath:backupPath error:NULL];
        NSString *lpmStatus = INSJailbreakPath(
            [@"/var/mobile/Library/Preferences" stringByAppendingPathComponent:S(kINSLPMStatusFileName)]);
        if (lpmStatus.length) [manager removeItemAtPath:lpmStatus error:NULL];
        INSDiag(@"[lpm] 还原完成");
    }
}

static void INSCleanupLegacy(void) {
    @autoreleasepool {
        INSLPMRestore();
        NSMutableDictionary *prefs = [INSReadPrefs() mutableCopy];
        if (!prefs) prefs = [NSMutableDictionary dictionary];
        BOOL changed = NO;
        if (prefs[S(kINSLegacyUnlockKey)]) { [prefs removeObjectForKey:S(kINSLegacyUnlockKey)]; changed = YES; }
        if (prefs[S(kINSLegacyLPMFullKey)]) { [prefs removeObjectForKey:S(kINSLegacyLPMFullKey)]; changed = YES; }
        if (changed) INSWritePrefs(prefs);
        INSRestoreProfile();
        INSDiag(@"[thermal] 已清理旧偏好键 thermalUnlockPowerWall/lpmFullCPU");
        INSDiag(@"[thermal] CLPC 配置档交还系统");
    }
}

static BOOL INSSpawnCommand(const char *path, char *const args[]) {
    pid_t pid = 0;
    if (posix_spawn(&pid, path, NULL, NULL, args, environ) != 0) return NO;
    int status = 0;
    if (waitpid(pid, &status, 0) != pid) return NO;
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

static void INSRestartBackboardd(void) {
    INSDiag(@"[thermal] 应用请求重启 backboardd（会触发一次注销）");
    char *const kickstart[] = {
        (char *)"/bin/launchctl", (char *)"kickstart", (char *)"-k",
        (char *)"system/com.apple.backboardd", NULL
    };
    char *const killall[] = {
        (char *)"/usr/bin/killall", (char *)"-9", (char *)"backboardd", NULL
    };
    BOOL ok = INSSpawnCommand("/bin/launchctl", kickstart)
           || INSSpawnCommand("/usr/bin/killall", killall);
    INSDiag(@"[thermal] backboardd 重启命令%@", ok ? @"成功" : @"失败");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        signal(SIGHUP, SIG_IGN);
        if (argc > 1) {
            if (strcmp(argv[1], "cleanup-legacy") == 0) {
                INSCleanupLegacy();
                return 0;
            }
            if (strcmp(argv[1], "lpm-restore") == 0) {
                INSLPMRestore();
                return 0;
            }
            if (strcmp(argv[1], "restart-backboardd") == 0) {
                INSRestartBackboardd();
                return 0;
            }
            if (strcmp(argv[1], "once") == 0) {
                INSApplyThermal();
                return 0;
            }
        }
        INSDiag(@"== thermal 守护启动 uid=%d 模式=%@", (int)getuid(), INSThermalMode() ?: @"off");
        // notify state 跨进程重启保留：启动时先把已有 state 记为已处理，
        // 否则安装时 postinst bootout/bootstrap 重启守护，会把 120 秒内
        // 面板发过的旧请求重放一遍，安装中途注销导致 dpkg 被中断。
        uint64_t lastRestartRequest = (uint64_t)INSNotifyState(kINSRestartBackboarddNotify);
        for (;;) {
            @autoreleasepool { INSApplyThermal(); }
            uint64_t request = (uint64_t)INSNotifyState(kINSRestartBackboarddNotify);
            uint64_t now = (uint64_t)[NSDate date].timeIntervalSince1970;
            // 只接受近 120 秒内的新请求，避免守护重启后误读旧 state 又注销一次。
            if (request > 0 && request > lastRestartRequest && now >= request && now - request <= 120) {
                lastRestartRequest = request;
                // 先清 state 再执行，守护若在重启中被拉起也不会重放。
                int clearToken = 0;
                if (notify_register_check(kINSRestartBackboarddNotify, &clearToken) == NOTIFY_STATUS_OK) {
                    notify_set_state(clearToken, 0);
                    notify_cancel(clearToken);
                }
                INSRestartBackboardd();
            }
            sleep(2);
        }
    }
    return 0;
}
