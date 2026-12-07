import 'dart:convert';
import 'dart:math' as math;

import 'mower_command_result.dart';
import 'mower_current_plan.dart';

// 割草机时间同步（2026-12-07，《割草机时间同步_APP对接说明_V2.1》+ 固件回复 V2 修订版）。
//
// - 只用 DP121：上报 `{st, et, t, now, tz, dst}`，下发对时也是 DP121（[MowerClockCommand]）；
//   DP106 / 107 / 108 / 114 不再使用。
// - 夏令时由机器按欧洲规则自动切换、只读：App 不设夏令时，下发 `dst` 固定 255。
// - 时区只支持整点（60 的倍数、±720 分钟内），半点和超范围的地区不下发 `tz`。
// - 比较只用打开后**实时收到**的 DP121（[MowerClockCheck]），SDK 缓存里的旧帧不拿来算时间差。

/// 时间差超过它才算机器时间不准（固件对接说明 §6：TIME_SYNC_THRESHOLD = 5 分钟）。
const Duration mowerClockThreshold = Duration(minutes: 5);

/// 手机当前所在地区的时区情况。
///
/// Dart 只给当前偏移（含夏令时），没有「标准时区」和「现在是不是夏令时」。按当年 1 月 1 日与
/// 7 月 1 日的偏移推：两者较小的是标准时区，当前偏移比它大就是正处于夏令时（南北半球都成立）。
class MowerPhoneZone {
  const MowerPhoneZone({
    required this.standardMinutes,
    required this.currentMinutes,
  });

  /// 按手机本地时间 [localNow] 推算。
  factory MowerPhoneZone.of(DateTime localNow) {
    final local = localNow.toLocal();
    final january = DateTime(local.year).timeZoneOffset.inMinutes;
    final july = DateTime(local.year, 7).timeZoneOffset.inMinutes;
    return MowerPhoneZone(
      standardMinutes: math.min(january, july),
      currentMinutes: local.timeZoneOffset.inMinutes,
    );
  }

  /// 标准时区（分钟，不含夏令时）。
  final int standardMinutes;

  /// 当前偏移（分钟，含夏令时）。
  final int currentMinutes;

  /// 手机现在是不是处于夏令时。
  bool get dstOn => currentMinutes != standardMinutes;

  /// 机器能设的时区：整点（60 的倍数）且在 ±12 小时内（固件回复 V2 §5，非法回 0x40）。
  bool get supported =>
      standardMinutes % 60 == 0 && standardMinutes.abs() <= 720;
}

/// 打开 / 回前台收到一帧新鲜 DP121 后该怎么做（固件回复 V2 §10 + App 回复第二节）。
enum MowerClockAction {
  /// 不用动。
  none,

  /// 不提醒，直接下发（机器没有计划、时区一致，只是时间差 ≥ 5 分钟：只发 `now`）。
  silent,

  /// 先提醒，用户确认后下发（时区不同，或机器有计划、同步会平移当前任务）。
  prompt,
}

/// 一帧新鲜 DP121 与手机的比较结果。
class MowerClockCheck {
  const MowerClockCheck._({
    required this.frame,
    required this.phone,
    required this.diffSeconds,
  });

  /// [frame] 是实时收到的 DP121，[receivedAt] 是收到它时的手机时刻。
  factory MowerClockCheck.evaluate({
    required MowerCurrentPlan frame,
    required DateTime receivedAt,
    required MowerPhoneZone phone,
  }) {
    final phoneUtcSeconds = receivedAt.millisecondsSinceEpoch ~/ 1000;
    return MowerClockCheck._(
      frame: frame,
      phone: phone,
      diffSeconds: phoneUtcSeconds - frame.deviceNowSeconds,
    );
  }

  final MowerCurrentPlan frame;
  final MowerPhoneZone phone;

  /// 手机 UTC − 机器 `now`（秒）：正数 = 机器慢了。
  final int diffSeconds;

  /// DP121 没有 `tz`：时间同步前的老固件，App 不下发对时、提示先升级（固件回复 V2 §9）。
  bool get oldFirmware => !frame.hasClock;

  /// 机器有当前计划（`t != 0`）：对时会平移它。
  bool get hasPlan => frame.type != MowerPlanType.none;

  /// 时间差 ≥ 5 分钟。
  bool get timeOff => diffSeconds.abs() >= mowerClockThreshold.inSeconds;

  /// 手机在半点时区或超出 ±12 小时：机器设不了，不下发 `tz`。
  bool get zoneUnsupported => !phone.supported;

  /// 手机标准时区与机器 `tz` 不同（只在手机时区机器能设时才算，设不了的不提醒）。
  bool get zoneDiffers =>
      !oldFirmware &&
      phone.supported &&
      phone.standardMinutes != frame.timezoneMinutes;

