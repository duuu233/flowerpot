import '../../../tuya/tuya_models.dart';

/// 「震动设置」入口的开关。
///
/// 2026-12-30 产品要求先隐藏。这一行是震动设置页唯一的入口，关掉后用户进不去整个
/// 模块；页面、路由和 DP 122 / 123 / 124 的读写都留着，翻成 true 就恢复。
const bool vibrationSettingsEntryEnabled = false;

enum DeviceSettingsMenuKind {
  plant,
  plantDetection,
  display,
  led,
  hearing,
  touch,
  vibration,
  behavior,
  memorial,
  battery,
  messages,
  other,
}

class DeviceSettingsMenuItem {
  const DeviceSettingsMenuItem({
    required this.kind,
    required this.label,
    this.value,
    this.badge = false,
  });

  final DeviceSettingsMenuKind kind;
  final String label;
  final String? value;

  /// 行尾的小红点。「其他设置」在有待装固件时点亮，用户不必先点进去才知道。
  final bool badge;
}

class DeviceSettingsPageModel {
  const DeviceSettingsPageModel({
    required this.deviceId,
    required this.deviceName,
    required this.plantName,
    required this.companionDays,
    required this.menuItems,
  });

  /// [firmwareUpdate] 来自 `FlowerpotState.hasFirmwareUpdate`：涂鸦说有新固件
  /// 可装。固件本身藏在「其他设置」里，所以这里只把红点带到那一行。
  ///
  /// [displayName] 是页面显示名（`FlowerpotState.deviceDisplayName`，与设备列表、
  /// 首页、设备信息页同一规则）。不能直接用涂鸦设备名：激活时自动取名可能带序号
  /// （如「花盆test4」），iOS 个别整台设备推送里还可能为空。没传时才退回涂鸦设备名（测试 / 预览）。
  factory DeviceSettingsPageModel.fromDevice(
    SmartPlanterDevice device, {
    bool firmwareUpdate = false,
    String? displayName,
  }) {
    final settings = device.settings;
    return DeviceSettingsPageModel(
      deviceId: device.id,
      deviceName: displayName ?? device.name,
      plantName: device.plant.name,
      companionDays: device.companionDays,
      menuItems: <DeviceSettingsMenuItem>[
        DeviceSettingsMenuItem(
          kind: DeviceSettingsMenuKind.plant,
          label: '选择植物',
          value: device.plant.name,
        ),
        DeviceSettingsMenuItem(
          kind: DeviceSettingsMenuKind.plantDetection,
          label: '自动检测植物',
          // 和 LED 设置同款：这一行只显示状态，开关放在自己的页面里。
          value: settings.plantDetection ? '已开启' : '已关闭',
        ),
        DeviceSettingsMenuItem(
          kind: DeviceSettingsMenuKind.display,
          label: '显示',
          value: settings.autoBrightness
              ? '自动'
              : '手动 ${settings.manualBrightness}%',
        ),
        DeviceSettingsMenuItem(
          kind: DeviceSettingsMenuKind.led,
          label: 'LED设置',
          // DP 166 `led_switch`，和「显示」（117）是两个独立开关，见 LedSettingsPageModel。
          value: settings.ledEnabled ? '已开启' : '已关闭',
        ),
        DeviceSettingsMenuItem(
          kind: DeviceSettingsMenuKind.hearing,
          label: '听觉感知',
          value: settings.soundInteraction ? '已开启' : '已关闭',
        ),
        DeviceSettingsMenuItem(
          kind: DeviceSettingsMenuKind.touch,
          label: '触觉感知',
          value: settings.touchInteraction ? '已启用' : '已禁用',
        ),
        if (vibrationSettingsEntryEnabled)
          DeviceSettingsMenuItem(
            kind: DeviceSettingsMenuKind.vibration,
            label: '震动设置',
            value: settings.vibration ? '已启用' : '已禁用',
          ),
        // The design leaves these rows with a chevron and no value.
        const DeviceSettingsMenuItem(
          kind: DeviceSettingsMenuKind.behavior,
          label: '行为',
        ),
        const DeviceSettingsMenuItem(
          kind: DeviceSettingsMenuKind.memorial,
          label: '纪念日',
        ),
        // 2026-09-15 产品：电池状态从首页快捷列表挪到这里。
        DeviceSettingsMenuItem(
          kind: DeviceSettingsMenuKind.battery,
          label: '电池状态',
          value: '${device.battery}%',
        ),
        // 帮助中心 2026-09-08 从「我的」搬到这里，2026-09-14 又按产品要求挪到首页快捷列表，
        // 这里不再保留。
        // 2026-09-28 产品：花盆照割草机加消息通知（列表与割草机共用 `DeviceMessagesView`）。
        const DeviceSettingsMenuItem(
          kind: DeviceSettingsMenuKind.messages,
          label: '消息通知',
        ),
        DeviceSettingsMenuItem(
          kind: DeviceSettingsMenuKind.other,
          label: '其他设置',
          badge: firmwareUpdate,
        ),
      ],
    );
  }

  final String deviceId;
  final String deviceName;
  final String plantName;
  final int companionDays;
  final List<DeviceSettingsMenuItem> menuItems;
}
