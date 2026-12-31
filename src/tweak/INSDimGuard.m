// insulation-extras | 屏幕 - 防止温控暗屏 · 亮度守护（v6：直接守背光电平）
//
// 现场结论（iOS 16.1.2 / iPhone 13 Pro / roothide，2026-11-06 实测，全部可复现）：
//   1) 真正的暗屏落点是驱动侧的背光电平 IOMFBBrightnessLevel，不是上限：
//      把 BLNitsCap 从 850.12 写成 100.00（写入成功、回读 100.00、APTPDC 245.67→140.00），
//      电平 163.35 一个字没动，肉眼无变化。⇒ v5「只守上限」对暗屏无效，已废弃。
//   2) 面板侧存在一个**硬顶**，与请求无关：
//      请求 79.09→电平 69.09、142.55→119.62（比例 0.84–0.87，正常标定曲线）；
//      请求 227.56 / 328.89 / 491.04 / 720.80 → 电平**全部卡在 163.3492**。
//      ⇒ 被顶住时电平不随滑块变化，这就是用户看到的「滑块拉满了还是暗」。
//      该硬顶会随时间漂移（本次现场先后见到 505.849 / 337.10 / 163.3492），
//      典型的面板温补降额，但 APTPDCTemperature 只有 38.7–39.7℃。
//   3) CoreBrightness 侧没有任何限亮键：BrightnessLimit / ThermalBrightnessLimit /
//      MaxBrightness / BrightnessCap / DisplayBrightnessLimit 全为 nil，
//      DisplayBrightnessFactor = 1。⇒ 限亮发生在 CoreBrightness 之下，抬 CB 的键无效。
//   4) 硬件侧的开关写不动：DisableTempComp=1、IOMFBTemperatureCompensationEnable=0
//      写入后回读仍是 0 / 1；APTPDCTemperature 写入被拒（kr=0xe00002c2）。
//      ⇒ 没有「关掉温控降额」的合法开关。
//   5) **直写 IOMFBBrightnessLevel 有效**：写 300.00 回读 300.00、写 850.00 回读 850.00，
//      且驱动侧 Brightness_Scale 跟着重算（1.5040 → 1.5225 → 1.1436），APTPDCBrightness
//      同步变化 —— 面板确实收到了这个电平。写入的值能稳住（实测 10 秒以上不动）。
//   6) 但系统会在**重新驱动电平的时刻**把它收回去：熄屏→亮屏后电平立刻回落到 163.35。
//      ⇒ 修复必须是「持续守护」，一次性写入不够。
//
// 因此 v6 只做一件事：**守住背光电平**。
//   - 期望电平 = min(请求 nits × 0.83, 850.12)；0.83 是实测标定比例（请求越高比例略低，
//     取 0.83 略偏保守），850.12 是面板原厂满格，绝不越过；
//   - 电平低于期望 10% 以上、且请求已稳定 1 秒（避开解锁渐亮 / 拖滑块 / 自动亮度渐变），
//     连续 2 次判定才动手，把电平写回期望值 —— 写的就是系统本该走的标定值，不做任何过驱；
//   - 写一次要冷却 2.5 秒；被系统在 30 秒内压回 4 次以上就暂停 60 秒不再对打；
//   - 上限 BLNitsCap 只作兜底：当电平确实跟着上限一起下去（电平 ≈ 上限）时才抬上限，
//     其余情况一律不碰；
//   - 平时零动作为默认。
//
// 诊断：touch /var/mobile/Library/Preferences/com.be-huge.insulation-extras.displaytrace
// 打开 5 Hz 的 请求/期望/驱动/上限 逐拍记录（或偏好键 thermalPreventDimmingTrace = true）。
//
// 开关：偏好域 com.be-huge.insulation-prefs 的 thermalPreventDimmingEnabled
// （面板「屏幕 - 防止温控暗屏」）。
//
// 为什么放在扩展 dylib 里而不是独立 LaunchDaemon：
// roothide 的用户域 LaunchDaemon 里 IOKit / 文件写都被拦，守护起不来也写不了日志；
// 注入进 SpringBoard 的这一层已有 IOKit 与偏好目录读写权限，逻辑一致、成本更低。

