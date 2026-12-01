# 设备列表接 DP113 关机、割草机首页离线优先显示「离线」

> 文档类型：Historical Change Record
> 日期：2026-12-01；环境：远程 SSH 服务器
> 分支与起始版本：main / 98da58d

## 依据与范围

产品需求：

- 设备列表页：增加监听关机的 DP，上报了关机就按 DP 的值显示对应内容。
- 割草机首页（绑定成功后进入的控制页）：在线状态为离线时优先显示「离线」（与列表页一致）；在线时按 DP 显示状态（工作状态、休眠、关机、充电等，维持现有逻辑）。

关机 DP 即 DP113 `shutdown_report`（平台功能点清单：只上报 bool，true = 非在桩关机、即将断电离线；开机连云首报 false）。DP5 的 `sleep` 是「休眠」，与关机无关。

## 现状

- 列表胶囊自 2026-10-14 起只按涂鸦 SDK online 显示在线 / 离线，DP113 不参与（2026-09-28 曾显示「已关机」且优先于离线）。
- 首页状态胶囊：`shutdown ? '已关机' : DP5`，不看在线状态；离线时仍显示离线前最后一次的 DP5（例如「随机割草」），与列表的「离线」不一致。
- 「已关机」判定只有一份：`FlowerpotState.isMowerShutdown`（DP113 实时报 true 置位，DP113=false 或离线后重新上线清除；拉清单时离线 + 快照 true 预置，在线旧值不认）。

## 决定

两页用同一优先级，保证「目的与列表页状态一致」：

1. 涂鸦 online 为离线 → 「离线」；
2. 在线且 `isMowerShutdown` → 「已关机」；
3. 在线未关机 → 列表「在线」，首页 DP5 工作状态。

需求原文把「关机」列在首页「在线」分支里，且要求首页离线优先，所以列表也按离线优先；若列表改成关机优先，断电离线后列表写「已关机」、首页写「离线」，两页会不一致。实际效果：关机后到涂鸦判离线之前，两页都写「已关机」；判离线后两页都写「离线」。

## 改动

- `device_list_page.dart`：`_DeviceListCard` / `_OnlinePill` 新增 `shutdown`（取 `state.isMowerShutdown`）；离线 →「离线」，在线且关机 →「已关机」（灰色，同离线），否则「在线」。花盆不会报 DP113，表现不变。
- `mower_control_page.dart`：`MowerStatusCard.statusLabel` 改为 `!online ? '离线' : shutdown ? '已关机' : DP5`。黄条（关机提示 / 故障）、电量行（DP117 充电文案）、按钮门禁不变。
- `state.dart`：`isMowerShutdown`、`_seedMowerShutdown` 注释按新规则改写。
- 文档：`history/other/PRODUCT_RULES.md`（DP113 条目、§4.8.1）、`history/other/DEVICE_ONLINE_STATUS.md`（列表与控制、真机检查）。
- 测试：`device_list_page_test.dart` 新增实时 DP113 → 已关机 → 离线 → 开机回到在线；helper 可传入 repository。`mower_pages_test.dart` 新增首页胶囊 DP5 → 离线 → 重新上线 → 已关机 → 离线（黄条仍是关机提示）。原有「列表在线值只认涂鸦：DP113 true」用例结果不变（在线旧值不认、离线写离线）。

## 验证

- 服务器没有 Flutter / Dart 工具链，未运行 `dart analyze`、`flutter test`，未编译、未真机。
- 真机检查：割草机非在桩关机后，列表与首页先写「已关机」，涂鸦判离线后两页都写「离线」；在线割草机断网 / 断电（未报 DP113）时首页写「离线」而不是离线前的工作状态；重新上线后首页回到 DP5。

## 回滚

还原上述源码与测试文件即可；不涉及存储、协议下发与原生桥接。
