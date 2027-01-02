# 解除温控（insulation-extras）

把 CPUthermal 的两项功能（朝下锁屏 / 隐藏电池维修提示）与
Hello120Hz 的全套 120Hz 能力，完整移植进 `com.be-huge.insulation` 原包里。
插件显示名与设置面板标题为「解除温控」。

**原包逻辑一个字节都没改**：`insulation.dylib`、`insulation.plist`、`InsulationCC.bundle`、
`insulationctl` 全部原样保留，新功能全部落在新增的 `InsulationExtras.dylib` + 独立过滤表 +
独立守护进程上。**设置项并入原印象面板**：`InsulationPrefs.bundle/Root.plist` 在打包时追加条目，
不再有单独的「insulation 扩展」入口（0.1.39 那个独立页已废弃）。

## 产物

| 文件 | 适用 | 架构 |
| --- | --- | --- |
| `out/com.be-huge.insulation_1.3.4_iphoneos-arm64e.deb` | roothide（隐根） | arm64 + arm64e 通用 |

只构建隐根方案；版本 1.3.4 高于原包 0.1.38.1，可直接覆盖升级。

1.3.3 日志轮转：extras/display 诊断日志每次写入加锁检查大小，
超过 256 KB 只保留尾部 128 KB，不再无限累积。

1.3.2 复核修复：守护不再重放旧的 backboardd 重启请求（安装中途注销/
dpkg 中断）、prerm 现场探测隐根且先停守护再还原、录屏停止钩子子类
查找与会话统计重置、hook 安装返回值校验、偏好/jbroot 解析失败重试、
守护状态文件限频写、温控 tick 串行化。

## 新增了什么

### 1. 设备朝下自动锁屏（`src/tweak/INSFaceDown.m`）
注入 SpringBoard，hook `SBIdleTimerGlobalStateMonitor`
的 `pocketStateMonitor:pocketStateDidChangeFrom:to:`，状态变为 3（屏幕朝下）时
调 `SpringBoard.-_simulateLockButtonPress`；失败再退回 `SBLockScreenManager`
的 `lockUIFromSource:withOptions:`。2 秒防抖。默认关闭。

### 2. 隐藏电池维修提示（`src/tweak/INSBatteryService.m`）
注入 Preferences，定向 hook `BatteryUIResourceClass` 的
`getManagementState` / `genuineBatteryStatus` / `getBatteryHealthServiceState`
与 `BatteryUIController` 的 `getBatteryServiceSuggestion:`。
只改「显示」，不动真实电池健康数据与充电策略。默认关闭。

### 3. Hello 120Hz 3.3.3-3 完整移植（`src/tweak/INSH120*`）
- `INSH120Hooks.mm`：`CAFrameRateRange` 系列函数 + backboardd 帧率抑制 + `replayd` 录制帧率，
  由汇编蹦床 `INSH120Trampolines.S` 透传（arm64e 下带 `xpaci`）。
- `INSH120Prefs.mm`：沿用 `cn.zqbb.fix120hz` 偏好域与通知名，用户已有配置可直接沿用。
- `INSH120Recording.mm`：系统录屏 120 帧相关 hook。
- 低电量模式 / 热状态升高时自动交还系统。

### 4. 面板：扩展项并入原印象面板
`设置 → 解除温控` 在原包「CPU 模式 / 防止温控暗屏 / 禁温度计弹窗 / 禁用口袋高温 / 锁定阳光暴晒」之后
多了四组：设备朝下锁屏 / 电池状态显示 / 温控状态（含「查看温控状态」弹窗）/ Hello 120Hz
（含优选帧率 60/80/90/100/120、全局注入、调试 HUD、应用排除列表、
重置、注销 SpringBoard），以及 Battman 信息组；底部一组「关于」，只有诊断与「开源代码」跳转源码，不带说明文字。

两段实现：

- **构建期** `scripts/patch_root_plist.py`：把条目追加进 `InsulationPrefs.bundle/Root.plist`，
  带 `identifier` 前缀幂等（重复打包不会翻倍），原包条目一字不动。
