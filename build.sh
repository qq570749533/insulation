#!/bin/sh
# insulation-extras | 把「扩展功能」并进 insulation 原包，产出 rootless / roothide 两个 deb。
# 用法： sh build.sh            （默认版本 0.1.53）
#        sh build.sh 0.1.40.1   （自定义版本）
#
# 产物与原包一致：扩展项并进原面板（改 Root.plist），dylib / 守护都是
# arm64 + arm64e 通用二进制，原包所有文件原样保留。Hello 120Hz 源码并入
# src/hello120hz/，独立编译 0hello120hz.dylib + hello120hz.bundle 一并打包。
set -e
umask 022

ROOT=$(cd "$(dirname "$0")" && pwd)
# 本机工具链的 clang 跑在自己的命名空间里，看不见任何绝对路径（-isysroot、
# 源文件都一样），只有「相对当前目录」才解析得通。所以整个脚本 cd 到工程根、
# 用相对路径；打包用的 dpkg-deb / ldid / lipo 认相对路径，两不耽误。
cd "$ROOT" || exit 1
ROOT=.
VERSION=${1:-1.2.9}
OUT="${INS_OUT:-out-apelin}"
SRC="$ROOT/src"
THEOS_DIR=${THEOS:-$HOME/theos-roothide}
THEOS_INC="$THEOS_DIR/vendor/include"
THEOS_LIB="$THEOS_DIR/vendor/lib/iphone"
ALLEMANDE=${ALLEMANDE:-$HOME/.local/bin/allemande}
# arm64e 切片用系统 clang 23 直接产新 ABI（versioned ptrauth 子类型
# 0x80000002）：旧工具链 clang 11 产旧 ABI，allemande 只能转换静态指针
# （isa/superclass/cfstring），转换不了代码生成——stack block 的 isa 在
# 新 ABI 里要 pacda 签名后才能存，旧代码存裸指针，copy 属性 setter 对
# block 发 copyWithZone: 时 objc_msgSend 认证 isa 失败 SIGBUS
# （1.2.2 点击 Hello 120Hz 入口闪退）。链接仍用 theos 工具链的 ld64，
# ld64.lld 不支持 arm64e ptrauth relocation。
CLANG_ARM64E=${CLANG_ARM64E:-/usr/lib/llvm-23/bin/clang}
[ -x "$CLANG_ARM64E" ] || CLANG_ARM64E=$(command -v clang)
# macOS CI: Xcode clang 直接产新 ABI arm64e, 链接用系统 ld
if [ "$(uname)" = Darwin ]; then CLANG_ARM64E=clang; LD_ARM64E=""; fi
LD_ARM64E=${LD_ARM64E-$THEOS_DIR/toolchain/linux/iphone/bin/ld}
SDK_ABS=${INS_SDK:-${SDKROOT:-$(ls -d "$HOME"/Documents/wiki.qaq.apelin/SDKs/iphoneos* 2>/dev/null | tail -1)}}
[ -d "$SDK_ABS" ] || SDK_ABS="$THEOS_DIR/sdks/iPhoneOS16.5.sdk"
SDK=$(python3 -c 'import os,sys;print(os.path.relpath(sys.argv[1]))' "$SDK_ABS" 2>/dev/null)
MIN_IOS=15.0
ARCHS="arm64 arm64e"

if [ ! -d "$SDK" ]; then
    echo "找不到 SDK，请设置 INS_SDK" >&2
    exit 1
fi
echo "SDK   : $SDK"
echo "版本  : $VERSION"

CFLAGS="-isysroot $SDK -miphoneos-version-min=$MIN_IOS -O2 -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations -Wno-incompatible-pointer-types -fvisibility=hidden -I$SRC/include -I$SRC/tweak"
FWROOT="-F$SDK/System/Library/Frameworks -F$SDK/System/Library/PrivateFrameworks"

rm -rf "$OUT"
mkdir -p "$OUT/bin"

