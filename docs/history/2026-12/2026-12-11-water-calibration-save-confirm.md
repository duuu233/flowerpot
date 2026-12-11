# 水位校准：保存回执没等到时不再让用户重发，改为确认设备结果

> 文档类型：Historical Change Record
> 日期：2026-12-11
> 环境：SSH
> 分支与起始版本：main / fd53848
> 范围：`FlowerpotState` 水位校准、`WaterLevelCalibrationPage`、iOS 桥接 `publishDps`、测试
> 当前权威文档：`AI_CONTEXT.md`（DP 140 水位校准一条）

## 背景

iPhone 13 现场：水位传感器校准走到 4/4 点「完成校准」，设备屏显示保存成功，App 却弹出「校准数据异常，请从第 1 步重新开始」。

App 原来的判定：发 DP140 = `step4` 后 10 秒内等 DP160 `calib:step4:ok/fail`，只认推送。

- 10 秒内没等到：只提示「未收到设备确认」，页面停在 4/4，主按钮仍是「完成校准」；
- 用户再点一次就又发一次 `step4`。设备第一次已经保存并退出校准，对第二次回 fail，App 于是显示「从第 1 步重新开始」；
- 推送晚到的 ok 没人收，被丢掉。

iOS 另有一处与割草机不一致：花盆的 `publishDps` 每次新建一个临时 `ThingSmartDevice` 却不持有它，方法一返回就可能被释放，下发回调可能迟到或不回；割草机的 `publishDpsWithMode` 早已在闭包里持有实例。

## 变更内容

| 文件或模块 | 变更 |
| --- | --- |
| `lib/src/state.dart` | `_publishCalibration` 下发前先读 SDK 设备模型里的 DP160（`rawDps` → 原生 `deviceSnapshot`）当基准。10 秒内没推送时再读一次模型，**和基准不同、又是本步回执**才算数（不会把上一轮留下的旧值当结果）。第 4 步（保存）还会 `queryDps` 请设备重报 DP160，再等 `calibrationSaveGrace`（10 秒），最后再读一次模型；都没有返回 `code: 'save_unconfirmed'`，并记下基准。新增 `confirmWaterLevelCalibration`：用记下的基准，先读模型，再请设备重报并等 10 秒，**不重发 `step4`**。采样步（1~3）没等到时只多读一次模型，仍是 `receipt_timeout`、重发本步。补查与「推送未到、从模型拿到回执」都写联调日志。 |
| `water_level_calibration_page.dart` | 第 4 步返回 `save_unconfirmed` 时进入「待确认」：正文改为「还没收到设备的保存结果。请看设备屏幕，或点「重新确认」再查一次」，主按钮改为「重新确认」（调 `confirmWaterLevelCalibration`），底部按钮改为「退出」。退出只弹「退出校准」确认框，**不发 `step5`**（设备多半已保存并退出校准）。取消页面 3 分钟看门狗，避免误报「校准已超时」。确认到 ok 进成功页，确认到 fail 进失败页。 |
| `ios/Runner/AppDelegate.swift` | `publishDps` 优先用 `watched` 里的实例，并在成功 / 失败闭包里持有 `device`（同 `publishDpsWithMode`）。 |
| `test/state_water_calibration_test.dart` | 新增 6 个用例：正常推送回执、推送漏了但模型已是 `step4:ok`、先 `save_unconfirmed` 再确认成功且不重发 `step4`、重报后推送 fail、模型里是发送前的旧值不算、采样步超时不请设备重报。 |
| `test/state_backend_integration_test.dart` | 删去「sends 0 through 3 and cancel 5, never 4」。它写于 10-19 回执等待加入之前，从没模拟回执，按现在的流程每步都会超时失败；下发顺序与取消发 `step5` 的判据挪进新用例。 |
| 文档 | `AI_CONTEXT.md` DP 140 一条（原写「`step4` 保留且不调用」，自 10-19 起已不成立）、`docs/history/README.md`、`docs/reports/2026-12-11-花盆APP改动说明.md`、`docs/README.md`。 |

## 关键决策

- **保存结果没确认时不重发 `step4`**：设备已保存并退出校准时，重发只会得到 fail。宁可让用户看设备屏幕、点「重新确认」。
- **退出不发 `step5`**：协议里 `step5` 是「丢弃暂存」，设备已退出校准时发它没有意义，也不确定固件怎么处理。万一设备其实没收到 `step4`、仍停在校准页，约 3 分钟后会被设备看门狗自动取消。
- **用 SDK 设备模型兜底**：涂鸦 SDK 收到上报会更新设备模型，即使回调没推给 App。读到的值必须和下发前不同才算这次的结果。
- 采样步（1~3）保持「重发本步」（协议 §5.5），只多读一次模型。

## 外部操作

无。

## 验证结果

- 本机（SSH 开发机）没有 Flutter / Dart SDK、Xcode：`flutter analyze`、`flutter test` 未运行，iOS 未编译，未真机。
- `test/features/devices/water_level_calibration_dialog_test.dart` 引用的 `widgets/water_level_calibration_dialog.dart` 已于 10-19 删除，`device_other_settings_page_test.dart` 里的校准用例也还按旧弹窗写，这两处是既有问题，本次未动。

## 未完成项与风险

- 根因只能从代码推断（最可能是保存回执没在 10 秒内到 App），需用 iPhone 测试包复现一次，看联调日志里 `下发 → {140: step4}` 的次数、有无 `回执 ← DP160 calib:step4:…`、有无「推送未到」「请设备重报」几行。
- `queryDps`（0x08）重报 DP160 时，值没变的话涂鸦会不会推，与割草机 DP121 同样待确认；推不到时靠读设备模型。
- 本地跑 `flutter analyze` 与 `flutter test test/state_water_calibration_test.dart`。

## 回滚或恢复

回退本次提交即可。
