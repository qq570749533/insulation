#import <UIKit/UIKit.h>
#import <Preferences/PSViewController.h>
#import <QuartzCore/QuartzCore.h>
#import <IOKit/IOKitLib.h>
#import <objc/message.h>
#include <notify.h>
#include <dlfcn.h>
#include <math.h>
#include <sys/sysctl.h>
#import "original/INSBattmanVirtBriCardCell.h"

@interface INSBattmanInfoController : PSViewController <UITableViewDelegate, UITableViewDataSource>
@property(nonatomic, strong) UITableView *tableView;
@property(nonatomic, assign) BOOL sunExposure;
@property(nonatomic, assign) NSInteger thermalPressure;
@property(nonatomic, assign) NSInteger thermalNotificationLevel;
@property(nonatomic, assign) CGFloat brightnessSlider;
@property(nonatomic, assign) CGFloat brightnessLimitNits;
@property(nonatomic, assign) CGFloat currentNits;
@property(nonatomic, assign) CGFloat currentNitsPhysical;
@property(nonatomic, assign) CGFloat maxNits;
@property(nonatomic, assign) CGFloat minNits;
@property(nonatomic, assign) CGFloat dimMinNits;
@property(nonatomic, assign) BOOL dimEnabled;
@property(nonatomic, assign) BOOL edrEnabled;
@property(nonatomic, assign) BOOL snapshotRefreshInFlight;
@property(nonatomic, strong) NSTimer *liveRefreshTimer;
@property(nonatomic, weak) INSBattmanVirtBriCardCell *brightnessCard;
@property(nonatomic, copy) NSString *hardwareTemperature;
@property(nonatomic, copy) NSString *brightnessBackend;
@property(nonatomic, copy) NSString *deviceID;
@property(nonatomic, copy) NSString *ambientLightSensor;
@property(nonatomic, copy) NSString *refreshRate;
@property(nonatomic, copy) NSString *colorDepth;
@property(nonatomic, copy) NSString *resolution;
@property(nonatomic, copy) NSString *colorGamut;
@end

static BOOL INSReadNotify(const char *name, uint64_t *state) {
    int token = 0;
    if (!name || notify_register_check(name, &token) != NOTIFY_STATUS_OK) return NO;
    BOOL ok = notify_get_state(token, state) == NOTIFY_STATUS_OK;
    notify_cancel(token);
    return ok;
}

static double INSNumber(id value, double fallback) {
    if (![value respondsToSelector:@selector(doubleValue)]) return fallback;
    double result = [value doubleValue];
    return isfinite(result) ? result : fallback;
}

static BOOL INSIsDCPBacklight(void) {
    io_service_t service = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceNameMatching("dcp"));
    if (!service) return NO;
    IOObjectRelease(service);
    return YES;
}

static NSString *INSPanelIDFromRegistry(void) {
    io_service_t service = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("IOMobileFramebuffer"));
    if (!service) return @"未知";
    CFTypeRef property = IORegistryEntryCreateCFProperty(service, CFSTR("Panel_ID"), kCFAllocatorDefault, 0);
    NSString *result = nil;
    if (property) {
        if (CFGetTypeID(property) == CFStringGetTypeID()) result = [(__bridge NSString *)property copy];
        CFRelease(property);
    }
    IOObjectRelease(service);
    return result.length ? result : @"未知";
}

static NSString *INSDeviceModelIdentifier(void) {
    size_t size = 0;
    if (sysctlbyname("hw.machine", NULL, &size, NULL, 0) != 0 || size == 0) return @"未知";
    char *buffer = calloc(1, size);
    if (!buffer) return @"未知";
    NSString *model = sysctlbyname("hw.machine", buffer, &size, NULL, 0) == 0
        ? [NSString stringWithUTF8String:buffer] : nil;
    free(buffer);
    return model.length ? model : @"未知";
}

