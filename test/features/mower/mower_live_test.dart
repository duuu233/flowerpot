import 'dart:async';

import 'package:flowerpot/src/features/mower/mower_device.dart';
import 'package:flowerpot/src/features/mower/mower_dp.dart';
import 'package:flowerpot/src/features/mower/mower_time_sync.dart';
import 'package:flowerpot/src/state.dart';
import 'package:flowerpot/src/tuya/tuya_models.dart';
import 'package:flowerpot/src/tuya/tuya_raw.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/mock_tuya_repository.dart';
import '../../support/plant_catalog.dart';

/// 割草机接真机（2026-09-21）：下发走涂鸦 SDK、上报按原始 DP 值解、没回显就回弹。
///
/// 用 testWidgets：回弹是 5 秒计时，假时钟下 `tester.pump(duration)` 一步跳过去。
/// ⚠️ 单例：每条用例开头、结尾都 `resetForTest`，结尾那次顺带取消还没到点的回弹计时器
/// （测试框架在用例体结束时就检查有没有挂着的 Timer，比 tearDown 早）。
void main() {
  testWidgets('SDK离线即使通道缓存在线，控制和参数都不下发且不乐观更新', (tester) async {
    final repo = _MowerRepository(online: false)
      ..wifiLinked = true
      ..bleLinked = true;
    final state = await _state(repo);
    await MowerDevice.instance.bind(state, owner: _owner, deviceId: _mowerId);
    final device = MowerDevice.instance;
    final rain = device.rainDetectEnable;
    final language = device.language;
    device.setRain(
      state,
      detectEnable: !rain,
      delayMinutes: 60,
      delaySwitch: true,
    );
    device.setLanguage(state, MowerLanguage.values.last);
    device.setSchedule(
      state,
      List.filled(7, const MowerScheduleDay(edge: true)),
    );
    await tester.pump();
    expect(device.rainDetectEnable, rain);
    expect(device.language, language);
    expect(device.schedule.every((day) => !day.edge), isTrue);
    for (final dps in [
      {MowerDp.switchGo: true},
      {MowerDp.rainDelay: 60},
    ]) {
      final result = await state.publishMowerDps(_mowerId, dps);
      expect(result.code, 'device_offline');
    }
    expect(repo.publishedDps, isEmpty);
    device.resetForTest();
  });
  testWidgets('异步通道查询期间SDK离线，查询返回在线也不放行下发', (tester) async {
    final repo = _DelayedLinkRepository();
    final state = await _state(repo);
    repo.hold = true;
    final pending = state.publishMowerDps(_mowerId, {MowerDp.mode: 'smart'});
    await tester.pump();
    repo.pushDeviceUpdate(DeviceUpdate.changed(_mower(online: false)));
    await tester.pump();
    expect(state.isDeviceOnline(_mowerId), isFalse);
    repo.reply.complete({'wifi': true, 'ble': true});
    await tester.pump();
    final result = await pending;
    expect(result.code, 'device_offline');
    expect(repo.publishedDps, isEmpty);
  });

  setUp(MowerDevice.instance.resetForTest);

  testWidgets('清单刷新拿到新DP后原首页立即跟随，无需退出重进', (tester) async {
    final repo = _MowerRepository()
      ..rawDpsByDevice[_mowerId] = {MowerDp.battery: 66};
    final state = await _state(repo);
    final device = MowerDevice.instance;
    await device.bind(state, owner: _owner, deviceId: _mowerId);
    expect(device.battery, 66);
    repo.rawDpsByDevice[_mowerId] = {MowerDp.battery: 99};
    await state.refreshDevices();
    await tester.pump();
    expect(device.battery, 99);
    device.resetForTest();
  });

  testWidgets('绑真机：设备快照里已上报的 DP 全部按原始值解出来', (tester) async {
    final repository = _MowerRepository();
    final week = List<MowerScheduleDay>.filled(7, const MowerScheduleDay());
    week[1] = const MowerScheduleDay(
      slotOne: MowerScheduleSlot(startMinutes: 540, endMinutes: 600),
      edge: true,
    );
    repository.rawDpsByDevice[_mowerId] = <int, Object?>{
      MowerDp.switchGo: true,
      MowerDp.mode: 'spot',
      MowerDp.status: 'spot_mowing',
      MowerDp.battery: 55,
      MowerDp.fault: 1 << 3,
      MowerDp.chargingStatus: 'charging',
      MowerDp.coverStatus: false,
      // raw 型：SDK 交给 App 的是十六进制串
      MowerDp.mowSchedule: TuyaRaw.hex(MowerScheduleCodec.encodeByDay(week)),
      MowerDp.zoneConfig: TuyaRaw.hex(
        MowerZoneCodec.encode(const <MowerZoneConfig>[
          MowerZoneConfig(index: 2, percent: 40, meters: 150),
        ]),
      ),
      MowerDp.rainDelaySwitch: true,
      MowerDp.rainDetectEnable: false,
      MowerDp.rainDelay: 30,
      MowerDp.language: 'german',
      MowerDp.operatingTime: 18,
    };
    final state = await _state(repository);
    final device = MowerDevice.instance;

    await device.bind(state, owner: _owner, deviceId: _mowerId);

    expect(device.isLive, isTrue);
    expect(device.switchGo, isTrue);
    expect(device.mode, MowerMode.spot);
    expect(device.status, MowerStatus.spotMowing);
    expect(device.battery, 55);
    // 协议 V2.3 位图：1<<3 = 第 3 位 = 机器翻倒
    expect(device.faultMessage, MowerFault.messages[3]);
    expect(device.charging, MowerChargingStatus.charging);
    expect(device.coverClosed, isFalse);
    expect(device.schedule[1].slotOne?.startMinutes, 540);
    expect(device.schedule[1].edge, isTrue);
    expect(device.schedule[0].isEmpty, isTrue);
    expect(device.zones[1].percent, 40);
    expect(device.zones[1].meters, 150);
    expect(device.zones[0].percent, 0);
    expect(device.rainDelaySwitch, isTrue);
    expect(device.rainDetectEnable, isFalse);
    expect(device.rainDelayMinutes, 30);
    expect(device.language, MowerLanguage.german);
    expect(device.operatingTimeHours, 18);
    device.resetForTest();
  });

  testWidgets('DP119未上报不编值，范围校验不下发，整数小时成功并读取回报', (tester) async {
    final repository = _MowerRepository()
      ..rawDpsByDevice[_mowerId] = <int, Object?>{};
    final state = await _state(repository);
    final device = MowerDevice.instance;
    await device.bind(state, owner: _owner, deviceId: _mowerId);
    expect(device.operatingTimeHours, isNull);
    expect(() => device.setOperatingTime(state, 0), throwsRangeError);
    expect(() => device.setOperatingTime(state, 25), throwsRangeError);
    expect(repository.publishedDps, isEmpty);
    bool? success;
    device.setOperatingTime(state, 3).then((value) => success = value);
    await tester.pump();
    await tester.pump();
    expect(success, isTrue);
    expect(repository.publishedDps.single.$2, <int, Object>{
      MowerDp.operatingTime: 3,
    });
    repository.rawDpsByDevice[_mowerId]![MowerDp.operatingTime] = 3;
    repository.pushDeviceUpdate(
      DeviceUpdate.changed(_mower(), changedDps: <int>{MowerDp.operatingTime}),
    );
    await tester.pump();
    await tester.pump();
    expect(device.operatingTimeHours, 3);
    device.resetForTest();
    expect(device.operatingTimeHours, isNull);
  });

  testWidgets('真机没报过计划时是空周，不再画稿子上的演示色块', (tester) async {
    final repository = _MowerRepository()
      ..rawDpsByDevice[_mowerId] = <int, Object?>{};
    final state = await _state(repository);

    await MowerDevice.instance.bind(state, owner: _owner, deviceId: _mowerId);

    expect(MowerDevice.instance.schedule.every((day) => day.isEmpty), isTrue);
    expect(MowerDevice.instance.zones.map((zone) => zone.percent), <int>[
      0,
      0,
      0,
      0,
      0,
    ]);
    MowerDevice.instance.resetForTest();
  });

  testWidgets('时间同步：对时只发 DP121（dst 固定 255），DP115 成功后再查一次 DP121', (tester) async {
    final repository = _MowerRepository()
      ..rawDpsByDevice[_mowerId] = <int, Object?>{
        MowerDp.scheduleCurrent:
            '{"st":0,"et":0,"t":0,"now":1790000000,"tz":60,"dst":0}',
      };
    final state = await _state(repository);
    final device = MowerDevice.instance;
    await device.bind(state, owner: _owner, deviceId: _mowerId);
    // 快照里的 DP121 只给偏移，不算对时比较用的新鲜帧。
    expect(device.machineOffsetMinutes, 60);
    expect(device.clockFrame, isNull);
    device.clock = () =>
        DateTime.fromMillisecondsSinceEpoch(1790000600 * 1000, isUtc: true);

    final pending = device.syncClock(
      state,
      setNow: true,
      timezoneMinutes: 480,
      reason: '用例',
    );
    await tester.pump();
    await tester.pump();
    final sent = repository.publishedDps.single.$2;
    expect(sent.keys.single, MowerDp.scheduleCurrent);
    expect(
      sent[MowerDp.scheduleCurrent],
      '{"st":0,"et":0,"t":0,"now":1790000600,"tz":480,"dst":255}',
    );

    repository.pushDeviceUpdate(
      DeviceUpdate.changed(
        _mower(),
        changedDps: <int>{MowerDp.commandResults},
        reportedDps: <int, Object?>{
          MowerDp.commandResults: '{"code":0,"seq":7,"dp":121}',
        },
      ),
    );
    await tester.pump();
    await tester.pump();
    final result = await pending;
    expect(result.status, MowerClockSyncStatus.accepted);
    await tester.pump();
    expect(repository.queriedDps.last.$1, _mowerId);
    expect(repository.queriedDps.last.$2, <int>[MowerDp.scheduleCurrent]);
    device.resetForTest();
  });

  testWidgets('时间同步：DP115 拒绝（0x12 OTA 忙）按拒绝码给文案', (tester) async {
    final repository = _MowerRepository()
      ..rawDpsByDevice[_mowerId] = <int, Object?>{};
    final state = await _state(repository);
    final device = MowerDevice.instance;
    await device.bind(state, owner: _owner, deviceId: _mowerId);

    final pending = device.syncClock(state, setNow: true, reason: '用例');
    await tester.pump();
    await tester.pump();
    expect(
      repository.publishedDps.single.$2[MowerDp.scheduleCurrent],
      contains('"tz":32767,"dst":255'),
    );
    repository.pushDeviceUpdate(
      DeviceUpdate.changed(
        _mower(),
        changedDps: <int>{MowerDp.commandResults},
        reportedDps: <int, Object?>{
          MowerDp.commandResults: '{"code":18,"seq":3,"dp":121}',
        },
      ),
    );
    await tester.pump();
    await tester.pump();
    final result = await pending;
    expect(result.status, MowerClockSyncStatus.rejected);
    expect(result.rejectionMessage, '固件升级中，暂不接受操作');
    device.resetForTest();
  });

  testWidgets('时间同步：0x08 查询走仓库；只有实时上报的 DP121 记为对时帧', (tester) async {
    final repository = _MowerRepository()
      ..rawDpsByDevice[_mowerId] = <int, Object?>{
        MowerDp.scheduleCurrent:
            '{"st":0,"et":0,"t":0,"now":1790000000,"tz":60,"dst":0}',
      };
    final state = await _state(repository);
    final device = MowerDevice.instance;
    await device.bind(state, owner: _owner, deviceId: _mowerId);
    final receivedAt = DateTime.utc(2026, 12, 7, 10);
    device.clock = () => receivedAt;

    expect(await device.queryClock(state, reason: '用例'), isTrue);
    expect(repository.queriedDps.single.$2, <int>[MowerDp.scheduleCurrent]);
    expect(device.clockFrame, isNull);

    const live = '{"st":0,"et":0,"t":0,"now":1796637000,"tz":60,"dst":0}';
    repository.rawDpsByDevice[_mowerId]![MowerDp.scheduleCurrent] = live;
    repository.pushDeviceUpdate(
      DeviceUpdate.changed(
        _mower(),
        changedDps: <int>{MowerDp.scheduleCurrent},
        reportedDps: <int, Object?>{MowerDp.scheduleCurrent: live},
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(device.clockFrame?.deviceNowSeconds, 1796637000);
    expect(device.clockFrameAt, receivedAt);
    expect(device.currentPlan?.deviceNowSeconds, 1796637000);

    repository.queryDpsSucceeds = false;
    expect(await device.queryClock(state, reason: '用例'), isFalse);
    device.resetForTest();
  });

  testWidgets('真机下发：经 SDK 发给这台设备；raw 型发十六进制串；多条按调用顺序发', (tester) async {
    final repository = _MowerRepository()
      ..rawDpsByDevice[_mowerId] = <int, Object?>{};
    final state = await _state(repository);
    final device = MowerDevice.instance;
    await device.bind(state, owner: _owner, deviceId: _mowerId);

    device.setMode(state, MowerMode.smart);
    device.setLanguage(state, MowerLanguage.french);
    const zones = <MowerZoneConfig>[
      MowerZoneConfig(index: 1, percent: 50, meters: 20),
    ];
    device.setZones(state, zones);
    await tester.pump();

    final sent = repository.publishedDps;
    expect(sent.every((entry) => entry.$1 == _mowerId), isTrue);
    expect(sent.map((entry) => entry.$2.keys.single).toList(), <int>[
      MowerDp.mode,
      MowerDp.language,
      MowerDp.zoneConfig,
    ]);
    expect(sent[0].$2[MowerDp.mode], 'smart');
    expect(sent[1].$2[MowerDp.language], 'french');
    expect(
      sent.last.$2[MowerDp.zoneConfig],
      TuyaRaw.hex(MowerZoneCodec.encode(zones)),
    );
    device.resetForTest();
  });

  testWidgets('下发后 5 秒没有回显：按设备当前值画回去（V2.2 §1 超时回弹）', (tester) async {
    final repository = _MowerRepository()
      ..rawDpsByDevice[_mowerId] = <int, Object?>{
        MowerDp.rainDetectEnable: false,
      };
    final state = await _state(repository);
    final device = MowerDevice.instance;
    await device.bind(state, owner: _owner, deviceId: _mowerId);

    device.setRain(
      state,
      detectEnable: true,
      delaySwitch: false,
      delayMinutes: 0,
    );
    await tester.pump();
    expect(device.rainDetectEnable, isTrue, reason: '先本地回显');

    await tester.pump(MowerDevice.echoTimeout);
    await tester.pump();
    expect(device.rainDetectEnable, isFalse, reason: '设备没回显 = 拒了，画回设备的值');
    device.resetForTest();
  });

  testWidgets('兜底现读：补上没推到页面的值并记日志，没变化不记，等回显的 DP 不盖回', (tester) async {
    final repository = _MowerRepository()
      ..rawDpsByDevice[_mowerId] = <int, Object?>{
        MowerDp.battery: 80,
        MowerDp.chargingStatus: 'not_charging',
        MowerDp.mode: 'standby',
        MowerDp.status: 'standby',
      };
    final state = await _state(repository);
    final device = MowerDevice.instance;
    await device.bind(state, owner: _owner, deviceId: _mowerId);
    await tester.pump();
    int fills() =>
        state.interactionLog.where((line) => line.contains('兜底 ←')).length;

    repository.rawDpsByDevice[_mowerId]!
      ..[MowerDp.battery] = 76
      ..[MowerDp.chargingStatus] = 'charging';
    await device.resyncFromSdk(state);
    expect(device.battery, 76);
    expect(device.charging, MowerChargingStatus.charging);
    expect(fills(), 1);

    await device.resyncFromSdk(state);
    expect(fills(), 1, reason: '没有变化：不刷新、不记日志');

    // 刚下发 DP3、还在等回显：快照里的旧值不盖回（下发后 5 秒保护）
    device.setMode(state, MowerMode.spot);
    await tester.pump();
    await device.resyncFromSdk(state);
    expect(device.mode, MowerMode.spot);
    device.resetForTest();
  });

  testWidgets('回显到了就以回显为准，到点也不回弹', (tester) async {
    final repository = _MowerRepository()
      ..rawDpsByDevice[_mowerId] = <int, Object?>{
        MowerDp.rainDetectEnable: false,
      };
    final state = await _state(repository);
    final device = MowerDevice.instance;
    await device.bind(state, owner: _owner, deviceId: _mowerId);

    device.setRain(
      state,
      detectEnable: true,
      delaySwitch: false,
      delayMinutes: 0,
    );
    await tester.pump();
    // 设备收下了，报上来 104=true。
    repository.rawDpsByDevice[_mowerId]![MowerDp.rainDetectEnable] = true;
    repository.pushDeviceUpdate(
      DeviceUpdate.changed(
        _mower(),
        changedDps: <int>{MowerDp.rainDetectEnable},
      ),
    );
    await tester.pump();
    await tester.pump(MowerDevice.echoTimeout);
    await tester.pump();

    expect(device.rainDetectEnable, isTrue);
    device.resetForTest();
  });

  testWidgets('设备离线：指令不发，页面收到一句提示，界面画回设备的值', (tester) async {
    final repository = _MowerRepository(online: false)
      ..wifiLinked = false
      ..bleLinked = false
      ..bleConnectSucceeds = false
      ..rawDpsByDevice[_mowerId] = <int, Object?>{
        MowerDp.switchGo: false,
        MowerDp.status: 'stop',
      };
    final state = await _state(repository);
    final device = MowerDevice.instance;
    final failures = <String>[];
    final sub = device.failures.listen(failures.add);
    await device.bind(state, owner: _owner, deviceId: _mowerId);

    device.setSwitch(state, on: true);
    await tester.pump();
    await tester.pump();

    expect(repository.publishedDps, isEmpty, reason: '离线门禁在发之前就拦下了');
    expect(failures, <String>['设备已离线']);
    expect(device.switchGo, isFalse);
    unawaited(sub.cancel());
    device.resetForTest();
  });

  testWidgets('设备在线：指令一定走 Wi-Fi（Internet 模式），蓝牙连着也不走蓝牙', (tester) async {
    final repository = _MowerRepository()
      ..wifiLinked = true
      ..bleLinked = true
      ..rawDpsByDevice[_mowerId] = <int, Object?>{
        MowerDp.switchGo: false,
        MowerDp.status: 'stop',
      };
    final state = await _state(repository);
    final device = MowerDevice.instance;
    await device.bind(state, owner: _owner, deviceId: _mowerId);

    device.setSwitch(state, on: true);
    await tester.pump();
    await tester.pump();

    expect(repository.publishedModes, <String>[
      'ThingDevicePublishModeInternet',
    ]);
    device.resetForTest();
  });

  testWidgets('SDK仍在线且仅蓝牙连着：走Auto，不改共享在线值', (tester) async {
    final repository = _MowerRepository(online: true)
      ..wifiLinked = false
      ..bleLinked = true
      ..rawDpsByDevice[_mowerId] = <int, Object?>{
        MowerDp.switchGo: false,
        MowerDp.status: 'stop',
      };
    final state = await _state(repository);
    final device = MowerDevice.instance;
    await device.bind(state, owner: _owner, deviceId: _mowerId);

    device.setSwitch(state, on: true);
    await tester.pump();
    await tester.pump();

    expect(repository.publishedDps.single.$2[MowerDp.switchGo], isTrue);
    expect(repository.publishedModes, <String>['ThingDevicePublishModeAuto']);
    expect(
      state.interactionLog.any((line) => line.contains('蓝牙（Wi-Fi 离线降级')),
      isTrue,
    );
    device.resetForTest();
  });

  testWidgets('割草机的上报不走花盆那套：列表那一行照样更新', (tester) async {
    final repository = _MowerRepository()
      ..rawDpsByDevice[_mowerId] = <int, Object?>{};
    final state = await _state(repository);
    expect(state.isMowerDevice(state.deviceById(_mowerId)!), isTrue);

    repository.pushDeviceUpdate(DeviceUpdate.changed(_mower(online: false)));
    await tester.pump();

    expect(state.deviceById(_mowerId)!.online, isFalse);
  });

  testWidgets('DP113 非在桩关机：判「已关机」，随后断电离线不降级蓝牙；开机首报 false 复位', (tester) async {
    final repository = _MowerRepository()
      ..bleLinked = false
      ..bleConnectSucceeds = false
      ..rawDpsByDevice[_mowerId] = <int, Object?>{};
    final state = await _state(repository);
    final device = MowerDevice.instance;
    await device.bind(state, owner: _owner, deviceId: _mowerId);
    await tester.pump();
    final connects = repository.bleConnectCalls;

    // 设备连发约 9 次 true：只认第一次
    repository.rawDpsByDevice[_mowerId]![MowerDp.shutdownReport] = true;
    for (var i = 0; i < 3; i++) {
      repository.pushDeviceUpdate(
        DeviceUpdate.changed(
          _mower(),
          changedDps: <int>{MowerDp.shutdownReport},
        ),
      );
      await tester.pump();
    }
    expect(state.isMowerShutdown(_mowerId), isTrue);
    expect(device.shutdown, isTrue);
    expect(device.commandsEnabled, isFalse);
    expect(
      state.interactionLog.where(
        (line) =>
            line.contains('关机 ←') &&
            line.contains('DP113 shutdown_report=true'),
      ),
      hasLength(1),
    );

    // 约 1 秒后断电离线：预期的离线，不降级连蓝牙、不报掉线
    repository.pushDeviceUpdate(DeviceUpdate.changed(_mower(online: false)));
    await tester.pump();
    await tester.pump();
    expect(state.isMowerShutdown(_mowerId), isTrue);
    expect(repository.bleConnectCalls, connects);
    expect(
      state.interactionLog.any((line) => line.contains('Wi-Fi 掉线，主动降级')),
      isFalse,
    );

    // 关机期间下发：提示写「已关机」
    final failures = <String>[];
    final sub = device.failures.listen(failures.add);
    device.setSwitch(state, on: true);
    await tester.pump();
    await tester.pump();
    expect(failures, <String>['割草机已关机，请开机后再操作']);
    unawaited(sub.cancel());

    // 下次开机：连云上线 + 首报 DP113=false
    repository.rawDpsByDevice[_mowerId]![MowerDp.shutdownReport] = false;
    repository.pushDeviceUpdate(
      DeviceUpdate.changed(_mower(), changedDps: <int>{MowerDp.shutdownReport}),
    );
    await tester.pump();
    await tester.pump();
    expect(state.isMowerShutdown(_mowerId), isFalse);
    expect(device.shutdown, isFalse);
    device.resetForTest();
  });

  testWidgets('DP113 旧快照晚于开机上报返回，不能重新标成已关机', (tester) async {
    final repository = _DelayedShutdownRepository();
    final state = await _state(repository);
    repository.pushDeviceUpdate(
      DeviceUpdate.changed(_mower(), changedDps: {MowerDp.shutdownReport}),
    );
    await tester.pump();
    expect(repository.readStarted, isTrue);
    repository.pushDeviceUpdate(
      DeviceUpdate.changed(
        _mower(),
        changedDps: {MowerDp.shutdownReport},
        reportedDps: {MowerDp.shutdownReport: false},
      ),
    );
    await tester.pump();
    repository.snapshot.complete({MowerDp.shutdownReport: true});
    await tester.pump();
    expect(state.isMowerShutdown(_mowerId), isFalse);
  });

  testWidgets('DP113 首报 false 丢了：离线过又上线也算开机，清掉「已关机」', (tester) async {
    final repository = _MowerRepository()
      ..rawDpsByDevice[_mowerId] = <int, Object?>{
        MowerDp.shutdownReport: false,
      };
    final state = await _state(repository);

    repository.rawDpsByDevice[_mowerId]![MowerDp.shutdownReport] = true;
    repository.pushDeviceUpdate(
      DeviceUpdate.changed(_mower(), changedDps: <int>{MowerDp.shutdownReport}),
    );
    await tester.pump();
    expect(state.isMowerShutdown(_mowerId), isTrue);

    // 关机那 1 秒里还在线的上报不算开机
    repository.pushDeviceUpdate(DeviceUpdate.changed(_mower()));
    await tester.pump();
    expect(state.isMowerShutdown(_mowerId), isTrue);

    repository.pushDeviceUpdate(DeviceUpdate.changed(_mower(online: false)));
    await tester.pump();
    repository.pushDeviceUpdate(DeviceUpdate.changed(_mower()));
    await tester.pump();
    expect(state.isMowerShutdown(_mowerId), isFalse);
  });

  testWidgets('设备清单拉回来：离线且快照 DP113=true 才算「已关机」，在线的旧值不认', (tester) async {
    final off = _MowerRepository(online: false)
      ..rawDpsByDevice[_mowerId] = <int, Object?>{MowerDp.shutdownReport: true};
    final offState = await _state(off);
    await tester.pump();
    expect(offState.isMowerShutdown(_mowerId), isTrue);

    final on = _MowerRepository()
      ..rawDpsByDevice[_mowerId] = <int, Object?>{MowerDp.shutdownReport: true};
    final onState = await _state(on);
    await tester.pump();
    expect(onState.isMowerShutdown(_mowerId), isFalse);
  });

  testWidgets('搜索页：割草机的产品 ID 也算本 App 的产品，扫到就列出来', (tester) async {
    final repository = _MowerRepository();
    final state = FlowerpotState(repository: repository);
    addTearDown(state.dispose);
    expect(await tester.runAsync(() => state.startBleDiscovery()), isTrue);

    repository
      ..pushBleDevice(
        const BleDevice(
          uuid: 'uuid-mower',
          name: '',
          mac: 'AA:BB:CC:00:00:31',
          productId: MowerDp.productId,
          rssi: -45,
          bound: false,
          supportWifiList: true,
        ),
      )
      ..pushBleDevice(
        const BleDevice(
          uuid: 'uuid-other',
          name: '别人的',
          mac: 'AA:BB:CC:00:00:32',
          productId: 'pid-other',
          rssi: -30,
          bound: false,
          supportWifiList: false,
        ),
      );
    await tester.pump();

    expect(state.bleDevices.map((item) => item.uuid), <String>['uuid-mower']);
    await tester.runAsync(() => state.stopBleDiscovery());
  });
}

const String _mowerId = 'mower-1';
final Object _owner = Object();

SmartPlanterDevice _mower({bool online = true}) => SmartPlanterDevice(
  id: _mowerId,
  productId: MowerDp.productId,
  name: '割草机',
  online: online,
  signal: 80,
  battery: 0,
  charging: false,
  boundAt: DateTime(2026, 9, 21),
  plant: PlantCatalog.items.first,
  sensors: const SensorSnapshot(
    waterLevel: 0,
    illuminance: 0,
    ppfd: 0,
    airTemperature: 0,
    relativeHumidity: 0,
  ),
  settings: const DeviceControlSettings(),
  firmwareVersion: '1.0.0',
  macAddress: 'AA:BB:CC:00:00:31',
);

/// 设备列表里只有一台割草机；其余照 Mock。
class _MowerRepository extends MockTuyaRepository {
  _MowerRepository({this.online = true})
    : super(latency: Duration.zero, seedDevice: false);

  final bool online;

  @override
  Future<List<SmartPlanterDevice>> getDevices() async => <SmartPlanterDevice>[
    _mower(online: online),
  ];
}

Future<FlowerpotState> _state(MockTuyaRepository repository) async {
  final state = FlowerpotState(repository: repository);
  addTearDown(state.dispose);
  await state.initialize();
  await state.refreshDevices();
  state.pauseDeviceWatch();
  return state;
}

class _DelayedShutdownRepository extends _MowerRepository {
  final snapshot = Completer<Map<int, Object?>?>();
  bool readStarted = false;

  @override
  Future<Map<int, Object?>?> rawDps(String deviceId) {
    readStarted = true;
    return snapshot.future;
  }
}

class _DelayedLinkRepository extends _MowerRepository {
  bool hold = false;
  final reply = Completer<Map<String, Object?>>();
  @override
  Future<Map<String, Object?>> deviceLinkState(String id) =>
      hold ? reply.future : super.deviceLinkState(id);
}
