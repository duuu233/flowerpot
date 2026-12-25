import 'package:flutter/material.dart';

import '../../../core/config/debug_log_gate.dart';

import '../../../app/flowerpot_app.dart';
import '../../../design_system/design_system.dart';
import '../../../routes/app_routes.dart';
import '../../../shared/user_avatar.dart';
import '../../../shared/widgets/blocking_progress.dart';
import '../../../state.dart';
import '../../../tuya/tuya_models.dart';
import '../../home/models/home_dashboard_model.dart';
import '../../home/presentation/home_page.dart';
import '../../mower/presentation/mower_home_page.dart';
import 'device_online_guard.dart';

/// 花盆 DP169 还不是 true 时点设备的提示。
const String deviceFirstCalibrationPendingMessage = '请先在设备上完成使用教程与水位校准';

class DeviceListPage extends StatefulWidget {
  const DeviceListPage({super.key, this.devices, this.onOpenProfile});

  final List<SmartPlanterDevice>? devices;

  /// Lets the shell switch to the profile tab instead of stacking a route.
  final VoidCallback? onOpenProfile;

  @override
  State<DeviceListPage> createState() => _DeviceListPageState();
}

class _DeviceListPageState extends State<DeviceListPage> {
  /// 当前左滑开的那一行的设备 ID，没有就是 null。
  final ValueNotifier<String?> _openRow = ValueNotifier<String?>(null);

  @override
  void dispose() {
    _openRow.dispose();
    super.dispose();
  }

  /// 打开设备页。
  ///
  /// 只剩离线这一道门禁：详情页整屏都是 DP 上报值，设备不在线时显示的是上一次
  /// 快照，而设置、校准、动画这些操作也会被设备直接拒掉。
  ///
  /// 2026-09-09 起**不再按 DP 116 判断有没有植物**：植物的有无由设备上报的
  /// -1 / 0..N 决定，详情页自己会画「未检测到植物」的样子，也会在设备要求时弹
  /// 「发现新植物」引导窗，不需要在列表页先把用户拦去选植物。
  void _openDevice(
    BuildContext context,
    FlowerpotState state,
    SmartPlanterDevice device,
  ) {
    // 防连点（2026-12-01）：第一下已经压上新页面、本页不在最上层了，后面的点击不再开第二个。
    // 割草机页面共用一个 MowerDevice，叠开两套时上面那套退出会把绑定解掉，留下那套就不再刷新。
    if (ModalRoute.of(context)?.isCurrent == false) return;
    // 这里已经是设备列表页，提示即可，不用再往列表页跳。
    // ⚠️ 割草机不拦（2026-09-23）：它只连蓝牙也能控制，而蓝牙是进了割草机页面才去连的——
    // 这里按「Wi-Fi 离线」拦下，就永远连不上蓝牙。花盆照旧拦。
    if (!device.online && !state.isMowerDevice(device)) {
      showAppMessage(context, deviceOfflineMessage, tone: AppMessageTone.error);
      return;
    }
    // 真机割草机（2026-09-21）：进割草机那套页面并绑到这台设备上，不进花盆详情。
    // 花盆详情整页读的是花盆的 DP（植物、水位……），割草机的 DP 号和它重叠、含义全不同。
    if (state.isMowerDevice(device)) {
      Navigator.pushNamed(
        context,
        AppRoutes.mowerHome,
        arguments: MowerHomeArguments(deviceId: device.id),
      );
      return;
    }
    // DP169 `first_calib`（2026-10-31 产品）：设备首用 / 恢复出厂后的教程与自动水位校准
    // 没结束时不进设备页，等设备报 true（完成、跳过或退出校准都算）。
    if (!device.firstCalibrated) {
      showAppMessage(
        context,
        deviceFirstCalibrationPendingMessage,
        tone: AppMessageTone.info,
      );
      return;
    }
    state.selectDevice(device.id);
    Navigator.pushNamed(
      context,
      AppRoutes.deviceHome,
      arguments: HomeDeviceArguments(
        deviceId: device.id,
        scene: HomeDashboardScene.withCompanionSummary,
      ),
    );
  }

