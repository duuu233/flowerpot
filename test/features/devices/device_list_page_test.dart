import 'dart:async';

import '../../support/plant_catalog.dart';
import '../../support/mock_tuya_repository.dart';
import 'package:flowerpot/src/app/flowerpot_app.dart';
import 'package:flowerpot/src/design_system/design_system.dart';
import 'package:flowerpot/src/features/devices/presentation/device_list_page.dart';
import 'package:flowerpot/src/features/mower/mower_dp.dart';
import 'package:flowerpot/src/features/mower/presentation/mower_home_page.dart';
import 'package:flowerpot/src/features/home/models/home_dashboard_model.dart';
import 'package:flowerpot/src/features/home/presentation/home_page.dart';
import 'package:flowerpot/src/routes/app_routes.dart';
import 'package:flowerpot/src/state.dart';
import 'package:flowerpot/src/tuya/tuya_models.dart';
import 'package:flowerpot/src/tuya/tuya_repository.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/asset_finder.dart';

void main() {
  testWidgets('设备列表只列真实设备：没有写死的割草机（2026-09-23 联调起删掉）', (tester) async {
    await _pumpDeviceList(tester, const Size(375, 812));

    expect(find.byKey(const Key('device-list-mower-demo')), findsNothing);
    expect(find.text('YSmower-01'), findsNothing);
    expect(find.text('YSplanter-01'), findsOneWidget);
    expect(find.text('YSplanter-02'), findsOneWidget);
    expect(find.text('YSplanter-03'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('device list page exposes the Figma content', (tester) async {
    await _pumpDeviceList(tester, const Size(375, 812));

    expect(find.text('设备列表'), findsOneWidget);
    expect(find.text('YSplanter-01'), findsOneWidget);
    expect(find.text('YSplanter-02'), findsOneWidget);
    expect(find.text('YSplanter-03'), findsOneWidget);
    // 两台在线花盆 + 一台离线；写死的割草机那张卡已删（2026-09-23）。
    expect(find.text('在线'), findsNWidgets(2));
    expect(find.text('离线'), findsOneWidget);
    expect(find.text('YSmower-01'), findsNothing);
    expect(find.byKey(const Key('device-list-add-button')), findsOneWidget);
    expect(findAssetImage(AppAssets.addIcon), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the header leads to the profile centre instead of going back', (
    tester,
  ) async {
    await _pumpDeviceList(tester, const Size(375, 812), withRoutes: true);

    expect(find.byKey(const Key('device-list-profile-button')), findsOneWidget);
    expect(find.byType(AppBackButton), findsNothing);

    await tester.tap(find.byKey(const Key('device-list-profile-button')));
    await tester.pumpAndSettle();

    expect(find.text('mine-target'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('device list remains usable at 320x568', (tester) async {
    await _pumpDeviceList(tester, const Size(320, 568));

    final thirdDevice = find.text('YSplanter-03');
    await tester.ensureVisible(thirdDevice);
    await tester.pump();

    expect(thirdDevice, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('add button starts the pairing flow with the device search', (
    tester,
  ) async {
    await _pumpDeviceList(tester, const Size(375, 812), withRoutes: true);

    await tester.tap(find.byKey(const Key('device-list-add-button')));
    await tester.pumpAndSettle();

    expect(find.text('device-search-target'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('没有植物的花盆也直接进详情页，不再先拦去选植物', (tester) async {
    // 植物的有无由设备上报的 116（-1 / 0..N）决定，详情页自己会画「未检测到
    // 植物」，也会在设备要求时弹引导窗；列表页不再替设备做这个判断。
    Object? deviceArguments;
    final state = await _pumpDeviceList(
      tester,
      const Size(375, 812),
      withRoutes: true,
      onDeviceArguments: (value) => deviceArguments = value,
    );

    await tester.tap(find.byKey(const Key('device-list-item-device-02')));
    await tester.pumpAndSettle();

    expect(find.text('device-home-target'), findsOneWidget);
    expect(find.text('plant-picker-target'), findsNothing);
    expect(state.selectedDevice?.id, 'device-02');
    expect((deviceArguments! as HomeDeviceArguments).deviceId, 'device-02');
    expect(tester.takeException(), isNull);
  });

  testWidgets('an offline device is not allowed into the device page', (
    tester,
  ) async {
    Object? deviceArguments;
    Object? pickerArguments;
    await _pumpDeviceList(
      tester,
      const Size(375, 812),
      withRoutes: true,
      onDeviceArguments: (value) => deviceArguments = value,
      onPlantPickerArguments: (value) => pickerArguments = value,
    );

    await tester.tap(find.byKey(const Key('device-list-item-device-03')));
    await tester.pumpAndSettle();

    expect(find.text('设备已离线'), findsOneWidget);
    expect(deviceArguments, isNull);
    expect(pickerArguments, isNull);
    // 还留在列表页。
    expect(find.text('设备列表'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('DP169 首次校准没结束的花盆不进设备页，只提示去设备上完成', (tester) async {
    // 2026-10-31 产品：首用 / 恢复出厂后设备先走教程与自动水位校准，first_calib 报 true
    // （完成、跳过或退出都算）之后 App 才能进设备页。
    Object? deviceArguments;
    await _pumpDeviceList(
      tester,
      const Size(375, 812),
      withRoutes: true,
      devices: <SmartPlanterDevice>[
        _device(
          id: 'device-01',
          name: 'YSplanter-01',
          online: true,
          firstCalibrated: false,
        ),
      ],
      onDeviceArguments: (value) => deviceArguments = value,
    );

    await tester.tap(find.byKey(const Key('device-list-item-device-01')));
    await tester.pumpAndSettle();

    expect(find.text(deviceFirstCalibrationPendingMessage), findsOneWidget);
    expect(deviceArguments, isNull);
    expect(find.text('设备列表'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('离线割草机仍可进入页面连接蓝牙，与花盆共用灰色离线胶囊', (tester) async {
    Object? mowerArguments;
    await _pumpDeviceList(
      tester,
      const Size(375, 812),
      withRoutes: true,
      devices: <SmartPlanterDevice>[
        _device(id: 'device-01', name: '花盆', online: false),
        _device(
          id: 'mower-01',
          name: '割草机',
          online: false,
          productId: MowerDp.productId,
        ),
      ],
      onMowerArguments: (value) => mowerArguments = value,
    );
    final labels = tester.widgetList<Text>(find.text('离线')).toList();
    expect(labels, hasLength(2));
    expect(labels.first.style, labels.last.style);
    expect(labels.first.style?.color, AppColors.textSecondary);

    await tester.tap(find.byKey(const Key('device-list-item-mower-01')));
    await tester.pumpAndSettle();
    expect(find.text('mower-home-target'), findsOneWidget);
    expect((mowerArguments! as MowerHomeArguments).deviceId, 'mower-01');
    expect(find.text('设备已离线'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a device with a chosen plant opens the detail page', (
    tester,
  ) async {
    Object? deviceArguments;
    final state = await _pumpDeviceList(
      tester,
      const Size(375, 812),
      withRoutes: true,
      onDeviceArguments: (value) => deviceArguments = value,
    );
    await state.selectPlant('device-02', PlantCatalog.items.first);
    await tester.pump();

    await tester.tap(find.byKey(const Key('device-list-item-device-02')));
    await tester.pumpAndSettle();

    final arguments = deviceArguments! as HomeDeviceArguments;
    expect(arguments.scene, HomeDashboardScene.withCompanionSummary);
    expect(tester.takeException(), isNull);
  });

  testWidgets('名称按产品 ID 现查的涂鸦产品名显示（随系统语言），不用激活时存下的设备名', (
    tester,
  ) async {
    // 2026-11-19：设备用英文请求激活，涂鸦设备名存成了「Flower Pot Test」；中文手机上
    // 按产品 ID 现查回「花盆test」，列表要显示后者。查不到产品名的设备退回设备名。
    await _pumpDeviceList(
      tester,
      const Size(375, 812),
      devices: <SmartPlanterDevice>[
        _device(id: 'device-01', name: 'Flower Pot Test', online: true),
        _device(id: 'device-02', name: '阳台那盆', online: true),
      ],
      productNames: const <String, String>{'device-01': '花盆test'},
    );
    await tester.pump();

    String nameOf(String id) =>
        tester.widget<Text>(find.byKey(Key('device-list-name-$id'))).data!;
    expect(nameOf('device-01'), '花盆test');
    expect(nameOf('device-02'), '阳台那盆');
    expect(find.text('Flower Pot Test'), findsNothing);
  });

  testWidgets('真机割草机点进去是割草机页面（带设备 ID），不进花盆详情', (tester) async {
    // 2026-09-21 割草机真机到位：设备列表里那一行来自涂鸦（`state.devices`），
    // 按产品 ID 认出是割草机，进割草机那套页面并绑到这台设备上。
    Object? mowerArguments;
    Object? deviceArguments;
    await _pumpDeviceList(
      tester,
      const Size(375, 812),
      withRoutes: true,
      devices: <SmartPlanterDevice>[
        _device(id: 'device-01', name: 'YSplanter-01', online: true),
        _device(
          id: 'mower-01',
          name: '割草机',
          online: true,
          productId: MowerDp.productId,
        ),
      ],
      onDeviceArguments: (value) => deviceArguments = value,
      onMowerArguments: (value) => mowerArguments = value,
    );

    // 所有设备名同一个样式（中文 / 英文都是常规字重）。
    FontWeight? weightOf(String id) => tester
        .widget<Text>(find.byKey(Key('device-list-name-$id')))
        .style
        ?.fontWeight;
    expect(weightOf('mower-01'), FontWeight.w400);
    expect(weightOf('device-01'), FontWeight.w400);

    await tester.tap(find.byKey(const Key('device-list-item-mower-01')));
    await tester.pumpAndSettle();

    expect(find.text('mower-home-target'), findsOneWidget);
    expect((mowerArguments! as MowerHomeArguments).deviceId, 'mower-01');
    expect(deviceArguments, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('连点两下只打开一个割草机页面（叠开两套会让下面那套不再刷新）', (tester) async {
    var opened = 0;
    await _pumpDeviceList(
      tester,
      const Size(375, 812),
      withRoutes: true,
      devices: <SmartPlanterDevice>[
        _device(
          id: 'mower-01',
          name: '割草机',
          online: true,
          productId: MowerDp.productId,
        ),
      ],
      onMowerArguments: (_) => opened++,
    );
    final item = find.byKey(const Key('device-list-item-mower-01'));
    await tester.tap(item);
    // 第一下已经压上新页面（还没画出来），第二下仍落在列表这一行上。
    await tester.tap(item, warnIfMissed: false);
    await tester.pumpAndSettle();

    expect(opened, 1);
    expect(find.text('mower-home-target'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final online in [false, true]) {
    testWidgets('列表在线值只认涂鸦：DP113 true，SDK online=$online', (tester) async {
      final state = await _pumpDeviceList(
        tester,
        const Size(375, 812),
        devices: [
          _device(id: 'device-01', name: 'YSplanter-01', online: online),
          _device(
            id: 'mower-01',
            name: '割草机',
            online: online,
            productId: MowerDp.productId,
          ),
        ],
        rawDps: {
          'mower-01': {MowerDp.shutdownReport: true},
        },
      );
      await tester.pump();
      if (!online) {
        expect(state.isMowerShutdown('mower-01'), isTrue, reason: '控制页仍保留关机门禁');
      }
      expect(find.text('已关机'), findsNothing);
      expect(find.text(online ? '在线' : '离线'), findsNWidgets(2));
      expect(
        find.descendant(
          of: find.byKey(const Key('device-list-item-mower-01')),
          matching: find.text(online ? '在线' : '离线'),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('割草机实时报 DP113 关机：在线写「已关机」，离线优先写「离线」，开机回到「在线」', (
    tester,
  ) async {
    final mower = _device(
      id: 'mower-01',
      name: '割草机',
      online: true,
      productId: MowerDp.productId,
    );
    final repository = _DeviceListRepository([mower])
      ..rawDpsByDevice['mower-01'] = <int, Object?>{};
    final state = await _pumpDeviceList(
      tester,
      const Size(375, 812),
      repository: repository,
    );
    // 接上设备上报监听（列表 helper 只拉清单），不要后台在线轮询。
    await state.initialize();
    state.pauseDeviceWatch();
    await tester.pump();
    Finder pill(String text) => find.descendant(
      of: find.byKey(const Key('device-list-item-mower-01')),
      matching: find.text(text),
    );
    expect(pill('在线'), findsOneWidget);

    // 设备已报关机，SDK 模型还保留着上一次开机的 false。
    repository.rawDpsByDevice['mower-01']![MowerDp.shutdownReport] = false;
    repository.pushDeviceUpdate(
      DeviceUpdate.changed(
        mower,
        changedDps: {MowerDp.shutdownReport},
        reportedDps: {MowerDp.shutdownReport: true},
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(pill('已关机'), findsOneWidget);
    expect(pill('在线'), findsNothing);

    // 断电离线：离线优先（与割草机首页一致）
    repository.pushDeviceUpdate(
      DeviceUpdate.changed(mower.copyWith(online: false)),
    );
    await tester.pump();
    await tester.pump();
    expect(pill('离线'), findsOneWidget);
    expect(pill('已关机'), findsNothing);

    // 下次开机：上线并首报 DP113=false
    repository.rawDpsByDevice['mower-01']![MowerDp.shutdownReport] = false;
    repository.pushDeviceUpdate(
      DeviceUpdate.changed(mower, changedDps: <int>{MowerDp.shutdownReport}),
    );
    await tester.pump();
    await tester.pump();
    expect(pill('在线'), findsOneWidget);
    expect(pill('已关机'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('设备列表读不出来时给错误和重试，而不是「暂无设备」', (tester) async {
    await tester.binding.setSurfaceSize(const Size(375, 812));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    // 与列表初次加载的测试一致：没有产品名时展示设备名，按设备核对重试后的在线状态。
    final repository = _FlakyDeviceListRepository(_devices)..productName = '';
    final state = FlowerpotState(repository: repository);
    addTearDown(state.dispose);

    // 第一次读取失败：登录路径吞掉异常，列表就是空的——「重新登录后设备全没了」
    // 的现场就是这样。
    await expectLater(state.refreshDevices(), throwsA(isA<TuyaException>()));
    expect(state.deviceLoadError, contains('home_query_failed'));

    await tester.pumpWidget(
      FlowerpotScope(
        state: state,
        child: MaterialApp(
          theme: buildAppTheme(),
          home: const DeviceListPage(),
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const Key('device-list-error')), findsOneWidget);
    expect(find.text('设备列表没读出来'), findsOneWidget);
    // 不能再画成「暂无设备」。
    expect(find.text('暂无设备'), findsNothing);
    expect(
      find.byKey(const Key('empty-device-list-illustration')),
      findsNothing,
    );
    // 现场信息直接画在页面上：查的是哪个家庭、读到几台，不用再进联调页。
    final diagnostics = tester.widget<SelectableText>(
      find.byKey(const Key('device-list-diagnostics')),
    );
    expect(diagnostics.data, contains('设备 0 台'));
    expect(diagnostics.data, contains('家庭'));

    // 重试成功后恢复成正常列表。
    repository.failing = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('device-list-error')), findsNothing);
    expect(find.text('YSplanter-01'), findsOneWidget);
    expect(find.text('在线'), findsNWidgets(2));
    expect(find.text('离线'), findsOneWidget);
    expect(state.deviceLoadError, isNull);
    state.pauseDeviceWatch();
    expect(tester.takeException(), isNull);
  });

  group('左滑移出设备', () {
    Finder row(String id) => find.byKey(Key('device-list-item-$id'));
    Finder action(String id) => find.byKey(Key('device-list-remove-$id'));

    Future<void> swipeOpen(WidgetTester tester, String id) async {
      await tester.drag(row(id), const Offset(-160, 0));
      await tester.pumpAndSettle();
    }

    testWidgets('左滑只露出按钮；点行收回，不进设备页', (tester) async {
      Object? deviceArguments;
      final repository = _DeviceListRepository(_devices);
      await _pumpDeviceList(
        tester,
        const Size(375, 812),
        withRoutes: true,
        repository: repository,
        onDeviceArguments: (value) => deviceArguments = value,
      );
      expect(action('device-01'), findsNothing);

      await swipeOpen(tester, 'device-01');
      expect(action('device-01'), findsOneWidget);
      expect(find.text('移出设备'), findsOneWidget);
      expect(repository.removed, isEmpty);

      await tester.tapAt(tester.getCenter(row('device-01')));
      await tester.pumpAndSettle();
      expect(action('device-01'), findsNothing);
      expect(deviceArguments, isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('同一时间只滑开一行，滑得不够会弹回', (tester) async {
      await _pumpDeviceList(tester, const Size(375, 812));

      await swipeOpen(tester, 'device-01');
      await swipeOpen(tester, 'device-02');
      expect(action('device-01'), findsNothing);
      expect(action('device-02'), findsOneWidget);

      await tester.drag(row('device-03'), const Offset(-40, 0));
      await tester.pumpAndSettle();
      expect(action('device-02'), findsNothing);
      expect(action('device-03'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('二次确认点取消不解绑；确认后解绑并从列表消失', (tester) async {
      final repository = _DeviceListRepository(_devices);
      final state = await _pumpDeviceList(
        tester,
        const Size(375, 812),
        repository: repository,
      );
      state.selectDevice('device-02');

      await swipeOpen(tester, 'device-01');
      await tester.tap(action('device-01'));
      await tester.pumpAndSettle();
      expect(find.textContaining('进入待配网状态'), findsOneWidget);
      await tester.tap(find.byKey(const Key('app-dialog-cancel')));
      await tester.pumpAndSettle();
      expect(repository.removed, isEmpty);
      expect(row('device-01'), findsOneWidget);
      expect(action('device-01'), findsNothing);

      await swipeOpen(tester, 'device-01');
      await tester.tap(action('device-01'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('app-dialog-confirm')));
      await tester.pumpAndSettle();
      // 走「移除设备」，不是会清数据的 resetFactory。
      expect(repository.removed, <String>['device-01:false']);
      expect(row('device-01'), findsNothing);
      expect(row('device-02'), findsOneWidget);
      expect(find.text('设备已移出'), findsOneWidget);
      expect(state.selectedDevice?.id, 'device-02', reason: '移出别的设备不动选中项');
      expect(tester.takeException(), isNull);
    });

    testWidgets('离线设备也能移出，提示上线后执行', (tester) async {
      final repository = _DeviceListRepository(_devices);
      await _pumpDeviceList(
        tester,
        const Size(375, 812),
        repository: repository,
      );

      await swipeOpen(tester, 'device-03');
      await tester.tap(action('device-03'));
      await tester.pumpAndSettle();
      expect(find.textContaining('下次上线时清除配网信息'), findsOneWidget);
      await tester.tap(find.byKey(const Key('app-dialog-confirm')));
      await tester.pumpAndSettle();
      expect(repository.removed, <String>['device-03:false']);
      expect(row('device-03'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('收到 onDeviceRemoved：列表立即刷新；确认框开着也不重复解绑', (tester) async {
      final repository = _DeviceListRepository(_devices);
      final state = await _pumpDeviceList(
        tester,
        const Size(375, 812),
        repository: repository,
      );
      await state.initialize();
      state.pauseDeviceWatch();
      await tester.pump();

      repository.pushDeviceUpdate(const DeviceUpdate.removed('device-02'));
      await tester.pumpAndSettle();
      expect(row('device-02'), findsNothing);

      await swipeOpen(tester, 'device-01');
      await tester.tap(action('device-01'));
      await tester.pumpAndSettle();
      repository.pushDeviceUpdate(const DeviceUpdate.removed('device-01'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('app-dialog-confirm')));
      await tester.pumpAndSettle();
      expect(repository.removed, isEmpty);
      expect(row('device-01'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('刷新还没返回时移出设备，旧清单不会把它带回来', (tester) async {
      final repository = _DeviceListRepository(_devices);
      final state = await _pumpDeviceList(
        tester,
        const Size(375, 812),
        repository: repository,
      );
      final pending = Completer<List<SmartPlanterDevice>>();
      repository.pending = pending;
      final refresh = state.refreshDevices();
      await state.removeDevice('device-01', resetFactory: false);
      pending.complete(_devices);
      await refresh;
      state.pauseDeviceWatch();
      await tester.pumpAndSettle();

      expect(row('device-01'), findsNothing);
      expect(row('device-02'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}

Future<FlowerpotState> _pumpDeviceList(
  WidgetTester tester,
  Size size, {
  bool withRoutes = false,
  List<SmartPlanterDevice>? devices,
  Map<String, String> productNames = const <String, String>{},
  ValueChanged<Object?>? onDeviceArguments,
  ValueChanged<Object?>? onPlantPickerArguments,
  ValueChanged<Object?>? onMowerArguments,
  Map<String, Map<int, Object?>> rawDps = const <String, Map<int, Object?>>{},
  _DeviceListRepository? repository,
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final state = FlowerpotState(
    repository: (repository ?? _DeviceListRepository(devices ?? _devices))
      ..rawDpsByDevice.addAll(rawDps)
      ..productNames.addAll(productNames),
  );
  addTearDown(state.dispose);
  await state.refreshDevices();
  // 列表用例验证点击和刷新，不需要后台在线轮询。
  state.pauseDeviceWatch();
  await tester.pumpWidget(
    FlowerpotScope(
      state: state,
      child: MaterialApp(
        theme: buildAppTheme(),
        home: const DeviceListPage(),
        onGenerateRoute: withRoutes
            ? (settings) {
                if (settings.name == AppRoutes.deviceSearch) {
                  return MaterialPageRoute<void>(
                    builder: (_) => const Scaffold(
                      body: Center(child: Text('device-search-target')),
                    ),
                  );
                }
                if (settings.name == AppRoutes.deviceHome) {
                  onDeviceArguments?.call(settings.arguments);
                  return MaterialPageRoute<void>(
                    builder: (_) => const Scaffold(
                      body: Center(child: Text('device-home-target')),
                    ),
                  );
                }
                if (settings.name == AppRoutes.plantPicker) {
                  onPlantPickerArguments?.call(settings.arguments);
                  return MaterialPageRoute<void>(
                    builder: (_) => const Scaffold(
                      body: Center(child: Text('plant-picker-target')),
                    ),
                  );
                }
                if (settings.name == AppRoutes.mine) {
                  return MaterialPageRoute<void>(
                    builder: (_) => const Scaffold(
                      body: Center(child: Text('mine-target')),
                    ),
                  );
                }
                if (settings.name == AppRoutes.mowerHome) {
                  onMowerArguments?.call(settings.arguments);
                  return MaterialPageRoute<void>(
                    builder: (_) => const Scaffold(
                      body: Center(child: Text('mower-home-target')),
                    ),
                  );
                }
                return null;
              }
            : null,
      ),
    ),
  );
  await tester.pump();
  return state;
}

List<SmartPlanterDevice> get _devices => <SmartPlanterDevice>[
  _device(id: 'device-01', name: 'YSplanter-01', online: true),
  _device(id: 'device-02', name: 'YSplanter-02', online: true),
  _device(id: 'device-03', name: 'YSplanter-03', online: false),
];

SmartPlanterDevice _device({
  required String id,
  required String name,
  required bool online,
  String productId = 'pid-smart-planter',
  bool firstCalibrated = true,
}) {
  return SmartPlanterDevice(
    id: id,
    productId: productId,
    name: name,
    online: online,
    signal: online ? 86 : 0,
    battery: 94,
    charging: false,
    boundAt: DateTime(2026),
    plant: PlantCatalog.items.first,
    sensors: const SensorSnapshot(
      waterLevel: 80,
      illuminance: 305,
      ppfd: 5.642,
      airTemperature: 26.9,
      relativeHumidity: 52,
    ),
    settings: const DeviceControlSettings(),
    firmwareVersion: '1.0.8',
    macAddress: 'A4:C1:38:7B:2D:10',
    firstCalibrated: firstCalibrated,
  );
}

/// 先失败后成功：第一次 `getDevices` 抛错，`failing` 置回 false 后恢复正常。
class _FlakyDeviceListRepository extends MockTuyaRepository {
  _FlakyDeviceListRepository(this.items) : super(latency: Duration.zero);

  final List<SmartPlanterDevice> items;
  bool failing = true;

  @override
  Future<List<SmartPlanterDevice>> getDevices() async {
    if (failing) {
      throw const TuyaException('home_query_failed', '家庭列表查询失败');
    }
    return items;
  }
}

class _DeviceListRepository extends MockTuyaRepository {
  _DeviceListRepository(this.items) : super(latency: Duration.zero);

  final List<SmartPlanterDevice> items;

  /// 按设备 ID 回的涂鸦产品名；没列出的设备回空（模拟查不到，列表退回涂鸦设备名）。
  final Map<String, String> productNames = <String, String>{};

  /// 解绑记录：`设备ID:是否resetFactory`。
  final List<String> removed = <String>[];

  /// 不为空时清单查询等它完成，模拟慢网络。
  Completer<List<SmartPlanterDevice>>? pending;

  @override
  Future<List<SmartPlanterDevice>> getDevices() async =>
      await pending?.future ?? items;

  @override
  Future<void> removeDevice(
    String deviceId, {
    required bool resetFactory,
  }) async {
    removed.add('$deviceId:$resetFactory');
  }

  @override
  Future<Map<String, Object?>> deviceProductName(String deviceId) async =>
      <String, Object?>{'name': productNames[deviceId]};
}
