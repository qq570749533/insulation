// insulation-extras | 载入标记
// 各功能的构造函数在各自文件里；这里只打一行载入日志，
// 便于安装后用日志确认 dylib 真的注入了目标进程。
#import "INSBase.h"

__attribute__((constructor(101))) static void INSExtrasLoadMarker(void) {
    @autoreleasepool {
        INS_LOG("%s (%s)", kINSLogMarker, NSProcessInfo.processInfo.processName.UTF8String);
    }
}