static CGFloat INSKnownPhysicalMaxNits(NSString *model) {
    // Attachment data is a fallback preset for the panel's fullscreen SDR max.
    // It is display-only: INSDimGuard is read-only and never writes this value.
    static NSDictionary<NSString *, NSNumber *> *profiles;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        profiles = @{
            @"iPhone9,1": @600, @"iPhone9,3": @600,
            @"iPhone9,2": @600, @"iPhone9,4": @600,
            @"iPhone10,1": @600, @"iPhone10,4": @600,
            @"iPhone10,2": @600, @"iPhone10,5": @600,
            @"iPhone10,3": @625, @"iPhone10,6": @625,
            @"iPhone11,2": @625, @"iPhone11,4": @625, @"iPhone11,6": @625,
            @"iPhone11,8": @600,
            @"iPhone12,1": @625, @"iPhone12,3": @625, @"iPhone12,5": @625,
            @"iPhone13,1": @625, @"iPhone13,2": @625,
            @"iPhone13,3": @625, @"iPhone13,4": @625,
            @"iPhone14,4": @800, @"iPhone14,5": @800,
            @"iPhone14,2": @850, @"iPhone14,3": @850,
            @"iPhone14,7": @800, @"iPhone14,8": @800,
            @"iPhone15,2": @1000, @"iPhone15,3": @1000,
            @"iPhone15,4": @1000, @"iPhone15,5": @1000,
            @"iPhone16,1": @1000, @"iPhone16,2": @1000,
            @"iPhone17,3": @1000, @"iPhone17,4": @1000,
            @"iPhone17,1": @1000, @"iPhone17,2": @1000,
        };
    });
    return profiles[model].doubleValue;
}

