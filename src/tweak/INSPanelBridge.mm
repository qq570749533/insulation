// insulation-extras | 把扩展项并进 insulation 原面板（仅 Preferences 进程）
//
// 面板本身仍是原包的 Swift `RootListController` + `Root.plist`，我们的条目由构建脚本
// 追加进那份 Root.plist（scripts/patch_root_plist.py）。这里补 plist 做不到的部分：
//   1) 原面板重写了 readPreferenceValue:/setPreferenceValue:specifier:（自己读写它那份
//      偏好文件），所以这两条我们要按 specifier 的 defaults 域接管，否则扩展项读写无效；
//   2) Hello 120Hz 信息页是 PSLinkCell，指向其 bundle，必须在点开之前把 bundle 载入。
#import "INSBase.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <notify.h>

static NSString *const kINSPanelDomain = @"com.be-huge.insulation-extras";

#pragma mark - Hello 120Hz 信息页

// 面板里那一行是 PSLinkCell，detail 写的是 `hello120hzPreRootListController`。
// Preferences 建行时会 NSClassFromString，类不在就点不动，所以进程一起来就先把
// bundle 载入（它就在我们的包里，路径只依赖 jbroot）。
// 预载必须可重试：旧版用 dispatch_once，进程启动早期那一次若失败
// （路径未就绪、bundle 加载报错），之后永远不再尝试，PSLinkCell 的
// detail 类不存在，Preferences 就推一个空白的通用 PSViewController
// （1.2.5 两子页面空白即此症状）。现在每次调用都先查类在不在，
// 不在就再试一次加载；调用点包括启动后主队列与面板 viewWillAppear。
// 最近一次预载结果（诊断行弹窗与点按失败提示共用，截图即可定位）。
static NSMutableDictionary<NSString *, NSString *> *insPreloadStatus = nil;

static void INSRecordPreloadStatus(NSString *tag, NSString *status) {
    if (!insPreloadStatus) insPreloadStatus = [NSMutableDictionary dictionary];
    insPreloadStatus[tag] = status;
}

// 候选路径：jbroot 解析结果优先，再试 rootless 的 /var/jb 与
// roothide 重映射后的真实根 /Library。任一存在就用它加载，
// 避免 INSJailbreakRoot 在 Preferences 沙盒里解析失败时整条路断掉。
static NSArray<NSString *> *INSBundleCandidatePaths(NSString *logicalPath) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSString *resolved = INSJailbreakPath(logicalPath);
    if (resolved.length) [paths addObject:resolved];
    for (NSString *prefix in @[@"/var/jb", @""]) {
        NSString *candidate = [prefix stringByAppendingString:logicalPath];
        if (![paths containsObject:candidate]) [paths addObject:candidate];
    }
    return paths;
}

// 返回 detail 类（加载成功或本来就注册时），失败返回 Nil 并记录原因。
static Class INSLoadPanelBundle(NSString *logicalPath, NSString *className, NSString *tag) {
    Class cls = NSClassFromString(className);
    if (cls) {
        INSRecordPreloadStatus(tag, [NSString stringWithFormat:@"类已注册 %@", className]);
        return cls;
    }
    NSFileManager *manager = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *tried = [NSMutableArray array];
    for (NSString *path in INSBundleCandidatePaths(logicalPath)) {
        BOOL exists = [manager fileExistsAtPath:path];
        [tried addObject:[NSString stringWithFormat:@"%@%@", path, exists ? @"" : @"(不存在)"]];
        if (!exists) continue;
        NSBundle *bundle = [NSBundle bundleWithPath:path];
        if (!bundle) {
            [tried addObject:@"bundleWithPath 返回 nil"];
            continue;
        }
        NSError *error = nil;
        BOOL loaded = [bundle loadAndReturnError:&error];
        cls = NSClassFromString(className);
        NSString *status = [NSString stringWithFormat:@"loaded=%d error=%@ 类注册=%d path=%@",
                            loaded, error.localizedDescription ?: @"(ok)", cls != Nil, path];
        INSRecordPreloadStatus(tag, status);
        INSDiag(@"[%@] bundle %@", tag, status);
        if (cls) return cls;
    }
    NSString *status = [NSString stringWithFormat:@"加载失败，尝试: %@",
                        [tried componentsJoinedByString:@"; "]];
    INSRecordPreloadStatus(tag, status);
    INSDiag(@"[%@] bundle %@", tag, status);
    return Nil;
}