# ------------------------------------------------------------ 编译（每个架构各一份）
for arch in $ARCHS; do
    if [ "$arch" = arm64e ]; then
        CC="$CLANG_ARM64E"
        if [ -n "$LD_ARM64E" ]; then LDFLAG="-fuse-ld=$LD_ARM64E"; else LDFLAG=""; fi
    else
        CC=clang
        LDFLAG=""
    fi
    obj="$OUT/obj-$arch"
    mkdir -p "$obj" "$OUT/bin-$arch"

    cc() {
        file=$1; shift
        echo "  cc[$arch] $(basename "$file")"
        $CC -target "$arch-apple-ios$MIN_IOS" -arch "$arch" $CFLAGS "$@" -c "$SRC/$file" -o "$obj/$(basename "$file").o"
    }
    cc_to() {
        file=$1; output=$2; shift 2
        echo "  cc[$arch] $(basename "$file") -> $(basename "$output")"
        $CC -target "$arch-apple-ios$MIN_IOS" -arch "$arch" $CFLAGS "$@" -c "$SRC/$file" -o "$output"
    }

    echo "== $arch"
    # --- 主扩展 dylib：温控、亮度和设置面板桥。电池单独注入。
    cc tweak/INSFaceDown.m       -fobjc-arc
    cc tweak/INSDimGuard.m       -fobjc-arc
    cc tweak/INSExtrasMain.m     -fobjc-arc
    cc tweak/INSThermalPowerMode.m -fobjc-arc
    cc tweak/INSPanelBridge.mm   -fobjc-arc -std=c++17
    echo "  link[$arch] InsulationExtras.dylib"
    $CC -target "$arch-apple-ios$MIN_IOS" -arch "$arch" -isysroot "$SDK" -miphoneos-version-min=$MIN_IOS \
        -dynamiclib $LDFLAG -o "$OUT/bin-$arch/InsulationExtras.dylib" \
        "$obj/INSFaceDown.m.o" "$obj/INSDimGuard.m.o" "$obj/INSExtrasMain.m.o" \
        "$obj/INSThermalPowerMode.m.o" "$obj/INSPanelBridge.mm.o" \
        $FWROOT -framework Foundation -framework UIKit -framework QuartzCore -framework CoreGraphics \
        -framework IOKit -lobjc -lc++ \
        -install_name /Library/MobileSubstrate/DynamicLibraries/InsulationExtras.dylib

    # --- 电池维修提示独立 dylib：只在 Preferences / SpringBoard 载入。
    cc_to tweak/INSBatteryService.m "$obj/INSBatteryService.battery.o" -fobjc-arc
    echo "  link[$arch] InsulationBattery.dylib"
    $CC -target "$arch-apple-ios$MIN_IOS" -arch "$arch" -isysroot "$SDK" -miphoneos-version-min=$MIN_IOS \
        -dynamiclib $LDFLAG -o "$OUT/bin-$arch/InsulationBattery.dylib" "$obj/INSBatteryService.battery.o" \
        $FWROOT -framework Foundation -framework UIKit -framework Preferences -lobjc \
        -install_name /Library/MobileSubstrate/DynamicLibraries/InsulationBattery.dylib

    # --- 智能停充守护
    echo "  build[$arch] insulation-charge"
    $CC -target "$arch-apple-ios$MIN_IOS" -arch "$arch" $CFLAGS -fobjc-arc \
        -c "$SRC/daemon/insulation-charge.m" -o "$obj/charge.o"
    $CC -target "$arch-apple-ios$MIN_IOS" -arch "$arch" -isysroot "$SDK" -miphoneos-version-min=$MIN_IOS \
        $LDFLAG -o "$OUT/bin-$arch/insulation-charge" "$obj/charge.o" \
        $FWROOT -framework Foundation -framework IOKit -lobjc

    # --- 功耗墙解除守护：独立 root 守护写 AppleCLPC（注入 thermalmonitord 的定时器
    #     在本机不触发，实测压低后无人补回，所以改由这个常驻进程执行）。
    echo "  build[$arch] insulation-power"
    $CC -target "$arch-apple-ios$MIN_IOS" -arch "$arch" $CFLAGS -fobjc-arc \
        -c "$SRC/daemon/insulation-power.m" -o "$obj/power.o"
    $CC -target "$arch-apple-ios$MIN_IOS" -arch "$arch" -isysroot "$SDK" -miphoneos-version-min=$MIN_IOS \
        $LDFLAG -o "$OUT/bin-$arch/insulation-power" "$obj/power.o" \
        $FWROOT -framework Foundation -framework IOKit -lobjc

    # --- 屏幕亮度守卫：已改为扩展 dylib 内的守护线程（见 src/tweak/INSDimGuard.m），
    #     roothide 用户域 LaunchDaemon 里 IOKit/文件写都被拦，守护跑不起来，这里不再构建。

    # --- Battman hardware temperature and primary screen information pane
    echo "  cc[$arch] battman/INSBattmanInfoController.m"
    $CC -target "$arch-apple-ios$MIN_IOS" -arch "$arch" $CFLAGS -fobjc-arc \
        -c "$SRC/battmanprefs/INSBattmanInfoController.m" -o "$obj/INSBattmanInfoController.o"
    $CC -target "$arch-apple-ios$MIN_IOS" -arch "$arch" $CFLAGS -fobjc-arc \
        -c "$SRC/battmanprefs/original/INSBattmanCompat.m" -o "$obj/INSBattmanCompat.o"
    $CC -target "$arch-apple-ios$MIN_IOS" -arch "$arch" $CFLAGS -fobjc-arc \
        -c "$SRC/battmanprefs/original/INSBattmanCardProgressView.m" -o "$obj/INSBattmanCardProgressView.o"
    $CC -target "$arch-apple-ios$MIN_IOS" -arch "$arch" $CFLAGS -fobjc-arc \
        -c "$SRC/battmanprefs/original/INSBattmanVirtBriCardCell.m" -o "$obj/INSBattmanVirtBriCardCell.o"
    echo "  link[$arch] BattmanInfo.bundle"
    $CC -target "$arch-apple-ios$MIN_IOS" -arch "$arch" -isysroot "$SDK" -miphoneos-version-min=$MIN_IOS -bundle $LDFLAG \
        -o "$OUT/bin-$arch/BattmanInfo" "$obj/INSBattmanInfoController.o" "$obj/INSBattmanCompat.o" "$obj/INSBattmanCardProgressView.o" "$obj/INSBattmanVirtBriCardCell.o" \
        $FWROOT -framework UIKit -framework Foundation -framework QuartzCore -framework CoreGraphics -framework IOKit -framework Preferences -lobjc
    # --- Hello 120Hz：独立 dylib + 设置 bundle。偏好路径解析分方案
    #     （rootless 用 libroot，roothide 用 libroothide 的 jbroot），所以
    #     每个方案各编译一份，偏好域/通知名沿用原版 cn.zqbb.fix120hz。
    for scheme in rootless roothide; do
        hobj="$OUT/obj-$arch-$scheme"
        mkdir -p "$hobj" "$OUT/bin-$arch-$scheme"
        hdef=""
        hlibs="-L$THEOS_LIB/$scheme -lsubstrate"
        if [ "$scheme" = roothide ]; then
            hdef="-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1"
            hlibs="$hlibs -lroothide"
        else
            # arm64e 已是 clang 23 新 ABI，libroot 用新 ABI 版 libroot.a
            # 与之匹配（1.2.2 前的 oldabi+allemande 路线见 README）。
            hlibs="$hlibs $THEOS_LIB/rootless/libroot.a"
        fi
        hfw="$FWROOT -F$THEOS_LIB/$scheme"
        hflags="-target $arch-apple-ios$MIN_IOS -isysroot $SDK -miphoneos-version-min=$MIN_IOS -O2 -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations -Wno-incompatible-pointer-types -fvisibility=hidden -I$SRC/include -I$THEOS_INC -I$SRC/hello120hz/Core -I$SRC/hello120hz/Shared -I$SRC/hello120hz/Preferences $hfw $hdef"
        hrpath="-Wl,-rpath,/var/jb/Library/Frameworks -Wl,-rpath,/var/jb/usr/lib -Wl,-rpath,@loader_path/.jbroot/Library/Frameworks -Wl,-rpath,@loader_path/.jbroot/usr/lib"
        echo "  cc[$arch/$scheme] hello120hz"
        $CC $hflags -fobjc-arc -std=c++17 -c "$SRC/hello120hz/Core/H120Hooks.mm" -o "$hobj/H120Hooks.o"
        $CC $hflags -fno-objc-arc -std=c++17 -c "$SRC/hello120hz/Core/H120Recording.mm" -o "$hobj/H120Recording.o"
        $CC $hflags -c "$SRC/hello120hz/Core/H120Policy.c" -o "$hobj/H120Policy.o"
        $CC $hflags -c "$SRC/hello120hz/Core/H120RangeTrampolines.S" -o "$hobj/H120RangeTrampolines.o"
        $CC $hflags -fobjc-arc -std=c++17 -c "$SRC/hello120hz/Shared/H120Preferences.mm" -o "$hobj/H120Preferences.o"
        $CC $hflags -fobjc-arc -std=c++17 -c "$SRC/hello120hz/Preferences/Hello120HzPreferences.mm" -o "$hobj/Hello120HzPreferences.o"
        $CC $hflags -fobjc-arc -std=c++17 -c "$SRC/hello120hz/Preferences/H120SettingsController.mm" -o "$hobj/H120SettingsController.o"
        # 注意：dylib 不链 UIKit。Core/Shared 未用 UIKit，而 replayd 沙盒
        # 很可能拒绝加载 UIKit，dlopen 失败时注入器静默跳过——1.2.7 真机
        # 录屏诊断为空、帧率仍 60，最可能就是 dylib 根本没进 replayd。
        echo "  link[$arch/$scheme] 0hello120hz.dylib"
        $CC -target "$arch-apple-ios$MIN_IOS" -arch "$arch" -isysroot "$SDK" -miphoneos-version-min=$MIN_IOS \
            -dynamiclib $LDFLAG -o "$OUT/bin-$arch-$scheme/0hello120hz.dylib" \
            "$hobj/H120Hooks.o" "$hobj/H120Recording.o" "$hobj/H120Policy.o" \
            "$hobj/H120RangeTrampolines.o" "$hobj/H120Preferences.o" \
            $hfw -framework Foundation -weak_framework QuartzCore -weak_framework CoreGraphics \
            -weak_framework AVFoundation -weak_framework CoreMedia $hlibs -lobjc -lc++ \
            -install_name /Library/MobileSubstrate/DynamicLibraries/0hello120hz.dylib $hrpath
        echo "  link[$arch/$scheme] hello120hz.bundle"
        $CC -target "$arch-apple-ios$MIN_IOS" -arch "$arch" -isysroot "$SDK" -miphoneos-version-min=$MIN_IOS -bundle $LDFLAG \
            -o "$OUT/bin-$arch-$scheme/hello120hz" \
            "$hobj/Hello120HzPreferences.o" "$hobj/H120SettingsController.o" "$hobj/H120Preferences.o" \
            $hfw -framework UIKit -framework Foundation -framework UniformTypeIdentifiers \
            -framework QuartzCore -framework CoreGraphics -framework Preferences $hlibs -lobjc -lc++ $hrpath
    done
 done

