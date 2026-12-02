# iOS 固件升级改用新版接口，与 Android 对齐

> 文档类型：Historical Change Record
> 日期：2026-12-02；环境：远程 SSH 服务器
> 分支与起始版本：main / 780e118

## 依据与范围

测试反馈：iOS 割草机升级一直只提示「固件安装中」，没有升级进度；要求与 Android 交互一致。

## 原因

- Android 走涂鸦 Service API：`startFirmwareUpgrade` + `registerDevOTAListener` 状态回调（阶段码 + 0–100 进度）+ 每 3 秒 `getUpgradeProgress` 查询兜底。
- iOS 走旧接口：`upgradeFirmware` + `firmwareUpgradeProgress`，只有百分比，没有阶段码与查询。
- 旧回调 `progress` 的口径文档没写，桥接按 0–1 乘 100。现场首个进度回调就成了 100%（Dart 98% 起即「固件安装中」），之后 200、300… 超出 0–100 被 Dart 丢掉，界面停在安装中直到成功——说明 SDK 给的是 0–100。

## 改动（`ios/Runner/AppDelegate.swift`）

- 发起：`startFirmwareUpgrade:`（新接口无受理回调，调用即回答已发起，失败由状态回调报）；发起前预检 `canUpgrade=false` 时回 `ota_precheck_failed`，原因取 `remind`（KVC 安全读取，属性不在按可升级）。
- `beginOtaSession`：记本次组件、开每 3 秒 `getFirmwareUpgradingStatus` 查询（计时器强引用设备实例，最长 120 分钟）；`endOtaSession` 在终态、`releaseOta`、退出登录时停。
- `reportOtaStatus`：`device:otaUpdateStatusChanged:` 与查询共用，映射同 Android `TuyaOtaServiceBridge.report`——3 成功、4 失败、7 超时；1 / 2 / 5 / 6 / 13 / 14 / 100 进行中，带阶段码，进度 0–100（越界不转）；只认本次组件；没见过进行中之前，查询拿到的终态按上次残留忽略；错误码 5005 直接失败。
- 接回 SDK 报 2/5 的升级：同样开查询，回一条带阶段码的 running。
- `emitOta` 增加 `stage`、`code`，事件形状与 Android 一致；Dart 解析不变。
- 旧回调 `firmwareUpgradeProgress` 保留：按 0–100 取，只有 0 与 1 之间的小数才当比例；越界不转。
- Dart：`state.dart` `_otaResumeWanted` 注释更新（行为不变，iOS 回前台仍重挂进行中的升级并重开查询）。
- 文档：`history/other/OTA_实现说明.md`、`history/other/PRODUCT_RULES.md` §升级过程的文案、`AI_CONTEXT.md`。

## 验证

- 服务器没有 Xcode / Flutter，未编译、未真机。
- `startFirmwareUpgrade:`、`getFirmwareUpgradingStatus:failure:`、`otaUpdateStatusChanged:`、`ThingSmartFirmwareUpgradeStatusModel`（`upgradeStatus` / `progress` / `type` / `error` / `statusText`）按涂鸦 iOS 文档核对，未对照本机 SDK 7.11 头文件。`otaUpdateStatusChanged:` 是 delegate 可选方法，签名对不上只会不回调，此时进度靠 3 秒查询（编译期会检查的直接调用）。
- 待真机：OTA 调试日志里看「状态回调 / 轮询快照 status=… progress=…」与「delegate firmwareUpgradeProgress … → N%」，核对进度范围与阶段。

## 回滚

还原 `AppDelegate.swift` 的 `startFirmwareUpgrade` 发起段与新增的会话 / 状态方法即可回到旧接口；旧回调换算修正可单独保留。
