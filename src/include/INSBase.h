// insulation-extras | shared runtime helpers
// 注入进程内使用：不依赖 substrate 头，不依赖 Theos 宏。
#pragma once

#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <notify.h>
#include <dlfcn.h>
#include <string.h>
#include <stdio.h>
#include <stdarg.h>
#include <time.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdlib.h>
#include <sys/file.h>
#include <sys/stat.h>

// roothide 重映射下 ObjC 字符串常量的 __cfstring 内部指针存在风险，
// 注入侧统一用 C 字符串构造（CPUthermal 面板同样的约定）。
#define S(str) ([NSString stringWithUTF8String:(str)])

#define INS_LOG(fmt, ...) NSLog(@"[insulation-extras] " fmt, ##__VA_ARGS__)

// ---------------------------------------------------------------- 偏好键
// 与 CPUthermal 三件套同名的键（用户可见语义一致），域为本插件自有。
#define kINSKeyFaceDown        "lockWhenFaceDown"
#define kINSKeyBatteryWarn     "suppressBatteryServiceWarnings"

static const char *kINSNotifSettings   = "com.be-huge.insulation-extras/settingsChanged";
static const char *kINSPrefFileName    = "com.be-huge.insulation-extras.plist";
static const char *kINSLogMarker       = "[insulation-extras] loaded";

// ---------------------------------------------------------------- jbroot
// rootless 的 /var/jb 是真目录；roothide 的 /var/jb 是「指向 / 的软链」，不能用它当根。
static inline BOOL INSJailbreakRootLooksValid(NSString *root) {
    if (!root.length) return NO;
    NSFileManager *manager = [NSFileManager defaultManager];
    BOOL isDirectory = NO;
    if (![manager fileExistsAtPath:root isDirectory:&isDirectory] || !isDirectory) return NO;
    NSDictionary *attributes = [manager attributesOfItemAtPath:root error:NULL];
    if ([attributes[NSFileType] isEqual:NSFileTypeSymbolicLink]) return NO;
    return [manager fileExistsAtPath:[root stringByAppendingPathComponent:@"usr/lib/TweakInject"]]
        || [manager fileExistsAtPath:[root stringByAppendingPathComponent:@"Library/MobileSubstrate/DynamicLibraries"]];
}

static inline NSString *INSJailbreakRoot(void) {
    static NSString *cached = nil;
    // 只缓存成功结果：首次解析失败（沙盒扫不到/路径不含 .jbroot-）时
    // dispatch_once 会把 nil 缓存终身，本进程偏好读写全部静默失效。
    if (cached) return cached;
    @synchronized ([NSFileManager class]) {
        if (cached) return cached;
        Dl_info info;
        if (dladdr((const void *)&cached, &info) && info.dli_fname != NULL) {
            NSString *path = [NSString stringWithUTF8String:info.dli_fname];
            NSArray *parts = path.length ? [path componentsSeparatedByString:@"/"] : @[];
            for (NSUInteger i = 0; i < parts.count; i++) {
                if ([parts[i] hasPrefix:@".jbroot-"]) {
                    cached = [[parts subarrayWithRange:NSMakeRange(0, i + 1)] componentsJoinedByString:@"/"];
                    return cached;
                }
            }
        }
        // 从别处被 dlopen 进来（没带 .jbroot- 路径）时退回扫描隐根目录：
        // roothide 每次重新越狱都会换 UUID，所以运行时扫，绝不硬编码。
        NSFileManager *manager = [NSFileManager defaultManager];
        NSMutableArray<NSString *> *roots = [NSMutableArray array];
        for (NSString *candidate in [manager contentsOfDirectoryAtPath:@"/var/containers/Bundle/Application" error:NULL]) {
            if (![candidate hasPrefix:@".jbroot-"]) continue;
            [roots addObject:[@"/var/containers/Bundle/Application" stringByAppendingPathComponent:candidate]];
        }
        for (NSString *root in roots) {
            if (INSJailbreakRootLooksValid(root)) { cached = root; return cached; }
        }
        // rootless：/var/jb 解析后以 .jbroot- 结尾（新版 roothide 把 /var/jb 指到真实根，
        // 那就是 /，解析失败）；纯 rootless 解析成 /var/jb/var/jb 之类也算不可用。
        NSString *resolved = [[@"/var/jb" stringByResolvingSymlinksInPath] stringByStandardizingPath];
        if ([resolved hasSuffix:@".jbroot"] || resolved.length <= 1) return cached;
        if ([resolved hasSuffix:@"/var/jb"]) resolved = @"/var/jb";
        if (INSJailbreakRootLooksValid(resolved)) cached = resolved;
    }
    return cached;
}

