import 'package:flowerpot/src/features/mower/mower_current_plan.dart';
import 'package:flowerpot/src/features/mower/mower_time_sync.dart';
import 'package:flowerpot/src/features/mower/presentation/widgets/mower_start_dialog.dart';
import 'package:flutter_test/flutter_test.dart';

/// 割草机时间同步（2026-12-07，时间同步 V2.1 + 固件回复 V2）：DP121 tz / dst、对时下发、比较规则、机器时间。
void main() {
  group('DP121 tz / dst', () {
    test('新固件带 tz / dst；老固件没有为 null，不作废整帧', () {
      final plan = MowerCurrentPlan.parse(
        '{"st":1764833400,"et":1764840600,"t":2,"now":1764835200,"tz":60,"dst":60}',
      )!;
      expect(plan.timezoneMinutes, 60);
      expect(plan.dstMinutes, 60);
      expect(plan.offsetMinutes, 120);
      expect(plan.hasClock, isTrue);
      expect(plan.remainingSeconds, 5400);

      final west = MowerCurrentPlan.parse(
        '{"st":0,"et":0,"t":0,"now":1,"tz":-300,"dst":0}',
      )!;
      expect(west.timezoneMinutes, -300);
      expect(west.offsetMinutes, -300);

      final old = MowerCurrentPlan.parse('{"st":0,"et":0,"now":1}')!;
      expect(old.hasClock, isFalse);
      expect(old.offsetMinutes, isNull);

      final odd = MowerCurrentPlan.parse(
        '{"st":0,"et":0,"now":1,"tz":"60","dst":255}',
      )!;
      expect(odd.timezoneMinutes, isNull);
      expect(odd.dstMinutes, isNull);
    });

    test('只有 tz / dst 变也是新的一帧，计划身份不变', () {
      final winter = MowerCurrentPlan.parse(
        '{"st":0,"et":0,"t":0,"now":100,"tz":60,"dst":0}',
      )!;
      final summer = MowerCurrentPlan.parse(
        '{"st":0,"et":0,"t":0,"now":100,"tz":60,"dst":60}',
      )!;
      expect(winter.samePlan(summer), isTrue);
      expect(winter.sameFrame(summer), isFalse);
    });
  });

  test('对时下发：st / et / t 固定 0，now 不设为 0，tz 不设为 32767，dst 固定 255', () {
    expect(
      MowerClockCommand.payload(nowSeconds: 1764835200, timezoneMinutes: 60),
      '{"st":0,"et":0,"t":0,"now":1764835200,"tz":60,"dst":255}',
    );
    expect(
      MowerClockCommand.payload(nowSeconds: 1764835200),
      '{"st":0,"et":0,"t":0,"now":1764835200,"tz":32767,"dst":255}',
    );
    expect(
      MowerClockCommand.payload(timezoneMinutes: -300),
      '{"st":0,"et":0,"t":0,"now":0,"tz":-300,"dst":255}',
    );
  });

  test('手机时区：整点且在 ±12 小时内机器才设得了', () {
    const berlinSummer = MowerPhoneZone(
      standardMinutes: 60,
      currentMinutes: 120,
    );
    expect(berlinSummer.dstOn, isTrue);
    expect(berlinSummer.supported, isTrue);
    expect(
      const MowerPhoneZone(
        standardMinutes: -300,
        currentMinutes: -240,
      ).supported,
      isTrue,
    );
    expect(
      const MowerPhoneZone(standardMinutes: 330, currentMinutes: 330).supported,
      isFalse,
    );
    expect(
      const MowerPhoneZone(standardMinutes: 780, currentMinutes: 780).supported,
      isFalse,
    );
    expect(
      const MowerPhoneZone(standardMinutes: 480, currentMinutes: 480).dstOn,
      isFalse,
    );
  });

  group('比较与动作（固件回复 V2 §10 + App 回复第二节）', () {
    const machineNow = 1790000000;
    const berlinSummer = MowerPhoneZone(
      standardMinutes: 60,
      currentMinutes: 120,
    );

    MowerCurrentPlan frame({int t = 0, int? tz = 60, int? dst = 60}) =>
        MowerCurrentPlan(
          startSeconds: t == 0 ? 0 : machineNow - 600,
          endSeconds: t == 0 ? 0 : machineNow + 3600,
          deviceNowSeconds: machineNow,
          type: MowerPlanType.fromValue(t),
          timezoneMinutes: tz,
          dstMinutes: dst,
        );

    MowerClockCheck check(
      MowerCurrentPlan frame, {
      MowerPhoneZone phone = berlinSummer,
      int phoneAhead = 0,
    }) => MowerClockCheck.evaluate(
      frame: frame,
      receivedAt: DateTime.fromMillisecondsSinceEpoch(
        (machineNow + phoneAhead) * 1000,
        isUtc: true,
      ),
      phone: phone,
    );

    test('时区、夏令时一致，差不到 5 分钟：不动', () {
      final result = check(frame(), phoneAhead: 299);
      expect(result.timeOff, isFalse);
      expect(result.action, MowerClockAction.none);
      expect(result.sendNow, isFalse);
    });

    test('没有计划、时区一致、差 5 分钟以上：不提醒，只发 now', () {
      final result = check(frame(), phoneAhead: 600);
      expect(result.action, MowerClockAction.silent);
      expect(result.sendNow, isTrue);
      expect(result.sendTimezone, isNull);
      expect(result.diffMinutes, 10);
      final fast = check(frame(), phoneAhead: -600);
      expect(fast.diffSeconds, -600);
      expect(fast.action, MowerClockAction.silent);
    });

    test('时区不同：提醒，确认后发 now 和手机标准时区', () {
      final result = check(frame(tz: 0, dst: 0));
      expect(result.zoneDiffers, isTrue);
      expect(result.action, MowerClockAction.prompt);
      expect(result.sendNow, isTrue);
      expect(result.sendTimezone, 60);
    });

    test('有计划：差 5 分钟以上提醒（会平移当前任务），差得少不动', () {
      expect(
        check(frame(t: 1), phoneAhead: 600).action,
        MowerClockAction.prompt,
      );
      expect(check(frame(t: 2), phoneAhead: 60).action, MowerClockAction.none);
      expect(check(frame(t: 2)).hasPlan, isTrue);
    });

    test('只有夏令时不一致（dst 只读）：不提醒，差得多也只静默校时', () {
      const westAfrica = MowerPhoneZone(standardMinutes: 60, currentMinutes: 60);
      final same = check(frame(), phone: westAfrica);
      expect(same.dstDiffers, isTrue);
      expect(same.zoneDiffers, isFalse);
      expect(same.action, MowerClockAction.none);
      final slow = check(frame(), phone: westAfrica, phoneAhead: 900);
      expect(slow.action, MowerClockAction.silent);
      expect(slow.sendTimezone, isNull);
    });

    test('手机在半点时区：不下发 tz、不提醒时区，只按时间差校时', () {
      const india = MowerPhoneZone(standardMinutes: 330, currentMinutes: 330);
      final same = check(frame(tz: 300, dst: 0), phone: india);
      expect(same.zoneUnsupported, isTrue);
      expect(same.zoneDiffers, isFalse);
      expect(same.action, MowerClockAction.none);
      final slow = check(frame(tz: 300, dst: 0), phone: india, phoneAhead: 600);
      expect(slow.action, MowerClockAction.silent);
      expect(slow.sendTimezone, isNull);
    });

    test('老固件（DP121 没有 tz）：不下发', () {
      final result = check(frame(tz: null, dst: null), phoneAhead: 3600);
      expect(result.oldFirmware, isTrue);
      expect(result.sendNow, isFalse);
      expect(result.action, MowerClockAction.none);
    });
  });

  group('机器本地时间', () {
    test('UTC 秒按 tz + dst 换成机器墙上时间', () {
      final start = MowerClock.wallOfUtcSeconds(1764833400, 120);
      expect(start.isUtc, isTrue);
      expect(
        [start.year, start.month, start.day, start.hour, start.minute],
        [2025, 12, 4, 9, 30],
      );
      final end = MowerClock.wallOfUtcSeconds(1764840600, 120);
      expect([end.hour, end.minute], [11, 30]);
      expect(MowerClock.wallOfUtcSeconds(1764835200, 60).hour, 9);
    });

    test('偏移未知时退回手机本地时间', () {
      final instant = DateTime(2026, 12, 7, 15, 20);
      final wall = MowerClock.wallOf(instant, null);
      expect(wall.isUtc, isFalse);
      expect(wall, instant);
    });

    test('零点、次日、整点按同一种时间算', () {
      final wall = DateTime.utc(2026, 12, 7, 15, 20);
      expect(MowerClock.startOfDay(wall), DateTime.utc(2026, 12, 7));
      expect(MowerClock.nextDay(wall), DateTime.utc(2026, 12, 8));
      expect(MowerClock.atHour(wall, 18), DateTime.utc(2026, 12, 7, 18));
    });

    test('启动时长按机器当天 18:00 算', () {
      expect(mowerStartMaxHours(DateTime.utc(2026, 12, 7, 12, 30)), 5);
      expect(mowerStartMaxHours(DateTime.utc(2026, 12, 7, 17, 30)), 0);
      expect(mowerStartMaxHours(DateTime(2026, 12, 7, 12, 30)), 5);
    });

    test('偏移文案', () {
      expect(MowerClock.offsetLabel(480), 'UTC+08:00');
      expect(MowerClock.offsetLabel(-300), 'UTC-05:00');
      expect(MowerClock.offsetLabel(330), 'UTC+05:30');
      expect(MowerClock.offsetLabel(0), 'UTC+00:00');
    });
  });
}
