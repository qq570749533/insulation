// insulation-extras | 设备朝下自动锁屏（仅 SpringBoard 进程）
#import "INSBase.h"
#import "INSSubstrate.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>

static IMP ins_originalPocketState = NULL;
static BOOL ins_faceDownEnabled = NO;
static CFAbsoluteTime ins_lastLockAction = 0;
static int ins_faceDownToken = -1;

static void ins_reloadFaceDown(void) {
    @autoreleasepool {
        NSDictionary *prefs = INSReadPrefs();
        BOOL enabled = INSPrefBool(prefs, S(kINSKeyFaceDown), NO);
        __atomic_store_n(&ins_faceDownEnabled, enabled, __ATOMIC_RELEASE);
    }
}

static BOOL ins_faceDownOn(void) {
    return __atomic_load_n(&ins_faceDownEnabled, __ATOMIC_ACQUIRE);
}

// 单次锁屏：优先走 SpringBoard 自己的锁屏键模拟，失败再落到锁屏管理器。
static void ins_requestLock(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - ins_lastLockAction < 2.0) return;
    ins_lastLockAction = now;

    Class springBoardClass = objc_getClass("SpringBoard");
    if (springBoardClass) {
        id application = ((id (*)(id, SEL))objc_msgSend)((id)springBoardClass,
                                                         sel_registerName("sharedApplication"));
        SEL simulate = sel_registerName("_simulateLockButtonPress");
        if (application && [application respondsToSelector:simulate]) {
            ((void (*)(id, SEL))objc_msgSend)(application, simulate);
            return;
        }
    }

    SEL lockUI = sel_registerName("lockUIFromSource:withOptions:");
    for (NSString *name in @[S("SBLockScreenManager"), S("SBLockScreenController")]) {
        Class managerClass = NSClassFromString(name);
        if (!managerClass) continue;
        for (NSString *accessor in @[S("sharedInstanceIfExists"), S("sharedInstance")]) {
            id manager = ((id (*)(id, SEL))objc_msgSend)((id)managerClass,
                                                         NSSelectorFromString(accessor));
            if (manager && [manager respondsToSelector:lockUI]) {
                ((void (*)(id, SEL, long long, id))objc_msgSend)(manager, lockUI, 0, nil);
                return;
            }
        }
    }
}

// pocketState: 1 = 正常放置, 3 = 屏幕朝下（SBIdleTimerGlobalStateMonitor）
// 替换函数内部任何异常都不能抛回 SpringBoard：这条方法会在 sharedInstance 的一次性初始化里
// 被调用，异常穿出去就是 std::terminate → 安全模式。所以本体包 @try。
static void ins_pocketStateMonitor(id self, SEL selector, id monitor, long long from, long long to) {
    @try {
        if (ins_originalPocketState) {
            ((void (*)(id, SEL, id, long long, long long))ins_originalPocketState)(self, selector,
                                                                                  monitor, from, to);
        }
        if (to != 3 || from == 3) return;
        if (!ins_faceDownOn()) return;
        INSDiag(@"facedown: 状态变为朝下，请求锁屏");
        dispatch_async(dispatch_get_main_queue(), ^{ ins_requestLock(); });
    } @catch (__unused NSException *exception) {
        INS_LOG("facedown: 处理函数抛出异常，已吞掉：%@", exception.reason);
    }
}

// 选择器可能随系统版本变形（多一个参数），按实际参数个数转发，避免调用约定错位。
static void ins_pocketStateMonitorExtra(id self, SEL selector, id monitor, long long from,
                                        long long to, long long extra) {
    @try {
        if (ins_originalPocketState) {
            ((void (*)(id, SEL, id, long long, long long, long long))ins_originalPocketState)(
                self, selector, monitor, from, to, extra);
        }
        if (to != 3 || from == 3) return;
        if (!ins_faceDownOn()) return;
        INSDiag(@"facedown: 状态变为朝下，请求锁屏");
        dispatch_async(dispatch_get_main_queue(), ^{ ins_requestLock(); });
    } @catch (__unused NSException *exception) {
        INS_LOG("facedown: 处理函数抛出异常，已吞掉：%@", exception.reason);
    }
}

