import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../devices/presentation/device_online_guard.dart';

import '../../../app/flowerpot_app.dart';
import '../../../design_system/design_system.dart';
import '../mower_ui.dart';
import '../mower_device.dart';
import '../mower_dp.dart';
import '../mower_command_result.dart';
import '../mower_current_plan.dart';
import '../mower_time_sync.dart';
import '../mower_work_countdown.dart';
import 'widgets/mower_card.dart';
import 'widgets/mower_status_card.dart';
import 'widgets/mower_work_countdown_view.dart';
import 'widgets/mower_start_dialog.dart';

/// 割草机首页（`docs/UI/v2/割草机/割草机-控制.png` 及其三张状态图）。
///
/// ## 这一页的 DP（2026-09-18 接线）
///
/// | 元素 | DP |
/// | --- | --- |
/// | 电量环 | DP13 battery_percentage（充电态看 DP117） |
/// | 状态胶囊 | DP5 status（2026-10-30 起后面不再跟倒计时） |
/// | 黄色提醒 | DP18 fault（位图 → 文案，见 [MowerFault.messages]；离线及离线后设备未重报 DP18 时不显示，见 [MowerDevice.visibleFaultBitmap]）；没有故障时显示实时提醒：DP111 抬起位 / DP120 事件码 44·144 → 已抬起 / 已落地，DP5=12 → 正在脱困（[MowerDevice.liveNotice]） |
/// | 今日计划 / 手动计划 | 倒计时为 0 或 DP121 t≠2：今日计划，DP101 mow_schedule 解析出来的今天那一组（**不存数据库**）；倒计时 > 0 且 DP121 t=2：手动计划，起止取 DP121 st / et。右侧工作时间倒计时：DP119 下发后先转圈等 DP121，之后按 DP121 剩余显示，剩余为 0 或无计划隐藏（[MowerDevice.visibleWorkEndsAt]） |
/// | 停止 / 继续 | DP2 switch_go |
/// | 自动 / 定点 / 回归 | DP3 mode = smart / spot / goto_charge |
/// | 自动/定点新任务的割草时间 | DP119 operating_time（整数小时）；继续不重写 |
///
/// ## 四颗按钮的规矩（2026-09-18 用户口径，逐条）
///
/// 1. **启动/停止优先级最高**：按下「停止」、设备报 DP5=paused 时，左边三颗不能点，「继续」后恢复；
///    其余时候（包括刚开机的待机，DP2=false）DP3 不等于这颗就能点（2026-09-23 更正）；
/// 2. 按钮文案按 DP2 值：true 显示「停止」（点了下发 false），false 显示「继续」（点了下发 true）；
/// 3. 左边三颗**不能重复点**：`DP3 == 这颗` 就置灰；
/// 4. 待机时「继续」置灰；停止/故障后恢复只发 DP2=true，不重写 DP119；
/// 5. 点左边三颗前先看 **DP118 盖子**：没合盖就弹窗、**不下发**；
/// 6. 设备报在桩等待充电/雨停（DP5=9/10 或 DP3=6/7）时「停止/继续」置灰（2026-10-22，V3.0 拒绝码 54/35/49）。
///
/// 2026-09-23 起只接真机：只读 DP（盖子/故障/电量/充电）全部以设备上报为准，
/// 原来长按电量环的模拟上报面板已删。标题是设备在涂鸦里的名字。
///
/// ## DP18 设备告警弹窗（2026-09-28 产品）
///
/// 这一页捕捉涂鸦上报的 DP18 故障位图：出现**新的**故障位就弹「设备告警」，内容是每个故障位对应的文案
/// （[MowerFault.messages]，一行一条），按钮「我知道了」。
/// - 同一组故障只弹一次：设备每 60 秒会重报同值（协议 V2.5 §4 周期兜底），不能每次都弹；
/// - 故障位清掉之后再出现，算新故障，再弹；弹窗开着时又来了新故障，关掉后接着弹；
/// - 只在用户看着这一页时弹：外壳是 IndexedStack，切到「计划 / 设置」这一页还活着（[active] 为 false），
///   上面压着二级页时也不弹；回到这一页后按当前故障补弹。
///
/// ## 时间同步（2026-12-07，时间同步 V2.1 + 固件回复 V2）
///
/// 打开首页、App 回到前台：先请机器上报 DP121（0x08，[MowerDevice.queryClock]），等到**这之后实时收到**的
/// 那一帧再和手机比较（[MowerClockCheck]），SDK 缓存里的旧帧不用；查询没回就等机器兜底上报。
/// - 老固件（DP121 没有 `tz`）：不下发，只记日志（时间同步页提示升级）；
/// - 时区一致、时间差 < 5 分钟：不动；只有夏令时不一致、手机在半点时区：不提醒；
/// - 机器没有计划、时区一致、时间差 ≥ 5 分钟：不提醒，直接下发 `now`；
/// - 时区不同，或机器有计划（同步会平移当前任务）：弹「同步割草机时间」，确认后下发；取消后同一台设备
///   当天不再提醒（本机记日期）。
/// 弹窗与「设备告警」/「设备异常」共用一个队列，不叠弹；只在用户看着这一页时处理。
/// 计划卡的日期、星期、时段进度，手动计划起止，启动时长的「距离 18:00」都按机器本地时间（UTC + tz + dst）算，
/// 老固件按手机时间。
class MowerControlPage extends StatefulWidget {
  const MowerControlPage({
    super.key,
    this.active = true,
    this.now = DateTime.now,
  });

  final DateTime Function() now;

  /// 这一栏此刻是不是用户正看着的那一栏（外壳切走了页面还活着）。
  final bool active;

  @override
  State<MowerControlPage> createState() => _MowerControlPageState();
}

class _MowerControlPageState extends State<MowerControlPage> {
  MowerDevice get _device => MowerDevice.instance;