#import "INSBase.h"
#import <objc/message.h>

#include <IOKit/IOKitLib.h>
#include <math.h>
#include <stdint.h>
#include <unistd.h>

#define kINSDimPrefsDomain "com.be-huge.insulation-prefs"
#define kINSDimPrefKey     "thermalPreventDimmingEnabled"
#define kINSDimTraceKey    "thermalPreventDimmingTrace"

#define kINSDimSampleSeconds  0.2   // 采样间隔
#define kINSDimDecisionTicks  5     // 5 拍（1 秒）做一次判定
#define kINSDimHoldTicks      2     // 连续 2 次判定「被压暗」才动手
#define kINSDimRaiseCooldown  3.0   // 两次抬上限之间至少 3 秒（系统每拍都会重算上限）
#define kINSDimLearnTicks     25    // 高于已知正常上限持续 5 秒才更新「正常上限」
#define kINSDimCeilingNits    2000.0 // 上限硬顶，防止学到荒唐值

#define kINSDimWriteEnabled 0 // 跨机型兼容：只读诊断，不主动改写背光电平
#define kINSDimLevelRatio     0.83   // 请求 nits → 驱动电平 nits 的标定比例（实测 0.802–0.873）
#define kINSDimMaxLevelNits   850.12 // 面板原厂满格电平，绝不越过
#define kINSDimLevelSlack     0.90   // 低于期望值 10% 以上才算「被压暗」
#define kINSDimCapSlack       0.90   // 上限低于请求 10% 以上就算「上限被压」（不看学到的基线）
#define kINSDimLevelCooldown  2.5    // 两次写电平之间至少 2.5 秒
#define kINSDimStableSeconds  1.0    // 请求要稳定这么久才动手（避开渐变过程）
#define kINSDimPushWindow     30.0   // 对打统计窗口
#define kINSDimPushLimit      4      // 窗口内被压回这么多次就暂停
#define kINSDimPushPause      60.0   // 暂停时长

extern kern_return_t INSRegistrySetCFProperty(io_registry_entry_t, CFStringRef, CFTypeRef)
    __asm("_IORegistryEntrySetCFProperty");

// ------------------------------------------------------------------ CoreBrightness
static Class gINSDimClientClass = Nil;
static id gINSDimClient = nil;

static BOOL INSDimCBEnsure(void) {
    if (gINSDimClient) return YES;
    if (!gINSDimClientClass) {
        const char *paths[] = {
            "/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness",
            "CoreBrightness.framework/CoreBrightness",
            "CoreBrightness",
            NULL
        };
        void *handle = NULL;
        for (int i = 0; paths[i] && !handle; i++) handle = dlopen(paths[i], RTLD_NOW);
        if (!handle) { INSDiag(@"[display] CoreBrightness 加载失败，守护不生效"); return NO; }
        gINSDimClientClass = objc_getClass("BrightnessSystemClient");
        if (!gINSDimClientClass) { INSDiag(@"[display] 找不到 BrightnessSystemClient"); return NO; }
    }
    @try { gINSDimClient = [[gINSDimClientClass alloc] init]; } @catch (__unused NSException *e) { gINSDimClient = nil; }
    if (!gINSDimClient) INSDiag(@"[display] BrightnessSystemClient 初始化失败");
    return gINSDimClient != nil;
}

static id INSDimCBProperty(NSString *key) {
    if (!INSDimCBEnsure()) return nil;
    id value = nil;
    @try {
        // copy 语义返回 +1，必须 bridge_transfer 接管，否则每拍泄漏一份。
        value = (__bridge_transfer id)((CFTypeRef (*)(id, SEL, id))objc_msgSend)(
            gINSDimClient, sel_registerName("copyPropertyForKey:"), key);
    } @catch (__unused NSException *e) { value = nil; }
    return value;
}

