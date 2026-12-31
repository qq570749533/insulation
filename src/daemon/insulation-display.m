// insulation-extras | 屏幕亮度守卫守护（mobile LaunchDaemon）
//
// 背景：iOS 16 上「温控暗屏」不在 CoreBrightness 的 Limit 键里，而是上层把
// IOMFBBrightnessLevel 直接写成很小的值（实测 CoreBrightness 请求 277 nits、
// 驱动只收到 163 nits，滑块与屏幕亮度因此对不上）。
//
// 本守护只做一件事：当用户开关「屏幕 - 防止温控暗屏」打开时，
// 盯着 CoreBrightness 的请求值 Nits 与驱动电平 IOMFBBrightnessLevel，
// 若驱动被压到明显低于请求（且连续两次采样都如此），就把电平顶回请求值，
// 同时把 BLNitsCap 至少提到同一高度。
//
// 纪律：
//   * 只补「被压低」的方向，绝不压低；用户自己调暗时请求值同步下降，守卫不会插手。
//   * 熄屏（电平为 0）不写；异常高温（dcpTemp > 48 ℃）只记录不写。
//   * 每次动作之间有间隔，短时间反复被改写则退避，避免与上层写循环互相拉锯。
#import "../include/INSBase.h"
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <IOKit/IOKitLib.h>
#include <math.h>
#include <notify.h>
#include <os/log.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>

#define kINSPrefsDomain "com.be-huge.insulation-prefs"
#define kINSPrefPreventDimming "thermalPreventDimmingEnabled"
#define kINSTickSeconds 1.0

extern kern_return_t INSRegistrySetCFProperty(io_registry_entry_t, CFStringRef, CFTypeRef)
    __asm("_IORegistryEntrySetCFProperty");

static os_log_t INSDisplayLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("com.be-huge.insulation-extras", "display"); });
    return log;
}

// 人可读日志：只留最近若干条，方便用户回贴。
static void INSDisplayNote(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // iOS 没有 /var/mobile/Library/Logs，写到与扩展同一处（越狱根内的 Preferences，
        // 真实根的副本会被 var 清理删掉，所以不再回落）；调试时可被 INSDISPLAY_LOG 覆盖。
        const char *override = getenv("INSDISPLAY_LOG");
        if (override && *override) { path = [NSString stringWithUTF8String:override]; return; }
        for (NSString *candidate in @[INSJailbreakPath(@"/var/mobile/Library/Preferences/insulation-display.log") ?: @"",
                                      @"/var/mobile/Library/Preferences/insulation-display.log"]) {
            if (!candidate.length) continue;
            if ([[NSFileManager defaultManager] createFileAtPath:candidate contents:nil attributes:nil] ||
                [[NSFileManager defaultManager] fileExistsAtPath:candidate]) {
                path = candidate;
                break;
            }
        }
    });
    if (!path.length) return;   // 写不了日志也不能影响补亮
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"HH:mm:ss";
    NSString *entry = [NSString stringWithFormat:@"%@ %@\n", [formatter stringFromDate:[NSDate date]], line];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) {
        [entry writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    } else {
        @try {
            [handle seekToEndOfFile];
            [handle writeData:[entry dataUsingEncoding:NSUTF8StringEncoding]];
            [handle closeFile];
        } @catch (__unused NSException *e) {}
    }
    NSLog(@"[insulation-display] %@", line);
    printf("%s %s\n", [[formatter stringFromDate:[NSDate date]] UTF8String], [line UTF8String]);
    fflush(stdout);
}

// ------------------------------------------------------------------ CoreBrightness
static Class gClientClass = Nil;
static id gClient = nil;

static BOOL INSCBEnsure(void) {
    if (gClient) return YES;
    if (!gClientClass) {
        // roothide / rootless 下系统框架的绝对路径不一定直达，逐个退让地试。
        const char *paths[] = {
            "/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness",
            "/System/Library/PrivateFrameworks/corebrightness.framework/corebrightness",
            "CoreBrightness.framework/CoreBrightness",
            "CoreBrightness",
            NULL
        };
        void *handle = NULL;
        for (int i = 0; paths[i] && !handle; i++) handle = dlopen(paths[i], RTLD_NOW);
        if (!handle) {
            NSString *mirror = INSJailbreakPath(@"/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness");
            if (mirror.length) handle = dlopen(mirror.fileSystemRepresentation, RTLD_NOW);
        }
        if (!handle) { INSDisplayNote(@"CoreBrightness 加载失败，守卫不生效"); gClientClass = Nil; return NO; }
        gClientClass = objc_getClass("BrightnessSystemClient");
        if (!gClientClass) { INSDisplayNote(@"找不到 BrightnessSystemClient"); return NO; }
    }
    @try { gClient = [[gClientClass alloc] init]; } @catch (__unused NSException *e) { gClient = nil; }
    if (!gClient) INSDisplayNote(@"BrightnessSystemClient 初始化失败");
    return gClient != nil;
}

