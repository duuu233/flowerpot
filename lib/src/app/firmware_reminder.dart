import '../core/config/debug_log_gate.dart';
import '../core/logging/ota_debug_log.dart';
import 'dart:async';

import 'package:flutter/material.dart';

import '../design_system/design_system.dart';
import '../features/devices/presentation/device_other_settings_page.dart';
import '../features/mower/mower_device.dart';
import '../features/mower/presentation/mower_firmware.dart';
import '../features/mower/presentation/mower_home_page.dart';
import '../features/mower/presentation/widgets/mower_bottom_nav.dart';
import '../routes/app_routes.dart';
import '../state.dart';
import '../tuya/ota_progress_layer.dart';
import '../tuya/tuya_models.dart';
import 'app_route_tracker.dart';

/// 固件升级提醒：按涂鸦平台给这次固件配的升级方式（[FirmwareUpgradeType]）弹不同的框
/// （2026-09-15 产品）。
///
/// | 升级方式 | 交互 |
/// | --- | --- |
/// | 提醒升级 | 弹「检测到 V x.y.z 新版本，确认是否升级」，取消 / 立刻更新 |
/// | 强制升级 | 弹「检测到 V x.y.z 新版本，请升级后使用」，只有立刻更新，返回键和点遮罩都关不掉 |
/// | 检测升级 | 不弹，保持现有的小红点 |
///
/// 「立刻更新」：关掉提醒弹窗，跳到这台设备的「其他设置」（割草机是切到「设置」栏），
/// 再弹固件升级框，用户确认后才升级（2026-09-23 产品；此前是跳过去直接升级）。
///
/// **只在设备页上监控**：进设备详情及其下各子页（[_isDevicePage]）时现问一次涂鸦；
/// 设备重新上线、固件版本变了也重新问，停在同一页时普通的状态刷新不重复问（2026-10-21
/// 起不再按 1 分钟缓存上一次结论）。设备列表、搜索 / 配网、「我的」一侧的
/// 页面都不监控。「其他设置」本身不弹——升级入口就在那一页上，而且「立刻更新」要跳去的
/// 正是它。
///
/// - 提醒升级点了「取消」，这次进设备面板就不再提醒；离开设备页（回列表、进「我的」）
///   之后再进来会重新提醒——对应平台说明「用户进入设备面板主动提醒」。
/// - 强制升级只要还有新版本、没在升级，每次回到设备页都会弹。
/// - 正在升级（且没超时卡住）时不弹；最上面盖着别的弹框时先不弹，关掉后路由栈一变再看。
/// - 设置页的 OTA 进度弹层开着（[OtaProgressLayer]，不论升级结果如何）时一律不弹
///   （2026-10-26 产品）；进度层关掉后再看。
class FirmwareReminderHost extends StatefulWidget {
  const FirmwareReminderHost({
    required this.state,
    required this.routes,
    required this.child,
    this.enabled = true,
    super.key,
  });

  final FlowerpotState state;
  final AppRouteTracker routes;

  /// 闪屏期间为 false。
  final bool enabled;
  final Widget child;

  /// 设备相关、但不属于「设备页」的路由。
  static const Set<String> _notDevicePages = <String>{
    AppRoutes.deviceList,
    AppRoutes.deviceSearch,
    AppRoutes.pairing,
    AppRoutes.pairingFailure,
    AppRoutes.pairingSuccess,
  };

  /// 设备详情及其下各子页（含「其他设置」），以及割草机那套页面（`/mower…`，2026-09-23：
  /// 「固件升级提醒机制跟花盆做一样的，红点和弹窗」）。
  static bool _isDevicePage(String? name) =>
      name != null &&
      ((name.startsWith('/devices/') && !_notDevicePages.contains(name)) ||
          _isMowerPage(name));

  static bool _isMowerPage(String? name) =>
      name != null && name.startsWith(AppRoutes.mowerHome);

  static String _displayVersion(String version) =>
      version.startsWith('V') ? version : 'V$version';

  static String remindMessage(String version) =>
      '检测到${_displayVersion(version)}新版本，确认是否升级';

  static String forceMessage(String version) =>
      '检测到${_displayVersion(version)}新版本，请升级后使用';

  @override
  State<FirmwareReminderHost> createState() => _FirmwareReminderHostState();
}

class _FirmwareReminderHostState extends State<FirmwareReminderHost> {
  /// 进页面、重新上线或设备版本变化时重新问。仅跳过本页升级成功引起的版本变化。
  Object? _checkedPage;
  String? _checkedDevice;
  String? _checkedVersion;
  OtaProgress? _checkedSuccess;

  /// 这次进设备面板已经点过「取消」的设备。离开设备页就清掉。
  final Set<String> _remindDismissed = <String>{};

  bool _scheduled = false;
  bool _evaluating = false;
  bool _dirty = false;

  @override
  void initState() {
    super.initState();
    widget.routes.addListener(_schedule);
    widget.state.addListener(_schedule);
    OtaProgressLayer.open.addListener(_schedule);
    if (widget.enabled) _schedule();
  }

