#import "H120Preferences.h"
#import <CoreFoundation/CoreFoundation.h>
#include <notify.h>
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>
#include <string.h>
#include <errno.h>
#include <dlfcn.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/sysctl.h>
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
#include <roothide.h>
#else
#include <rootless.h>
#endif

NSString * const H120PreferencesDomain = @"cn.zqbb.fix120hz";
NSString * const H120PreferencesNotification = @"cn.zqbb.hello.120hz.notif";
NSString * const H120RestartReplaydNotification = @"cn.zqbb.hello.120hz.restartreplayd";
static NSString * const H120RestartBackboarddNotify = @"com.be-huge.insulation-extras.restart-backboardd";

BOOL H120RequestBackboardRestart(void) {
    // 用当前秒级时间戳作为 notify state：root 守护比对时间戳，只处理新请求。
    int token = 0;
    if (notify_register_check(H120RestartBackboarddNotify.UTF8String, &token) != NOTIFY_STATUS_OK) return NO;
    uint64_t stamp = (uint64_t)[NSDate date].timeIntervalSince1970;
    BOOL ok = notify_set_state(token, stamp) == NOTIFY_STATUS_OK;
    notify_post(H120RestartBackboarddNotify.UTF8String);
    notify_cancel(token);
    return ok;
}

BOOL H120RestartReplayd(void) {
    // sysctl KERN_PROC_ALL 枚举进程找 replayd，发 SIGTERM 让 launchd
    // 拉起新进程（新进程走 Dopamine spawn 注入）。沙盒拒绝时返回 NO。
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0 || !size) return NO;
    struct kinfo_proc *procs = (struct kinfo_proc *)malloc(size);
    if (!procs) return NO;
    BOOL sent = NO;
    if (sysctl(mib, 4, procs, &size, NULL, 0) == 0) {
        size_t count = size / sizeof(struct kinfo_proc);
        for (size_t i = 0; i < count; i++) {
            if (strcmp(procs[i].kp_proc.p_comm, "replayd") == 0 &&
                procs[i].kp_proc.p_pid > 1 && procs[i].kp_proc.p_pid != getpid()) {
                if (kill(procs[i].kp_proc.p_pid, SIGTERM) == 0) sent = YES;
            }
        }
    }
    free(procs);
    return sent;
}

NSString *H120JailbreakPath(NSString *logicalPath) {
    if (![logicalPath hasPrefix:@"/"] || [logicalPath containsString:@"/../"]) return nil;
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    NSString *resolved = jbroot(logicalPath);
#else
    NSString *resolved = ROOT_PATH_NS_VAR(logicalPath);
#endif
    if (!resolved.length || [resolved isEqualToString:logicalPath]) return nil;
    return resolved;
}

NSString *H120PreferencesPath(void) {
    return H120JailbreakPath(@"/var/mobile/Library/Preferences/cn.zqbb.fix120hz.plist");
}

NSDictionary *H120ReadPreferences(void) {
    NSString *path = H120PreferencesPath();
    if (!path) return @{};
    id value = [NSDictionary dictionaryWithContentsOfFile:path];
    return [value isKindOfClass:NSDictionary.class] ? value : @{};
}

static BOOL H120UpdatePreferences(NSDictionary *replacement, NSString *key, id value) {
    NSString *path = H120PreferencesPath();
    if (!path) return NO;
    NSFileManager *manager = NSFileManager.defaultManager;
    if (![manager createDirectoryAtPath:path.stringByDeletingLastPathComponent
          withIntermediateDirectories:YES attributes:nil error:nil]) return NO;
    NSString *lockPath = [path stringByAppendingString:@".lock"];
    int fd = open(lockPath.fileSystemRepresentation, O_CREAT | O_RDWR | O_NOFOLLOW, 0600);
    if (fd < 0) return NO;
    if (flock(fd, LOCK_EX) != 0) { close(fd); return NO; }
    NSMutableDictionary *preferences = replacement ? replacement.mutableCopy : H120ReadPreferences().mutableCopy;
    if (key) {
        if (value) preferences[key] = value;
        else [preferences removeObjectForKey:key];
    }
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:preferences
                  format:NSPropertyListBinaryFormat_v1_0 options:0 error:&error];
    BOOL success = data && [data writeToFile:path options:NSDataWritingAtomic error:&error];
    flock(fd, LOCK_UN);
    close(fd);
    if (success) H120PostPreferencesChanged();
    return success;
}

BOOL H120WritePreference(NSString *key, id value) {
    if (!key.length) return NO;
    return H120UpdatePreferences(nil, key, value);
}

BOOL H120ReplacePreferences(NSDictionary *preferences) {
    if (![preferences isKindOfClass:NSDictionary.class] ||
        ![NSPropertyListSerialization propertyList:preferences isValidForFormat:NSPropertyListBinaryFormat_v1_0]) return NO;
    return H120UpdatePreferences(preferences, nil, nil);
}

