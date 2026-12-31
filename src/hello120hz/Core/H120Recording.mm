#import "H120Recording.h"
#import "H120Runtime.h"
#import "../Shared/H120Preferences.h"
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <os/log.h>
#include <atomic>
#include <cstring>
#include <cstdint>
#include <ctime>
#include <unistd.h>

#if __has_feature(objc_arc)
#error Compile H120Recording.mm with -fno-objc-arc
#endif

// 录屏 120fps 修复说明：
// 1.2.3 真机仍只有 ~57fps。代码审查发现两个静默失效点：
// (a) hook 只在 dylib constructor 时装一次，但 replayd 里 ReplayKit/Fig 类
//     很可能尚未加载（NSClassFromString 为 nil），之后永不重试；
// (b) replayd 沙盒可能读不到偏好文件，featureEnabled 恒 false，gate 关闭。
// 本版：dyld add_image 回调 + 定时重试 + 主动 dlopen 相关框架后重试安装；
// 开关状态走 notify state 通道（见 H120Hooks/H120Preferences），读不到时
// replayd 内默认开启并在诊断里标明来源。同时把诊断摘要写到用户可达文件，
// 设置页可查看/复制；appendSampleBuffer 只计数统计帧间隔，不改数据。
// VFR 现实不变：静止画面平均 fps 低正常，不做帧复制造假。

namespace {
uint32_t installedHooks;
IMP originalCaptureFactory;
IMP originalWriterInputInit;
IMP originalAppendSampleBuffer;
IMP originalStartSession;
IMP originalMovieWriterSetup;
std::atomic<bool> sessionActive{false};
bool isReplayd = false;
bool isSpringBoard = false;
std::atomic<uint64_t> duplicateFrames{0};
NSMutableDictionary *stopOriginals = nil;
NSMutableArray *diagEvents = nil;
NSString *hookStatus[5] = {nil, nil, nil, nil, nil}; // capture/writer/append/start/setup

std::atomic<uint64_t> captureCalls{0}, writerCalls{0}, appendVideo{0}, appendOther{0};
std::atomic<uint64_t> appendNotReady{0}, appendFailed{0};
std::atomic<uint64_t> deltaBuckets[4]; // <=1/100, 1/100-1/70, 1/70-1/50, >1/50
std::atomic<double> lastPTS{-1}, firstPTS{-1}, minDelta{1e9}, maxDelta{0};
NSString *sessionStartText = nil, *sessionStopText = nil;
NSString *captureDetail = nil, *writerDetail = nil;

int32_t TargetFPS(void) {
    uint32_t fps = H120ConfiguredFPS();
    if (fps < 10) fps = 120;
    if (fps > 120) fps = 120;
    return (int32_t)fps;
}

NSString *NowText(void) {
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSString *s = [f stringFromDate:[NSDate date]];
    [f release];
    return s;
}

void DiagEvent(NSString *line) {
    @synchronized ([NSMethodSignature class]) {
        if (!diagEvents) diagEvents = [[NSMutableArray alloc] init];
        [diagEvents addObject:[NSString stringWithFormat:@"%@ %@", NowText(), line]];
        while (diagEvents.count > 100) [diagEvents removeObjectAtIndex:0];
    }
    if (H120DebugLogEnabled()) {
        static os_log_t log;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ log = os_log_create("cn.zqbb.fix120hz", "recording"); });
        os_log(log, "[h120-rec] %{public}s", line.UTF8String);
    }
}

const char *Unqualified(const char *type) {
    if (!type) return "";
    while (*type && std::strchr("rnNoORV", *type)) ++type;
    return type;
}
bool ExactType(const char *type, const char *expected) {
    return std::strcmp(Unqualified(type), expected) == 0;
}
bool ObjectType(const char *type) {
    type = Unqualified(type);
    return type[0] == '@' && (type[1] == '\0' || type[1] == '"');
}
bool BlockType(const char *type) { return ExactType(type, "@?"); }
bool BooleanType(const char *type) { return ExactType(type, "B") || ExactType(type, "c"); }
// 停止钩子只做原样转发（全部走整数寄存器），对象/block/整型参数都安全透传。
bool PassThroughType(const char *type) {
    return ObjectType(type) || BlockType(type) ||
           ExactType(type, "i") || ExactType(type, "I") ||
           ExactType(type, "q") || ExactType(type, "Q");
}
bool TimeType(const char *type) {
    return ExactType(type, "{?=qiIq}") || ExactType(type, "{CMTime=qiIq}");
}
NSMethodSignature *Signature(Class cls, SEL selector, bool classMethod) {
    if (!cls) return nil;
    Method method = classMethod ? class_getClassMethod(cls, selector)
                                : class_getInstanceMethod(cls, selector);
    const char *types = method ? method_getTypeEncoding(method) : nullptr;
    return types ? [NSMethodSignature signatureWithObjCTypes:types] : nil;
}
bool HasArguments(NSMethodSignature *signature, NSUInteger count) {
    return signature && signature.numberOfArguments == count;
}
NSString *EncodingOf(Class cls, SEL selector, bool classMethod) {
    if (!cls) return @"(class nil)";
    Method method = classMethod ? class_getClassMethod(cls, selector)
                                : class_getInstanceMethod(cls, selector);
    const char *types = method ? method_getTypeEncoding(method) : nullptr;
    return types ? @(types) : @"(method nil)";
}

