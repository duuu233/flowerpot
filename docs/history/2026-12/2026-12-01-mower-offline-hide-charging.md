# 割草机首页离线时不显示充电状态

> 文档类型：Historical Change Record
> 日期：2026-12-01；环境：远程 SSH 服务器
> 分支与起始版本：main / 20c3876

## 依据与范围

产品需求：割草机首页设备显示离线时，电量环下面不再显示「充电中」这类充电状态，电量保留。

## 改动

- `MowerControlPage`：传给 `MowerStatusCard` 的 `chargingLabel` 离线时为 null（「充电中」「已充满」都不显示）；`_tone` 的充电态加在线条件，离线时按电量分档（低电量 / 电量告警照常），闪电动效与充电图标不出现。电量百分比、状态胶囊（离线写「离线」）不变；`MowerDevice.chargingLabel` 本身不改，OTA 充电门禁等仍读原值。
- 文档：`history/other/PRODUCT_RULES.md` §4.13、`AI_CONTEXT.md`。
- 测试：`mower_pages_test.dart` 新增 DP117=charging / full 时离线只剩「电量 80%」、无闪电，重新上线恢复。

## 验证

- 服务器没有 Flutter / Dart 工具链，未运行 `dart analyze`、`flutter test`，未编译、未真机。

## 回滚

还原 `mower_control_page.dart` 两处判断与测试即可。