static void INSPreloadBundle(NSString *logicalPath, NSString *className, NSString *tag) {
    (void)INSLoadPanelBundle(logicalPath, className, tag);
}

static void INSPreloadHello120HzBundle(void) {
    INSPreloadBundle(@"/Library/PreferenceBundles/hello120hz.bundle",
                     @"hello120hzPreRootListController", @"hello120hz");
}

static void INSPreloadPanelBundles(void) {
    INSPreloadHello120HzBundle();
}

#pragma mark - 按域接管偏好读写

static id   (*insOriginalRead)(id, SEL, id) = NULL;
static void (*insOriginalWrite)(id, SEL, id, id) = NULL;

static NSString *INSSpecifierProperty(id specifier, NSString *key) {
    if (![specifier respondsToSelector:@selector(propertyForKey:)]) return nil;
    id value = ((id (*)(id, SEL, id))objc_msgSend)(specifier, sel_registerName("propertyForKey:"), key);
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

// 原版自己那份偏好域：面板行（defaults = com.be-huge.insulation-prefs）走原版实现，
// 写进真实根、由 cfprefsd 广播。值改了以后顺手在越狱根里留一份镜像，
// 真实根被 var 清理删掉时注入侧还能按镜像恢复（见 INSMirrorPrefsPath）。
static NSString *kINSLegacyDomain = @"com.be-huge.insulation-prefs";

static BOOL INSSpecifierIsOurs(id specifier) {
    NSString *domain = INSSpecifierProperty(specifier, @"defaults");
    return [domain isEqualToString:kINSPanelDomain];
}

static NSDictionary *INSPreferencesForDomain(NSString *domain) {
    if ([domain isEqualToString:kINSPanelDomain]) return INSReadPrefs();
    return nil;
}

static void INSStoreValue(NSString *domain, NSString *key, id value) {
    if (!key.length) return;
    if ([domain isEqualToString:kINSPanelDomain]) {
        NSMutableDictionary *prefs = INSReadPrefs();
        if (value) prefs[key] = value; else [prefs removeObjectForKey:key];
        INSWritePrefs(prefs);
        INSPostSettingsChanged();
    }
}

// 原版域当前值：真实根那份被清理后，面板不能显示成「没选过」，
// 缓存与文件都没有时就取镜像。
static id INSLegacyValue(NSString *key) {
    if (!key.length) return nil;
    CFPropertyListRef cached = CFPreferencesCopyValue((__bridge CFStringRef)key,
                                                      (__bridge CFStringRef)kINSLegacyDomain,
                                                      kCFPreferencesCurrentUser,
                                                      kCFPreferencesAnyHost);
    if (cached) return (__bridge_transfer id)cached;
    return INSMirrorPrefValue(kINSLegacyDomain, key);
}

static id INSReplacementRead(id self, SEL _cmd, id specifier) {
    if (!INSSpecifierIsOurs(specifier)) {
        id original = insOriginalRead ? insOriginalRead(self, _cmd, specifier) : nil;
        if (original) return original;
        if ([INSSpecifierProperty(specifier, @"defaults") isEqualToString:kINSLegacyDomain])
            return INSLegacyValue(INSSpecifierProperty(specifier, @"key"));
        return nil;
    }
    NSString *domain = INSSpecifierProperty(specifier, @"defaults");
    NSString *key = INSSpecifierProperty(specifier, @"key");
    id value = INSPreferencesForDomain(domain)[key];
    if (value) return value;
    id fallback = ((id (*)(id, SEL, id))objc_msgSend)(specifier, sel_registerName("propertyForKey:"), @"default");
    return fallback;
}

static void INSReplacementWrite(id self, SEL _cmd, id value, id specifier) {
    if (!INSSpecifierIsOurs(specifier)) {
        if (insOriginalWrite) insOriginalWrite(self, _cmd, value, specifier);
        // 原版域：镜像越狱根一份，镜像写失败不影响原版写入本身。
        NSString *domain = INSSpecifierProperty(specifier, @"defaults");
        if ([domain isEqualToString:kINSLegacyDomain]) {
            INSMirrorSetPref(domain, INSSpecifierProperty(specifier, @"key"), value);
            // 原版域也要发通知，否则温控模式/暗屏靠 1-2 秒轮询才生效。
            INSPostSettingsChanged();
        }
        return;
    }
    INSStoreValue(INSSpecifierProperty(specifier, @"defaults"), INSSpecifierProperty(specifier, @"key"), value);
}

#pragma mark - 面板按钮动作（plist 里只写 action 名，实现补在这里）

static void INSActionPanelDiagnostic(id self, SEL _cmd, id specifier);
static void INSActionThermalStatus(id self, SEL _cmd, id specifier);

// 按钮点击统一走 -performButtonActionForSpecifier:，我们在这一层分派，
// 不依赖 specifier.target 是否为面板自身。
static void (*insOriginalButtonAction)(id, SEL, id) = NULL;
static void (*insOriginalViewWillAppear)(id, SEL, BOOL) = NULL;

// 面板每次出现前同步补载子页面 bundle：用户点 PSLinkCell 之前
// detail 类必须已注册。启动早期预载若失败，这里是最后一道重试。
static void INSReplacementViewWillAppear(id self, SEL _cmd, BOOL animated) {
    INSPreloadPanelBundles();
    if (insOriginalViewWillAppear) insOriginalViewWillAppear(self, _cmd, animated);
}

#pragma mark - 组标题大小写（Hello 120Hz 不要全大写）

// PSGroupCell 组标题 label 本就是「Hello 120Hz」，但系统表头显示时
// 强制大写成「HELLO 120HZ」，与下面一行的黑色「Hello 120Hz」不一致。
// 表头建好/将显示时把这一处文字改回原大小写，其余组标题不动。
static void INSFixGroupHeaderCase(UIView *view) {
    if (!view) return;
    if ([view isKindOfClass:[UILabel class]]) {
        UILabel *label = (UILabel *)view;
        if ([label.text isEqualToString:@"HELLO 120HZ"]) label.text = @"Hello 120Hz";
    }
    for (UIView *subview in view.subviews) INSFixGroupHeaderCase(subview);
}

static id (*insOriginalHeaderView)(id, SEL, id, NSInteger) = NULL;
static void (*insOriginalWillDisplayHeader)(id, SEL, id, id, NSInteger) = NULL;

static id INSReplacementHeaderView(id self, SEL _cmd, id tableView, NSInteger section) {
    id header = insOriginalHeaderView ? insOriginalHeaderView(self, _cmd, tableView, section) : nil;
    INSFixGroupHeaderCase(header);
    return header;
}

static void INSReplacementWillDisplayHeader(id self, SEL _cmd, id tableView, id view, NSInteger section) {
    if (insOriginalWillDisplayHeader) insOriginalWillDisplayHeader(self, _cmd, tableView, view, section);
    INSFixGroupHeaderCase(view);
}

static void INSReplacementButtonAction(id self, SEL _cmd, id specifier) {
    NSString *action = INSSpecifierProperty(specifier, @"action");
    if ([action isEqualToString:@"insPanelDiagnostic:"]) return INSActionPanelDiagnostic(self, _cmd, specifier);
    if ([action isEqualToString:@"insThermalStatus:"]) return INSActionThermalStatus(self, _cmd, specifier);
    if (insOriginalButtonAction) insOriginalButtonAction(self, _cmd, specifier);
}

#pragma mark - 子页面点按兜底与诊断

// 结构性兜底：不再指望 specifier 建行时 detail 类已注册。
// 点 Hello 行时同步 load bundle、确认类存在后手动 push；
// 类仍不存在就弹诊断提示，而不是推一个空白页。
// （specifier 本身也已带 bundle/isController 键，Extras 未注入时
// 系统/PreferenceLoader 仍可自行加载 bundle。）
static void (*insOriginalDidSelect)(id, SEL, id, id) = NULL;

static BOOL INSSpecifierIsGroup(id specifier) {
    id cell = ((id (*)(id, SEL, id))objc_msgSend)(specifier, sel_registerName("propertyForKey:"), @"cell");
    if ([cell isKindOfClass:[NSString class]]) return [cell isEqualToString:@"PSGroupCell"];
    if ([cell respondsToSelector:@selector(integerValue)]) return [cell integerValue] == 0;
    SEL cellTypeSelector = sel_registerName("cellType");
    if ([specifier respondsToSelector:cellTypeSelector]) {
        NSInteger type = ((NSInteger (*)(id, SEL))objc_msgSend)(specifier, cellTypeSelector);
        return type == 0;
    }
    return NO;
}

static id INSSpecifierAtIndexPath(id controller, NSIndexPath *indexPath) {
    SEL selector = sel_registerName("specifierAtIndexPath:");
    if ([controller respondsToSelector:selector]) {
        id specifier = ((id (*)(id, SEL, id))objc_msgSend)(controller, selector, indexPath);
        if (specifier) return specifier;
    }
    // 回落：按 specifiers 数组顺序数 section/row（group 开新 section）。
    NSArray *specifiers = [controller respondsToSelector:@selector(specifiers)]
        ? ((id (*)(id, SEL))objc_msgSend)(controller, sel_registerName("specifiers")) : nil;
    NSInteger section = -1, row = -1;
    for (id specifier in specifiers) {
        if (INSSpecifierIsGroup(specifier)) { section++; row = -1; continue; }
        if (section < 0) section = 0;
        row++;
        if (section == indexPath.section && row == indexPath.row) return specifier;
    }
    return nil;
}

static NSString *INSPanelDiagnosticText(void) {
    INSPreloadPanelBundles();
    return [NSString stringWithFormat:
        @"InsulationExtras 已注入 Preferences（本弹窗即证据）\n"
        @"jbroot: %@\n"
        @"Hello 120Hz: %@",
        INSJailbreakRoot() ?: @"(未解析)",
        insPreloadStatus[@"hello120hz"] ?: @"(未尝试)"];
}

static void INSShowPanelAlert(id controller, NSString *title, NSString *message) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                     message:message
                                                              preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"复制" style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        [UIPasteboard generalPasteboard].string = message;
    }]];
    [(UIViewController *)controller presentViewController:alert animated:YES completion:nil];
}