  /// 左滑「移出设备」：二次确认后解绑，在线、离线都能移出，花盆和割草机同一套。
  ///
  /// 走的是设置页「移除设备」那条路（`removeDevice`，不发 DP141）：设备在线会立即收到
  /// 通知、清除配网信息并进入待配网；离线则等下次上线再执行，由涂鸦完成，App 不用补发。
  Future<void> _removeDevice(
    FlowerpotState state,
    SmartPlanterDevice device,
  ) async {
    if (ModalRoute.of(context)?.isCurrent == false) return;
    final name = state.deviceDisplayName(device);
    final confirmed = await showAppConfirmDialog(
      context,
      title: '移出设备',
      message: device.online
          ? '移出后“$name”将清除配网信息并进入待配网状态，需要重新配网才能使用，确定继续吗？'
          : '“$name”当前离线，移出后会在下次上线时清除配网信息，需要重新配网才能使用，确定继续吗？',
      confirmLabel: '移出设备',
      destructive: true,
    );
    if (!mounted) return;
    _openRow.value = null;
    if (!confirmed) return;
    // 确认框开着时设备可能已被别的手机解绑，那一行已经没了，不再重复解绑。
    if (state.deviceById(device.id) == null) {
      showAppMessage(context, '设备已移出', tone: AppMessageTone.success);
      return;
    }
    // 不可逆，点一次就够。
    final result = await withBlockingProgress(
      context,
      () => state.removeDevice(device.id, resetFactory: false),
    );
    // 移出最后一台后首页换成「添加设备」，本页已经不在了。
    if (!mounted || result == null) return;
    showAppMessage(
      context,
      // 有 code 说明还有要交代的（例如后台记录清理待重试），照原文提示。
      result.success && result.code == null ? '设备已移出' : result.message,
      tone: result.success ? AppMessageTone.success : AppMessageTone.error,
    );
  }

  /// 重新拉设备列表。失败原因用统一的提示条说出来——以前 `onRefresh` 直接把
  /// 异常抛回 `RefreshIndicator`，只进日志，用户下拉半天看不到任何反馈。
  Future<void> _reload(BuildContext context, FlowerpotState state) async {
    final result = await state.reloadDevices();
    if (!context.mounted || result.success) return;
    // 没网时页面本身就写着「当前网络不可用」，全局「网络异常」弹窗也会出来，
    // 再叠一条红色 toast 是第三遍。
    if (state.deviceLoadOffline) return;
    showAppMessage(context, result.message, tone: AppMessageTone.error);
  }

  @override
  Widget build(BuildContext context) {
    final state = FlowerpotScope.of(context);
    final items = widget.devices ?? state.devices;
    return AppPageScaffold(
      appBar: AppPageHeader(
        title: '设备列表',
        // This is the root screen: the Figma frame draws a back chevron here,
        // but there is nothing to pop back to, so the slot holds the profile
        // entry instead. Do not re-add the chevron from the design.
        automaticallyImplyLeading: false,
        leading: _ProfileEntryButton(
          avatarImage: resolveUserAvatar(state.user?.avatarUrl),
          onPressed:
              widget.onOpenProfile ??
              () => Navigator.pushNamed(context, AppRoutes.mine),
        ),
        actions: <Widget>[
          _AddDeviceButton(
            onPressed: () =>
                Navigator.pushNamed(context, AppRoutes.deviceSearch),
          ),
        ],
      ),
      background: AppPageBackground.standard,
      body: RefreshIndicator(
        color: AppColors.brandPrimary,
        onRefresh: () => _reload(context, state),
        child: ResponsiveContent(
          padding: EdgeInsets.zero,
          // 读取失败和「账号下真的没有设备」要分开：都画成「暂无设备」的话，
          // 重新登录后列表拉不出来，用户看到的就是设备全部消失。
          child: items.isEmpty && state.deviceLoadOffline
              ? _DeviceListOffline(onRetry: () => _reload(context, state))
              : items.isEmpty && state.deviceLoadError != null
              ? _DeviceListError(
                  message: state.deviceLoadError!,
                  diagnostics: state.sessionDiagnostics,
                  onRetry: () => _reload(context, state),
                )
              : items.isEmpty
              ? _EmptyDeviceList(diagnostics: state.sessionDiagnostics)
              : NotificationListener<ScrollStartNotification>(
                  // 上下滚动时收回左滑开的那一行。
                  onNotification: (_) {
                    _openRow.value = null;
                    return false;
                  },
                  child: ListView.separated(
                    key: const Key('device-list-view'),
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.pageMargin,
                      25,
                      AppSpacing.pageMargin,
                      24,
                    ),
                    itemCount: items.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 12),
                    itemBuilder: (context, index) {
                      final device = items[index];
                      return AppSwipeAction(
                        key: ValueKey<String>('device-list-swipe-${device.id}'),
                        rowId: device.id,
                        openRow: _openRow,
                        actionLabel: '移出设备',
                        actionKey: Key('device-list-remove-${device.id}'),
                        onAction: () => _removeDevice(state, device),
                        child: _DeviceListCard(
                          key: Key('device-list-item-${device.id}'),
                          device: device,
                          shutdown: state.isMowerShutdown(device.id),
                          onTap: () => _openDevice(context, state, device),
                        ),
                      );
                    },
                  ),
                ),
        ),
      ),
    );
  }
}

