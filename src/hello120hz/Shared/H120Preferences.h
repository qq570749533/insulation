#pragma once
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString * const H120PreferencesDomain;
FOUNDATION_EXPORT NSString * const H120PreferencesNotification;
FOUNDATION_EXPORT NSString * _Nullable H120JailbreakPath(NSString *logicalPath);
FOUNDATION_EXPORT NSString * _Nullable H120PreferencesPath(void);
FOUNDATION_EXPORT NSDictionary *H120ReadPreferences(void);
FOUNDATION_EXPORT BOOL H120WritePreference(NSString *key, id _Nullable value);
FOUNDATION_EXPORT BOOL H120ReplacePreferences(NSDictionary *preferences);
FOUNDATION_EXPORT void H120PostPreferencesChanged(void);
FOUNDATION_EXPORT CFNotificationCenterRef _Nullable H120DistributedNotificationCenter(void);
// 偏好文件在当前进程是否可读（replayd 沙盒可能读不到）。
FOUNDATION_EXPORT BOOL H120PreferencesFileReadable(void);
// notify 状态通道：SpringBoard/Preferences 把开关状态发布到 notify state，
// replayd 即使读不到偏好文件也能拿到；诊断摘要的要点也走一条 state 回传。
FOUNDATION_EXPORT void H120PublishSharedState(BOOL enabled, BOOL debugLog, BOOL cfrDuplicate, NSInteger fps);
FOUNDATION_EXPORT BOOL H120ReadSharedState(BOOL *enabled, BOOL *debugLog, BOOL *cfrDuplicate, NSInteger *fps);
// 注入标记：dylib constructor 在已知系统进程无条件发布 notify state，
// 设置页据此区分「没注入该进程」与「注入了但诊断没写出」。
FOUNDATION_EXPORT void H120PublishInjectionMarker(NSString *process, uint32_t hookMask);
FOUNDATION_EXPORT uint64_t H120ReadInjectionMarker(NSString *process);
// 尽力重启 replayd（sysctl 找 pid + SIGTERM，launchd 会拉起新进程并
// 走 spawn 注入）。沙盒可能拒绝发信号，返回是否成功发出；可靠路径是
// postinst 以 root 执行 launchctl kickstart。面板按钮与 SpringBoard
// 侧 notify 监听共用。
FOUNDATION_EXPORT BOOL H120RestartReplayd(void);
FOUNDATION_EXPORT NSString * const H120RestartReplaydNotification;
// 请求 root 温控守护重启 backboardd（面板在安装完成后按需触发，避免安装脚本里注销）。
FOUNDATION_EXPORT BOOL H120RequestBackboardRestart(void);
FOUNDATION_EXPORT void H120PublishDiagnosticState(uint64_t value);
FOUNDATION_EXPORT uint64_t H120ReadDiagnosticState(void);
// 录屏诊断文本：replayd 写、设置页读。候选路径多个，写全部能写的。
// 文件名按进程区分（...-replayd.txt / ...-springboard.txt）：两边共用
// 一个文件名时，SpringBoard 的定时重写会覆盖 replayd 的帧统计。
FOUNDATION_EXPORT NSArray<NSString *> *H120DiagnosticPathsForProcess(NSString *process);
FOUNDATION_EXPORT NSArray<NSString *> *H120DiagnosticPaths(void);
FOUNDATION_EXPORT NSArray<NSString *> *H120WriteDiagnosticText(NSString *text);
FOUNDATION_EXPORT NSString * _Nullable H120ReadDiagnosticForProcess(NSString *process,
    NSString * _Nullable * _Nullable pathOut);
FOUNDATION_EXPORT NSString * _Nullable H120ReadLatestDiagnostic(NSString * _Nullable * _Nullable pathOut);
NS_ASSUME_NONNULL_END
