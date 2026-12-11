import 'package:flowerpot/src/state.dart';
import 'package:flowerpot/src/tuya/tuya_models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fixture_backend.dart';
import 'support/mock_tuya_repository.dart';

/// 水位校准等 DP160 回执（`calib:<对象>:ok/fail`）。
///
/// 2026-12-11 iPhone 现场：设备屏显示保存成功，App 没在 10 秒内收到 `calib:step4:ok`，
/// 用户再点「完成校准」，设备已退出校准回 fail，App 弹「从第 1 步重新开始」。现在第 4 步
/// 没等到推送时先读 SDK 设备模型、再请设备重报 DP160；仍没有就返回 `save_unconfirmed`，
/// 由 [FlowerpotState.confirmWaterLevelCalibration] 再查，**不重发 step4**。
void main() {
  late Duration receiptTimeout;
  late Duration saveGrace;

  setUp(() {
    receiptTimeout = FlowerpotState.calibrationReceiptTimeout;
    saveGrace = FlowerpotState.calibrationSaveGrace;
    FlowerpotState.calibrationReceiptTimeout = const Duration(milliseconds: 40);
    FlowerpotState.calibrationSaveGrace = const Duration(milliseconds: 40);
  });

  tearDown(() {
    FlowerpotState.calibrationReceiptTimeout = receiptTimeout;
    FlowerpotState.calibrationSaveGrace = saveGrace;
  });

  Future<(FlowerpotState, _CalibrationTuya, String)> signedIn() async {
    final tuya = _CalibrationTuya();
    final state = FlowerpotState(
      repository: tuya,
      backendRepository: FixtureBackend(),
    );
    addTearDown(state.dispose);
    await state.initialize();
    await state.login(
      account: 'demo@example.test',
      credential: 'demo',
      region: LoginRegion.overseas,
      verificationCode: false,
    );
    final device = state.devices.single;
    tuya.device = device;
    return (state, tuya, device.id);
  }

  // 原 state_backend_integration_test 里的「sends 0 through 3 and cancel 5, never 4」写于
  // 回执等待加入之前（10-19 起每步都等 DP160），一直没模拟回执；挪到这里补上回执，
  // 守的仍是下发顺序与取消发 step5。
  test('每步等到推送回执：依次下发 step0~step4，取消发 step5', () async {
    final (state, tuya, id) = await signedIn();

    for (var step = 0; step < 4; step++) {
      final result = await state.calibrateWaterLevel(id, step);
      expect(result.success, isTrue, reason: 'step$step');
      expect(result.message, '已记录');
    }
    final saved = await state.calibrateWaterLevel(id, 4);
    expect(saved.success, isTrue);
    expect(saved.message, '校准完成');
    expect(
      (await state.cancelWaterLevelCalibration(id)).success,
      isTrue,
    );

    expect(tuya.calibrationSteps, <String>[
      'step0',
      'step1',
      'step2',
      'step3',
      'step4',
      'step5',
    ]);
    expect(tuya.queriedDps, isEmpty, reason: '推送到了就不用请设备重报');
  });

  test('保存回执没推送过来、但 SDK 模型已是 step4:ok：按成功', () async {
    final (state, tuya, id) = await signedIn();
    tuya.model(id, 'calib:step3:ok');
    tuya.reply = (step) => step == 'step4' ? _Reply.modelOnly : _Reply.push;

    final result = await state.calibrateWaterLevel(id, 4);

    expect(result.success, isTrue);
    expect(result.message, '校准完成');
    expect(tuya.calibrationSteps, <String>['step4']);
  });

  test('保存回执迟到：先 save_unconfirmed，重新确认时不重发 step4', () async {
    final (state, tuya, id) = await signedIn();
    tuya.model(id, 'calib:step3:ok');
    tuya.reply = (_) => _Reply.none;

    final first = await state.calibrateWaterLevel(id, 4);
    expect(first.success, isFalse);
    expect(first.code, 'save_unconfirmed');
    expect(tuya.queriedDps.single.$2, <int>[160], reason: '没等到就请设备重报 DP160');

    // 回执晚到，只落进了 SDK 模型。
    tuya.model(id, 'calib:step4:ok');
    final confirmed = await state.confirmWaterLevelCalibration(id);

    expect(confirmed.success, isTrue);
    expect(confirmed.message, '校准完成');
    expect(tuya.calibrationSteps, <String>['step4'], reason: '不能再发一次 step4');
  });

  test('请设备重报后推送回 fail：按保存失败', () async {
    final (state, tuya, id) = await signedIn();
    tuya.model(id, 'calib:step3:ok');
    tuya.reply = (_) => _Reply.none;
    tuya.onQuery = 'calib:step4:fail';

    final result = await state.calibrateWaterLevel(id, 4);

    expect(result.success, isFalse);
    expect(result.code, 'calib_fail');
  });

  test('模型里是发送前就有的旧值：不当成这次的结果', () async {
    final (state, tuya, id) = await signedIn();
    // 上一轮留下的 step4:ok，这次发 4 之前就已经是它。
    tuya.model(id, 'calib:step4:ok');
    tuya.reply = (_) => _Reply.none;

    final result = await state.calibrateWaterLevel(id, 4);

    expect(result.success, isFalse);
    expect(result.code, 'save_unconfirmed');
  });

  test('采样步没等到回执仍提示重发本步，不请设备重报', () async {
    final (state, tuya, id) = await signedIn();
    tuya.model(id, 'calib:begin:ok');
    tuya.reply = (_) => _Reply.none;

    final result = await state.calibrateWaterLevel(id, 1);

    expect(result.success, isFalse);
    expect(result.code, 'receipt_timeout');
    expect(tuya.queriedDps, isEmpty);
  });
}

enum _Reply { push, modelOnly, none }

/// 按步骤模拟设备回执：推送（同时写进 SDK 模型）、只写模型（推送漏了）、什么都不回。
class _CalibrationTuya extends MockTuyaRepository {
  _CalibrationTuya() : super(latency: Duration.zero);

  SmartPlanterDevice? device;
  _Reply Function(String step) reply = (_) => _Reply.push;

  /// 非空时 [queryDps] 让设备把这个值推上来。
  String? onQuery;

  final List<String> calibrationSteps = <String>[];

  static const _receiptObjects = <String, String>{'step0': 'begin'};

  void model(String id, String value) {
    rawDpsByDevice[id] = <int, Object?>{...?rawDpsByDevice[id], 160: value};
  }

  void _push(String id, String value) {
    model(id, value);
    final current = device;
    if (current == null) return;
    pushDeviceUpdate(
      DeviceUpdate.changed(
        current,
        changedDps: const <int>{160},
        reportedDps: <int, Object?>{160: value},
      ),
    );
  }

  @override
  Future<void> publishDps(String deviceId, Map<int, Object> dps) async {
    await super.publishDps(deviceId, dps);
    final step = dps[140];
    if (step is! String) return;
    calibrationSteps.add(step);
    final value = 'calib:${_receiptObjects[step] ?? step}:ok';
    switch (reply(step)) {
      case _Reply.push:
        _push(deviceId, value);
      case _Reply.modelOnly:
        model(deviceId, value);
      case _Reply.none:
        break;
    }
  }

  @override
  Future<Map<String, Object?>> queryDps(String deviceId, List<int> dps) async {
    final result = await super.queryDps(deviceId, dps);
    final value = onQuery;
    if (value != null) _push(deviceId, value);
    return result;
  }
}