// 只接受「处理函数」形状的方法：返回 void，参数含 self/_cmd/monitor/from/to。
// 同名族里还有 `pocketStateMonitor` 这种取值器（有返回值、无参数）；若误钩它，
// SBIdleTimerGlobalStateMonitor 的 sharedInstance 初始化会拿到 void 函数的返回值当对象用，
// 随即 unrecognized selector → std::terminate，SpringBoard 直接安全模式（iOS 16.0.2 现场）。
static BOOL ins_pocketHandlerSignature(Class cls, SEL selector, size_t *argumentsOut) {
    Method method = class_getInstanceMethod(cls, selector);
    const char *types = method ? method_getTypeEncoding(method) : NULL;
    if (!types) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:types];
    if (!signature) return NO;
    const char *returnType = signature.methodReturnType;
    if (!returnType || returnType[0] != 'v') return NO;
    if (signature.numberOfArguments < 5) return NO;
    if (argumentsOut) *argumentsOut = signature.numberOfArguments;
    return YES;
}

static void ins_installFaceDownHooks(void) {
    if (ins_originalPocketState) return;  // 已装
    Class monitorClass = objc_getClass("SBIdleTimerGlobalStateMonitor");
    if (!monitorClass) {
        INSDiag(@"facedown: 找不到 SBIdleTimerGlobalStateMonitor");
        return;
    }
    // 不写死选择器：找名字里带 pocketStateMonitor 且有冒号（带参数）的那个，
    // 再要求它返回 void 且参数个数够，才允许替换。
    SEL target = NULL;
    size_t arguments = 0;
    unsigned int count = 0;
    Method *list = class_copyMethodList(monitorClass, &count);
    for (unsigned int i = 0; i < count; i++) {
        const char *name = sel_getName(method_getName(list[i]));
        if (!strstr(name, "pocketStateMonitor")) continue;
        if (!strchr(name, ':')) continue;
        if (!ins_pocketHandlerSignature(monitorClass, method_getName(list[i]), &arguments)) continue;
        target = method_getName(list[i]);
        break;
    }
    free(list);
    if (!target) {
        SEL conventional = sel_registerName("pocketStateMonitor:pocketStateDidChangeFrom:to:");
        if (ins_pocketHandlerSignature(monitorClass, conventional, &arguments)) target = conventional;
    }
    if (!target) {
        INSDiag(@"facedown: 类里没有可安全替换的 pocketStateMonitor 处理函数（共 %u 个方法）", count);
        INS_LOG("facedown: no safe pocketStateMonitor handler among %u methods", count);
        return;
    }
    IMP replacement = arguments >= 6 ? (IMP)ins_pocketStateMonitorExtra : (IMP)ins_pocketStateMonitor;
    BOOL ok = INSHookInstanceMethod(monitorClass, target, replacement, &ins_originalPocketState);
    INSDiag(@"facedown: 钩 %s 参数=%zu 结果=%d", sel_getName(target), arguments, ok ? 1 : 0);
    // 同一结果进统一日志：SpringBoard 沙盒写不进越狱根里的诊断文件，靠它才能核对钩到了哪个选择器。
    INS_LOG("facedown: hook %s args=%zu ok=%d", sel_getName(target), arguments, ok ? 1 : 0);
}

__attribute__((constructor)) static void ins_faceDownInitialize(void) {
    @autoreleasepool {
        if (!INSProcessIs(S("SpringBoard"))) return;
        INSLogProcessFacts("facedown");
        ins_reloadFaceDown();
        ins_installFaceDownHooks();
        // SpringBoard 的类可能比注入晚就位：多试几次，装上了就停。
        for (int attempt = 0; attempt < 12 && !ins_originalPocketState; attempt++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((attempt + 1) * 1.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ ins_installFaceDownHooks(); });
        }
        notify_register_dispatch(kINSNotifSettings, &ins_faceDownToken,
                                 dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^(int token) {
            (void)token;
            ins_reloadFaceDown();
        });
    }
}