  /// 只有夏令时不一致（时区相同、机器 `dst` 与手机当前是否夏令时不符）：`dst` 只读，下发也改不了，
  /// 不提醒，只在时间同步页说明（冰岛、欧洲以外的地区等）。
  bool get dstDiffers {
    if (oldFirmware || phone.standardMinutes != frame.timezoneMinutes) {
      return false;
    }
    final machineDst = frame.dstMinutes ?? 0;
    return phone.dstOn ? machineDst != 60 : machineDst != 0;
  }

  /// 下发时要不要带 `now`（时区不同也一起校时）。
  bool get sendNow => !oldFirmware && (timeOff || zoneDiffers);

  /// 下发时带的 `tz`；不改时区为 null（下发 32767）。
  int? get sendTimezone => zoneDiffers ? phone.standardMinutes : null;

  MowerClockAction get action {
    if (!sendNow) return MowerClockAction.none;
    return hasPlan || zoneDiffers
        ? MowerClockAction.prompt
        : MowerClockAction.silent;
  }

  /// 时间差的整分钟数（向下取整，不带方向）。
  int get diffMinutes => diffSeconds.abs() ~/ 60;
}

/// DP121 对时下发（固件回复 V2 §2、§10-7）。
///
/// `st` / `et` / `t` 固定 0（固件忽略），`now` 不设置填 0，`tz` 不设置填 32767，`dst` 固定 255（只读哨兵，
/// 非 255 回 0x44）。字段顺序照固件文档。
abstract final class MowerClockCommand {
  static const int keepTimezone = 32767;
  static const int keepDst = 255;

  static String payload({int? nowSeconds, int? timezoneMinutes}) =>
      jsonEncode(<String, int>{
        'st': 0,
        'et': 0,
        't': 0,
        'now': nowSeconds ?? 0,
        'tz': timezoneMinutes ?? keepTimezone,
        'dst': keepDst,
      });
}

/// 一次对时（DP121 下发）的结果。
enum MowerClockSyncStatus {
  /// 没发出去：离线、已关机、SDK 报错（页面已由 `MowerDevice.failures` 提示）。
  notSent,

  /// DP115 成功（含跨天截断 / 结束当前计划，固件回复 V2 §6）。
  accepted,

  /// DP115 拒绝，见 [MowerClockSyncResult.rejectionMessage]。
  rejected,

  /// 发出去了，但等不到这一条的 DP115（已再查一次 DP121）。
  noResult,
}

class MowerClockSyncResult {
  const MowerClockSyncResult(this.status, [this.result]);

  const MowerClockSyncResult.notSent()
    : status = MowerClockSyncStatus.notSent,
      result = null;

  final MowerClockSyncStatus status;
  final MowerCommandResult? result;

  /// 拒绝文案（拒绝理由 V1.0：0x12=18 固件升级中、0x35=53 设备正忙、0x40=64 参数不在允许范围内……）。
  String get rejectionMessage =>
      result?.rejectionMessage ?? '操作未生效（码 ${result?.code ?? '-'}）';
}

/// 机器本地时间（「墙上时间」）的换算。
///
/// 机器本地时间 = UTC + (tz + dst)。返回的 DateTime 标成 UTC、字段（年月日时分、星期）就是机器墙上
/// 时间，只用来读字段和互相比较，**不能**和真实时刻（本机 `DateTime.now()`、倒计时终点）直接比先后。
/// 偏移未知（老固件、没报过 DP121）时退回手机本地时间。
abstract final class MowerClock {
  /// 某个真实时刻在机器上的墙上时间。
  static DateTime wallOf(DateTime instant, int? offsetMinutes) =>
      offsetMinutes == null
      ? instant.toLocal()
      : instant.toUtc().add(Duration(minutes: offsetMinutes));

  /// UTC 秒（DP121 的 st / et / now）在机器上的墙上时间。
  static DateTime wallOfUtcSeconds(int seconds, int? offsetMinutes) => wallOf(
    DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true),
    offsetMinutes,
  );

  /// 墙上时间当天零点（与 [wall] 同一种 DateTime）。
  static DateTime startOfDay(DateTime wall) => wall.isUtc
      ? DateTime.utc(wall.year, wall.month, wall.day)
      : DateTime(wall.year, wall.month, wall.day);

  /// 墙上时间次日零点。
  static DateTime nextDay(DateTime wall) => wall.isUtc
      ? DateTime.utc(wall.year, wall.month, wall.day + 1)
      : DateTime(wall.year, wall.month, wall.day + 1);

  /// 墙上时间当天的某个整点（[mowerStartMaxHours] 的 18:00）。
  static DateTime atHour(DateTime wall, int hour) => wall.isUtc
      ? DateTime.utc(wall.year, wall.month, wall.day, hour)
      : DateTime(wall.year, wall.month, wall.day, hour);

  /// 偏移文案：`UTC+08:00` / `UTC-05:00` / `UTC+05:30`。
  static String offsetLabel(int minutes) {
    final sign = minutes < 0 ? '-' : '+';
    final value = minutes.abs();
    return 'UTC$sign${_two(value ~/ 60)}:${_two(value % 60)}';
  }

  static String _two(int value) => value.toString().padLeft(2, '0');
}