static NSDictionary *INSReadBattmanSnapshot(void) {
    NSMutableDictionary *snapshot = [NSMutableDictionary dictionary];
    uint64_t state = 0;
    snapshot[@"sun"] = INSReadNotify("com.apple.system.thermalsunlightstate", &state) ? @(state == 100) : @NO;
    NSInteger pressure = 0;
    BOOL pressureKnown = NO;
    const char *const *pressureName = (const char *const *)dlsym(RTLD_DEFAULT, "kOSThermalNotificationPressureLevelName");
    if (pressureName && *pressureName) pressureKnown = INSReadNotify(*pressureName, &state);
    if (!pressureKnown) pressureKnown = INSReadNotify("com.apple.system.thermalpressurelevel", &state);
    if (!pressureKnown) pressureKnown = INSReadNotify("com.apple.system.thermalpressure", &state);
    if (pressureKnown) pressure = state == 0 ? 0 : state < 10 ? (NSInteger)state + 1 : (NSInteger)(state / 10);
    snapshot[@"pressure"] = @(MAX(0, MIN(5, pressure)));
    NSInteger notification = 0;
    const char *const *notificationName = (const char *const *)dlsym(RTLD_DEFAULT, "kOSThermalNotificationName");
    if (notificationName && *notificationName && INSReadNotify(*notificationName, &state)) notification = (NSInteger)state;
    snapshot[@"notification"] = @(MAX(0, MIN(5, notification)));

    NSBundle *brightnessBundle = [NSBundle bundleWithIdentifier:@"com.apple.corebrightness"];
    if (!brightnessBundle) brightnessBundle = [NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/CoreBrightness.framework"];
    if (brightnessBundle && !brightnessBundle.loaded) [brightnessBundle loadAndReturnError:NULL];
    Class clientClass = [brightnessBundle classNamed:@"BrightnessSystemClient"] ?: NSClassFromString(@"BrightnessSystemClient");
    id client = clientClass ? [clientClass new] : nil;
    NSDictionary *limits = nil;
    NSDictionary *brightness = nil;
    SEL copyProperty = sel_registerName("copyPropertyForKey:");
    if ([client respondsToSelector:copyProperty]) {
        id (*sendObject)(id, SEL, id) = (id (*)(id, SEL, id))objc_msgSend;
        limits = sendObject(client, copyProperty, @"VirtualBrightnessLimits");
        brightness = sendObject(client, copyProperty, @"DisplayBrightness");
    }
    snapshot[@"model"] = INSDeviceModelIdentifier();
    snapshot[@"physicalMaxNits"] = @(INSKnownPhysicalMaxNits(snapshot[@"model"]));
    snapshot[@"limits"] = limits ?: @{};
    snapshot[@"brightness"] = brightness ?: @{};
    id display = nil;
    id mode = nil;
    Class displayClass = NSClassFromString(@"CADisplay");
    SEL mainDisplay = sel_registerName("mainDisplay");
    if ([displayClass respondsToSelector:mainDisplay]) display = ((id (*)(id, SEL))objc_msgSend)(displayClass, mainDisplay);
    UIScreen *screen = UIScreen.mainScreen;
    CGSize pixels = CGSizeMake(screen.bounds.size.width * screen.scale, screen.bounds.size.height * screen.scale);
    SEL currentMode = sel_registerName("currentMode");
    if ([display respondsToSelector:currentMode]) mode = ((id (*)(id, SEL))objc_msgSend)(display, currentMode);
    SEL pixelSize = sel_registerName("pixelSize");
    if ([mode respondsToSelector:pixelSize]) pixels = ((CGSize (*)(id, SEL))objc_msgSend)(mode, pixelSize);
    snapshot[@"resolution"] = [NSString stringWithFormat:@"%.0f × %.0f", pixels.width, pixels.height];

    NSString *gamutText = nil;
    SEL modeGamut = sel_registerName("colorGamut");
    id modeGamutValue = [mode respondsToSelector:modeGamut] ? ((id (*)(id, SEL))objc_msgSend)(mode, modeGamut) : nil;
    if ([modeGamutValue isKindOfClass:NSString.class]) {
        NSString *modeGamutText = [(NSString *)modeGamutValue lowercaseString];
        if ([modeGamutText containsString:@"p3"]) gamutText = @"P3";
        else if ([modeGamutText containsString:@"srgb"]) gamutText = @"sRGB";
        else gamutText = modeGamutValue;
    }
    SEL displayGamut = sel_registerName("colorGamut");
    NSInteger displayGamutValue = [display respondsToSelector:displayGamut] ? ((NSInteger (*)(id, SEL))objc_msgSend)(display, displayGamut) : -1;
    if (!gamutText.length && displayGamutValue >= 0) gamutText = displayGamutValue == UIDisplayGamutP3 ? @"P3" : @"sRGB";
    snapshot[@"gamut"] = gamutText.length ? gamutText : @"sRGB";

    double refreshRate = 0;
    SEL modeRefresh = sel_registerName("refreshRate");
    if ([mode respondsToSelector:modeRefresh]) refreshRate = ((CGFloat (*)(id, SEL))objc_msgSend)(mode, modeRefresh);
    if (refreshRate <= 1 && [display respondsToSelector:modeRefresh]) {
        double displayRate = ((CGFloat (*)(id, SEL))objc_msgSend)(display, modeRefresh);
        refreshRate = displayRate > 1 ? displayRate : (displayRate > 0 ? 1.0 / displayRate : 0);
    }
    snapshot[@"refreshRate"] = refreshRate > 1 ? [NSString stringWithFormat:@"%.2f Hz", refreshRate] : @"未知";

    SEL modeBitDepth = sel_registerName("bitDepth");
    NSUInteger bitDepth = [mode respondsToSelector:modeBitDepth] ? ((NSUInteger (*)(id, SEL))objc_msgSend)(mode, modeBitDepth) : 0;
    snapshot[@"colorDepth"] = bitDepth > 0 ? [NSString stringWithFormat:@"%lu 位", (unsigned long)bitDepth] : @"未知";

    BOOL alsSupported = NO;
    SEL alsSelector = sel_registerName("isAlsSupported");
    if ([client respondsToSelector:alsSelector]) alsSupported = ((BOOL (*)(id, SEL))objc_msgSend)(client, alsSelector);
    snapshot[@"ambientLightSensor"] = [client respondsToSelector:alsSelector] ? (alsSupported ? @"是" : @"否") : @"未知";

    snapshot[@"temperature"] = @"未知";
    snapshot[@"backend"] = INSIsDCPBacklight() ? @"DCP" : @"标准";
    NSString *panel = INSPanelIDFromRegistry();
    snapshot[@"panel"] = panel;
    return snapshot;
}

@implementation INSBattmanInfoController

- (instancetype)init {
    self = [super init];
    if (self) { _dimEnabled = YES; _edrEnabled = YES; }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"主屏幕";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.navigationItem.leftBarButtonItem = nil;
    self.navigationItem.hidesBackButton = NO;
    self.navigationItem.rightBarButtonItem = nil;
    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleInsetGrouped];
    self.tableView.delegate = self;
    self.tableView.dataSource = self;
    self.tableView.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.separatorColor = UIColor.systemGray5Color;
    self.tableView.separatorInset = UIEdgeInsetsMake(0, 16, 0, 16);
    self.tableView.estimatedRowHeight = 48;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    if (@available(iOS 15.0, *)) self.tableView.sectionHeaderTopPadding = 0;
    [self.view addSubview:self.tableView];
    [self _refreshData];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    UIGestureRecognizer *popGesture = self.navigationController.interactivePopGestureRecognizer;
    popGesture.enabled = self.navigationController.viewControllers.count > 1;
    popGesture.delegate = nil;
    [self _startLiveRefresh];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.liveRefreshTimer invalidate];
    self.liveRefreshTimer = nil;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.tableView.frame = self.view.bounds;
    self.tableView.scrollIndicatorInsets = UIEdgeInsetsZero;
}