# ------------------------------------------------------------ 合通用二进制 + 签名
# arm64e 切片由 clang 23 直接产新 ABI，不再经 allemande 转换（allemande
# 转换不了 stack block isa 的 pacda 代码生成，见上方 CLANG_ARM64E 注释）。
echo "== lipo + 签名"
fat_sign() {
    out=$1; a64=$2; a64e=$3; ent=${4:-}
    tmp="$OUT/.fat-$(basename "$out")"
    rm -rf "$tmp"; mkdir -p "$tmp"
    lipo -create "$a64" "$a64e" -output "$out"
    if [ "$(uname)" = Darwin ]; then
        if [ -n "$ent" ]; then codesign -f -s - --entitlements "$ent" "$out"; else codesign -f -s - "$out"; fi
    elif [ -n "$ent" ]; then
        ldid -S"$ent" "$out"
    else
        ldid -S "$out"
    fi
    rm -rf "$tmp"
    echo "  fat $(basename "$out")"
}
mkdir -p "$OUT/bin/rootless" "$OUT/bin/roothide"
fat_sign "$OUT/bin/InsulationExtras.dylib" "$OUT/bin-arm64/InsulationExtras.dylib" "$OUT/bin-arm64e/InsulationExtras.dylib"
fat_sign "$OUT/bin/InsulationBattery.dylib" "$OUT/bin-arm64/InsulationBattery.dylib" "$OUT/bin-arm64e/InsulationBattery.dylib"
fat_sign "$OUT/bin/insulation-charge" "$OUT/bin-arm64/insulation-charge" "$OUT/bin-arm64e/insulation-charge" "$SRC/daemon/insulation-charge.entitlements"
fat_sign "$OUT/bin/insulation-power" "$OUT/bin-arm64/insulation-power" "$OUT/bin-arm64e/insulation-power" "$SRC/daemon/insulation-power.entitlements"
fat_sign "$OUT/bin/BattmanInfo" "$OUT/bin-arm64/BattmanInfo" "$OUT/bin-arm64e/BattmanInfo"
for scheme in rootless roothide; do
    fat_sign "$OUT/bin/$scheme/0hello120hz.dylib" "$OUT/bin-arm64-$scheme/0hello120hz.dylib" "$OUT/bin-arm64e-$scheme/0hello120hz.dylib"
    fat_sign "$OUT/bin/$scheme/hello120hz" "$OUT/bin-arm64-$scheme/hello120hz" "$OUT/bin-arm64e-$scheme/hello120hz"