bool RecordingGateActive(void) { return (isReplayd || isSpringBoard) && H120FeatureEnabled(); }

NSString *MethodList(Class cls, bool classMethods) {
    if (!cls) return @"(nil)";
    Class target = classMethods ? object_getClass(cls) : cls;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(target, &count);
    NSMutableArray *names = [NSMutableArray array];
    NSArray *keys = @[@"capture", @"session", @"writer", @"frame", @"interval",
                      @"vsync", @"start", @"stop", @"finish", @"record", @"option"];
    for (unsigned int i = 0; i < count && names.count < 80; i++) {
        NSString *name = @(sel_getName(method_getName(methods[i])));
        NSString *lower = name.lowercaseString;
        for (NSString *key in keys) {
            if ([lower containsString:key]) { [names addObject:name]; break; }
        }
    }
    if (methods) free(methods);
    return names.count ? [names componentsJoinedByString:@", "] : @"(none matched)";
}

void PublishDiagState(void) {
    uint64_t value = (0x4832ULL << 48) | ((uint64_t)(installedHooks & 0xff) << 40) |
        ((uint64_t)MIN(captureCalls.load(), 255ULL) << 32) |
        ((uint64_t)MIN(writerCalls.load(), 255ULL) << 24) |
        (uint64_t)MIN(appendVideo.load(), 0xffffffULL);
    H120PublishDiagnosticState(value);
}