// 把 /var/mobile/... 之类的逻辑路径映射进越狱根；rootless 得到 /var/jb/...，
// roothide 得到 <jbroot>/...。与 Hello 120Hz 的路径模型完全一致。
static inline NSString *INSJailbreakPath(NSString *logicalPath) {
    if (![logicalPath hasPrefix:@"/"]) return nil;
    NSString *root = INSJailbreakRoot();
    if (!root.length) return nil;
    return [root stringByAppendingString:logicalPath];
}

// ---------------------------------------------------------------- 偏好文件
// 配置文件**只**放越狱根内的 var/mobile/Library/Preferences：
//   roothide → <jbroot>/var/mobile/Library/Preferences（其中 <jbroot> 动态变化，不能硬编码）
//   rootless → /var/jb/var/mobile/Library/Preferences
// 真实根的 /var/mobile/Library/Preferences 会被 Dopamine 的 var 清理（黑名单扫描）连带删除，
// 所以这里刻意不再回落到真实根：读、写、注入表都用同一个 INSJailbreakPath 解析结果，
// 各进程（SpringBoard / replayd / thermalmonitord / 守护 / 面板桥）拿到的是同一份文件。
static inline NSString *INSPrefsDirectory(void) {
    return INSJailbreakPath(@"/var/mobile/Library/Preferences");
}
static inline NSArray<NSString *> *INSAllPrefPaths(void) {
    NSString *dir = INSPrefsDirectory();
    NSString *path = dir.length ? [dir stringByAppendingPathComponent:S(kINSPrefFileName)] : nil;
    return path.length ? @[path] : @[];
}
// 同上（诊断日志）。返回值里永远只含越狱根内的路径。
static inline NSArray<NSString *> *INSAllDiagPaths(void) {
    NSString *dir = INSPrefsDirectory();
    NSString *path = dir.length ? [dir stringByAppendingPathComponent:@"com.be-huge.insulation-extras.log"] : nil;
    return path.length ? @[path] : @[];
}
// 偏好目录里**真实根旧副本**的位置：仅安装脚本与一次性迁移使用，运行期不再碰。
static inline NSString *INSLegacyPrefsDirectory(void) {
    return @"/var/mobile/Library/Preferences";
}

static inline NSDictionary *INSReadPrefsAtPath(NSString *path) {
    if (!path.length) return nil;
    id value = [NSDictionary dictionaryWithContentsOfFile:path];
    return [value isKindOfClass:[NSDictionary class]] ? value : nil;
}