  @override
  void didUpdateWidget(covariant FirmwareReminderHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.routes, widget.routes)) {
      oldWidget.routes.removeListener(_schedule);
      widget.routes.addListener(_schedule);
    }
    if (!identical(oldWidget.state, widget.state)) {
      oldWidget.state.removeListener(_schedule);
      widget.state.addListener(_schedule);
    }
    if (widget.enabled && !oldWidget.enabled) _schedule();
  }

  @override
  void dispose() {
    widget.routes.removeListener(_schedule);
    widget.state.removeListener(_schedule);
    OtaProgressLayer.open.removeListener(_schedule);
    super.dispose();
  }

  /// 路由栈回调发生在 Navigator 刷新过程中，状态通知也可能落在 build 里：都推到帧末再看。
  void _schedule() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (mounted) unawaited(_evaluate());
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// 一次只跑一轮；跑的过程中（例如弹窗开着）又有变化，跑完再看一遍。
  Future<void> _evaluate() async {
    if (_evaluating) {
      _dirty = true;
      return;
    }
    _evaluating = true;
    try {
      do {
        _dirty = false;
        await _evaluateOnce();
      } while (_dirty && mounted);
    } finally {
      _evaluating = false;
    }
  }

  Future<void> _evaluateOnce() async {
    if (!mounted || !widget.enabled) return;
    final state = widget.state;
    final page = widget.routes.currentPage;
    final name = page?.settings.name;
    // 割草机各页只有外壳带设备 ID，子页不带——统一取当前绑着的那台（MowerDevice）。
    final deviceId = page != null && FirmwareReminderHost._isDevicePage(name)
        ? FirmwareReminderHost._isMowerPage(name)
              ? MowerDevice.instance.deviceId
              : AppRoutes.deviceIdOf(page.settings) ?? state.selectedDevice?.id
        : null;
    _announceOtaConclusions(deviceId);
    // 离开设备页就算这次看完了设备面板，下次进来重新提醒。
    _remindDismissed.removeWhere((id) => id != deviceId);
    if (deviceId == null ||
        !state.authenticated ||
        !state.isDeviceOnline(deviceId)) {
      _checkedPage = null;
      _checkedDevice = null;
      _checkedVersion = null;
      _checkedSuccess = null;
      return;
    }
    if (name == AppRoutes.deviceOtherSettings) return;
    if (OtaProgressLayer.anyOpen) return;
    if (widget.routes.popupOnTop) return;
    // 「正在确认」满 3 分钟收尾成超时 / 失败的，结论和下一步已经给了，也不自动弹提醒。
    final running =
        (state.otaProgressFor(deviceId)?.status == OtaStatus.running &&
            (state.otaProgressFor(deviceId)?.verifyingVersion == true ||
                !state.otaStalled(deviceId))) ||
        state.otaVerificationConcluded(deviceId);
    if (running) return;

    final version = state.deviceById(deviceId)?.firmwareVersion;
    final progress = state.otaProgressFor(deviceId);
    final success = progress?.status == OtaStatus.success ? progress : null;
    final samePage = identical(_checkedPage, page) && _checkedDevice == deviceId;
    // 本页刚确认了新版本。此刻再问一次可能读到云端尚未撤掉的同一条升级。
    final justInstalled =
        samePage && success != null && !identical(success, _checkedSuccess);
    _checkedSuccess = success;
    if (!samePage || _checkedVersion != version) {
      _checkedPage = page;
      _checkedDevice = deviceId;
      _checkedVersion = version;
      if (justInstalled) return;
      await state.refreshFirmwareUpdate(deviceId);
      // 结论没变时状态层不会通知，自己再看一遍。
      _dirty = true;
      return;
    }

    final update = state.availableFirmwareFor(deviceId);
    if (update == null || update.inProgress) return;
    if (!await state.canStartFirmwareUpgrade(deviceId)) return;
    // 读取状态期间可能离开页面、弹出其他框或开始升级，不能继续弹旧提醒。
    if (!mounted ||
        !state.authenticated ||
        !state.isDeviceOnline(deviceId) ||
        widget.routes.currentPage != page ||
        OtaProgressLayer.anyOpen ||
        widget.routes.popupOnTop ||
        state.otaVerificationConcluded(deviceId) ||
        (state.otaProgressFor(deviceId)?.status == OtaStatus.running &&
            (state.otaProgressFor(deviceId)?.verifyingVersion == true ||
                !state.otaStalled(deviceId)))) {
      return;
    }
    switch (update.upgradeType) {
      case FirmwareUpgradeType.check:
        return;
      case FirmwareUpgradeType.remind:
        if (_remindDismissed.contains(deviceId)) return;
        await _alert(deviceId, update, force: false);
      case FirmwareUpgradeType.force:
        await _alert(deviceId, update, force: true);
    }
  }

  /// 「正在确认升级结果」满 3 分钟收尾（升级超时 / 版本未变的失败）时，进度弹层已经关了：
  /// 用户正停在这台设备的页面上就弹一条轻提示（2026-11-19）。弹层开着时结论就在弹层上，
  /// 不在这台设备页上的不补弹；收尾消息取一次就清掉。
  void _announceOtaConclusions(String? deviceId) {
    final ids = widget.state.takeOtaConclusionNotices();
    if (deviceId == null ||
        !ids.contains(deviceId) ||
        OtaProgressLayer.isOpenFor(deviceId)) {
      return;
    }
    final status = widget.state.otaProgressFor(deviceId)?.status;
    final context = widget.routes.navigator?.overlay?.context;
    if (context == null) return;
    if (status == OtaStatus.timedOut) {
      OtaDebugLog.ui('升级超时轻提示', deviceId: deviceId);
      showAppMessage(
        context,
        '固件升级超时，请检查设备电源和网络后重新检查',
        tone: AppMessageTone.info,
      );
    } else if (status == OtaStatus.failed) {
      OtaDebugLog.ui('升级失败轻提示（版本未变化）', deviceId: deviceId);
      showAppMessage(
        context,
        '固件升级失败，本次升级未生效',
        tone: AppMessageTone.error,
      );
    }
  }

  Future<void> _alert(
    String deviceId,
    FirmwareUpdate update, {
    required bool force,
  }) async {
    final dialogContext = widget.routes.navigator?.overlay?.context;
    if (dialogContext == null || !widget.state.isDeviceOnline(deviceId)) return;
    DebugLogGate.log(
      '[ota] 升级提醒（${force ? '强制' : '提醒'}）$deviceId → ${update.version}',
    );
    OtaDebugLog.ui(
      '弹升级提醒（${force ? '强制' : '提醒'}）→ ${update.version}',
      deviceId: deviceId,
    );
    final upgrade = await _showUpgradeDialog(
      dialogContext,
      deviceId,
      update.version,
      force: force,
    );
    OtaDebugLog.ui('升级提醒用户选择：${upgrade ? '立刻更新' : '取消/关闭'}', deviceId: deviceId);
    if (!mounted) return;
    if (!upgrade) {
      if (!widget.state.isDeviceOnline(deviceId)) return;
      _remindDismissed.add(deviceId);
      return;
    }
    if (!widget.state.isDeviceOnline(deviceId)) return;
    // 割草机（2026-09-23 产品，与花盆同理）：关提醒弹窗 → 退回割草机外壳、切到「设置」栏（升级入口
    // 「设备升级」在那一页）→ 再弹固件升级框（当前版本 → 新版本），确认后才升级。
    if (FirmwareReminderHost._isMowerPage(
      widget.routes.currentPage?.settings.name,
    )) {
      final navigator = widget.routes.navigator;
      navigator?.popUntil(
        (route) => route.settings.name == AppRoutes.mowerHome || route.isFirst,
      );
      MowerHomePage.tabRequests.value = MowerTab.settings;
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      final context = navigator?.overlay?.context;
      if (context != null && context.mounted) {
        await upgradeMowerFirmware(context, deviceId);
      }
      return;
    }
    unawaited(
      widget.routes.navigator?.pushNamed(
        AppRoutes.deviceOtherSettings,
        arguments: DeviceOtherSettingsArguments(
          deviceId: deviceId,
          startFirmwareUpgrade: true,
        ),
      ),
    );
  }

  /// 强制升级：只有「立刻更新」，返回键、点遮罩都关不掉。
  Future<bool> _showUpgradeDialog(
    BuildContext context,
    String deviceId,
    String version, {
    required bool force,
  }) {
    var resolved = false;
    ModalRoute<bool>? route;
    return showDialog<bool>(
      context: context,
      barrierDismissible: false,
      barrierColor: Colors.black.withValues(alpha: .4),
      builder: (dialogContext) {
        route = ModalRoute.of<bool>(dialogContext);
        void close(bool accepted) {
          if (resolved) return;
          resolved = true;
          Navigator.of(dialogContext).pop(accepted);
        }

        return ListenableBuilder(
          listenable: widget.state,
          builder: (_, _) {
            if (!widget.state.isDeviceOnline(deviceId) && !resolved) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (dialogContext.mounted) close(false);
              });
            }
            return PopScope(
              canPop: !force,
              child: AppDialog(
                key: force ? const Key('firmware-force-upgrade-dialog') : null,
                title: force
                    ? FirmwareReminderHost.forceMessage(version)
                    : FirmwareReminderHost.remindMessage(version),
                icon: Icons.system_update_alt_rounded,
                confirmLabel: '立刻更新',
                cancelLabel: '取消',
                showCancel: !force,
                onCancel: () => close(false),
                onConfirm: () => close(widget.state.isDeviceOnline(deviceId)),
              ),
            );
          },
        );
      },
    ).then((value) async {
      await route?.completed;
      return value ?? false;
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