void WriteDiagnostic(NSString *reason) {
    if (!isReplayd && !isSpringBoard) return;
    NSMutableString *text = [NSMutableString string];
    [text appendFormat:@"Hello120Hz 录屏诊断 (%@)\n", reason];
    [text appendFormat:@"时间: %@\n进程: %@ pid=%d 系统: %@\n", NowText(),
        NSProcessInfo.processInfo.processName, getpid(),
        NSProcessInfo.processInfo.operatingSystemVersionString];
    [text appendFormat:@"dylib 已注入本进程: 是 (replayd=%d SpringBoard=%d)\n", isReplayd, isSpringBoard];
    [text appendFormat:@"hook 掩码: 0x%x (capture=%d writer=%d append=%d start=%d setup=%d)\n",
        installedHooks,
        !!(installedHooks & H120RecordingCaptureFactory),
        !!(installedHooks & H120RecordingAssetWriterInput),
        !!(installedHooks & H120RecordingAppendSampleBuffer),
        !!(installedHooks & H120RecordingStartSession),
        !!(installedHooks & H120RecordingMovieWriterSetup)];
    const char *labels[5] = {"captureFactory", "writerInput", "appendSampleBuffer",
                             "startSession", "movieWriterSetup"};
    for (int i = 0; i < 5; i++)
        [text appendFormat:@"  %s: %@\n", labels[i], hookStatus[i] ?: @"(未尝试)"];
    NSString *sourceNames[3] = {@"偏好文件", @"notify state", @"replayd 默认开启(文件/state 均不可达)"};
    int source = H120PreferenceSource();
    [text appendFormat:@"featureEnabled=%d debugLog=%d wantsFPS=%u 状态来源=%@ 偏好文件可读=%d\n",
        H120FeatureEnabled(), H120DebugLogEnabled(), H120ConfiguredFPS(),
        sourceNames[MIN(MAX(source, 0), 2)], H120PreferencesReadable()];
    [text appendFormat:@"偏好路径: %@\n", H120PreferencesPath() ?: @"(nil)"];
    // 依赖加载结果：弱链接框架在本进程是否已加载（RTLD_NOLOAD 只查不载）。
    for (NSString *fw in @[@"QuartzCore", @"CoreGraphics", @"AVFoundation", @"CoreMedia"]) {
        NSString *path = [NSString stringWithFormat:
            @"/System/Library/Frameworks/%@.framework/%@", fw, fw];
        void *handle = dlopen(path.UTF8String, RTLD_LAZY | RTLD_NOLOAD);
        [text appendFormat:@"依赖 %@ : %@\n", fw, handle ? @"已加载" : @"未加载(弱链接)"];
        if (handle) dlclose(handle);
    }
    NSArray *candidates = @[@"FigScreenCaptureController", @"RPScreenCaptureManagerIOS",
        @"RPScreenCaptureManager", @"RPMovieWriter", @"AVAssetWriterInput",
        @"FigVirtualDisplaySink", @"RPRecordingManager"];
    for (NSString *name in candidates)
        [text appendFormat:@"类 %@ : %@\n", name, NSClassFromString(name) ? @"存在" : @"不存在"];
    [text appendFormat:@"会话: 开始 %@ 停止 %@ 活跃=%d\n",
        sessionStartText ?: @"-", sessionStopText ?: @"-", sessionActive.load() ? 1 : 0];
    [text appendFormat:@"capture factory 调用=%llu %@\n",
        captureCalls.load(), captureDetail ?: @""];
    [text appendFormat:@"writer input 调用=%llu %@\n",
        writerCalls.load(), writerDetail ?: @""];
    double first = firstPTS.load(), last = lastPTS.load();
    uint64_t frames = appendVideo.load();
    double span = (first >= 0 && last > first) ? last - first : 0;
    [text appendFormat:@"appendSampleBuffer: 视频帧=%llu 其他=%llu notReady=%llu 返回失败=%llu\n",
        frames, appendOther.load(), appendNotReady.load(), appendFailed.load()];
    if (frames == 0 && sessionActive.load())
        [text appendString:@"  (采集刚启动，帧统计在录制中每约 1 秒及停止时刷新)\n"];
    if (frames > 1 && span > 0) {
        [text appendFormat:@"帧时间戳: 首=%.3f 末=%.3f 跨度=%.3fs 平均=%.2f fps 最小间隔=%.4fs 最大间隔=%.4fs\n",
            first, last, span, (frames - 1) / span,
            minDelta.load() > 1e8 ? 0 : minDelta.load(), maxDelta.load()];
        [text appendFormat:@"帧复造(CFR可选开关): enabled=%d 已复造=%llu\n",
            H120CFRDuplicateEnabled(), duplicateFrames.load()];
        [text appendFormat:@"间隔分布: <=10ms:%llu 10-14.3ms:%llu 14.3-20ms:%llu >20ms:%llu\n",
            deltaBuckets[0].load(), deltaBuckets[1].load(),
            deltaBuckets[2].load(), deltaBuckets[3].load()];
    }
    [text appendFormat:@"诊断候选路径: %@\n", [H120DiagnosticPaths() componentsJoinedByString:@" | "]];
    @synchronized ([NSMethodSignature class]) {
        [text appendString:@"事件:\n"];
        for (NSString *line in diagEvents) [text appendFormat:@"  %@\n", line];
    }
    for (NSString *name in @[@"FigScreenCaptureController", @"RPScreenCaptureManagerIOS", @"RPMovieWriter"]) {
        Class cls = NSClassFromString(name);
        if (!cls) continue;
        [text appendFormat:@"%@ 实例方法(过滤): %@\n", name, MethodList(cls, false)];
        [text appendFormat:@"%@ 类方法(过滤): %@\n", name, MethodList(cls, true)];
    }
    H120WriteDiagnosticText(text);
    PublishDiagState();
}

void NoteSessionStart(const char *where, bool systemRecording) {
    // movieWriterSetup 与 startSession 是同一次录屏会话的两个阶段，
    // 不能各加一次，否则活跃数虚高且停止时减不回 0。
    bool first = !sessionActive.exchange(true);
    if (first) {
        // 帧统计按会话清零，否则第二段录屏的平均 fps/间隔全是两段混算。
        appendVideo.store(0); appendOther.store(0);
        appendNotReady.store(0); appendFailed.store(0);
        duplicateFrames.store(0);
        firstPTS.store(-1); lastPTS.store(-1);
        minDelta.store(1e9); maxDelta.store(0);
        for (auto &bucket : deltaBuckets) bucket.store(0);
        [sessionStartText release];
        sessionStartText = [NowText() retain];
        [sessionStopText release];
        sessionStopText = nil;
    }
    DiagEvent([NSString stringWithFormat:@"%s systemRecording=%d active=1 first=%d feature=%d source=%d",
               where, systemRecording, first, H120FeatureEnabled(), H120PreferenceSource()]);
    if (first) WriteDiagnostic(@"会话开始");
}
void NoteSessionStop(const char *where) {
    // 多个停止钩子可能先后触发，只记第一次，避免重复写诊断与计数错乱。
    bool first = sessionActive.exchange(false);
    if (!first) return;  // 多个停止钩子只记第一次
    [sessionStopText release];
    sessionStopText = [NowText() retain];
    DiagEvent([NSString stringWithFormat:@"%s active=0 first=%d videoFrames=%llu",
               where, first, appendVideo.load()]);
    WriteDiagnostic(@"会话停止");
}