void H120PostPreferencesChanged(void) {
    notify_post(H120PreferencesNotification.UTF8String);
    CFNotificationCenterRef center = H120DistributedNotificationCenter();
    if (center) {
        id rate = H120ReadPreferences()[@"wantsFPS"] ?: @120;
        NSDictionary *info = @{@"action": @"rate", @"newRate": rate};
        CFNotificationCenterPostNotification(center, (__bridge CFStringRef)H120PreferencesNotification,
                                             NULL, (__bridge CFDictionaryRef)info, true);
    }
}

CFNotificationCenterRef H120DistributedNotificationCenter(void) {

    typedef CFNotificationCenterRef (*GetCenter)(void);
    static GetCenter getCenter = (GetCenter)dlsym(RTLD_DEFAULT, "CFNotificationCenterGetDistributedCenter");
    return getCenter ? getCenter() : NULL;
}

BOOL H120PreferencesFileReadable(void) {
    NSString *path = H120PreferencesPath();
    return path && access(path.fileSystemRepresentation, R_OK) == 0 &&
           [NSDictionary dictionaryWithContentsOfFile:path] != nil;
}

static int H120StateToken(const char *name) {
    // 每个名字一个 token，进程内缓存；notify state 是全局的，跨沙盒可达。
    static NSMutableDictionary *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ tokens = [[NSMutableDictionary alloc] init]; });
    @synchronized (tokens) {
        NSNumber *cached = tokens[@(name)];
        if (cached) return cached.intValue;
        int token = NOTIFY_TOKEN_INVALID;
        if (notify_register_check(name, &token) != NOTIFY_STATUS_OK) token = NOTIFY_TOKEN_INVALID;
        tokens[@(name)] = @(token);
        return token;
    }
}

void H120PublishSharedState(BOOL enabled, BOOL debugLog, BOOL cfrDuplicate, NSInteger fps) {
    int token = H120StateToken("cn.zqbb.hello.120hz.state");
    if (token == NOTIFY_TOKEN_INVALID) return;
    uint64_t value = (0x4831ULL << 48) | ((uint64_t)(fps & 0xff) << 8) |
                     (cfrDuplicate ? 4 : 0) | (debugLog ? 2 : 0) | (enabled ? 1 : 0);
    notify_set_state(token, value);
    notify_post("cn.zqbb.hello.120hz.state");
}

BOOL H120ReadSharedState(BOOL *enabled, BOOL *debugLog, BOOL *cfrDuplicate, NSInteger *fps) {
    int token = H120StateToken("cn.zqbb.hello.120hz.state");
    if (token == NOTIFY_TOKEN_INVALID) return NO;
    uint64_t value = 0;
    if (notify_get_state(token, &value) != NOTIFY_STATUS_OK) return NO;
    if ((value >> 48) != 0x4831ULL) return NO;
    if (enabled) *enabled = (value & 1) != 0;
    if (debugLog) *debugLog = (value & 2) != 0;
    if (cfrDuplicate) *cfrDuplicate = (value & 4) != 0;
    if (fps) *fps = (NSInteger)((value >> 8) & 0xff);
    return YES;
}

void H120PublishDiagnosticState(uint64_t value) {
    int token = H120StateToken("cn.zqbb.hello.120hz.diagstate");
    if (token == NOTIFY_TOKEN_INVALID) return;
    notify_set_state(token, value);
    notify_post("cn.zqbb.hello.120hz.diagstate");
}

uint64_t H120ReadDiagnosticState(void) {
    int token = H120StateToken("cn.zqbb.hello.120hz.diagstate");
    if (token == NOTIFY_TOKEN_INVALID) return 0;
    uint64_t value = 0;
    return notify_get_state(token, &value) == NOTIFY_STATUS_OK ? value : 0;
}

void H120PublishInjectionMarker(NSString *process, uint32_t hookMask) {
    if (!process.length) return;
    NSString *name = [@"cn.zqbb.hello.120hz.inject." stringByAppendingString:process];
    int token = H120StateToken(name.UTF8String);
    if (token == NOTIFY_TOKEN_INVALID) return;
    uint64_t stamp = (uint64_t)[NSDate date].timeIntervalSince1970 & 0xffffffffULL;
    uint64_t value = (0x4833ULL << 48) | ((uint64_t)(hookMask & 0xff) << 40) |
                     ((uint64_t)(getpid() & 0xff) << 32) | stamp;
    notify_set_state(token, value);
    notify_post(name.UTF8String);
}

uint64_t H120ReadInjectionMarker(NSString *process) {
    if (!process.length) return 0;
    NSString *name = [@"cn.zqbb.hello.120hz.inject." stringByAppendingString:process];
    int token = H120StateToken(name.UTF8String);
    if (token == NOTIFY_TOKEN_INVALID) return 0;
    uint64_t value = 0;
    return notify_get_state(token, &value) == NOTIFY_STATUS_OK ? value : 0;
}

