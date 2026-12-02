# iOS 设备在线口径对齐 Android

> 文档类型：Historical Change Record
> 日期：2026-12-02；环境：远程 SSH 服务器
> 分支与起始版本：main / 6163e37

## 依据与范围

测试反馈：同一台割草机，Android 首页在线状态正常，iOS 频繁在「在线」和「离线」之间跳。用户要求 iOS 与 Android 对齐，效果和状态展示同 Android。

## 原因

- App 不自己判在线，两端都转发 SDK 设备模型的在线值，但两个字段口径不同（涂鸦文档）：
  - Android `DeviceBean.getIsOnline()`：设备在局域网或云端在线；
  - iOS `ThingSmartDeviceModel.isOnline`：设备连着 Wi-Fi、局域网或蓝牙任一即在线。
- 割草机是 Wi-Fi + 蓝牙双模设备，首页会自动连蓝牙、掉线时立即强连蓝牙。iOS 上蓝牙连上、断开都会改 `isOnline`，Android 不会。
- 12-01 起首页状态胶囊离线优先写「离线」（此前写 DP5），iOS 的跳变在首页才明显。

## 改动（`ios/Runner/AppDelegate.swift`）

- 新增 `FlowerpotTuyaBridge.deviceOnline(model)`：`isCloudOnline || isLocalOnline`（KVC 按属性名安全读取，两个都读不到时退回 `isOnline`；没有设备模型返回 nil）。
- 三处在线来源改用它：`deviceOnlineStates`（前台 3 秒轮询）、`deviceOnlineUpdate`（在线推送）、`deviceMap`（设备清单、设备信息推送、设备快照）。
- `deviceLinkState` 不改：Wi-Fi 图标本来就按云端 / 局域网，蓝牙图标按 `deviceStatueWithUUID`。
- Dart 不改。文档：`history/other/DEVICE_ONLINE_STATUS.md`（取代「online 含 Wi-Fi/LAN/BLE、不自行改成只看云端」）、`history/other/PRODUCT_RULES.md` §4.8.1、`AI_CONTEXT.md`。

## 效果（同 Android）

- 首页连上、断开蓝牙不再改变在线 / 离线。
- Wi-Fi 断了、只连着蓝牙时 iOS 也显示离线；`publishMowerDps` 第一步 `_requireDeviceOnline` 按离线拦，控制与参数写入弹「设备已离线」（此前 iOS 因蓝牙算在线会放行走蓝牙，Android 一直是拦）。

## 验证

- 服务器没有 Xcode / Flutter，未编译、未真机。`isCloudOnline` / `isLocalOnline` 按涂鸦 iOS 文档，现有 `deviceLinkState` 已用同样方式读取。
- 两端口径依据是涂鸦文档，未对照 SDK 本体。若 iOS 改后仍跳，看联调日志「图标 ← …（cloud= lan=）」：离线那一刻 cloud 为 false 说明 iOS SDK 的云端状态本身在变，需另查。

## 回滚

`deviceOnline` 三处调用改回 `isOnline` 即可。