static void INSActionPanelDiagnostic(id self, SEL _cmd, id specifier) {
    (void)_cmd; (void)specifier;
    INSShowPanelAlert(self, @"子页面诊断", INSPanelDiagnosticText());
}

#pragma mark - 温控状态弹窗（1.3.1）

// insulation-power 守护每 2 秒把当前模式、让路状态、电池温度与 CLPC 预算写到
// 越狱根内的偏好目录；面板只读这一份状态文件，不直接碰 IORegistry。
static NSString *INSThermalStatusPath(void) {
    NSArray<NSString *> *relative = @[@"/var/mobile/Library/Preferences/com.be-huge.insulation-extras.thermal-status.plist"];
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    for (NSString *path in relative) {
        NSString *resolved = INSJailbreakPath(path);
        if (resolved.length) [candidates addObject:resolved];
        for (NSString *prefix in @[@"/var/jb", @""]) {
            NSString *candidate = [prefix stringByAppendingString:path];
            if (![candidates containsObject:candidate]) [candidates addObject:candidate];
        }
    }
    NSFileManager *manager = [NSFileManager defaultManager];
    for (NSString *path in candidates) {
        if ([manager fileExistsAtPath:path]) return path;
    }
    return candidates.firstObject;
}

static NSString *INSThermalModeLabel(NSString *mode) {
    // 状态文件旧版写过 lowercase（"fullpower"），这里大小写不敏感匹配。
    NSString *lower = mode.lowercaseString ?: @"";
    if ([lower isEqualToString:@"fullpower"]) return @"防止温控降频";
    if ([lower isEqualToString:@"lowpower"]) return @"模拟低电频率";
    return @"苹果原生温控";
}