class _ProfileEntryButton extends StatelessWidget {
  const _ProfileEntryButton({required this.onPressed, this.avatarImage});

  final VoidCallback onPressed;
  final ImageProvider<Object>? avatarImage;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Semantics(
        button: true,
        label: '个人中心',
        child: AppAvatar(
          key: const Key('device-list-profile-button'),
          size: 32,
          imageProvider: avatarImage,
          fallback: Image.asset(
            AppAssets.profileAvatarIcon,
            width: 32,
            height: 32,
            fit: BoxFit.contain,
            filterQuality: FilterQuality.high,
            excludeFromSemantics: true,
          ),
          backgroundColor: AppColors.brandSurface,
          onTap: onPressed,
        ),
      ),
    );
  }
}

class _AddDeviceButton extends StatelessWidget {
  const _AddDeviceButton({required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: IconButton(
        key: const Key('device-list-add-button'),
        tooltip: '添加设备',
        onPressed: onPressed,
        style: IconButton.styleFrom(
          minimumSize: const Size.square(40),
          padding: EdgeInsets.zero,
        ),
        icon: Image.asset(
          AppAssets.addIcon,
          width: 30,
          height: 30,
          fit: BoxFit.contain,
          filterQuality: FilterQuality.high,
        ),
      ),
    );
  }
}

class _DeviceListCard extends StatelessWidget {
  const _DeviceListCard({
    required this.device,
    required this.onTap,
    this.shutdown = false,
    super.key,
  });

  final SmartPlanterDevice device;
  final VoidCallback onTap;

  /// 割草机报过 DP113 关机（`FlowerpotState.isMowerShutdown`），显示规则见 [_OnlinePill]。
  final bool shutdown;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.surface,
      borderRadius: AppRadius.card,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: 92,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 7, 17, 7),
            child: Row(
              children: <Widget>[
                SizedBox(
                  width: 52,
                  child: Center(child: _DeviceListIcon(url: device.iconUrl)),
                ),
                const SizedBox(width: 15),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        // 2026-11-19：按手机系统语言动态显示——本机改过名显示自定义名，
                        // 否则按产品 ID 现查的涂鸦产品名（规则见 deviceDisplayName）。
                        FlowerpotScope.of(context).deviceDisplayName(device),
                        key: Key('device-list-name-${device.id}'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        // 所有设备名同一个样式（2026-09-23 产品：割草机和花盆「除了图标和名称，
                        // 其它样式保持一致」）。字重统一常规：App 没带字体，安卓系统中文字体
                        // 多半只有常规 / 粗体两档，w500 的中文名会落到粗体上，看着比英文名粗。
                        // （同日曾按「中文 w400、英文 w500」分开，两种设备反而不一样，已撤回。）
                        style: const TextStyle(
                          color: AppColors.textPrimary,
                          fontSize: 18,
                          fontWeight: FontWeight.w400,
                        ),
                      ),
                      const SizedBox(height: 8),
                      _OnlinePill(online: device.online, shutdown: shutdown),
                    ],
                  ),
                ),
                const AppTrailingChevron(),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 设备列表那一列的图：**直接用涂鸦平台上配的产品图**（`DeviceBean.getIconUrl`）。
///
/// 2026-09-12 产品口径：「设备列表页面的列表的图片就直接用涂鸦官网配置的图片，
/// 这里的数据都是来自涂鸦，和后端接口没有交集。」所以这里既不画写死的静态图
/// （那是最早的做法，和设备实际种的东西无关），也不去读 APP 后端的植物图
/// （`DevicePlantArtwork` 那一套只服务详情、设置、状态卡那几页）。
///
/// 涂鸦没配图就留空位——位置照占，免得右边的文字跳动。
class _DeviceListIcon extends StatelessWidget {
  const _DeviceListIcon({required this.url});

  static const double _width = 48;
  static const double _height = 62;

  final String url;

  @override
  Widget build(BuildContext context) {
    final source = url.trim();
    if (source.isEmpty) return _blank();
    return Image.network(
      source,
      width: _width,
      height: _height,
      fit: BoxFit.contain,
      filterQuality: FilterQuality.high,
      semanticLabel: '设备图片',
      errorBuilder: (_, _, _) => _blank(),
    );
  }

  Widget _blank() => const SizedBox(width: _width, height: _height);
}

/// 列表状态胶囊（2026-12-01 产品）：在线状态取涂鸦 SDK online，离线优先显示「离线」；
/// 在线时割草机报过 DP113 关机（true）显示「已关机」（灰色，同离线），否则「在线」。
/// 割草机首页状态胶囊同一优先级（`MowerControlPage`），两页一致。
class _OnlinePill extends StatelessWidget {
  const _OnlinePill({required this.online, this.shutdown = false});