static inline NSMutableDictionary *INSReadPrefs(void) {
    NSFileManager *manager = [NSFileManager defaultManager];
    NSMutableArray<NSDictionary *> *layers = [NSMutableArray arrayWithCapacity:2];
    NSMutableArray<NSNumber *> *stamps = [NSMutableArray arrayWithCapacity:2];
    for (NSString *path in INSAllPrefPaths()) {
        id value = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![value isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *attributes = [manager attributesOfItemAtPath:path error:NULL];
        NSTimeInterval stamp = attributes ? [attributes[NSFileModificationDate] timeIntervalSince1970] : 0;
        NSUInteger index = 0;
        while (index < stamps.count && stamps[index].doubleValue <= stamp) index++;
        [stamps insertObject:@(stamp) atIndex:index];
        [layers insertObject:value atIndex:index];
    }
    NSMutableDictionary *merged = [NSMutableDictionary dictionary];
    for (NSDictionary *layer in layers) [merged addEntriesFromDictionary:layer];
    return merged;
}

static inline BOOL INSWritePrefsAtPath(NSDictionary *prefs, NSString *path) {
    if (!path.length) return NO;
    NSString *directory = [path stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:prefs
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:&error];
    if (!data) return NO;
    if (![data writeToFile:path options:NSDataWritingAtomic error:&error]) return NO;
    const char *fsPath = path.fileSystemRepresentation;
    chmod(fsPath, 0644);
    if (geteuid() == 0) chown(fsPath, 501, 501);
    return YES;
}

static inline BOOL INSWritePrefs(NSDictionary *prefs) {
    if (![prefs isKindOfClass:[NSDictionary class]]) return NO;
    BOOL wrote = NO;
    for (NSString *path in INSAllPrefPaths()) wrote = INSWritePrefsAtPath(prefs, path) || wrote;
    return wrote;
}

// 原版 insulation.dylib 与它的设置面板都在写真实根的 Preferences（cfprefsd 也只认那里），
// 扩展面板改了这些键时，在越狱根里留一份同样的值：
//   * 注入进程读不到 cfprefsd 缓存（真实根被清理）时以这份镜像为准；
//   * 安装脚本把镜像搬回真实根，面板下次打开看到的仍是用户上次的选择。
// 原版域与本扩展域共用这里，文件名 = 域名 + .plist。
static inline NSString *INSMirrorPrefsPath(NSString *domain) {
    if (!domain.length) return nil;
    NSString *dir = INSPrefsDirectory();
    return dir.length ? [dir stringByAppendingPathComponent:[domain stringByAppendingString:@".plist"]] : nil;
}

// 镜像读值：缓存与真实根都没有时的兜底。nil 表示镜像里也没有这个键。
static inline id INSMirrorPrefValue(NSString *domain, NSString *key) {
    if (!key.length) return nil;
    return INSReadPrefsAtPath(INSMirrorPrefsPath(domain))[key];
}

// 把一个键（nil 表示删除）写进镜像；失败只返回 NO，不影响调用方原本的写入。
static inline BOOL INSMirrorSetPref(NSString *domain, NSString *key, id value) {
    NSString *path = INSMirrorPrefsPath(domain);
    if (!path.length || !key.length) return NO;
    NSMutableDictionary *mirror = [INSReadPrefsAtPath(path) mutableCopy];
    if (!mirror) mirror = [NSMutableDictionary dictionary];
    if (value) mirror[key] = value; else [mirror removeObjectForKey:key];
    return INSWritePrefsAtPath(mirror, path);
}

static inline BOOL INSSetPref(NSString *key, id value) {
    if (!key.length) return NO;
    NSMutableDictionary *prefs = INSReadPrefs();
    if (value) prefs[key] = value; else [prefs removeObjectForKey:key];
    return INSWritePrefs(prefs);
}

static inline BOOL INSPrefBool(NSDictionary *prefs, NSString *key, BOOL fallback) {
    id value = prefs[key];
    return [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : fallback;
}

static inline NSInteger INSPrefInteger(NSDictionary *prefs, NSString *key, NSInteger fallback) {
    id value = prefs[key];
    return [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : fallback;
}

static inline void INSPostSettingsChanged(void) {
    notify_post(kINSNotifSettings);
}

// ---------------------------------------------------------------- 进程识别
static inline BOOL INSProcessIs(NSString *name) {
    NSString *process = [NSProcessInfo processInfo].processName;
    return [process isEqualToString:name];
}

// ---------------------------------------------------------------- 运行时诊断
// iOS 不保留历史日志，注入进程里的「钩子到底装没装上」没法事后看。
// 这里把关键事实写成文本文件，落到越狱根内的偏好目录（见 INSPrefsDirectory），
// 安装后直接读文件即可定位。
//
// 有界追加：每次写入都在 flock 下查大小，超过 256 KB 就只保留尾部 128 KB
// （对齐到行首）再写新行。旧逻辑只在每个进程第一次写时检查一次，长驻
// 进程（SpringBoard/守护）之后一直追加，日志会无限累积（实测 216 KB 还在涨）。
// 多进程并发写同一文件靠 flock 串行化，轮转与追加在同一把锁内完成。
static inline void INSAppendBoundedLog(NSString *path, const char *bytes, size_t length) {
    if (!path.length || !bytes || !length) return;
    if (length > 8192) length = 8192;
    [[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    int fd = open(path.fileSystemRepresentation, O_RDWR | O_CREAT, 0644);
    if (fd < 0) return;
    flock(fd, LOCK_EX);
    struct stat st;
    off_t size = (fstat(fd, &st) == 0) ? st.st_size : 0;
    const off_t cap = 256 * 1024;
    const off_t keep = 128 * 1024;
    if (size + (off_t)length > cap && size > 0) {
        off_t tail = size < keep ? size : keep;
        char *buffer = (char *)malloc((size_t)tail);
        if (buffer) {
            ssize_t got = pread(fd, buffer, (size_t)tail, size - tail);
            if (got > 0) {
                // 对齐到第一行行首，免得留下半行。
                ssize_t start = 0;
                while (start < got && buffer[start] != '\n') start++;
                if (start < got) start++;
                if (start >= got) start = 0;
                ssize_t kept = got - start;
                ssize_t done = 0;
                while (done < kept) {
                    ssize_t wrote = pwrite(fd, buffer + start + done,
                                           (size_t)(kept - done), done);
                    if (wrote <= 0) break;
                    done += wrote;
                }
                if (done == kept && ftruncate(fd, kept) == 0) size = kept;
            }
            free(buffer);
        }
    }
    size_t done = 0;
    while (done < length) {
        ssize_t wrote = pwrite(fd, bytes + done, length - done, size + (off_t)done);
        if (wrote <= 0) break;
        done += (size_t)wrote;
    }
    flock(fd, LOCK_UN);
    close(fd);
    chmod(path.fileSystemRepresentation, 0644);
}

static inline void INSDiag(NSString *format, ...) {
    @autoreleasepool {
        va_list args;
        va_start(args, format);
        NSString *text = [[NSString alloc] initWithFormat:format arguments:args];
        va_end(args);
        if (!text) return;

        time_t now = time(NULL);
        struct tm parts;
        localtime_r(&now, &parts);
        NSString *process = [NSProcessInfo processInfo].processName ?: @"?";
        NSString *line = [NSString stringWithFormat:@"%02d:%02d:%02d [%@] %@\n",
                          parts.tm_hour, parts.tm_min, parts.tm_sec, process, text];

        const char *bytes = line.UTF8String;
        size_t length = bytes ? strlen(bytes) : 0;
        if (!length) return;
        for (NSString *path in INSAllDiagPaths()) {
            INSAppendBoundedLog(path, bytes, length);
        }
    }
}

// 每个进程只写一次的环境事实：越狱根、各候选偏好文件的可见性与 mtime、开关快照。
// 排查「开关明明打开却不生效」时，第一眼就能看出是读不到文件还是钩子没装。
static inline void INSLogProcessFacts(const char *module) {
    @autoreleasepool {
        NSString *root = INSJailbreakRoot();
        INSDiag(@"== %s 载入: jbroot=%s uid=%d", module,
                root.length ? root.UTF8String : "(none)", (int)getuid());

        NSFileManager *manager = [NSFileManager defaultManager];
        for (NSString *path in INSAllPrefPaths()) {
            NSDictionary *attributes = [manager attributesOfItemAtPath:path error:NULL];
            INSDiag(@"   prefs %s: %@", path.UTF8String,
                    attributes ? [NSString stringWithFormat:@"存在 %llu 字节 改于 %@",
                                  [attributes[NSFileSize] unsignedLongLongValue],
                                  attributes[NSFileModificationDate]]
                               : @"不可见");
        }
        NSDictionary *prefs = INSReadPrefs();
        INSDiag(@"   开关快照: faceDown=%d batteryWarn=%d (%lu 键)",
                INSPrefBool(prefs, S(kINSKeyFaceDown), NO),
                INSPrefBool(prefs, S(kINSKeyBatteryWarn), NO),
                (unsigned long)prefs.count);
    }
}