static NSString *INSThermalActionLabel(NSString *action) {
    if ([action isEqualToString:S("fullPower-unrestricted")]) return @"不限频预算已应用";
    if ([action isEqualToString:S("lowPower-budget")]) return @"低电预算已应用";
    if ([action isEqualToString:S("yield-critical")]) return @"临界高温让路中";
    if ([action isEqualToString:S("native")]) return @"系统原生温控";
    return action.length ? action : @"守护未运行或刚安装";
}

static void INSActionThermalStatus(id self, SEL _cmd, id specifier) {
    (void)_cmd; (void)specifier;
    NSDictionary *status = [NSDictionary dictionaryWithContentsOfFile:INSThermalStatusPath()];
    NSMutableString *text = [NSMutableString string];
    if (!status) {
        [text appendString:@"暂无守护状态\n守护未运行或刚安装，注销 SpringBoard 后等数秒再看\n"];
    } else {
        NSString *mode = [status[S("mode")] isKindOfClass:[NSString class]] ? status[S("mode")] : nil;
        NSString *action = [status[S("action")] isKindOfClass:[NSString class]] ? status[S("action")] : nil;
        id pressure = status[S("thermalPressure")];
        id celsius = status[S("batteryCelsius")];
        id budget = status[S("budgetQ24")];
        id updated = status[S("updatedAt")];
        id yielding = status[S("yielding")];
        [text appendFormat:@"CPU 模式: %@\n", INSThermalModeLabel(mode)];
        [text appendFormat:@"温控状态: %@\n", INSThermalActionLabel(action)];
        [text appendFormat:@"温控压力: %@\n", pressure ?: @"未知"];
        [text appendFormat:@"电池温度: %@\n",
            [celsius respondsToSelector:@selector(doubleValue)] && [celsius doubleValue] > 0
                ? [NSString stringWithFormat:@"%.1f°C", [celsius doubleValue]] : @"未知"];
        [text appendFormat:@"CLPC 预算: %lld\n",
            [budget respondsToSelector:@selector(longLongValue)] ? [budget longLongValue] : 0LL];
        if ([yielding respondsToSelector:@selector(boolValue)] && [yielding boolValue]) {
            [text appendString:@"临界高温/电池温度过高，自动让路恢复系统温控，降温后自动恢复。\n"];
        }
        [text appendFormat:@"更新时间: %@\n", updated ?: @"未知"];
        [text appendString:@"芯片硬件热保护无法绕过，预算不限但跑分仍降多为硬件限频。"];
    }
    INSShowPanelAlert(self, @"温控状态", text);
}