bool SetVSyncRate(id target, NSString **detail) {
    auto exportedKey = reinterpret_cast<CFStringRef *>(
        dlsym(RTLD_DEFAULT, "kFigVirtualDisplaySinkOption_VSyncRate"));
    if (!exportedKey || !*exportedKey) {
        if (detail) *detail = @"VSyncRate 符号不存在";
        return false;
    }
    SEL optionSelector = sel_registerName("setFigVirtualDisplayOption:forKey:");
    // 真机诊断确认 setFigVirtualDisplayOption:forKey: 只有实例方法，
    // 不再对着类对象查实例方法产生误导性的「签名不符」。
    Class cls = object_getClass(target);
    NSMethodSignature *signature = Signature(cls, optionSelector, false);
    if (!HasArguments(signature, 4) ||
        !ExactType(signature.methodReturnType, "v") ||
        !ObjectType([signature getArgumentTypeAtIndex:2]) ||
        !ObjectType([signature getArgumentTypeAtIndex:3])) {
        if (detail) *detail = [NSString stringWithFormat:
            @"setFigVirtualDisplayOption 签名不符 enc=%@ key=%@",
            EncodingOf(cls, optionSelector, false), (id)*exportedKey];
        return false;
    }
    using SetOption = void (*)(id, SEL, id, id);
    reinterpret_cast<SetOption>(objc_msgSend)(
        target, optionSelector, @(TargetFPS()), (id)*exportedKey);
    if (detail) *detail = [NSString stringWithFormat:@"VSyncRate key=%@ value=%d",
                           (id)*exportedKey, TargetFPS()];
    return true;
}

id CaptureFactory(id receiver, SEL selector, CGSize size, CMTime interval) {
    captureCalls.fetch_add(1);
    H120ReloadPreferencesNow();
    bool active = RecordingGateActive();
    double before = interval.timescale ? (double)interval.value / interval.timescale : 0;
    NSString *instanceDetail = nil;
    bool instanceSet = false;
    if (active) interval = CMTimeMake(1, TargetFPS());
    using Factory = id (*)(id, SEL, CGSize, CMTime);
    id controller = reinterpret_cast<Factory>(originalCaptureFactory)(receiver, selector, size, interval);
    if (active && controller) instanceSet = SetVSyncRate(controller, &instanceDetail);
    [captureDetail release];
    captureDetail = [[NSString stringWithFormat:
        @"size=%.0fx%.0f interval %.4fs->%@ gate=%d vsyncInstance=%d(%@) controller=%@",
        size.width, size.height, before,
        active ? [NSString stringWithFormat:@"1/%d", TargetFPS()] : @"(未改)",
        active, instanceSet, instanceDetail ?: @"-",
        controller ? NSStringFromClass(object_getClass(controller)) : @"(nil)"] retain];
    DiagEvent([NSString stringWithFormat:@"capture factory %@", captureDetail]);
    WriteDiagnostic(@"capture factory");
    return controller;
}