// 请求值（标称 nits，满格 1060）：只用来推算「本该是多少电平」。
static double INSDimRequestedNits(void) {
    id display = INSDimCBProperty(@"DisplayBrightness");
    if (![display isKindOfClass:[NSDictionary class]]) return NAN;
    id nits = ((NSDictionary *)display)[@"Nits"];
    return [nits respondsToSelector:@selector(doubleValue)] ? [nits doubleValue] : NAN;
}

// 系统自己报的限亮值：非 nil 时说明限亮走的是这条通道（温控/低电量等）。
static double INSDimCBLimitValue(NSString *key, BOOL *present) {
    id value = INSDimCBProperty(key);
    if (present) *present = (value != nil);
    if ([value respondsToSelector:@selector(doubleValue)]) return [value doubleValue];
    return NAN;
}

// ------------------------------------------------------------------ 显示驱动
static io_registry_entry_t gINSDimFB = MACH_PORT_NULL;

static io_registry_entry_t INSDimService(void) {
    if (gINSDimFB) return gINSDimFB;
    gINSDimFB = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("IOMobileFramebuffer"));
    if (!gINSDimFB) gINSDimFB = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("AppleCLCD2"));
    return gINSDimFB;
}

static BOOL INSDimReadNumber(NSString *key, int64_t *out) {
    io_registry_entry_t service = INSDimService();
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
    if (!ok) { IOObjectRelease(service); gINSDimFB = MACH_PORT_NULL; }
    return ok;
}

static BOOL INSDimWriteNumber(NSString *key, int64_t number) {
    io_registry_entry_t service = INSDimService();
    if (!service) return NO;
    CFNumberRef value = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &number);
    kern_return_t result = INSRegistrySetCFProperty(service, (__bridge CFStringRef)key, value);
    CFRelease(value);
    if (result != KERN_SUCCESS) { IOObjectRelease(service); gINSDimFB = MACH_PORT_NULL; return NO; }
    return YES;
}

// ------------------------------------------------------------------ 偏好
static BOOL INSDimPrefFlag(const char *key) {
    CFStringRef cfKey = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
    CFPropertyListRef value = cfKey ? CFPreferencesCopyValue(cfKey, CFSTR(kINSDimPrefsDomain),
                                                             kCFPreferencesCurrentUser,
                                                             kCFPreferencesAnyHost) : NULL;
    if (cfKey) CFRelease(cfKey);
    if (value) {
        BOOL enabled = NO;
        if (CFGetTypeID(value) == CFBooleanGetTypeID()) enabled = CFBooleanGetValue((CFBooleanRef)value);
        else if (CFGetTypeID(value) == CFNumberGetTypeID()) {
            int number = 0; CFNumberGetValue((CFNumberRef)value, kCFNumberIntType, &number); enabled = number != 0;
        }
        CFRelease(value);
        return enabled;
    }
    // cfprefsd 读的是真实根那份（已被迁移走，可能又被清理），这里以越狱根内的文件为准；
    // 真实根旧副本只作兜底，避免升级过程中「面板刚写的值还没落到隐根」时读空。
    NSString *mirror = INSMirrorPrefsPath(S(kINSDimPrefsDomain));
    for (NSString *path in @[mirror ?: @"",
                             INSJailbreakPath(@"/var/mobile/Library/Preferences/com.be-huge.insulation-prefs.plist") ?: @"",
                             @"/var/mobile/Library/Preferences/com.be-huge.insulation-prefs.plist"]) {
        if (path.length == 0) continue;
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:path];
        id stored = plist[S(key)];
        if ([stored respondsToSelector:@selector(boolValue)]) return [stored boolValue];
    }
    return NO;
}

static BOOL INSDimEnabled(void) { return INSDimPrefFlag(kINSDimPrefKey); }