static void INSReplacementDidSelect(id self, SEL _cmd, id tableView, id indexPath) {
    id specifier = INSSpecifierAtIndexPath(self, indexPath);
    NSString *identifier = INSSpecifierProperty(specifier, @"identifier");
    BOOL isHello = [identifier isEqualToString:@"insulation-extras.link.h120"];
    if (isHello) {
        NSString *logicalPath = @"/Library/PreferenceBundles/hello120hz.bundle";
        NSString *className = @"hello120hzPreRootListController";
        NSString *tag = @"hello120hz";
        Class cls = INSLoadPanelBundle(logicalPath, className, tag);
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        if (!cls) {
            INSShowPanelAlert(self, @"子页面加载失败", INSPanelDiagnosticText());
            return;
        }
        UIViewController *detail = [[cls alloc] init];
        detail.title = INSSpecifierProperty(specifier, @"label");
        SEL setSpecifier = sel_registerName("setSpecifier:");
        if ([detail respondsToSelector:setSpecifier]) {
            ((void (*)(id, SEL, id))objc_msgSend)(detail, setSpecifier, specifier);
        }
        UINavigationController *navigation = [(UIViewController *)self navigationController];
        if (navigation) {
            [navigation pushViewController:detail animated:YES];
        } else {
            [(UIViewController *)self presentViewController:detail animated:YES completion:nil];
        }
        return;
    }
    if (insOriginalDidSelect) insOriginalDidSelect(self, _cmd, tableView, indexPath);
}