- **运行期** `src/tweak/INSPanelBridge.mm`（只在 Preferences 进程生效）：
  原面板的 Swift `RootListController` 自己实现了 `readPreferenceValue:` /
  `setPreferenceValue:specifier:` 去读写它那份偏好文件，所以这两条按 specifier 的
  `defaults` 域接管——属于 `com.be-huge.insulation-extras` / `cn.zqbb.fix120hz` 的走我们，
  其余原样转给原实现。`performButtonActionForSpecifier:` 同理，按钮动作在这里分派。

## 关键实现约定

- **过滤表是软链**：`Library/MobileSubstrate/DynamicLibraries/InsulationExtras.plist`
  → `<jbroot>/var/mobile/Library/Preferences/com.be-huge.insulation-extras.injection.plist`。
  面板以 mobile 运行，写不了 root 目录；软链让「全局注入」开关能生效（与 Hello120Hz / CPUthermal 同一套做法）。
  postinst 负责建软链、播种默认过滤表（SpringBoard + Preferences 两个 bundle）。
- 全局注入开启时 `Bundles` 换成 `com.apple.UIKit`；此时 SpringBoard 由它覆盖，
  但 `Executables` 里保留 `SpringBoard/backboardd/replayd`，朝下锁屏与 120Hz 不受影响。
- 不写 `PSListController` 子类：面板类名在运行时是 `RootListController`（Swift `@objc` 重命名），
  Info.plist 里写的是 `InsulationPrefs.RootListController`，两种都试着挂。
- 偏好仍走文件读写（与原面板、与 SpringBoard 侧读取同一份 plist），不用 cfprefsd，
  免得两边缓存不同步。偏好文件属主由 postinst 修成 mobile。
- 守护进程用 `__asm("_IORegistryEntrySetCFProperties")` 绕过 SDK 的「iOS 不可用」标记。

## 构建

```sh
cd insulation-extras
sh build.sh            # 默认 0.1.40
sh build.sh 0.1.41     # 自定义版本
```

需要：`clang` / `lipo` / `ldid` / `dpkg-deb`，以及一个 iPhoneOS SDK
（默认取 `~/Documents/wiki.qaq.apelin/SDKs/iphoneos*`，可用 `INS_SDK` 覆盖）。

## 安装后怎么确认

```sh
# 1) 注入是否生效（SpringBoard 与设置各一行）
#    日志里应有： [insulation-extras] loaded (SpringBoard)
log stream --predicate 'eventMessage CONTAINS "insulation-extras"'   # 或 Console
# 2) 设置 → 解除温控 下拉到底，看到「设备朝下锁屏 / 电池状态显示 / 温控状态 / Hello 120Hz」
# 3) 温控模式守护
launchctl print system/com.be-huge.insulation-extras.power
```

## 已知取舍

- 默认全部关闭，与原包行为一致；需要用户到面板里逐项打开。
- 若同时装了独立版 Hello120Hz 或 CPUthermal，会双份 hook（同一偏好域）；
  功能一致所以表现仍是幂等的，但建议只留一份。
- 面板「注销 SpringBoard」失败时会提示改用越狱管理器注销。

## 1.2.0 + Hello120Hz 并回（本次合并）

1.2.0 曾把 Hello 120Hz 整体移除；本次把 Hello120Hz 源码（Core/Shared/Preferences）
并回工程 `src/hello120hz/`，独立编译 `0hello120hz.dylib` + `hello120hz.bundle`
随包安装，偏好域/通知沿用原版 `cn.zqbb.fix120hz` / `cn.zqbb.hello.120hz.notif`，
过滤表 `0hello120hz.plist` 软链到偏好目录的 `cn.zqbb.fix120hz.injection.plist`，
postinst 播种默认值（已有配置保留）。设置入口在原面板的 Hello 120Hz 组，
面板桥会预载 hello120hz.bundle。AltList 仍是运行时动态加载、缺失时弹窗，
所以 control 不加 `com.opa334.altlist` 硬依赖（与旧版集成包一致）。

录屏 120fps 修复：原录屏 hook 用线程局部上下文关联 startSession 与随后
异步创建的 capture controller / AVAssetWriterInput，上下文大概率已失效。
现改为进程级原子状态，replayd 内功能开启即生效，VSyncRate 类与实例各设一次，
开录前同步重读偏好。设置页新增「录屏诊断日志」开关（偏好键 `debugLog`），
开启后 os_log 子系统 `cn.zqbb.fix120hz` 分类 `recording` 记录 hook 安装掩码、
interval 与 writer settings 改动。注意画面静止时系统只在内容变化时送帧，
相册平均帧率低属正常；验证请录持续滚动/动画画面。

