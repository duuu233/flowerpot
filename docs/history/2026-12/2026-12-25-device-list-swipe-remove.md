# 设备列表左滑移出设备

> 2026-12-25 · ssh（Linux，无 Flutter）· main · 起始版本 a2a76a5

## 需求

设备列表左滑显示「移出设备」，点击后二次确认，确认后移出（等于解绑）。设置页原有的移除功能保留。设备在线时收到通知、清除配网数据并进入待配网；离线时上线后执行。App 监听 `onDeviceRemoved` 并刷新界面。

## 修改

- 新增 `lib/src/design_system/widgets/layout/app_swipe_action.dart`：左滑只露出按钮，再点按钮才执行。同时只滑开一行；点行、滑别的行、上下滚动都会收回。不引入第三方依赖。
- `device_list_page.dart`：每行接上左滑操作，花盆和割草机相同，离线也可用。确认文案分在线、离线两种。确认后调用 `removeDevice(resetFactory: false)`，和设置页「移除设备」同一条路，不下发 DP141。确认框打开期间设备已被别处解绑时，不再重复解绑。
- `state.dart`：移出的不是当前选中设备时，不再改动选中项；列表刷新未返回时移出的设备，不会被旧清单带回来。
- 原生未改。`onDeviceRemoved` 对应的监听两端已有：Android `IDevListener.onRemoved`，iOS `deviceRemoved:` 与 `home:didRemoveDeivice:`，经 `DeviceUpdate.removed` 从列表删除并刷新。

「在线立即清配网、离线上线后执行」由涂鸦和设备固件完成，App 只发起解绑，不补发指令。

## 验证

- `test/features/devices/device_list_page_test.dart` 新增 6 项：左滑与收回、单行展开、取消与确认、离线移出、收到移除事件、刷新中移出。
- 本机没有 Flutter，**未运行 analyze / test，未编译、未真机**，只核对了括号配平和引用。
- 待真机：在线设备移出后是否进入待配网；离线设备移出后再上电是否进入待配网；两台手机登录同一账号，一台移出后另一台列表是否自动消失。
- 首次安卓打包报 `CustomSemanticsAction` 未定义：漏了 `package:flutter/semantics.dart` 导入，已补。