  final bool online;
  final bool shutdown;

  @override
  Widget build(BuildContext context) {
    final lit = online && !shutdown;
    final foreground = lit ? AppColors.brandPrimary : AppColors.textSecondary;
    final background = lit
        ? AppColors.brandSurface
        : AppColors.divider.withValues(alpha: .72);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        borderRadius: AppRadius.full,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            DecoratedBox(
              decoration: BoxDecoration(
                color: foreground,
                shape: BoxShape.circle,
              ),
              child: const SizedBox.square(dimension: 7),
            ),
            const SizedBox(width: 7),
            Text(
              !online
                  ? '离线'
                  : shutdown
                  ? '已关机'
                  : '在线',
              style: TextStyle(color: foreground, fontSize: 14, height: 1),
            ),
          ],
        ),
      ),
    );
  }
}

/// 列表拉取失败时的占位：保持可下拉（`RefreshIndicator` 需要一个可滚动的孩子），
/// 并给一个显式的「重试」。
class _DeviceListError extends StatelessWidget {
  const _DeviceListError({
    required this.message,
    required this.diagnostics,
    required this.onRetry,
  });

  final String message;
  final String diagnostics;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return ListView(
      key: const Key('device-list-error'),
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        120,
        AppSpacing.pageMargin,
        24,
      ),
      children: <Widget>[
        AppErrorView(title: '设备列表没读出来', message: message, onRetry: onRetry),
        if (DebugLogGate.enabled) ...<Widget>[
          const SizedBox(height: 20),
          _SessionDiagnosticsLine(text: diagnostics),
        ],
      ],
    );
  }
}

/// 手机没网、设备列表没读出来时的缺省页（2026-09-15 产品）。
///
/// 文案固定「当前网络不可用，请检查网络后重试」+「重试」。和全局「网络异常」弹窗并存：
/// 弹窗点「取消」之后，用户落在这一页上仍然知道发生了什么、还能再试。版式照
/// [_EmptyDeviceList]：保持可下拉，下拉和「重试」走同一个刷新。
class _DeviceListOffline extends StatelessWidget {
  const _DeviceListOffline({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return ListView(
      key: const Key('device-list-offline'),
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        180,
        AppSpacing.pageMargin,
        24,
      ),
      children: <Widget>[
        const Icon(
          Icons.wifi_off_rounded,
          size: 54,
          color: AppColors.brandPrimary,
        ),
        const SizedBox(height: 16),
        const Text(
          '当前网络不可用，请检查网络后重试',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: AppColors.textPrimary,
            fontSize: 16,
            height: 1.5,
          ),
        ),
        const SizedBox(height: 24),
        Center(
          child: SizedBox(
            width: 160,
            child: AppPrimaryButton(
              key: const Key('device-list-offline-retry'),
              label: '重试',
              onPressed: onRetry,
            ),
          ),
        ),
      ],
    );
  }
}

/// 现场信息：涂鸦账号、这次查的家庭、读到几台。
///
/// 设备清单是按家庭查的，「一台都没有」最常见的原因是查的家庭和配网时用的不是
/// 同一个——这两项不摆在页面上就只能靠联调页翻。可长按复制，方便直接发出来。
class _SessionDiagnosticsLine extends StatelessWidget {
  const _SessionDiagnosticsLine({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return SelectableText(
      text,
      key: const Key('device-list-diagnostics'),
      textAlign: TextAlign.center,
      style: const TextStyle(color: AppColors.textTertiary, fontSize: 12),
    );
  }
}

class _EmptyDeviceList extends StatelessWidget {
  const _EmptyDeviceList({required this.diagnostics});

  final String diagnostics;

  @override
  Widget build(BuildContext context) {
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        180,
        AppSpacing.pageMargin,
        24,
      ),
      children: <Widget>[
        Image.asset(
          AppAssets.devicePlanterIcon,
          key: const Key('empty-device-list-illustration'),
          width: 54,
          height: 54,
          fit: BoxFit.contain,
          filterQuality: FilterQuality.high,
          excludeFromSemantics: true,
        ),
        const SizedBox(height: 16),
        const Text(
          '暂无设备',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: AppColors.textPrimary,
            fontSize: 22,
            fontWeight: FontWeight.w500,
          ),
        ),
        if (DebugLogGate.enabled) ...<Widget>[
          const SizedBox(height: 20),
          _SessionDiagnosticsLine(text: diagnostics),
        ],
      ],
    );
  }
}