Linux 本机构建：需要 roothide/theos（默认 `~/theos-roothide`，含工具链与
iPhoneOS16.5.sdk）和 allemande（默认 `~/.local/bin/allemande`）做 arm64e
旧 ABI 转换；allemande 原版在 MH_EXECUTE 守护进程上会因指针掩码宽度崩溃，
本机已修复（掩码 36 位改 32 位）。命令：
`PATH=$HOME/theos-roothide/toolchain/linux/iphone/bin:$PATH INS_SDK=$HOME/theos-roothide/sdks/iPhoneOS16.5.sdk sh build.sh 1.2.0`

## 1.2.1 修复设置崩溃

1.2.0 rootless 版在 iOS 16.1.2 Dopamine 上打开设置即崩溃：InsulationExtras
constructor 预载 hello120hz.bundle 时，libobjc map_images 读
LBPreRootListController 的 class_ro name 读到裸偏移 0x1c130。
根因是 rootless 版 Hello120Hz 链接了新 ABI 的 libroot.a，其 arm64e 对象
子类型是 versioned ptrauth（0x80000002），ld 把输出也标成 versioned；
allemande 只转换 isa/superclass，不转换 class data 指针，libobjc 按新 ABI
认证 data 指针失败。修复：rootless 改链 libroot_oldabi.a（子类型 0x2，
与 Battman/InsulationExtras/roothide 版一致），并把 bundle 预载从
constructor 推迟到主队列，避免 dyld initializer 阶段 dlopen 重入。

## 1.2.2 真根因：allemande superclass 掩码

1.2.1 真机仍在同一地址崩溃（x0=0x1c118），证明 1.2.1 的 libroot 子类型
判断不成立。离线模拟 dyld chained fixups（`tools/verify_fixups.py`，
复现日志 `tools/logs/verify-1.2.1-crash-repro.txt`）确认：allemande 给
objc_class.superclass 无条件 OR `0xC00DB5AB00000000`（含 bind 位），
hello120hz.bundle 里 LBPreRootListController 及其元类的父类是内部类
（auth-rebase），被改成 ordinal=0xdfe8/0xe010 的非法 auth-bind（imports
只有 90 个）。dyld 在该页 fixup 链走到此处中断，其后所有 fixup 不再
应用，包括 LB 的 data 指针，于是 libobjc 读到裸偏移 0x1c118+0x18 崩溃；
排在它之前的 hello120hzPreRootListController 不受影响，与真机栈一致。
Battman/InsulationExtras/Hello120Hz.dylib 的类父类全是外部类，所以不崩。

修复在 allemande 本体（`~/workspace/builds/allemande-fixed/main.cpp`）：
isa/superclass/cfstring 掩码只设 auth/key/addrDiv/diversity
（`0x80056AE1...` / `0x8005B5AB...`），不再触碰 bind 与 chain next 位。
重打后用同一模拟器对包内全部自编译二进制验证：无非法 bind，全部类的
data 指针 fixup 均被应用且指向镜像内 class_ro（name 可读）。

## 1.2.3 修复点击 Hello 120Hz 入口闪退：stack block isa 未签名

1.2.2 设置能进入、面板正常，但点 Hello 120Hz 入口闪退：SIGBUS ptrauth
认证失败，栈为 objc_msgSend -> objc_setProperty_nonatomic_copy ->
-[H120SettingsController viewDidLoad]。反汇编确认是
`self.coordinator.selection = ^...` 的 copy setter 对 stack block 发
copyWithZone:。新 ABI 里 stack block 的 isa 必须 pacda 签名
（discriminator = block 地址 | 0x6ae1<<48）后存储，objc_msgSend 会认证
isa；旧工具链 clang 11 产旧 ABI 代码把裸 isa 存进 block，allemande 只能
转换静态指针（isa/superclass/cfstring），转换不了代码生成，所以认证失败。
同类问题还有 global block 的静态 isa 是普通 bind 而非 auth-bind
div=0x6ae1。扩展后的 `tools/verify_fixups.py` 能在 1.2.2 产物上检出这两
类坏指针（日志 `tools/logs/verify-1.2.2-stackblock-repro.txt`）。