  /// 每 3 秒按涂鸦的分通道状态刷新两个图标；蓝牙掉了顺带后台重连（节流见 MowerDevice）。
  Timer? _linkTimer;

  /// 设置割草时间期间，被点击的按钮显示公共居中 loading。
  String? _checking;
  bool _operationInProgress = false;

  /// 已经弹过、而且还在报的故障位（DP18）。清掉的位会从这里拿掉，再出现就重新弹。
  final Set<int> _faultShown = <int>{};
  bool _faultDialogOpen = false;
  bool _faultCheckScheduled = false;
  StreamSubscription<({MowerCommandResult result, int generation})>?
  _commandSub;
  final List<({MowerCommandResult result, int generation})> _commandNotices =
      [];

  /// 这一轮时间比较从什么时候开始（打开首页 / 回到前台时记下并发 0x08）：只认这之后实时收到的 DP121。
  /// 比较过一次就清掉，下次打开 / 回前台再来。
  DateTime? _clockCheckSince;
  late final AppLifecycleListener _lifecycle;

  @override
  void dispose() {
    _lifecycle.dispose();
    _linkTimer?.cancel();
    unawaited(_commandSub?.cancel());
    _device.removeListener(_scheduleFaultCheck);
    super.dispose();
  }

  @override
  void didUpdateWidget(MowerControlPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 切回这一栏：按当前故障补弹
    if (widget.active && !oldWidget.active) _scheduleFaultCheck();
  }