id WriterInputInit(id receiver, SEL selector, NSString *mediaType, NSDictionary *settings) {
    NSDictionary *effective = settings;
    NSMutableDictionary *adjusted = nil;
    bool isVideo = [mediaType isEqualToString:AVMediaTypeVideo];
    if (isVideo) writerCalls.fetch_add(1);
    if (RecordingGateActive() && isVideo && [settings isKindOfClass:[NSDictionary class]]) {
        adjusted = [settings mutableCopy];
        id existing = [settings objectForKey:AVVideoCompressionPropertiesKey];
        NSMutableDictionary *compression = [existing isKindOfClass:[NSDictionary class]]
            ? [existing mutableCopy] : [[NSMutableDictionary alloc] init];
        id oldFPS = [compression objectForKey:AVVideoExpectedSourceFrameRateKey];
        id oldRate = [compression objectForKey:AVVideoAverageBitRateKey];
        id oldProfile = [compression objectForKey:AVVideoProfileLevelKey];
        NSString *codec = settings[AVVideoCodecKey];
        int32_t fps = TargetFPS();
        if ((!oldFPS || [oldFPS respondsToSelector:@selector(doubleValue)]) &&
            [oldFPS doubleValue] < fps &&
            [oldRate respondsToSelector:@selector(longLongValue)]) {
            int64_t rate = [oldRate longLongValue];
            if (rate > 0 && rate < (INT64_C(1) << 62))
                [compression setObject:@(rate * 2) forKey:AVVideoAverageBitRateKey];
        }
        [compression setObject:@(fps) forKey:AVVideoExpectedSourceFrameRateKey];
        [compression setObject:@(fps) forKey:AVVideoMaxKeyFrameIntervalKey];
        // H.264 低 profile level 会封帧率（888x1920@120 需要 High 4.2 量级），
        // 改 AutoLevel 让编码器按分辨率/帧率自选；HEVC 同理。
        if ([codec isEqualToString:AVVideoCodecTypeH264])
            [compression setObject:AVVideoProfileLevelH264HighAutoLevel forKey:AVVideoProfileLevelKey];
        else if ([codec isEqualToString:AVVideoCodecTypeHEVC])
            [compression removeObjectForKey:AVVideoProfileLevelKey];
        [adjusted setObject:compression forKey:AVVideoCompressionPropertiesKey];
        [writerDetail release];
        writerDetail = [[NSString stringWithFormat:
            @"codec=%@ %@x%@ expectedFPS %@->%d bitrate %@->%@ profile %@->%@",
            codec ?: @"(nil)", settings[AVVideoWidthKey] ?: @"?",
            settings[AVVideoHeightKey] ?: @"?", oldFPS ?: @"(nil)", fps,
            oldRate ?: @"(nil)", compression[AVVideoAverageBitRateKey] ?: @"(nil)",
            oldProfile ?: @"(nil)", compression[AVVideoProfileLevelKey] ?: @"(nil)"] retain];
        [compression release];
        effective = adjusted;
    } else if (isVideo) {
        [writerDetail release];
        writerDetail = [[NSString stringWithFormat:@"gate 关闭，未改 settings codec=%@",
                         settings[AVVideoCodecKey] ?: @"(nil)"] retain];
    }
    using Init = id (*)(id, SEL, NSString *, NSDictionary *);
    id result;
    @try {
        result = reinterpret_cast<Init>(originalWriterInputInit)(receiver, selector, mediaType, effective);
    } @finally {
        [adjusted release];
    }
    if (isVideo) {
        DiagEvent([NSString stringWithFormat:@"writer input %@", writerDetail]);
        WriteDiagnostic(@"writer input");
    }
    return result;
}

bool AppendSampleBuffer(id receiver, SEL selector, CMSampleBufferRef sampleBuffer) {
    bool isVideo = false;
    @try {
        isVideo = [[receiver mediaType] isEqualToString:AVMediaTypeVideo];
    } @catch (NSException *) {}
    if (isVideo && sampleBuffer) {
        uint64_t count = appendVideo.fetch_add(1) + 1;
        CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
        if (CMTIME_IS_VALID(pts) && pts.timescale) {
            double t = (double)pts.value / pts.timescale;
            double prev = lastPTS.exchange(t);
            if (firstPTS.load() < 0) firstPTS.store(t);
            if (prev >= 0 && t > prev) {
                double delta = t - prev;
                double curMin = minDelta.load();
                while (delta < curMin && !minDelta.compare_exchange_weak(curMin, delta)) {}
                double curMax = maxDelta.load();
                while (delta > curMax && !maxDelta.compare_exchange_weak(curMax, delta)) {}
                int bucket = delta <= 0.010 ? 0 : delta <= 0.0143 ? 1 : delta <= 0.020 ? 2 : 3;
                deltaBuckets[bucket].fetch_add(1);
            }
        }
        if ([receiver respondsToSelector:@selector(isReadyForMoreMediaData)] &&
            ![receiver isReadyForMoreMediaData])
            appendNotReady.fetch_add(1);
        if (count % 120 == 0) WriteDiagnostic(@"录制中(周期)");
    } else {
        appendOther.fetch_add(1);
    }
    using Append = bool (*)(id, SEL, CMSampleBufferRef);
    bool ok = reinterpret_cast<Append>(originalAppendSampleBuffer)(receiver, selector, sampleBuffer);
    if (!ok && isVideo) appendFailed.fetch_add(1);
    // 可选帧复造（默认关，面板明示）：源头被封在约 60fps 时把每帧在
    // PTS+1/120 处再 append 一份，文件呈 CFR 120；流畅度不变、体积增大。
    // 仅当实测帧间隔 >1/90（源头 <90fps）才复造，源头真 120 时不动作。
    if (ok && isVideo && sampleBuffer && RecordingGateActive() && H120CFRDuplicateEnabled()) {
        CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
        double prev = lastPTS.load();
        // lastPTS 已被本帧更新，用 minDelta 近似源头间隔判断是否 <90fps
        if (CMTIME_IS_VALID(pts) && prev > 0 && minDelta.load() > 1.0 / 90.0) {
            CMSampleBufferRef copy = nullptr;
            CMSampleTimingInfo timing;
            timing.duration = CMTimeMake(1, 120);
            timing.presentationTimeStamp = CMTimeAdd(pts, CMTimeMake(1, 120));
            timing.decodeTimeStamp = kCMTimeInvalid;
            if (CMSampleBufferCreateCopyWithNewTiming(kCFAllocatorDefault, sampleBuffer,
                                                      1, &timing, &copy) == noErr && copy) {
                if (reinterpret_cast<Append>(originalAppendSampleBuffer)(receiver, selector, copy))
                    duplicateFrames.fetch_add(1);
                CFRelease(copy);
            }
        }
    }
    return ok;
}