修复：arm64e 切片改用系统 clang 23 直接产新 ABI（子类型 0x80000002），
链接仍用 theos 工具链 ld64（ld64.lld 不支持 arm64e ptrauth relocation），
不再经 allemande 转换；libroot 恢复新 ABI 版。全部自编译二进制
（Extras/Battery/Battman/两守护/两方案 Hello120Hz.dylib+hello120hz）
扩展模拟检查全绿（`tools/logs/verify-1.2.3.txt`，BAD: 0）。
构建命令不变，另需系统 clang 23（默认 `/usr/lib/llvm-23/bin/clang`，
可用 CLANG_ARM64E 覆盖）。

## 1.2.4 录屏仍 60fps：hook 安装重试 + 诊断可达

1.2.3 真机设置与面板正常，但录屏仍约 57fps，且「录屏诊断日志」是无状态
反馈的 action 行。代码审查发现两个静默失效点：(a) 录屏 hook 只在 dylib
constructor 时装一次，replayd 里 ReplayKit/Fig 类很可能尚未加载
（NSClassFromString 为 nil），之后永不重试；(b) replayd 沙盒可能读不到偏好
文件，featureEnabled 恒 false。另 H.264 低 profile level 本身会封帧率。

修复：dyld add_image 回调 + 定时重试 + 主动 dlopen ReplayKit/Celestial/
CoreCapture 后重试安装，逐 hook 记录未装原因（类不存在/签名编码）；开关状态
由 SpringBoard/设置页发布到 notify state，replayd 优先读 state，文件与
state 均不可达时默认开启并在诊断标明来源；writer 对 H.264/HEVC 设
ProfileLevel AutoLevel；appendSampleBuffer 只计数统计帧时间戳间隔分布。
诊断摘要写到 /var/mobile/Library/Preferences/
cn.zqbb.fix120hz.recording-diagnostic.txt 等候选路径（写全部能写的），要点
另走 notify state 回传；设置页诊断行改 switch，新增「查看录屏诊断」页可
查看/复制摘要（含 hook 掩码、类存在性、capture/writer 改前改后、帧统计、
相关类方法列表）。

## 1.2.5 真根因：dylib 与过滤表基名不配对，从未被注入

用户在 Filza 里发现 DynamicLibraries 下 `0hello120hz.plist` 带软链标记，
核查 deb 确认合并 bug：包里 dylib 名是 `Hello120Hz.dylib`，过滤表名是
`0hello120hz.plist`，基名不配对。ElleKit/Substrate 按同名配对注入，
所以 Hello120Hz 的 dylib 从 1.2.0 起根本没被注入任何进程——录屏 hook
代码从未运行（57fps 的真根因），SpringBoard 侧 120Hz policy 同样没运行；
1.2.4 的 hook 重试/诊断都是在给一个没被注入的 dylib 打补丁。原版
Hello120Hz 的 dylib 本就是 `0hello120hz.dylib`（0 前缀保证优先加载），
过滤表与 postinst 软链沿用了这个名字，合并时 dylib 被改名却没改过滤表。

修复：dylib 改回 `0hello120hz.dylib`（build.sh 输出名、install_name、
打包安装路径一致），过滤表软链不变；postinst 清理旧版遗留的
`Hello120Hz.dylib`。打包后做全包配对审计（insulation / InsulationExtras /
InsulationBattery / 0hello120hz 全部 dylib+plist 同名配对），结果记入
`tools/logs/verify-1.2.5.txt`。

## 1.2.6 子页面空白：Preferences 内停装客户端帧率 hook + 预载可重试

1.2.5 dylib 与过滤表配对后，0hello120hz 第一次真注入 Preferences，
Battman Info 与 Hello 120Hz 两子页面同时空白（标题只剩 specifier
标签，Hello 页无重置/注销按钮、Battman 标题未变成控制器自设的
「主屏幕」，说明详情控制器 viewDidLoad 未执行，detail 类未被
Preferences 实例化）。dylib 在 Preferences 里装的是客户端 CA 帧率
hook（fps range 强制 120、arbitration/restriction），与
InsulationExtras 启动早期 dispatch_async 预载两 bundle 的时序叠加；
且预载用 dispatch_once，早期失败后永不重试。

