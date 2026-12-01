# 割草机首页漏推送兜底、下拉刷新与防叠页

> 文档类型：Historical Change Record
> 日期：2026-12-01；环境：远程 SSH 服务器
> 分支与起始版本：main / 835a1b4

## 依据与范围

反馈：割草机首页（绑定后进入的设备页）电量、充电桩状态等有时停在旧值，设备已经变了，要退回列表再进设备页才更新。用户确认：修叠页、加 3 秒兜底现读（保持 3 秒，不改 1 秒）、首页加下拉刷新（只这一页）。

## 排查结论

- 实时链路完整：原生 SDK 设备监听（Android `IDevListener`，iOS `ThingSmartDeviceDelegate`）→ EventChannel → Repository（不去重）→ `MowerDevice._syncFromDevice` 按 DP 更新 → 页面重画。
- 退回列表本身不刷新；重进设备页 = 重新 `bind` + 现读 SDK 本地设备模型（`deviceSnapshot`）+ 重连蓝牙。能被重进修好，说明 SDK 本地已有新值、只是推送没到页面。
- 确定的缺口：设备列表 `_openDevice` 不防连点，可叠开两套 `MowerHomePage`；上面那套退出时 `release(owner)` 解掉共享单例的绑定（取消上报订阅、移除状态监听），留下那套不再收任何上报。
- 推断（静态代码看不出）：SDK 个别推送没回调到监听时，页面没有兜底重读，电量、充电状态这类变化才报一次的 DP 会一直停在旧值。

## 改动

- `MowerDevice.resyncFromSdk`：现读 SDK 当前设备模型，只补首页用到的 DP2 / 3 / 5 / 13 / 18 / 117 / 118 / 121；规则同 `rereadDps`——读取期间到的实时上报优先（`_appliedDpReads`），下发后等回显的 DP 不盖回（`_awaitingEcho`，§4.26 下发保护）；值没变不 notify；补上时写联调日志「兜底 ← 割草机 SDK 设备模型有未推到页面的值，已补上：…」，用来判断推送是否漏了；读失败静默、防重入。DP101 / DP103 不在内（整包快照路径每次都会逐字节解析 DP101 并写日志，3 秒一次会刷屏；两者由各自页面进页现读，且任意实时上报都会触发整包快照）。
- `MowerControlPage`：原有 3 秒 `_linkTimer` 在 `refreshLink` 之外调 `resyncFromSdk`，App 在前台时才读；首页三栏同在 IndexedStack，切到计划 / 设置栏也照常跑。
- 下拉刷新（只在割草机首页）：`RefreshIndicator` → `_pullRefresh`：`reloadDevices`（涂鸦云端拉家庭设备，SDK 设备模型随之更新）后 `MowerDevice.refreshFromSdk`（整包快照口径 + `refreshLink`，不重置下发保护与倒计时等待）；清单失败且不是没网时 toast 原因。正好一屏的排版改为 `SingleChildScrollView(AlwaysScrollable)` + 可视区高度的 `SizedBox` 包原 `Padding`（排版、key 不变）；放不下的排版原本就可滚动，加 `AlwaysScrollableScrollPhysics`。
- 防叠页：设备列表 `_openDevice` 在列表已不是最上层（`ModalRoute.isCurrent == false`）时忽略点击；`MowerHomePage` 订阅 `AppRoutes.routeObserver`，`didPopNext` 下一帧若 `MowerDevice.isBoundTo(this)` 为 false 就按本页设备重绑（二级页退回时绑定仍是本页的，不动）。
- 测试：设备列表连点只开一个页面；首页 3 秒内补上电量 / 充电 / 状态；首页下拉刷新；叠开两套页面退出上面那套后下面那套仍随上报刷新（`_pumpMowerHome` 新增 `observeRoutes`）；设备层兜底现读补值、无变化不记日志、等回显的 DP3 不盖回。
- 文档：`history/other/PRODUCT_RULES.md` §4.25、`history/other/DEVICE_ONLINE_STATUS.md`「DP实时更新」、`AI_CONTEXT.md`。

## 验证

- 服务器没有 Flutter / Dart 工具链，未运行 `dart analyze`、`flutter test`，未编译、未真机。`dart format` 未跑，控制页缩进为手工调整。
- 真机检查：停在割草机首页让设备回桩充电，3 秒内电量与充电状态自动更新；联调日志如出现「兜底 ←」即说明那次推送没到页面；首页下拉能刷新且排版与原来一致（大屏电量环撑满、小屏可滚动）；列表快速连点割草机只进一个页面。

## 回滚

还原上述源码与测试文件即可；不涉及存储、协议下发与原生桥接。
