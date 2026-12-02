# 割草机首页不显示离线前的 DP18 故障

> 文档类型：Historical Change Record
> 日期：2026-12-02；环境：远程 SSH 服务器
> 分支与起始版本：main / 780e118

## 依据与范围

测试反馈：绑定成功后先没接信号线，首页黄条提示「信号丢失」（DP18 第 5 位 boundary）；关机、接好信号线再开机，设备显示信号正常，App 首页仍提示「信号丢失」。

## 原因

App 的黄条只按 DP18 的值显示，值只在收到新的 DP18 时才变。设备离线后，涂鸦 SDK / 云端里的 DP18 停在离线前最后一次上报的值；设备开机后到重报 DP18 之前，App 进页快照、3 秒兜底现读、下拉刷新读到的都是这份旧值。协议 V3.0 §3.1 写了开机连云全量上报与 DP18 60 秒兜底（四层全 0 时 300 秒），设备若在全量上报里没带 DP18，最长要等兜底周期才会清掉。

App 侧收到 DP18 实时上报的链路（原生 `onDpUpdate` / `dpsUpdate` → 仓库 → `MowerDevice._readSnapshot`）没有过滤，收到 0 会立即隐藏黄条。现场是哪一种（设备没重报，还是重报了 App 没收到）要看联调日志里开机后有没有「上报 ← 割草机 DP18 fault=0」。

## 改动

- `MowerDevice._faultStale`：进页时设备离线，或在线 → 离线那一下置位；收到带 DP18 的实时上报（`changedDps` 含 18）才清。整包快照、兜底现读、下拉刷新读到的 SDK 值不清（可能就是旧值）。只在在线 → 离线时置位：开机连云的上报可能比上线回调先到，离线期间每次状态通知都置位会把新值又判成旧值。
- `visibleFaultBitmap` / `visibleFaultMessage`：在线且不旧时才等于设备值。`MowerControlPage` 黄条、「设备告警」弹窗改用它们；`faultBitmap` / `faultMessage` 仍是设备原值。
- 离线时有故障位会写一条联调日志「黄条 · 割草机离线：DP18=… 是离线前的值……」。
- 文档：`history/other/PRODUCT_RULES.md` §首页黄条 DP18、`AI_CONTEXT.md`。
- 测试：`mower_pages_test.dart` 新增离线隐藏、上线未重报不显示（含 3 秒兜底）、重报 0 正常、上报先于上线回调时按新值显示并弹告警。

## 取舍

- 离线时也不显示 DP18 故障（同 12-01 离线不显示充电状态）；关机提示（DP113）照旧。
- 进页时设备在线就按快照显示：App 没看到离线过，分不出 SDK 里的值新旧。
- 「设备告警」弹窗：离线前弹过、开机后设备重报同一故障时不重弹（黄条照常显示）；中间报过 0 再出现才算新故障。

## 验证

- 服务器没有 Flutter / Dart 工具链，未运行 `dart analyze`、`flutter test`，未编译、未真机；`git diff --check` 通过。

## 回滚

还原 `mower_device.dart` 中 `_faultStale` 与 `visibleFault*`，`mower_control_page.dart` 两处改回 `faultBitmap` / `faultMessage`，删新增测试。
