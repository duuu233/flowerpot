# 割草机时间同步改走 DP121（固件回复 V2）

> 文档类型：Historical Change Record
> 日期：2026-12-07；环境：远程 SSH 服务器
> 分支与起始版本：main / 1482d0c

## 依据与范围

《割草机时间同步_APP对接说明_V2.1》与固件《割草机时间同步 V2.1 固件回复（2026-12-07 修订版）》（`docs/reports/2026-12-07-割草机时间同步V2.1_固件回复V2.md`），固件已按修订版更新：

- 只用 DP121 收发：上报 `{st, et, t, now, tz, dst}`，App 对时下发 `{st:0, et:0, t:0, now, tz, dst:255}`；DP106 / 107 / 108 / 114 不再使用；
- st / et / now 仍是 UTC 秒，60 / 300 秒兜底上报恢复；
- 夏令时机器按欧洲规则自动切换、只读，下发 dst 非 255 回 0x44；
- 时区只支持整点（60 的倍数、±720 分钟内），非法回 0x40；
- 当前计划在校时时平移 / 截断 / 结束，跨天也回成功；重叠时下一段自动计划被跳过。

App 原来的时间同步页还在发 DP106 → 107 → 108 → 114，新固件不处理，对不了时。

## 改动

- DP121 解析（`MowerCurrentPlan`）：读 `tz`（±1440 内整数）与 `dst`（0~120 内整数），缺字段或认不出为 null、不作废整帧；`hasClock`（有 tz = 新固件）、`offsetMinutes` = tz + dst；`sameFrame` 加比 tz / dst。
- 新增 `mower_time_sync.dart`：
  - `MowerPhoneZone`：手机标准时区取当年 1 月 1 日与 7 月 1 日偏移中较小的，当前偏移大于它即处于夏令时；`supported` = 整点且 ±12 小时内；
  - `MowerClockCheck`：一帧新鲜 DP121 与手机比较——时间差 = 收到时手机 UTC − now，≥ 5 分钟算不准；时区不同（只在手机时区机器设得了时算）、只有夏令时不一致、半点时区、老固件；动作 none / silent（无计划、时区一致、只差时间：直接发 now）/ prompt（时区不同或有计划）；
  - `MowerClockCommand.payload`：下发 JSON，now 不设 0、tz 不设 32767、dst 固定 255；
  - `MowerClock`：UTC 换机器墙上时间（UTC + tz + dst，标 UTC 的 DateTime 只读字段），偏移未知退回手机本地时间；
  - `MowerClockSyncResult`：对时结果 notSent / accepted / rejected / noResult。
- `MowerDevice`：
  - 删 `timeSyncEnable` / `timezoneIndex` / `dstEnable` / `deviceTimeUtcSeconds` 与 `setTimeSync`；
  - 实时上报（`changedDps` 含 121 且带值）的 DP121 记为 `clockFrame` / `clockFrameAt`（收到时本机时刻），快照、3 秒兜底现读、整包快照里的帧不记；
  - `syncClock`：下发 DP121，登记 DP115 跟踪（DP121 不用 val 匹配、不和控制命令互相挤掉），最多等 10 秒 DP115；成功后再查一次 DP121；
  - `queryClock`：0x08 主动查询 DP121（离线 / 已关机不查）；`machineOffsetMinutes`；`phoneZone`（用例可换）、`phoneNow`。
- `MowerDp`：删 106 / 107 / 108 / 114 常量、标识符与 25 条时区表 `MowerTimezone`；DP121 注释改为双向。
- 0x08 查询桥接 `queryDps`（新增方法通道）：
  - Android：反射调涂鸦 `IThingDevice.getDpList(List<String>, cb)`，没有就单条 `getDp(String, cb)`（SDK 7.5.1 解包时确认有），都没有回 unsupported；8 秒没回调回 timeout；
  - iOS：运行时按 selector 调 `getInitiativeQueryDpsInfoWithDpsArray:success:failure:`（没有就回 unsupported，不影响编译），8 秒兜底；
  - Dart：`TuyaRepository.queryDps`（不抛错，回 `{ok, code?, message?, via?}`）、`FlowerpotState.queryMowerDps`（离线不查）；结果随实时上报到达。