void StartSession(id receiver, SEL selector, int pid, CGSize size, bool systemRecording,
                  id contextIDs, id outputHandler, id didStartHandler) {
    H120ReloadPreferencesNow();
    NoteSessionStart("startSession", systemRecording);
    using Start = void (*)(id, SEL, int, CGSize, bool, id, id, id);
    reinterpret_cast<Start>(originalStartSession)(receiver, selector, pid, size,
        systemRecording, contextIDs, outputHandler, didStartHandler);
}

void MovieWriterSetup(id receiver, SEL selector, id handler) {
    H120ReloadPreferencesNow();
    bool systemRecording = false;
    SEL flagSelector = sel_registerName("systemRecording");
    NSMethodSignature *signature = Signature(object_getClass(receiver), flagSelector, false);
    if (HasArguments(signature, 2) && BooleanType(signature.methodReturnType)) {
        using ReadFlag = bool (*)(id, SEL);
        systemRecording = reinterpret_cast<ReadFlag>(objc_msgSend)(receiver, flagSelector);
    }
    NoteSessionStart("movieWriterSetup", systemRecording);
    using Setup = void (*)(id, SEL, id);
    reinterpret_cast<Setup>(originalMovieWriterSetup)(receiver, selector, handler);
}

IMP StopOriginal(id receiver, SEL selector) {
    @synchronized ([NSMethodSignature class]) {
        // hook 可能装在父类、receiver 是子类实例：沿类链逐级查，
        // 否则查不到原 IMP，停止方法被吞、录屏无法结束/保存。
        for (Class cls = object_getClass(receiver); cls; cls = class_getSuperclass(cls)) {
            NSString *key = [NSString stringWithFormat:@"%s/%s",
                             class_getName(cls), sel_getName(selector)];
            NSValue *value = stopOriginals[key];
            if (value) return (IMP)[value pointerValue];
        }
        return nullptr;
    }
}
void StopNoArg(id receiver, SEL selector) {
    NoteSessionStop(sel_getName(selector));
    IMP original = StopOriginal(receiver, selector);
    if (original) reinterpret_cast<void (*)(id, SEL)>(original)(receiver, selector);
}
void StopOneArg(id receiver, SEL selector, id arg) {
    NoteSessionStop(sel_getName(selector));
    IMP original = StopOriginal(receiver, selector);
    if (original) reinterpret_cast<void (*)(id, SEL, id)>(original)(receiver, selector, arg);
}
void StopTwoArg(id receiver, SEL selector, id first, id second) {
    NoteSessionStop(sel_getName(selector));
    IMP original = StopOriginal(receiver, selector);
    if (original) reinterpret_cast<void (*)(id, SEL, id, id)>(original)(receiver, selector, first, second);
}

bool InstallStopHook(Class cls, const char *name) {
    if (!cls) return false;
    SEL selector = sel_registerName(name);
    NSMethodSignature *signature = Signature(cls, selector, false);
    if (!signature || !ExactType(signature.methodReturnType, "v")) return false;
    IMP replacement = nullptr;
    if (HasArguments(signature, 2)) {
        replacement = (IMP)StopNoArg;
    } else if (HasArguments(signature, 3) && PassThroughType([signature getArgumentTypeAtIndex:2])) {
        replacement = (IMP)StopOneArg;
    } else if (HasArguments(signature, 4) &&
               PassThroughType([signature getArgumentTypeAtIndex:2]) &&
               PassThroughType([signature getArgumentTypeAtIndex:3])) {
        replacement = (IMP)StopTwoArg;
    } else {
        return false;
    }
    NSString *key = [NSString stringWithFormat:@"%s/%s", class_getName(cls), name];
    @synchronized ([NSMethodSignature class]) {
        if (stopOriginals[key]) return true;
        IMP original = nullptr;
        MSHookMessageEx(cls, selector, replacement, &original);
        if (!original) return false;
        stopOriginals[key] = [NSValue valueWithPointer:(void *)original];
    }
    DiagEvent([NSString stringWithFormat:@"stop hook %s %s", class_getName(cls), name]);
    return true;
}

void SetHookStatus(int index, NSString *status) {
    [hookStatus[index] release];
    hookStatus[index] = [status retain];
}

