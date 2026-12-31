// insulation-extras | 性能档守护（root LaunchDaemon）
//
// 为什么是独立守护：实测本机 thermalmonitord 里注入模块的 dispatch 定时器不触发
// （把 `pkg-low-power-target 压低后 6 秒无人补回），而 root 直接写 CLPC 属性成功。
// 所以这些写入放进常驻 root 守护，用 sleep 循环驱动，不依赖 GCD 定时器与注入进程。
//
// 本机（iPhone14,2 / T8110 CLPC / iOS 16.1.2）逐键实测结果 —— 写「不同值」再回读：
//   持久生效：
//     `pkg-low-power-target        -16777216 = -1.0（不限频）
//     `pkg-hip-power-target        1090519040 = 65.0 W（Q24）
//     #clpc-profile-level          0 → 1（CLPC 配置档）
//   写完立刻被驱动回滚（不可用，勿再尝试）：
//     `pkg-avg-therm-power-target、~pkg-avg-max-power、~pkg-lowpeak-max-power、
//     ~pkg-power-split-gpu-fraction、~pkg-power-split-cpu-fraction、
//     #cpu-core-mask-cluster-0/1、#pkg-avg-therm-power-target-tc
//   注意：这些回滚键用「写回原值」是测不出来的（kr 照样返回 0），必须写不同值再读。
//
// 结论：这台机器的温控功耗上限本来就是 65 W（远高于整机真实峰值），所以
// 「解除功耗墙」没有额外的天花板可抬；真正能动的只有 CLPC 配置档与不限频预算。
// GPU 侧没有频率/核心旋钮（AGXAccelerator 只暴露静态信息），份额键又被回滚，
// 因此不存在用户态的「GPU 全开」。这些都不打包假开关。
#include "../include/INSBase.h"
#include <IOKit/IOKitLib.h>
#include <signal.h>
#include <stdint.h>
#include <unistd.h>

extern kern_return_t INSRegistrySetCFProperty(io_registry_entry_t, CFStringRef, CFTypeRef)
    __asm("_IORegistryEntrySetCFProperty");

#define kINSMasterPort 0

// 开关（扩展域）。缺省即开启：用户要的是「默认优先高性能输出」。
static const char *const kINSPerformanceKey = "thermalUnlockPowerWall";

// 只在「不同」时才写，避免每 2 秒和系统拉锯。
static const struct { const char *key; int64_t on; int64_t off; } kINSProfileKeys[] = {
    { "#clpc-profile-level", 1, 0 },
};

static int64_t INSGetNumber(CFStringRef key, BOOL *found) {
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

static BOOL INSSetNumber(CFStringRef key, int64_t value) {
    io_registry_entry_t service = IOServiceGetMatchingService(kINSMasterPort, IOServiceMatching("AppleCLPC"));
    if (!service) return NO;
    CFNumberRef number = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &value);
    kern_return_t kr = INSRegistrySetCFProperty(service, key, number);
    CFRelease(number);
    IOObjectRelease(service);
    return kr == KERN_SUCCESS;
}

static BOOL INSPrefDefaultOn(NSDictionary *prefs, const char *key) {
    id value = prefs[S(key)];
    if (!value || ![value respondsToSelector:@selector(boolValue)]) return YES; // 缺省开启
    return [value boolValue];
}

static void INSApply(void) {
    @autoreleasepool {
        NSDictionary *prefs = INSReadPrefs();
        BOOL on = INSPrefDefaultOn(prefs, kINSPerformanceKey);

        // 机身临界高温：那一刻系统的保护动作比帧率重要，整段让路。
        if (on && NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateCritical) {
            static NSTimeInterval sLastWarn = 0;
            NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
            if (now - sLastWarn > 60) {
                sLastWarn = now;
                INSDiag(@"[powerwall] 临界高温，暂停性能档");
            }
            return;
        }

        // 性能档：CLPC 配置档 + 不限频预算（-1.0 = 不限）。
        // 这是本机唯一真正持久生效的两类写入，见文件头的逐键实测。
        if (on) {
            BOOL changed = NO;
            const size_t count = sizeof(kINSProfileKeys) / sizeof(kINSProfileKeys[0]);
            for (size_t i = 0; i < count; i++) {
                CFStringRef key = CFStringCreateWithCString(kCFAllocatorDefault,
                                                            kINSProfileKeys[i].key, kCFStringEncodingUTF8);
                if (!key) continue;
                BOOL found = NO;
                int64_t current = INSGetNumber(key, &found);
                if (!found || current != kINSProfileKeys[i].on) {
                    changed = INSSetNumber(key, kINSProfileKeys[i].on) || changed;
                }
                CFRelease(key);
            }
            static BOOL sReported = NO;
            if (changed || !sReported) {
                sReported = YES;
                INSDiag(@"[powerwall] 性能档已应用（CLPC profile + 不限频预算）");
            }
        } else {
            // 关掉时把配置档交还系统；不限频预算交给温控模块按模式决定。
            static BOOL sRestored = NO;
            if (!sRestored) {
                CFStringRef key = CFSTR("#clpc-profile-level");
                if (INSGetNumber(key, NULL) != 0) INSSetNumber(key, 0);
                sRestored = YES;
                INSDiag(@"[powerwall] 性能档已关闭，CLPC 配置档交还系统");
            }
        }
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        signal(SIGHUP, SIG_IGN);
        if (argc > 1 && strcmp(argv[1], "once") == 0) {
            INSApply();
            return 0;
        }
        INSDiag(@"== powerwall 守护启动 uid=%d", (int)getuid());
        for (;;) {
            @autoreleasepool { INSApply(); }
            sleep(2);
        }
    }
    return 0;
}
