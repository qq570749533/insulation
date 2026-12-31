// insulation-extras | SmartBatteryAPI 智能停充守护（root LaunchDaemon）
// 电量到达阈值 → PredictiveChargingInhibit 停充 + ExternalConnected 禁流；
// 掉到 stopLevel-5 以下 → 先恢复输入再解停充（ChargeLimiter 顺序）。
#import "../include/INSBase.h"
#include <IOKit/IOKitLib.h>
#include <notify.h>
#include <os/log.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#define kINSMasterPort MACH_PORT_NULL
// SDK 把这两个符号标成 iOS 不可用，但符号本身在 IOKit 里确实存在；
// 用 __asm 改名绕过可用性检查（与 CPUthermal 的充电工具同一做法）。
extern kern_return_t INSRegistrySetCFProperties(io_registry_entry_t, CFTypeRef)
    __asm("_IORegistryEntrySetCFProperties");
extern kern_return_t INSRegistrySetCFProperty(io_registry_entry_t, CFStringRef, CFTypeRef)
    __asm("_IORegistryEntrySetCFProperty");

static os_log_t INSChargeLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("com.be-huge.insulation-extras", "charge"); });
    return log;
}

static BOOL gOwnsInhibit = NO;
static BOOL gOwnsInflowDisable = NO;
static BOOL gOwnershipPreferSmart = YES;
static int gNotifyToken = 0;
static int gCutoffToken = 0;

static void INSSaveOwnership(void) {
    NSMutableDictionary *prefs = INSReadPrefs();
    if (!prefs || prefs.count == 0) return;
    if (gOwnsInhibit) prefs[S("__smartChargeOwnsInhibit")] = @YES;
    else [prefs removeObjectForKey:S("__smartChargeOwnsInhibit")];
    if (gOwnsInflowDisable) prefs[S("__smartChargeOwnsInflowDisable")] = @YES;
    else [prefs removeObjectForKey:S("__smartChargeOwnsInflowDisable")];
    if (gOwnsInhibit || gOwnsInflowDisable) prefs[S("__smartChargeOwnershipPreferSmart")] = @(gOwnershipPreferSmart);
    else [prefs removeObjectForKey:S("__smartChargeOwnershipPreferSmart")];
    INSWritePrefs(prefs);
}

static void INSLoadOwnership(void) {
    NSDictionary *prefs = INSReadPrefs();
    gOwnsInhibit = [prefs[S("__smartChargeOwnsInhibit")] boolValue];
    gOwnsInflowDisable = [prefs[S("__smartChargeOwnsInflowDisable")] boolValue];
    id source = prefs[S("__smartChargeOwnershipPreferSmart")];
    gOwnershipPreferSmart = [source respondsToSelector:@selector(boolValue)] ? [source boolValue] : YES;
}

static io_service_t INSBatteryService(BOOL preferSmart) {
    io_service_t service = IO_OBJECT_NULL;
    if (preferSmart) service = IOServiceGetMatchingService(kINSMasterPort, IOServiceMatching("AppleSmartBattery"));
    if (service == IO_OBJECT_NULL) service = IOServiceGetMatchingService(kINSMasterPort, IOServiceMatching("IOPMPowerSource"));
    if (service == IO_OBJECT_NULL && !preferSmart)
        service = IOServiceGetMatchingService(kINSMasterPort, IOServiceMatching("AppleSmartBattery"));
    return service;
}

static NSDictionary *INSBatteryProperties(io_service_t service) {
    if (service == IO_OBJECT_NULL) return nil;
    CFMutableDictionaryRef raw = NULL;
    if (IORegistryEntryCreateCFProperties(service, &raw, kCFAllocatorDefault, 0) != KERN_SUCCESS || !raw) return nil;
    return CFBridgingRelease(raw);
}

static BOOL INSAdapterConnected(NSDictionary *properties) {
    NSDictionary *adapter = [properties[S("AdapterDetails")] isKindOfClass:[NSDictionary class]]
        ? properties[S("AdapterDetails")] : nil;
    NSString *description = [adapter[S("Description")] isKindOfClass:[NSString class]]
        ? adapter[S("Description")] : nil;
    if (adapter.count && ![description isEqualToString:S("batt")]) return YES;
    return [properties[S("ExternalConnected")] boolValue] || [properties[S("ExternalChargeCapable")] boolValue];
}

static BOOL INSSetProperties(BOOL preferSmart, NSDictionary *properties) {
    io_service_t service = INSBatteryService(preferSmart);
    if (service == IO_OBJECT_NULL) return NO;
    kern_return_t result = INSRegistrySetCFProperties(service, (__bridge CFTypeRef)properties);
    IOObjectRelease(service);
    return result == KERN_SUCCESS;
}

