# iOS OTA 统一状态回调并过滤重复进度

> 2026-12-14 · work（Windows）· main · 起始版本 8a62292

## 范围与依据

iPhone 升级中百分比增长慢。按[涂鸦 iOS 固件升级文档](https://developer.tuya.com/cn/docs/app-development/ios-device-firmware?id=Kaj1ck2g3jaqs)和 7.11 对应的 DeviceCoreKit 5.29.8 头文件核对，调用新版升级接口时旧回调仍可能到达。旧进度会重复通知 Flutter，旧成败回调会跳过当前组件检查并释放实例。此次仅调整花盆和割草机共用的 iOS 桥接。未安装或更新依赖，未更改固件、平台配置或下发升级。

## 实现

- `ios/Runner/AppDelegate.swift` 移除 `firmwareUpgradeProgress`、`deviceFirmwareUpgradeSuccess`、`deviceFirmwareUpgradeFailure` 和旧百分比换算。iOS 使用 `otaUpdateStatusChanged` 和每 3 秒的 `getFirmwareUpgradingStatus`，移除旧进度、成功和失败回调。按设备和升级会话过滤同阶段重复或回退的进度，保留阶段变化及终态。重接时重置进度并忽略上一会话迟到的查询结果。SDK 版本、Android 和传输流程不变。
- 接回时先发一次 2 或 5 并记住阶段。无效进度视作缺失，首个有效值（含 0）仍发。只过滤进行中事件，弱信号 5005、成功 3、失败 4、超时 7 仍按原顺序处理。保留组件校验和首次见到进行中之前的查询终态保护。
- 结束、接回或退出账号清理会话。保留原始诊断日志以便比较回调和查询。没有调整下载、传输、安装或确认时限，实际总耗时待测。

## 验证与后续

- `flutter test --no-pub test/state_ota_test.dart test/state_ota_confirmation_test.dart test/state_ota_recovery_test.dart test/ota_timing_trace_test.dart` 改前改后均 98 通过、4 失败，失败用例名称一致。1 项为释放状态后产品名异步返回，另 3 项为 3 分钟结果确认弹窗找不到预期的超时或失败文案。Flutter 测试使用模拟事件，不执行原生桥。
- `ios/RunnerTests/RunnerTests.swift` 新增 3 个 XCTest，覆盖重复、回退、无进度、同进度换阶段、接回与新会话。Swift 静态解析与基线比较无新增错误。Windows 无 Xcode，未编译或运行 XCTest，未做 iPhone 实机升级。
- Mac 运行 RunnerTests 后用联调包升级。检查「OTA日志」里有新版状态回调和 3 秒轮询快照。相同阶段与进度可有多条 native 记录，sdk 层只收一次。进度不动时切入安装仍刷新，回前台可接回。核对成功、失败、超时只收尾一次，之后再升级进度从本次开始。对比同设备、同起止版本和网络条件下的分段耗时。

## 回滚

还原本次 iOS 桥接、测试和对应文档即可，依赖无需变更。