修复：(1) 0hello120hz 在 Preferences 进程只读偏好并发布开关状态到
notify state（replayd 需要），不再装客户端帧率 hook；SpringBoard、
backboardd、replayd 与全局注入的普通 App 不变。(2) 面板桥预载
去掉 dispatch_once，改为可重试，并在面板 viewWillAppear 时同步
补载，确保用户点 PSLinkCell 前 detail 类已注册；预载结果写诊断
日志（含路径与错误）。

同版追加：0hello120hz.plist 实体化（用户要求去掉 Filza 里的快捷
链接标记）。打包直接放实体默认过滤表；postinst 以偏好目录已有的
cn.zqbb.fix120hz.injection.plist 为准同步实体表（先删旧软链再拷贝），
保留用户全局注入/屏蔽配置，偏好副本继续作备份/迁移源。实体表
chown mobile:mobile 0644，设置页切换注入模式直接非原子写实体文件
（目录是 root 的，原子写需目录写权限必失败），同时同步备份副本，
写失败面板弹错。切换后仍需注销 SpringBoard 才完全生效（注入范围
在进程启动时决定），与软链时代一致。

## 1.2.7 子页面空白结构性修复：bundle 键 + 点按兜底 + 诊断行

1.2.6 真机 Battman Info（及 Hello 120Hz）子页面仍空白。审计确认：
patch_root_plist.py 的 link() 只写 cell/label/detail/identifier，
没有 bundle 键（旧版 0.1.83 同样如此），子页面完全依赖
InsulationExtras 预载 bundle 注册 detail 类；预载在用户机器上
没生效的原因离线无法证实（Extras 注入、jbroot 路径解析、
bundle load、specifier 建行时序任一环断都会空白），且 specifier
的 detail 类可能在建行时就已定格，事后补载也救不回来。

结构性修复，不再靠预载时序：
(1) 两 PSLinkCell 加 PreferenceLoader 入口标准键
    bundle=hello120hz/BattmanInfo + isController=true，
    系统/PreferenceLoader 建 specifier 时可自行加载
    /Library/PreferenceBundles/<bundle>.bundle 并解析 detail 类；
    Extras 未注入时这条路仍在。
(2) INSPanelBridge hook 面板 tableView:didSelectRowAtIndexPath:，
    点 Hello/Battman 行时同步 load bundle（jbroot 解析路径、
    /var/jb、真实根三候选）、确认 detail 类存在后手动 push；
    类仍不存在弹诊断提示（路径/错误/类注册状态）而非空白页。
(3) 面板「关于」组加「子页面诊断」按钮，弹窗显示 Extras
    注入、jbroot 解析、两 bundle 预载结果与 detail 类状态，
    可复制，截图即可定位。
审计附带确认：两 bundle 的 Info.plist NSPrincipalClass 与
detail 类名一致；BattmanInfo 只依赖系统框架，hello120hz 另链
@rpath/CydiaSubstrate（rpath 含 /var/jb/Library/Frameworks 与
@loader_path/.jbroot/...，与 deb 布局一致）。

## 1.2.8 录屏诊断为空：dylib 去 UIKit 链接 + 注入标记 + 可选帧复造

1.2.7 真机：显示 120Hz 正常（Battman 120.00Hz），但录屏仍约
50-60fps，诊断开关已开、录 15 秒后诊断仍为空。公开资料确认
Dopamine/ElleKit 本应注入守护进程（systemhook 随 launchd 传播，
排除名单仅 xpcproxy 与 iOS16+ 的 logd/notifyd/usermanagerd），
ElleKit 过滤表为 OR 语义（Executables 命中即可）。最可能根因：
0hello120hz.dylib 链接了 UIKit（Core/Shared 实际未用），replayd
沙盒拒绝加载 UIKit 时 dlopen 失败，注入器静默跳过，dylib 从未
进入 replayd，诊断自然为空。