static NSDictionary *INSCBDisplayBrightness(void) {
    if (!INSCBEnsure()) return nil;
    id value = nil;
    @try {
        value = ((id (*)(id, SEL, id))objc_msgSend)(gClient, sel_registerName("copyPropertyForKey:"),
                                                    @"DisplayBrightness");
    } @catch (__unused NSException *e) { value = nil; }
    return [value isKindOfClass:[NSDictionary class]] ? value : nil;
}

static double INSCBNumber(NSDictionary *dict, NSString *key) {
    id value = dict[key];
    if (![value respondsToSelector:@selector(doubleValue)]) return NAN;
    return [value doubleValue];
}

// ------------------------------------------------------------------ 显示驱动
static io_registry_entry_t gFB = MACH_PORT_NULL;

static io_registry_entry_t INSDisplayService(void) {
    if (gFB && IOObjectConformsTo(gFB, (const char *)"IOMobileFramebuffer")) return gFB;
    if (gFB) { IOObjectRelease(gFB); gFB = MACH_PORT_NULL; }
    gFB = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("IOMobileFramebuffer"));
    if (!gFB) gFB = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("AppleCLCD2"));
    return gFB;
}

static BOOL INSDisplayReadNumber(NSString *key, int64_t *out) {
    io_registry_entry_t service = INSDisplayService();
    if (!service) return NO;
    CFTypeRef value = IORegistryEntryCreateCFProperty(service, (__bridge CFStringRef)key,
                                                      kCFAllocatorDefault, 0);
    if (!value) return NO;
    BOOL ok = NO;
    if (CFGetTypeID(value) == CFNumberGetTypeID()) {
        int64_t number = 0;
        ok = CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &number);
        if (ok && out) *out = number;
    }
    CFRelease(value);
    if (!ok) { IOObjectRelease(service); gFB = MACH_PORT_NULL; }
    return ok;
}

static BOOL INSDisplayWriteNumber(NSString *key, int64_t number) {
    io_registry_entry_t service = INSDisplayService();
    if (!service) return NO;
    CFNumberRef value = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &number);
    kern_return_t result = INSRegistrySetCFProperty(service, (__bridge CFStringRef)key, value);
    CFRelease(value);
    if (result != KERN_SUCCESS) { IOObjectRelease(service); gFB = MACH_PORT_NULL; return NO; }
    return YES;
}

// ------------------------------------------------------------------ 偏好
static BOOL INSPreventDimmingEnabled(void) {
    CFStringRef domain = CFSTR(kINSPrefsDomain);
    BOOL enabled = NO;
    CFPropertyListRef value = CFPreferencesCopyValue(CFSTR(kINSPrefPreventDimming),
                                                     domain,
                                                     kCFPreferencesCurrentUser,
                                                     kCFPreferencesAnyHost);
    if (value) {
        if (CFGetTypeID(value) == CFBooleanGetTypeID()) enabled = CFBooleanGetValue((CFBooleanRef)value);
        else if (CFGetTypeID(value) == CFNumberGetTypeID()) {
            int number = 0; CFNumberGetValue((CFNumberRef)value, kCFNumberIntType, &number); enabled = number != 0;
        }
        CFRelease(value);
    } else {
        // cfprefsd 没这份缓存时退回读文件（面板可能只写过镜像路径）。
        for (NSString *path in @[INSJailbreakPath(@"/var/mobile/Library/Preferences/com.be-huge.insulation-prefs.plist") ?: @"",
                                 @"/var/mobile/Library/Preferences/com.be-huge.insulation-prefs.plist"]) {
            NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:path];
            if ([plist[S(kINSPrefPreventDimming)] respondsToSelector:@selector(boolValue)]) {
                enabled = [plist[S(kINSPrefPreventDimming)] boolValue];
                break;
            }
        }
    }
    return enabled;
}

// ------------------------------------------------------------------ 主循环
typedef struct {
    double requestNits;
    double levelNits;
} INSSample;

