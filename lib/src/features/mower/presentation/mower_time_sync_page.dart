import 'dart:async';

import 'package:flutter/material.dart';

import '../../devices/presentation/device_online_guard.dart';

import '../../../app/flowerpot_app.dart';
import '../../../design_system/design_system.dart';
import '../mower_current_plan.dart';
import '../mower_device.dart';
import '../mower_dp.dart';
import '../mower_time_sync.dart';
import '../mower_ui.dart';
import 'widgets/mower_card.dart';
import 'widgets/mower_form.dart';

/// 时间同步（2026-12-07 改版：时间同步 V2.1 + 固件回复 V2，只走 DP121）。
///
/// 原来的「开启」（DP106）、「自动设置」、时区下拉（DP107）、「启用夏令制」（DP108）、保存发 DP114
/// 全部去掉：时区按手机自动取，夏令时由机器按欧洲规则自动切换、只读，App 不再让用户选。
///
/// | 显示 | 来源 |
/// | --- | --- |
/// | 手机时间 / 时区 | 手机：标准时区与是否夏令时按 [MowerPhoneZone] 推算 |
/// | 割草机时间 / 时区 | 打开本页后**实时收到**的 DP121：`now` + 收到后经过的时间，按 `tz + dst` 换成机器本地时间 |
/// | 时间差 | 收到那一帧时的手机 UTC − `now` |
/// | 立即同步 | 下发 DP121 `{st:0, et:0, t:0, now:手机 UTC 秒, tz:手机标准时区或 32767, dst:255}`，看 DP115 |
///
/// 进页先请机器上报一次 DP121（0x08，[MowerDevice.queryClock]），查询没发出去就等机器兜底上报
/// （有计划 60 秒 / 无计划 300 秒）。老固件（DP121 没有 `tz`）不下发，提示先升级。
/// 首页打开 / 回前台的自动比较与提醒在 `MowerControlPage`，这一页是手动查看与同步。
class MowerTimeSyncPage extends StatefulWidget {
  const MowerTimeSyncPage({super.key});

  @override
  State<MowerTimeSyncPage> createState() => _MowerTimeSyncPageState();
}

class _MowerTimeSyncPageState extends State<MowerTimeSyncPage> {
  MowerDevice get _device => MowerDevice.instance;