#pragma mark - 挂到面板类上

static void INSInstallOnClass(Class hostClass) {
    if (!hostClass) return;
    static NSMutableSet<NSString *> *done = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ done = [NSMutableSet set]; });
    NSString *name = NSStringFromClass(hostClass);
    if ([done containsObject:name]) return;
    [done addObject:name];

    class_addMethod(hostClass, sel_registerName("insPanelDiagnostic:"), (IMP)INSActionPanelDiagnostic, "v@:@");
    class_addMethod(hostClass, sel_registerName("insThermalStatus:"), (IMP)INSActionThermalStatus, "v@:@");

    // 原面板自己实现了一份 readPreferenceValue:/setPreferenceValue:specifier:
    // （读写它自己那份偏好文件），扩展项必须按 defaults 域接管，否则面板里不显示也不保存。
    SEL readSelector = sel_registerName("readPreferenceValue:");
    SEL writeSelector = sel_registerName("setPreferenceValue:specifier:");
    Method readMethod = class_getInstanceMethod(hostClass, readSelector);
    Method writeMethod = class_getInstanceMethod(hostClass, writeSelector);
    if (readMethod) {
        insOriginalRead = (id (*)(id, SEL, id))method_getImplementation(readMethod);
        class_replaceMethod(hostClass, readSelector, (IMP)INSReplacementRead,
                            method_getTypeEncoding(readMethod));
    }
    if (writeMethod) {
        insOriginalWrite = (void (*)(id, SEL, id, id))method_getImplementation(writeMethod);
        class_replaceMethod(hostClass, writeSelector, (IMP)INSReplacementWrite,
                            method_getTypeEncoding(writeMethod));
    }
    SEL buttonSelector = sel_registerName("performButtonActionForSpecifier:");
    Method buttonMethod = class_getInstanceMethod(hostClass, buttonSelector);
    if (buttonMethod) {
        insOriginalButtonAction = (void (*)(id, SEL, id))method_getImplementation(buttonMethod);
        class_replaceMethod(hostClass, buttonSelector, (IMP)INSReplacementButtonAction,
                            method_getTypeEncoding(buttonMethod));
    }
    SEL appearSelector = sel_registerName("viewWillAppear:");
    Method appearMethod = class_getInstanceMethod(hostClass, appearSelector);
    if (appearMethod && !insOriginalViewWillAppear) {
        insOriginalViewWillAppear = (void (*)(id, SEL, BOOL))method_getImplementation(appearMethod);
        class_replaceMethod(hostClass, appearSelector, (IMP)INSReplacementViewWillAppear,
                            method_getTypeEncoding(appearMethod));
    }
    // 组标题大小写：表头建好与将显示两处都改回（复用表头文字可能
    // 在 viewForHeader 之后才被系统写成大写，willDisplay 再兜一次）。
    SEL headerSelector = sel_registerName("tableView:viewForHeaderInSection:");
    Method headerMethod = class_getInstanceMethod(hostClass, headerSelector);
    if (headerMethod && !insOriginalHeaderView) {
        insOriginalHeaderView = (id (*)(id, SEL, id, NSInteger))method_getImplementation(headerMethod);
        class_replaceMethod(hostClass, headerSelector, (IMP)INSReplacementHeaderView,
                            method_getTypeEncoding(headerMethod));
    }
    SEL willDisplaySelector = sel_registerName("tableView:willDisplayHeaderView:forSection:");
    Method willDisplayMethod = class_getInstanceMethod(hostClass, willDisplaySelector);
    if (willDisplayMethod) {
        if (!insOriginalWillDisplayHeader)
            insOriginalWillDisplayHeader = (void (*)(id, SEL, id, id, NSInteger))method_getImplementation(willDisplayMethod);
        class_replaceMethod(hostClass, willDisplaySelector, (IMP)INSReplacementWillDisplayHeader,
                            method_getTypeEncoding(willDisplayMethod));
    } else {
        // 原类没实现 willDisplay 时直接加一份，只做大小写修正。
        class_addMethod(hostClass, willDisplaySelector, (IMP)INSReplacementWillDisplayHeader, "v@:@@q");
    }
    // 点按兜底：Hello 行由我们同步加载 bundle 后手动 push，
    // 不再依赖 specifier 建行时 detail 类是否已注册。
    SEL selectSelector = sel_registerName("tableView:didSelectRowAtIndexPath:");
    Method selectMethod = class_getInstanceMethod(hostClass, selectSelector);
    if (selectMethod && !insOriginalDidSelect) {
        insOriginalDidSelect = (void (*)(id, SEL, id, id))method_getImplementation(selectMethod);
        class_replaceMethod(hostClass, selectSelector, (IMP)INSReplacementDidSelect,
                            method_getTypeEncoding(selectMethod));
    } else if (!selectMethod) {
        INSDiag(@"[panel] tableView:didSelectRowAtIndexPath: 不存在，点按兜底未装");
    }
    INS_LOG("panel bridged: %s", name.UTF8String);
}