static BOOL INSSetChargeInhibited(BOOL preferSmart, BOOL inhibited) {
    BOOL ok = INSSetProperties(preferSmart, @{S("PredictiveChargingInhibit"): @(inhibited)});
    if (ok) {
        if (inhibited) gOwnershipPreferSmart = preferSmart;
        gOwnsInhibit = inhibited;
        INSSaveOwnership();
    }
    return ok;
}

static BOOL INSSetInflowEnabled(BOOL preferSmart, BOOL enabled) {
    BOOL ok = INSSetProperties(preferSmart, @{S("ExternalConnected"): @(enabled)});
    if (ok) {
        if (!enabled) gOwnershipPreferSmart = preferSmart;
        gOwnsInflowDisable = !enabled;
        INSSaveOwnership();
    }
    return ok;
}

static void INSRestoreOwnedState(void) {
    BOOL preferSmart = gOwnershipPreferSmart;
    if (gOwnsInflowDisable) INSSetInflowEnabled(preferSmart, YES);
    if (gOwnsInhibit) INSSetChargeInhibited(preferSmart, NO);
}

static void INSPublishCutoff(BOOL cut) {
    if (gCutoffToken == 0) return;
    notify_set_state(gCutoffToken, cut ? 1 : 0);
    notify_post(kINSNotifChargeCut);
}

static void INSEvaluateBattery(void) {
    NSDictionary *prefs = INSReadPrefs();
    BOOL enabled = INSPrefBool(prefs, S(kINSKeySmartCharge), NO);
    BOOL preferSmart = INSPrefBool(prefs, S("smartChargeUseSmartBatteryAPI"), YES);
    BOOL disableInflow = INSPrefBool(prefs, S("smartChargeDisableInflow"), YES);
    if ((gOwnsInhibit || gOwnsInflowDisable) && preferSmart != gOwnershipPreferSmart) INSRestoreOwnedState();
    if (!enabled) { INSRestoreOwnedState(); INSPublishCutoff(NO); return; }

    io_service_t service = INSBatteryService(preferSmart);
    NSDictionary *properties = INSBatteryProperties(service);
    if (!properties) {
        if (service != IO_OBJECT_NULL) IOObjectRelease(service);
        return;
    }
    NSInteger stopLevel = MAX(50, MIN(100, INSPrefInteger(prefs, S(kINSKeyStopLevel), 80)));
    NSInteger resumeLevel = MAX(5, stopLevel - 5);
    NSInteger capacity = INSPrefInteger(properties, S("CurrentCapacity"), -1);
    BOOL connected = INSAdapterConnected(properties);
    IOObjectRelease(service);

    if (capacity < 0 || !connected) return;
    if (capacity >= stopLevel) {
        if (!gOwnsInhibit) INSSetChargeInhibited(preferSmart, YES);
        if (disableInflow && !gOwnsInflowDisable) INSSetInflowEnabled(preferSmart, NO);
        if (!disableInflow && gOwnsInflowDisable) INSSetInflowEnabled(preferSmart, YES);
        os_log(INSChargeLog(), "cutoff stop=%ld capacity=%ld inhibit=%d inflowOff=%d",
               (long)stopLevel, (long)capacity, gOwnsInhibit, gOwnsInflowDisable);
        INSPublishCutoff(YES);
    } else if (capacity <= resumeLevel) {
        if (gOwnsInflowDisable) INSSetInflowEnabled(preferSmart, YES);
        if (gOwnsInhibit) INSSetChargeInhibited(preferSmart, NO);
        os_log(INSChargeLog(), "cutoff resumed stop=%ld capacity=%ld", (long)stopLevel, (long)capacity);
        INSPublishCutoff(NO);
    }
}

static BOOL INSResetCharging(void) {
    INSRestoreOwnedState();
    INSPublishCutoff(NO);
    return !gOwnsInhibit && !gOwnsInflowDisable;
}

static void INSSignalHandler(int signalNumber) {
    (void)signalNumber;
    INSResetCharging();
    _exit(0);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        notify_register_check(kINSNotifChargeCut, &gCutoffToken);
        INSLoadOwnership();
        if (argc > 1 && strcmp(argv[1], "reset") == 0) return INSResetCharging() ? 0 : 2;
        signal(SIGTERM, INSSignalHandler);
        signal(SIGINT, INSSignalHandler);
        signal(SIGHUP, INSSignalHandler);
        notify_register_dispatch(kINSNotifSettings, &gNotifyToken, dispatch_get_main_queue(), ^(int token) {
            (void)token;
            @autoreleasepool { INSEvaluateBattery(); }
        });
        [NSTimer scheduledTimerWithTimeInterval:15.0 repeats:YES block:^(__unused NSTimer *timer) {
            @autoreleasepool { INSEvaluateBattery(); }
        }];
        INSEvaluateBattery();
        [[NSRunLoop mainRunLoop] run];
    }
    return 0;
}