- 时间同步页（`MowerTimeSyncPage`）重做，沿用原卡片与底部按钮样式：去掉开启 / 自动设置 / 时区下拉 / 启用夏令制；显示手机时间与时区、割草机时间与时区（夏令时自动）、时间差；底部「立即同步」下发 now + 手机标准时区（半点 / 超范围只发 now），机器有计划先确认平移；按 DP115 提示成功 / 拒绝文案 / 未收到确认；说明行：读取中、老固件请升级、差 5 分钟以上、时区不同、半点时区、只有夏令时不一致、有任务会平移、夏令时自动。进页先 0x08。
- 首页（`MowerControlPage`）：打开首页、回到前台（`AppLifecycleListener.onResume`）先 0x08，等这之后实时收到的 DP121 比较一次：none 不动；silent 直接下发 now；prompt 弹「同步割草机时间」（时区不同、相差分钟、有任务会平移且下一段可能被跳过），确认后下发 now（+ tz），取消后同一台设备当天不再提醒（SharedPreferences `mower_clock_prompt_declined.<设备 id>` 记日期）；老固件只记日志。弹窗与设备告警 / 设备异常共用队列。
- 机器时间显示：首页计划卡的日期、星期、时段进度（含重画时刻），手动计划起止，启动时长的「距离今天 18:00」改按机器墙上时间；老固件没有 tz 时按手机，与原来一致。`mowerStartMaxHours` 认标 UTC 的墙上时间。
- 测试：新增 `mower_time_sync_test.dart`（解析、下发 JSON、手机时区、比较矩阵、墙上时间、18:00）；`mower_live_test.dart` 去掉 106–114，新增对时下发 + DP115 成功 / 拒绝、0x08 与实时帧三条；`mower_dp_codec_test.dart` 删时区表两条；`mower_pages_test.dart` 时间同步页按钮改「立即同步」；Mock 仓库加 `queryDps`。

## 取舍

- 无计划、时区一致、只差时间时不弹窗直接校时（2026-12-03 方案确认第三节、固件回复 V2 §10-5）；同步失败也只记日志。
- 只有夏令时不一致（冰岛、欧洲以外地区）不提醒：dst 只读，下发改不了（12-07 App 回复第二节）。
- 老固件首页不弹升级提示，只在时间同步页说明（试点设备已升级；每天弹会打扰）。
- 时间同步页「立即同步」总是带 now；手机时区机器设得了就一起带 tz（与机器相同也带，等同重设）。
- 机器墙上时间 = 手机 UTC + 机器 tz + dst（不按机器自己的 now 推算）：差 5 分钟以上会自动校时。

## 需联调确认

- 涂鸦平台 DP121 须为「可下发可上报」，否则下发失败（协议 V3.0 写的是只上报）；长度 255 够用。
- 0x08：Android `getDpList` / `getDp`、iOS `getInitiativeQueryDpsInfoWithDpsArray` 实际能否触发设备上报，DP121 没变时设备是否也上报（固件只在上报时机里写了「连云 / 0x08」）；iOS 方法名与 DP 号参数格式（字符串）按 SDK 头文件核对。查询不成功时 App 等兜底上报（有计划 60 秒 / 无计划 300 秒）。
- DP121 下发的 DP115 是否带 `val`（App 对 DP121 不比 val）。
- 0x35 何时回仍未写明，按「设备正忙，请稍后重试」提示。

## 验证

- 服务器没有 Flutter / Dart、Android、Xcode 工具链：未运行 `dart analyze`、`flutter test`，Kotlin / Swift 未编译，未真机、未联调；`git diff --check`、括号配对检查通过。

## 回滚

还原本次提交：`MowerDevice.setTimeSync` 与 DP106 / 107 / 108 / 114、`MowerTimezone` 恢复，时间同步页恢复原四项；删 `mower_time_sync.dart`、`queryDps` 三端桥接与新增测试。
