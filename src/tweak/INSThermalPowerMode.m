// insulation-extras | CPU 模式（低功耗 / 满性能）真正落地到 CLPC
//
// 现场结论（iPhone 14,2 / iOS 16.1.2 / roothide，2026-11-07 实测）：
//   · 厂商 insulation.dylib 注入 thermalmonitord，能读到偏好 thermalPowerMode=lowPower，
//     但它调用的 setCPULevel: / setCPULowPowerTarget: / setMaxCPUPowerTarget:… 全部空转
//     （MitigationController 各功率 getter 恒为 0，setCPULevel 立刻被系统改回 2）。
//   · 真正生效的是 AppleCLPC 的 IORegistry 属性 `` `pkg-low-power-target ``。
//     该写入需要 root：以 mobile 身份写返回 kIOReturnNotPermitted(0xE00002C1)。
//     thermalmonitord 以 root 运行，且本 dylib 就注入在它里面 —— 所以在这里写。
//
// 单位是 **Q24 定点（每 1.0 = 16777216）**，不是早期注释里写的 Q16.16 瓦：
//   · 证据一：不限态是 -16777216，正好等于 -2^24 = -1.0。
//   · 证据二：开源参考 CPUthermal 用 2.5 W，按 Q24 应为 41943040；实测写 26214400(1.56)
//     以上就已经完全不限频，与「2.5 W 对这颗芯片等于放开」吻合。
//   · 因此旧值 655360 只有 0.039 —— 一个把 CPU 钉在最低档的极小预算，
//     用户看到的「低功耗模式 599 MHz、卡」就是它造成的。
//
// 2026-11-07 标定（重要：必须在 thermalmonitord 自己下发时测）。
//   手工拿 diag/ClpcSet 直接写这个属性，跟 tmd 走完一轮重算后的结果完全不同：
//   手工写 0.375 能测出「单核满速」，tmd 自己写同一档却会压到 1.5 GHz 上下。
//   所以判据一律取自「改偏好 → tmd 自己下发 → 测 diag/LoadBench3」：
//   LoadBench3 1 线程 ≈ 单核频率（满速 242 Mops/s = 3234 MHz，1 Mops/s ≈ 13.4 MHz），
//   测前机身要先静置降温，否则数据被热饱和污染（同一档位能差一倍）。
//
//   预算(Q24)      折算     2 线程/核        6 线程总量    说明
//   655360         0.039    20-50            194-306      旧默认：用户投诉的「599、太卡」
//   6291456        0.375    114-218          194-402      单核满速，双核时快时慢
//   8388608        0.5      123-176          321-347      ← 本版默认
//   12582912       0.75     38-116           254-421      与 0.5 无实质差别（控制环抖动）
//   16777216       1.0      243（单核）      404-406
//   41943040       2.5      243              857-859      等于完全不限（参考实现用的就是 2.5）
//   -16777216      不限     242              828-955      满性能
//
// 结论 1：0.25 ~ 0.375 以下是断崖，落到那一侧单核就掉到 500-900 MHz —— 就是「599」的来源。
// 结论 2：2.5 及以上等于没限，所以「低功耗」必须在 0.5 ~ 1.5 这条窄带里取值。
// 结论 3：这条窄带里 CLPC 是 bang-bang 控制，2 核场景抖幅可达两倍（114 vs 218），
//         6 核被压到不限时的 40-50%。想「一点都不掉」只能写 2.5，那就是没限频。
// CLPC 没有频率下限键（`cpu-core-mask-cluster-* 写入被驱动丢弃、回读不变；全量属性名里
// 也没有频率/电压档控制），「最低频率」只能靠预算标定来保证。
//
// 开关在面板里改动时通过 Darwin 通知 com.be-huge.insulation-extras/settingsChanged 立即生效，
// 另有 2 秒轮询兜底（面板写文件、cfprefsd 缓存不一致等）。
// 预算可用偏好 thermalLowPowerBudgetQ24（整数，Q24）覆盖，便于不重新打包做微调。

#import "INSBase.h"
#include <IOKit/IOKitLib.h>

#define kINSThermalPrefsDomain "com.be-huge.insulation-prefs"
#define kINSThermalPowerModeKey "thermalPowerMode"
// 扩展项自己的偏好域：面板里的扩展行都写这里。
#define kINSExtrasPrefsDomain "com.be-huge.insulation-extras"
#define kINSLowPowerBudgetKey "thermalLowPowerBudgetQ24"

// Q24 定点：{低功耗预算, 不限}。见文件头的标定表：0.25~0.375 以下是断崖，
// 2.5 以上等于完全不限，所以取 0.5 —— 断崖右侧、离「等于没限」也还有距离。
#define kINSLowPowerTargetQ24  8388608         // 0.5（Q24）
#define kINSUnrestrictedTargetQ24 (-16777216)  // -1.0：不限
// 允许覆盖的范围：再低会掉进断崖（单核 500-900 MHz），再高等于不限频。
#define kINSBudgetFloorQ24 4194304             // 0.25：再低就掉进断崖，写进来也夹到这儿
#define kINSBudgetCeilingQ24 16777216          // 1.0