本版：(1) dylib 不再链接 UIKit；(2) constructor 在 SpringBoard/
backboardd/replayd/Preferences 无条件发布注入标记（notify state，
含 hook 掩码与时间），诊断页顶部逐进程显示，区分「没注入」与
「注入了但诊断没写出」；(3) 诊断文件改非原子直写并增加
/var/mobile/Library/Caches 候选路径；(4) 录屏 hook 同时装进
SpringBoard 侧（系统录屏会话发起方）作第二战场；(5) 新增默认关
的「帧复造 120fps（可选）」开关：源头仍约 60fps 时每帧在
PTS+1/120 复造一份使文件呈 CFR 120（流畅度不变、体积增大，
面板明示），源头真 120 时不动作。

## 1.2.9 replayd 未注入：安装时重启 replayd + 弱链接 + 阶段标记

1.2.8 真机诊断回传：SpringBoard 已注入（hook 掩码 0x13）、
backboardd 已注入、Preferences 已注入，唯 replayd 无标记；
SpringBoard 侧录屏 hook 调用全 0（采集与写文件都在 replayd），
视频仍 54.7fps。backboardd 已注入证明 Dopamine 守护注入通道
本身通畅，问题只在 replayd 一个进程。ElleKit 源码确认：
Executables 按可执行文件名精确匹配（写 replayd 正确），
Mode Any 为 OR 语义，dlopen 失败静默。最可能根因：replayd 是
常驻守护，注销 SpringBoard 不重启它；它在过滤表配对修复
（1.2.5）之前启动后一直未重启，ElleKit 不会给已运行进程
补注入。次要可能：dylib 强链框架在 replayd 沙盒下 dlopen 失败。

本版：(1) postinst 以 root 执行 launchctl kickstart -k
system/com.apple.replayd（失败退回 killall replayd），安装即
重启录屏服务，新进程走 spawn 注入；录屏中安装会中断当前录屏。
(2) 面板加「重启录屏服务」行（Preferences 直发信号 + notify
请 SpringBoard 重试，沙盒拒绝时提示重装/重启重新越狱）。
(3) 0hello120hz.dylib 的 QuartzCore/CoreGraphics/AVFoundation/
CoreMedia 改弱链接，任一不可加载时 dylib 仍能 dlopen；
Foundation/substrate 保持强链。(4) constructor 第一件事发布
阶段标记（掩码 0xEE=已进入 constructor），诊断页显示标记
年龄并区分阶段；诊断文本加四框架加载结果（RTLD_NOLOAD），
修「状态来源」乱码。(5) 修帧复造/诊断行文字重叠：行高
50→68/76，布局顶部钳制。未加 mediaserverd：无证据表明采集
在该进程，扩大注入面只增风险。验证：覆盖安装（postinst 自动
重启 replayd）→ 注销 → 开诊断开关录滚动画面约 6 秒 → 看
Photos 帧率与诊断页 replayd 标记（应为新时间、掩码非 0）。

## 1.3.0 / 1.3.1 温控模式改造（基于 1.3.1 deb 移植，不含智能停充）

CPU 模式统一由原包 `thermalPowerMode` 三档驱动，面板不再有独立的「性能优先」开关：
- `off`（苹果原生温控）：CLPC 配置档交还系统，注入侧不写预算；
- `lowPower`（模拟低电频率）：持续维护 `` `pkg-low-power-target ``（Q24，默认 8388608，可用 `thermalLowPowerBudgetQ24` 覆盖）；
- `fullPower`（防止温控降频）：`#clpc-profile-level=1` + 不限频预算 `-16777216`，机身临界高温、电池温度 ≥ 45°C 或系统热压力高时自动让路，降温后自动恢复。

`src/daemon/insulation-power.m` 每 2 秒补写并把状态写到越狱根内
`com.be-huge.insulation-extras.thermal-status.plist`（mode / action / yielding /
thermalState / batteryCelsius / thermalPressure / budgetQ24 / budgetFound /
wroteThisRound / updatedAt）；面板「温控状态 → 查看温控状态」只读这份文件。

1.3.1 一次性清理：`postinst` 调 `insulation-power cleanup-legacy` 还原 1.3.0 对
`com.apple.powerexperienced.*.plist` 的低电满频覆盖、删除旧偏好键
`thermalUnlockPowerWall` / `lpmFullCPU`、CLPC 配置档交还系统；`prerm` 调
`lpm-restore` 做卸载还原。本次移植按用户要求未包含 1.3.1 deb 中仍存在的
SmartBatteryAPI 智能停充。