// trace 除了偏好键，还接受一个标记文件：手机上没有 defaults 命令，
// 面板也不会给用户这个开关，排查时用 touch / rm 标记文件最省事（不受 cfprefsd 缓存影响）。
// 标记文件同样只认越狱根内的偏好目录。
static const char *kINSDimTraceMarker = "/var/mobile/Library/Preferences/com.be-huge.insulation-extras.displaytrace";

static BOOL INSDimTraceEnabled(void) {
    NSString *mirror = INSJailbreakPath([NSString stringWithUTF8String:kINSDimTraceMarker]);
    if (mirror.length && access(mirror.fileSystemRepresentation, F_OK) == 0) return YES;
    return INSDimPrefFlag(kINSDimTraceKey);
}

// ------------------------------------------------------------------ 守护
static void INSDimGuardLoop(void) {
    double lastRequest = NAN, lastLevel = NAN, lastCap = NAN;
    double settledCap = 0;           // 正常上限：连续 3 秒稳定不变的上限里的最大值
    double stableCap = -1;           // 当前这一段「没动过」的上限值
    NSTimeInterval capMovedAt = 0;
    NSTimeInterval lastRaiseAt = 0, lastLevelWriteAt = 0, pushPauseUntil = 0;
    NSTimeInterval requestStableSince = 0, pushWindowStart = 0;
    double lastSeenRequest = NAN;
    int holdTicks = 0, decisionTick = 0, heartbeat = 0, pushCount = 0;
    BOOL loggedOff = NO, loggedOn = NO, loggedDim = NO;

    for (;;) {
        @autoreleasepool {
            NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];

            if (!INSDimEnabled()) {
                if (!loggedOff) { INSDiag(@"[display] 守护待机：开关未打开"); loggedOff = YES; loggedOn = NO; }
                holdTicks = 0;
                usleep((useconds_t)(kINSDimSampleSeconds * 5 * 1e6));
                continue;
            }
            if (!loggedOn) {
                INSDiag(@"[display] 守护启动 v6（守背光电平）：开关已打开");
                loggedOn = YES; loggedOff = NO;
            }

            int64_t levelQ16 = 0, capQ16 = 0, tempQ16 = 0;
            BOOL haveLevel = INSDimReadNumber(@"IOMFBBrightnessLevel", &levelQ16);
            BOOL haveCap = INSDimReadNumber(@"BLNitsCap", &capQ16);
            BOOL haveTemp = INSDimReadNumber(@"APTPDCTemperature", &tempQ16);
            double level = haveLevel ? levelQ16 / 65536.0 : NAN;
            double cap = haveCap ? capQ16 / 65536.0 : NAN;
            double temp = haveTemp ? tempQ16 / 65536.0 : NAN;
            double request = INSDimRequestedNits();

            // 熄屏 / 读数缺失：清状态，不动作。
            if (!haveLevel || !haveCap || !isfinite(level) || !isfinite(cap) || levelQ16 <= 0) {
                holdTicks = 0;
                lastRequest = NAN; lastLevel = NAN; lastCap = NAN;
                lastSeenRequest = NAN;
                usleep((useconds_t)(kINSDimSampleSeconds * 1e6));
                continue;
            }

            // 期望电平：系统本该走的标定值，不越过面板满格。
            double expected = isfinite(request) && request > 0 ? fmin(request * kINSDimLevelRatio, kINSDimMaxLevelNits) : NAN;

            // 面板上限本该去到的 nits：取「此刻请求」与「面板原厂满格」中较小的那个。
            // 满格以上系统本来就会停在标定值，不算被压；只有明显低于它才算。
            double capTarget = isfinite(request) && request > 5.0 ? fmin(request, kINSDimMaxLevelNits) : NAN;
            // 上限明显低于请求 = 系统在压亮度（低功耗 / 温控）。这种值不能当成「正常上限」学进去。
            BOOL capDimmedNow = isfinite(capTarget) && cap < capTarget * kINSDimCapSlack;

            // 请求在动（解锁渐亮 / 拖滑块 / 自动亮度）就重新计时，渐变过程中绝不动手。
            if (!isfinite(lastSeenRequest) || !isfinite(request) ||
                fabs(request - lastSeenRequest) > fmax(0.5, request * 0.01)) {
                requestStableSince = now;
            }
            lastSeenRequest = request;
            BOOL requestStable = isfinite(expected) && request > 5.0 &&
                                 (now - requestStableSince >= kINSDimStableSeconds);

            // 上限在动（系统每拍都在重算，重算后会平滑收敛几分钟）就重新计时；
            // 连续 3 秒不动才算「这个值就是系统现在的正常水平」。只认这种稳定值，
            // 免得把写入后的瞬时高值当成正常上限，进而跟系统无限对打。
            if (fabs(cap - stableCap) > 0.6) {
                stableCap = cap;
                capMovedAt = now;
            } else if (!capDimmedNow && settledCap <= 0 && cap <= kINSDimMaxLevelNits * 1.05 &&
                       now - capMovedAt >= 3.0) {
                settledCap = cap;
                INSDiag(@"[display] 正常上限记为 %.2f（稳定 3 秒）", settledCap);
            } else if (settledCap > 0 && cap > settledCap + 2.0 && cap <= kINSDimMaxLevelNits * 1.05 &&
                       now - capMovedAt >= 3.0) {
                INSDiag(@"[display] 正常上限上调 %.2f → %.2f（稳定 3 秒）", settledCap, cap);
                settledCap = cap;
            }

            if (INSDimTraceEnabled()) {
                BOOL moved = !isfinite(lastRequest) || !isfinite(lastLevel) || !isfinite(lastCap) ||
                             fabs(request - lastRequest) > 0.4 || fabs(level - lastLevel) > 0.4 ||
                             fabs(cap - lastCap) > 0.4;
                if (moved) {
                    INSDiag(@"[display] trace 请求 %.1f 期望 %.1f 驱动 %.1f 上限 %.1f 正常 %.1f 面板 %.1f",
                            request, expected, level, cap, settledCap, temp);
                }
            } else if (++heartbeat % 300 == 0) {
                INSDiag(@"[display] tick: 请求 %.1f / 期望 %.1f / 驱动 %.1f / 上限 %.1f / 正常 %.1f / 面板 %.1f",
                        request, expected, level, cap, settledCap, temp);
            }

            // 只读：系统自己报的限亮通道，用来确认「温控压低」走不走这条键。
            BOOL present = NO;
            double limit = INSDimCBLimitValue(@"ThermalBrightnessLimit", &present);
            if (present && !loggedDim) {
                INSDiag(@"[display] ThermalBrightnessLimit = %.2f（系统在限亮）", limit);
                loggedDim = YES;
            } else if (!present && loggedDim) {
                INSDiag(@"[display] ThermalBrightnessLimit 已清除");
                loggedDim = NO;
            }

            if (++decisionTick >= kINSDimDecisionTicks) {
                decisionTick = 0;

                // 1) 主判据：电平明显低于期望（这就是暗屏），且请求已经稳定。
                BOOL levelDimmed = requestStable && isfinite(expected) && expected > 1.0 &&
                                   level < expected * kINSDimLevelSlack;
                // 2) 上限判据：上限明显低于此刻请求的亮度（低功耗/温控把它压下去），
                //    这时抬上限就是直接把亮度还回来。不再依赖「学到的正常上限」，
                //    否则一旦开机就被压，基线学到的正是被压值，永远不出手。
                BOOL capHolding = requestStable && isfinite(capTarget) && capDimmedNow &&
                                  (settledCap <= 0 ||
                                   cap < settledCap - fmax(4.0, settledCap * 0.005));

                if ((levelDimmed || capHolding) && now >= pushPauseUntil) {
                    holdTicks++;
                } else {
                    holdTicks = 0;
                }

                if (holdTicks >= kINSDimHoldTicks) {
                    if (!kINSDimWriteEnabled) {
                        if (!loggedDim) {
                            INSDiag(@"[display] 只读兼容模式：检测到温控/面板压暗，不主动写入背光");
                            loggedDim = YES;
                        }
                        holdTicks = 0;
                        usleep((useconds_t)(kINSDimSampleSeconds * 1e6));
                        continue;
                    }
                    double idle = now - (levelDimmed ? lastLevelWriteAt : lastRaiseAt);
                    double cooldown = levelDimmed ? kINSDimLevelCooldown : kINSDimRaiseCooldown;

                    if (idle >= cooldown && levelDimmed) {
                        int64_t target = (int64_t)llround(fmin(expected, kINSDimMaxLevelNits) * 65536.0);
                        BOOL ok = INSDimWriteNumber(@"IOMFBBrightnessLevel", target);
                        int64_t backQ16 = 0;
                        INSDimReadNumber(@"IOMFBBrightnessLevel", &backQ16);
                        INSDiag(@"[display] 补亮度: 驱动 %.1f → 期望 %.1f（请求 %.1f / 上限 %.1f / 面板 %.1f℃）%s 回读 %.1f",
                                level, expected, request, cap, temp, ok ? "ok" : "fail", backQ16 / 65536.0);

                        if (now - pushWindowStart > kINSDimPushWindow) {
                            pushWindowStart = now;
                            pushCount = 0;
                        }
                        if (++pushCount >= kINSDimPushLimit) {
                            pushPauseUntil = now + kINSDimPushPause;
                            pushCount = 0;
                            INSDiag(@"[display] 连续被压回，暂停 %.0f 秒不再对打", kINSDimPushPause);
                        }
                        lastLevelWriteAt = now;
                        holdTicks = 0;
                    } else if (idle >= cooldown && capHolding) {
                        // 抬到「此刻请求的亮度」（已与面板满格取小），硬顶兜住。
                        double raiseTo = fmin(capTarget, kINSDimCeilingNits);
                        int64_t target = (int64_t)llround(raiseTo * 65536.0);
                        BOOL ok = INSDimWriteNumber(@"BLNitsCap", target);
                        int64_t backQ16 = 0;
                        INSDimReadNumber(@"BLNitsCap", &backQ16);
                        INSDiag(@"[display] 抬上限: 上限 %.1f → %.1f（请求 %.1f / 驱动 %.1f）%s 回读 %.1f",
                                cap, raiseTo, request, level, ok ? "ok" : "fail", backQ16 / 65536.0);

                        if (now - pushWindowStart > kINSDimPushWindow) {
                            pushWindowStart = now;
                            pushCount = 0;
                        }
                        if (++pushCount >= kINSDimPushLimit) {
                            pushPauseUntil = now + kINSDimPushPause;
                            pushCount = 0;
                            INSDiag(@"[display] 上限连续被压回，暂停 %.0f 秒不再对打", kINSDimPushPause);
                        }
                        lastRaiseAt = now;
                        holdTicks = 0;
                    }
                }
            }

            lastRequest = request;
            lastLevel = level;
            lastCap = cap;
            usleep((useconds_t)(kINSDimSampleSeconds * 1e6));
        }
    }
}

__attribute__((constructor(200))) static void INSDimGuardStart(void) {
    @autoreleasepool {
        if (!INSProcessIs(@"SpringBoard")) return;
        // 线程常驻、循环内部轮询开关：面板里打开/关闭开关几秒内生效，不用注销或重启。
        BOOL enabled = INSDimEnabled();
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            INSDiag(@"[display] 亮度守护线程开始 (uid=%d) 开关=%d", (int)getuid(), (int)enabled);
            INSDimGuardLoop();
        });
    }
}