done
chmod 0755 "$OUT/bin/insulation-charge" "$OUT/bin/insulation-power"

# ------------------------------------------------------------ 出包
package_scheme() {
    scheme=$1      # rootless / roothide
    prefix=$2      # /var/jb 或 空
    architecture=$3
    bindir=$4

    stage="$OUT/stage-$scheme"
    base="$OUT/base-$scheme"
    rm -rf "$stage" "$base"
    mkdir -p "$stage" "$base"
    python3 "$ROOT/scripts/deb_extract.py" "$ROOT/base/insulation-0.1.38.1-$scheme.deb" "$base"

    root="$stage$prefix"
    mkdir -p "$root"
    cp -a "$base$prefix/." "$root/"

    bundle="$root/Library/PreferenceBundles/InsulationPrefs.bundle"
    mkdir -p "$root/Library/MobileSubstrate/DynamicLibraries" "$root/usr/bin" \
             "$root/usr/share/insulation-extras" "$root/Library/LaunchDaemons" \
             "$root/Library/PreferenceBundles/BattmanInfo.bundle" \
             "$root/Library/PreferenceBundles/hello120hz.bundle/Base.lproj" \
             "$root/Library/PreferenceBundles/hello120hz.bundle/zh_CN.lproj"

    # 主插件只进入自身支持的系统进程，不再使用 com.apple.UIKit 全局标记。
    install -m 0755 "$OUT/bin/InsulationExtras.dylib" \
        "$root/Library/MobileSubstrate/DynamicLibraries/InsulationExtras.dylib"
    install -m 0644 "$SRC/data/DefaultInjection.plist" \
        "$root/Library/MobileSubstrate/DynamicLibraries/InsulationExtras.plist"
    install -m 0755 "$OUT/bin/InsulationBattery.dylib" \
        "$root/Library/MobileSubstrate/DynamicLibraries/InsulationBattery.dylib"
    install -m 0644 "$SRC/data/DefaultInsulationBattery.plist" \
        "$root/Library/MobileSubstrate/DynamicLibraries/InsulationBattery.plist"
    # 高压快充：已确认 HVC 档位键（D?PI）与 CHHV/CHBI 在本机固件里是 NotWritable，
    # 用户态无法强制高压档，功能移除，充电功率交回系统自动协商。

    # 扩展项直接并进原包的设置页：追加进它自己的 Root.plist，不留独立入口。
    if [ ! -f "$bundle/Root.plist" ]; then
        echo "原包面板缺少 Root.plist：$bundle" >&2
        exit 1
    fi
    python3 "$ROOT/scripts/patch_root_plist.py" "$bundle/Root.plist"
    install -m 0644 "$SRC/data/DefaultInjection.plist" \
        "$root/usr/share/insulation-extras/DefaultInjection.plist"
    install -m 0644 "$SRC/data/DefaultInsulationBattery.plist" \
        "$root/usr/share/insulation-extras/DefaultInsulationBattery.plist"

    # Hello 120Hz：独立 dylib + 设置 bundle。dylib 名必须与过滤表同基名
    # 0hello120hz（ElleKit/Substrate 按同名配对注入，1.2.0-1.2.4 误名
    # Hello120Hz.dylib 导致从未被注入）。1.2.6 起过滤表是实体文件
    # （用户要求去掉软链标记），包内放默认表，postinst 以偏好目录里
    # 用户已有的注入表为准同步，保留全局注入/屏蔽配置。
    install -m 0755 "$OUT/bin/$scheme/0hello120hz.dylib" \
        "$root/Library/MobileSubstrate/DynamicLibraries/0hello120hz.dylib"
    install -m 0644 "$SRC/hello120hz/Preferences/Resources/DefaultInjection.plist" \
        "$root/Library/MobileSubstrate/DynamicLibraries/0hello120hz.plist"
    install -m 0755 "$OUT/bin/$scheme/hello120hz" \
        "$root/Library/PreferenceBundles/hello120hz.bundle/hello120hz"
    for res in Info.plist Mode3.plist DefaultInjection.plist icon@2x.png; do
        install -m 0644 "$SRC/hello120hz/Preferences/Resources/$res" \
            "$root/Library/PreferenceBundles/hello120hz.bundle/$res"
    done
    install -m 0644 "$SRC/hello120hz/Preferences/Resources/Base.lproj/Mode3.strings" \
        "$root/Library/PreferenceBundles/hello120hz.bundle/Base.lproj/Mode3.strings"
    install -m 0644 "$SRC/hello120hz/Preferences/Resources/zh_CN.lproj/Mode3.strings" \
        "$root/Library/PreferenceBundles/hello120hz.bundle/zh_CN.lproj/Mode3.strings"
    install -m 0644 "$SRC/hello120hz/Preferences/Resources/DefaultInjection.plist" \
        "$root/usr/share/insulation-extras/DefaultHello120Hz.plist"

    install -m 0755 "$OUT/bin/BattmanInfo" "$root/Library/PreferenceBundles/BattmanInfo.bundle/BattmanInfo"
    install -m 0644 "$SRC/battmanprefs/Info.plist" "$root/Library/PreferenceBundles/BattmanInfo.bundle/Info.plist"
    install -m 0644 "$SRC/battmanprefs/Resources/Root.plist" "$root/Library/PreferenceBundles/BattmanInfo.bundle/Root.plist"

    install -m 0755 "$OUT/bin/insulation-charge" "$root/usr/bin/insulation-charge"
    install -m 0755 "$OUT/bin/insulation-power" "$root/usr/bin/insulation-power"
    install -m 0644 "$ROOT/layout/Library/LaunchDaemons/com.be-huge.insulation-extras.power.plist" \
        "$root/Library/LaunchDaemons/com.be-huge.insulation-extras.power.plist"
    sed "s|@BINDIR@|$bindir|g" "$root/Library/LaunchDaemons/com.be-huge.insulation-extras.power.plist" > "$root/Library/LaunchDaemons/.power.tmp" && mv "$root/Library/LaunchDaemons/.power.tmp" "$root/Library/LaunchDaemons/com.be-huge.insulation-extras.power.plist"
    sed "s|@BINDIR@|$bindir|g" \
        "$ROOT/layout/Library/LaunchDaemons/com.be-huge.insulation-extras.charge.plist" \
        > "$root/Library/LaunchDaemons/com.be-huge.insulation-extras.charge.plist"
    chmod 0644 "$root/Library/LaunchDaemons/com.be-huge.insulation-extras.charge.plist"

    # 工作副本目录权限可能是 2770，dpkg-deb 会拒绝；统一规范化目录权限。
    find "$stage" -type d -exec chmod 0755 {} + -exec chmod g-s {} +
    debian="$stage/DEBIAN"
    mkdir -p "$debian"
    chmod 0755 "$debian"
    chmod g-s "$debian"
    case "$scheme" in
        rootless) jbroot=/var/jb ;;
        roothide) jbroot= ;;
    esac
    # 本机隐含根：打包时若工作目录就在 <...>/.jbroot-<uuid> 里面，把这一段填给安装脚本，
    # 本机直接装 deb 时最可靠；发行包不依赖它（安装脚本会现场扫描），也不写死到源码里。
    # 打包环境里 / 可能被重映射（本机 shell 把 / 当隐根），本机填给安装脚本的路径若以
    # /rootfs/ 开头要还原成设备真实路径，否则安装脚本会绕开 vroot 找不到隐根。
    jpath=
    cand=$(pwd -P 2>/dev/null || true)
    while [ -n "$cand" ] && [ "$cand" != "/" ] && [ "$cand" != "." ]; do
        case "$cand" in
            *.jbroot-*) jpath=$cand ;;
        esac
        cand=$(dirname "$cand" 2>/dev/null || true)
    done
    case "$jpath" in
        /rootfs/*) jpath=${jpath#/rootfs} ;;
    esac
    for script in postinst preinst prerm; do
        # @JBROOT@：发行包留空（安装时才存在的隐根路径不能写死），安装脚本自己按
        #   1) 本机（roothide 时 HERE 就是 .jbroot-* 目录）  2) 扫描 .jbroot-*  3) /var/jb（仅真目录）
        # 顺序确定根，绝不把 /var/jb 软链当成根。
        # @JPATH@：打包时若在隐根内（HERE 以 .jbroot- 结尾）就填上，供本机直接安装用。
        sed -e "s|@JBROOT@|$jbroot|g" -e "s|@JPATH@|$jpath|g" "$ROOT/scripts/$script.in" > "$debian/$script"
        chmod 0755 "$debian/$script"
    done

    installed_size=$(du -sk "$stage" 2>/dev/null | cut -f1)
    [ -n "$installed_size" ] || installed_size=$(du -sk "$stage" | cut -f1)

    cat > "$debian/control" <<EOF
Package: com.huayuarc.insulation
Name: insulation
Description: 解除温控，一切从简即可。支持命令行切换模式：ins off（原生温控）/ ins low（低功耗）/ ins max（全性能）/ ins status（查看当前模式）。包含设备朝下自动锁屏、隐藏电池维修提示、SmartBatteryAPI 智能停充、性能优先（CLPC 配置档 + 不限频预算），以及 Battman 硬件信息页和 Hello 120Hz 帧率覆盖。
Maintainer: doimty
Author: be-huge & doimty
Section: Tweaks
Depends: mobilesubstrate, preferenceloader, firmware (>= 15.0)
Replaces: com.huayuarc.insulation
Architecture: $architecture
Version: $VERSION
Installed-Size: $installed_size
icon: https://huayuarc.github.io/icon/Insulation.png
EOF

    package="$OUT/com.be-huge.insulation_${VERSION}_${architecture}.deb"
    # --root-owner-group：包里文件一律 root:wheel，避免 mobile 可写的 dylib 被注入到 root 守护进程
    python3 "$ROOT/scripts/deb_pack.py" "$stage" "$package"
    echo "  ✔ $package"
}

echo "== rootless"
package_scheme rootless /var/jb iphoneos-arm64 /var/jb/usr/bin
echo "== roothide"
package_scheme roothide "" iphoneos-arm64e /usr/bin

echo
echo "产物："
ls -l "$OUT"/*.deb