#define kINSPollSeconds 2.0

// SDK 把这个写入口标记为 iOS 不可用（kIOMasterPortDefault 同理），
// 用汇编别名声明绕开标记，符号与内核 ABI 一字节不差（与 INSDimGuard.m 同一做法）。
extern kern_return_t INSRegistrySetCFProperty(io_registry_entry_t entry, CFStringRef key, CFTypeRef value)
    __asm("_IORegistryEntrySetCFProperty");

#define kINSMasterPort 0

static const char *gINSLastPowerMode = NULL;
static bool gINSLastLowPower = false;

static NSString *INSThermalStringPreference(const char *key) {
    CFStringRef cfKey = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
    CFPropertyListRef value = cfKey ? CFPreferencesCopyValue(cfKey, CFSTR(kINSThermalPrefsDomain),
                                                             kCFPreferencesCurrentUser,
                                                             kCFPreferencesAnyHost) : NULL;
    if (cfKey) CFRelease(cfKey);
    NSString *result = nil;
    if (value) {
        if (CFGetTypeID(value) == CFStringGetTypeID()) result = [(__bridge NSString *)value copy];
        CFRelease(value);
    }
    if (!result) {
        // cfprefsd 里没有就退回读文件（面板直接写 plist 时 cfprefsd 缓存可能滞后）。
        // 越狱根内的镜像是第一顺位：Dopamine 的 var 清理会把真实根那份删掉，
        // 只认真实根会表现为「设置没了、模式回到原生温控」。
        NSString *mirror = INSMirrorPrefsPath(S(kINSThermalPrefsDomain));
        for (NSString *path in @[mirror ?: @"",
                                 INSJailbreakPath(@"/var/mobile/Library/Preferences/com.be-huge.insulation-prefs.plist") ?: @"",
                                 @"/var/mobile/Library/Preferences/com.be-huge.insulation-prefs.plist"]) {
            if (path.length == 0) continue;
            NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:path];
            id stored = plist[S(key)];
            if ([stored isKindOfClass:[NSString class]]) { result = [stored copy]; break; }
        }
    }
    return result;
}

// 偏好里的 Q24 预算覆盖值；没有就返回 0。
static int INSBudgetPreference(void) {
    for (NSString *domain in @[@kINSExtrasPrefsDomain, @kINSThermalPrefsDomain]) {
        int out = 0;
        CFPropertyListRef value = CFPreferencesCopyValue(CFSTR(kINSLowPowerBudgetKey),
                                                        (__bridge CFStringRef)domain,
                                                        kCFPreferencesCurrentUser,
                                                        kCFPreferencesAnyHost);
        if (value) {
            if (CFGetTypeID(value) == CFNumberGetTypeID()) {
                long long raw = 0;
                CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &raw);
                out = (int)raw;
            }
            CFRelease(value);
        } else {
            // 同上：cfprefsd 里的缓存会被真实根清理带走，镜像也有这个键就认镜像。
            // 注意 INSMirrorPrefValue 在没有这个键时返回 nil，**绝不能** CFRetain(nil)：
            // CFRetain 不接受 NULL，会直接 __builtin_trap（SIGTRAP/brk）——0.1.77 就是
            // 这样在每一个注入进程里带着整个 App 一起闪退（CFRetain.cold.1 → SIGTRAP）。
            id mirror = INSMirrorPrefValue(domain, S(kINSLowPowerBudgetKey));
            if ([mirror respondsToSelector:@selector(intValue)]) out = [mirror intValue];
        }
        if (out != 0) {
            if (out < kINSBudgetFloorQ24) out = kINSBudgetFloorQ24;
            if (out > kINSBudgetCeilingQ24) out = kINSBudgetCeilingQ24;
            return out;
        }
    }
    return 0;
}

static int INSCurrentLowPowerTarget(void) {
    int override = INSBudgetPreference();
    return override ? override : kINSLowPowerTargetQ24;
}

static BOOL INSApplyLowPowerTarget(int targetQ24) {
    io_registry_entry_t service = IOServiceGetMatchingService(kINSMasterPort, IOServiceMatching("AppleCLPC"));
    if (!service) return NO;
    int64_t raw = targetQ24;
    CFNumberRef value = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &raw);
    kern_return_t kr = INSRegistrySetCFProperty(service, CFSTR("`pkg-low-power-target"), value);
    CFRelease(value);
    IOObjectRelease(service);
    if (kr != KERN_SUCCESS) {
        INSDiag(@"[thermalpower] 写 `pkg-low-power-target=%d 失败 kr=0x%x", targetQ24, kr);
        return NO;
    }
    return YES;
}