// 幂等安装：类还没加载时记录原因，之后由 add_image/定时重试补装。
uint32_t TryInstallHooks(void) {
    @synchronized ([NSMethodSignature class]) {
        if (!stopOriginals) stopOriginals = [[NSMutableDictionary alloc] init];
        uint32_t before = installedHooks;

        if (!(installedHooks & H120RecordingCaptureFactory)) {
            Class capture = NSClassFromString(@"FigScreenCaptureController");
            SEL factory = sel_registerName("screenCaptureControllerWithSize:minIntervalBetweenFrames:");
            NSMethodSignature *sig = Signature(capture, factory, true);
            if (!capture) SetHookStatus(0, @"类不存在(尚未加载?)");
            else if (!(HasArguments(sig, 4) && ObjectType(sig.methodReturnType) &&
                       ExactType([sig getArgumentTypeAtIndex:2], "{CGSize=dd}") &&
                       TimeType([sig getArgumentTypeAtIndex:3])))
                SetHookStatus(0, [NSString stringWithFormat:@"签名不符 enc=%@",
                                  EncodingOf(capture, factory, true)]);
            else {
                MSHookMessageEx(object_getClass(capture), factory, (IMP)CaptureFactory, &originalCaptureFactory);
                if (originalCaptureFactory) {
                    installedHooks |= H120RecordingCaptureFactory;
                    SetHookStatus(0, @"已安装");
                }
            }
        }
        if (!(installedHooks & H120RecordingAssetWriterInput)) {
            Class writer = NSClassFromString(@"AVAssetWriterInput");
            SEL initializer = sel_registerName("initWithMediaType:outputSettings:");
            NSMethodSignature *sig = Signature(writer, initializer, false);
            if (!writer) SetHookStatus(1, @"类不存在");
            else if (!(HasArguments(sig, 4) && ObjectType(sig.methodReturnType) &&
                       ObjectType([sig getArgumentTypeAtIndex:2]) &&
                       ObjectType([sig getArgumentTypeAtIndex:3])))
                SetHookStatus(1, [NSString stringWithFormat:@"签名不符 enc=%@",
                                  EncodingOf(writer, initializer, false)]);
            else {
                MSHookMessageEx(writer, initializer, (IMP)WriterInputInit, &originalWriterInputInit);
                if (originalWriterInputInit) {
                    installedHooks |= H120RecordingAssetWriterInput;
                    SetHookStatus(1, @"已安装");
                }
            }
        }
        if (!(installedHooks & H120RecordingAppendSampleBuffer)) {
            Class writer = NSClassFromString(@"AVAssetWriterInput");
            SEL append = sel_registerName("appendSampleBuffer:");
            NSMethodSignature *sig = Signature(writer, append, false);
            if (!writer) SetHookStatus(2, @"类不存在");
            else if (!(HasArguments(sig, 3) && BooleanType(sig.methodReturnType)))
                SetHookStatus(2, [NSString stringWithFormat:@"签名不符 enc=%@",
                                  EncodingOf(writer, append, false)]);
            else {
                MSHookMessageEx(writer, append, (IMP)AppendSampleBuffer, &originalAppendSampleBuffer);
                if (originalAppendSampleBuffer) {
                    installedHooks |= H120RecordingAppendSampleBuffer;
                    SetHookStatus(2, @"已安装(只计数)");
                }
            }
        }
        Class manager = NSClassFromString(@"RPScreenCaptureManagerIOS");
        if (!(installedHooks & H120RecordingStartSession)) {
            SEL start = sel_registerName("startSessionWithPID:windowSize:systemRecording:contextIDs:outputHandler:didStartHandler:");
            NSMethodSignature *sig = Signature(manager, start, false);
            if (!manager) SetHookStatus(3, @"类不存在(尚未加载?)");
            else if (!(HasArguments(sig, 8) && ExactType(sig.methodReturnType, "v") &&
                       ExactType([sig getArgumentTypeAtIndex:2], "i") &&
                       ExactType([sig getArgumentTypeAtIndex:3], "{CGSize=dd}") &&
                       BooleanType([sig getArgumentTypeAtIndex:4]) &&
                       ObjectType([sig getArgumentTypeAtIndex:5]) &&
                       BlockType([sig getArgumentTypeAtIndex:6]) &&
                       BlockType([sig getArgumentTypeAtIndex:7])))
                SetHookStatus(3, [NSString stringWithFormat:@"签名不符 enc=%@",
                                  EncodingOf(manager, start, false)]);
            else {
                MSHookMessageEx(manager, start, (IMP)StartSession, &originalStartSession);
                if (originalStartSession) {
                    installedHooks |= H120RecordingStartSession;
                    SetHookStatus(3, @"已安装");
                }
            }
        }
        Class movieWriter = NSClassFromString(@"RPMovieWriter");
        if (!(installedHooks & H120RecordingMovieWriterSetup)) {
            SEL setup = sel_registerName("setUpAssetWriterWithHandler:");
            NSMethodSignature *sig = Signature(movieWriter, setup, false);
            NSMethodSignature *flag = Signature(movieWriter, sel_registerName("systemRecording"), false);
            if (!movieWriter) SetHookStatus(4, @"类不存在(尚未加载?)");
            else if (!(HasArguments(sig, 3) && ExactType(sig.methodReturnType, "v") &&
                       BlockType([sig getArgumentTypeAtIndex:2]) &&
                       HasArguments(flag, 2) && BooleanType(flag.methodReturnType)))
                SetHookStatus(4, [NSString stringWithFormat:@"签名不符 enc=%@ flag=%@",
                                  EncodingOf(movieWriter, setup, false),
                                  EncodingOf(movieWriter, sel_registerName("systemRecording"), false)]);
            else {
                MSHookMessageEx(movieWriter, setup, (IMP)MovieWriterSetup, &originalMovieWriterSetup);
                if (originalMovieWriterSetup) {
                    installedHooks |= H120RecordingMovieWriterSetup;
                    SetHookStatus(4, @"已安装");
                }
            }
        }
        // 真机 iOS 16.5 方法列表确认实际存在的停止入口：
        // RPScreenCaptureManagerIOS.stop、RPMovieWriter.finishWritingWithHandler:、
        // RPMovieWriter.finishWritingAndSaveToCameraRollWithSessionID:handler:、
        // FigScreenCaptureController.stopCapture。旧名保留兼容其它系统版本。
        InstallStopHook(manager, "stop");
        InstallStopHook(manager, "stopSession");
        InstallStopHook(manager, "stopSessionWithCompletionHandler:");
        InstallStopHook(manager, "stopRecording");
        InstallStopHook(movieWriter, "finishWritingWithHandler:");
        InstallStopHook(movieWriter, "finishWritingAndSaveToCameraRollWithSessionID:handler:");
        InstallStopHook(movieWriter, "finishWritingWithCompletionHandler:");
        InstallStopHook(movieWriter, "cancelWriting");
        InstallStopHook(movieWriter, "stopWriting");
        InstallStopHook(NSClassFromString(@"FigScreenCaptureController"), "stopCapture");

        if (installedHooks != before)
            DiagEvent([NSString stringWithFormat:@"hooks mask 0x%x -> 0x%x", before, installedHooks]);
        return installedHooks;
    }
}