// 面板类名在运行时是 `RootListController`（Swift @objc 重命名），
// Info.plist 里写的是 `InsulationPrefs.RootListController`，两种都试。
static void INSAttachToPanel(void) {
    Class hostClass = NSClassFromString(S("RootListController"));
    if (!hostClass) hostClass = NSClassFromString(S("InsulationPrefs.RootListController"));
    INSInstallOnClass(hostClass);
}

#pragma mark - 入口

static void INSBundleDidLoad(CFNotificationCenterRef center, void *observer, CFStringRef name,
                             const void *object, CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)userInfo;
    NSBundle *bundle = (__bridge NSBundle *)object;
    if ([bundle isKindOfClass:[NSBundle class]]) {
        NSString *identifier = bundle.bundleIdentifier;
        if (identifier.length && ![identifier isEqualToString:@"com.be-huge.insulation-prefs"]) return;
        Class principal = [bundle principalClass];
        if (principal) INSInstallOnClass(principal);
    }
    INSAttachToPanel();
}

__attribute__((constructor)) static void insPanelBridgeInitialize(void) {
    @autoreleasepool {
        if (!INSProcessIs(S("Preferences"))) return;
        // 预载 bundle 会 dlopen 并触发 dyld map_images / ObjC 类注册，
        // 不要在 dyld initializer 阶段同步做（重入风险，1.2.0 崩溃栈就在
        // constructor 里）。推迟到主队列：Preferences 界面建行在主队列
        // 后续 turn，用户点进 Insulation 面板前类已注册，PSLinkCell 可用。
        dispatch_async(dispatch_get_main_queue(), ^{
            INSPreloadHello120HzBundle();
            INSAttachToPanel();
        });
        INSAttachToPanel();
        CFNotificationCenterAddObserver(CFNotificationCenterGetLocalCenter(), NULL, INSBundleDidLoad,
                                        (__bridge CFStringRef)NSBundleDidLoadNotification,
                                        NULL, CFNotificationSuspensionBehaviorCoalesce);
    }
}
