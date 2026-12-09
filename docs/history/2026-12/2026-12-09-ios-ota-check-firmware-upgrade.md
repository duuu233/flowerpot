# iOS 查新固件改用 checkFirmwareUpgrade

> 文档类型：Historical Change Record
> 日期：2026-12-09；环境：远程 SSH 服务器
> 分支与起始版本：main / d97647a

## 依据与范围

测试确认 iOS 开蓝牙、关蓝牙升级都比 Android 慢。涂鸦 iOS 固件升级文档没有提速相关的接口或参数；对照文档发现 iOS 查新固件仍用已废弃的 `getFirmwareUpgradeInfo:failure:`（只返回普通固件），文档推荐 `checkFirmwareUpgrade:failure:`（普通固件 + PID 版本固件），并与 `startFirmwareUpgrade:` 配套使用。本次只把查新固件换成推荐接口，不改发起、进度、查询与终态逻辑。

## 改动（`ios/Runner/AppDelegate.swift`）

- `checkFirmware`（设备页提醒、「其他设置」静默检查、升级入口共用）与 `startFirmwareUpgrade` 发起前重查：`getFirmwareUpgradeInfo` → `checkFirmwareUpgrade`。回调形状相同（固件模型列表 / NSError），筛选规则不变：先取 `upgradeStatus` 1，否则 2 / 5 接回；按目标版本与组件匹配；`canUpgrade` 预检；传给 `startFirmwareUpgrade:` 的仍是重查拿到的那一条。
- OTA 调试日志：固件列表每条加 `upgradeMode`（0 普通固件 / 1 PID 版本固件，KVC 安全读取，读不到写 nil）；日志文字里的接口名同步改为 `checkFirmwareUpgrade`。
- Dart 与 Android 未改；`state.dart` 与 `test/state_ota_test.dart` 中描述两端接口的注释更新为当前接口。

## 影响

- 新接口会多返回 PID 版本固件。平台若同时给出普通固件与 PID 版本固件，仍按列表顺序取第一条待升级的（与 Android Service API `getFirmwareUpgradeInfo` 一致）；日志中的 `upgradeMode` 用来核对实际拿到的是哪种。
- 没有依据说明这次替换能缩短升级耗时；iOS 慢的原因仍需按 OTA 调试日志（`[ota-timing]` 与「状态回调 / 轮询快照 status=…」）定位。

## 验证

- 接口声明与 Swift 示例按涂鸦 iOS 文档核对：`- (void)checkFirmwareUpgrade:(void (^)(NSArray<ThingSmartFirmwareUpgradeModel *> *firmwares))success failure:(nullable ThingFailureError)failure;`，Swift 为 `device.checkFirmwareUpgrade({ list in … }, failure: { error in … })`，SDK v3.35.5 起提供。未对照本机 SDK 7.11 头文件。
- 服务器没有 Xcode / Flutter，未编译、未运行测试、未真机。

## 回滚

两处 `checkFirmwareUpgrade` 改回 `getFirmwareUpgradeInfo` 即可；日志的 `upgradeMode` 可保留。