  /// 设备一有变化（包括 DP18 上报）就在这一帧画完后看一眼故障位——不在通知回调里直接弹，
  /// 免得撞上正在构建的页面。
  void _scheduleFaultCheck() {
    if (_faultCheckScheduled) return;
    _faultCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _faultCheckScheduled = false;
      _checkFault();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _checkFault() {
    if (!mounted ||
        !widget.active ||
        _faultDialogOpen ||
        _operationInProgress) {
      return;
    }
    if (ModalRoute.of(context)?.isCurrent == false) return;
    _commandNotices.removeWhere(
      (event) => event.generation != _device.bindingGeneration,
    );
    if (_commandNotices.isNotEmpty) {
      final event = _commandNotices.removeAt(0);
      unawaited(_showCommandNotice(event.result));
      return;
    }
    // 已关机（DP113）：关机前留下的故障位不弹，开机后按新上报再判。
    // 离线、或离线后重新上线但设备还没重报 DP18：离线前的旧故障不弹（2026-12-02）。
    final bitmap = _device.shutdown ? null : _device.visibleFaultBitmap;
    if (bitmap != null) {
      final active = MowerFault.activeBits(bitmap).toSet();
      _faultShown.retainAll(active);
      if (active.difference(_faultShown).isNotEmpty) {
        unawaited(_showFaultDialog(bitmap, active));
        return;
      }
    }
    // 故障都处理完了，再看时间同步要不要提醒（同一个队列，不和告警叠弹）。
    _checkClock();
  }

  /// 打开首页 / 回到前台：记下开始时刻，请机器上报 DP121（0x08）。比较在收到之后的那一帧时做
  /// （[_checkClock]，跟着设备通知走）。
  void _startClockCheck(String reason) {
    if (!mounted) return;
    _clockCheckSince = _device.phoneNow();
    unawaited(_device.queryClock(FlowerpotScope.of(context), reason: reason));
  }

  /// 本轮比较等到了新鲜 DP121 就比一次。
  void _checkClock() {
    final since = _clockCheckSince;
    final frame = _device.clockFrame;
    final at = _device.clockFrameAt;
    if (since == null || frame == null || at == null || at.isBefore(since)) {
      return;
    }
    _clockCheckSince = null;
    unawaited(_handleClock(frame, at));
  }

  Future<void> _handleClock(MowerCurrentPlan frame, DateTime at) async {
    final state = FlowerpotScope.of(context);
    final check = MowerClockCheck.evaluate(
      frame: frame,
      receivedAt: at,
      phone: _device.phoneZone(),
    );
    state.logMowerInteraction(_clockCheckLog(check));
    if (!_device.online || _device.shutdown) return;
    switch (check.action) {
      case MowerClockAction.none:
        return;
      case MowerClockAction.silent:
        await _device.syncClock(
          state,
          setNow: true,
          reason: '自动校时：无当前计划、时区一致、时间差 ${check.diffMinutes} 分钟',
        );
      case MowerClockAction.prompt:
        final id = _device.deviceId;
        if (id == null) return;
        if (await _clockPromptDeclinedToday(id)) {
          state.logMowerInteraction('时间同步 · 今天已在提醒里取消过，这台割草机今天不再提醒');
          return;
        }
        if (!mounted) return;
        await _showClockPrompt(check, id);
    }
  }

  static String _clockCheckLog(MowerClockCheck check) {
    final frame = check.frame;
    if (check.oldFirmware) {
      return '时间同步 · 割草机 DP${MowerDp.scheduleCurrent} 没有 tz（老固件），不下发对时，需先升级固件';
    }
    final phone = check.phone;
    final action = switch (check.action) {
      MowerClockAction.none => '不用同步',
      MowerClockAction.silent => '直接校时',
      MowerClockAction.prompt => '提醒后同步',
    };
    return '时间同步 · 比较：手机 ${MowerClock.offsetLabel(phone.standardMinutes)}'
        '${phone.dstOn ? '（夏令时）' : ''} / 割草机 tz=${frame.timezoneMinutes} '
        'dst=${frame.dstMinutes}，时间差 ${check.diffSeconds} 秒，'
        '计划 t=${frame.type.index}'
        '${check.zoneUnsupported ? '，手机时区非整点或超出 ±12 小时（不下发 tz）' : ''}'
        '${check.dstDiffers ? '，只有夏令时不一致（只读，不提醒）' : ''} → $action';
  }

  static String _clockDeclineKey(String id) => 'mower_clock_prompt_declined.$id';

  String _todayText() {
    final today = _device.phoneNow();
    return '${today.year}-${today.month}-${today.day}';
  }

  Future<bool> _clockPromptDeclinedToday(String id) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      return preferences.getString(_clockDeclineKey(id)) == _todayText();
    } catch (_) {
      return false;
    }
  }

  Future<void> _rememberClockDeclined(String id) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(_clockDeclineKey(id), _todayText());
    } catch (_) {
      // 记不下来只是今天可能再提醒一次。
    }
  }

  Future<void> _showClockPrompt(MowerClockCheck check, String id) async {
    final generation = _device.bindingGeneration;
    bool current() =>
        mounted &&
        widget.active &&
        _device.deviceId == id &&
        _device.bindingGeneration == generation &&
        ModalRoute.of(context)?.isCurrent != false;
    if (!current() || _faultDialogOpen) {
      // 这会儿弹不了（切走了 / 别的弹窗开着）：下次打开或回前台再比。
      return;
    }
    _faultDialogOpen = true;
    try {
      final state = FlowerpotScope.of(context);
      final machineZone = MowerClock.offsetLabel(check.frame.timezoneMinutes!);
      final phoneZone = MowerClock.offsetLabel(check.phone.standardMinutes);
      final lines = <String>[
        if (check.zoneDiffers)
          '手机所在地区的时区（$phoneZone）与割草机（$machineZone）不一致，同步后割草机按手机时区设置。',
        if (check.timeOff) '割草机时间与手机相差约 ${check.diffMinutes} 分钟。',
        if (check.hasPlan)
          '割草机正在执行任务，同步后任务时间会随之平移；平移后若与下一段计划重叠，下一段计划会被跳过。',
        '是否同步割草机时间？',
      ];
      state.logMowerInteraction('弹窗 → 同步割草机时间：${lines.join(' ')}');
      final confirmed = await showAppDialog(
        context,
        title: '同步割草机时间',
        message: lines.join('\n'),
        icon: Icons.schedule_rounded,
        confirmLabel: '同步',
        barrierDismissible: false,
      );
      if (!mounted) return;
      if (confirmed != true) {
        state.logMowerInteraction('时间同步 · 用户取消，这台割草机今天不再提醒');
        await _rememberClockDeclined(id);
        return;
      }
      if (!current() || !_device.online || _device.shutdown) return;
      final result = await _device.syncClock(
        state,
        setNow: true,
        timezoneMinutes: check.sendTimezone,
        reason: '首页提醒后确认',
      );
      if (!mounted) return;
      switch (result.status) {
        case MowerClockSyncStatus.accepted:
          showAppMessage(context, '时间同步成功');
        case MowerClockSyncStatus.rejected:
          await showAppNoticeDialog(
            context,
            title: '时间同步未生效',
            message: result.rejectionMessage,
            icon: Icons.error_outline_rounded,
          );
        case MowerClockSyncStatus.noResult:
          showAppMessage(
            context,
            '已发送，暂未收到割草机确认，可在「设置 → 时间同步」查看',
            tone: AppMessageTone.info,
          );
        case MowerClockSyncStatus.notSent:
          break;
      }
    } finally {
      _faultDialogOpen = false;
      if (mounted) _scheduleFaultCheck();
    }
  }

  Future<void> _showCommandNotice(MowerCommandResult result) async {
    _faultDialogOpen = true;
    try {
      final generation = _device.bindingGeneration;
      final message = await _device.commandFaultMessage(result);
      if (!mounted ||
          !widget.active ||
          generation != _device.bindingGeneration ||
          ModalRoute.of(context)?.isCurrent == false) {
        return;
      }
      await showAppNoticeDialog(
        context,
        title: '设备异常',
        message: message,
        confirmLabel: '我已处理',
        icon: Icons.warning_amber_rounded,
        tone: AppDialogTone.danger,
        barrierDismissible: false,
      );
    } finally {
      _faultDialogOpen = false;
      if (mounted) _scheduleFaultCheck();
    }
  }

  Future<void> _showFaultDialog(int bitmap, Set<int> active) async {
    _faultDialogOpen = true;
    _faultShown.addAll(active);
    final bits = active.toList()..sort();
    final lines = <String>[
      for (final bit in bits) MowerFault.messages[bit] ?? '未知故障（第 $bit 位）',
    ];
    FlowerpotScope.of(context).logMowerInteraction(
      '弹窗 → 设备告警 DP${MowerDp.fault}=$bitmap'
      '（${MowerFault.activeIdentifiers(bitmap).join('、')}）',
    );
    await showAppNoticeDialog(
      context,
      title: '设备告警',
      message: lines.join('\n'),
      icon: Icons.warning_amber_rounded,
      tone: AppDialogTone.danger,
      barrierDismissible: false,
    );
    _faultDialogOpen = false;
    // 弹窗开着时又来了新故障 → 接着弹
    if (mounted) _scheduleFaultCheck();
  }

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () => _startClockCheck('回到前台'),
    );
    _device.addListener(_scheduleFaultCheck);
    _commandSub = _device.commandResults.listen((event) {
      if (!mounted ||
          !widget.active ||
          event.generation != _device.bindingGeneration ||
          event.result.rejectionMessage == null) {
        return;
      }
      _commandNotices.add(event);
      _scheduleFaultCheck();
    });
    _linkTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (!mounted) return;
      final state = FlowerpotScope.of(context);
      unawaited(_device.refreshLink(state, autoConnect: true));
      // 兜底现读 SDK 本地设备模型，补上漏到页面的实时上报（2026-12-01）。
      // 首页三栏同在 IndexedStack 里，切到计划 / 设置栏也照常跑；App 在后台时不读。
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (lifecycle == null || lifecycle == AppLifecycleState.resumed) {
        unawaited(_device.resyncFromSdk(state));
      }
    });
    // 进页面把这一页读到的 DP 摊在日志里（对齐花盆的 logSettingsSnapshot 口径：
    // 「刚进来就要知道读了哪些 DPID、值是什么」）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final state = FlowerpotScope.of(context);
      state
        ..logPageEntry('割草机-控制')
        ..logMowerInteraction(
          '读取 ← 割草机-控制 '
          'DP${MowerDp.switchGo}=${_device.switchGo}，'
          'DP${MowerDp.mode}=${_device.mode.code}，'
          'DP${MowerDp.status}=${_device.status.code}，'
          'DP${MowerDp.battery}=${_device.battery}，'
          'DP${MowerDp.fault}=${_device.faultBitmap ?? '未上报'}'
          '（${_device.faultMessage ?? '无故障文案'}），'
          'DP${MowerDp.chargingStatus}=${_device.charging.code}，'
          'DP${MowerDp.coverStatus}=${_device.coverClosed}',
        );
      // 进页面时已经有故障，也告诉用户一次
      _scheduleFaultCheck();
      // 时间同步：打开首页先请机器上报 DP121，收到后比较（2026-12-07）。
      _startClockCheck('打开首页');
    });
  }

  /// 电量环的视觉态：充电动效看DP117及电量，其余按DP13分档；文字单独读取DP117。
  /// 离线不显示充电态（2026-12-01 产品），按电量分档。
  MowerPowerState get _tone {
    if (!_device.hasBatteryReport) return MowerPowerState.idle;
    if (_device.online &&
        _device.battery < 100 &&
        _device.charging == MowerChargingStatus.charging) {
      return MowerPowerState.charging;
    }
    if (_device.battery <= MowerPowerState.lowPercent) {
      return MowerPowerState.batteryLow;
    }
    if (_device.battery <= MowerPowerState.warningPercent) {
      return MowerPowerState.batteryWarning;
    }
    return MowerPowerState.idle;
  }

  /// 按钮点击统一入口：操作期间不重入，异常时恢复按钮并提示。
  /// [button] 是被点的那颗。
  Future<void> _guarded(String button, Future<void> Function() action) async {
    if (_operationInProgress || _device.shutdown) return;
    final id = _device.deviceId;
    if (id == null || !ensureDeviceOnline(context, id)) return;
    _operationInProgress = true;
    final state = FlowerpotScope.of(context);
    try {
      await action();
    } catch (error) {
      if (!mounted) return;
      state.logMowerInteraction('控制失败 ✗ 割草机 $button：$error');
      if (_checking != null) setState(() => _checking = null);
      await showAppNoticeDialog(
        context,
        title: '提示',
        message: '设备操作失败，请稍后重试',
        icon: Icons.error_outline_rounded,
      );
    } finally {
      _operationInProgress = false;
      if (mounted) {
        if (_checking != null) setState(() => _checking = null);
        _scheduleFaultCheck();
      }
    }
  }

  Future<void> _toggleSwitch() => _guarded('switch', () async {
    final state = FlowerpotScope.of(context);
    if (_device.switchGo) {
      _device.setSwitch(state, on: false);
    } else {
      if (!_device.switchEnabled) return;
      final id = _device.deviceId;
      final generation = _device.bindingGeneration;
      final confirmed = await showMowerSafetyDialog(context);
      if (!mounted ||
          !confirmed ||
          !widget.active ||
          _device.deviceId != id ||
          _device.bindingGeneration != generation ||
          ModalRoute.of(context)?.isCurrent == false ||
          !_device.switchEnabled) {
        return;
      }
      // 恢复原任务，不覆盖设备已有的 DP119 时长。
      _device.setSwitch(state, on: true);
    }
  });

  Future<void> _sendMode(MowerMode target) => _guarded(target.name, () async {
    if (target == MowerMode.gotoCharge) {
      await _sendModeChecked(target);
    } else {
      await _startWithTime(
        target.name,
        () => _device.setMode(FlowerpotScope.of(context), target),
        checkCover: true,
      );
    }
  });

  Future<void> _startWithTime(
    String button,
    VoidCallback start, {
    bool checkCover = false,
  }) async {
    final state = FlowerpotScope.of(context);
    final id = _device.deviceId;
    final generation = _device.bindingGeneration;
    bool current() =>
        mounted &&
        widget.active &&
        _device.deviceId == id &&
        _device.bindingGeneration == generation &&
        ModalRoute.of(context)?.isCurrent != false;
    if (id == null) return;
    final confirmed = await showMowerSafetyDialog(context);
    if (!mounted || !confirmed || !current()) return;
    final maxHours = mowerStartMaxHours(_machineNow());
    if (maxHours == 0) {
      await _showTimeUnavailable();
      return;
    }
    final hours = await showMowerDurationDialog(context, maxHours);
    if (!mounted || hours == null || !current()) return;
    if (!await _validStartHours(hours) || !mounted || !current()) return;
    if (checkCover && !_device.coverClosed) {
      await _showCoverNotice();
      return;
    }
    if ((checkCover && !_device.commandsEnabled) || _device.shutdown) return;
    setState(() => _checking = button);
    final sent = await _device.setOperatingTime(state, hours);
    if (!sent || !current() || _device.shutdown) return;
    if (!await _validStartHours(hours) || !mounted || !current()) return;
    if (checkCover && (!_device.coverClosed || !_device.commandsEnabled)) {
      if (!_device.coverClosed) await _showCoverNotice();
      return;
    }
    start();
  }

  Future<void> _showTimeUnavailable() => showAppNoticeDialog(
    context,
    title: '暂时无法启动',
    message: mowerStartUnavailableMessage(_machineNow()),
    icon: Icons.schedule_rounded,
  );

  /// 机器本地时间「现在」：启动时长的「距离今天 18:00」按机器时间算（老固件没有 tz 时按手机）。
  DateTime _machineNow() =>
      MowerClock.wallOf(widget.now(), _device.machineOffsetMinutes);

  Future<bool> _validStartHours(int hours) async {
    final now = _machineNow();
    final maxHours = mowerStartMaxHours(now);
    if (mowerStartHoursValid(now, hours)) return true;
    if (hours <= 0) {
      await showAppNoticeDialog(
        context,
        title: '请重新设置割草时间',
        message: '割草时长必须大于0小时，请重新设置。',
        icon: Icons.schedule_rounded,
      );
      return false;
    }
    if (maxHours == 0) {
      await _showTimeUnavailable();
    } else {
      await showAppNoticeDialog(
        context,
        title: '请重新设置割草时间',
        message: '当前距离今天18:00最多可割草 $maxHours 小时，请重新选择时长。',
        icon: Icons.schedule_rounded,
      );
    }
    return false;
  }

  Future<void> _showCoverNotice() => showAppNoticeDialog(
    context,
    title: '盖子未合上',
    message: '请先合上盖子再启动割草机。\n（DP${MowerDp.coverStatus} cover_status = false）',
    icon: Icons.info_outline_rounded,
  );

  Future<void> _sendModeChecked(MowerMode target) async {
    final state = FlowerpotScope.of(context);
    if (!_device.coverClosed) {
      state.logMowerInteraction(
        '下发被拦 ✗ 割草机 DP${MowerDp.mode}=${target.code}：'
        'DP${MowerDp.coverStatus} cover_status=false（盖子未合）',
      );
      await _showCoverNotice();
      return;
    }
    _device.setMode(state, target);
  }

  String _deviceName(BuildContext context) {
    final id = _device.deviceId;
    if (id == null) return '';
    return FlowerpotScope.of(context).deviceDisplayNameOf(id);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _device,
      builder: (context, _) => AppPageScaffold(
        appBar: AppPageHeader(
          // 设备在涂鸦里的名字；还没读到就空着，不再画稿子上的 YSmower-01。
          title: _deviceName(context),
          leading: const AppBackButton(),
        ),
        // 按 Figma「割草机-控制」#784:3844 重排（2026-09-23 产品：「整体适配，不要出现过多的白色空白区域」）：
        // 按钮面板贴底（离底部导航 14），今日计划、黄色提醒按稿子的间距（8 / 8 / 4）紧跟在上面；
        // **多出来的高度只给最上面的电量环**——环按剩余空间等比缩放撑满（宽屏放大、矮屏缩小）。
        // 之前是把余量平分到各块之间，结果中间拉出两段空白。
        // 太矮（连缩到 80% 都放不下）才退回可滚动的按稿子尺寸排。
        body: DeviceOnlineBody(
          deviceId: MowerDevice.instance.deviceId,
          // 下拉刷新（2026-12-01，只在割草机首页）：重拉设备清单（涂鸦云端）并现读 SDK 设备模型、
          // 刷新连接。两种排版都放在可滚动容器里，内容不超一屏时也能下拉。
          child: RefreshIndicator(
            key: const Key('mower-control-refresh'),
            color: AppColors.brandPrimary,
            onRefresh: _pullRefresh,
            child: LayoutBuilder(
              builder: (context, constraints) {
                // DP18 = 0（正常）或没报过：整条隐藏（协议 V2.3 位图口径，2026-09-23 产品）。
                // 已关机（DP113）时这一条换成关机提示，顶掉故障文案。
                // 没有故障时显示实时提醒（设备已抬起 / 已落地、正在脱困，2026-10-22）；
                // 故障照旧优先，抬起超时报的 DP18 抬起故障按原规则显示并弹框。
                // 离线时、离线后重新上线但设备还没重报 DP18 时，不显示离线前的旧故障（2026-12-02：
                // 没接边界线报「信号丢失」，关机接好线再开机仍显示「信号丢失」）。
                final notice = _device.shutdown
                    ? _shutdownNotice
                    : _device.visibleFaultMessage ?? _device.liveNotice;
                final lower = <Widget>[
                  if (notice != null) ...<Widget>[
                    _NoticeBar(fault: notice),
                    const SizedBox(height: 8),
                  ],
                  _PlanCard(
                    schedule: _device.schedule,
                    plan: _device.currentPlan,
                    workEndsAt: _device.visibleWorkEndsAt,
                    workLoading: _device.awaitingWorkPlan,
                    now: widget.now,
                    offsetMinutes: _device.machineOffsetMinutes,
                  ),
                  const SizedBox(height: 8),
                  _ActionPanel(
                    device: _device,
                    checking: _checking,
                    onMode: (mode) => unawaited(_sendMode(mode)),
                    onToggleSwitch: () => unawaited(_toggleSwitch()),
                  ),
                ];
                final card = SizedBox(
                  width: _cardWidth,
                  child: MowerStatusCard(
                    tone: _tone,
                    percent: _device.hasBatteryReport ? _device.battery : null,
                    // 离线隐藏充电状态（充电中 / 已充满），电量照常显示（2026-12-01 产品）。
                    chargingLabel: _device.online ? _device.chargingLabel : null,
                    // 2026-12-01 产品：离线优先显示「离线」，与设备列表胶囊一致；
                    // 在线才按 DP 显示（DP113 已关机，否则 DP5 工作状态）。
                    statusLabel: !_device.online
                        ? '离线'
                        : _device.shutdown
                        ? '已关机'
                        : _device.status.label,
                    wifiLinked: _device.wifiLinked,
                    bleLinked: _device.bleLinked,
                  ),
                );
                final fits =
                    constraints.hasBoundedHeight &&
                    constraints.maxHeight >= _minFittedHeight;
                if (!fits) {
                  return SingleChildScrollView(
                    key: const Key('mower-control-scroll-view'),
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.fromLTRB(20, 6, 20, 14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        FittedBox(fit: BoxFit.scaleDown, child: card),
                        const SizedBox(height: 4),
                        ...lower,
                      ],
                    ),
                  );
                }
                final fitted = Padding(
                  key: const Key('mower-control-scroll-view'),
                  padding: const EdgeInsets.fromLTRB(20, 6, 20, 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      // 电量环按剩余的宽、高**等比缩放撑满**（2026-09-23 产品：「圈的直径再大一点，结合 UI 看
                      // 实际明显小一圈」）。原来是只缩不放（scaleDown）：宽屏上还是稿子的 263，比稿子占屏比例小；
                      // 高度被下面几块吃掉时还会再缩。稿子 375 宽屏上环 263 ≈ 屏宽 70%，这里按宽撑满后比例一致。
                      Expanded(
                        child: Align(
                          key: const Key('mower-status-viewport'),
                          alignment: Alignment.center,
                          child: FittedBox(fit: BoxFit.contain, child: card),
                        ),
                      ),
                      const SizedBox(height: 4),
                      ...lower,
                    ],
                  ),
                );
                // 正好一屏：高度钉成可视区高度（排版同原来），外面套可滚动容器只为能下拉刷新。
                return SingleChildScrollView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  child: SizedBox(height: constraints.maxHeight, child: fitted),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  /// 下拉刷新：重拉设备清单（涂鸦云端，SDK 设备模型随之更新），再现读 SDK 设备模型、刷新连接。
  /// 效果同退出重进，但不重置下发保护；清单失败仍照常现读，并提示原因（没网时页面已有网络提示，不再叠）。
  Future<void> _pullRefresh() async {
    final state = FlowerpotScope.of(context);
    state.logMowerInteraction('下拉刷新 → 割草机首页：重拉设备清单、现读 SDK 设备模型');
    final result = await state.reloadDevices();
    if (!mounted) return;
    await _device.refreshFromSdk(state);
    if (!mounted || result.success || state.deviceLoadOffline) return;
    showAppMessage(context, result.message, tone: AppMessageTone.error);
  }
}

/// 已关机（DP113 非在桩关机，协议 V2.5 §9.9）时黄条上的那句话。
const String _shutdownNotice = '割草机已关机，开机后可继续操作';

/// 状态卡（电量环）的设计宽度：稿子卡片 335 宽。
const double _cardWidth = 335;

/// 电量环缩到 80% 时整页需要的最小高度（环 292×0.8 + 提醒 38 + 计划 110 + 按钮面板 104 + 间距 / 边距）。
const double _minFittedHeight = 520;

/// 黄色提醒条：DP18 有故障位时画那条故障文案（位序最低的一条）；没有故障时画实时提醒。
/// DP18 = 0（正常）或没报过时整条不画（协议 V2.3，2026-09-23 产品）——原来那句稿子上的
/// 安全提示「开始割草前，请清理草坪中的障碍物」不再显示。
class _NoticeBar extends StatelessWidget {
  const _NoticeBar({required this.fault});

  final String fault;

  @override
  Widget build(BuildContext context) {
    final text = fault;
    return Container(
      key: const Key('mower-safety-notice'),
      padding: const EdgeInsets.fromLTRB(12, 7, 12, 7),
      decoration: BoxDecoration(
        color: MowerColors.noticeFill,
        border: Border.all(color: MowerColors.noticeBorder),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: <Widget>[
          Image.asset(
            MowerAssets.safetyTipIcon,
            width: 17,
            height: 16,
            filterQuality: FilterQuality.high,
            excludeFromSemantics: true,
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              text,
              key: const Key('mower-notice-text'),
              style: const TextStyle(
                color: MowerColors.noticeText,
                fontSize: 11,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 首页计划卡：今日计划 / 手动计划（2026-10-30 产品，DP121 计划类型 V3.1）。
///
/// 先看倒计时：为 0（含无计划、没报过 DP121、旧固件）直接今日计划，不看 DP121 类型；大于 0 才按 `t`，
/// 手动计划（2）显示手动计划，其余显示今日计划（[MowerWorkCountdown.showsManualPlan]）。
/// - 今日计划：时段**来自 DP101 解析**（2026-09-18 用户：割草计划不存数据库），两个时段同一样式，
///   各带按机器时间算的「未开始 / 进行中 / 已结束」；修边跟在「今日计划」后面。
/// - 手动计划：起止时间取 DP121 的 st / et，不显示修边。
/// - 两种都在原来修边的位置显示工作时间倒计时（隐藏规则不变：只看 DP121 算出的剩余为 0）。
/// 日期、星期、时段进度、手动计划起止按机器本地时间（UTC + tz + dst，2026-12-07）；机器没报 tz（老固件）
/// 按手机。倒计时到 0、时段开始 / 结束、跨零点时卡片自己重画。
class _PlanCard extends StatefulWidget {
  const _PlanCard({
    required this.schedule,
    required this.plan,
    required this.workEndsAt,
    required this.workLoading,
    required this.now,
    required this.offsetMinutes,
  });

  final List<MowerScheduleDay> schedule;

  /// DP121 最后一帧（[MowerDevice.currentPlan]），只用它的类型和手动计划的起止。
  final MowerCurrentPlan? plan;

  /// 倒计时终点（[MowerDevice.visibleWorkEndsAt]），null 不显示倒计时。
  final DateTime? workEndsAt;

  /// DP119 刚下发、等 DP121：倒计时位置先转圈（[MowerDevice.awaitingWorkPlan]）。
  final bool workLoading;

  final DateTime Function() now;

  /// 机器当前 UTC 偏移（tz + dst，分钟，[MowerDevice.machineOffsetMinutes]）；null 按手机时间。
  final int? offsetMinutes;

  @override
  State<_PlanCard> createState() => _PlanCardState();
}

/// 今日计划里一个时段相对机器当前时间的进度。
enum _SlotPhase {
  notStarted('未开始', MowerColors.inkSecondary),
  running('进行中', MowerColors.brand),
  finished('已结束', MowerColors.inkTertiary);

  const _SlotPhase(this.label, this.color);

  final String label;
  final Color color;

  static _SlotPhase of(MowerScheduleSlot slot, int nowMinutes) {
    if (nowMinutes < slot.startMinutes) return notStarted;
    if (nowMinutes < slot.endMinutes) return running;
    return finished;
  }
}

class _PlanCardState extends State<_PlanCard> {
  Timer? _refresh;

  static const List<String> _weekdayLabels = <String>[
    '周日',
    '周一',
    '周二',
    '周三',
    '周四',
    '周五',
    '周六',
  ];

  static const TextStyle _rowStyle = TextStyle(
    color: MowerColors.brand,
    fontSize: 12,
    height: 1.5,
  );

  @override
  void dispose() {
    _refresh?.cancel();
    super.dispose();
  }

  /// 下一次显示会变的时刻：倒计时到 0（切回今日计划）、今天某个时段开始 / 结束、零点换日期。
  /// [now] 是真实时刻（倒计时终点按它比），[wall] 是机器墙上时间（时段与零点按它算）。
  void _scheduleRefresh(
    DateTime now,
    DateTime wall,
    List<MowerScheduleSlot> slots,
  ) {
    _refresh?.cancel();
    final midnight = MowerClock.startOfDay(wall);
    final endsAt = widget.workEndsAt;
    final waits = <Duration>[
      if (endsAt != null) endsAt.difference(now),
      for (final slot in slots) ...<Duration>[
        midnight.add(Duration(minutes: slot.startMinutes)).difference(wall),
        midnight.add(Duration(minutes: slot.endMinutes)).difference(wall),
      ],
      MowerClock.nextDay(wall).difference(wall),
    ].where((wait) => wait > Duration.zero);
    if (waits.isEmpty) return;
    final next = waits.reduce((a, b) => a < b ? a : b);
    _refresh = Timer(next, () {
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    final now = widget.now();
    // 日期、星期、时段进度按机器墙上时间（老固件按手机）。
    final wall = MowerClock.wallOf(now, widget.offsetMinutes);
    // DateTime.weekday 是 1=周一…7=周日，界面序是 0=周日…6=周六。
    final weekday = wall.weekday % 7;
    final day = weekday < widget.schedule.length
        ? widget.schedule[weekday]
        : const MowerScheduleDay();
    // 只认设备会执行的时段（有效位 + 时长 > 10 分钟）。一个都没有（包括设备还没报过 DP101）
    // 就画缺省态，不编（2026-09-23 产品：「图标 + 暂无割草计划」，日期和星期保留）。
    final slots = <MowerScheduleSlot>[
      for (final slot in <MowerScheduleSlot?>[day.slotOne, day.slotTwo])
        if (slot != null && slot.validForDevice) slot,
    ];
    _scheduleRefresh(now, wall, slots);
    final manual = MowerWorkCountdown.showsManualPlan(
      plan: widget.plan,
      endsAt: widget.workEndsAt,
      now: now,
    );
    final dateText =
        '${wall.year}.${_two(wall.month)}.${_two(wall.day)} · ${_weekdayLabels[weekday]}';
    final countdown = MowerWorkCountdownView(
      endsAt: widget.workEndsAt,
      loading: widget.workLoading,
      now: widget.now,
    );
    final nowMinutes = wall.hour * 60 + wall.minute;
    final plan = widget.plan;
    final List<Widget> rows;
    if (manual && plan != null) {
      rows = <Widget>[
        _row(
          Text(
            _manualRange(plan),
            key: const Key('mower-manual-range'),
            style: _rowStyle,
          ),
          trailing: countdown,
        ),
      ];
    } else if (slots.isEmpty) {
      rows = <Widget>[
        _row(
          const Padding(
            key: Key('mower-today-empty'),
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  Icons.event_busy_outlined,
                  size: 20,
                  color: MowerColors.inkTertiary,
                ),
                SizedBox(width: 6),
                Text(
                  '暂无割草计划',
                  style: TextStyle(
                    color: MowerColors.inkSecondary,
                    fontSize: 13,
                  ),
                ),
              ],
            ),
          ),
          trailing: countdown,
        ),
      ];
    } else {
      rows = <Widget>[
        for (var index = 0; index < slots.length; index++)
          _row(
            _slotLine(slots[index], index, nowMinutes),
            trailing: index == 0 ? countdown : null,
          ),
      ];
    }
    return MowerCard(
      key: const Key('mower-today-plan'),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text(
                manual ? '手动计划' : '今日计划',
                key: const Key('mower-plan-title'),
                style: const TextStyle(
                  color: MowerColors.ink,
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  height: 1.54,
                ),
              ),
              // 修边跟在「今日计划」后面；手动计划不显示修边。
              if (!manual && day.edge) ...<Widget>[
                const SizedBox(width: 8),
                Container(
                  key: const Key('mower-today-edge'),
                  height: 20,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: MowerColors.softFill,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Text(
                    '修边',
                    style: TextStyle(color: MowerColors.brand, fontSize: 12),
                  ),
                ),
              ],
              const Spacer(),
              Text(
                dateText,
                style: const TextStyle(
                  color: MowerColors.inkSecondary,
                  fontSize: 12,
                  height: 1.33,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          for (var index = 0; index < rows.length; index++) ...<Widget>[
            if (index > 0) const SizedBox(height: 4),
            rows[index],
          ],
        ],
      ),
    );
  }

  /// 一行：左边内容，右边（原修边的位置）放倒计时。
  static Widget _row(Widget content, {Widget? trailing}) => Row(
    children: <Widget>[
      Expanded(
        child: Align(
          alignment: Alignment.centerLeft,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: content,
          ),
        ),
      ),
      if (trailing != null) ...<Widget>[const SizedBox(width: 8), trailing],
    ],
  );

  /// 今日计划的时段：两个时段同一样式（原「下一任务」的字号颜色，去掉「下一任务」文字），后面跟进度。
  static Widget _slotLine(MowerScheduleSlot slot, int index, int nowMinutes) {
    final phase = _SlotPhase.of(slot, nowMinutes);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          '${_hhmm(slot.startMinutes)} - ${_hhmm(slot.endMinutes)}',
          key: index == 0 ? const Key('mower-today-range') : null,
          style: _rowStyle,
        ),
        const SizedBox(width: 8),
        Text(
          phase.label,
          key: Key('mower-today-phase-$index'),
          style: _rowStyle.copyWith(color: phase.color),
        ),
      ],
    );
  }

  /// 手动计划的起止：DP121 的 st / et（UTC 秒）换成机器本地时间（UTC + tz + dst，固件回复 V2 §2；老固件
  /// 没有 tz 时按手机）；结束在次日零点（截到当天 24:00）写 24:00。
  static String _manualRange(MowerCurrentPlan plan) {
    final start = MowerClock.wallOfUtcSeconds(
      plan.startSeconds,
      plan.offsetMinutes,
    );
    final end = MowerClock.wallOfUtcSeconds(plan.endSeconds, plan.offsetMinutes);
    String clock(DateTime time) => '${_two(time.hour)}:${_two(time.minute)}';
    final endText =
        end.hour == 0 && end.minute == 0 && end.day != start.day
        ? '24:00'
        : clock(end);
    return '${clock(start)} - $endText';
  }

  static String _two(int value) => value.toString().padLeft(2, '0');

  static String _hhmm(int minutes) =>
      '${_two(minutes ~/ 60)}:${_two(minutes % 60)}';
}

/// 四颗操作按钮。左三 = DP3，最右 = DP2。
class _ActionPanel extends StatelessWidget {
  const _ActionPanel({
    required this.device,
    required this.checking,
    required this.onMode,
    required this.onToggleSwitch,
  });

  final MowerDevice device;

  /// 正在做控制前检查的那颗（`MowerMode.name` / `switch`），画成转圈。
  final String? checking;
  final ValueChanged<MowerMode> onMode;
  final VoidCallback onToggleSwitch;

  @override
  Widget build(BuildContext context) {
    // 左三：设备暂停（DP5=paused，按过「停止」）时一律不可点；其余时候只有
    // DP3 == 这颗的那一颗置灰，别的都能点（2026-09-23 用户更正）。
    final running = device.commandsEnabled;
    return MowerCard(
      key: const Key('mower-action-panel'),
      radius: 14,
      // 稿子面板 104 高（按钮 86 + 上下 9）。
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: <Widget>[
          for (final entry in _modeButtons)
            Flexible(
              child: _ActionButton(
                buttonKey: Key('mower-action-${entry.$1.name}'),
                icon: entry.$2,
                label: entry.$3,
                active: device.isCurrentMode(entry.$1),
                busy: checking == entry.$1.name,
                enabled: running && !device.isCurrentMode(entry.$1),
                onTap: () => onMode(entry.$1),
              ),
            ),
          Flexible(
            child: _ActionButton(
              buttonKey: const Key('mower-action-switch'),
              // DP2=true ⇒ 正在跑，按钮是「停止」；false ⇒ 已停，按钮是「继续」。
              icon: device.switchGo
                  ? MowerAssets.actionStopIcon
                  : MowerAssets.actionResumeIcon,
              label: device.switchGo ? '停止' : '继续',
              active: false,
              busy: checking == 'switch',
              // 已关机（DP113）时发不出去，置灰。
              enabled: device.switchEnabled,
              onTap: onToggleSwitch,
            ),
          ),
        ],
      ),
    );
  }

  /// 左边三颗：界面文案 ↔ DP3 枚举。⚠️「自动」对应的是 **smart（随机割草）**
  /// （2026-09-18 用户明确），不是别的什么自动模式。
  static const List<(MowerMode, String, String)> _modeButtons =
      <(MowerMode, String, String)>[
        (MowerMode.smart, MowerAssets.actionAutoIcon, '自动'),
        (MowerMode.spot, MowerAssets.actionSpotIcon, '定点'),
        (MowerMode.gotoCharge, MowerAssets.actionReturnIcon, '回归'),
      ];
}

class _ActionButton extends StatelessWidget {
  const _ActionButton({
    required this.buttonKey,
    required this.icon,
    required this.label,
    required this.active,
    required this.enabled,
    required this.onTap,
    this.busy = false,
  });

  /// 控制前检查中：图标槽位显示转圈，文字和按钮尺寸不变。
  final bool busy;

  final Key buttonKey;
  final String icon;
  final String label;

  /// 当前就是这个模式：底色高亮（同时也不可点，见 [enabled]）。
  final bool active;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      key: buttonKey,
      onTap: enabled ? onTap : null,
      borderRadius: BorderRadius.circular(12),
      child: Opacity(
        // 不可点就整颗压暗——稿子没给禁用态，置灰是最不容易误解的画法。
        opacity: enabled ? 1 : .4,
        child: Container(
          width: 70,
          height: 86,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? MowerColors.softFill : null,
            borderRadius: BorderRadius.circular(12),
          ),
          // 检查中**只把图标那 40×40 的位置换成转圈**，文字照旧——四颗的图标行、文字行都对齐
          // （2026-09-23 产品：转圈没和其它几个对齐。之前是整颗内容换成一个圈，圈在 86 高里居中，
          // 落在图标和文字之间）。
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              SizedBox.square(
                dimension: 40,
                child: Center(
                  child: busy
                      ? const CircularProgressIndicator(
                          key: Key('mower-action-busy'),
                          constraints: BoxConstraints.tightFor(
                            width: 24,
                            height: 24,
                          ),
                          padding: EdgeInsets.zero,
                          strokeWidth: 2.6,
                          color: MowerColors.brand,
                        )
                      : Image.asset(
                          icon,
                          width: 40,
                          height: 40,
                          filterQuality: FilterQuality.high,
                          excludeFromSemantics: true,
                        ),
                ),
              ),
              const SizedBox(height: 7),
              Text(
                label,
                style: const TextStyle(
                  color: MowerColors.ink,
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