static int INSReadLowPowerTarget(void) {
    io_registry_entry_t service = IOServiceGetMatchingService(kINSMasterPort, IOServiceMatching("AppleCLPC"));
    if (!service) return 0x7fffffff;
    CFTypeRef value = IORegistryEntryCreateCFProperty(service, CFSTR("`pkg-low-power-target"), kCFAllocatorDefault, 0);
    IOObjectRelease(service);
    if (!value) return 0x7fffffff;
    int64_t raw = 0x7fffffff;
    if (CFGetTypeID(value) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &raw);
    CFRelease(value);
    return (int)raw;
}

static void INSThermalTick(void) {
    @autoreleasepool {
        NSString *mode = INSThermalStringPreference(kINSThermalPowerModeKey);
        NSString *normalized = mode.lowercaseString;
        // 1.3.0 起 CPU 模式统一为三档：off（苹果原生温控）/ lowPower（模拟低电频率）/
        // fullPower（防止温控降频）。off 时彻底不写 CLPC，交还系统自行下发。
        BOOL isLow = [normalized containsString:@"low"];
        BOOL isFull = [normalized containsString:@"full"];
        // nil 归一为空串再比：否则未设置模式时每 2 秒都判「变了」写诊断。
        BOOL modeChanged = (gINSLastPowerMode == NULL)
            || ![(mode ?: @"") isEqualToString:(gINSLastPowerMode ? S(gINSLastPowerMode) : @"\x01")];
        if (modeChanged) {
            if (gINSLastPowerMode) free((void *)gINSLastPowerMode);
            const char *copied = strdup(mode.UTF8String ?: "");
            gINSLastPowerMode = copied;
        }
        if (!isLow && !isFull) {
            if (modeChanged) {
                gINSLastLowPower = false;
                INSDiag(@"[thermalpower] mode=%@：交还系统原生温控", mode ?: @"<未设置>");
            }
            return;
        }

        int wanted = isLow ? INSCurrentLowPowerTarget() : kINSUnrestrictedTargetQ24;
        // 模式没变、值也没被人改过，就什么都不做。
        // 特别地：tmd 重启后属性还在（它存在 CLPC 驱动里），不要再「先写哨兵逼它重算」——
        // 实测那样会让 CLPC 重算出一轮极低限值，30-60 秒里只有 300-400 MHz。
        int observed = INSReadLowPowerTarget();
        // 值被改回去了（系统自己写了、重启复位了）也要补回来，所以 drift 同样触发下发。
        if (!modeChanged && observed == wanted) return;
        gINSLastLowPower = isLow;

        if (observed == wanted) {
            INSDiag(@"[thermalpower] mode=%@：`pkg-low-power-target 已是 %d (%.3f)，无需下发",
                    mode ?: @"<未设置>", wanted, wanted / 16777216.0);
            return;
        }
        if (!INSApplyLowPowerTarget(wanted)) return;
        INSDiag(@"[thermalpower] mode=%@ → `pkg-low-power-target=%d (%.3f, %@) 原值=%d",
                mode ?: @"<未设置>", wanted, wanted / 16777216.0,
                isLow ? @"低功耗" : @"不限", observed);
    }
}

// tick 串行化：通知与定时器共用一条串行队列，gINSLastPowerMode 的
// free/strdup 不再与自身并发。
static dispatch_queue_t INSThermalQueue(void) {
    static dispatch_queue_t queue = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.be-huge.insulation-extras.thermalpower",
                                      DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

__attribute__((constructor))
static void INSInstallThermalPowerMode(void) {
    // AppleCLPC 的属性只有 root 能写（mobile 写回 0xE00002C1），所以本模块只在注入
    // thermalmonitord 时才有意义。**先判 uid 再碰任何东西**：全局注入开着时这份 dylib 会
    // 载入到每个 App，这里多读一次偏好就是每个 App 多一次崩溃机会（0.1.77 的教训）。
    if (getuid() != 0) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        INSDiag(@"[thermalpower] 模块载入 pid=%d uid=%d 模式=%@ 预算=%d",
                (int)getpid(), (int)getuid(),
                INSThermalStringPreference(kINSThermalPowerModeKey) ?: @"<未设置>",
                INSCurrentLowPowerTarget());
        // 过滤表是 root:wheel 0644，面板（mobile）写不了：用户点「全局注入」只写偏好目录里
        // 的镜像并发通知，由我们这把镜像搬到过滤表。升级后 dpkg 铺回默认表，这里也顺手再搬一次。
        dispatch_async(INSThermalQueue(), ^{
            INSThermalTick();
            int token = 0;
            notify_register_dispatch(kINSNotifSettings, &token, INSThermalQueue(),
                                     ^(int t) {
                                         (void)t;
                                         INSThermalTick();
                                     });
            dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                INSThermalQueue());
            dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kINSPollSeconds * NSEC_PER_SEC)),
                                      (uint64_t)(kINSPollSeconds * NSEC_PER_SEC), (uint64_t)(0.2 * NSEC_PER_SEC));
            dispatch_source_set_event_handler(timer, ^{
                INSThermalTick();
            });
            dispatch_resume(timer);
            INSDiag(@"[thermalpower] 轮询已启动 间隔=%.1fs 通知token=%d", kINSPollSeconds, token);
        });
    });
}
