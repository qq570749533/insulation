#!/usr/bin/env python3
"""insulation-extras | 把扩展项追加进 insulation 原面板的 Root.plist。

原包的设置页是 `InsulationPrefs.bundle/Root.plist`（Swift RootListController 读它），
所以扩展项直接写进同一份 plist，用户看到的就是原面板往下多出来的几组，
不再有独立的「insulation 扩展」入口。

用法： patch_root_plist.py <Root.plist>
"""
import plistlib
import sys

MINE = "com.be-huge.insulation-extras"
# 面板里任何一项变动都广播这个名字，注入侧的 INSPanelBridge 收到后把值落盘
# 并转成运行时通知（SpringBoard / 守护进程读的是 plist 文件）。
PANEL_NOTIFICATION = "com.be-huge.insulation-extras/panelChanged"
MARK = "insulation-extras"


def group(label, footer, ident):
    item = {"cell": "PSGroupCell", "label": label,
            "identifier": f"{MARK}.group.{ident}"}
    # footer 为空时不写 footerText，组标题下就不留任何说明文字。
    if footer:
        item["footerText"] = footer
    return item


def switch(label, domain, key, default=False, footer=None, ident=None):
    item = {"cell": "PSSwitchCell", "label": label, "defaults": domain, "key": key,
            "default": default,
            "PostNotification": PANEL_NOTIFICATION,
            "identifier": f"{MARK}.{ident or key}"}
    if footer:
        item["footerText"] = footer
    return item


def link(label, detail, bundle, ident):
    # 直接链到子页面 bundle 的根控制器（bundle 由本包一起装），
    # 用户点进去看到的就是原版那一套界面，不是我们复刻的。
    # bundle/isController 是 PreferenceLoader 入口条目的标准键
    # （bundle = /Library/PreferenceBundles/<bundle>.bundle 的基名）：
    # 写上后系统/PreferenceLoader 在建 specifier 时就能自己加载
    # bundle 并解析 detail 类，不再只靠 InsulationExtras 预载时序
    # （1.2.5/1.2.6 两子页面空白即 detail 类未注册时推空白页）。
    return {"cell": "PSLinkCell", "label": label, "detail": detail,
            "bundle": bundle, "isController": True,
            "identifier": f"{MARK}.link.{ident}"}


def button(label, action, ident):
    # action 的实现由注入的 INSPanelBridge 用 class_addMethod 补在面板类上。
    return {"cell": "PSButtonCell", "label": label, "action": action,
            "identifier": f"{MARK}.button.{ident}"}


ITEMS = [
    group("设备朝下锁屏", "屏幕亮着、手机屏幕朝下扣在桌面上时自动锁屏；拿起手机不会误触。", "facedown"),
    switch("设备朝下自动锁屏", MINE, "lockWhenFaceDown", False, ident="lockWhenFaceDown"),

    group("电池状态显示", "只隐藏「电池需要维修」类提示，电量与充电显示不受影响。", "battery"),
    switch("隐藏电池维修提示", MINE, "suppressBatteryServiceWarnings", False,
           ident="suppressBatteryServiceWarnings"),

    group("温控状态", "CPU 模式选「防止温控降频」后，守护每 2 秒把 CLPC 预算保持在不限频，系统改回会立即补写；代价是更发热、更耗电，长期高温加速电池老化。机身临界高温或电池温度过高时自动让路恢复系统温控，降温后自动恢复。芯片硬件热保护无法也不应绕过，持续满载仍可能被硬件限频。", "thermal"),
    button("查看温控状态", "insThermalStatus:", "thermalStatus"),

    group("Hello 120Hz", "帧率覆盖在 SpringBoard 生效；全局注入与排除列表需要注销 SpringBoard 后才完全生效。", "h120"),
    link("Hello 120Hz", "hello120hzPreRootListController", "hello120hz", "h120"),

    group("Battman 信息", "硬件温度、温控状态与主屏幕亮度限制。", "battman"),
    link("Battman Info", "INSBattmanInfoController", "BattmanInfo", "battman"),

    # 底部「关于」组：不带说明文字，只留诊断与跳转源码两个按钮。
    # 子页面诊断由 INSPanelBridge 实现：弹窗显示 Extras 注入、两
    # bundle 预载结果与 detail 类注册状态，截图即可定位空白原因。
    group("关于", "", "about"),
    button("子页面诊断", "insPanelDiagnostic:", "diagnostic"),
    button("开源代码", "insOpenSource:", "source"),
]


def main():
    if len(sys.argv) != 2:
        sys.exit("用法: patch_root_plist.py <Root.plist>")
    path = sys.argv[1]
    with open(path, "rb") as handle:
        root = plistlib.load(handle)

    root["title"] = "解除温控"
    items = [item for item in root.get("items", [])
             if not str(item.get("identifier", "")).startswith(MARK)]
    items.extend(ITEMS)
    root["items"] = items

    with open(path, "wb") as handle:
        plistlib.dump(root, handle, fmt=plistlib.FMT_XML, sort_keys=False)
    print(f"  patched {path}: +{len(ITEMS)} items")


if __name__ == "__main__":
    main()