  /// 两个时钟按分钟走，每秒重画一次就够。
  Timer? _tick;
  bool _syncing = false;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final state = FlowerpotScope.of(context);
      final plan = _device.currentPlan;
      final reported = plan == null
          ? '未上报'
          : 'tz=${plan.timezoneMinutes ?? '无（老固件）'}，'
                'dst=${plan.dstMinutes ?? '无'}，t=${plan.type.index}';
      state
        ..logPageEntry('割草机-时间同步')
        ..logMowerInteraction(
          '读取 ← 割草机-时间同步 DP${MowerDp.scheduleCurrent} $reported',
        );
      unawaited(_device.queryClock(state, reason: '时间同步页'));
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  Future<void> _sync() async {
    final id = _device.deviceId;
    if (_syncing || id == null || !ensureDeviceOnline(context, id)) return;
    final state = FlowerpotScope.of(context);
    final plan = _device.clockFrame ?? _device.currentPlan;
    if (plan == null) {
      showAppMessage(context, '还没读到割草机时间，请稍候再试', tone: AppMessageTone.info);
      return;
    }
    if (!plan.hasClock) {
      await showAppNoticeDialog(
        context,
        title: '请先升级固件',
        message: '当前割草机固件不支持新的时间同步，请先升级固件后再同步。',
        icon: Icons.system_update_outlined,
      );
      return;
    }
    if (plan.type != MowerPlanType.none) {
      final confirmed = await showAppDialog(
        context,
        title: '同步时间',
        message:
            '割草机正在执行任务，同步后任务时间会随之平移；'
            '平移后若与下一段计划重叠，下一段计划会被跳过。是否同步？',
        icon: Icons.schedule_rounded,
        confirmLabel: '同步',
      );
      if (confirmed != true || !mounted) return;
    }
    final phone = _device.phoneZone();
    setState(() => _syncing = true);
    final result = await _device.syncClock(
      state,
      setNow: true,
      // 半点 / 超出 ±12 小时的地区机器设不了，只校时间（固件回复 V2 §5）。
      timezoneMinutes: phone.supported ? phone.standardMinutes : null,
      reason: '时间同步页手动同步',
    );
    if (!mounted) return;
    setState(() => _syncing = false);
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
          '已发送，暂未收到割草机确认，请稍后查看割草机时间',
          tone: AppMessageTone.info,
        );
      case MowerClockSyncStatus.notSent:
        // 离线、已关机、SDK 报错：外壳已经按 MowerDevice.failures 提示过。
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    return AppPageScaffold(
      appBar: const AppPageHeader(title: '时间同步', leading: AppBackButton()),
      body: DeviceOnlineBody(
        deviceId: MowerDevice.instance.deviceId,
        child: ListenableBuilder(
          listenable: _device,
          builder: (context, _) {
            final view = _TimeSyncView.of(_device);
            return Column(
              children: <Widget>[
                Expanded(
                  child: SingleChildScrollView(
                    key: const Key('mower-time-sync-scroll-view'),
                    padding: const EdgeInsets.fromLTRB(20, 18, 20, 24),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        MowerCard(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: <Widget>[
                              _InfoRow(
                                title: '手机时间',
                                subtitle: view.phoneZoneText,
                                value: view.phoneTimeText,
                                valueKey: const Key('mower-time-sync-phone'),
                              ),
                              const MowerRowDivider(indent: 20),
                              _InfoRow(
                                title: '割草机时间',
                                subtitle: view.machineZoneText,
                                value: view.machineTimeText,
                                valueKey: const Key('mower-time-sync-machine'),
                              ),
                              const MowerRowDivider(indent: 20),
                              _InfoRow(
                                title: '时间差',
                                value: view.diffText,
                                valueKey: const Key('mower-time-sync-diff'),
                                highlight: view.timeOff,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 16),
                        MowerNoteList(
                          key: const Key('mower-time-sync-notes'),
                          notes: view.notes,
                        ),
                      ],
                    ),
                  ),
                ),
                MowerSaveBar(
                  child: MowerSaveButton(
                    buttonKey: const Key('mower-time-sync-save'),
                    label: _syncing ? '同步中…' : '立即同步',
                    onPressed: _syncing ? null : () => unawaited(_sync()),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// 页面上要显示的几行字，按当前设备状态算好。
class _TimeSyncView {
  const _TimeSyncView({
    required this.phoneTimeText,
    required this.phoneZoneText,
    required this.machineTimeText,
    required this.machineZoneText,
    required this.diffText,
    required this.timeOff,
    required this.notes,
  });

  factory _TimeSyncView.of(MowerDevice device) {
    final now = device.phoneNow();
    final phone = device.phoneZone();
    final plan = device.currentPlan;
    final frame = device.clockFrame;
    final frameAt = device.clockFrameAt;
    final oldFirmware = plan != null && !plan.hasClock;
    final check = frame != null && frameAt != null && frame.hasClock
        ? MowerClockCheck.evaluate(
            frame: frame,
            receivedAt: frameAt,
            phone: phone,
          )
        : null;

    final phoneZoneText = phone.dstOn
        ? '标准时区 ${MowerClock.offsetLabel(phone.standardMinutes)}，'
              '夏令时中（${MowerClock.offsetLabel(phone.currentMinutes)}）'
        : '时区 ${MowerClock.offsetLabel(phone.standardMinutes)}';

    final zoneSource = frame ?? plan;
    final String machineZoneText;
    if (oldFirmware) {
      machineZoneText = '当前固件不支持新的时间同步';
    } else if (zoneSource != null && zoneSource.timezoneMinutes != null) {
      final dst = zoneSource.dstMinutes ?? 0;
      machineZoneText =
          '时区 ${MowerClock.offsetLabel(zoneSource.timezoneMinutes!)}，'
          '${dst > 0 ? '夏令时中（自动）' : '未处于夏令时（自动）'}';
    } else {
      machineZoneText = '等待割草机上报';
    }

    final String machineTimeText;
    if (oldFirmware) {
      machineTimeText = '--';
    } else if (check != null) {
      // 机器现在 = 那一帧的 now + 收到之后本机走过的时间，再按 tz + dst 换成机器本地时间。
      final machineUtc = DateTime.fromMillisecondsSinceEpoch(
        check.frame.deviceNowSeconds * 1000,
        isUtc: true,
      ).add(now.difference(frameAt!));
      machineTimeText = _dateTime(
        MowerClock.wallOf(machineUtc, check.frame.offsetMinutes),
      );
    } else {
      machineTimeText = '读取中…';
    }

    final String diffText;
    if (check == null) {
      diffText = oldFirmware ? '--' : '读取中…';
    } else if (check.diffMinutes == 0) {
      diffText = '不到 1 分钟';
    } else {
      final direction = check.diffSeconds > 0 ? '割草机慢' : '割草机快';
      diffText = '$direction ${_minutes(check.diffMinutes)}';
    }

    final phoneZone = MowerClock.offsetLabel(phone.standardMinutes);
    final notes = <String>[
      if (oldFirmware) '当前割草机固件不支持新的时间同步，请先升级固件。',
      if (!oldFirmware && check == null) '正在读取割草机时间：已请割草机上报，最长约 5 分钟。',
      if (check != null && check.timeOff)
        '割草机时间与手机相差 ${mowerClockThreshold.inMinutes} 分钟以上，建议同步。',
      if (check != null && check.zoneDiffers) '割草机时区与手机所在地区不同，同步后按手机时区设置。',
      if (!phone.supported)
        '割草机只支持整点时区，手机当前地区（$phoneZone）不支持，同步时只校准时间、不改时区。',
      if (check != null && check.dstDiffers)
        '割草机按欧洲规则自动切换夏令时，与手机当前地区不一致，同步也无法改变。',
      if (check != null && check.hasPlan)
        '割草机正在执行任务：同步后任务时间会随之平移，若与下一段计划重叠，下一段计划会被跳过。',
      '夏令时由割草机按欧洲规则自动切换（3 月、10 月最后一个周日），不用设置。',
    ];

    return _TimeSyncView(
      phoneTimeText: _dateTime(now.toLocal()),
      phoneZoneText: phoneZoneText,
      machineTimeText: machineTimeText,
      machineZoneText: machineZoneText,
      diffText: diffText,
      timeOff: check?.timeOff ?? false,
      notes: notes,
    );
  }

  final String phoneTimeText;
  final String phoneZoneText;
  final String machineTimeText;
  final String machineZoneText;
  final String diffText;
  final bool timeOff;
  final List<String> notes;

  static String _dateTime(DateTime time) =>
      '${time.year}.${_two(time.month)}.${_two(time.day)} '
      '${_two(time.hour)}:${_two(time.minute)}';

  static String _minutes(int minutes) {
    final hours = minutes ~/ 60;
    final rest = minutes % 60;
    if (hours == 0) return '$rest 分钟';
    return rest == 0 ? '$hours 小时' : '$hours 小时 $rest 分钟';
  }

  static String _two(int value) => value.toString().padLeft(2, '0');
}

/// 「标题 + 副标题 + 右侧数值」的一行，排版同 [MowerSwitchRow]（只是右边换成文字）。
class _InfoRow extends StatelessWidget {
  const _InfoRow({
    required this.title,
    required this.value,
    this.subtitle,
    this.valueKey,
    this.highlight = false,
  });

  final String title;
  final String value;
  final String? subtitle;
  final Key? valueKey;

  /// 数值用品牌色标出来（时间差超过阈值）。
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 12),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  title,
                  style: const TextStyle(
                    color: MowerColors.ink,
                    fontSize: 16,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                if (subtitle case final String text) ...<Widget>[
                  const SizedBox(height: 2),
                  Text(
                    text,
                    style: const TextStyle(
                      color: MowerColors.inkSecondary,
                      fontSize: 12,
                      height: 1.4,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 12),
          Text(
            value,
            key: valueKey,
            style: TextStyle(
              color: highlight ? MowerColors.brand : MowerColors.ink,
              fontSize: 14,
              fontWeight: highlight ? FontWeight.w500 : FontWeight.w400,
            ),
          ),
        ],
      ),
    );
  }
}
