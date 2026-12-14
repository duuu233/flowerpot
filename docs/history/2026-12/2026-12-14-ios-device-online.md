# iOS 设备在线状态与割草机关机上报

> 2026-12-14 · work（Windows）· main · 起始版本 d27eb29

## 问题与核对

- 割草机关机后列表仍显示在线，控制页仍显示休眠。模拟 DP5=sleep，DP113 实时报 true 但模型仍为 false，改前两页测试均复现。旧处理只取变化编号再读模型，丢掉上报值。DP5 休眠本身不表示离线。
- iPhone 也出现花盆在线却显示离线。12 月 2 日桥接按监听对象的两个分通道字段判断，未使用当前模型的在线通道位。缺少当时的设备日志，不能断定现场原因。
- 对照 [Android 设备管理](https://developer.tuya.com/cn/docs/app-development/devicemanage?id=Ka6ki8r2rfiuu)、[iOS 设备管理](https://developer.tuya.com/cn/docs/app-development/device?id=Ka5cgmmjr46cp)、[双模设备判断](https://developer.tuya.com/cn/docs/app-development/ble?id=Kceufg5kxwh8z)，只读检查 Android 7.5.1 和 iOS DeviceCoreKit 5.29.8、DeviceKit 5.16.0 的公开接口。未更新 SDK、未下发设备命令。

## 修改

- `ios/Runner/AppDelegate.swift` 与 `Runner-Bridging-Header.h`。Android 用 `getDeviceBean(id).getIsOnline()` 和 `onStatusChanged`。iOS 使用 `ThingSmartDeviceModel.deviceModelWithDeviceID:` 读取当前模型，找不到时用清单或监听模型，轮询没有模型则跳过。`isOnline=false` 直接离线；总在线且 `onlineType` 非零时须有 Wi-Fi 或 LAN 位，只有蓝牙不算。总在线但通道位为零时查 `isCloudOnline` 和 `isLocalOnline`，两者都未置位时仅在 SDK 明确报告蓝牙未连接的情况下按双模 Wi-Fi 在线。此兼容路径及实际 SDK 状态传播时序待 iPhone 核验。 Wi-Fi 图标沿用相同判断，蓝牙图标单独读取。
- `lib/src/state.dart`。两端优先用事件中的 DP113，缺少值才读快照。查询期间有更新上报或会话切换则丢弃旧结果。在线值始终取 SDK，无关机上报时等待 SDK 变更。未修改 Android 原生代码。
- 设备列表重试测试明确模拟空产品名，保留设备名断言并核对两台在线、一台离线。

## 验证与交接

- `flutter test --no-pub test/state_reachability_test.dart test/tuya/device_updates_test.dart test/features/mower/mower_live_test.dart test/features/devices/device_list_page_test.dart` 共 79 项通过。另跑 `test/features/mower/mower_pages_test.dart` 在线、离线、关机及休眠相关 12 项通过。覆盖迟到快照、实时上报与快照相反、控制门禁和重新上线。
- Dart 分析无错误，未改动位置留有 2 个警告、2 个提示。Swift 静态解析未增加错误。新增两个 iOS XCTest。Windows 无 Xcode，未运行 iOS 编译、XCTest 或双端真机对照。
- iPhone 核验花盆断网和重连、前后台切换、蓝牙单独连通与 Wi-Fi 同时在线。割草机从休眠关机，检查列表和首页先「已关机」、SDK 离线后「离线」，重新上线后按新状态显示。在桩未上报关机时以 SDK 离线通知为准。
- 回滚可还原本次桥接、共享状态处理、测试及对应说明文件，无依赖变更。