void ImageAdded(const struct mach_header *header, intptr_t slide) {
    (void)header; (void)slide;
    if (isReplayd || isSpringBoard) TryInstallHooks();
}
} // namespace

uint32_t H120InstallRecordingHooks(void) {
    NSString *process = NSProcessInfo.processInfo.processName;
    isReplayd = [process isEqualToString:@"replayd"];
    isSpringBoard = [process isEqualToString:@"SpringBoard"];
    if (!isReplayd && !isSpringBoard) return 0;
    uint32_t mask = TryInstallHooks();
    DiagEvent([NSString stringWithFormat:@"constructor 安装 mask=0x%x feature=%d source=%d prefsReadable=%d",
               mask, H120FeatureEnabled(), H120PreferenceSource(), H120PreferencesReadable()]);
    WriteDiagnostic(@"dylib 注入本进程");
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 类随框架后加载时补装；另定时重试并主动 dlopen 相关框架。
        _dyld_register_func_for_add_image(ImageAdded);
        dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
        for (NSNumber *delay in @[@0.5, @2, @5, @15]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(delay.doubleValue * NSEC_PER_SEC)), queue, ^{
                H120ReloadPreferencesNow();
                uint32_t m = TryInstallHooks();
                DiagEvent([NSString stringWithFormat:@"重试安装(+%.1fs) mask=0x%x",
                           delay.doubleValue, m]);
                WriteDiagnostic(@"重试安装");
            });
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), queue, ^{
            const char *frameworks[] = {
                "/System/Library/Frameworks/ReplayKit.framework/ReplayKit",
                "/System/Library/PrivateFrameworks/Celestial.framework/Celestial",
                "/System/Library/PrivateFrameworks/CoreCapture.framework/CoreCapture",
            };
            for (const char *path : frameworks) {
                void *handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL);
                DiagEvent([NSString stringWithFormat:@"dlopen %s -> %s",
                           path, handle ? "ok" : dlerror()]);
            }
            TryInstallHooks();
            WriteDiagnostic(@"dlopen 后重试");
        });
    });
    return mask;
}