static NSString *H120DiagnosticBaseName(NSString *process) {
    // 进程名只保留字母数字并转小写，防止奇怪进程名拼出越界路径。
    NSMutableString *safe = [NSMutableString string];
    for (NSUInteger i = 0; i < process.length; i++) {
        unichar c = [process characterAtIndex:i];
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9'))
            [safe appendFormat:@"%c", (char)c];
    }
    if (!safe.length) return @"cn.zqbb.fix120hz.recording-diagnostic.txt";
    return [NSString stringWithFormat:@"cn.zqbb.fix120hz.recording-diagnostic-%@.txt",
            safe.lowercaseString];
}

static NSArray<NSString *> *H120DiagnosticPathsForBaseName(NSString *name) {
    NSMutableArray *paths = [NSMutableArray array];
    NSString *jb = H120JailbreakPath([@"/var/mobile/Library/Preferences/" stringByAppendingString:name]);
    if (jb) [paths addObject:jb];
    NSString *real = [@"/var/mobile/Library/Preferences/" stringByAppendingString:name];
    if (![paths containsObject:real]) [paths addObject:real];
    NSString *caches = [@"/var/mobile/Library/Caches/" stringByAppendingString:name];
    if (![paths containsObject:caches]) [paths addObject:caches];
    NSString *media = [@"/var/mobile/Media/" stringByAppendingString:name];
    if (![paths containsObject:media]) [paths addObject:media];
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
    if (tmp && ![paths containsObject:tmp]) [paths addObject:tmp];
    return paths;
}

NSArray<NSString *> *H120DiagnosticPathsForProcess(NSString *process) {
    return H120DiagnosticPathsForBaseName(H120DiagnosticBaseName(process));
}

NSArray<NSString *> *H120DiagnosticPaths(void) {
    return H120DiagnosticPathsForProcess(NSProcessInfo.processInfo.processName);
}

NSArray<NSString *> *H120WriteDiagnosticText(NSString *text) {
    NSMutableArray *results = [NSMutableArray array];
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    for (NSString *path in H120DiagnosticPaths()) {
        // 非原子直写：原子写要在同目录建临时文件，replayd 沙盒可能只许写
        // 文件本身、不许写目录，那样每个候选路径都会失败且无从区分。
        int fd = open(path.fileSystemRepresentation, O_CREAT | O_WRONLY | O_TRUNC, 0644);
        BOOL ok = NO;
        NSString *errorText = nil;
        if (fd >= 0) {
            const uint8_t *bytes = (const uint8_t *)data.bytes;
            NSUInteger remaining = data.length;
            ok = YES;
            while (remaining > 0) {
                ssize_t written = write(fd, bytes, remaining);
                if (written <= 0) { ok = NO; break; }
                bytes += written;
                remaining -= (NSUInteger)written;
            }
            close(fd);
            if (!ok) errorText = [NSString stringWithUTF8String:strerror(errno)];
        } else {
            errorText = [NSString stringWithUTF8String:strerror(errno)];
        }
        [results addObject:[NSString stringWithFormat:@"%@: %@",
            path, ok ? @"ok" : (errorText ?: @"failed")]];
    }
    return results;
}

static NSString *H120ReadNewestDiagnosticAtPaths(NSArray<NSString *> *paths, NSString **pathOut) {
    NSString *best = nil;
    NSDate *bestDate = nil;
    NSString *bestPath = nil;
    for (NSString *path in paths) {
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
        NSDate *date = attrs[NSFileModificationDate];
        if (!date) continue;
        if (!bestDate || [date compare:bestDate] == NSOrderedDescending) {
            NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
            if (text.length) { best = text; bestDate = date; bestPath = path; }
        }
    }
    if (pathOut) *pathOut = bestPath;
    return best;
}

NSString *H120ReadDiagnosticForProcess(NSString *process, NSString **pathOut) {
    return H120ReadNewestDiagnosticAtPaths(H120DiagnosticPathsForProcess(process), pathOut);
}

NSString *H120ReadLatestDiagnostic(NSString **pathOut) {
    // replayd 的统计是验证 120fps 是否真生效的唯一依据，优先返回它。
    NSString *text = nil;
    NSString *path = nil;
    text = H120ReadDiagnosticForProcess(@"replayd", &path);
    if (text.length) { if (pathOut) *pathOut = path; return text; }
    text = H120ReadDiagnosticForProcess(@"SpringBoard", &path);
    if (text.length) { if (pathOut) *pathOut = path; return text; }
    // 兼容升级前旧版写的无后缀文件（内容里带进程名，页面自行展示）。
    return H120ReadNewestDiagnosticAtPaths(
        H120DiagnosticPathsForBaseName(@"cn.zqbb.fix120hz.recording-diagnostic.txt"), pathOut);
}
