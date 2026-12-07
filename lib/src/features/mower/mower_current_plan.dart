import 'dart:convert';

/// DP121 计划类型 `t`（协议 V3.1 增量，2026-10-30；MCU_VER ≥ 1.3.5 才带）。
enum MowerPlanType {
  /// `0` 无计划 / 未知；旧固件没有 `t` 字段也按它处理。
  none,

  /// `1` 定时计划：DP101 配置的计划到点自动开工（含中断后继续工作）。
  scheduled,

  /// `2` 手动计划：面板按键 / App 远程启动 / 定点割草（含中断后继续工作）。
  manual;

  static MowerPlanType fromValue(Object? value) => switch (value) {
    1 => scheduled,
    2 => manual,
    _ => none,
  };
}

/// DP121 schedule_current：机器当前计划（V3.0 §3.8，2026-10-26 新增；V3.1 加计划类型 `t`；
/// 2026-12-07 时间同步 V2.1 + 固件回复 V2 加 `tz` / `dst`，并改为双向）。
///
/// 设备发的是基准量 `{"st":计划开始,"et":计划结束,"t":计划类型,"now":本帧构建时的机器时间,
/// "tz":机器时区分钟,"dst":当前夏令时分钟}`（st / et / now 均为 UTC 秒），不是剩余秒，也不按倒计时上报：
/// 只在计划变化、机器校时 / 时区 / 夏令时变化、App 打开 / 连云 / 0x08 查询全量上报以及兜底
/// （有计划 60s / 无计划 300s）时发。剩余由 App 用 `et − now` 自己算并本地递减。
/// App 对时也是下发 DP121（见 `MowerClockCommand`），不再用 DP106 / 107 / 108 / 114。
class MowerCurrentPlan {
  const MowerCurrentPlan({
    required this.startSeconds,
    required this.endSeconds,
    required this.deviceNowSeconds,
    this.type = MowerPlanType.none,
    this.timezoneMinutes,
    this.dstMinutes,
  });

  final int startSeconds;
  final int endSeconds;
  final int deviceNowSeconds;

  /// 计划类型；旧固件（≤ 1.3.4）没有 `t`，按 [MowerPlanType.none]。
  final MowerPlanType type;

  /// 机器时区（分钟，**不含**夏令时，固件只用整点：60 的倍数）。时间同步前的老固件没有 `tz`，为 null。
  final int? timezoneMinutes;

  /// 机器当前夏令时偏移（分钟，0 / 60）：机器按欧洲规则自动切换、只读。没有为 null。
  final int? dstMinutes;

  /// 有没有带时区：没有 = 时间同步前的老固件，App 不对它下发对时（固件回复 V2 §9）。
  bool get hasClock => timezoneMinutes != null;

  /// 机器当前生效的 UTC 偏移（分钟）= tz + dst；老固件为 null。
  /// 机器本地时间 = UTC + 它（固件回复 V2 §2：`local = st + (tz + dst) × 60`）。
  int? get offsetMinutes {
    final tz = timezoneMinutes;
    return tz == null ? null : tz + (dstMinutes ?? 0);
  }

  /// st / et / now 是 u32，缺字段、负数、超范围或不是整数都整帧作废。
  /// `t` 缺字段或认不出按 0（协议 §3.8：缺 `t` 不能当解析失败）。
  /// `tz`（±1440 分钟内的整数）/ `dst`（0~120 的整数）缺字段或认不出为 null，不作废整帧。
  static MowerCurrentPlan? parse(Object? raw) {
    try {
      final data = raw is String ? jsonDecode(raw) : raw;
      if (data is! Map) return null;
      final values = <int>[];
      for (final key in ['st', 'et', 'now']) {
        final value = data[key];
        if (value is! int || value < 0 || value > 0xffffffff) return null;
        values.add(value);
      }
      final tz = data['tz'];
      final dst = data['dst'];
      return MowerCurrentPlan(
        startSeconds: values[0],
        endSeconds: values[1],
        deviceNowSeconds: values[2],
        type: MowerPlanType.fromValue(data['t']),
        timezoneMinutes: tz is int && tz >= -1440 && tz <= 1440 ? tz : null,
        dstMinutes: dst is int && dst >= 0 && dst <= 120 ? dst : null,
      );
    } on FormatException {
      return null;
    }
  }

  /// 有计划：起止都不为 0 且结束晚于开始。无计划时设备发 st=et=0。
  bool get active => startSeconds > 0 && endSeconds > startSeconds;

  /// 本帧时刻的剩余秒数：`max(0, et − now)`；无计划为 0。
  int get remainingSeconds {
    if (!active) return 0;
    final rest = endSeconds - deviceNowSeconds;
    return rest > 0 ? rest : 0;
  }

  /// 计划身份看 (st, et, t)：`now` 每帧都变，不代表计划变了；手动启动与定时计划可能撞出同一时段，
  /// 只有 `t` 变也算计划变了（V3.1 注意事项 13 / 15）。
  bool samePlan(MowerCurrentPlan? other) =>
      other != null &&
      other.startSeconds == startSeconds &&
      other.endSeconds == endSeconds &&
      other.type == type;

  /// 同一帧（快照反复刷进来的是同一个值）：全部字段都相同。
  bool sameFrame(MowerCurrentPlan? other) =>
      samePlan(other) &&
      other!.deviceNowSeconds == deviceNowSeconds &&
      other.timezoneMinutes == timezoneMinutes &&
      other.dstMinutes == dstMinutes;
}