## 1.3.1 修复：录屏诊断按进程分文件 + backboardd 重启

真机诊断发现两个问题：
1. 设置页读到的 `cn.zqbb.fix120hz.recording-diagnostic.txt` 是 SpringBoard
   写的（`replayd=0`、视频帧=0），SpringBoard 的定时重试晚于 replayd，
   把它写的帧统计覆盖了。现改为按进程分文件：replayd 写
   `...-replayd.txt`、SpringBoard 写 `...-springboard.txt`；诊断页优先
   显示 replayd 的版本（这是判断 120fps 的唯一依据），只有 SpringBoard
   版本时会明确提示。旧版无后缀文件仅在两者都不存在时兜底读取。
2. `backboardd` 无注入标记：它是开机常驻进程，安装/升级/注销 SpringBoard
   都不会重启它，旧进程一直持有开机时加载的 dylib（无标记、无 CA 帧时长
   hook），全局帧率覆盖静默失效。重启 backboardd 会连带 SpringBoard 注销，
   因此**不在 `postinst` 安装阶段执行**（否则 dpkg 未装完就注销、安装中断）；
   改为安装完成后在 Hello 120Hz 设置页点「重启显示服务（backboardd）」
   （面板发 notify state，root 温控守护在约 2 秒后执行 `launchctl kickstart
   -k system/com.apple.backboardd`，或手动 `insulation-power restart-backboardd`），
   也可以重启设备/重新越狱。诊断页对无标记的 backboardd 给出提示。

验证：覆盖安装（安装过程不注销）→ 如需 backboardd 全局帧率覆盖，点
「重启显示服务」→ 打开「录屏诊断日志」→ 录一段持续滚动画面 → 「查看录屏诊断」
确认 `进程: replayd`、`平均=xx fps` 与 `已复造` 计数。

## 1.3.1 修复：温控状态弹窗两处读数错误

真机弹窗显示「CPU 模式: 苹果原生温控 / 温控状态: 临界高温让路中 / 电池温度: 360°C」，
来自两个 bug：
1. 守护写状态文件时把模式写成 lowercase（`fullpower`），面板按驼峰
   `fullPower` 比较失败，回落显示成「苹果原生温控」；现在状态文件写规范值
   `off` / `lowPower` / `fullPower`，面板也做大小写不敏感匹配。
2. `AppleSmartBattery` 的 `Temperature` 是 0.01°C 整数（3600 → 36.0°C），
   守护误按 /10 算成 360°C，始终超过 45°C 阈值，导致 `fullPower` 永远处于
   「临界高温让路」。现在按 /100 换算并校验温区（超出 -20～120°C 视为未知）。

## 1.3.1 优化：录屏诊断与停止钩子（基于真机 16:18:44 诊断）

真机诊断显示 replayd 采集入口已按 120fps 生效（`interval 1/120`、`VSyncRate=120`、
`expectedFPS 60->120`），但诊断仍暴露三处代码问题，本版一并修正：
1. `active=2`：`movieWriterSetup` 与 `startSession` 属于同一次会话，各加一次导致
   活跃数虚高、停止时减不回 0。改为单一 `sessionActive` 布尔标志，首次开始时记
   时间并写诊断，重复入口只记事件不重复计数。
2. 停止后无汇总：`InstallStopHook` 原先挂钩的 `stopSession` /
   `finishWritingWithCompletionHandler:` 等方法在 iOS 16.5 真机方法列表中并不存在，
   所以一个停止钩子都没装上。现按真机方法列表补上 `RPScreenCaptureManagerIOS.stop`、
   `RPMovieWriter.finishWritingWithHandler:`、
   `RPMovieWriter.finishWritingAndSaveToCameraRollWithSessionID:handler:`、
   `FigScreenCaptureController.stopCapture`（保留旧名兼容），并支持双参数透传钩子。
3. 误导性提示与刷新频率：`setFigVirtualDisplayOption:forKey:` 只有实例方法，
   原先对着类对象查询产生 `vsyncClass=0(签名不符)`；现只做实例设置。
   周期诊断由每 600 帧改为每 120 帧（约 1 秒），采集刚启动且帧数为 0 时附说明，
   避免把「刚开始录」误判为「没有帧」。诊断页对 backboardd 时间明显早于 replayd
   的情况也给出提示。