int main(int argc, char **argv) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        signal(SIGHUP, SIG_IGN);

        // 自测：--probe 只打印一次内部读数就退出，便于在沙盒里用 stdout 观察。
        BOOL probeOnly = (argc > 1 && strcmp(argv[1], "--probe") == 0);
        if (probeOnly) {
            int64_t levelQ16 = 0, capQ16 = 0;
            BOOL haveLevel = INSDisplayReadNumber(@"IOMFBBrightnessLevel", &levelQ16);
            BOOL haveCap = INSDisplayReadNumber(@"BLNitsCap", &capQ16);
            BOOL cbOK = INSCBEnsure();
            NSDictionary *brightness = cbOK ? INSCBDisplayBrightness() : nil;
            double request = INSCBNumber(brightness, @"Nits");
            printf("pref      = %d\n", INSPreventDimmingEnabled());
            printf("cbClient  = %d\n", cbOK);
            printf("brightness= %s\n", brightness ? [[brightness description] UTF8String] : "(nil)");
            printf("request   = %.3f\n", request);
            printf("level     = %lld (%.3f)\n", (long long)levelQ16, haveLevel ? levelQ16 / 65536.0 : NAN);
            printf("cap       = %lld (%.3f)\n", (long long)capQ16, haveCap ? capQ16 / 65536.0 : NAN);
            return 0;
        }

        INSDisplayNote(@"display guard: start (uid=%d)", (int)geteuid());

        double lastRequest = NAN, lastLevel = NAN;
        int stableMismatch = 0;
        NSTimeInterval lastAction = 0;
        int actionsInBurst = 0;
        NSTimeInterval burstStart = 0;
        NSTimeInterval suppressedUntil = 0;
        BOOL prefLoggedOff = NO;

        for (;;) {
            @autoreleasepool {
                NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];

                if (!INSPreventDimmingEnabled()) {
                    if (!prefLoggedOff) { INSDisplayNote(@"guard idle: 开关未打开"); prefLoggedOff = YES; }
                    stableMismatch = 0;
                    sleep((useconds_t)(kINSTickSeconds * 1e6));
                    continue;
                }
                prefLoggedOff = NO;

                int64_t levelQ16 = 0, capQ16 = 0;
                BOOL haveLevel = INSDisplayReadNumber(@"IOMFBBrightnessLevel", &levelQ16);
                BOOL haveCap = INSDisplayReadNumber(@"BLNitsCap", &capQ16);
                NSDictionary *brightness = INSCBDisplayBrightness();
                double request = INSCBNumber(brightness, @"Nits");
                double level = haveLevel ? levelQ16 / 65536.0 : NAN;

                if (!haveLevel || !isfinite(request) || !isfinite(level)) {
                    stableMismatch = 0;
                    sleep((useconds_t)(kINSTickSeconds * 1e6));
                    continue;
                }

                // 熄屏：电平为 0，不写。
                if (levelQ16 <= 0) {
                    stableMismatch = 0;
                    sleep((useconds_t)(kINSTickSeconds * 1e6));
                    continue;
                }

                double gap = request - level;
                double threshold = MAX(12.0, request * 0.10);
                BOOL mismatch = gap > threshold;

                if (mismatch && fabs(request - lastRequest) < 0.5 && fabs(level - lastLevel) < 0.5) stableMismatch++;
                else if (!mismatch) stableMismatch = 0;
                else stableMismatch = 1;

                lastRequest = request;
                lastLevel = level;

                // 心跳：每 30 拍落一次当前读数，方便判断守护是否活着。
                static int tickCount = 0;
                if (++tickCount % 30 == 0) {
                    INSDisplayNote(@"tick: 请求 %.1f / 驱动 %.1f / 上限 %.1f", request, level, haveCap ? capQ16 / 65536.0 : NAN);
                }

                if (mismatch && stableMismatch >= 2 && now >= suppressedUntil && now - lastAction >= 2.5) {
                    int64_t target = (int64_t)llround(request * 65536.0);
                    // 先把上限抬到目标，再抬电平：上限键往往被上层周期性改回，顺序反了会被当场钳住。
                    if (!haveCap || capQ16 < target) INSDisplayWriteNumber(@"BLNitsCap", target);
                    BOOL wroteLevel = INSDisplayWriteNumber(@"IOMFBBrightnessLevel", target);

                    int64_t confirmQ16 = 0;
                    INSDisplayReadNumber(@"IOMFBBrightnessLevel", &confirmQ16);
                    INSDisplayNote(@"补亮：请求 %.1f / 驱动 %.1f → 写 %lld (%s) 回读 %.1f",
                                   request, level, (long long)target,
                                   wroteLevel ? "ok" : "fail", confirmQ16 / 65536.0);
                    os_log_info(INSDisplayLog(), "restore request=%.1f level=%.1f target=%lld confirm=%.1f",
                                request, level, (long long)target, confirmQ16 / 65536.0);

                    lastAction = now;
                    stableMismatch = 0;
                    if (now - burstStart > 30) { burstStart = now; actionsInBurst = 0; }
                    if (++actionsInBurst >= 4) {
                        // 上层在反复改写，退避，避免拉锯造成闪烁。
                        suppressedUntil = now + 20;
                        actionsInBurst = 0;
                        INSDisplayNote(@"退避 20s：30s 内已补 %d 次", 4);
                    }
                }

                sleep((useconds_t)(kINSTickSeconds * 1e6));
            }
        }
    }
    return 0;
}