- (void)_backToRoot { [self.navigationController popViewControllerAnimated:YES]; }

- (void)_startLiveRefresh {
    [self.liveRefreshTimer invalidate];
    self.liveRefreshTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self selector:@selector(_refreshData) userInfo:nil repeats:YES];
    [self _refreshData];
}

- (void)_refreshData {
    if (self.snapshotRefreshInFlight) return;
    self.snapshotRefreshInFlight = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *snapshot = INSReadBattmanSnapshot();
        dispatch_async(dispatch_get_main_queue(), ^{
            self.snapshotRefreshInFlight = NO;
            BOOL thermalChanged = self.sunExposure != [snapshot[@"sun"] boolValue] || self.thermalPressure != [snapshot[@"pressure"] integerValue] || self.thermalNotificationLevel != [snapshot[@"notification"] integerValue];
            BOOL displayChanged = ![self.hardwareTemperature isEqualToString:snapshot[@"temperature"] ?: @"未知"] || ![self.resolution isEqualToString:snapshot[@"resolution"] ?: @"未知"] || ![self.colorGamut isEqualToString:snapshot[@"gamut"] ?: @"未知"] || ![self.brightnessBackend isEqualToString:snapshot[@"backend"] ?: @"未知"] || ![self.deviceID isEqualToString:snapshot[@"panel"] ?: @"未知"] || ![self.ambientLightSensor isEqualToString:snapshot[@"ambientLightSensor"] ?: @"未知"] || ![self.refreshRate isEqualToString:snapshot[@"refreshRate"] ?: @"未知"] || ![self.colorDepth isEqualToString:snapshot[@"colorDepth"] ?: @"未知"];
            self.sunExposure = [snapshot[@"sun"] boolValue];
            self.thermalPressure = [snapshot[@"pressure"] integerValue];
            self.thermalNotificationLevel = [snapshot[@"notification"] integerValue];
            NSDictionary *limits = snapshot[@"limits"];
            NSDictionary *brightness = snapshot[@"brightness"];
            self.brightnessSlider = MAX(0, MIN(1, INSNumber(brightness[@"Brightness"], UIScreen.mainScreen.brightness)));
            self.minNits = INSNumber(limits[@"HardwareAccessibleMinNits"], 2);
            CGFloat profileMaxNits = [snapshot[@"physicalMaxNits"] doubleValue];
            CGFloat reportedMaxNits = INSNumber(limits[@"HardwareAccessibleMaxNits"], 1200);
            self.maxNits = profileMaxNits > 0 ? profileMaxNits : reportedMaxNits;
            if (self.maxNits <= self.minNits) self.maxNits = reportedMaxNits;
            CGFloat reportedUserMax = INSNumber(limits[@"UserAccessibleMaxNits"], self.maxNits * 0.88);
            self.brightnessLimitNits = profileMaxNits > 0 ? MIN(reportedUserMax, profileMaxNits) : reportedUserMax;
            self.dimMinNits = INSNumber(limits[@"MinNitsAccessibleWithDigitalDimming"], self.minNits);
            self.currentNits = INSNumber(brightness[@"Nits"], -1);
            self.currentNitsPhysical = INSNumber(brightness[@"NitsPhysical"], self.currentNits);
            self.dimEnabled = [limits[@"DigitalDimmingSupported"] boolValue];
            self.edrEnabled = [limits[@"ExtrabrightEDRSupported"] boolValue];
            self.hardwareTemperature = snapshot[@"temperature"] ?: @"未知";
            self.brightnessBackend = snapshot[@"backend"] ?: @"未知";
            self.deviceID = snapshot[@"panel"] ?: @"未知";
            self.ambientLightSensor = snapshot[@"ambientLightSensor"] ?: @"未知";
            self.refreshRate = snapshot[@"refreshRate"] ?: @"未知";
            self.colorDepth = snapshot[@"colorDepth"] ?: @"未知";
            self.resolution = snapshot[@"resolution"] ?: @"未知";
            self.colorGamut = snapshot[@"gamut"] ?: @"未知";
            if (self.isViewLoaded) {
                if (thermalChanged) [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationNone];
                if (displayChanged) [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:2] withRowAnimation:UITableViewRowAnimationNone];
                INSBattmanVirtBriCardCell *card = self.brightnessCard;
                if (card) {
                    card.brightnessPercentage = self.brightnessSlider;
                    card.currentNits = self.currentNits;
                    card.currentNitsPhysical = self.currentNitsPhysical;
                    card.digitalDimmingSupported = self.dimEnabled;
                    card.extrabrightEDRSupported = self.edrEnabled;
                    card.hardwareAccessibleMaxNits = (NSInteger)llround(self.maxNits);
                    card.hardwareAccessibleMinNits = (NSInteger)llround(self.minNits);
                    card.minNitsAccessibleWithDigitalDimming = (NSInteger)llround(self.dimMinNits);
                    card.userAccessibleMaxNits = (NSInteger)llround(self.brightnessLimitNits);
                }
            }
        });
    });
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 3; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return section == 0 ? 3 : section == 1 ? 1 : 8; }
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section { return section == 0 ? @"温控信息" : section == 1 ? @"主屏幕亮度" : @"参数（基本）"; }
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section { return section == 1 ? @"这些限制通常由硬件定义，并由亮度系统返回。" : section == 2 ? @"这些参数来自系统图形层；显示内容经 CoreAnimation 和 backboardd 合成后才到达硬件，因此显示值可能只是估算值。" : nil; }
- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath { return UITableViewAutomaticDimension; }

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 1) {
        INSBattmanVirtBriCardCell *card = [[INSBattmanVirtBriCardCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        card.brightnessPercentage = self.brightnessSlider;
        card.currentNits = self.currentNits;
        card.currentNitsPhysical = self.currentNitsPhysical;
        card.digitalDimmingSupported = self.dimEnabled;
        card.extrabrightEDRSupported = self.edrEnabled;
        card.hardwareAccessibleMaxNits = (NSInteger)llround(self.maxNits);
        card.hardwareAccessibleMinNits = (NSInteger)llround(self.minNits);
        card.minNitsAccessibleWithDigitalDimming = (NSInteger)llround(self.dimMinNits);
        card.userAccessibleMaxNits = (NSInteger)llround(self.brightnessLimitNits);
        self.brightnessCard = card;
        return card;
    }
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    if (indexPath.section == 0) [self _configureThermalCell:cell row:indexPath.row];
    else [self _configureParamCell:cell row:indexPath.row];
    return cell;
}

- (void)_configureThermalCell:(UITableViewCell *)cell row:(NSInteger)row {
    UILabel *title = [UILabel new];
    title.font = [UIFont systemFontOfSize:15];
    UILabel *value = [UILabel new];
    value.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    value.textAlignment = NSTextAlignmentRight;
    UIView *dot = [UIView new];
    dot.layer.cornerRadius = 4;
    if (row == 0) {
        title.text = @"阳光暴晒"; value.text = self.sunExposure ? @"是" : @"否";
        dot.backgroundColor = self.sunExposure ? UIColor.systemOrangeColor : UIColor.systemGreenColor;
    } else if (row == 1) {
        title.text = @"温控压力"; value.text = self.thermalPressure == 0 ? @"正常" : self.thermalPressure < 3 ? @"警告" : @"过载";
        dot.backgroundColor = self.thermalPressure == 0 ? UIColor.systemGreenColor : self.thermalPressure < 3 ? UIColor.systemOrangeColor : UIColor.systemRedColor;
    } else {
        title.text = @"温控通知等级"; value.text = self.thermalNotificationLevel == 0 ? @"正常 (0)" : [NSString stringWithFormat:@"等级%ld", (long)self.thermalNotificationLevel];
        dot.backgroundColor = self.thermalNotificationLevel == 0 ? UIColor.systemGreenColor : self.thermalNotificationLevel < 3 ? UIColor.systemOrangeColor : UIColor.systemRedColor;
    }
    for (UIView *view in @[title, value, dot]) { view.translatesAutoresizingMaskIntoConstraints = NO; [cell.contentView addSubview:view]; }
    [NSLayoutConstraint activateConstraints:@[
        [title.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16], [title.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
        [dot.trailingAnchor constraintEqualToAnchor:value.leadingAnchor constant:-8], [dot.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor], [dot.widthAnchor constraintEqualToConstant:8], [dot.heightAnchor constraintEqualToConstant:8],
        [value.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16], [value.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor]
    ]];
}

- (void)_configureParamCell:(UITableViewCell *)cell row:(NSInteger)row {
    NSArray *titles = @[@"亮度后端", @"ID", @"环境光传感器", @"刷新率", @"色彩深度", @"屏幕硬件温度", @"分辨率", @"色域"];
    NSArray *values = @[self.brightnessBackend ?: @"未知", self.deviceID ?: @"未知", self.ambientLightSensor ?: @"未知", self.refreshRate ?: @"未知", self.colorDepth ?: @"未知", self.hardwareTemperature ?: @"未知", self.resolution ?: @"未知", self.colorGamut ?: @"未知"];
    UILabel *title = [UILabel new];
    title.text = titles[row];
    title.font = [UIFont systemFontOfSize:15];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:title];

    if (row == 1 && self.deviceID.length && ![self.deviceID isEqualToString:@"未知"]) {
        UIScrollView *scroll = [UIScrollView new];
        scroll.translatesAutoresizingMaskIntoConstraints = NO;
        scroll.showsHorizontalScrollIndicator = NO;
        scroll.showsVerticalScrollIndicator = NO;
        scroll.directionalLockEnabled = YES;
        scroll.alwaysBounceHorizontal = YES;
        scroll.delaysContentTouches = NO;

        UILabel *value = [UILabel new];
        value.translatesAutoresizingMaskIntoConstraints = NO;
        value.text = values[row];
        value.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        value.textColor = UIColor.secondaryLabelColor;
        value.textAlignment = NSTextAlignmentLeft;
        value.numberOfLines = 1;
        value.adjustsFontSizeToFitWidth = NO;
        [scroll addSubview:value];
        [cell.contentView addSubview:scroll];

        [NSLayoutConstraint activateConstraints:@[
            [title.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
            [title.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
            [scroll.leadingAnchor constraintEqualToAnchor:title.trailingAnchor constant:12],
            [scroll.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
            [scroll.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
            [scroll.heightAnchor constraintEqualToConstant:44],
            [value.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
            [value.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
            [value.centerYAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.centerYAnchor],
            [value.heightAnchor constraintEqualToConstant:22]
        ]];
        return;
    }

    UILabel *value = [UILabel new];
    value.translatesAutoresizingMaskIntoConstraints = NO;
    value.text = values[row];
    value.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    value.textColor = UIColor.secondaryLabelColor;
    value.textAlignment = NSTextAlignmentRight;
    value.adjustsFontSizeToFitWidth = YES;
    value.minimumScaleFactor = 0.62;
    [cell.contentView addSubview:value];
    [NSLayoutConstraint activateConstraints:@[
        [title.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
        [title.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
        [value.leadingAnchor constraintGreaterThanOrEqualToAnchor:title.trailingAnchor constant:12],
        [value.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
        [value.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor]
    ]];
}

- (void)_toggleDim:(UIButton *)sender { }
- (void)_toggleEDR:(UIButton *)sender { }

@end
