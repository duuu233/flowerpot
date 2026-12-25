import 'dart:async';
import 'dart:convert';
import 'dart:math' show Random, max;
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'core/backend/backend.dart';
import 'core/config/debug_log_gate.dart';
import 'core/logging/ota_debug_log.dart';
import 'core/cache/image_cache_cleanup.dart';
import 'core/network/api_exception.dart';
import 'core/network/network_status.dart';
import 'features/auth/domain/auth_validator.dart';
import 'features/devices/pairing_gate.dart';
import 'features/mower/mower_dp.dart';
import 'features/mower/mower_machine_log.dart';
import 'shared/l10n/app_language.dart';
import 'tuya/tuya_config.dart';
import 'tuya/tuya_gallery_codec.dart';
import 'tuya/tuya_history_codec.dart';
import 'tuya/tuya_memorial_codec.dart';
import 'tuya/tuya_models.dart';
import 'tuya/ota_progress_layer.dart';
import 'tuya/ota_timing_trace.dart';
import 'tuya/tuya_repository.dart';

class FlowerpotState extends ChangeNotifier {
  FlowerpotState({
    required TuyaRepository repository,
    AppBackendRepository? backendRepository,
    DateTime Function()? otaClock,
  }) : _otaNow = otaClock ?? DateTime.now,
       _repository = repository,
       _backend = backendRepository ?? const DisabledAppBackendRepository();

  final DateTime Function() _otaNow;
  final TuyaRepository _repository;
  final AppBackendRepository _backend;
  bool _initialized = false;
  bool _busy = false;
  bool _sdkReady = false;
  bool _notificationsEnabled = true;
  int _sessionEpoch = 0;
  String _languageCode = 'zh';
  AppUser? _user;
  WifiScan? _wifiScan;

  /// 每台设备最近一次的固件升级进度，界面据此显示进度条。
  final Map<String, OtaProgress> _otaProgress = <String, OtaProgress>{};
  final Map<String, OtaTimingTrace> _otaTiming = <String, OtaTimingTrace>{};
  int _otaAttempt = 0;

  /// 每台设备最后一次收到升级事件的时刻，用来判断升级是不是断在半路。见
  /// [otaStalled]。
  final Map<String, DateTime> _otaUpdatedAt = <String, DateTime>{};

  /// 已有升级进度后的SDK失败不是固件最终结果；重复事件不重置核验起点。
  final Map<String, DateTime> _otaVerificationStartedAt = <String, DateTime>{};

  /// 已发起升级但尚未收到 success 的目标版本号（涂鸦检测升级返回的新版本），收到后才写回
  /// 设备；版本号 DP 兜底也拿它比（`_confirmOtaByReportedVersion`）。
  final Map<String, String> _pendingOtaVersion = <String, String>{};

  /// 仅保留本次升级开始后真正上报的版本。安装阶段到达后重验，不读取旧快照。
  final Map<String, String> _reportedOtaVersion = <String, String>{};

  /// 本次升级发起前设备已有的版本（设备字段 + SDK 当前模型的版本DP/verSw，已去 V）。
  ///
  /// 只用来排除「另一个组件的版本号恰好等于目标」这种巧合：发起前就是这个值的来源，
  /// 之后读到同样的值不能证明这次升级装上了。
  final Map<String, Set<String>> _otaBaseline = <String, Set<String>>{};

  /// 发起前那次 SDK 版本现读是否成功；失败时不拿 SDK 现读的版本判成功，只认本次
  /// 实时上报和 SDK 成功回调。
  final Map<String, Future<bool>> _otaBaselineRead = <String, Future<bool>>{};

  /// 正在现读 SDK 版本核验结果的设备，防止同一台设备并发读取；读的过程中又有新事件
  /// 的记进 [_otaProbeAgain]，读完再读一次。
  final Set<String> _otaProbing = <String>{};
  final Set<String> _otaProbeAgain = <String>{};

  /// 「正在确认升级结果」满 [otaVerificationTimeout] 收尾（升级超时 / 版本未变的失败）后
  /// 仍记着的本次目标版本与收尾时刻。设备晚些时候真装好了（版本 DP、SDK 当前版本、
  /// SDK 成功回调），[otaResumeWindow] 内仍转「升级完成」：更新版本号、熄红点，不另外弹窗。
  final Map<String, String> _otaLateTarget = <String, String>{};
  final Map<String, DateTime> _otaConcludedAt = <String, DateTime>{};

  /// 正在做到点前最后一次现读的设备，防并发。
  final Set<String> _otaConcluding = <String>{};

  /// 刚到点收尾、还没交给页面提示的设备，见 [takeOtaConclusionNotices]。
  final Set<String> _otaConclusionNotices = <String>{};

  /// SDK 失败/超时（不是明确拒绝）收尾的时刻。断网、息屏期间涂鸦先放弃了，设备其实
  /// 还在升级：[otaResumeWindow] 内回前台 / 网络恢复时重新问 SDK，还在升级就接回。
  final Map<String, DateTime> _otaInterruptedAt = <String, DateTime>{};

  /// 上一次为接回升级去问 SDK 的时刻（前台轮询里按 [otaResumeCheckInterval] 节流）。
  final Map<String, DateTime> _otaResumeCheckedAt = <String, DateTime>{};

  /// 正在问 SDK、准备接回升级的设备，防并发。
  final Set<String> _otaResuming = <String>{};

  /// 云端说这台设备可以装、但还没装上的固件。
  ///
  /// 值由涂鸦 SDK 给出（App 不和设备直接说话），已经和当前版本比过，所以
  /// 「有值」就等于「有新版本」——小红点看的就是这个。里面同时带着 SDK 报的
  /// 「该组件当前版本」，弹窗上两行版本号因此来自同一条 OTA 记录。
  final Map<String, FirmwareUpdate> _availableFirmware =
      <String, FirmwareUpdate>{};

  /// 正在走升级入口（问云端 / 发起升级）的设备。花盆「固件版本更新」和割草机「设备升级」
  /// 两行的转圈、以及入口的防连点都看它，见 `runFirmwareUpgrade`。
  final Set<String> _firmwareChecking = <String>{};

  /// 同设备并发的静默检查共享请求，完成后不缓存。
  final Map<String, Future<FirmwareUpdate?>> _firmwareQueries = {};

  /// [probeWifi] 自己的重入保护，见那里的说明。
  bool _wifiScanning = false;

  /// When [TuyaRepository.prepareActivatorToken] last succeeded. The token itself never
  /// leaves the native layer; this only tells the Wi-Fi page whether the AP
  /// step is still covered.
  DateTime? _activatorTokenAt;
  String? _selectedDeviceId;
  List<SmartPlanterDevice> _devices = <SmartPlanterDevice>[];

  /// 最近一次读取设备列表失败的原因，成功一次就清空。
  ///
  /// 登录、恢复会话这些路径读不到列表时不打断流程（`ignoreErrors: true`），但
  /// 「账号下没有设备」和「设备列表没读出来」在界面上必须分得开：两者以前都画成
  /// 「暂无设备」，用户重新登录后设备读不出来，看起来就像设备全没了。
  String? _deviceLoadError;

  /// 最近一次读设备列表失败时，手机是不是没网（失败后用 [NetworkStatus.probe] 查的）。
  ///
  /// 没网读不到设备，和「账号下没设备」是两回事：前者不能把用户落到「添加设备」页，
  /// 要进设备列表的无网络缺省页（2026-09-15 产品）。读成功一次就清掉。
  bool _deviceLoadOffline = false;

  /// 最近一次 APP 后端会话失效的原因，重新登录成功后清空。
  String? _backendSessionError;

  /// 本次会话开始时从本地缓存钉给原生的家庭；没有钉过就是 null。
  ///
  /// 用它区分「这次用的是缓存的家庭」还是「原生按涂鸦列表现挑的」——前者读出
  /// 0 台设备时要作废缓存重来一次，后者就是账号下真的没设备。
  String? _pinnedHome;

  /// 最近一次读取设备列表时所用的家庭 id（原生侧 `currentHomeId`）。
  ///
  /// 设备清单是按家庭查的，0 台设备最常见的原因不是没配上，而是这次查的家庭和
  /// 配网时用的不是同一个；这个值在真实页面上要看得见，不能只躺在联调页里。
  String? _lastHomeId;

  /// Server-side device rows keyed by the Tuya device id. Plant and image APIs
  /// require `userProductId`, so this mapping is resolved once and reused.
  final Map<String, BackendUserProduct> _backendDevices =
      <String, BackendUserProduct>{};
  final Map<String, List<AnimationAsset>> _backendAnimations =
      <String, List<AnimationAsset>>{};
  final Map<String, PlantProfile> _knownPlantsByIdentifier =
      <String, PlantProfile>{};

  /// Live device reports. See [_applyDeviceUpdate].
  StreamSubscription<DeviceUpdate>? _deviceUpdates;
  final Map<String, Map<int, int>> _dpReportRevisions = {};
  StreamSubscription<OtaProgress>? _otaUpdates;

  /// Devices whose plant has been picked in this session.
  ///
  /// [SmartPlanterDevice.plant] is non-nullable, so the "no plant yet" screen
  /// cannot be derived from the device itself; a freshly bound planter stays
  /// unplanted until the user confirms a choice in the plant picker.
  final Set<String> _plantedDevices = <String>{};

  /// Plant and control changes the backend cannot persist yet: the mock keeps
  /// its own copies and `publishDps` is a no-op, so a refresh would otherwise
  /// undo the plant the user just picked and every toggle they flipped.
  final Map<String, PlantProfile> _plantOverrides = <String, PlantProfile>{};
  final Map<String, DeviceControlSettings> _settingsOverrides =
      <String, DeviceControlSettings>{};

  /// Custom memorial days per device id, persisted with the session. With the
  /// APP backend this mirrors the backend list (the backend is the source of
  /// truth and the only place the titles live); without it, it is the only
  /// record of which ids exist.
  ///
  /// DP 154 是可下发可上报（rw）：设备按 id upsert，重新联网后会把自己存着的条目再报上来
  /// （2026-11-27 测试确认）。那些报文记在 [_reportedMemorials]，用来补回列表里缺的条目，
  /// 见 [_syncReportedMemorials]。
  final Map<String, List<MemorialEntry>> _memorials =
      <String, List<MemorialEntry>>{};

  /// 本次会话里设备经 DP154 报上来的自定义纪念日：设备 id → (条目 id → 帧内容)。
  /// 删除帧会把对应 id 拿掉；只在内存里，不存盘。
  final Map<String, Map<int, MemorialEntry>> _reportedMemorials =
      <String, Map<int, MemorialEntry>>{};

  /// 每台设备的补齐任务串成一条链，避免两条报文同时去后端查、把同一条加两次。
  final Map<String, Future<void>> _memorialSyncs = <String, Future<void>>{};

  /// 正在保存的条目 id：保存时设备会回显同一帧，这期间不当成「列表里缺的」去补。
  final Set<int> _memorialsSaving = <int>{};

  /// 本次会话里用户删掉的条目 id：设备的旧报文晚到时不能把它补回来。
  final Set<int> _memorialsDeleted = <int>{};

  /// 发出重新配网（DP150）时的那台设备。配网成功后拿新设备比对：涂鸦设备 id 变了、
  /// uuid / mac 没变，就是同一台设备换了 id，纪念日要跟着搬过去（[_notePairedDevice]）。
  ({String id, String mac, String productId})? _rePairingFrom;

  final List<AnimationAsset> _animations = <AnimationAsset>[];

  bool get initialized => _initialized;
  bool get busy => _busy;
  bool get sdkReady => _sdkReady;
  bool get authenticated => _user != null;
  bool get notificationsEnabled => _notificationsEnabled;

  bool get usingAppBackend => _backend.enabled;
  String get languageCode => _languageCode;

  /// 界面语言。文案目录 `AppL10n` 和 `MaterialApp` 都读这一个来源，
  /// 认不出的历史取值按简体中文处理，见 [AppLanguage.fromCode]。
  AppLanguage get language => AppLanguage.fromCode(_languageCode);
  AppUser? get user => _user;

  /// Last nearby-network scan, populated by [probeWifi]. Read by the pairing
  /// flow as well as the SDK console.
  WifiScan? get wifiScan => _wifiScan;

  /// 配网走到第几步了。配网页据此画「1.连接设备 / 2.发送Wi-Fi信息 / 3.连接云端」
  /// 那张进度卡；不在配网时是 [PairingStage.idle]。
  PairingStage get pairingStage => _pairingStage;
  PairingStage _pairingStage = PairingStage.idle;

  void _setPairingStage(PairingStage stage) {
    if (_pairingStage == stage) return;
    _pairingStage = stage;
    notifyListeners();
  }

  /// Tuya signs a provisioning token for 10 minutes and the bridge caches it
  /// for 8. The UI expires it earlier so switching to the device hotspot does
  /// not eat the whole margin.
  static const Duration activatorTokenLifetime = Duration(minutes: 7);

  /// Whether a provisioning token fetched by [TuyaRepository.prepareActivatorToken] should
  /// still be valid. AP pairing needs one before the phone leaves the router.
  bool get activatorTokenReady {
    final fetchedAt = _activatorTokenAt;
    return fetchedAt != null &&
        DateTime.now().difference(fetchedAt) < activatorTokenLifetime;
  }

  /// 在线字段原样来自涂鸦 SDK，不叠加本地可达性判断。
  List<SmartPlanterDevice> get devices => List.unmodifiable(_devices);

  String? get deviceLoadError => _deviceLoadError;

  /// 见 [_deviceLoadOffline]。
  bool get deviceLoadOffline => _deviceLoadOffline;

  String? get lastHomeId => _lastHomeId;

  /// 一行现场信息：涂鸦账号、这次查的家庭、读到几台、失败原因。
  ///
  /// 设备列表读不出来时直接画在页面上——比让用户去联调页翻要快，而且这几项正好
  /// 是判断「家庭选错了」还是「登进了别的账号」所需要的全部输入。
  String get sessionDiagnostics => <String>[
    'uid ${_user?.id ?? '-'}',
    '家庭 ${_lastHomeId ?? '-'}',
    '设备 ${_devices.length} 台',
    ?_deviceLoadError,
    if (_backendSessionError != null) '后端会话：$_backendSessionError',
  ].join(' · ');
  List<AnimationAsset> get animations => animationsFor(_selectedDeviceId);

  List<AnimationAsset> animationsFor(String? deviceId) {
    final items = _backend.enabled
        ? deviceId == null
              ? const <AnimationAsset>[]
              : _backendAnimations[deviceId] ?? const <AnimationAsset>[]
        : _animations;
    return List.unmodifiable(items);
  }

  SmartPlanterDevice? get selectedDevice {
    if (_devices.isEmpty) return null;
    return _devices.firstWhere(
      (device) => device.id == _selectedDeviceId,
      orElse: () => _devices.first,
    );
  }

  /// 设备有没有植物，以 DP 116 `plant_variety` 为准。
  ///
  /// 只看 [_plantedDevices] 会漏判：那个集合要等 116 的标识符能在植物目录里解析
  /// 成 [PlantProfile] 才会加进去，冷启动后目录还没拉的设备明明有植物也会被当成
  /// 空的，然后被详情页入口直接送去添加植物。
  bool hasPlant(String? deviceId) {
    if (deviceId == null) return false;
    final device = deviceById(deviceId);
    // DP 116 报 -1 就是明确「盆里没有植物」，比缓存权威：拔掉植物之后
    // `_plantedDevices` 里还留着上一株，不先判这条会一直显示有植物。
    if (device != null && PlantVariety.isMissing(device.plantVariety)) {
      return false;
    }
    if (_plantedDevices.contains(deviceId)) return true;
    return PlantVariety.hasPlant(device?.plantVariety);
  }

  /// DP 162 `plant_confirm`：设备要不要 App 弹引导窗，取值见 [PlantConfirmState]。
  PlantConfirmState plantConfirmState(String? deviceId) {
    if (deviceId == null) return PlantConfirmState.hidden;
    return deviceById(deviceId)?.plantConfirm ?? PlantConfirmState.hidden;
  }

  /// 设备正在等 App 弹「发现新植物」引导窗（DP 162 == 1）。
  bool plantGuidePending(String? deviceId) =>
      plantConfirmState(deviceId) == PlantConfirmState.prompt;

  /// **设备报了多少次「162 = true」**，每收到一条就 +1。
  ///
  /// 详情页靠它决定要不要再弹一次引导窗（2026-09-12 产品：「点了确认以后，再次
  /// 接收到 DP162 true 的时候，页面只要没有弹框了，就需要再次弹框，而不是只弹框
  /// 一次」）。
  ///
  /// ⚠️ **为什么不直接看 [plantGuidePending]**：162 在用户处置之前一直是 true，
  /// 而页面每次 `notifyListeners` 都会重建——按状态触发的话，点任何一个下发按钮都
  /// 会重新冒出这个弹窗（2026-09-12 修过的那个回归）。按「收到上报」触发就两头都
  /// 顾上了：重建不会误触发，设备再报一次就会再弹。
  int plantGuideSignal(String? deviceId) =>
      deviceId == null ? 0 : (_plantGuideSignals[deviceId] ?? 0);

  final Map<String, int> _plantGuideSignals = <String, int>{};

  /// 设备当前上报的植物 id（DP 116）。老固件报字符串标识符时返回 null。
  int? reportedPlantId(String? deviceId) {
    if (deviceId == null) return null;
    return PlantVariety.parse(deviceById(deviceId)?.plantVariety);
  }

  /// 设备当前上报的那一株在目录里的名字，解析不出来时返回 null。
  ///
  /// 引导窗的「已检测到 xxx 植物」用它；名字来自 APP 后端的植物目录，DP 116 只
  /// 给 id。
  String? reportedPlantName(String? deviceId) {
    if (deviceId == null) return null;
    final identifier = deviceById(deviceId)?.plantVariety.trim() ?? '';
    if (identifier.isEmpty || PlantVariety.isMissing(identifier)) return null;
    return _plantForIdentifier(identifier)?.name;
  }

  /// 设备明确报了「盆里没有植物」（DP 116 == -1）。
  ///
  /// 与 [hasPlant] 不是简单取反：老固件报字符串标识符时两者都按「有植物」算，
  /// 只有真的收到 -1 才是没有。
  bool plantMissing(String? deviceId) {
    if (deviceId == null) return false;
    final device = deviceById(deviceId);
    if (device == null) return false;
    return PlantVariety.isMissing(device.plantVariety);
  }

  /// 自动检测植物开关（`plant_detect_switch`）。关掉之后设备不再比对盆里的植物，
  /// App 也就不再弹植物确认——包括关之前设备已经报上来、还没处置的那次异常。
  bool plantDetectionEnabled(String? deviceId) {
    if (deviceId == null) return true;
    return deviceById(deviceId)?.settings.plantDetection ?? true;
  }

  SmartPlanterDevice? deviceById(String id) {
    for (final device in _devices) {
      if (device.id == id) return device;
    }
    return null;
  }

  /// 这台设备某个 DP 累计收到的上报次数（设备报了就算一次，值没变也算，见 [_applyDeviceUpdate]）。
  /// 显示页拿它核对「本次下发的亮度，设备是不是都报回来了」：下发成功后状态层会先把下发值写进快照，
  /// 只看快照值分不清是设备真报了还是本地乐观值。
  int dpReportRevision(String id, int dp) => _dpReportRevisions[id]?[dp] ?? 0;

  Future<void> initialize() async {
    if (_initialized) return;
    try {
      final preferences = await SharedPreferences.getInstance();
      // 2026-11-13 产品要求：语种设置入口隐藏，App 界面固定简体中文；
      // 以前切成 English 的本机偏好不再生效（偏好值保留，恢复入口时改回读取即可）。
      _languageCode = 'zh';
      _notificationsEnabled =
          preferences.getBool('notificationsEnabled') ?? true;
      _restoreMemorials(preferences.getString(_memorialsKey));
    } catch (_) {
      // Local preference failures do not block SDK/session initialization.
    }
    try {
      await _backend.initialize(languageCode: _languageCode);
    } catch (_) {
      // A REST outage must not prevent the Tuya SDK from restoring its session.
    }
    try {
      _sdkReady = await _repository.initialize();
    } catch (_) {
      _sdkReady = false;
    }
    _listenForDeviceUpdates();
    try {
      _user = await _repository.restoreSession();
      if (_user != null) {
        await _startSession();
      }
    } catch (_) {
      _user = null;
    } finally {
      _initialized = true;
      notifyListeners();
    }
  }

  Future<ActionResult> sendCode({
    required String account,
    required LoginRegion region,
    required int type,
  }) => _guard(() async {
    final normalizedAccount = _normalizeAccount(account, region);
    if (region == LoginRegion.domestic && _backend.enabled) {
      // The APP backend uses 0 for login/register and 1 for password reset;
      // the UI's legacy Tuya values (1/2/3) are normalized here.
      await _backend.sendSms(
        mobile: normalizedAccount,
        sendType: type == 3 ? 1 : 0,
      );
      return const ActionResult(true, '验证码已发送');
    }
    await _repository.sendVerificationCode(
      account: normalizedAccount,
      countryCode: region == LoginRegion.domestic ? '86' : '1',
      type: type,
    );
    return const ActionResult(true, '验证码已发送');
  });

  Future<ActionResult> login({
    required String account,
    required String credential,
    required LoginRegion region,
    required bool verificationCode,
  }) => _guard(() async {
    final normalizedAccount = _normalizeAccount(account, region);
    final normalizedCredential = AuthValidator.credential(
      credential,
      verificationCode: verificationCode,
    );
    // 登录注册一体：验证码登录遇到没注册过的手机号时，后端仓库会用同一条验证码
    // 补一次注册，这里只负责把「新建了账号」这件事说给用户听。
    var created = false;
    if (region == LoginRegion.domestic && _backend.enabled) {
      final backendAccount = verificationCode
          ? await _backend.loginWithCode(
              mobile: normalizedAccount,
              code: normalizedCredential,
            )
          : await _backend.loginWithPassword(
              mobile: normalizedAccount,
              password: normalizedCredential,
            );
      created = backendAccount.registered;
      _user = await _loginTuyaAccount(backendAccount);
      _backendSessionError = null;
      await _rememberBackendUserId(backendAccount.userId);
      await _applyBackendHome(backendAccount.tuyaHomeId);
    } else {
      _user = await _repository.login(
        account: normalizedAccount,
        credential: normalizedCredential,
        region: region,
        verificationCode: verificationCode,
      );
    }
    await _startSession();
    return ActionResult(true, created ? '已为你创建账号并登录' : '登录成功');
  });

  Future<ActionResult> register({
    required String account,
    required String password,
    required String code,
    required LoginRegion region,
  }) => _guard(() async {
    final normalizedAccount = _normalizeAccount(account, region);
    final normalizedPassword = AuthValidator.password(password);
    final normalizedCode = AuthValidator.code(code);
    if (region == LoginRegion.domestic && _backend.enabled) {
      final backendAccount = await _backend.registerMobile(
        mobile: normalizedAccount,
        code: normalizedCode,
        password: normalizedPassword,
      );
      _user = await _loginTuyaAccount(backendAccount);
      _backendSessionError = null;
      await _rememberBackendUserId(backendAccount.userId);
      await _applyBackendHome(backendAccount.tuyaHomeId);
    } else {
      _user = await _repository.register(
        account: normalizedAccount,
        password: normalizedPassword,
        code: normalizedCode,
        region: region,
      );
    }
    await _startSession();
    return const ActionResult(true, '账号创建成功');
  });

  Future<ActionResult> resetPassword({
    required String account,
    required String newPassword,
    required String code,
    required LoginRegion region,
  }) => _guard(() async {
    final normalizedAccount = _normalizeAccount(account, region);
    final normalizedCode = AuthValidator.code(code);
    final normalizedPassword = AuthValidator.password(
      newPassword,
      minimumLength: 6,
    );
    // 国内账号的登录密码归 APP 后端管——涂鸦那边用的是后端下发的 tuYaPwd，
    // 用户根本没见过——所以重置要打后端。海外仍然是涂鸦自己的邮箱账号体系。
    if (region == LoginRegion.domestic && _backend.enabled) {
      await _backend.resetPassword(
        mobile: normalizedAccount,
        verifyCode: normalizedCode,
        password: normalizedPassword,
      );
    } else {
      await _repository.resetPassword(
        account: normalizedAccount,
        newPassword: normalizedPassword,
        code: normalizedCode,
        region: region,
      );
    }
    return const ActionResult(true, '密码已更新，请使用新密码登录');
  });

  Future<void> refreshDevices() async {
    await _refreshDevicesForSession(ignoreErrors: false);
  }

  /// Nearby access points: AP 配网要能看见设备热点，而设备本身只连 2.4 GHz。
  ///
  /// Used by the pairing flow — the search step looks for planter hotspots and
  /// the Wi-Fi step lists real 2.4 GHz routers. Does
  /// not touch the Tuya SDK, so it answers even before initialization.
  ///
  /// 不参与 [_guard] 的全局单操作锁：这是个只读调用，和别的操作没有真实冲突，
  /// 而 Android 上一次扫描要好几秒。占着锁的话，这期间用户发起的任何操作——
  /// 换页后再扫一次、配网页取令牌——都会被挡成「请等待当前操作完成」，在选择
  /// 设备页上还会被当成扫描失败的原因显示出来。这里只防它自己重入。
  ///
  /// [refresh] = false 时**只读系统的扫描缓存、不主动发起扫描**：那条路不受
  /// Android 的扫描配额限制（前台每 2 分钟 4 次 `startScan`），也不必等广播，
  /// 所以搜索页可以 1 秒读一次；真扫按配额均匀排到 32 秒一次。系统自己（连接管理、
  /// 其它应用、设置页）也在扫，缓存会被它们刷新——这正是「读缓存」能提速的原因。
  Future<ActionResult> probeWifi({bool refresh = true}) async {
    if (_wifiScanning) {
      return const ActionResult(false, '正在扫描附近网络，请稍候', code: 'wifi_scanning');
    }
    _wifiScanning = true;
    try {
      return await _run(() => _probeWifi(refresh: refresh));
    } finally {
      _wifiScanning = false;
      notifyListeners();
    }
  }

  Future<ActionResult> _probeWifi({required bool refresh}) async {
    final scan = await _repository.scanWifi(refresh: refresh);
    _wifiScan = scan;
    final current = scan.current;
    final band = switch (scan.currentIs24g) {
      true => '2.4G',
      false => '5G，设备只能连 2.4G',
      null => '频段未知',
    };
    final hotspots = scan.networks
        .where((n) => n.looksLikeDeviceHotspot)
        .length;
    return ActionResult(
      true,
      '扫描到 ${scan.networks.length} 个网络'
      '${current == null ? '' : '，当前 $current（$band）'}'
      '${hotspots == 0 ? '' : '，其中 $hotspots 个疑似设备热点'}',
    );
  }

  // ════════════════ BLE 发现（双模设备的优化路径） ════════════════
  //
  // **和 Wi-Fi 扫描并行，不替换它。** 两条通道各有各的前提：
  //
  // | | 靠什么发现 | 快不快 | 前提 |
  // | --- | --- | --- | --- |
  // | Wi-Fi | 设备拉起的 AP 热点 | 慢（Android 每 2 分钟只给 4 次 `startScan`） | 设备进了 AP 模式 |
  // | BLE | 设备的 BLE 广播 | 快（不受那条配额约束，通常一两秒） | 设备是双模、手机蓝牙开着 |
  //
  // BLE 扫到之后还有第二步好处：[BleDevice.supportWifiList] 为 true（固件
  // TuyaOS ≥ 3.6.1）时，可以直接问设备要**它自己扫到的** Wi-Fi 列表
  // （[loadDeviceWifiList]），连手机的 Wi-Fi 扫描都省了——「搜索不及时」的根就此绕开。
  //
  // ⚠️ **配网本身没有改**：仍然是 AP 那一条唯一路径（[pairViaHotspot]）。BLE 这条
  // 目前只管「发现设备」和「拿 Wi-Fi 列表」。真机验完才谈要不要再往前走。

  BleAvailability _bleAvailability = BleAvailability.unknown;

  /// 本轮扫到、**此刻还扫得到**的设备，按 uuid 存最后一次上报（信号强度一直在变）。
  /// 超过 [bleGoneAfter] 没再上报的由 [_dropGoneBleDevices] 拿掉。
  final Map<String, BleDevice> _bleDevices = <String, BleDevice>{};

  StreamSubscription<BleDevice>? _bleSub;

  /// 原生「扫描结束」的订阅（到时 / SDK 自己停）。见 [startBleDiscovery] 里那段说明。
  StreamSubscription<String>? _bleStopSub;
  bool _bleScanning = false;

  /// 当前这一轮扫描是谁开的（搜索页传自己的 State 进来）。
  ///
  /// 搜索页可能**叠两层**：失败页「返回搜索设备」是 `pushReplacementNamed`，新的一页压在
  /// 老的那页上面。从新页退回来时老页会重开一轮，而新页的 `dispose` 要等退场动画走完才跑
  /// ——它那一句停扫要是不认主人，就会把老页刚开起来的这一轮掐掉。
  Object? _bleOwner;

  /// 云端查回来的产品信息，按 uuid 存。**只在本轮里留着**：同一轮里查过的（含查空的）
  /// 不再往返，每轮开扫时整张清掉（2026-09-21 产品：「不要缓存」）。
  final Map<String, BleProductInfo> _bleProductInfo =
      <String, BleProductInfo>{};

  /// 正在查的 uuid，防止同一台并发查两次。
  final Set<String> _productInfoInFlight = <String>{};

  /// 第几轮 BLE 扫描。每轮开扫加一；上一轮发出、这一轮才回来的名字查询据此丢掉。
  int _bleRound = 0;

  /// **一台设备多久没再被扫到，就从列表里拿掉**（轮内过期，2026-09-21）。
  ///
  /// 列表要跟着「此刻真的还扫得到」走：设备在一轮扫描中途关机，原来会一直列到这轮结束
  /// （最长 3 分钟）。扫描开着 `setRepeatFilter(false)`，在广播的设备会被反复上报，
  /// 所以一段时间没有新上报 = 它已经不在了。10 秒给广播间隔、系统扫描窗口留足余量，
  /// 开着的设备不会被误拿掉又冒回来。
  ///
  /// ⚠️ **只对上报过至少两次的设备生效**（[_bleReportCount]）：SDK 是否真的重复上报
  /// 还没有真机证据。万一它只报一次，这条规则不会把开着的设备拿掉，只是退回到
  /// 「列到这轮结束」。
  static const Duration bleGoneAfter = Duration(seconds: 10);

  /// 检查过期的节奏。过期按这个节奏数拍子，不读墙上时钟——测试里的假时钟也能跟上。
  static const Duration _bleSweepGap = Duration(seconds: 1);
  Timer? _bleSweepTimer;
  int _bleSweepTick = 0;

  /// 每台设备最后一次被上报时的拍子（[_bleSweepTick]）。
  final Map<String, int> _bleLastSeenTick = <String, int>{};

  /// 每台设备本轮被上报了几次。
  final Map<String, int> _bleReportCount = <String, int>{};

  /// SDK 的 `onResult` 本轮被回调了多少次（取上报序号的最大值）。
  ///
  /// **判断"SDK 到底有没有在回报"**：列表为空而这个数在涨，说明扫描是活的、只是没留住；
  /// 两者都是 0 才是真的一次回调都没有。
  int _bleCallbackCount = 0;
  int get bleCallbackCount => _bleCallbackCount;

  /// **一轮搜索里最多查几台**。
  ///
  /// 这是云端往返：不过滤扫描时附近可能有几十台设备，挨个查会把接口打满、也会拖慢页面。
  /// 按信号从强到弱查前 20 台——想找的那台就在手边，几乎必然在这 20 台里。
  static const int _productInfoBudget = 20;

  /// 云端产品名最多等多久。
  ///
  /// 搜索页在名字有定论之前**不画这一行**（见 [productInfoPending]），所以这里必须有
  /// 上限：SDK 的回调万一不回来（断网、云端卡住），不设上限就等于这台设备永远不出现，
  /// 页面上和「搜不到」一模一样。到点按查空处理，退回广播里的名字。
  static const Duration _productInfoTimeout = Duration(seconds: 5);

  /// 最近一次 [loadDeviceWifiList] 拿回来的、**设备自己扫到的** Wi-Fi 列表。
  List<DeviceWifiNetwork> _deviceWifiNetworks = <DeviceWifiNetwork>[];

  BleAvailability get bleAvailability => _bleAvailability;

  bool get bleScanning => _bleScanning;

  /// 扫到的设备，信号强的在前。
  ///
  /// 正常口径是**已经绑过的不列**（[BleDevice.bound]）：那些是别人家的、或这个账号
  /// 里已有的，点进去只会得到一个配网失败。
  ///
  /// ⚠️ 但 [PairingGate.showUnfilteredBleScan] 打开时**一个都不剔**：这一轮要回答的是
  /// 「设备到底在不在广播」，被过滤掉的恰恰可能就是答案——花盆若因为某种原因被报成
  /// 已绑定，剔掉之后页面上就是「什么都没扫到」，结论正好反了。列出来并在行上标注，
  /// 比藏起来有用。
  List<BleDevice> get bleDevices {
    final items = _bleDevices.values.where((item) {
      if (PairingGate.showUnfilteredBleScan) return true;
      // 正常动线：**只列本产品、且还没被绑定的**。附近别人的涂鸦设备、已经绑走的，
      // 列出来只会让用户点到一个必然失败的东西。
      return !item.bound && _isOurProduct(item);
    }).toList()..sort((a, b) => b.rssi.compareTo(a.rssi));
    // **按信号强弱只取前 [bleListLimit] 台**（2026-09-11 产品要求：列出来我看看有没有）。
    //
    // 不过滤 + 扫描类型全开之后，附近的涂鸦设备可能不止一台（邻居的、办公室里的）；
    // 全画出来页面长到没法看、也没法截图。按信号排序之后，**想找的那台几乎必然在最前面**
    // ——它就在手边。总数另由 [bleTotal] 报，页面上要说清「一共几台、列了几台」。
    // **本产品置顶**（pid == `TuyaConfig.productId`，2026-09-11 产品给的 pid
    // `yciq4kssu1fv8umn`）。不过滤扫描时附近可能有一堆别的涂鸦设备，花盆混在中间要人
    // 一行行找；把它顶上来，页面一眼就能回答「有没有」。同组内仍按信号排。
    items.sort((a, b) {
      final mine = _isOurProduct(b) ? 1 : 0;
      final theirs = _isOurProduct(a) ? 1 : 0;
      if (mine != theirs) return mine - theirs;
      return b.rssi.compareTo(a.rssi);
    });
    final capped = items.length <= bleListLimit
        ? items
        : items.sublist(0, bleListLimit);
    return List<BleDevice>.unmodifiable(capped);
  }

  /// 这台 BLE 设备**就是本 App 的产品**（花盆或割草机）。
  ///
  /// ⚠️ **两个 id 都要比**：BLE 扫描回来的 `ScanDeviceBean.getProductId()` 拿到的是
  /// **广播包里那个标识**（`TuyaConfig.broadcastId`），不是平台上的产品 ID。只比
  /// `productId` 会永远认不出来——2026-09-11 真机上扫到 -32dBm 的花盆却没被标成
  /// 「本产品」，就是这个原因。两者的区别见 [TuyaConfig.broadcastId]。
  ///
  /// 广播里的名字常常是空的、mac 每台都不同，所以这是唯一可靠的判据。
  ///
  /// 2026-09-21 割草机真机到位、后台也配好了产品 ID：认的范围扩到
  /// ① 花盆的平台产品 ID 与广播 ID（`TuyaConfig`）；② 割草机的产品 ID（[MowerDp.productId]）；
  /// ③ 后台基础信息接口 `getBasicData.deviceIdList` 里配的每一个产品 ID——后台以后再加产品，
  /// 搜索页不用改代码就能扫出来。③ 是异步拉的（[startBleDiscovery] 开扫时顺手拉一次），
  /// 没拉到时 ①② 照常生效。
  bool _isOurProduct(BleDevice device) {
    final id = device.productId.trim();
    if (id.isEmpty) return false;
    // ⚠️ 2026-09-14 起不再拉后台**产品清单**来补充：App 调的 `/Client/Product/getProductList`
    // 线上不存在（与乱写的路径同样 500），这一支从来没拿到过数据，按产品要求整条删掉。
    // 这里用的是基础信息里的 `deviceIdList`，是另一条（线上存在的）接口。
    return id == TuyaConfig.productId ||
        id == TuyaConfig.broadcastId ||
        id == MowerDp.productId ||
        _basicData.deviceIdList.contains(id);
  }

  /// 这台设备是不是**割草机**（按涂鸦设备的产品 ID 认，[MowerDp.productId]）。
  ///
  /// 设备列表、DP 上报都要靠它分流：割草机的 DP 号和花盆重叠（101–119 两边含义完全不同），
  /// 按花盆那一套解会得到一堆看着像数、其实全错的值，还会顺手去后端查「植物」。
  bool isMowerDevice(SmartPlanterDevice device) =>
      device.productId.trim() == MowerDp.productId;

  /// 拉一株植物的**完整**资料（`/Client/UserProduct/getUserProductPlantDetail`）。
  ///
  /// ⚠️ 详情页必须调它：列表接口 `getProductPlantList` 的返回体只有五个字段
  /// （id/名称/图片/涂鸦标识/分类），**学名、别名、简介、温湿度、养护建议都不在里面**
  /// （2026-09-12 按 swagger 核实）。产品口径「植物相关的信息都调这个接口拿」。
  ///
  /// 查询键二选一，**优先涂鸦标识**（[tuyaRemark]）：它是 DP 116 报上来的那个值，
  /// 后台也保证不重复；自增 id 只在拿不到标识符时兜底。
  ///
  /// 拉不到就返回 null，页面继续用列表那份——空着总比编一份假的强。
  Future<PlantProfile?> loadPlantDetail({
    int? productPlantId,
    String? tuyaRemark,
  }) async {
    try {
      final plant = await _backend.getProductPlantDetail(
        productPlantId: productPlantId,
        tuyaRemark: tuyaRemark,
      );
      // 详情里也带涂鸦标识，顺手并进目录：DP 116 按这次拉到的资料匹配。
      _rememberPlants(<PlantProfile>[plant]);
      return plant;
    } catch (_) {
      return null;
    }
  }

  /// 扫到的**本产品**台数。页面上单独报——这就是「到底有没有搜到花盆」的答案。
  int get bleOurProductCount => _bleDevices.values.where(_isOurProduct).length;

  /// 列表是否只保留本产品。排查态（[PairingGate.showUnfilteredBleScan]）下不过滤。
  bool get _filterToOurProduct => !PairingGate.showUnfilteredBleScan;

  /// 涂鸦 SDK 扫到的设备在页面上最多画几台。
  static const int bleListLimit = 50;

  /// 涂鸦 SDK 扫到的总台数（按 uuid 去重、过滤规则之后、**未截断**）。
  int get bleTotal => _bleDevices.values
      .where(
        (item) => PairingGate.showUnfilteredBleScan
            ? true
            : (!item.bound && _isOurProduct(item)),
      )
      .length;

  /// 这台 BLE 设备的云端产品信息；还没查到就是 null。
  BleProductInfo? productInfoFor(String uuid) => _bleProductInfo[uuid];

  /// 这台设备的云端产品名**还没有定论**。
  ///
  /// 搜索页用它决定**这一行画不画**：还没定论时整行先不出现，名字定下来才连名字带行
  /// 一起画出来（2026-09-14 产品口径：「等搜索到最后需要呈现的结果的字符，再在页面上
  /// 展示」）。09-12 那版是先画「正在识别设备…」占位，产品看到的仍然是字换了一次。
  ///
  /// 三种情况分清楚，少一种都会让一台设备迟迟不出现（查询本身另有
  /// [_productInfoTimeout] 兜底）：
  ///
  /// 1. **查过了**（含查空、查失败，[_bleProductInfo] 里有键）→ 有定论，false。
  /// 2. **正在查** → true。
  /// 3. **还没轮到** → 只有进了待查名单（信号最强的前 [_productInfoBudget] 台、
  ///    且 uuid 和 pid 都在）才算 true；名单外的设备压根不会被查，直接算有定论，
  ///    页面立刻退回广播里的名字。
  bool productInfoPending(String uuid) {
    if (uuid.isEmpty || _bleProductInfo.containsKey(uuid)) return false;
    if (_productInfoInFlight.contains(uuid)) return true;
    return bleDevices
        .take(_productInfoBudget)
        .any(
          (device) =>
              device.uuid == uuid &&
              device.uuid.isNotEmpty &&
              device.productId.isNotEmpty,
        );
  }

  /// 给**信号最强的前 [_productInfoBudget] 台**补齐云端产品信息。
  ///
  /// BLE 广播里常常没有名字，只有 mac + pid；拿 pid 去云端换回产品名之后，列表才真的
  /// 能"看出有没有"。每台只查一次（查空也算查过），失败也记一条空的——**否则每次
  /// 扫描回调都会重试，几十台设备就是几十次往返**。
  Future<void> refreshBleProductInfo() async {
    final round = _bleRound;
    final targets = bleDevices
        .take(_productInfoBudget)
        .where((device) {
          if (device.uuid.isEmpty || device.productId.isEmpty) return false;
          return !_bleProductInfo.containsKey(device.uuid) &&
              !_productInfoInFlight.contains(device.uuid);
        })
        .toList(growable: false);
    if (targets.isEmpty) return;
    for (final device in targets) {
      _productInfoInFlight.add(device.uuid);
      BleProductInfo info;
      try {
        info = await _repository
            .queryDeviceProductInfo(
              productId: device.productId,
              uuid: device.uuid,
              mac: device.mac,
            )
            .timeout(_productInfoTimeout);
      } catch (_) {
        // 查不到（含超时）也要占位：不占的话每次扫描回调都会重试同一台，而搜索页
        // 也会一直把这一行压着不画。
        info = const BleProductInfo();
      }
      // 查的过程中已经开了新一轮：这条结果属于上一轮，丢掉，剩下的也不查了——新一轮
      // 自己会查。正在查的名单开新一轮时已经清过，这里不去动它。
      if (round != _bleRound) return;
      _productInfoInFlight.remove(device.uuid);
      _bleProductInfo[device.uuid] = info;
      // 查完一台就通知一次：搜索页等的就是这一刻才画这一行，别让它陪着后面几台一起等。
      notifyListeners();
    }
  }

  List<DeviceWifiNetwork> get deviceWifiNetworks =>
      List<DeviceWifiNetwork>.unmodifiable(_deviceWifiNetworks);

  /// 探一次 BLE 能不能用，结果记在 [bleAvailability] 上。
  ///
  /// 不抛错：这条路不可用只是回落到 Wi-Fi 扫描，不该把搜索页整页打断。
  Future<BleAvailability> probeBle() async {
    try {
      _bleAvailability = await _repository.bleProbe();
    } catch (error) {
      _bleAvailability = BleAvailability(
        available: false,
        supported: false,
        enabled: false,
        reason: '探测蓝牙失败：$error',
      );
    }
    notifyListeners();
    return _bleAvailability;
  }

  /// 开一轮 BLE 扫描。扫到的设备逐台进 [bleDevices]。
  ///
  /// **不占 [_guard] 的 busy 锁**：它和 Wi-Fi 扫描并行跑在搜索页上，占锁会把用户
  /// 这期间的任何操作挡成「请等待当前操作完成」——`probeWifi` 早就因为同样的理由
  /// 不占锁了。
  ///
  /// 返回 false 表示这条路没开起来（BLE 不可用、或原生拒绝），调用方照常走 Wi-Fi。
  ///
  /// [owner] 是开这一轮的人，见 [_bleOwner]；[stopBleDiscovery] 据此判断还轮不轮得到它停。
  Future<bool> startBleDiscovery({
    Duration timeout = const Duration(seconds: 60),
    Object? owner,
  }) async {
    // ⚠️ **每调一次都是全新的一轮，不沿用上一轮的任何结果**（2026-09-14 产品反馈：
    // 「关闭了设备，去搜索还是会搜索出设备」「点击重新扫描扫描不到设备」）。
    //
    // 原来开头是一句 `if (_bleScanning) return true;`，两个问题叠在一起：
    //
    // 1. **扫到的设备从来不清。** [_bleDevices] 挂在全局状态上、和 App 活得一样久，搜到过
    //    一次的设备，关机之后再进搜索页照样在列表里——就是产品说的「缓存」。
    // 2. **「重新扫描」是空操作。** 原生扫描到时自己停了，Dart 这边从来没人把
    //    [_bleScanning] 置回 false（原生发了 `bleScanStopped`，没人接），再点「重新扫描」
    //    直接被那句 return 掉，原生根本没有重新开扫。
    //
    // 所以现在：还在扫就先停，清掉上一轮扫到的设备，再真的开一轮；扫描结束的事件也接上
    // （[_bleStopSub]）。
    //
    // 2026-09-21 起云端产品名（[_bleProductInfo]）**也清**（产品：「都去掉，不要缓存，
    // 根据实际搜索的情况展示」）。代价是每轮名字都要重新往返一次（最多 5 秒，名字未定
    // 时整行不画），换来的是这一页上没有任何一项来自上一轮。设备自己扫到的 Wi-Fi 列表
    // （[_deviceWifiNetworks]）属于上一轮点过的那台，一并清掉。
    _bleOwner = owner;
    // 后台配的产品 ID（`deviceIdList`）是 [_isOurProduct] 的第三个来源，每轮扫描现拉
    // 一次；失败不影响扫描（花盆、割草机的产品 ID 另有常量兜着）。
    unawaited(loadBasicData());
    _stopBleSweep();
    if (_bleScanning) {
      _bleScanning = false;
      try {
        await _repository.stopBleScan();
      } catch (_) {
        // 停不掉也照样往下开：原生 `startBleScan` 开扫之前自己还会再停一次。
      }
    }
    _bleRound++;
    _bleDevices.clear();
    _bleProductInfo.clear();
    _productInfoInFlight.clear();
    _bleLastSeenTick.clear();
    _bleReportCount.clear();
    _bleSweepTick = 0;
    _deviceWifiNetworks = <DeviceWifiNetwork>[];
    _bleCallbackCount = 0;
    notifyListeners();
    // ⚠️ **顺序是这条路的命门**：必须先把授权框弹掉、等用户答完，再去探测。
    //
    // 2026-09-11 真机踩的就是这个：搜索页把 BLE 那条 `unawaited` 出去、紧接着才调
    // `probeWifi`，而**权限框是 `probeWifi` 触发的**。于是 BLE 探测抢在授权框被回答
    // 之前跑完，`checkSelfPermission` 报"未授予" ⇒ 不扫描、也没人再探一次，页面上
    // 就一直写着「缺少定位权限」——而用户去系统设置一看，权限明明给了。
    // 表现出来就是「第二次进 App 才正常」。
    //
    // 授权失败不在这里下结论：照常往下探测，由 `bleProbe` 的实测结果说话。
    try {
      await _repository.ensureBlePermissions();
    } catch (_) {
      // 用户拒了、或系统不再弹框。探测会把"缺哪一项"如实报出来。
    }
    final availability = await probeBle();
    if (!availability.usable) return false;
    _bleSub ??= _repository.bleDevices.listen((device) {
      // 按稳定键去重（uuid → mac → address → id）：广播里未必带 uuid，
      // 只按 uuid 会让所有没 uuid 的挤成一条。
      if (device.seq > _bleCallbackCount) _bleCallbackCount = device.seq;
      _bleDevices[device.key] = device;
      // 记下「这一刻还扫得到」，过期检查靠它（见 [bleGoneAfter]）。
      _bleLastSeenTick[device.key] = _bleSweepTick;
      _bleReportCount.update(
        device.key,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
      _startBleSweep();
      notifyListeners();
      // 顺手把云端产品信息补上（内部去重 + 限量，不会每条回调都往返）。
      unawaited(refreshBleProductInfo());
    });
    // 原生扫描到时 / SDK 自己停了：如实记下来。不接这条，[_bleScanning] 会一直是 true，
    // 下一轮的判断全建在一个早就不成立的"还在扫"上。
    //
    // 原生只替**当前这一轮**报结束（旧一轮的回调代理被替换后不再上报），所以这里不必
    // 担心重开时旧一轮迟到的结束事件把新一轮标成已结束。
    _bleStopSub ??= _repository.bleScanStops.listen((_) {
      if (!_bleScanning) return;
      _bleScanning = false;
      // 不扫了就没有新上报，再按「多久没报」往下拿只会把整张表清空——停在扫描结束
      // 那一刻看到的样子。
      _stopBleSweep();
      notifyListeners();
    });
    // 先置位再发起：SDK 若在 `startLeScan` 里就同步回了 `onScanStop`（没扫起来），那条
    // 事件会先于方法调用返回到达，得让它能把状态纠正回 false。
    _bleScanning = true;
    try {
      await _repository.startBleScan(timeout: timeout);
    } catch (error) {
      _bleScanning = false;
      _stopBleSweep();
      _bleAvailability = BleAvailability(
        available: availability.available,
        supported: availability.supported,
        enabled: availability.enabled,
        reason: '开启 BLE 扫描失败：$error',
      );
      notifyListeners();
      return false;
    }
    notifyListeners();
    return true;
  }

  /// 有设备上报了、又在扫，就开始按 [_bleSweepGap] 检查过期；已经在查就不重开。
  void _startBleSweep() {
    if (!_bleScanning || _bleSweepTimer != null) return;
    _bleSweepTimer = Timer.periodic(_bleSweepGap, (_) => _dropGoneBleDevices());
  }

  void _stopBleSweep() {
    _bleSweepTimer?.cancel();
    _bleSweepTimer = null;
  }

  /// 走一拍，把超过 [bleGoneAfter] 没再被扫到的设备拿掉。
  void _dropGoneBleDevices() {
    _bleSweepTick++;
    final limit = bleGoneAfter.inMilliseconds ~/ _bleSweepGap.inMilliseconds;
    final gone = _bleDevices.keys
        .where(
          (key) =>
              (_bleReportCount[key] ?? 0) >= 2 &&
              _bleSweepTick - (_bleLastSeenTick[key] ?? _bleSweepTick) > limit,
        )
        .toList(growable: false);
    if (gone.isEmpty) return;
    for (final key in gone) {
      _bleDevices.remove(key);
      _bleLastSeenTick.remove(key);
      _bleReportCount.remove(key);
    }
    notifyListeners();
  }

  /// 把用户送去本应用的系统设置页。
  ///
  /// 权限被点成「拒绝」之后系统不再弹框，这是唯一的出路。
  Future<void> openAppSettings() async {
    try {
      await _repository.openAppSettings();
    } catch (_) {
      // 打不开设置页不值得打断页面；用户还可以自己去系统设置。
    }
  }

  /// 把用户送去系统「定位服务」总开关页。
  ///
  /// 定位权限已给、总开关关着时用：应用权限页里没有这个开关，送过去只会看到「权限已允许」。
  /// 原生打不开时退回 [openAppSettings]。
  Future<void> openLocationSettings() async {
    try {
      await _repository.openLocationSettings();
    } catch (_) {
      await openAppSettings();
    }
  }

  /// 停掉 BLE 扫描并断开订阅。
  ///
  /// **每条离开搜索页的路径都要调**：扫描回调在原生侧握着 Activity，而且在真的耗电。
  /// 没在扫时调用也安全。
  ///
  /// 带了 [owner] 而当前这一轮不是它开的（已经被别的搜索页重开过），就什么都不做——
  /// 见 [_bleOwner]。不带 [owner] 时无条件停。
  Future<void> stopBleDiscovery({Object? owner}) async {
    if (owner != null && !identical(owner, _bleOwner)) return;
    // 同步停：页面 dispose 时调这里，不能等到下面的 await 之后才停定时器。
    _stopBleSweep();
    await _bleSub?.cancel();
    _bleSub = null;
    await _bleStopSub?.cancel();
    _bleStopSub = null;
    _productInfoInFlight.clear();
    final wasScanning = _bleScanning;
    if (wasScanning) {
      _bleScanning = false;
      try {
        await _repository.stopBleScan();
      } catch (_) {
        // 停不掉不该盖过调用方要做的事；最坏情况是多扫一会儿。
      }
    }
    // ⚠️ **把 BLE 链路也断掉。** 设备只有在**没有连接**时才会广播；配网中途失败留下的
    // 那条连接会让它从此扫不到（2026-09-11 真机：之前搜得到、配网失败之后就搜不到了）。
    // 放在停扫之后、不抛错：它的职责就是"无论如何把设备放回广播状态"。
    //
    // ⚠️ **不跟着「还在不在扫」走**：原来整段挂在 `if (!_bleScanning) return` 后面，而
    // `_bleScanning` 以前扫描到时也不会置回 false，所以实际上每次都断。现在扫描结束会
    // 如实置 false（见 [startBleDiscovery]），再挂在它后面就会在"扫描已经到时"的时候漏断。
    try {
      await _repository.disconnectBleDevice();
    } catch (_) {
      // 断不掉也不该打断调用方；下一次进页面还会再断一次。
    }
    if (wasScanning) notifyListeners();
  }

  /// 走 BLE 问一台设备要**它自己扫到的** Wi-Fi 列表。
  ///
  /// ⚠️ 调用方必须先看 [BleDevice.supportWifiList]：老固件（TuyaOS < 3.6.1）不认这条
  /// 命令，调下去只会让用户干等一次超时——那比直接用手机扫到的列表还慢。
  Future<ActionResult> loadDeviceWifiList(BleDevice device) => _run(() async {
    if (!device.supportWifiList) {
      throw const TuyaException(
        'ble_wifi_list_unsupported',
        '这台设备的固件不支持回报 Wi-Fi 列表（需 TuyaOS 3.6.1 及以上）',
      );
    }
    final networks = await _repository.queryDeviceWifiList(device.uuid);
    _deviceWifiNetworks = networks;
    notifyListeners();
    return ActionResult(true, '设备扫到 ${networks.length} 个网络');
  });

  /// 会把失败说出来的设备列表刷新：设备列表页的下拉刷新 / 重试共用这一个
  /// 入口。和会话恢复那条静默路径（`ignoreErrors: true`）相反，家庭查询、自动建家
  /// 和设备列表的失败都作为 [ActionResult] 返回，不会被吞掉。
  Future<ActionResult> reloadDevices() => _run(() async {
    await _refreshDevicesForSession(ignoreErrors: false);
    // 带上家庭 id：0 台设备最常见的原因不是没配上，而是查的家庭和配网时用的
    // 不是同一个，而那在 Dart 侧原本完全看不出来。
    final home = await _repository.currentHomeId().catchError((_) => '?');
    return ActionResult(true, '设备列表已刷新，共 ${_devices.length} 台（家庭 $home）');
  });

  Future<ActionResult> logout() => _guard(() async {
    // Invalidate pending profile/device reads before waiting for network logout.
    _clearLocalSession();
    notifyListeners();
    if (_backend.enabled && _backend.hasSession) {
      try {
        await _backend.logout();
      } catch (_) {
        // 服务端退登失败不该把用户卡在已登录界面，本地令牌照样清掉。
      }
    }
    try {
      await _repository.logout();
    } catch (_) {
      // Local logout must remain available while the SDK/network is offline.
    }
    _backend.clearSession();
    _clearLocalSession();
    return const ActionResult(true, '已退出登录');
  });

  Future<ActionResult> deleteAccount() => _guard(() async {
    // 先注销 APP 后端账号，它才是登录入口。反过来先删涂鸦账号的话，一旦这步
    // 失败，用户还能登录进来、却拿不到可用的涂鸦会话，设备一台都出不来。
    if (_backend.enabled && _backend.hasSession) {
      await _backend.deactivateAccount();
    }
    await _repository.deleteAccount();
    _backend.clearSession();
    _clearLocalSession();
    return const ActionResult(true, '账号已注销');
  });

  /// Dart 侧兜底的等待上限。原生各自有超时（系统弹框 60 秒、activator 120 秒），
  /// 这里只防原生永远不回话的情况——那会让 [_guard] 的 busy 锁永远不放，整个
  /// App 都点不动。到点后主动 [cancelPairing]，让原生把资源放掉。
  static const Duration hotspotJoinDeadline = Duration(seconds: 90);
  static const Duration pairingDeadline = Duration(seconds: 150);

  /// 配网前的准备：先把家庭确认下来、再取令牌，这两步都要走云端，必须在手机
  /// 还连着路由器时完成。
  ///
  /// 连上设备热点之后手机就没有外网，那时再查家庭轻则失败、重则拿到一份空列表
  /// 被当成「这个账号还没有家庭」而新建一个——账号里从此多一个空家庭，下次登录
  /// 就可能读到它、一台设备都没有。所以**搜索页进页面就先跑这一步**（`_prepared`），
  /// 点「连接」时先 await 它，成了才去连热点。
  Future<ActionResult> prepareForPairing() => _guard(() async {
    var home = '';
    try {
      home = await _repository.currentHomeId();
    } on TuyaException catch (error) {
      // 装着旧原生包的机器上没有这个方法，不拦路：取令牌本身也会解析家庭。
      // 其它错误都是真的没查到，照常抛出去。
      if (error.code != 'sdk_unavailable') rethrow;
    }
    // ⚠️ **家庭没确认下来不再拦路。**
    //
    // 这道门禁是 2026-09-09 的 `d0ab4d0` 加的，本意是「别在设备热点上查家庭、
    // 免得拿到空列表自动建一个空家庭」。但它把「查不到」也当成了「不能配网」：
    // `currentHomeId` 返回 0 只表示此刻还没解析出来，涂鸦的 activator 自己会在
    // 配网时解析家庭，而这一步跑在**还连着路由器**的时候，本来就不存在建空家庭
    // 的风险。原样抛出去的结果是「开始配网」直接失败、配网根本没开始——用户看到
    // 的就是「昨天还能配，今天点了没反应」。
    //
    // 现在只把它记进诊断信息，照常往下走：真的没有家庭时，配网自己会失败，
    // 那时的报错才是真实原因。
    final homeUnresolved = home == '0';
    if (home.isNotEmpty && !homeUnresolved) {
      _lastHomeId = home;
      await _rememberHome(home);
    }
    if (!activatorTokenReady) {
      await _repository.prepareActivatorToken();
      _activatorTokenAt = DateTime.now();
    }
    notifyListeners();
    return ActionResult(true, switch (home) {
      '' => '准备就绪',
      '0' => '准备就绪（家庭待解析）',
      _ => '准备就绪（家庭 $home）',
    });
  });

  // ══════════════ 联调日志（临时，流程验通后去掉） ══════════════
  //
  // 2026-09-12 产品要求：「和涂鸦、和设备有数据交互的，都在页面最下面打印一下每次
  // 操作的数据」，用于和涂鸦 / 固件联调。**这是临时设施**，跑通后连同页面上的日志框
  // 一起去掉（`PairingGate` 那种开关式收口同理）。
  //
  // 只记两类：**下发**（App → 设备的 DP 写）与**上报**（设备 → App 的 DP 变化）。
  // 两者就是"和设备的数据交互"的全部；云端接口另有 `ApiClient` 的日志，不混进来。

  /// 最近若干条交互日志，新的在最后。
  List<String> get interactionLog => List<String>.unmodifiable(_interactionLog);
  final List<String> _interactionLog = <String>[];

  /// 只留最近这些条：页面上放不下更多，而联调看的就是最后几条。
  static const int _interactionLogLimit = 60;

  /// 记一条交互日志。带时分秒——联调时要对着设备那边的时间看。
  ///
  /// ⚠️ **2026-09-19 起默认不记**（[DebugLogGate.interactionLog]）：调试日志整块屏蔽了。
  /// 在这里断而不是只藏浮层——只藏界面的话日志还在后台一条条攒，白占内存也白发通知。
  void _logInteraction(String line) {
    // OTA 相关的联调日志同时落到 OTA 调试文件（运行时关掉联调日志框也照写）。
    if (line.startsWith('OTA')) OtaDebugLog.app(line);
    if (!DebugLogGate.interactionLog) return;
    final now = DateTime.now();
    String two(int value) => value.toString().padLeft(2, '0');
    _interactionLog.add(
      '${two(now.hour)}:${two(now.minute)}:${two(now.second)} $line',
    );
    if (_interactionLog.length > _interactionLogLimit) {
      _interactionLog.removeAt(0);
    }
    notifyListeners();
  }

  /// 清空日志框。
  void clearInteractionLog() {
    _interactionLog.clear();
    notifyListeners();
  }

  /// 设备是否在线。**全站唯一的在线判断入口**。
  ///
  /// 产品口径（2026-09-12）：设备列表页、设备详情页能点进去的相关页面，以及所有
  /// 下发 DP 的动作，都要先过这一道。页面侧用 `ensureDeviceOnline(context, id)`
  /// 包一层提示和跳转，下发那一路在 [_publishDps] 里直接拦。
  ///
  /// 不认识的设备 id 一律当不在线：既然连设备都没有，就更谈不上能操作。
  bool isDeviceOnline(String id) => deviceById(id)?.online ?? false;

  /// 进到某个页面时记一条。
  void logPageEntry(String page) => _logInteraction('进入 ← [$page]');

  /// 往联调日志里记一行页面自己的判定过程（例如消息按推送等级分进「提醒 / 告警」的依据），真机贴日志时对得上。
  void logNote(String line) => _logInteraction(line);

  /// 拉一次**涂鸦消息中心**里某台设备的原始消息（排查用，2026-09-18 起）。
  ///
  /// 产品要回答的问题是「设备消息推送里有没有类型字段」——所以这里不解析、不映射，
  /// 原样把 `{ok, instance, method, items, diagnostic}` 交给页面上的调试板打印。
  /// 不抛错：查不到也要把「试过什么、看到什么」带回去（见 [TuyaRepository.deviceMessages]）。
  ///
  /// ⚠️ **必须带设备 ID**（= 涂鸦的 `msgSrcId`，产品口径 2026-09-20）：聚合的
  /// `getMessageList` 拿不到某台设备的全量消息。[msgType] 只有 `MSG_REPORT` /
  /// `MSG_FAMILY` / `MSG_NOTIFY` 三个取值，设备消息推送看的是默认那个 `MSG_REPORT`。
  Future<Map<String, Object?>> loadDeviceMessages({
    required String deviceId,
    String msgType = 'MSG_REPORT',
    int offset = 0,
    int limit = 50,
  }) async {
    _logInteraction('消息中心 → 按设备取 $deviceId（$msgType）limit=$limit');
    final data = await _repository.deviceMessages(
      deviceId: deviceId,
      msgType: msgType,
      offset: offset,
      limit: limit,
    );
    if (data['ok'] == true) {
      _logInteraction(
        '消息中心 ← ${data['count'] ?? 0} 条'
        '（${data['method']}@${data['instance']}）',
      );
    } else {
      _logInteraction(
        '消息中心 ✗ ${data['message'] ?? (data['diagnostic'] as List<Object?>?)?.join('；') ?? '未知原因'}',
      );
    }
    return data;
  }

  /// 按设备把消息中心某一档**全部**取回来：翻页，每页 [pageSize]，最多 [max] 条。
  ///
  /// 按设备取**没有时间参数**（见 [TuyaRepository.deviceMessages]），要看以前的推送只能先全取回来，
  /// 再由页面按日期筛。中间某页失败时，已经取到的照样返回（`partial: true`，原因在 `message`）。
  Future<Map<String, Object?>> loadAllDeviceMessages({
    required String deviceId,
    String msgType = 'MSG_REPORT',
    int pageSize = 50,
    int max = 500,
  }) async {
    final items = <Object?>[];
    var last = <String, Object?>{};
    var offset = 0;
    while (items.length < max) {
      last = await loadDeviceMessages(
        deviceId: deviceId,
        msgType: msgType,
        offset: offset,
        limit: pageSize,
      );
      if (last['ok'] != true) break;
      final page = (last['items'] as List<Object?>?) ?? const <Object?>[];
      items.addAll(page);
      offset += page.length;
      final total = int.tryParse('${last['totalCount'] ?? ''}');
      if (page.length < pageSize || (total != null && offset >= total)) break;
    }
    if (last['ok'] != true && items.isEmpty) return last;
    return <String, Object?>{
      ...last,
      'ok': true,
      'partial': last['ok'] != true,
      'items': items,
      'count': items.length,
    };
  }

  /// 拉一次设备**操作日志（DP 上报历史）**（排查用，2026-09-20）。
  ///
  /// 消息中心（[loadDeviceMessages]）给的是推送消息，这条才是「日志」；原生原样回一段 JSON，
  /// 页面上的调试板直接打印——参数顺序对不对，看那段报文就知道（见 [TuyaRepository.deviceOperateLogs]）。
  Future<Map<String, Object?>> loadDeviceOperateLogs({
    required String deviceId,
    String dpIds = '',
    int offset = 0,
    int limit = 20,
    Duration window = const Duration(days: 7),
  }) async {
    // 2026-09-21 真机：`dpIds` 和时间窗都留空时服务端回 `Illegal parameter error.`，
    // 所以这里给出默认值——时间按**毫秒**给（涂鸦其它接口都是毫秒），窗口默认最近 7 天。
    final now = DateTime.now();
    final end = now.millisecondsSinceEpoch.toString();
    final start = now.subtract(window).millisecondsSinceEpoch.toString();
    _logInteraction(
      '设备日志 → $deviceId dpIds="$dpIds" limit=$limit 窗口=${window.inDays}天',
    );
    final data = await _repository.deviceOperateLogs(
      deviceId: deviceId,
      dpIds: dpIds,
      offset: offset,
      limit: limit,
      startTime: start,
      endTime: end,
    );
    _logInteraction(
      data['ok'] == true
          ? '设备日志 ← ${(data['raw'] as String?)?.length ?? 0} 字节 JSON'
          : '设备日志 ✗ ${data['message'] ?? (data['diagnostic'] as List<Object?>?)?.join('；') ?? '未知原因'}',
    );
    return data;
  }

  /// 消息中心按时间窗拉一页（诊断用，2026-09-21）。
  ///
  /// 按设备 / 按类型那两条都没有时间参数，带时间的只有聚合那条；产品在后台看到某个时间段有消息时
  /// 用它对一对。详见 [TuyaRepository.messagesByTime]。
  Future<Map<String, Object?>> loadMessagesByTime({
    required DateTime start,
    required DateTime end,
    String deviceId = '',
    int offset = 0,
    int limit = 50,
  }) async {
    _logInteraction(
      '消息中心（时间窗）→ ${start.toIso8601String()} ~ ${end.toIso8601String()}'
      '${offset == 0 ? '' : ' offset=$offset'}',
    );
    final data = await _repository.messagesByTime(
      startTime: start.millisecondsSinceEpoch,
      endTime: end.millisecondsSinceEpoch,
      deviceId: deviceId,
      offset: offset,
      limit: limit,
    );
    _logInteraction(
      data['ok'] == true
          ? '消息中心（时间窗）← ${data['count'] ?? 0} 条（单位 ${data['unit']}，其中本设备 ${data['matchedForDevice'] ?? 0} 条）'
          : '消息中心（时间窗）✗ ${data['message'] ?? (data['diagnostic'] as List<Object?>?)?.join('；') ?? '未知原因'}',
    );
    return data;
  }

  /// 注册涂鸦实时推送监听（排查用，2026-09-23），详见 [TuyaRepository.startPushListen]。
  Future<Map<String, Object?>> startPushListen() async {
    _logInteraction('推送监听 → 注册');
    final data = await _repository.startPushListen();
    _logInteraction(
      data['ok'] == true
          ? '推送监听 ← ${(data['registered'] as List<Object?>?)?.join('、') ?? ''}'
          : '推送监听 ✗ ${(data['diagnostic'] as List<Object?>?)?.join('；') ?? '未知原因'}',
    );
    return data;
  }

  /// 设备各通道在线状态（蓝牙 / Wi-Fi），不记日志（页面每几秒轮询一次，记了会刷屏）。
  Future<Map<String, Object?>> deviceLinkState(String deviceId) =>
      _repository.deviceLinkState(deviceId);

  /// 连设备蓝牙（涂鸦 SDK），结果和诊断记进联调日志。
  Future<Map<String, Object?>> connectDeviceBle(String deviceId) async {
    _logInteraction('蓝牙 → 连接 $deviceId（涂鸦 connectBleDevice）');
    final data = await _repository.connectDeviceBle(deviceId);
    _logInteraction(
      '蓝牙 ${data['connected'] == true ? '✓ 已连上' : '✗ 没连上'}'
      '${data['elapsedMs'] == null ? '' : '（${data['elapsedMs']}ms）'}：'
      '${(data['diagnostic'] as List<Object?>?)?.join('；') ?? ''}',
    );
    return data;
  }

  /// 读设备蓝牙信号强度，记进联调日志。
  Future<Map<String, Object?>> readDeviceBleRssi(String deviceId) async {
    final data = await _repository.readDeviceBleRssi(deviceId);
    _logInteraction(
      '蓝牙信号 ← ${data['ok'] == true ? '${data['rssi']} dBm' : '读取失败'}'
      '（${data['source'] ?? (data['diagnostic'] as List<Object?>?)?.join('；') ?? ''}）',
    );
    return data;
  }

  /// 设备的**涂鸦产品名称**（更多设备信息「设备型号」，2026-09-23；不是昵称、不可改）。
  /// 每次进页面都现问涂鸦（2026-10-21 用户：SDK 的值不缓存）；页面自己只在本次停留内
  /// 复用这一次结果。取不到返回 null，原因记进联调日志。
  ///
  /// 问到的名字同时记进 [productNameOf]（2026-11-16：花盆 / 割草机页面里称呼设备的文案
  /// 改用涂鸦产品名，不再写死「东方金穗」）——那份只是本次会话最近一次现问的结果，
  /// 让页面第一帧就有名字可画；进页面照样现问，问到新的就刷新。退出登录清空。
  Future<String?> productNameFor(String deviceId) => _loadProductName(deviceId);

  /// 设备的涂鸦产品名（页面文案里称呼这台设备用），本次会话还没问到时为 null。
  /// 显示用 [productNameLabel]，问不到时回落成「设备」。
  String? productNameOf(String? deviceId) =>
      deviceId == null ? null : _productNames[deviceId];

  /// 页面文案里称呼这台设备的名字：涂鸦产品名，还没问到 / 问不到时说「设备」。
  /// 外部通用页面（登录、我的、关于、协议）仍用应用名，不走这里。
  String productNameLabel(String? deviceId) =>
      productNameOf(deviceId) ?? fallbackProductName;

  /// 涂鸦产品名问不到时的称呼。
  static const String fallbackProductName = '设备';

  /// 页面上显示的设备名称（2026-11-19 产品：按手机系统语言动态显示）。
  ///
  /// 1. 本机在 App 里改过名、且涂鸦设备名仍是改后的那个 → 显示自定义名；
  /// 2. 否则显示按产品 ID 现问的涂鸦产品名——涂鸦按 App 本地化语言（iOS 声明 zh-Hans + en，
  ///    随系统语言）返回平台多语言里的产品名，中文手机「花盆test」、英文手机「Flower Pot Test」；
  /// 3. 产品名还没问到 / 问不到 → 涂鸦设备名；再没有 → 「设备」。
  ///
  /// 不直接用涂鸦设备名：它是配网激活那一刻按当时的语言存下的，之后不随系统语言变；
  /// 涂鸦也不区分「激活时自动取的」和「用户改的」，所以改名只能靠本机记录（换手机、重装、
  /// 在别的 App 里改的名字都认不出，会显示产品名）。后端目前没有设备名称接口。
  String deviceDisplayName(SmartPlanterDevice device) {
    final tuyaName = device.name.trim();
    final custom = _customDeviceNames[device.id];
    if (custom != null && tuyaName.isNotEmpty && custom == tuyaName) {
      return tuyaName;
    }
    final productName = _productNames[device.id]?.trim() ?? '';
    if (productName.isNotEmpty) return productName;
    return tuyaName.isNotEmpty ? tuyaName : fallbackProductName;
  }

  /// [deviceDisplayName] 的按 ID 版本；设备不在清单里时返回空串。
  String deviceDisplayNameOf(String? deviceId) {
    final device = deviceId == null ? null : deviceById(deviceId);
    return device == null ? '' : deviceDisplayName(device);
  }

  /// 本机在 App 里改过名的设备：设备 ID → 改后的名字。按涂鸦 uid 存在本机，
  /// 会话开始时读回，退出登录清空内存。
  final Map<String, String> _customDeviceNames = <String, String>{};

  static String _customNamesKey(String uid) => 'customDeviceNames:$uid';

  Future<void> _restoreCustomDeviceNames() async {
    _customDeviceNames.clear();
    final uid = _user?.id ?? '';
    if (uid.isEmpty) return;
    try {
      final raw = (await SharedPreferences.getInstance()).getString(
        _customNamesKey(uid),
      );
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      decoded.forEach((key, value) {
        if (value is String && value.trim().isNotEmpty) {
          _customDeviceNames['$key'] = value.trim();
        }
      });
    } catch (_) {
      // 读不回只是改过名的设备先显示产品名，不影响其它功能。
    }
  }

  Future<void> _saveCustomDeviceNames() async {
    final uid = _user?.id ?? '';
    if (uid.isEmpty) return;
    try {
      final preferences = await SharedPreferences.getInstance();
      if (_customDeviceNames.isEmpty) {
        await preferences.remove(_customNamesKey(uid));
      } else {
        await preferences.setString(
          _customNamesKey(uid),
          jsonEncode(_customDeviceNames),
        );
      }
    } catch (_) {
      // 存不住只是下次会话改过名的设备显示产品名。
    }
  }

  final Map<String, String> _productNames = <String, String>{};

  /// 每台设备最近一次「按产品 ID 现问涂鸦产品名」的原始结果，只给联调日志的设备
  /// 快照用（[logDeviceListSnapshot]），页面不读。退出登录清空。
  final Map<String, Map<String, Object?>> _productNameProbes =
      <String, Map<String, Object?>>{};

  Future<String?> _loadProductName(String deviceId) async {
    final epoch = _sessionEpoch;
    final Map<String, Object?> data;
    try {
      data = await _repository.deviceProductName(deviceId);
    } catch (error) {
      if (epoch != _sessionEpoch) return null;
      _productNameProbes[deviceId] = <String, Object?>{'error': '$error'};
      _logInteraction('设备型号 ✗ $deviceId 取不到涂鸦产品名：$error');
      return null;
    }
    // 状态释放或账号切换后，迟到的查询不能写缓存，也不能通过联调日志通知页面。
    if (epoch != _sessionEpoch) return null;
    _productNameProbes[deviceId] = data;
    final name = '${data['name'] ?? ''}'.trim();
    if (name.isEmpty) {
      _logInteraction(
        '设备型号 ✗ $deviceId 取不到涂鸦产品名：${data['code'] ?? ''} ${data['message'] ?? ''}',
      );
      return null;
    }
    _logInteraction('设备型号 ← $deviceId 涂鸦产品名「$name」');
    if (epoch == _sessionEpoch && _productNames[deviceId] != name) {
      _productNames[deviceId] = name;
      notifyListeners();
    }
    return name;
  }

  /// 设备清单刷新后把每台设备的涂鸦产品名现问一遍（不等、不抛错）；都问完后在联调
  /// 日志里打一份设备列表快照（[logDeviceListSnapshot]）。
  void _refreshProductNames() {
    final epoch = _sessionEpoch;
    final ids = <String>[for (final device in _devices) device.id];
    unawaited(() async {
      await Future.wait(ids.map(_loadProductName));
      if (epoch != _sessionEpoch) return;
      logDeviceListSnapshot();
    }());
  }

  /// 联调日志：设备列表页**正在显示的数据**整份打一遍，外加判断数据来源要用的现场信息
  /// （2026-11-19 用户：页面展示的数据和关键信息都打进日志，排版清楚、便于复制）。
  ///
  /// 每台设备一段：页面上的名称及其来源（[deviceDisplayName]）、涂鸦设备名、本机改名记录、
  /// 按产品 ID 现问到的涂鸦产品名（含原样返回）、产品 ID、设备 ID、在线、图片、固件、DP169。
  void logDeviceListSnapshot() {
    final locales = PlatformDispatcher.instance.locales
        .map((locale) => locale.toLanguageTag())
        .join(', ');
    final buffer = StringBuffer()
      ..writeln('设备列表快照 · 共 ${_devices.length} 台')
      ..writeln('  平台：${defaultTargetPlatform.name}')
      ..writeln('  手机系统语言：${locales.isEmpty ? '-' : locales}')
      ..writeln('  App 界面语言：$_languageCode')
      ..writeln('  涂鸦账号 uid：${_user?.id ?? '-'}')
      ..writeln('  家庭：${_lastHomeId ?? '-'}');
    if (_deviceLoadError != null) {
      buffer.writeln('  读取失败：$_deviceLoadError');
    }
    for (var index = 0; index < _devices.length; index++) {
      final device = _devices[index];
      buffer
        ..writeln()
        ..write(_deviceSnapshotBlock(index + 1, device));
    }
    _logInteraction(buffer.toString().trimRight());
  }

  String _deviceSnapshotBlock(int number, SmartPlanterDevice device) {
    final tuyaName = device.name.trim();
    final probe = _productNameProbes[device.id];
    final productName = '${probe?['name'] ?? ''}'.trim();
    final shown = deviceDisplayName(device);
    final custom = _customDeviceNames[device.id];
    final cachedProduct = _productNames[device.id]?.trim() ?? '';
    final source = custom != null && tuyaName.isNotEmpty && custom == tuyaName
        ? '本机改过名（自定义名）'
        : cachedProduct.isNotEmpty
        ? '按产品 ID 现查的涂鸦产品名（随系统语言）'
        : tuyaName.isNotEmpty
        ? '涂鸦设备名（产品名还没查到 / 查不到）'
        : '兜底「$fallbackProductName」';
    final String probeText;
    if (probe == null) {
      probeText = '还没问';
    } else if (probe['error'] != null) {
      probeText = '✗ 查询异常：${probe['error']}';
    } else if (productName.isEmpty) {
      probeText = '✗ 没查到（${probe['code'] ?? ''} ${probe['message'] ?? ''}）'
          .replaceAll('（ ）', '');
    } else {
      probeText = '「$productName」';
    }
    final kind = isMowerDevice(device)
        ? '割草机'
        : device.productId.trim() == TuyaConfig.broadcastId ||
              device.productId.trim() == TuyaConfig.productId
        ? '花盆'
        : '未识别';
    String raw(Object? value) {
      final text = '${value ?? ''}'.replaceAll(RegExp(r'\s+'), ' ').trim();
      return text.length > 300 ? '${text.substring(0, 300)}…' : text;
    }

    final lines = <String>[
      '[$number] 页面显示名称：「$shown」',
      '    名称来源：$source',
      '    涂鸦设备名（激活时存下）：${tuyaName.isEmpty ? '（空）' : '「$tuyaName」'}',
      '    本机改名记录：${custom == null ? '无' : '「$custom」'}',
      '    按产品 ID 查涂鸦产品名：$probeText',
      if (probe?['queryProductId'] != null)
        '    查询用的产品 ID：${probe!['queryProductId']}',
      if (raw(probe?['raw']).isNotEmpty) '    产品信息原样返回：${raw(probe?['raw'])}',
      '    产品 ID：${device.productId.isEmpty ? '-' : device.productId}（$kind）',
      '    设备 ID：${device.id}',
      // 核对重复激活 / 授权：同一台设备重新配网后 ID 变没变、两台设备 uuid 是否相同。
      '    uuid / mac：${_identityOf(device.macAddress).isEmpty ? '-' : device.macAddress}',
      '    激活时间：${device.boundAt.toIso8601String()}',
      '    在线：${device.online ? '在线' : '离线'}',
      '    图片：${device.iconUrl.trim().isEmpty ? '（空，列表留白）' : device.iconUrl}',
      '    固件版本：${device.firmwareVersion.isEmpty ? '-' : device.firmwareVersion}',
      if (!isMowerDevice(device))
        '    DP169 首次校准：${device.firstCalibrated ? '已完成（可进设备页）' : '未完成（点击只提示）'}',
    ];
    return lines.join('\n');
  }

  /// 注册之后收到的推送（原样）。
  Stream<Map<String, Object?>> get pushMessages => _repository.pushMessages;

  /// 割草机页面的 DP 记账入口（2026-09-18）。
  ///
  /// 行首一律带「割草机」，与花盆那些行区分开。
  /// 2026-09-21 接真机之后，真正的下发走 [publishMowerDps]，这里只记日志。
  void logMowerInteraction(String line) => _logInteraction(line);

  /// 割草机：设备快照里的全部原始 DP（按 DP 号）。null = 本次会话还没拉到这台设备。
  ///
  /// 不走花盆那套解析（[SmartPlanterDevice] 的字段对割草机全是错的），`MowerDevice`
  /// 拿原始值自己解。
  Future<Map<int, Object?>?> mowerDps(String deviceId) =>
      _repository.rawDps(deviceId);

  /// 割草机 OTA 允许 DP117 明确为 charging 或 full；未充电、未知不放行。
  /// 从目标设备最新原始快照读取，不借用花盆同号 DP 或当前页面的单例状态。
  Future<bool> canStartFirmwareUpgrade(String deviceId) async {
    final device = deviceById(deviceId);
    if (device == null || !device.online) return false;
    if (!isMowerDevice(device)) return true;
    final dps = await mowerDps(deviceId);
    final charging = MowerDp.enumOf(
      MowerChargingStatus.values,
      (item) => item.code,
      dps?[MowerDp.chargingStatus],
    );
    final allowed =
        isDeviceOnline(deviceId) &&
        (charging == MowerChargingStatus.charging ||
            charging == MowerChargingStatus.full);
    if (!allowed) {
      OtaDebugLog.app(
        '割草机升级前置不满足：DP117=${dps?[MowerDp.chargingStatus]} '
        'online=${isDeviceOnline(deviceId)}',
        deviceId: deviceId,
      );
    }
    return allowed;
  }

  final Map<String, Future<MowerMachineLog>> _mowerLogLoads = {};
  final Map<String, MowerMachineLog> _mowerLogEngines = {};
  final Map<String, Future<void>> _mowerLogQueues = {};

  String _mowerLogKey(String id) =>
      'mowerMachineLog:${Uri.encodeComponent(_user?.id ?? '')}:${Uri.encodeComponent(id)}';

  /// 本机记录按登录账号、设备隔离。无登录账号时仅保留内存，不落盘。
  Future<MowerMachineLog> mowerMachineLog(
    String id, {
    bool seedSnapshot = true,
  }) {
    final key = _mowerLogKey(id);
    return _mowerLogLoads.putIfAbsent(key, () async {
      final epoch = _sessionEpoch;
      final account = _user?.id;
      final engine = MowerMachineLog();
      if (account != null && account.isNotEmpty) {
        try {
          final preferences = await SharedPreferences.getInstance();
          engine.restore(preferences.getString(key));
        } catch (_) {
          /* 本机存储不可用仍允许接收实时日志。 */
        }
      }
      if (epoch != _sessionEpoch) {
        engine.dispose();
        throw StateError('登录会话已切换');
      }
      _mowerLogEngines[key] = engine;
      if (seedSnapshot) {
        try {
          final snapshot = await _repository.rawDps(id);
          if (epoch != _sessionEpoch) throw StateError('登录会话已切换');
          if (snapshot != null) engine.apply(snapshot, snapshot: true);
        } catch (error) {
          if (epoch != _sessionEpoch) throw StateError('登录会话已切换');
          _logInteraction('机器日志基线读取失败，仍可接收实时上报：$error');
        }
      }
      return engine;
    });
  }

  Future<void> saveMowerMachineLog(String id) async {
    final key = _mowerLogKey(id);
    final engine = _mowerLogEngines[key];
    if (engine == null || (_user?.id ?? '').isEmpty) return;
    final epoch = _sessionEpoch;
    try {
      final preferences = await SharedPreferences.getInstance();
      if (epoch != _sessionEpoch) return;
      await preferences.setString(key, engine.encode());
    } catch (_) {
      /* 存储失败不阻断控制或设备上报。 */
    }
  }

  Future<void> _recordMowerMachineUpdate(DeviceUpdate update) {
    final device = update.device;
    if (device == null) return Future<void>.value();
    final id = device.id;
    final key = _mowerLogKey(id);
    final epoch = _sessionEpoch;
    final receivedAt = DateTime.now();
    final payload = Map<int, Object?>.of(update.reportedDps);
    final changed = Set<int>.of(update.changedDps);
    final previous = _mowerLogQueues[key] ?? Future<void>.value();
    final pending = previous
        .then((_) async {
          if (epoch != _sessionEpoch) return;
          final engine = await mowerMachineLog(id, seedSnapshot: false);
          if (epoch != _sessionEpoch) return;
          final raw = payload.isNotEmpty
              ? payload
              : await _repository.rawDps(id);
          if (raw == null || epoch != _sessionEpoch) return;
          final isSnapshot = changed.isEmpty;
          final dps = isSnapshot
              ? raw
              : <int, Object?>{
                  for (final dp in changed)
                    if (raw.containsKey(dp)) dp: raw[dp],
                };
          final before = engine.encode();
          engine.apply(dps, snapshot: isSnapshot, receivedAt: receivedAt);
          if (engine.encode() != before) await saveMowerMachineLog(id);
        })
        .catchError((Object error) {
          if (epoch == _sessionEpoch) _logInteraction('机器日志处理失败：$error');
        });
    _mowerLogQueues[key] = pending;
    return pending;
  }

  void _clearMowerMachineLogs() {
    for (final engine in _mowerLogEngines.values) {
      engine.dispose();
    }
    _mowerLogEngines.clear();
    _mowerLogLoads.clear();
    _mowerLogQueues.clear();
  }

  /// 报过「非在桩关机」（DP113 shutdown_report=true）的割草机 → 从那以后有没有见过它离线。
  ///
  /// 协议 V2.5 §9.9：DP113=true 连发约 9 次后约 1 秒断电离线，这次离线是**预期的**；在桩关机不报；
  /// 下次开机连云后首报 false。清掉只有两条路：报了 DP113=false，或者**离线过之后又上线**
  /// （首报 false 还没到、或固件漏报时兜底）。只看「在线」不行——关机那 1 秒它还在线。
  final Map<String, bool> _mowerShutdown = <String, bool>{};

  /// 这台割草机是不是「已关机」（DP113 报 true 之后、下次开机之前）。
  ///
  /// 设备列表胶囊与割草机首页状态胶囊在线时按它显示「已关机」，离线时两页都优先显示「离线」
  /// （2026-12-01 产品）；离线不再当成异常离线处理（不降级连蓝牙、不报「掉线」）。
  bool isMowerShutdown(String deviceId) => _mowerShutdown.containsKey(deviceId);

  /// 实时上报里带了 DP113：true 置位（连发的 9 次只认第一次），false 清掉。
  Future<void> _noteMowerShutdownReport(
    SmartPlanterDevice device,
    Map<int, Object?> reportedDps,
  ) async {
    const dp = MowerDp.shutdownReport;
    // 关机到断电只有很短的时间，SDK 快照可能还停在上次开机的 false。
    Object? value = reportedDps[dp];
    if (!reportedDps.containsKey(dp)) {
      // 兼容只带变化编号的事件。读取期间有更新的上报时，旧快照作废。
      final epoch = _sessionEpoch;
      final revision = dpReportRevision(device.id, dp);
      final dps = await _repository.rawDps(device.id);
      if (epoch != _sessionEpoch ||
          revision != dpReportRevision(device.id, dp) ||
          deviceById(device.id) == null) {
        return;
      }
      value = dps?[dp];
    }
    final flag = _dpFlag(value);
    if (flag == null) return;
    if (flag) {
      if (_mowerShutdown.containsKey(device.id)) return;
      _mowerShutdown[device.id] = !(deviceById(device.id)?.online ?? false);
      _logInteraction(
        '关机 ← ${device.name} DP113 shutdown_report=true：非在桩关机，约 1 秒后断电离线属预期',
      );
    } else {
      if (_mowerShutdown.remove(device.id) == null) return;
      _logInteraction(
        '开机 ← ${device.name} DP113 shutdown_report=false：清除「已关机」',
      );
    }
    notifyListeners();
  }

  /// 在线态变了之后对一遍：已关机的割草机见到离线就记下；离线过又上线 = 开机了，清掉。
  /// 不 notify，由调用方统一刷新。
  void _syncMowerShutdownOnline() {
    if (_mowerShutdown.isEmpty) return;
    for (final id in _mowerShutdown.keys.toList(growable: false)) {
      final device = deviceById(id);
      if (device == null) {
        _mowerShutdown.remove(id);
      } else if (!device.online) {
        _mowerShutdown[id] = true;
      } else if (_mowerShutdown[id] == true) {
        _mowerShutdown.remove(id);
        _logInteraction('开机 ← ${device.name} 离线后重新上线：清除「已关机」');
      }
    }
  }

  /// 设备清单刚拉回来：离线的割草机，快照里 DP113 还是 true = 上次是非在桩关机，
  /// 一开始就按「已关机」处理（门禁、首页黄条；状态胶囊离线优先仍写「离线」）。
  /// 在线的不认（开机首报 false 之前的旧值）。
  Future<void> _seedMowerShutdown(int epoch) async {
    var changed = false;
    for (final device in _devices.toList(growable: false)) {
      if (!isMowerDevice(device) || _mowerShutdown.containsKey(device.id)) {
        continue;
      }
      if (deviceById(device.id)?.online ?? true) continue;
      final revision = dpReportRevision(device.id, MowerDp.shutdownReport);
      final dps = await _repository.rawDps(device.id);
      if (epoch != _sessionEpoch) return;
      if (revision != dpReportRevision(device.id, MowerDp.shutdownReport)) {
        continue;
      }
      if (_dpFlag(dps?[MowerDp.shutdownReport]) != true) continue;
      // 等快照的这一下里可能已经上线了，再看一次。
      if (deviceById(device.id)?.online ?? true) continue;
      _mowerShutdown[device.id] = true;
      changed = true;
      _logInteraction('关机 · ${device.name} 离线，快照里 DP113=true：按「已关机」显示');
    }
    if (changed) notifyListeners();
  }

  /// bool 型 DP 的原始值：涂鸦给 bool，个别桥接给 0/1 或字符串。认不出返回 null。
  static bool? _dpFlag(Object? value) {
    if (value is bool) return value;
    if (value is num) return value != 0;
    final text = '${value ?? ''}'.trim().toLowerCase();
    if (text == 'true' || text == '1') return true;
    if (text == 'false' || text == '0') return false;
    return null;
  }

  /// 割草机的 DP 下发（2026-09-21 接真机）。
  ///
  /// 走和花盆同一个 [_publishDps]：同一道离线门禁（离线回 `device_offline`、指令不发）、
  /// 同一行联调日志。**不占 [_guard] 的忙锁**——割草机页面上连着点几个开关是常态，
  /// 占锁的话第二下会被挡成「请等待当前操作完成」；顺序由 `MowerDevice` 自己排队保证。
  ///
  /// **通道（2026-09-23 产品，底层逻辑）**：
  /// 1. 设备在线（Wi-Fi：云端 / MQTT）时**一定走 Wi-Fi 通道**——`ThingDevicePublishModeInternet`
  ///    （SDK 的 `publishDpsByCloud`）；只有局域网通时走 `ThingDevicePublishModeLocal`（也是 Wi-Fi）。
  ///    控制前的蓝牙连接 / 信号检查是另一层业务判断（在页面上），不影响这里走哪条路。
  /// 2. Wi-Fi 离线 → **降级蓝牙**：蓝牙连着就用 `ThingDevicePublishModeAuto`（这时 SDK 只剩蓝牙
  ///    可选）；没连先连一次（涂鸦 `connectBleDevice`），还连不上才按离线拦下。SDK 没有「只走蓝牙」
  ///    的模式（7.5.1 解包：Local = 只走局域网，不在局域网回 10201）。
  /// SDK 共享在线值为 false 时先拦截，不能借通道缓存绕过。
  /// 没接这套桥接的平台（`unsupported`）照旧走 [_publishDps]。
  Future<ActionResult> publishMowerDps(String deviceId, Map<int, Object> dps) =>
      _run(() async {
        _requireDeviceOnline(deviceId);
        final link = await _repository.deviceLinkState(deviceId);
        if (link['unsupported'] == true) {
          await _publishDps(deviceId, dps);
          return const ActionResult(true, '指令已发送');
        }
        final String mode;
        final String via;
        // 通道选择只读取涂鸦 SDK 的实际连接状态。
        if (link['wifi'] == true) {
          final lanOnly =
              link['lan'] == true &&
              link['mqtt'] != true &&
              link['cloud'] != true;
          mode = lanOnly
              ? 'ThingDevicePublishModeLocal'
              : 'ThingDevicePublishModeInternet';
          via = lanOnly ? 'Wi-Fi（局域网）' : 'Wi-Fi（云端）';
        } else {
          var ble = link['ble'] == true;
          if (!ble) {
            _logInteraction('下发前 ⚠ Wi-Fi 离线、蓝牙未连，先降级连接蓝牙');
            final connected = await connectDeviceBle(deviceId);
            ble = connected['connected'] == true;
          }
          if (!ble) {
            _logInteraction('下发被拦 ✗ Wi-Fi 离线、蓝牙也连不上 $dps');
            throw const TuyaException('device_offline', '设备已离线');
          }
          mode = 'ThingDevicePublishModeAuto';
          // Auto 时 SDK 自己按 `isBleCommunicationNodeFirst` 排通道：蓝牙连着且设备经蓝牙报了
          // 「Wi-Fi 断了」（0 / 1）就把 MQTT 挪到最后 → 走蓝牙。这就是涂鸦封装的自动切换；
          // 设备要在 0x01 里置 abv bit0 才会报这个状态（涂鸦答复，固件侧）。
          via = '蓝牙（Wi-Fi 离线降级，bleNodeFirst=${link['bleNodeFirst']}）';
        }
        _requireDeviceOnline(deviceId);
        _logInteraction('下发 → $dps（走 $via，$mode）');
        try {
          await _repository.publishDpsWithMode(deviceId, dps, mode: mode);
        } catch (error) {
          _logInteraction('下发失败 ✗ $error');
          rethrow;
        }
        return const ActionResult(true, '指令已发送');
      });

  /// 割草机：请设备立刻上报这几条 DP（0x08 查询，2026-12-07 时间同步打开 / 回前台先刷新 DP121）。
  /// 结果随后经 [mowerReports] 到达；这里只回查询发没发出去（`{ok, code?, message?}`），不抛错。
  /// SDK 判离线时不查。
  Future<Map<String, Object?>> queryMowerDps(
    String deviceId,
    List<int> dps,
  ) async {
    if (!isDeviceOnline(deviceId)) {
      return <String, Object?>{
        'ok': false,
        'code': 'device_offline',
        'message': '设备已离线',
      };
    }
    return _repository.queryDps(deviceId, dps);
  }

  /// 割草机的 DP 上报：哪台设备、这条报文带了哪几个 DP（设备快照另由 [mowerDps] 取）。
  ///
  /// 割草机的上报**不进**花盆那条处理（植物、历史曲线、引导窗），只从这里分发出去。
  Stream<
    ({String deviceId, Set<int> changedDps, Map<int, Object?> reportedDps})
  >
  get mowerReports => _mowerReports.stream;
  final StreamController<
    ({String deviceId, Set<int> changedDps, Map<int, Object?> reportedDps})
  >
  _mowerReports =
      StreamController<
        ({String deviceId, Set<int> changedDps, Map<int, Object?> reportedDps})
      >.broadcast();

  /// 配网失败的完整原因（提示 + 失败码 + 各步耗时）记一条。
  ///
  /// 失败页 2026-09-14 起只画一句「设备未能成功连接到当前Wi-Fi网络」（产品要求删掉原因那段），
  /// 真机排查要的原文改到这里看。
  void logPairingFailure(String detail) =>
      _logInteraction(detail.isEmpty ? '配网失败 ✗' : '配网失败 ✗ $detail');

  /// 进页面时把这一页的功能点连同当前取到的值一起记下来。
  ///
  /// 产品要的是「刚进来的时候就要读取功能设置对应的 DPID 是什么、接收到的值是
  /// 什么」，所以一行里把四样东西摆齐：App 的设置键 → 涂鸦标识符 → DP 号 → 页面
  /// 此刻用的值，联调时能直接对着功能点表看。
  ///
  /// ⚠️ 值是**页面当前取到的值**：设备还没上报过这条 DP 时，它就是 App 的默认值。
  /// 想区分「设备报的」和「App 默认的」，得等固件把全量 DP 报上来再说。
  void logSettingsSnapshot(String deviceId, String page, List<String> keys) {
    final device = deviceById(deviceId);
    if (device == null) {
      _logInteraction('读取 ← [$page] 未找到设备 $deviceId');
      return;
    }
    final entries = <String>[
      for (final key in keys) _settingLogEntry(device.settings, key),
    ];
    _logInteraction('读取 ← [$page] ${entries.join('，')}');
  }

  String _settingLogEntry(DeviceControlSettings settings, String key) {
    final value = _settingLogValue(settings, key);
    if (key == 'napPeriod') {
      return _periodLogEntry('nap_start_time', 'nap_end_time', value);
    }
    if (key == 'nightPeriod') {
      return _periodLogEntry(
        'night_sleep_start_time',
        'night_sleep_end_time',
        value,
      );
    }
    final identifier = TuyaConfig.setting[key];
    if (identifier == null) return '$key=未接功能点';
    final dpId = TuyaConfig.dp[identifier];
    if (dpId == null) return '$identifier=未接功能点';
    return 'DP$dpId $identifier=$value';
  }

  /// 作息那两项各占一头一尾两条 DP，页面上是一个区间，所以合起来记。
  String _periodLogEntry(
    String startIdentifier,
    String endIdentifier,
    Object? value,
  ) {
    final start = TuyaConfig.dp[startIdentifier];
    final end = TuyaConfig.dp[endIdentifier];
    return 'DP$start+DP$end $startIdentifier/$endIdentifier=$value';
  }

  Object? _settingLogValue(DeviceControlSettings settings, String key) =>
      switch (key) {
        'autoBrightness' => settings.autoBrightness,
        'manualBrightness' => settings.manualBrightness,
        'led' => settings.ledEnabled,
        'soundInteraction' => settings.soundInteraction,
        'soundSensitivity' => settings.soundSensitivity,
        'touchInteraction' => settings.touchInteraction,
        'touchSensitivity' => settings.touchSensitivity,
        'vibration' => settings.vibration,
        'touchKeyVibration' => settings.touchKeyVibration,
        'touchPlantVibration' => settings.touchPlantVibration,
        'napEnabled' => settings.napEnabled,
        'napPeriod' => settings.napPeriod,
        'nightEnabled' => settings.nightEnabled,
        'nightPeriod' => settings.nightPeriod,
        'temperatureUnit' => settings.temperatureUnit,
        'clockFormat' => settings.clockFormat,
        'standby' => settings.standbyEnabled,
        'standbyDelay' => settings.standbyDelayMinutes,
        'deviceLanguage' => settings.deviceLanguage,
        'plantDetection' => settings.plantDetection,
        _ => null,
      };

  /// 统一的 DP 下发入口：**所有写 DP 的地方都走它**，这样日志不会漏。
  ///
  /// 直接调 `_repository.publishDps` 的话，新增一处下发就少记一条，日志就不可信了。
  void _requireDeviceOnline(String id) {
    if (!isDeviceOnline(id)) {
      throw const TuyaException('device_offline', '设备已离线');
    }
  }

  Future<void> _publishDps(String deviceId, Map<int, Object> dps) async {
    // 离线设备不下发：指令到不了设备，还会让页面以为改成功了。只拦「认识而且
    // 确实离线」的设备——刚配网完还没进列表的设备 [deviceById] 查不到，那种情况
    // 照常发，不然会把配网收尾的写操作一起拦掉。
    final known = deviceById(deviceId);
    if (known != null && !known.online) {
      _logInteraction('下发被拦 ✗ 设备已离线 $dps');
      throw const TuyaException('device_offline', '设备已离线');
    }
    _logInteraction('下发 → $dps');
    try {
      await _repository.publishDps(deviceId, dps);
    } catch (error) {
      _logInteraction('下发失败 ✗ $error');
      rethrow;
    }
  }

  /// 配网过程中的原生日志，**给页面直接显示用**。
  ///
  /// 产品不看 logcat（「你把日志直接打印到页面上，我截图给你」），所以这些行要能画在
  /// 界面上、能被截图。每次发起连接/配网时清空，之后原样追加。
  ///
  /// 只留最近 [_pairingLogLimit] 行——页面放不下更多，而定位问题看的就是最后那几行。
  List<String> get pairingLog => List<String>.unmodifiable(_pairingLog);
  final List<String> _pairingLog = <String>[];
  static const int _pairingLogLimit = 20;

  StreamSubscription<String>? _pairingLogSub;

  /// 开始一次连接/配网前调：清空旧日志并开始收。
  void _startPairingLog() {
    _pairingLog.clear();
    _pairingLogSub?.cancel();
    if (!DebugLogGate.enabled) return;
    _pairingLogSub = _repository.pairingLogs.listen((line) {
      _pairingLog.add(line);
      if (_pairingLog.length > _pairingLogLimit) _pairingLog.removeAt(0);
      notifyListeners();
    });
  }

  Future<void> _stopPairingLog() async {
    await _pairingLogSub?.cancel();
    _pairingLogSub = null;
  }

  /// 连设备失败时的诊断串：原文 + 用时 + 手机当时连在哪个网络。
  ///
  /// 这三样比任何猜测都有用：**用时**看得出是不是跑满了超时（跑满 ⇒ SDK 一直没能和设备
  /// 说上话）；**手机当时连的网络**看得出 SDK 到底有没有把手机切到设备热点上（还显示路由器
  /// 名 ⇒ 它根本没切过去）。同时打一行到 logcat。
  String _connectDiagnostic(String reason, Stopwatch watch) {
    final now = _wifiScan?.current;
    final where = now == null || now.isEmpty
        ? '手机网络未知'
        : '手机在「$now」'
              '${(_wifiScan?.currentIsDeviceHotspot ?? false) ? '(设备热点)' : '(不是设备热点)'}';
    final detail = '$reason｜用时 ${watch.elapsedMilliseconds}ms · $where';
    DebugLogGate.log('[pairing] 连设备热点失败：$detail');
    return detail;
  }

  /// 放掉设备热点连接，把手机的 Wi-Fi **还原回原来那个网络**。
  ///
  /// 我们用 `WifiNetworkSpecifier` 连设备热点期间，手机是真的离开了路由器、**没有外网**。
  /// 原生的 `leaveDeviceHotspot` 会取消那个网络请求并解开进程绑定，系统随即自动切回
  /// 已保存的路由器——所以"还原"这件事只要**保证调到**就行。
  ///
  /// ⚠️ **每一条离开配网动线的路径都必须调它**，包括配网成功那条：成功之后设备会关掉
  /// 自己的热点，进程若还绑在那个已经消失的网络上，紧接着读设备列表就会失败——看起来
  /// 就是「配网成功但读不到设备」。
  ///
  /// 不走 [_guard]、不抛错、可以重复调：它的职责就是"无论如何把网络还回去"，
  /// 任何一次调用失败都不该盖过调用方真正要报的东西。
  Future<void> releaseDeviceHotspot() async {
    try {
      await _repository.leaveDeviceHotspot();
    } catch (_) {
      // 没有连接可放、平台没实现，都不影响。
    }
  }

  /// 单独把手机连到设备热点上，不配网。
  ///
  /// 2026-09-10 产品定的动线：**搜索页扫到设备就先把热点连上**，之后才让用户选路由器
  /// Wi-Fi、输密码。这样排有两个好处：
  ///
  /// 1. 解掉一个矛盾——手机一旦挂在设备热点上，「带出当前 Wi-Fi 名」这条规则只能留空
  ///    （填热点名等于让设备去连它自己）。先连热点、再让用户自己选，本来就不需要带出。
  /// 2. 把那次系统确认框挪到用户刚点完设备、注意力还在这件事上的时候。
  ///
  /// ⚠️ **调用方必须先等 `prepareForPairing()` 跑完。** 取令牌、取安全配置、确认家庭
  /// 都要走云端，而这一步一执行手机就没有外网了。
  ///
  /// ⚠️ 连上之后**不要以为它一定还在**：`WifiNetworkSpecifier` 建的是进程专属的一次性
  /// 连接，系统可能在用户选 Wi-Fi、输密码那段时间里把它掉掉。所以 [pairViaHotspot] 第②步
  /// 照常保留——已连就原地跳过（不会再弹框），掉了就重连。
  Future<ActionResult> connectDeviceHotspot({String? hotspotSsid}) =>
      _guard(() async {
        // 连热点这一步的原生日志也要留在页面上：失败原因（比如
        // `WifiManager.connect` 不可用）就在这几行里。
        _startPairingLog();
        final target =
            hotspotSsid ??
            _wifiScan?.deviceHotspots.map((item) => item.ssid).firstOrNull;
        _setPairingStage(PairingStage.connectingDevice);
        final watch = Stopwatch()..start();
        try {
          final joinedByApp = await _joinHotspotForPairing(
            target: target,
            joinedManually: false,
          );
          return ActionResult(true, joinedByApp ? '已连接设备热点' : '手机已经在设备热点上');
        } on TuyaException catch (error) {
          // 事实在前、建议在后（`PRODUCT_RULES` §4.1）：原文 + 用时 + 手机当时连在哪。
          throw TuyaException(
            error.code,
            _connectDiagnostic(error.message, watch),
          );
        } finally {
          await _stopPairingLog();
          _setPairingStage(PairingStage.idle);
        }
      });

  /// 取消配网动线：把手机的 Wi-Fi 还回去，进度卡收起来。
  ///
  /// 「无论怎么退出都要把网络还回去」是硬性要求（`PRODUCT_RULES` §1.4.1）：用户点了
  /// 「取消」、退出页面、甚至杀掉 App，手机都不能被留在那条没有外网的设备热点上。
  Future<void> stopDevicePairing() async {
    await releaseDeviceHotspot();
    _setPairingStage(PairingStage.idle);
  }

  /// **AP 热点配网——全项目唯一的一条配网路径。**
  ///
  /// 2026-09-11 定稿。此前试过、已经删掉的三条：
  ///
  /// | 删掉的 | 为什么 |
  /// | --- | --- |
  /// | EZ / SmartConfig | 真机实测设备不支持 |
  /// | 涂鸦「热点配网新流程」（`queryDeviceConfigState` + `startActivator`） | 指望 SDK 自己连热点；涂鸦书面确认那句话**说的是设备端**，手机侧不会连 |
  /// | 扩展 SDK `ThingActivatorCoreKit` | 同上，也要手机先连热点，没有额外好处 |
  ///
  /// 实现要找回去看 git（`docs/history/2026-09/` 有索引）。**不要再接回来。**
  ///
  /// ## 三步
  ///
  /// 1. 取配网令牌（走云端，所以必须在手机还连着路由器时做）；
  /// 2. 把手机连到设备热点上——Android 10+ 这里**必弹一次系统入网授权框**，关不掉、
  ///    不能代点（涂鸦 2026-09-11 书面确认无绕过方案，见 `PRODUCT_RULES` §4.0）。
  ///    正常动线下搜索页那颗「连接」按钮已经连好了，这一步原地跳过、不会再弹；
  /// 3. 下发路由器 SSID/密码，等设备连上路由器并注册到云端。
  Future<ActionResult> pairViaHotspot({
    required String ssid,
    required String password,
    String? hotspotSsid,
    bool hotspotJoinedManually = false,
  }) => _guard(() async {
    // 三步各自计时并写进结果文案。整个过程只吐一个最终结果的话，卡在取令牌、
    // 连热点还是下发凭据上完全看不出来——而这三步的失败在涂鸦那边都可能表现成
    // 同一个 `1006 out of time`。
    final steps = <String>[];
    final watch = Stopwatch()..start();
    void mark(String name) {
      steps.add('$name ${watch.elapsedMilliseconds}ms');
      watch.reset();
    }

    String withSteps(String message) => '$message｜${steps.join(' · ')}';

    // 连热点这一步一旦发出去，失败时就要释放；配网一旦发出去，令牌就可能已被
    // 设备用掉，失败时要作废，下次重新取。
    var hotspotRequested = false;
    var pairingStarted = false;
    _setPairingStage(PairingStage.connectingDevice);
    try {
      if (activatorTokenReady) {
        // 上一次只走到连热点就失败了（弹框取消、手动路径），令牌没用过，还在
        // 有效期内就直接用。手动路径下这时手机已经在热点上，再去取也取不到。
        mark('令牌(复用)');
      } else {
        await _repository.prepareActivatorToken();
        _activatorTokenAt = DateTime.now();
        mark('令牌');
      }

      // 优先用扫描里真实看到的热点名（选择设备页选的那个，或扫描认出来的第一
      // 个）。退到前缀匹配时只能给一个模式，漏掉 `ty_` / `ysplanter` /
      // `SmartLift-` 这些的话，系统找不到匹配网络就不弹框、直接回
      // onUnavailable，看起来就像用户取消了。
      final target =
          hotspotSsid ??
          _wifiScan?.deviceHotspots.map((item) => item.ssid).firstOrNull;
      hotspotRequested = true;
      final joinedByApp = await _joinHotspotForPairing(
        target: target,
        joinedManually: hotspotJoinedManually,
      );
      mark(
        joinedByApp ? '连热点${target == null ? '(前缀)' : '($target)'}' : '连热点(手动)',
      );

      pairingStarted = true;
      _setPairingStage(PairingStage.sendingWifi);
      final result = await _pairInternal(
        () => _repository.pair(PairingRequest(ssid: ssid, password: password)),
      );
      mark('配网');
      return ActionResult(
        result.success,
        withSteps(result.message),
        code: result.code,
      );
    } on TuyaException catch (error) {
      final manual = error.code == _manualHotspotCode;
      mark(manual ? '待手动连热点' : '失败');
      // 手动引导不是失败：令牌留着，热点也还没连，什么都不用放。
      if (!manual) {
        await _abandonPairingAttempt(
          releaseHotspot: hotspotRequested,
          invalidateToken: pairingStarted,
        );
      }
      throw TuyaException(error.code, withSteps(error.message));
    } on ApiException catch (error) {
      mark('失败');
      await _abandonPairingAttempt(
        releaseHotspot: hotspotRequested,
        invalidateToken: pairingStarted,
      );
      throw ApiException(
        error.code,
        withSteps(error.message),
        data: error.data,
      );
    } catch (_) {
      await _abandonPairingAttempt(
        releaseHotspot: hotspotRequested,
        invalidateToken: pairingStarted,
      );
      rethrow;
    } finally {
      // 成功、失败、等手动连热点，出口都在这里；不清掉的话进度卡会一直停在
      // 最后一步上，看起来像还在配。
      _setPairingStage(PairingStage.idle);
    }
  });

  /// **双模配网：凭据经蓝牙交给设备，全程不碰 Wi-Fi 热点。**
  ///
  /// 这是 BLE 发现那条路的终点，也是它真正的收益所在——和 [pairViaHotspot] 比，少掉的
  /// 不只是几步：
  ///
  /// | | AP（[pairViaHotspot]） | 双模（这条） |
  /// | --- | --- | --- |
  /// | 系统入网授权框 | **必弹一次**（`WifiNetworkSpecifier` 唯一的公开路） | **没有** |
  /// | 要先知道热点确切 SSID | 要（Android 不接受前缀） | 不要 |
  /// | 手机要不要离开路由器 | 要（那段没有外网） | 不要 |
  /// | 发现速度 | 受 Wi-Fi 扫描配额（2 分钟 4 次） | 只受 BLE 广播 |
  ///
  /// 两步：
  ///
  /// 1. 取配网令牌——**照旧要在还连着路由器时取**，它走云端。双模下手机本来就没离开
  ///    路由器，所以这一步比 AP 那条更稳；
  /// 2. `pairBleDevice`：原生 `IMultiModeActivator.startActivator`，蓝牙段把 SSID/密码/
  ///    令牌交给设备，之后设备自己连路由器并注册到云端。
  ///
  /// 失败时**不释放热点**（压根没连过），只作废令牌：它可能已经被设备用掉了。
  Future<ActionResult> pairViaBle({
    required String uuid,
    required String ssid,
    required String password,
  }) => _guard(() async {
    final steps = <String>[];
    final watch = Stopwatch()..start();
    void mark(String name) {
      steps.add('$name ${watch.elapsedMilliseconds}ms');
      watch.reset();
    }

    String withSteps(String message) => '$message｜${steps.join(' · ')}';

    var pairingStarted = false;
    _setPairingStage(PairingStage.connectingDevice);
    try {
      if (activatorTokenReady) {
        mark('令牌(复用)');
      } else {
        await _repository.prepareActivatorToken();
        _activatorTokenAt = DateTime.now();
        mark('令牌');
      }
      pairingStarted = true;
      _setPairingStage(PairingStage.sendingWifi);
      final result = await _pairInternal(
        () => _repository.pairBleDevice(
          uuid: uuid,
          ssid: ssid,
          password: password,
        ),
      );
      mark('配网');
      return ActionResult(
        result.success,
        withSteps(result.message),
        code: result.code,
      );
    } on TuyaException catch (error) {
      mark('失败');
      // 没连过热点，所以只有令牌要收；配网已经发出去时它可能已被设备用掉。
      await _abandonPairingAttempt(
        releaseHotspot: false,
        invalidateToken: pairingStarted,
      );
      throw TuyaException(error.code, withSteps(error.message));
    } on ApiException catch (error) {
      mark('失败');
      await _abandonPairingAttempt(
        releaseHotspot: false,
        invalidateToken: pairingStarted,
      );
      throw ApiException(
        error.code,
        withSteps(error.message),
        data: error.data,
      );
    } catch (_) {
      await _abandonPairingAttempt(
        releaseHotspot: false,
        invalidateToken: pairingStarted,
      );
      rethrow;
    } finally {
      _setPairingStage(PairingStage.idle);
    }
  });

  static const String _manualHotspotCode = 'hotspot_manual_required';

  /// 让手机连上设备热点。返回 true 表示由 App 发起的连接（配网后由原生释放），
  /// false 表示走的是手动路径（用户自己在系统设置里连的）。
  ///
  /// 只有 `hotspot_join_unsupported` 会回落到手动路径；弹框被取消、热点不存在、
  /// 绑定失败这些都照常抛出，那是这次尝试真的失败了。
  Future<bool> _joinHotspotForPairing({
    required String? target,
    required bool joinedManually,
  }) async {
    // 手机已经连在目标热点上（上一次尝试留下的、或用户自己连的）就直接用。
    //
    // Android 10+ 每次 `requestNetwork` 都会弹一次系统确认框，而它**关不掉也
    // 不能替用户点**——那是系统的入网授权提示。能做的就是别在已经连上的时候再
    // 申请一次，白弹一个框。读当前 SSID 走只读缓存那条路，不发起扫描。
    if (target != null && !joinedManually) {
      try {
        final scan = await _repository.scanWifi(refresh: false);
        _wifiScan = scan;
        if (scan.current == target) return false;
      } catch (_) {
        // 读不到就照常往下走，最多是多弹一次框。
      }
    }
    try {
      // 有确切热点名就用它；没有就给前缀。**这两条路的可用性按平台分**：
      //
      // - Android：`WifiNetworkSpecifier` 给前缀时走「按模式搜索」那一支，系统会
      //   弹「查找设备…」并可能停在「没有找到任何设备…」——那是系统 UI，App 关不
      //   掉，只能不触发它。所以 Android 原生侧**拒绝只给前缀的请求**
      //   （`hotspot_ssid_required`）；Android 能枚举附近网络，搜索页一定拿得到
      //   确切名字。
      // - iOS：**没有任何公开 API 能列出附近 Wi-Fi**（`NEHotspotHelper` 要 Apple
      //   特批的 entitlement），所以确切名字永远拿不到。但 iOS 不需要——
      //   `NEHotspotConfiguration(ssidPrefix:)` 可以直接按前缀连上热点，系统弹一次
      //   确认框即可。前缀是 iOS 唯一可行的路，不能砍。
      final joined = await _repository
          .joinDeviceHotspot(
            ssid: target,
            prefix: target == null ? WifiNetwork.hotspotJoinPrefix : null,
          )
          .timeout(
            hotspotJoinDeadline,
            onTimeout: () =>
                throw const TuyaException('hotspot_join_timeout', '等待连接设备热点超时'),
          );
      if (!joined) {
        throw const TuyaException('hotspot_join_failed', '未能连上设备热点');
      }
      return true;
    } on TuyaException catch (error) {
      if (error.code != 'hotspot_join_unsupported') rethrow;
    }
    // 平台不让 App 连热点。用户说已经连好了就信；否则看一眼当前网络——能确认
    // 在热点上就直接配，确认不了（iOS 没有读 SSID 的权限时 current 为空）或者
    // 明显还在路由器上，就让页面引导用户去系统设置连。
    if (joinedManually) return false;
    WifiScan? scan;
    try {
      scan = await _repository.scanWifi();
      _wifiScan = scan;
    } catch (_) {
      // 扫描失败不影响判断：按「无法确认」处理。
    }
    if (scan != null && scan.currentIsDeviceHotspot) return false;
    throw TuyaException(
      _manualHotspotCode,
      '当前系统不允许 App 直接连接热点，请到系统设置连接设备热点'
      '${target == null ? '' : '「$target」'}后，回到本页再点「开始配网」',
    );
  }

  /// 一次配网尝试失败后的收尾。
  ///
  /// [releaseHotspot] 时让原生放掉热点连接与进程网络绑定；[invalidateToken] 时
  /// 作废本地记录的令牌时间——配网已经发出去，令牌可能已经被设备用掉，重试时
  /// 重新取一枚。两边都不能抛：这里已经在错误路径上，原始错误才是要报的那个。
  Future<void> _abandonPairingAttempt({
    required bool releaseHotspot,
    required bool invalidateToken,
  }) async {
    if (invalidateToken) _activatorTokenAt = null;
    if (!releaseHotspot) return;
    try {
      await _repository.leaveDeviceHotspot();
    } catch (_) {
      // 原生没有连接可放，或平台没实现，都不影响上报原始错误。
    }
  }

  /// 中止进行中的配网并释放热点连接与网络绑定。
  ///
  /// 不走 [_guard]：配网本身正占着那把锁。进行中的 `pair` 会以 `pair_cancelled`
  /// 返回，[pairViaHotspot] 照常收尾。用户中途退出配网页时由页面调用；没有配网
  /// 在跑时调用也安全。
  Future<ActionResult> cancelPairing() => _run(() async {
    // Release native resources immediately; notify only after the async boundary.
    _activatorTokenAt = null;
    await _repository.cancelPairing();
    _setPairingStage(PairingStage.idle);
    // 令牌没被消耗，但配网是否已经送到设备上说不清，保守起见重取。
    _activatorTokenAt = null;
    return const ActionResult(true, '已中止配网，设备热点连接已释放');
  });

  /// 第三步「连接云端」在进度卡上停留多久，**1–2 秒随机**。
  ///
  /// ⚠️ **这一步没有真实业务**：SDK 回 onActiveSuccess 时设备已经连上路由器、注册到云端了，
  /// 没有东西可等。停这一下是**产品要的流程感**，不是在等什么——没有它，第三步一闪而过，
  /// 用户看到的是「第二步刚亮起就跳到成功页」。
  ///
  /// 来回改过三次，**别再删**：09-10 产品要求加上 → 09-11 晚按「最简洁、最高效」删掉
  /// （`a0aa3bf`）→ 09-14 产品：「第三步假效果又没有了，给个 1-2 秒的随机数延迟，第三步
  /// 目前是假的，走个流程」。
  ///
  /// 可替换只为测试：用例的配网 Mock 自己已经等 1 秒，再叠一段随机等待会让按固定时长
  /// pump 的用例时好时坏。`test/flutter_test_config.dart` 统一置零，专门的用例再换回来验。
  @visibleForTesting
  static Duration Function() cloudStageDelay = randomCloudStageDelay;

  /// 生产用的取值：1000–2000 ms 均匀随机（两端都含）。
  @visibleForTesting
  static Duration randomCloudStageDelay() =>
      Duration(milliseconds: 1000 + Random().nextInt(1001));

  /// [send] 是"真正把凭据发出去"的那一下：AP 走 `pair()`，双模走 `pairBleDevice()`。
  /// 两条路的收尾（置第三步、作废令牌、把设备并进列表、选中它）完全一样，所以只在
  /// 这一个参数上分叉——复制一份最容易在其中一份上漏掉作废令牌。
  Future<ActionResult> _pairInternal(
    Future<SmartPlanterDevice> Function() send,
  ) async {
    final device = await _pairOrRecover(send);
    // 走到这里 SDK 已经回了 onActiveSuccess——设备**已经**连上路由器并注册到云端了。
    // 第三步「连接云端」置位后按产品要求停 1–2 秒再往下走（见 [cloudStageDelay]），
    // 页面在这段时间里画「1、2 已完成，3 转圈」。
    _setPairingStage(PairingStage.connectingCloud);
    await Future<void>.delayed(cloudStageDelay());
    // Tuya tokens are single-use and the bridge drops its cached copy on
    // success, so the next AP attempt has to fetch a new one.
    _activatorTokenAt = null;
    final alreadyListed = _devices.any((item) => item.id == device.id);
    _devices = <SmartPlanterDevice>[
      ..._devices.where((item) => item.id != device.id),
      device,
    ];
    _selectedDeviceId = device.id;
    _notePairedDevice(device, alreadyListed: alreadyListed);
    // 配网是涂鸦侧的事，这里不再顺带去后端建 userProduct 记录：那条链路
    // （getUserProductList / getProductList / addUserProduct）只服务后端自己的
    // 存档，却会把「配网成功」拖成失败提示。
    return const ActionResult(true, '设备配网成功');
  }

  /// 配网成功后留痕（设备 ID、uuid / mac、激活时间），并处理重新配网：
  /// 用来核对「重新配网 / 重复添加后涂鸦设备 ID 有没有变」「两台设备是不是同一个授权」。
  /// 重新配网前后设备 ID 不同、uuid / mac 相同 ⇒ 同一台设备换了 id，纪念日搬到新 id。
  void _notePairedDevice(
    SmartPlanterDevice device, {
    required bool alreadyListed,
  }) {
    final mac = _identityOf(device.macAddress);
    final sameMac = _devices
        .where((item) => item.id != device.id && mac.isNotEmpty)
        .where((item) => _identityOf(item.macAddress) == mac)
        .map((item) => item.id)
        .toList(growable: false);
    _logInteraction(
      '配网成功 → 设备 ID ${device.id}（${alreadyListed ? '列表里已有同 ID' : '列表里没有这个 ID'}）'
      ' 产品 ${device.productId} uuid/mac ${mac.isEmpty ? '-' : mac}'
      ' 激活时间 ${device.boundAt.toIso8601String()} 涂鸦设备名「${device.name}」'
      '${sameMac.isEmpty ? '' : ' ⚠️ 列表里另有同 uuid/mac 的设备：${sameMac.join('、')}'}',
    );
    final from = _rePairingFrom;
    _rePairingFrom = null;
    if (from == null) return;
    if (from.id == device.id) {
      _logInteraction('重新配网 ✓ 设备 ID 未变（${device.id}）');
      return;
    }
    final fromMac = _identityOf(from.mac);
    final same = fromMac.isNotEmpty && fromMac == mac;
    _logInteraction(
      '重新配网 ⚠️ 设备 ID 变了：${from.id} → ${device.id}，'
      'uuid/mac ${fromMac.isEmpty ? '-' : fromMac} → ${mac.isEmpty ? '-' : mac}'
      '${same ? '（同一台设备，纪念日跟着搬）' : '（uuid/mac 对不上，不当成同一台）'}',
    );
    if (same) unawaited(_migrateMemorials(from.id, device.id));
  }

  /// 设备身份字段（uuid / mac）规整：去空白、统一小写；占位的「--」当空。
  static String _identityOf(String value) {
    final text = value.trim().toLowerCase();
    return text == '--' || text == '-' ? '' : text;
  }

  /// 配网，报错时回查云端确认设备是不是其实已经绑上了。
  ///
  /// 设备可能已经激活，只是 App 没等到云端的确认——AP 配网下很常见：设备一拿到
  /// 凭据就关掉热点去连路由器，手机正在从热点切回路由器的这个空档里，SDK 的确认
  /// 请求发不出去，最后报 `1006 out of time`，而设备其实已经绑到账号上了。云端
  /// 的设备列表才是权威，所以判失败之前先问一次。
  Future<SmartPlanterDevice> _pairOrRecover(
    Future<SmartPlanterDevice> Function() send,
  ) async {
    final knownIds = _devices.map((item) => item.id).toSet();
    try {
      return await send().timeout(
        pairingDeadline,
        onTimeout: _abortStalledPairing,
      );
    } on TuyaException catch (error) {
      // 主动中止和原生没回话这两种，设备都不可能刚好配上，不必再等六秒回查。
      if (error.code == 'pair_cancelled' || error.code == 'pair_timeout') {
        rethrow;
      }
      final recovered = await _recoverPairedDevice(knownIds);
      if (recovered == null) rethrow;
      DebugLogGate.log('[pair] ${error.code} 后在云端发现新设备，按成功处理');
      return recovered;
    }
  }

  /// 原生超过 [pairingDeadline] 没回话时的收尾：让它停掉并释放资源，再以
  /// `pair_timeout` 失败。原生若稍后才回话，那条回复会被平台通道丢弃。
  Future<SmartPlanterDevice> _abortStalledPairing() async {
    try {
      await _repository.cancelPairing();
    } catch (_) {
      // 已经在超时路径上，取消失败没有更好的处理。
    }
    throw const TuyaException('pair_timeout', '配网长时间没有结果，已中止');
  }

  /// 配网报错后回查云端，看是否其实已经绑上了一台新设备。
  ///
  /// 只认[knownIds]之外的设备：重试时账号里可能已经有别的花盆，不能把任意一台
  /// 当成本次配网的结果。查询本身失败就返回 null，让原来的错误照常抛出。
  Future<SmartPlanterDevice?> _recoverPairedDevice(Set<String> knownIds) async {
    // 手机这时刚从设备热点切回路由器，网络要几秒才稳，立刻查多半还是失败。
    // 配网本身已经等了两分钟，这里多花几秒换一次准确判断是划算的。
    for (var attempt = 0; attempt < 3; attempt++) {
      await Future<void>.delayed(const Duration(seconds: 2));
      try {
        final devices = await _repository.getDevices();
        for (final device in devices) {
          if (!knownIds.contains(device.id)) return device;
        }
      } catch (_) {
        // 这一轮网络还没好，再试。三轮都不行就保持原错误。
      }
    }
    return null;
  }

  void selectDevice(String id) {
    _selectedDeviceId = id;
    notifyListeners();
  }

  Future<ActionResult> renameDevice(String id, String name) => _guard(() async {
    _requireDeviceOnline(id);
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw const TuyaException('name', '设备名称不能为空');
    await _repository.renameDevice(id, trimmed);
    _customDeviceNames[id] = trimmed;
    unawaited(_saveCustomDeviceNames());
    _replaceDevice(id, (device) => device.copyWith(name: trimmed));
    // 后端也要跟着改，否则管理后台看到的还是绑定时那个名字。改名在涂鸦那边
    // 已经生效了，这一步失败只降级成一句提示，不把整次改名判成失败。
    if (_backendReady) {
      final backendDevice = _backendDevices[id];
      if (backendDevice != null) {
        try {
          await _backend.editUserProduct(
            userProductId: backendDevice.userProductId,
            productName: trimmed,
            productId: backendDevice.productId,
          );
        } on ApiException catch (error) {
          return ActionResult(
            true,
            '设备名称已更新；后台同步待重试：${error.message}',
            code: 'backend_device_rename_pending',
          );
        }
      }
    }
    return const ActionResult(true, '设备名称已更新');
  });

  /// 拉后台配置的植物列表（`Client/Product/getProductPlantList`）。这是「登录 →
  /// 配网 → 给设备加植物」这条主流程上唯一的后端调用；缺失或失败不回落到演示目录。
  Future<List<PlantProfile>> loadPlantCatalog({String keyword = ''}) async {
    if (!_backend.hasSession) {
      throw const ApiException(
        'BACKEND_SESSION_REQUIRED',
        'APP 后端登录状态已失效，请重新登录',
      );
    }
    final plants = await _backend.getProductPlants(keyword: keyword);
    _rememberPlants(plants);
    return plants;
  }

  /// 把植物写进设备（DP 116）。
  ///
  /// 设备侧是权威：植物品种本来就是涂鸦的功能点，选完就写 DP，不再往后端存一份
  /// 存档（那条链路要先建 userProduct 记录，只会挡住主流程）。
  Future<ActionResult> selectPlant(String id, PlantProfile plant) =>
      _guard(() async {
        final identifier = plant.tuyaIdentifier.trim();
        if (identifier.isEmpty) {
          throw const ApiException(
            'PLANT_IDENTIFIER_MISSING',
            '该植物尚未配置涂鸦标识 ID，请先在后台植物管理中补充（与固件植物 ID 一致）',
          );
        }
        final withType = await _publishPlantSelection(
          id,
          identifier,
          plant.plantType,
        );
        _setPlantSelection(id, plant);
        return ActionResult(
          true,
          withType
              ? '已选择${plant.name}并同步到设备'
              : '已选择${plant.name}并同步到设备；该植物在后台没有配置分类（categoryType），未下发 161',
        );
      });

  /// 引导窗里的「确认」：把设备当前上报的植物 DPID 原样回写。
  ///
  /// 固件收到 116 之后会把 162 改成 0 并立即上报，弹窗就不会再来；App 这里不猜
  /// 植物，写回去的就是设备刚报上来的那个 id。能在目录里解析出这一株时顺带下发
  /// 分类（161），和主动选植物保持一致。
  Future<ActionResult> confirmDetectedPlant(String id) => _guard(() async {
    final device = deviceById(id);
    final reported = device?.plantVariety.trim() ?? '';
    if (reported.isEmpty || PlantVariety.isMissing(reported)) {
      throw const TuyaException('plant_missing', '设备当前没有上报植物，无法确认');
    }
    final plant = _plantForIdentifier(reported);
    // 产品要求「点确定也在日志中看到下发的植物ID」。下面的 `_publishDps` 本来就会
    // 打出整个 DP map，但那一行读起来是 `{116: xxx, 161: y}`，不够直白；这里先单独
    // 写一条，说清这次确认下发的是哪一株。
    _logInteraction(
      '确认植物 → DP116=$reported'
      '${plant == null ? '（目录里没有这一株，只下发 116）' : '，${plant.name}'}',
    );
    final withType = await _publishPlantSelection(
      id,
      reported,
      plant?.plantType,
    );
    if (plant != null) _setPlantSelection(id, plant);
    return ActionResult(
      true,
      withType || plant == null
          ? '已确认当前植物'
          : '已确认当前植物；该植物在后台没有配置分类（categoryType），未下发 161',
    );
  });

  /// 按 DP 116 的标识符补齐这台设备的植物静态内容（图片、别名、引导文案、环境
  /// 需求）。详情页进来、设备换报 116、要弹引导窗时调用。
  ///
  /// 走的仍然是主流程唯一那个后端调用 `getProductPlantList`。2026-10-21 用户「读取到的
  /// 数据不做任何缓存」：每次调用都现拉，不再因为目录里已有这个标识符、或上次没对上就
  /// 跳过。拉不到就保留页面上已有的资料或空态，不打断详情页——光照、需水那些 DP
  /// 业务数据来自设备上报，与这次请求无关。
  Future<void> ensurePlantProfile(String deviceId) async {
    final identifier = deviceById(deviceId)?.plantVariety.trim() ?? '';
    // -1 是「盆里没有植物」，不是一个查不到的标识符，不用去后端找。
    if (identifier.isEmpty || PlantVariety.isMissing(identifier)) return;
    if (_backend.enabled) {
      try {
        await loadPlantCatalog();
      } catch (_) {
        // 后端不可用时不改页面，详情页照常显示设备上报的数据。
        return;
      }
    }
    // 等接口期间设备可能已经换报了别的 116，按当前值解析。
    final current = deviceById(deviceId)?.plantVariety.trim() ?? '';
    final plant = _plantForIdentifier(current);
    if (plant == null) return;
    final device = deviceById(deviceId);
    // 同一株但后台资料（图片、名称）改过，也要换成这次拉到的。
    if (device != null &&
        identical(device.plant, plant) &&
        _plantedDevices.contains(deviceId)) {
      return;
    }
    _setPlantSelection(deviceId, plant);
  }

  Future<ActionResult> updateSetting(
    String id,
    String key,
    Object value,
  ) => _guard(() async {
    final dps = TuyaConfig.settingDps(key, value);
    if (dps == null) {
      throw TuyaException('unsupported_dp', '当前产品未提供该功能点：$key');
    }
    final epoch = _sessionEpoch;
    final revisions = {
      for (final dp in dps.keys) dp: _dpReportRevisions[id]?[dp] ?? 0,
    };
    final initialSettings = deviceById(id)?.settings;
    await _publishDps(id, dps);
    if (epoch != _sessionEpoch) return const ActionResult(false, '会话已变化');
    final latestSettings = deviceById(id)?.settings;
    if (revisions.entries.any(
          (entry) => (_dpReportRevisions[id]?[entry.key] ?? 0) != entry.value,
        ) ||
        (initialSettings != null &&
            latestSettings != null &&
            _settingLogValue(initialSettings, key) !=
                _settingLogValue(latestSettings, key))) {
      return const ActionResult(true, '设置已同步');
    }
    _replaceDevice(id, (device) {
      final current = device.settings;
      final next = switch (key) {
        'autoBrightness' => current.copyWith(autoBrightness: value as bool),
        'manualBrightness' => current.copyWith(
          manualBrightness: (value as num).round(),
        ),
        // 'led' 2026-09-28 起走自己的 166，不再和屏幕（117）共用一个字段。
        'led' => current.copyWith(ledEnabled: value as bool),
        'soundInteraction' => current.copyWith(soundInteraction: value as bool),
        'soundSensitivity' => current.copyWith(soundSensitivity: value as int),
        'touchInteraction' => current.copyWith(touchInteraction: value as bool),
        'touchSensitivity' => current.copyWith(touchSensitivity: value as int),
        'vibration' => current.copyWith(vibration: value as bool),
        'touchKeyVibration' => current.copyWith(
          touchKeyVibration: value as bool,
        ),
        'touchPlantVibration' => current.copyWith(
          touchPlantVibration: value as bool,
        ),
        'napEnabled' => current.copyWith(napEnabled: value as bool),
        'napPeriod' => current.copyWith(napPeriod: value as String),
        'nightEnabled' => current.copyWith(nightEnabled: value as bool),
        'nightPeriod' => current.copyWith(nightPeriod: value as String),
        'temperatureUnit' => current.copyWith(temperatureUnit: value as String),
        'clockFormat' => current.copyWith(clockFormat: value as String),
        'standby' => current.copyWith(standbyEnabled: value as bool),
        'standbyDelay' => current.copyWith(
          standbyDelayMinutes: (value as num).round().clamp(
            TuyaConfig.standbyDelayMin,
            TuyaConfig.standbyDelayMax,
          ),
        ),
        'deviceLanguage' => current.copyWith(deviceLanguage: value as String),
        'plantDetection' => current.copyWith(plantDetection: value as bool),
        _ => current,
      };
      _settingsOverrides[id] = next;
      // 设备回报 146 / 112 之前读数还是旧温标：一起换算，别出现 °F 标签配摄氏数值。
      final converted = next.usesFahrenheit == current.usesFahrenheit
          ? null
          : device.sensors.withAirTemperature(
              DeviceControlSettings.convertTemperature(
                device.sensors.airTemperature,
                fromFahrenheit: current.usesFahrenheit,
                toFahrenheit: next.usesFahrenheit,
              ),
            );
      return device.copyWith(settings: next, sensors: converted);
    });
    return const ActionResult(true, '设置已同步');
  });

  /// 把历史 DP 的到货情况打进联调日志框。
  ///
  /// 产品 2026-09-12 反馈「需水状态页没有历史记录，同一台设备在智能生活 APP 上有」。
  /// 两边的数据源不是一回事：
  ///
  /// - 智能生活 APP 走的是**涂鸦云端统计服务**，云端自己按天/周/月聚合。
  /// - 本 App 走的是**设备自己上报的 131–139 九条 raw DP**——当初改成这样，就是因为
  ///   云端统计要付费订阅，这个账号没有。
  ///
  /// 所以"那边有、这边没有"完全可能同时成立：设备没把历史 DP 报上来，云端却有。
  /// 这个方法不修数据，只是把每条历史 DP 的原始长度和解出的点数打到页面上，
  /// 好分清是**设备没报**还是**报了解不出来**。
  ///
  /// [metrics] 只留这一页用到的指标（`TuyaConfig.history` 的键）：光照页不该打出
  /// 水位那三条。不传就九条全打（报表页）。
  Future<void> logHistoryDiagnostics(
    String deviceId,
    String page, {
    Set<String>? metrics,
  }) async {
    try {
      final report = await _repository.historyDiagnostics(deviceId);
      final lines = <String, String>{
        for (final entry in report.entries)
          // 「设备：还没拉到快照」这类不是指标的行照样打。
          if (metrics == null ||
              !TuyaConfig.history.containsKey(entry.key) ||
              metrics.contains(entry.key))
            entry.key: entry.value,
      };
      if (lines.isEmpty) {
        _logInteraction('读取 ← [$page] 历史 DP：一条都没有');
        return;
      }
      lines.forEach((metricKey, line) {
        _logInteraction('读取 ← [$page] 历史 $metricKey：$line');
      });
    } catch (error) {
      _logInteraction('读取 ← [$page] 历史 DP 体检失败 ✗ $error');
    }
  }

  /// 状态页进页面时，把这一页读的实时 / 状态 DP 连同设备的**原始上报值**记一行。
  ///
  /// 2026-09-15 产品要求「光照、温度、湿度等是否也按对应的 DP 读取」核一遍。以前只有
  /// 需水状态页记了历史 DP，其余状态页进去联调日志里一条 DP 都没有，没法对着功能点表
  /// 核。现在每个状态页都记，例如：
  ///
  /// `读取 ← [空气温度] DP112 air_temperature=246（÷10=24.6），DP113 air_temperature_status=suitable，DP146 temp_unit_convert=未上报`
  ///
  /// 「未上报」说明页面上那个数是 App 的默认值或阈值兜底，不是设备报的。
  ///
  /// [hasHistoryDp] 为 false 的页面再补一行说明：功能点表里没有这项的历史 DP，曲线
  /// 空着是产品功能点决定的，不是没读到。2026-09-16 的功能点表补了 164 / 165 之后，
  /// 四个状态页都有历史 DP 了，这个参数眼下没有页面再传 false——电池这类以后没有
  /// 历史包的页面还能用上。
  Future<void> logStatusDps(
    String deviceId,
    String page,
    List<String> identifiers, {
    bool hasHistoryDp = true,
  }) async {
    try {
      final values = await _repository.reportedDps(deviceId, identifiers);
      if (values == null) {
        _logInteraction('读取 ← [$page] 实时 DP：本次会话还没拉到这台设备的快照');
      } else {
        final entries = <String>[
          for (final identifier in identifiers)
            _reportedDpEntry(identifier, values[identifier]),
        ];
        _logInteraction('读取 ← [$page] ${entries.join('，')}');
      }
    } catch (error) {
      _logInteraction('读取 ← [$page] 实时 DP 读取失败 ✗ $error');
    }
    if (!hasHistoryDp) {
      _logInteraction('读取 ← [$page] 历史：功能点表里没有这项的历史 DP，曲线为空态');
    }
  }

  static String _reportedDpEntry(String identifier, Object? value) {
    final label = 'DP${TuyaConfig.dp[identifier]} $identifier';
    if (value == null) return '$label=未上报';
    final scale = TuyaConfig.dpScale[identifier];
    final number = value is num ? value : num.tryParse('$value');
    if (scale == null || number == null) return '$label=$value';
    return '$label=$value（÷$scale=${number / scale}）';
  }

  /// 报表页那条曲线的点。
  ///
  /// [date] 只对日视图有意义：2026-09-17 起设备日包一次带 7 天（当天 + 往前 6 天），
  /// 报表按用户左右切到的那一天取。不传就是日包里最新那天。
  Future<List<double>> historyFor(
    String id,
    SensorMetric metric,
    ReportRange range, {
    DateTime? date,
  }) => _repository.getHistory(id, metric, range, date: date);

  /// 报表日视图能往前翻几天：设备日包一次就带这么多天
  /// （[TuyaHistoryCodec.maxDailyWindow] = 7，即当天 + 往前 6 天）。
  static const reportDayWindow = TuyaHistoryCodec.maxDailyWindow;

  /// 日包里**有数据**的那几天（`MM-DD`）。报表用它把「设备没报这一天」和「这个
  /// 指标压根没有历史 DP」分开说。
  Set<String> reportedDays(String deviceId, SensorMetric metric) =>
      deviceById(deviceId)?.history.reportedDays(metric) ?? const <String>{};

  /// 状态页曲线的数据：和顶部读数一样在 build 里现读，涂鸦一推送就跟着重画。
  ///
  /// 2026-09-15 产品：「只要涂鸦推送了，报表就是要实时动，往前移动那种效果」「不需要做
  /// 特殊处理，跟以前那些数据一样的渲染」。所以曲线不再是进页面取一次的 Future：
  ///
  /// - 底子是设备上报的历史包（日 131/137，周 132/138，月 133/139；土壤湿度 134–136
  ///   2026-11-23 起不再上报；
  ///   温度 164、湿度 165 只有日包），在设备快照里；设备推来新包，快照一换，曲线跟着换。
  /// - **日视图**再接上之后每次推送的实时值（105 水位、109 照度、112 温度、
  ///   114 湿度）：新点从右边进，超过 [liveChartWindow] 个点就把最左边挤掉，整条线往前移。
  /// - 周、月是「每天一个平均值」，实时值不往里接，推来新的周包 / 月包时整段换。
  ///
  /// 温度、湿度 2026-09-16 起也有日包（164 / 165），和其它指标一个走法；它们**只有
  /// 日包**，周 / 月视图仍然没有设备历史。
  List<double> chartSeries(
    String deviceId,
    SensorMetric metric,
    ReportRange range, {
    DateTime? date,
  }) => chartData(deviceId, metric, range, date: date).values;

  /// [chartSeries] 连同画图要的旁注：日视图每个点的时刻（横轴标签按它取），以及
  /// 哪些点是设备没采到、以 0 补齐的（画成断线 + 灰底，见 [DeviceHistory.dayGaps]）。
  HistoryChart chartData(
    String deviceId,
    SensorMetric metric,
    ReportRange range, {
    DateTime? date,
  }) {
    final device = deviceById(deviceId);
    if (device == null) return HistoryChart.empty;
    // **翻到过去某一天**：给那天的日包（2026-09-17 起日包一次带 7 天）。
    // `null` 表示看的是当期——今天 / 本周 / 本月，走原来那条路。
    //
    // ⚠️ 过去那几天**不接实时点**：实时推送是「现在」这个值，接在历史某天的曲线
    // 后面就是一条假曲线（昨天的图右端冒出今天的读数）。实时只属于今天。
    final past =
        range == ReportRange.day && date != null && _daysAgoOf(date) > 0
        ? date
        : null;
    // 同一份数据返回同一个列表：图表按列表是否换了来决定重置选中点，别的原因触发的
    // 重建（比如记一行联调日志）不该把用户点选的那个点弄丢。
    // 日期进 key：不然翻了一天还命中前一天那条缓存。
    final key = past == null
        ? '$deviceId/${metric.name}/${range.name}'
        : '$deviceId/${metric.name}/${range.name}/${DeviceHistory.dayKeyOf(past)}';
    final cached = _chartSeriesCache[key];
    if (cached != null &&
        identical(cached.$1, device.history) &&
        cached.$2 == _liveSampleRevision) {
      return cached.$3;
    }
    final history = device.history;
    final packet = past == null
        ? history.series(metric, range)
        : history.daySeries(metric, past);
    if (range != ReportRange.day) {
      // 周 / 月：点数以帧头为准（周 ≤ 28、月 ≤ 180），不截——下面那个 96 只管日视图。
      final chart = HistoryChart(List<double>.unmodifiable(packet));
      _chartSeriesCache[key] = (history, _liveSampleRevision, chart);
      return chart;
    }
    final packetGaps = past == null
        ? history.latestDayGaps(metric)
        : history.dayGaps(metric, past);
    // ⚠️ 别写成 `cond ? map[a]?[b] ?? x : y`：三元分支里的 `?[` 会被解析器当成嵌套三元的
    // `?`，release 打包直接编译失败（2026-09-15 打包报 Expected ':' before this）。
    final liveByMetric = _liveSamples[deviceId];
    final live = past == null && liveByMetric != null
        ? liveByMetric[metric] ?? const <(double, int)>[]
        : const <(double, int)>[];
    final values = <double>[...packet];
    final gaps = <bool>[
      for (var i = 0; i < packet.length; i++)
        i < packetGaps.length && packetGaps[i],
    ];
    // 日包第 k 个点就是那天 00:00 + k × 15 分钟。
    final minutes = <int>[for (var i = 0; i < packet.length; i++) i * 15];
    for (final (value, minute) in live) {
      values.add(value);
      gaps.add(false);
      minutes.add(_nextChartMinute(minutes, minute));
    }
    final drop = max(0, values.length - liveChartWindow);
    final chart = HistoryChart(
      List<double>.unmodifiable(values.sublist(drop)),
      minutes: List<int>.unmodifiable(minutes.sublist(drop)),
      gaps: List<bool>.unmodifiable(gaps.sublist(drop)),
    );
    _chartSeriesCache[key] = (history, _liveSampleRevision, chart);
    return chart;
  }

  /// 实时点的时刻接在前一个点后面：手机和设备的钟差几分钟时不倒退；跨了 0 点
  /// （比前一个点小了半天以上）就是第二天，往上加 24 小时。
  static int _nextChartMinute(List<int> minutes, int minute) {
    if (minutes.isEmpty) return minute;
    final last = minutes.last;
    var next = minute + last ~/ 1440 * 1440;
    if (next < last - 720) next += 1440;
    return max(next, last);
  }

  /// 日视图最多画多少个点：和设备日包一样多（96 个，一刻钟一个）。
  static const liveChartWindow = TuyaHistoryCodec.dailySamples;

  /// [date] 距今几天：今天 0，昨天 1。只看年月日，不看时分。
  static int _daysAgoOf(DateTime date) {
    final now = DateTime.now();
    return DateTime(
      now.year,
      now.month,
      now.day,
    ).difference(DateTime(date.year, date.month, date.day)).inDays;
  }

  /// 每个指标跟着哪条实时 DP 往曲线上接点、哪条日包 DP 到了就以包为准。
  static const Map<SensorMetric, (String, String?)> _liveChartDps =
      <SensorMetric, (String, String?)>{
        SensorMetric.waterLevel: ('water_level', 'tank_level_daily_hist'),
        SensorMetric.light: ('light_intensity', 'light_daily_hist'),
        // 2026-09-16 的功能点表补了 164 / 165 两条日历史，温度和湿度也有底子了。
        SensorMetric.temperature: ('air_temperature', 'temp_daily_hist'),
        SensorMetric.humidity: ('air_humidity', 'humi_daily_hist'),
      };

  /// 本次登录以来设备推来的实时值，按设备、指标存，给 [chartSeries] 的日视图接在历史包后面。
  ///
  /// 每个点带上收到时是当天第几分钟：日视图横轴按点的真实时刻标。
  final Map<String, Map<SensorMetric, List<(double, int)>>> _liveSamples =
      <String, Map<SensorMetric, List<(double, int)>>>{};
  int _liveSampleRevision = 0;
  final Map<String, (DeviceHistory, int, HistoryChart)> _chartSeriesCache =
      <String, (DeviceHistory, int, HistoryChart)>{};

  /// 一条推送进来：带了哪个指标的实时 DP，就往那条曲线后面接一个点。
  ///
  /// 看 [DeviceUpdate.changedDps]，不看前后值是否相同——设备报了就算一次，值没变也往前走。
  /// 同一条推送里带了这个指标的日包，说明设备已经把这段时间算进包里了，之前接的点清掉，
  /// 从新包往后接。
  void _recordLiveSamples(SmartPlanterDevice device, Set<int> changedDps) {
    if (changedDps.isEmpty) return;
    final samples = _liveSamples.putIfAbsent(
      device.id,
      () => <SensorMetric, List<(double, int)>>{},
    );
    final now = DateTime.now();
    final minute = now.hour * 60 + now.minute;
    var changed = false;
    _liveChartDps.forEach((metric, dps) {
      final (realtime, dayPacket) = dps;
      if (dayPacket != null &&
          changedDps.contains(TuyaConfig.dp[dayPacket]) &&
          samples.remove(metric) != null) {
        changed = true;
      }
      if (changedDps.contains(TuyaConfig.dp[realtime])) {
        final points = samples.putIfAbsent(metric, () => <(double, int)>[]);
        points.add((device.sensors.valueFor(metric), minute));
        if (points.length > liveChartWindow) {
          points.removeRange(0, points.length - liveChartWindow);
        }
        changed = true;
      }
    });
    if (changed) _liveSampleRevision++;
  }

  /// The 纪念日 page's rows: the two fixed dates the device keeps on their own
  /// DPs, then the custom entries.
  ///
  /// The custom list lives here rather than on the device: DP 154 frames carry
  /// no title, and the app cannot ask the device for its set — it only hears
  /// what the device chooses to report (e.g. after it reconnects, see
  /// [_noteMemorialReport]). Losing this list would leave orphaned entries on
  /// the device that nothing can name or delete, so it is persisted.
  List<MemorialEntry> memorialsFor(String deviceId) {
    final device = deviceById(deviceId);
    final custom = _memorials[deviceId] ?? const <MemorialEntry>[];
    return List<MemorialEntry>.unmodifiable(<MemorialEntry>[
      MemorialEntry(
        id: 0,
        date: device?.birthday,
        type: MemorialContentType.text,
        content: '',
        enabled: device?.birthday != null,
        title: MemorialKind.birthday.label,
        kind: MemorialKind.birthday,
      ),
      MemorialEntry(
        id: 0,
        date: device?.weddingDay,
        type: MemorialContentType.text,
        content: '',
        enabled: device?.weddingDay != null,
        title: MemorialKind.wedding.label,
        kind: MemorialKind.wedding,
      ),
      ...custom,
    ]);
  }

  /// Custom entries only, which is what the 「5/10 条」 counter counts.
  List<MemorialEntry> customMemorialsFor(String deviceId) =>
      List<MemorialEntry>.unmodifiable(
        _memorials[deviceId] ?? const <MemorialEntry>[],
      );

  /// Writes one memorial day: 158/159 for the fixed pair, a 154 upsert frame
  /// for everything else.
  Future<ActionResult> saveMemorial(
    String deviceId,
    MemorialEntry entry,
  ) => _guard(() async {
    if (entry.isFixed) {
      await _publishFixedMemorial(deviceId, entry);
      _replaceDevice(deviceId, (device) {
        final date = entry.enabled ? entry.date : null;
        return entry.kind == MemorialKind.birthday
            ? device.copyWith(birthday: date, clearBirthday: date == null)
            : device.copyWith(weddingDay: date, clearWeddingDay: date == null);
      });
      return ActionResult(true, '${entry.title}已保存');
    }
    final date = entry.date;
    if (date == null && entry.enabled) {
      throw const TuyaException('memorial_date_missing', '请先选择纪念日日期');
    }
    // 内容二选一：只提交所选类型，且它必须有值。停用也走同一个保存接口，空值同样
    // 会覆盖掉原来那一类内容，所以启用 / 停用一律要求（2026-10-27 用户）。
    if (entry.content.trim().isEmpty) {
      throw TuyaException(
        'memorial_content_missing',
        entry.type == MemorialContentType.text ? '请输入纪念日文字内容' : '请先上传图片',
      );
    }
    final entries = _memorials.putIfAbsent(deviceId, () => <MemorialEntry>[]);
    final index = entries.indexWhere((item) => item.id == entry.id);
    if (index < 0 && entries.length >= TuyaMemorialCodec.maxCustomEntries) {
      throw TuyaException(
        'memorial_limit_reached',
        '自定义纪念日最多 ${TuyaMemorialCodec.maxCustomEntries} 条',
      );
    }
    // 先写后端：帧里的 id 用的就是后端分配的 anniversaryId，新增时得先拿到
    // 它才写得了 DP。图片内容也在这一步上传换成 URL。
    final saved = _backendReady
        ? await _saveMemorialOnBackend(deviceId, entry, isNew: index < 0)
        : entry;
    // 设备会回显这一帧（DP154 上报），保存完成前别让补齐逻辑把它当成缺的条目。
    _memorialsSaving.add(saved.id);
    try {
      await _publishMemorialFrame(
        deviceId,
        TuyaMemorialCodec.encodeEntry(
          id: saved.id,
          // 停用帧不带日期，但本地要留着，用户重新开启时不用再选一次。
          date: saved.date ?? DateTime.now(),
          type: saved.type,
          content: saved.content,
          enabled: saved.enabled,
        ),
      );
    } finally {
      _memorialsSaving.remove(saved.id);
    }
    // 按 id 重新找：等待期间列表可能被刷新或补齐过。
    final at = entries.indexWhere((item) => item.id == saved.id);
    if (at >= 0) {
      entries[at] = saved;
    } else {
      entries.add(saved);
    }
    await _persistMemorials();
    notifyListeners();
    return const ActionResult(true, '纪念日已保存');
  });

  /// Removes a custom entry from the device and from the local list. The fixed
  /// pair cannot be deleted — disabling it is what the UI offers instead.
  Future<ActionResult> deleteMemorial(String deviceId, int id) => _guard(
    () async {
      // 设备先删、后端后删：删帧是幂等的，后端这步失败时条目还在列表里，用户
      // 再点一次就能补上；反过来后端先删的话，失败重试要面对一条列表里已经
      // 没有、设备上还在显示的孤儿记录。
      _memorialsDeleted.add(id);
      _reportedMemorials[deviceId]?.remove(id);
      await _publishMemorialFrame(deviceId, TuyaMemorialCodec.encodeDelete(id));
      if (_backendReady) {
        await _backend.deleteAnniversary(id);
      }
      _memorials[deviceId]?.removeWhere((item) => item.id == id);
      await _persistMemorials();
      notifyListeners();
      return const ActionResult(true, '纪念日已删除');
    },
  );

  /// APP 后端此刻是否可用。没配后端（纯涂鸦链路）或会话已经失效
  /// 时，纪念日、设备改名这些会退回接后端之前的行为，而不是直接报错。
  bool get _backendReady => _backend.enabled && _backend.hasSession;

  /// 接了 APP 后端时，纪念日自定义条目以后端为准：页面要等本次拉取结果再显示。
  bool get memorialsFromBackend => _backendReady;

  /// 拉一次这台设备的纪念日列表。纪念日页进来时调用。
  ///
  /// 接上后端之前这份清单只存在 [SharedPreferences] 里，换台手机就全丢、设备上
  /// 会留下没人能命名和删除的孤儿条目；现在以后端为准。2026-10-21 用户「读取到的
  /// 数据不做任何缓存」：拉不到就把错误交给页面显示失败和重试，不再拿本机存的旧列表
  /// 顶替。没接后端时是空操作，页面沿用本机清单。
  Future<void> refreshMemorials(String deviceId) async {
    if (!_backendReady) return;
    final rows = await _backend.getAnniversaries(deviceId);
    _memorials[deviceId] = rows
        .map(_memorialFromBackend)
        .toList(growable: true);
    await _persistMemorials();
    notifyListeners();
    // 后端列表里没有、设备却报过的条目（如重新配网后设备 id 变了），刷新后再补一次。
    if (_reportedMemorials[deviceId]?.isNotEmpty ?? false) {
      await _syncReportedMemorials(deviceId);
    }
  }

  /// 设备上报了 DP154：记下帧内容，再把列表里缺的条目补回来。
  ///
  /// 2026-11-27 测试：重新配网（DP150）后设备还留着自定义纪念日、联网后也重新报了
  /// DP154，App 却不显示；「移除设备再配网」则正常。App 原先把 154 当只写，设备的上报
  /// 一律丢掉，列表只认后端按涂鸦设备 id 查到的结果——设备 id 一旦和保存时不同，后端
  /// 那几条就查不出来了。现在以设备的上报为线索按条目 id 找回来。
  void _noteMemorialReport(String deviceId, Map<int, Object?> reported) {
    final dpId = TuyaConfig.dp['memorial_set'];
    if (dpId == null || !reported.containsKey(dpId)) return;
    final frames = TuyaMemorialCodec.decodeFrames(reported[dpId]);
    if (frames.isEmpty) return;
    final known = _reportedMemorials.putIfAbsent(
      deviceId,
      () => <int, MemorialEntry>{},
    );
    for (final frame in frames) {
      final id = frame.entry.id;
      if (id == 0) continue;
      if (frame.deleted) {
        known.remove(id);
      } else {
        known[id] = frame.entry;
      }
    }
    _logInteraction(
      '纪念日 ← $deviceId 设备上报 DP154 ${frames.length} 帧：'
      '${frames.map((f) => '${f.entry.id}${f.deleted ? '(删除)' : f.entry.enabled ? '' : '(停用)'}').join(' ')}',
    );
    unawaited(_syncReportedMemorials(deviceId));
  }

  /// 按设备报过的条目补齐列表（每台设备串行）。失败只留痕，下一条报文或进纪念日页时再试。
  Future<void> _syncReportedMemorials(String deviceId) {
    final previous = _memorialSyncs[deviceId] ?? Future<void>.value();
    final next = previous.then((_) async {
      try {
        await _fillMissingMemorials(deviceId);
      } on Object catch (error) {
        _logInteraction('纪念日 ✗ $deviceId 补齐设备上报的条目失败：$error');
      }
    });
    _memorialSyncs[deviceId] = next;
    return next;
  }

  Future<void> _fillMissingMemorials(String deviceId) async {
    final reported = _reportedMemorials[deviceId];
    if (reported == null || reported.isEmpty) return;
    final entries = _memorials.putIfAbsent(deviceId, () => <MemorialEntry>[]);
    var changed = false;
    for (final id in reported.keys.toList(growable: false)) {
      if (_memorialsSaving.contains(id) || _memorialsDeleted.contains(id)) {
        continue;
      }
      if (entries.any((item) => item.id == id)) continue;
      if (entries.length >= TuyaMemorialCodec.maxCustomEntries) break;
      final frame = reported[id];
      if (frame == null) continue;
      final recovered = _backendReady
          ? await _recoverMemorialFromBackend(deviceId, frame)
          : frame.copyWith(title: _reportedMemorialTitle);
      // 等后端期间列表可能已被刷新 / 保存补上了。
      if (recovered == null ||
          entries.any((item) => item.id == recovered.id)) {
        continue;
      }
      entries.add(recovered);
      changed = true;
    }
    if (!changed) return;
    await _persistMemorials();
    notifyListeners();
  }

  /// 设备帧里没有标题；只有设备上有、后端也找不回时用这个，用户可以再改。
  static const String _reportedMemorialTitle = '自定义纪念日';

  /// 设备报上来、列表里没有的一条：按条目 id（就是后端的 anniversaryId）去后端找。
  /// - 找到了、挂在别的设备 id 上：改挂到当前设备（重新配网后涂鸦设备 id 变了）；
  /// - 找到了、就是这台：只是列表没带出来，直接补上；
  /// - 后端没有这条：按设备上的内容在后端重建，再把设备上的旧 id 换成新 id；停用帧
  ///   没有内容，重建不了，跳过。
  Future<MemorialEntry?> _recoverMemorialFromBackend(
    String deviceId,
    MemorialEntry frame,
  ) async {
    final row = await _backend.getAnniversaryDetail(frame.id);
    if (row != null) {
      final entry = _memorialFromBackend(row);
      if (row.deviceId.isNotEmpty && row.deviceId != deviceId) {
        await _backend.editAnniversary(
          anniversaryId: row.anniversaryId,
          deviceId: deviceId,
          title: row.title,
          content: row.content,
          imageContent: row.imageContent,
          date: row.date ?? frame.date ?? DateTime.now(),
        );
        _logInteraction(
          '纪念日 ↻ ${row.anniversaryId}「${row.title}」后端挂在旧设备 ${row.deviceId}，'
          '已改挂到 $deviceId',
        );
      } else {
        _logInteraction(
          '纪念日 ↻ ${row.anniversaryId}「${row.title}」后端有、列表没带出来，已补上',
        );
      }
      return entry;
    }
    if (!frame.enabled || frame.date == null || frame.content.trim().isEmpty) {
      _logInteraction('纪念日 ✗ ${frame.id} 后端没有这条，设备上是停用帧、没有内容，跳过');
      return null;
    }
    final rebuilt = frame.copyWith(title: _reportedMemorialTitle);
    final id = await _backend.addAnniversary(
      deviceId: deviceId,
      title: rebuilt.title,
      content: rebuilt.content,
      imageContent: rebuilt.type == MemorialContentType.image,
      date: rebuilt.date!,
    );
    await _backend.setAnniversaryEnabled(<int>[id], true);
    final saved = rebuilt.copyWith(id: id);
    if (id != frame.id) {
      // 设备按 id upsert：先写新 id 再删旧 id，中途失败最多多一条、不会丢。
      _memorialsSaving.add(id);
      try {
        await _publishMemorialFrame(
          deviceId,
          TuyaMemorialCodec.encodeEntry(
            id: id,
            date: saved.date!,
            type: saved.type,
            content: saved.content,
          ),
        );
      } finally {
        _memorialsSaving.remove(id);
      }
      _memorialsDeleted.add(frame.id);
      _reportedMemorials[deviceId]?.remove(frame.id);
      await _publishMemorialFrame(
        deviceId,
        TuyaMemorialCodec.encodeDelete(frame.id),
      );
    }
    _logInteraction(
      '纪念日 ↻ 设备上的 ${frame.id} 后端没有，已按设备内容在后端重建为 $id',
    );
    return saved;
  }

  /// 重新配网后涂鸦设备 id 变了（uuid / mac 没变）：把旧 id 名下的纪念日搬到新 id。
  /// 本机清单直接改键；后端逐条改挂。失败只留痕——设备重新上报 DP154 时还会按条目补。
  Future<void> _migrateMemorials(String fromId, String toId) async {
    final local = _memorials.remove(fromId);
    if (local != null && local.isNotEmpty) {
      final target = _memorials.putIfAbsent(toId, () => <MemorialEntry>[]);
      for (final entry in local) {
        if (target.every((item) => item.id != entry.id)) target.add(entry);
      }
    }
    if (_backendReady) {
      try {
        final rows = await _backend.getAnniversaries(fromId);
        for (final row in rows) {
          await _backend.editAnniversary(
            anniversaryId: row.anniversaryId,
            deviceId: toId,
            title: row.title,
            content: row.content,
            imageContent: row.imageContent,
            date: row.date ?? DateTime.now(),
          );
        }
        _logInteraction('纪念日 ↻ 后端 ${rows.length} 条从 $fromId 改挂到 $toId');
      } on Object catch (error) {
        _logInteraction('纪念日 ✗ 后端从 $fromId 改挂到 $toId 失败：$error');
      }
    }
    await _persistMemorials();
    notifyListeners();
  }

  /// 进编辑页时按 `anniversaryId` 现拉一条自定义纪念日的详情
  /// （`/Client/UserProduct/getProductAnniversaryDetail`）。编辑页的标题、日期、启停
  /// 和「类型二选一」的回填都以它为准，不用进页前列表里那一行。拉到后顺手换掉列表里的
  /// 同一条。没接后端时返回 null，页面沿用路由带进来的条目；查不到这条时抛错，由页面
  /// 显示失败和重试。
  Future<MemorialEntry?> loadMemorialDetail(String deviceId, int id) async {
    if (!_backendReady) return null;
    final row = await _backend.getAnniversaryDetail(id);
    if (row == null) {
      throw const ApiException('ANNIVERSARY_NOT_FOUND', '没有找到这条纪念日，可能已被删除');
    }
    final entry = _memorialFromBackend(row);
    final entries = _memorials[deviceId];
    final index = entries?.indexWhere((item) => item.id == id) ?? -1;
    if (index >= 0) {
      entries![index] = entry;
      await _persistMemorials();
      notifyListeners();
    }
    return entry;
  }

  /// 把一条自定义纪念日写进后端，返回换上后端 id、图片换成 URL 之后的条目。
  Future<MemorialEntry> _saveMemorialOnBackend(
    String deviceId,
    MemorialEntry entry, {
    required bool isNew,
  }) async {
    // 纪念日接口直接吃涂鸦 deviceId。以前这里先按 deviceId 去 getUserProductList
    // 换后端的 userProductId（查不到还会 addUserProduct 建一条），那几个用户产品
    // 接口已经下线，保存在第一步就 404 了。
    _requireBackendSession();
    var content = entry.content.trim();
    if (entry.type == MemorialContentType.image &&
        content.isNotEmpty &&
        !_isRemoteUrl(content)) {
      content = await _backend.uploadFile(content);
    }
    final imageContent = entry.type == MemorialContentType.image;
    final date = entry.date ?? DateTime.now();
    final id = isNew
        ? await _backend.addAnniversary(
            deviceId: deviceId,
            title: entry.title,
            content: content,
            imageContent: imageContent,
            date: date,
          )
        : entry.id;
    if (!isNew) {
      await _backend.editAnniversary(
        anniversaryId: id,
        deviceId: deviceId,
        title: entry.title,
        content: content,
        imageContent: imageContent,
        date: date,
      );
    }
    // 启用/停用是后端单独的一个接口，新增和编辑的入参里没有这个字段。
    await _backend.setAnniversaryEnabled(<int>[id], entry.enabled);
    return entry.copyWith(id: id, content: content);
  }

  static MemorialEntry _memorialFromBackend(BackendAnniversary row) =>
      MemorialEntry(
        id: row.anniversaryId,
        date: row.date,
        type: row.imageContent
            ? MemorialContentType.image
            : MemorialContentType.text,
        content: row.content,
        enabled: row.enabled,
        title: row.title,
      );

  static bool _isRemoteUrl(String value) =>
      value.startsWith('http://') || value.startsWith('https://');

  /// An id for a new entry. Milliseconds are unique enough for a per-device
  /// list of at most ten, and stay inside the frame's unsigned 32 bits.
  int nextMemorialId(String deviceId) {
    final used = (_memorials[deviceId] ?? const <MemorialEntry>[])
        .map((item) => item.id)
        .toSet();
    var id = DateTime.now().millisecondsSinceEpoch % 0xFFFFFFFF;
    while (used.contains(id) || id == 0) {
      id = (id + 1) % 0xFFFFFFFF;
    }
    return id;
  }

  /// `del_photo` (155): removes one file from the device gallery by name.
  Future<ActionResult> deleteDevicePhoto(String deviceId, String fileName) =>
      _guard(() async {
        await _publishRawDp(deviceId, 'del_photo', ascii.encode(fileName));
        return ActionResult(true, '已通知设备删除 $fileName');
      });

  /// 删除设备上的所有照片：DP156 `del_all_photos` = true（`docs/app_DP_问题修正说明.md` §3）。
  ///
  /// 设备**没有主动完成回执**，删除是异步的，所以下发后等 [deleteAllConfirmDelay] 用 DP160
  /// 主动查 `del_all:`，设备答 `del_all::ok` 表示相册目录已空；没确认就再查一次。
  /// 两次都没确认时仍算「已下发」，只是消息里写明暂未确认（`code: 'unconfirmed'`）。
  Future<ActionResult> deleteAllDevicePhotos(String deviceId) =>
      _guard(() async {
        final dpId = TuyaConfig.dp['del_all_photos'];
        final queryDp = TuyaConfig.dp['op_result'];
        if (dpId == null || queryDp == null) {
          throw const TuyaException('unsupported_dp', '当前产品未提供清空照片功能点');
        }
        await _publishDps(deviceId, <int, Object>{dpId: true});
        for (var attempt = 0; attempt < 2; attempt++) {
          await Future<void>.delayed(deleteAllConfirmDelay);
          final cleared = await _publishAwaitingReceipt(
            deviceId,
            <int, Object>{queryDp: 'del_all:'},
            receiptPrefix: 'del_all::',
            timeout: deleteAllQueryTimeout,
          );
          if (cleared == true) {
            return const ActionResult(true, '设备照片已全部删除');
          }
        }
        return const ActionResult(
          true,
          '已通知设备删除所有照片，暂未确认删除完成',
          code: 'unconfirmed',
        );
      });

  /// 下发 DP156 之后多久去查一次（说明建议 3~5 秒）。测试里可以改短。
  @visibleForTesting
  static Duration deleteAllConfirmDelay = const Duration(seconds: 4);

  /// DP160 查询等应答的上限。
  @visibleForTesting
  static Duration deleteAllQueryTimeout = const Duration(seconds: 5);

  /// `pin_photo` (157): the device shows this file first.
  Future<ActionResult> pinDevicePhoto(String deviceId, String fileName) =>
      _guard(() async {
        await _publishRawDp(deviceId, 'pin_photo', ascii.encode(fileName));
        return ActionResult(true, '已置顶 $fileName');
      });

  Future<void> _publishFixedMemorial(
    String deviceId,
    MemorialEntry entry,
  ) async {
    final identifier = entry.kind == MemorialKind.birthday
        ? 'memorial_birthday'
        : 'memorial_wedding';
    await _publishRawDp(
      deviceId,
      identifier,
      TuyaMemorialCodec.encodeFixedDate(entry.enabled ? entry.date : null),
    );
  }

  Future<void> _publishMemorialFrame(String deviceId, List<int> frame) =>
      _publishRawDp(deviceId, 'memorial_set', frame);

  Future<void> _publishRawDp(
    String deviceId,
    String identifier,
    List<int> bytes,
  ) async {
    final dpId = TuyaConfig.dp[identifier];
    if (dpId == null) {
      throw TuyaException('unsupported_dp', '当前产品未提供该功能点：$identifier');
    }
    await _publishDps(deviceId, <int, Object>{
      dpId: TuyaMemorialCodec.encodeRaw(bytes),
    });
  }

  /// 定制动画上传一张图：**先传后端，再经 DP 142 `dl_url` 通知设备去下载**。
  ///
  /// ⚠️ 2026-09-14 之前这里只传了后端、刷新了列表就返回「图片已上传」，**一条 DP 都没发**
  /// ——设备根本不知道有新图，联调日志里也看不到任何下发（产品反馈）。当时的理由是
  /// 142 的协议还没给；09-12 那版功能点表已经写明格式
  /// `url_len(1B) + url + name_len(1B) + name`，见 [TuyaGalleryCodec.downloadFrame]。
  ///
  /// 帧里的 name 与删除（155）、置顶（157）发的是同一个文件名（[BackendImage.fileNameOf]），
  /// 设备按它存、按它删、按它置顶。
  Future<ActionResult> addAnimation(
    String deviceId, {
    required String name,
    required String path,
  }) => _guard(() async {
    if (_backend.enabled) {
      _requireBackendSession();
      final before = <String>{
        for (final item
            in _backendAnimations[deviceId] ?? const <AnimationAsset>[])
          item.id,
      };
      final uploadedUrl = await _backend.uploadImage(
        deviceId: deviceId,
        filePath: path,
      );
      await _refreshBackendImages(deviceId);
      // 接口按 swagger 会回 `{name, url}`；万一没回，退到列表里新多出来的那一张。
      final url = (uploadedUrl?.trim().isNotEmpty ?? false)
          ? uploadedUrl!.trim()
          : _newestBackendImageUrl(deviceId, before);
      if (url == null || url.isEmpty) {
        _logInteraction('自定义图片 ✗ 图片已上传，但拿不到图片地址，DP142 dl_url 未下发');
        throw const ApiException(
          'UPLOAD_URL_MISSING',
          '图片已上传，但接口没有返回图片地址，未能通知设备下载',
        );
      }
      final fileName = BackendImage.fileNameOf(url);
      // 下发那一行打的是十六进制帧，人读不了；先把帧里装了什么摆出来。
      _logInteraction('自定义图片 DP142 dl_url：name=$fileName url=$url');
      await _publishRawDp(
        deviceId,
        'dl_url',
        TuyaGalleryCodec.downloadFrame(url: url, name: fileName),
      );
      return const ActionResult(true, '图片已上传，已通知设备下载');
    }
    final asset = AnimationAsset(
      id: '${DateTime.now().microsecondsSinceEpoch}',
      name: name,
      path: path,
      createdAt: DateTime.now(),
    );
    _animations.insert(0, asset);
    await _repository.uploadAnimation(deviceId, asset);
    final index = _animations.indexWhere((item) => item.id == asset.id);
    if (index >= 0) _animations[index] = asset.copyWith(synced: true);
    return const ActionResult(true, '图片已上传并同步');
  });

  /// 上传前没有、上传后多出来的那一张（id 最大的）的地址。上传接口没回地址时兜底用。
  String? _newestBackendImageUrl(String deviceId, Set<String> before) {
    AnimationAsset? newest;
    for (final item
        in _backendAnimations[deviceId] ?? const <AnimationAsset>[]) {
      if (before.contains(item.id)) continue;
      if (newest == null ||
          (int.tryParse(item.id) ?? 0) > (int.tryParse(newest.id) ?? 0)) {
        newest = item;
      }
    }
    return newest?.path;
  }

  void pinAnimation(String id) {
    final index = _animations.indexWhere((item) => item.id == id);
    if (index <= 0) return;
    final item = _animations.removeAt(index);
    _animations.insert(0, item);
    notifyListeners();
  }

  Future<ActionResult> deleteAnimation(String deviceId, String id) =>
      _guard(() async {
        if (_backend.enabled) {
          final imageId = int.tryParse(id);
          if (imageId == null) {
            throw const ApiException('IMAGE_ID_INVALID', '图片编号无效，无法删除');
          }
          await _backend.deleteImages(<int>[imageId]);
          _backendAnimations[deviceId]?.removeWhere((item) => item.id == id);
        } else {
          _animations.removeWhere((item) => item.id == id);
        }
        return const ActionResult(true, '图片已删除');
      });

  Future<void> refreshAnimations(String deviceId) async {
    if (!_backend.enabled || !_backend.hasSession) return;
    await _refreshBackendImages(deviceId);
  }

  Future<ActionResult> createShareLink(String id) => _guard(() async {
    final link = await _repository.createShareLink(id);
    return ActionResult(true, link);
  });

  /// 问云端有没有待升级的固件，没有时返回 null。
  ///
  /// OTA 不是功能点：2026-09-03 的表里只有 148 `firmware_version` 和 149
  /// `hardware_version` 两个只读版本号，升级本身走涂鸦 SDK 的 OTA 接口
  /// （Android `newOTAServiceInstance` 的 `getFirmwareUpgradeInfo`/`startFirmwareUpgrade`，
  /// iOS `checkFirmwareUpgrade`/`startFirmwareUpgrade:`），由原生桥接封装。App 自始至
  /// 终不和设备直接说话：问版本、发起升级、收进度，三步都是对着 SDK。
  Future<FirmwareUpdate?> checkFirmware(String id) async {
    _requireDeviceOnline(id);
    final FirmwareUpdate? update;
    // 手动入口始终发起新查询。旧的静默结果不能覆盖后来的检查或升级结果。
    final request = _repository.checkFirmware(id);
    _firmwareQueries[id] = request;
    try {
      update = await request;
      if (!identical(_firmwareQueries[id], request)) return null;
    } catch (error) {
      OtaDebugLog.app('检查固件失败：${_otaError(error)}', deviceId: id);
      rethrow;
    } finally {
      if (identical(_firmwareQueries[id], request)) _firmwareQueries.remove(id);
    }
    OtaDebugLog.app(
      update == null
          ? '检查固件：无新版本'
          : '检查固件：version=${update.version} current=${update.currentVersion} '
                'component=${update.componentType} upgradeType=${update.upgradeType.name} '
                'inProgress=${update.inProgress} 设备列表版本=${deviceById(id)?.firmwareVersion}',
      deviceId: id,
    );
    _requireDeviceOnline(id);
    _rememberFirmwareUpdate(id, update);
    // SDK 说这台正在升级（App 被关掉重开、或断网时 App 这边已经放弃了）：设备页、
    // 「其他设置」页的静默检查和升级入口都走这里，查到就直接接回，那一行马上显示进度。
    if (update != null && update.inProgress && _otaAttachable(id, update)) {
      unawaited(_reattachOta(id, update));
    }
    return update;
  }

  /// 静默查一次新版本，只为了让小红点亮起来。
  ///
  /// 页面一打开就跑，所以失败必须无声：设备离线、涂鸦后台没开通 OTA 能力、网络
  /// 不通都会让 `getOtaInfo` 报错，但用户此刻并没有要求检查固件，弹一个红色
  /// toast 只会像是页面自己坏了。真正需要交代结果的是用户点「固件版本更新」
  /// 那一次，那条路径仍然照常报错。
  Future<void> refreshFirmwareUpdate(String id) async {
    final progress = _otaProgress[id];
    if (progress != null &&
        progress.status == OtaStatus.running &&
        !progress.verifyingVersion &&
        !otaStalled(id)) {
      return;
    }
    try {
      await (_firmwareQueries[id] ?? checkFirmware(id));
    } catch (_) {
      // 查不到就当作「这次没查到新版本」，保留上一次的结论。
    }
  }

  /// 这台设备是不是正在走升级入口（入口那一行转圈）。
  bool isCheckingFirmware(String deviceId) =>
      _firmwareChecking.contains(deviceId);

  /// 由 `runFirmwareUpgrade` 进出时各调一次。
  void setCheckingFirmware(String deviceId, bool checking) {
    final changed = checking
        ? _firmwareChecking.add(deviceId)
        : _firmwareChecking.remove(deviceId);
    if (changed) notifyListeners();
  }

  /// 这台设备有没有待装的新固件（小红点）。
  bool hasFirmwareUpdate(String deviceId) =>
      isDeviceOnline(deviceId) &&
      _availableFirmware.containsKey(deviceId) &&
      _availableFirmware[deviceId]?.inProgress != true;

  /// 待装的新固件，没有新版本时为 null。
  FirmwareUpdate? availableFirmwareFor(String deviceId) =>
      _availableFirmware[deviceId];

  /// 记下（或抹掉）一台设备的待升级固件。
  ///
  /// 涂鸦在设备已是最新时可能回 null、空串，也可能把当前版本原样回来，三种都
  /// 是「没有新版本」；只有确实不同的版本号才点亮小红点。比较的基准优先用同一
  /// 条 OTA 记录里的当前版本，取不到才退回设备列表里的固件版本。
  void _rememberFirmwareUpdate(String id, FirmwareUpdate? update) {
    final current = update?.currentVersion ?? deviceById(id)?.firmwareVersion;
    final version = update?.version ?? '';
    final next = version.isEmpty || version == current ? null : update;
    if (next == null) {
      if (_availableFirmware.remove(id) == null) return;
    } else {
      final known = _availableFirmware[id];
      // 同一版本从「待装」变成「升级中」也要记下：红点和提醒都按 inProgress 区分。
      if (known?.version == next.version &&
          known?.inProgress == next.inProgress) {
        return;
      }
      _availableFirmware[id] = next;
    }
    notifyListeners();
  }

  /// 发起固件升级。
  ///
  /// 只负责"发起"：涂鸦的 `startOta` 返回时设备才刚开始下载，之后的进度和最终
  /// 结果都从 [otaUpdates] 回来。版本号因此不在这里改写，而是等 success 事件
  /// ——否则设备还在烧录，界面就已经显示新版本了。
  Future<ActionResult> upgradeFirmware(
    String id,
    String version,
  ) => _guard(() async {
    _requireDeviceOnline(id);
    if (_otaProgress[id]?.status == OtaStatus.running) {
      return const ActionResult(true, '升级正在进行，请查看当前进度');
    }
    final epoch = _sessionEpoch;
    OtaDebugLog.app(
      '发起升级 → 目标 $version component=${_availableFirmware[id]?.componentType} '
      '当前 ${deviceById(id)?.firmwareVersion}',
      deviceId: id,
    );
    _firmwareQueries.remove(id);
    _reportedOtaVersion.remove(id);
    _otaVerificationStartedAt.remove(id);
    _otaInterruptedAt.remove(id);
    _clearOtaLate(id);
    _pendingOtaVersion[id] = version;
    _otaBaselineRead[id] = _captureOtaBaseline(id);
    if (DebugLogGate.enabled) {
      _otaTiming[id] =
          OtaTimingTrace(
            attempt: ++_otaAttempt,
            clock: _otaNow,
            emit: (line) => _otaTimingEmit(id, line),
          )..mark(
            'start',
            detail:
                'component=${_availableFirmware[id]?.componentType ?? "unknown"}',
          );
    }
    _otaProgress[id] = OtaProgress(
      deviceId: id,
      status: OtaStatus.running,
      percent: 0,
    );
    _otaUpdatedAt[id] = _otaNow();
    final timing = _otaTiming[id];
    // 在原生调用之前建好本次状态，避免即时进度/失败被 startOta 的返回覆盖。
    try {
      await _repository
          .startFirmwareUpgrade(
            id,
            targetVersion: version,
            componentType: _availableFirmware[id]?.componentType,
          )
          .timeout(
            const Duration(seconds: 30),
            onTimeout: () {
              // A missing method reply is not proof that the device failed.
              // Show the pending task; SDK events and the stall notice remain active.
              if (identical(_otaTiming[id], timing)) {
                timing?.mark('start_reply_timeout');
              }
              _logInteraction('OTA 启动确认暂未返回，继续等待真实升级状态');
            },
          );
    } catch (error) {
      OtaDebugLog.app('startFirmwareUpgrade 报错：${_otaError(error)}', deviceId: id);
      if (epoch == _sessionEpoch) {
        if (error is TuyaException && error.code == 'firmware_changed') {
          _availableFirmware.remove(id);
        }
        _applyOtaProgress(
          OtaProgress(
            deviceId: id,
            status: OtaStatus.failed,
            message: error is TuyaException ? error.message : '固件升级未能开始，请稍后重试。',
          ),
          definitiveFailure:
              error is TuyaException &&
              _definitiveOtaCodes.contains(error.code),
        );
        // 进度可能先于启动方法答复到达，核验中仍应展示进度，而不是额外弹失败。
        if (_otaProgress[id]?.verifyingVersion == true ||
            _otaProgress[id]?.status == OtaStatus.success) {
          return const ActionResult(true, '正在确认升级结果');
        }
      }
      rethrow;
    }
    if (epoch != _sessionEpoch) {
      return const ActionResult(false, '会话已变化，请重新检查设备升级');
    }
    final progress = _otaProgress[id];
    OtaDebugLog.app(
      'startFirmwareUpgrade 返回，当前 ${_otaDescribe(progress)}',
      deviceId: id,
    );
    if (progress?.status == OtaStatus.failed) {
      return ActionResult(false, progress?.message ?? '固件升级未能开始');
    }
    return const ActionResult(true, '升级已开始，请保持设备通电并留在网络中');
  });

  /// 某台设备最近一次的升级进度，没有发起过升级时为 null。
  OtaProgress? otaProgressFor(String deviceId) => _otaProgress[deviceId];

  void _otaTimingEmit(String deviceId, String line) {
    DebugLogGate.log(line);
    OtaDebugLog.app(line, deviceId: deviceId);
  }

  static String _otaError(Object error) => error is TuyaException
      ? 'code=${error.code} message=${error.message}'
      : '$error';

  static String _otaDescribe(OtaProgress? progress) => progress == null
      ? '无进度'
      : 'status=${progress.status.name} percent=${progress.percent} '
            'stage=${progress.stage?.name} display=${progress.displayStage.name} '
            'verifying=${progress.verifyingVersion} code=${progress.code} '
            'message=${progress.message}';

  /// 明确的发起/预检拒绝：设备没有开始这次升级，直接按失败收尾，不进入版本核验。
  static const Set<String> _definitiveOtaCodes = <String>{
    'firmware_changed',
    'firmware_component_missing',
    'ota_precheck_failed',
    'ota_start_failed',
    '5005',
  };

  /// 重新打开升级进度时调：安装中 / 核验中马上现读一次 SDK 当前版本，不等下一条事件；
  /// 核验已到点的顺带收尾（[checkOtaVerificationDeadline]）。
  void refreshOtaResult(String deviceId) {
    checkOtaVerificationDeadline(deviceId);
    _scheduleOtaProbe(deviceId);
  }

  /// 进度弹层每秒已有一拍。仅前台安装 / 核验时补读本机模型，不再发云端请求。
  void pollVisibleOtaResult(String deviceId) {
    checkOtaVerificationDeadline(deviceId);
    if (_onlinePoll == null ||
        _otaProgress[deviceId]?.status != OtaStatus.running ||
        otaStalled(deviceId) ||
        _otaProbing.contains(deviceId)) {
      return;
    }
    _scheduleOtaProbe(deviceId);
  }

  /// 记下发起前的版本基线：先放设备字段（同步），再补 SDK 当前模型的版本DP/verSw。
  Future<bool> _captureOtaBaseline(String id) async {
    final current = deviceById(id)?.firmwareVersion;
    final baseline = <String>{if (current != null) _bareOtaVersion(current)};
    _otaBaseline[id] = baseline;
    try {
      final versions = await _repository.firmwareVersions(id);
      baseline.addAll(versions.map(_bareOtaVersion));
      return true;
    } catch (_) {
      return false;
    }
  }

  static String _bareOtaVersion(String version) =>
      version.trim().replaceFirst(RegExp('^[Vv]'), '');

  /// [version] 能不能证明这台设备装上了 [target]：去掉 V 后相等，且发起前没有来源已经是它。
  bool _otaVersionConfirms(String deviceId, String version, String target) {
    final bare = _bareOtaVersion(version);
    return bare.isNotEmpty &&
        bare == _bareOtaVersion(target) &&
        !(_otaBaseline[deviceId]?.contains(bare) ?? false);
  }

  /// 多久没有新的进度事件就认为这次升级已经断了。
  ///
  /// 涂鸦不保证一定回终态：设备掉电、掉线或固件包校验失败时，`onProgress`
  /// 之后可能什么都不再来。没有这条判断的话，界面会永远停在「升级中 42%」，
  /// 用户既看不出出了问题，也没法重试——只能杀掉 App。
  static const Duration otaStallTimeout = Duration(minutes: 10);
  static const Duration otaPreparationTimeout = Duration(minutes: 2);

  /// 「正在确认升级结果」最长多久（2026-11-19 产品：最多 3 分钟要出结果）。从首次进入
  /// 核验算，重复报错 / 进度不重置；到点由 [checkOtaVerificationDeadline] 收尾。
  static const Duration otaVerificationTimeout = Duration(minutes: 3);

  /// 核验到点、设备在线且读到的版本全是升级前的：按升级失败收尾时带的错误码。
  static const String otaVerificationUnchangedCode = 'verification_unchanged';

  /// 核验到点、读不到可下结论的版本（离线 / 读失败 / 版本有变但不是目标）：升级超时。
  static const String otaVerificationTimeoutCode = 'verification_timeout';

  /// 这台设备的升级是不是卡住了（仍处于 running，但已经 [otaStallTimeout]
  /// 没有任何事件）。核验中到点后、收尾完成前的那一下也算。
  bool otaStalled(String deviceId) {
    if (_otaProgress[deviceId]?.status != OtaStatus.running) return false;
    final verificationAt = _otaVerificationStartedAt[deviceId];
    if (verificationAt != null) {
      return _otaNow().difference(verificationAt) >= otaVerificationTimeout;
    }
    final at = _otaUpdatedAt[deviceId];
    if (at == null) return false;
    final timeout = _otaProgress[deviceId]?.displayStage == OtaStage.preparing
        ? otaPreparationTimeout
        : otaStallTimeout;
    return _otaNow().difference(at) >= timeout;
  }

  bool _otaVerificationExpired(String id) {
    final at = _otaVerificationStartedAt[id];
    return at != null &&
        _otaProgress[id]?.status == OtaStatus.running &&
        _otaNow().difference(at) >= otaVerificationTimeout;
  }

  /// 核验满 [otaVerificationTimeout] 就收尾：最后现读一次设备版本，再给结论——
  ///
  /// - 是本次目标版本 → 升级完成；
  /// - 设备在线、读到的版本全是升级前的 → 升级失败（[otaVerificationUnchangedCode]）；
  /// - 其余（离线、读不到、发起前没拿到版本基线）→ 升级超时（[OtaStatus.timedOut]）。
  ///
  /// 前台在线轮询每拍（3 秒）、回前台、进度弹层每秒、重新打开升级入口时调；没到点
  /// 什么也不做。收尾后目标版本留在 [_otaLateTarget]，晚到的真实版本仍转成功。
  void checkOtaVerificationDeadline(String id) {
    if (!_otaVerificationExpired(id) || !_otaConcluding.add(id)) return;
    unawaited(_concludeOtaVerification(id, _sessionEpoch));
  }

  Future<void> _concludeOtaVerification(String id, int epoch) async {
    try {
      final target = _pendingOtaVersion[id];
      if (target == null) return;
      List<String>? versions;
      final baselineRead = _otaBaselineRead[id];
      // 发起前没读到版本基线：分不清读到的是不是升级前就有的，不拿它判成功或失败。
      if (baselineRead != null && await baselineRead) {
        try {
          versions = await _repository.firmwareVersions(id);
        } catch (error) {
          OtaDebugLog.app('核验到点现读 SDK 版本失败：${_otaError(error)}', deviceId: id);
        }
      }
      if (epoch != _sessionEpoch ||
          _pendingOtaVersion[id] != target ||
          !_otaVerificationExpired(id)) {
        return;
      }
      final online = isDeviceOnline(id);
      OtaDebugLog.app(
        '核验到点现读 SDK 版本 $versions，目标 $target，'
        '发起前基线 ${_otaBaseline[id]}，online=$online',
        deviceId: id,
      );
      if (versions != null &&
          versions.any((version) => _otaVersionConfirms(id, version, target))) {
        _otaTiming[id]?.mark('target_version_match');
        _logInteraction('OTA 核验到点 ← SDK 当前设备版本 = 目标版本，按升级完成处理');
        _applyOtaProgress(OtaProgress(deviceId: id, status: OtaStatus.success));
        return;
      }
      final baseline = _otaBaseline[id] ?? const <String>{};
      final unchanged =
          online &&
          versions != null &&
          versions.isNotEmpty &&
          versions.every((version) => baseline.contains(_bareOtaVersion(version)));
      final previous = _otaProgress[id];
      final current = unchanged
          ? deviceById(id)?.firmwareVersion ?? versions!.first
          : null;
      final result = unchanged
          ? OtaProgress(
              deviceId: id,
              status: OtaStatus.failed,
              percent: previous?.percent,
              stage: previous?.stage,
              code: otaVerificationUnchangedCode,
              message: current == null
                  ? '设备版本未变化，本次升级未生效，可重新升级。'
                  : '设备当前仍为 V${_bareOtaVersion(current)}，本次升级未生效，可重新升级。',
            )
          : OtaProgress(
              deviceId: id,
              status: OtaStatus.timedOut,
              percent: previous?.percent,
              stage: previous?.stage,
              code: otaVerificationTimeoutCode,
              message:
                  '${otaVerificationTimeout.inMinutes} 分钟内未收到设备确认，'
                  '请检查设备电源和网络后重新检查。',
            );
      _otaTiming.remove(id)?.mark('result_${result.status.name}');
      _otaProgress[id] = result;
      _otaUpdatedAt[id] = _otaNow();
      _otaVerificationStartedAt.remove(id);
      _reportedOtaVersion.remove(id);
      _otaProbeAgain.remove(id);
      _otaInterruptedAt.remove(id);
      _pendingOtaVersion.remove(id);
      // 版本基线（_otaBaseline / _otaBaselineRead）留着，晚到的真实版本靠它防巧合。
      _otaLateTarget[id] = target;
      _otaConcludedAt[id] = _otaNow();
      _otaConclusionNotices.add(id);
      _logInteraction(
        unchanged
            ? 'OTA ✗ 核验到点：设备在线、版本仍为升级前，按升级失败处理'
            : 'OTA 核验到点：${otaVerificationTimeout.inMinutes} 分钟未确认设备版本，按升级超时处理',
      );
      notifyListeners();
    } finally {
      if (epoch == _sessionEpoch) _otaConcluding.remove(id);
    }
  }

  /// 核验到点收尾后，晚到的真实版本还要不要看（[otaResumeWindow] 内）。
  bool _otaLateWanted(String id) {
    final at = _otaConcludedAt[id];
    final status = _otaProgress[id]?.status;
    return at != null &&
        _otaLateTarget.containsKey(id) &&
        (status == OtaStatus.timedOut || status == OtaStatus.failed) &&
        _otaNow().difference(at) < otaResumeWindow;
  }

  /// 收尾后设备真的装好了：转「升级完成」，版本号写成目标、熄红点。不另外弹窗。
  void _resolveLateOta(String id, String evidence) {
    final target = _otaLateTarget[id];
    if (target == null) return;
    _logInteraction('OTA 晚到确认 ← $evidence = 目标版本，按升级完成处理');
    _clearOtaLate(id);
    _otaBaseline.remove(id);
    _otaBaselineRead.remove(id);
    _availableFirmware.remove(id);
    _otaProgress[id] = OtaProgress(deviceId: id, status: OtaStatus.success);
    _otaUpdatedAt[id] = _otaNow();
    _replaceDevice(id, (device) => device.copyWith(firmwareVersion: target));
  }

  void _clearOtaLate(String id) {
    _otaLateTarget.remove(id);
    _otaConcludedAt.remove(id);
    _otaConclusionNotices.remove(id);
  }

  /// 这台设备的升级是不是「正在确认」满 [otaVerificationTimeout] 收尾出来的结论（升级超时，
  /// 或设备在线版本未变的失败）。进度弹层据此给「重新检查 / 重新升级」，升级提醒据此不自动弹。
  bool otaVerificationConcluded(String deviceId) {
    final ota = _otaProgress[deviceId];
    return ota?.status == OtaStatus.timedOut ||
        (ota?.status == OtaStatus.failed &&
            ota?.code == otaVerificationUnchangedCode);
  }

  /// 取走刚到点收尾（升级超时 / 版本未变的失败）的设备，取一次就清掉。提醒宿主据此
  /// 在用户停在该设备页、进度弹层没开着时弹一条轻提示。
  List<String> takeOtaConclusionNotices() {
    if (_otaConclusionNotices.isEmpty) return const <String>[];
    final ids = _otaConclusionNotices.toList(growable: false);
    _otaConclusionNotices.clear();
    return ids;
  }

  /// 丢掉本地记着的升级状态，让界面回到「可以重新检查」。
  ///
  /// 只动 App 这边：设备那头是不是真的还在升级，只有它自己知道。
  void clearOtaProgress(String deviceId) {
    OtaDebugLog.app('本地清除升级状态（${_otaDescribe(_otaProgress[deviceId])}）', deviceId: deviceId);
    _otaInterruptedAt.remove(deviceId);
    _otaResumeCheckedAt.remove(deviceId);
    _clearOtaLate(deviceId);
    if (_otaProgress.remove(deviceId) == null) return;
    _otaTiming.remove(deviceId)?.mark('local_clear');
    _otaUpdatedAt.remove(deviceId);
    _otaVerificationStartedAt.remove(deviceId);
    _pendingOtaVersion.remove(deviceId);
    _reportedOtaVersion.remove(deviceId);
    _otaBaseline.remove(deviceId);
    _otaBaselineRead.remove(deviceId);
    _otaProbeAgain.remove(deviceId);
    notifyListeners();
  }

  // ── 中断后接回升级（2026-10-23 产品：关 App、息屏、断网恢复后 OTA 要继续）──
  //
  // 设备是对接涂鸦 SDK 的 Wi-Fi 设备，手机这边断了，设备自己照样下载、安装。App 要做的
  // 只是「重新问 SDK → 还在升级就挂回监听」，**绝不重新下发升级**（原生层对 2/5 只挂监听）。

  /// SDK 失败/超时收尾后，多久之内还会尝试接回。
  static const Duration otaResumeWindow = Duration(minutes: 120);

  /// 前台轮询里为同一台设备问 SDK 的最短间隔。回前台那一次不受它限制。
  static const Duration otaResumeCheckInterval = Duration(seconds: 10);

  /// 回前台 / 网络恢复（前台轮询）时，哪些设备值得重新问 SDK。
  ///
  /// - SDK 失败/超时收尾、还在 [otaResumeWindow] 内的；
  /// - 进行中但已在核验结果（SDK 先放弃了）或停滞的；
  /// - [afterBackground] 时 iOS 上所有进行中的：iOS 挂起期间回调会丢、3 秒查询的计时器也停着
  ///   （2026-12-02 起 iOS 同 Android 每 3 秒查询），回来再问一次并重开查询。Android 进程不挂起，不必重挂。
  bool _otaResumeWanted(String id, {required bool afterBackground}) {
    final local = _otaProgress[id];
    if (local == null) return false;
    switch (local.status) {
      case OtaStatus.success:
      case OtaStatus.timedOut:
        return false;
      case OtaStatus.failed:
        final at = _otaInterruptedAt[id];
        return at != null && _otaNow().difference(at) < otaResumeWindow;
      case OtaStatus.running:
        return local.verifyingVersion ||
            otaStalled(id) ||
            (afterBackground && defaultTargetPlatform == TargetPlatform.iOS);
    }
  }

  /// SDK 报这台在升级 [update] 时，App 这边要不要接回：本地没有进行中的、或本地那份
  /// 已经断了（失败、核验中、停滞）。刚确认装好同一版本的不接（云端状态可能滞后）。
  bool _otaAttachable(String id, FirmwareUpdate update) {
    final local = _otaProgress[id];
    if (local == null ||
        local.status == OtaStatus.failed ||
        local.status == OtaStatus.timedOut) {
      return true;
    }
    if (local.status == OtaStatus.success) {
      final current = deviceById(id)?.firmwareVersion;
      return current == null ||
          _bareOtaVersion(current) != _bareOtaVersion(update.version);
    }
    return local.verifyingVersion || otaStalled(id);
  }

  /// 回前台（[afterBackground]）或前台轮询时，对需要的设备重新问 SDK 并接回。
  void _resumeOtaTasks({required bool afterBackground}) {
    final now = _otaNow();
    for (final id in _otaProgress.keys.toList()) {
      if (!_otaResumeWanted(id, afterBackground: afterBackground)) continue;
      final checkedAt = _otaResumeCheckedAt[id];
      if (!afterBackground &&
          checkedAt != null &&
          now.difference(checkedAt) < otaResumeCheckInterval) {
        continue;
      }
      unawaited(_resumeOtaTask(id, afterBackground: afterBackground));
    }
  }

  Future<void> _resumeOtaTask(
    String id, {
    required bool afterBackground,
  }) async {
    if (!authenticated || !isDeviceOnline(id) || !_otaResuming.add(id)) {
      return;
    }
    final epoch = _sessionEpoch;
    _otaResumeCheckedAt[id] = _otaNow();
    try {
      final FirmwareUpdate? update;
      try {
        update = await _repository.checkFirmware(id);
      } catch (_) {
        // 多半还没网：不提示、不改状态，等下一拍再问。
        return;
      }
      if (epoch != _sessionEpoch ||
          !_otaResumeWanted(id, afterBackground: afterBackground)) {
        return;
      }
      _rememberFirmwareUpdate(id, update);
      if (update != null && update.inProgress) {
        if (_otaAttachable(id, update) || afterBackground) {
          await _reattachOta(id, update);
        }
        return;
      }
      // SDK 已经没有可升级的固件了：多半是在 App 收不到回调的时候装好了（iOS 挂起、
      // 断网）。还在等结果的这次转「核验」，现读设备版本，对上目标就完成。
      if (update == null) _verifyOtaAfterResume(id);
    } finally {
      _otaResuming.remove(id);
    }
  }

  /// 挂回 SDK 上那次还在跑的升级：只挂监听、不重新下发（原生层对 2/5 只挂监听）。
  ///
  /// 同一目标版本接着用原来的百分比（只增不减），核验/停滞状态清掉，进度弹层和那一行
  /// 直接接着走。状态在第一个 await 之前就建好，调用方返回时已经是「升级中」。
  Future<void> _reattachOta(String id, FirmwareUpdate update) async {
    final previous = _otaProgress[id];
    final sameTask =
        previous != null &&
        previous.status != OtaStatus.success &&
        _pendingOtaVersion[id] == update.version;
    _otaVerificationStartedAt.remove(id);
    _otaInterruptedAt.remove(id);
    _clearOtaLate(id);
    if (!sameTask) _reportedOtaVersion.remove(id);
    _pendingOtaVersion[id] = update.version;
    if (!sameTask || !_otaBaselineRead.containsKey(id)) {
      _otaBaselineRead[id] = _captureOtaBaseline(id);
    }
    if (DebugLogGate.enabled && !_otaTiming.containsKey(id)) {
      _otaTiming[id] = OtaTimingTrace(
        attempt: ++_otaAttempt,
        clock: _otaNow,
        emit: (line) => _otaTimingEmit(id, line),
      )..mark('start', detail: 'reattach');
    }
    final kept = sameTask ? previous : null;
    _otaProgress[id] = OtaProgress(
      deviceId: id,
      status: OtaStatus.running,
      percent: kept == null ? 0 : kept.percent,
      stage: kept?.stage,
    );
    _otaUpdatedAt[id] = _otaNow();
    _logInteraction('OTA 接回 ← SDK 报告升级仍在进行，重新挂上监听（不重新下发）');
    notifyListeners();
    try {
      await _repository
          .startFirmwareUpgrade(
            id,
            targetVersion: update.version,
            componentType: update.componentType,
          )
          .timeout(const Duration(seconds: 30), onTimeout: () {});
    } catch (error) {
      // 原生层的失败同时会走事件通道收尾；这里只记一笔，不额外弹提示。
      _logInteraction('OTA 接回未成功：$error');
    }
  }

  /// 回来后 SDK 已查不到这次升级：保留目标转核验，现读设备版本判断是否已装好。
  ///
  /// 核验期间任何阶段的目标版本都算数；满 [otaVerificationTimeout] 由
  /// [checkOtaVerificationDeadline] 收尾（同 SDK 报错后的核验，见 [_applyOtaProgress]）。
  void _verifyOtaAfterResume(String id) {
    final local = _otaProgress[id];
    if (local == null ||
        local.status != OtaStatus.running ||
        !(_pendingOtaVersion[id]?.trim().isNotEmpty ?? false)) {
      return;
    }
    if (!local.verifyingVersion) {
      _otaVerificationStartedAt.putIfAbsent(id, _otaNow);
      _otaProgress[id] = OtaProgress(
        deviceId: id,
        status: OtaStatus.running,
        percent: local.percent,
        stage: local.stage,
        verifyingVersion: true,
      );
      _otaTiming[id]?.mark('version_verification');
      _logInteraction('OTA 待核验 ← 回来后 SDK 已无这次升级，现读设备版本核验');
      notifyListeners();
    }
    if (_confirmOtaByPendingReport(id)) return;
    _scheduleOtaProbe(id);
  }

  /// 水位校准下发一步（DP140 = [step]，0~4），并等 DP160 回执 `calib:<对象>:ok/fail`。
  ///
  /// 新编号语义见 [TuyaConfig.calibrationSteps]：采样发生在报文到达的瞬间，页面必须在
  /// 用户做完卡片上的动作、点了按钮之后才调。结果：
  /// - 成功：`success`；
  /// - 设备回 fail：`code: 'calib_fail'`，消息按步骤给（§5.5）；
  /// - 没等到回执：`code: 'receipt_timeout'`；第 4 步（保存）没等到时是
  ///   `code: 'save_unconfirmed'`。
  ///
  /// 第 4 步没等到回执时**设备很可能已经保存**（2026-12-11 iPhone 现场：设备屏显示成功、
  /// App 没收到回执，用户再点一次「完成校准」，设备已退出校准、回 fail，App 就弹了「从第
  /// 1 步重新开始」）。所以第 4 步多等一段并请设备重报 DP160；还是没有就交给页面改用
  /// [confirmWaterLevelCalibration] 再查，**不再重发 4**。
  Future<ActionResult> calibrateWaterLevel(String id, int step) =>
      _guard(() async {
        if (step < 0 || step >= TuyaConfig.calibrationSteps.length) {
          throw TuyaException('unknown_dp', '未知的校准步骤：$step');
        }
        final save = step == TuyaConfig.calibrationSteps.length - 1;
        final ok = await _publishCalibration(
          id,
          TuyaConfig.calibrationSteps[step],
          TuyaConfig.calibrationReceiptObjects[step],
          save: save,
        );
        if (save) return _calibrationSaveResult(ok);
        if (ok == null) {
          return const ActionResult(
            false,
            '未收到设备确认，请确认设备在线后重试',
            code: 'receipt_timeout',
          );
        }
        if (!ok) {
          return ActionResult(false, switch (step) {
            0 => '未能开始校准，请确认设备在线后重试',
            _ => '未检测到加水或操作过快，请确认已加入对应水量并等待 5 秒后重试',
          }, code: 'calib_fail');
        }
        return const ActionResult(true, '已记录');
      });

  /// 第 4 步（保存）没等到回执之后再确认一次：**不重发 4**，只查设备回过的保存结果。
  ///
  /// 先读 SDK 设备模型里的 DP160，再请设备重报一次 DP160 并等 [calibrationReceiptTimeout]。
  /// 结果同 [calibrateWaterLevel] 第 4 步：成功 / `calib_fail` / `save_unconfirmed`。
  Future<ActionResult> confirmWaterLevelCalibration(String id) =>
      _guard(() async {
        final ok = await _confirmCalibrationReceipt(
          id,
          'calib:${TuyaConfig.calibrationReceiptObjects.last}:',
          before: _calibrationSaveBaseline[id],
          grace: calibrationReceiptTimeout,
        );
        return _calibrationSaveResult(ok);
      });

  ActionResult _calibrationSaveResult(bool? ok) => switch (ok) {
    true => const ActionResult(true, '校准完成'),
    false => const ActionResult(
      false,
      '校准数据异常，请从第 1 步重新开始',
      code: 'calib_fail',
    ),
    null => const ActionResult(
      false,
      '还没收到设备的保存结果',
      code: 'save_unconfirmed',
    ),
  };

  /// 每台设备发第 4 步之前 DP160 的值，[confirmWaterLevelCalibration] 用它分辨读到的是不是
  /// 这次保存的结果。
  final Map<String, String?> _calibrationSaveBaseline = <String, String?>{};

  /// 取消校准：DP140 = 5（丢弃暂存），等 `calib:step5:ok`。没等到回执返回
  /// `code: 'receipt_timeout'`，页面提示「未收到设备确认」。
  Future<ActionResult> cancelWaterLevelCalibration(String id) =>
      _guard(() async {
        final ok = await _publishCalibration(
          id,
          TuyaConfig.calibrationCancel,
          TuyaConfig.calibrationCancelReceiptObject,
        );
        if (ok == null) {
          return const ActionResult(false, '未收到设备确认', code: 'receipt_timeout');
        }
        return ActionResult(ok, ok ? '已取消校准' : '设备未能取消校准');
      });

  /// 重新配网（DP150 `re_pairing`，`docs/app_DP_问题修正说明.md` §1）。
  ///
  /// 设备收到后清配网信息、重启并进入配网模式，**本地数据全部保留**；不解绑、不发 141。
  /// 成功没有 ok 回执（设备直接重启离线），被拒时 DP160 回 `re_pairing:trigger:fail`——
  /// 下发后短暂等一下这条失败回执，没等到就按已受理处理。DP150 只写，设备得在线才收得到。
  Future<ActionResult> rePairDevice(String id) => _guard(() async {
    final dpId = TuyaConfig.dp['re_pairing'];
    if (dpId == null) {
      throw const TuyaException('unsupported_dp', '当前产品未提供重新配网功能点');
    }
    _requireDeviceOnline(id);
    final ok = await _publishAwaitingReceipt(
      id,
      <int, Object>{dpId: true},
      receiptPrefix: 're_pairing:trigger:',
      timeout: rePairingRejectWindow,
    );
    if (ok == false) {
      return const ActionResult(
        false,
        '设备拒绝了重新配网，请稍后重试',
        code: 're_pairing_rejected',
      );
    }
    final device = deviceById(id);
    _rePairingFrom = (
      id: id,
      mac: device?.macAddress ?? '',
      productId: device?.productId ?? '',
    );
    _logInteraction(
      '重新配网 → $id 已下发 DP150（uuid/mac ${device?.macAddress ?? '-'}），'
      '配网成功后比对设备 ID',
    );
    return const ActionResult(true, '设备将重启并进入配网');
  });

  /// 下发 DP150 之后等「被拒」回执的时长。成功不会有回执，所以这只是个短窗口。
  @visibleForTesting
  static Duration rePairingRejectWindow = const Duration(seconds: 3);

  /// 校准回执的等待上限（§5.4：5~10 秒）。
  @visibleForTesting
  static Duration calibrationReceiptTimeout = const Duration(seconds: 10);

  /// 第 4 步（保存）等满 [calibrationReceiptTimeout] 还没回执时，请设备重报 DP160 后再等多久。
  @visibleForTesting
  static Duration calibrationSaveGrace = const Duration(seconds: 10);

  /// Tells the planter itself to reset (DP 141) before the SDK unbinds it.
  ///
  /// The SDK's `resetFactory` clears the cloud binding; the DP is what the
  /// firmware acts on, so it goes first — after the unbind the app has no route
  /// to the device.
  ///
  /// [strict] 决定 141 发不出去时怎么办（2026-09-21 产品口径）：
  /// - **恢复出厂**（[factoryResetDevice]）要 strict：141 是设备清掉自己数据（相册、
  ///   纪念日、设置）的唯一途径，发不出去就停下、不解绑——否则页面报「已解绑并清除
  ///   数据」，设备上的数据其实一样没清。离线沿用统一的 `device_offline`（提示「设备已
  ///   离线」并回设备列表）。
  /// - **重新配网**不 strict：设备离线（换了路由器）正是要重新配网的常见原因，拦住
  ///   就配不回来了，所以照旧尽力发、发不出去也继续解绑。
  ///
  /// Still to confirm with firmware: what the device does on receiving 141, and
  /// whether it drops the binding on its own as well.
  Future<void> _publishFactoryReset(String id, {bool strict = false}) async {
    final dpId = TuyaConfig.dp['factory_reset'];
    if (dpId == null) {
      if (!strict) return;
      throw const TuyaException('unsupported_dp', '当前产品未提供恢复出厂功能点，设备未解绑');
    }
    try {
      await _publishDps(id, <int, Object>{dpId: true});
    } on TuyaException catch (error) {
      if (!strict) return;
      if (error.code == 'device_offline') rethrow;
      throw TuyaException(error.code, '恢复出厂指令下发失败，设备未解绑：${error.message}');
    }
  }

  /// 下发 DP140 的一步并等回执：true ok / false fail / null 没等到。
  ///
  /// 推送没到（迟到、漏推）时 SDK 设备模型里的 DP160 照样会更新：等满之后再读一次模型，
  /// 变成了本步的回执也算数。[save]（第 4 步）时还会请设备重报 DP160，再等
  /// [calibrationSaveGrace]。
  Future<bool?> _publishCalibration(
    String id,
    String step,
    String receiptObject, {
    bool save = false,
  }) async {
    final dpId = TuyaConfig.dp['water_level_calib'];
    if (dpId == null) {
      throw const TuyaException('unsupported_dp', '当前产品未提供水位校准功能点');
    }
    final prefix = 'calib:$receiptObject:';
    // 下发前的 DP160：之后从模型读到的值和它不同、又是本步的回执，才是这次的结果。
    final before = await _currentOpResult(id);
    if (save) _calibrationSaveBaseline[id] = before;
    final ok = await _publishAwaitingReceipt(
      id,
      <int, Object>{dpId: step},
      receiptPrefix: prefix,
      timeout: calibrationReceiptTimeout,
    );
    if (ok != null) return ok;
    _logInteraction('校准 $step 未在 ${calibrationReceiptTimeout.inSeconds} 秒内收到回执');
    return _confirmCalibrationReceipt(
      id,
      prefix,
      before: before,
      grace: save ? calibrationSaveGrace : Duration.zero,
    );
  }

  /// 推送没等到时补查本步回执：先读 SDK 设备模型里的 DP160；[grace] 大于 0 时再请设备
  /// 重报 DP160（0x08）、等这段时间的推送，最后再读一次模型。返回 true / false / null。
  Future<bool?> _confirmCalibrationReceipt(
    String id,
    String prefix, {
    required String? before,
    required Duration grace,
  }) async {
    final cached = _freshCalibrationResult(
      await _currentOpResult(id),
      prefix,
      before,
    );
    if (cached != null || grace <= Duration.zero) return cached;
    final dpId = TuyaConfig.dp['op_result'];
    if (dpId == null) return null;
    final receipt = Completer<bool?>();
    final subscription = _opReceipts.stream
        .where(
          (event) => event.deviceId == id && event.receipt.startsWith(prefix),
        )
        .listen((event) {
          if (receipt.isCompleted) return;
          final result = event.receipt.substring(prefix.length).trim();
          receipt.complete(result == 'ok');
        });
    try {
      final query = await _repository
          .queryDps(id, <int>[dpId])
          .catchError(
            (Object error) => <String, Object?>{'ok': false, 'code': '$error'},
          );
      _logInteraction(
        '校准结果 → 请设备重报 DP$dpId：'
        '${query['ok'] == true ? '已发出' : '未发出（${query['code'] ?? '-'}）'}',
      );
      final pushed = await receipt.future.timeout(grace, onTimeout: () => null);
      if (pushed != null) return pushed;
    } finally {
      await subscription.cancel();
    }
    return _freshCalibrationResult(await _currentOpResult(id), prefix, before);
  }

  /// [value] 是这次的本步回执才返回结果（ok → true，其它 → false）；不是本步的、
  /// 和下发前一样的（旧值）、读不到的都返回 null。
  bool? _freshCalibrationResult(String? value, String prefix, String? before) {
    if (value == null || value == before || !value.startsWith(prefix)) {
      return null;
    }
    _logInteraction('校准回执 ← SDK 模型 DP160 $value（推送未到）');
    return value.substring(prefix.length).trim() == 'ok';
  }

  /// SDK 设备模型里当前的 DP160（每次现读，不靠推送）；读不到为 null。
  Future<String?> _currentOpResult(String id) async {
    final dpId = TuyaConfig.dp['op_result'];
    if (dpId == null) return null;
    try {
      final value = (await _repository.rawDps(id))?[dpId];
      final text = value == null ? '' : '$value'.trim();
      return text.isEmpty ? null : text;
    } catch (_) {
      return null;
    }
  }

  /// 设备的 DP160 `op_result` 回执（`<操作>:<对象>:<结果>`），按设备分发。
  final StreamController<({String deviceId, String receipt})> _opReceipts =
      StreamController<({String deviceId, String receipt})>.broadcast();

  /// 下发 [dps]，并等这台设备第一条以 [receiptPrefix] 开头的 DP160 回执。
  ///
  /// 监听在下发**之前**挂上，免得回执比下发调用先回来。返回 true（`…:ok`）、
  /// false（`…:fail` 或其它结果）、null（[timeout] 内没等到）。
  Future<bool?> _publishAwaitingReceipt(
    String deviceId,
    Map<int, Object> dps, {
    required String receiptPrefix,
    required Duration timeout,
  }) async {
    final receipt = Completer<bool?>();
    final subscription = _opReceipts.stream
        .where(
          (event) =>
              event.deviceId == deviceId &&
              event.receipt.startsWith(receiptPrefix),
        )
        .listen((event) {
          if (receipt.isCompleted) return;
          final result = event.receipt.substring(receiptPrefix.length).trim();
          receipt.complete(result == 'ok');
        });
    try {
      await _publishDps(deviceId, dps);
      return await receipt.future.timeout(timeout, onTimeout: () => null);
    } finally {
      await subscription.cancel();
    }
  }

  /// 把这条上报里的 DP160 回执分发出去（只看本条报文真正带了的值）。
  void _noteOpReceipt(String deviceId, Map<int, Object?> reportedDps) {
    final dpId = TuyaConfig.dp['op_result'];
    if (dpId == null) return;
    final value = reportedDps[dpId];
    if (value == null) return;
    final receipt = '$value';
    _logInteraction('回执 ← DP$dpId $receipt');
    _opReceipts.add((deviceId: deviceId, receipt: receipt));
  }

  /// 下发植物：116 植物品种和 161 植物分类走同一条指令。
  ///
  /// 设备靠这两条一起确定养护策略，分开发会让设备短暂拿到「新品种 + 旧分类」。
  /// 后台没给分类（或给了 1–3 之外的值）时只发 116，并把这件事回给调用方，由
  /// 页面提示，而不是猜一个分类填进去。
  ///
  /// 返回值：161 是否一起发出去了。
  Future<bool> _publishPlantSelection(
    String id,
    String identifier,
    int? category,
  ) async {
    final varietyDp = TuyaConfig.dp['plant_variety'];
    if (varietyDp == null) {
      throw const TuyaException('unsupported_dp', '当前产品未提供植物品种功能点');
    }
    final dps = <int, Object>{varietyDp: identifier};
    final typeDp = TuyaConfig.dp['plant_type'];
    final typeValue = TuyaConfig.plantTypeValue(category);
    if (typeDp != null && typeValue != null) dps[typeDp] = typeValue;
    // 顺带把 162 显式写回 false（2026-09-12 产品要求，见 [resetPlantGuideFlag]）。
    final confirmDp = TuyaConfig.dp['plant_present'];
    if (confirmDp != null) dps[confirmDp] = false;
    await _publishDps(id, dps);
    _notePlantGuideReset(id);
    // 只有 161 才算"带上了分类"，162 是每次都发的，不能把它算进去。
    return typeDp != null && typeValue != null;
  }

  /// **把 162 显式写回 false。**
  ///
  /// 产品口径（2026-09-12）：「涂鸦那边会有延迟，每次点击『选择植物』和『确认』的
  /// 时候，都多传一个 dpid=162 改为 false，帮它这个值初始化一下。」
  ///
  /// 为什么要这么干：涂鸦**只推 DP 变化**。162 一直停在 true 的话，固件再写一次 true
  /// 不会产生新的上报，App 也就无从知道设备又要求弹窗了——弹窗于是只出现一次。
  /// 由 App 主动写回 false，下一次 true 就是一次真正的翻转，能推上来。
  ///
  /// 162 在 09-12 的功能点表里是 `可下发可上报（rw）`，App 写它是合法的。
  ///
  /// 写完顺手把本地状态也置成 hidden：固件通常会回一条 162=0，但不指望它——本地
  /// 先落定，弹窗就不会因为读到旧快照再冒一次。
  Future<void> resetPlantGuideFlag(String id) async {
    final confirmDp = TuyaConfig.dp['plant_present'];
    if (confirmDp == null) return;
    try {
      await _publishDps(id, <int, Object>{confirmDp: false});
      _notePlantGuideReset(id);
    } catch (_) {
      // 初始化失败不该拦住用户去选植物——下一次上报照常能弹。
    }
  }

  /// 162 已经被写回 false：把**本地设备状态**落定，弹窗不会因为读到旧快照再冒一次。
  ///
  /// ⚠️ **不动 [_lastPlantConfirm]**。那个 map 记的是「上一次**从设备收到**的 162」，
  /// 专门用来认出整包快照里的翻转；把 App 自己写下去的值也记进去，就会出现这种误判：
  /// 写完 false 之后、固件还没回 162=0 之前，随便来一条电量上报（整包快照里 162 仍是
  /// true）都会被当成「设备又要求弹一次」——那就退回「点任何按钮都冒弹窗」的老毛病了。
  void _notePlantGuideReset(String id) {
    _replaceDevice(
      id,
      (device) => device.copyWith(
        plantConfirm: PlantConfirmState.hidden,
        plantConfirmRaw: 'false',
      ),
    );
  }

  /// 「恢复出厂设置」（2026-09-21 产品口径）：**先下发恢复出厂 DP 141，下发成功了
  /// 才解绑**；解绑用 SDK 的 `resetFactory`（解除绑定并清除云端数据）。
  ///
  /// 141 发不出去（离线 / 下发失败）就整个停下、设备保持绑定，见
  /// [_publishFactoryReset] 的 `strict`。
  ///
  /// ⚠️ 下发成功只代表指令已经交给涂鸦（云端或局域网），不代表设备已经处理完；
  /// 紧接着解绑时模组会被重置。设备收到 141 之后是否来得及清完数据，要真机确认。
  Future<ActionResult> factoryResetDevice(String id) => _guard(() async {
    await _publishFactoryReset(id, strict: true);
    return _unbindDevice(id, resetFactory: true);
  });

  /// 解绑设备。[resetFactory] 为 true 时先**尽力**下发 141 再走 SDK `resetFactory`
  /// ——只有「重新配网」这么用：设备离线也要能解绑（见 [_publishFactoryReset]）。
  /// 「恢复出厂设置」按钮走 [factoryResetDevice]，141 发不出去就停下。
  Future<ActionResult> removeDevice(String id, {required bool resetFactory}) =>
      _guard(() async {
        if (resetFactory) await _publishFactoryReset(id);
        return _unbindDevice(id, resetFactory: resetFactory);
      });

  /// 解绑本身：涂鸦解绑（`resetFactory` 或 `removeDevice`）→ 删后台记录 → 清本地。
  Future<ActionResult> _unbindDevice(
    String id, {
    required bool resetFactory,
  }) async {
    await _repository.removeDevice(id, resetFactory: resetFactory);
    final backendDevice = _backendDevices[id];
    ApiException? backendCleanupError;
    if (_backend.enabled && backendDevice != null) {
      try {
        await _backend.deleteUserProduct(backendDevice.userProductId);
      } on ApiException catch (error) {
        // Tuya has already unbound the device. Finish the local removal and
        // surface the stale backend row as a retryable partial result.
        backendCleanupError = error;
      }
    }
    _backendDevices.remove(id);
    if (_customDeviceNames.remove(id) != null) {
      unawaited(_saveCustomDeviceNames());
    }
    _devices.removeWhere((device) => device.id == id);
    clearOtaProgress(id);
    _availableFirmware.remove(id);
    _plantedDevices.remove(id);
    _backendAnimations.remove(id);
    _plantOverrides.remove(id);
    _settingsOverrides.remove(id);
    // 设备列表可以移出任意一台，移出的不是当前选中的就不动选中项。
    if (_devices.every((device) => device.id != _selectedDeviceId)) {
      _selectedDeviceId = _devices.firstOrNull?.id;
    }
    if (backendCleanupError != null) {
      return ActionResult(
        true,
        '设备已解绑；后台记录清理待重试：${backendCleanupError.message}',
        code: 'backend_device_delete_pending',
      );
    }
    return ActionResult(true, resetFactory ? '设备已解绑并清除数据' : '设备已解绑');
  }

  Future<ActionResult> updateProfile({
    required String nickname,
    String? avatarUrl,
  }) => _guard(() async {
    final value = nickname.trim();
    if (value.isEmpty) {
      throw const TuyaException('nickname', '用户名不能为空');
    }
    // 相册里挑出来的是本地路径，先传上去换成 URL：本地路径换台手机就没了，
    // 后端和其它端也读不到。
    var resolvedAvatar = avatarUrl?.trim();
    if (_backend.enabled && _backend.hasSession) {
      if (resolvedAvatar != null &&
          resolvedAvatar.isNotEmpty &&
          !_isRemoteUrl(resolvedAvatar)) {
        resolvedAvatar = await _backend.uploadFile(resolvedAvatar);
      }
      if (value != _user?.nickname) {
        await _backend.changeNickname(value);
      }
      if (resolvedAvatar != null &&
          resolvedAvatar.isNotEmpty &&
          resolvedAvatar != _user?.avatarUrl) {
        await _backend.changeAvatar(resolvedAvatar);
      }
    }
    await _repository.updateNickname(value);
    _user = _user?.copyWith(nickname: value, avatarUrl: resolvedAvatar);
    return const ActionResult(true, '基本信息已保存');
  });

  /// 用后端的资料覆盖登录时缓存的昵称和头像。
  ///
  /// 登录接口只回了建号时那份，用户在别的端改过之后这边不会自己更新，所以每次
  /// 会话刷新和进个人信息页都重新拉一次。
  Future<void> refreshUserInfo({bool notify = true}) async {
    final epoch = _sessionEpoch;
    final current = _user;
    if (!_backend.enabled || !_backend.hasSession || current == null) return;
    try {
      final info = await _backend.getUserInfo();
      if (epoch != _sessionEpoch || !identical(_user, current)) return;
      _user = AppUser(
        id: current.id,
        nickname: info.nickname.isEmpty ? current.nickname : info.nickname,
        account: info.account.isEmpty ? current.account : info.account,
        avatarUrl: info.avatarUrl ?? current.avatarUrl,
      );
      if (notify) notifyListeners();
    } catch (_) {
      // 资料拉不到不影响主流程，继续用登录时那份。
    }
  }

  /// 给当前登录用户发一条短信验证码（改密码、改绑手机用），不用再传手机号。
  Future<ActionResult> sendCurrentUserCode() => _guard(() async {
    if (!_backendReady) {
      throw const ApiException(
        'BACKEND_SESSION_REQUIRED',
        'APP 后端登录状态已失效，请重新登录',
      );
    }
    await _backend.sendSmsToCurrentUser();
    return const ActionResult(true, '验证码已发送');
  });

  /// 已登录状态下修改登录密码。
  ///
  /// 后端 `/Client/User/changePassword` 校验的是短信验证码，入参里根本没有
  /// 「原密码」；而 `docs/UI/修改密码.png` 画的是原密码 + 新密码 + 确认密码。
  /// 两边对不上，所以修改密码页现在还没接上这条链路——页面加一个验证码输入
  /// （配 [sendCurrentUserCode]），或者后端补一个按原密码改的接口，二选一之后
  /// 直接调这里就行。
  Future<ActionResult> changeLoginPassword({
    required String verifyCode,
    required String newPassword,
  }) => _guard(() async {
    if (!_backendReady) {
      throw const ApiException(
        'BACKEND_SESSION_REQUIRED',
        'APP 后端登录状态已失效，请重新登录',
      );
    }
    await _backend.changePassword(
      verifyCode: AuthValidator.code(verifyCode),
      password: AuthValidator.password(newPassword, minimumLength: 6),
    );
    return const ActionResult(true, '密码已更新，请使用新密码登录');
  });

  /// 后端给出的最新版本，null = 还没查过或后端没开。
  BackendAppVersion? _appVersion;
  BackendAppVersion? get appVersion => _appVersion;

  /// 后端说有新版本（含「不提示升级」的版本）。
  bool get hasAppUpdate => _appVersion?.hasUpdate ?? false;

  /// 「我的 → 关于东方金穗」那一行点红点：有新版本且后台没配成「不提示」（`compulsory == 4`）。
  bool get showAppUpdateBadge => _appVersion?.showsBadge ?? false;

  /// 有新版本且是强制升级（`compulsory == 1`）：App 一打开就要弹不可取消的弹窗。
  bool get mustUpdateApp => hasAppUpdate && (_appVersion?.forceUpdate ?? false);

  /// 查一次 App 版本更新状态。[currentVersion] 传本机版本号（`AppBuildInfo.version`），
  /// 例如 `1.0.0`；读不到（空串）就不查——拿空版本号去比，后端只会回「有新版本」。
  Future<BackendAppVersion?> checkAppVersion(String currentVersion) async {
    if (!_backend.enabled || !_backend.hasSession) return null;
    if (currentVersion.trim().isEmpty) return null;
    try {
      _appVersion = await _backend.getLastVersion(currentVersion);
      notifyListeners();
    } catch (_) {
      // 查不到按「已是最新」处理，关于页照常可用。
    }
    return _appVersion;
  }

  /// 后台配的基础数据（用户协议、隐私政策、关于我们、平台邮箱、设备 ID 集合）。
  BackendBasicData _basicData = BackendBasicData.empty;
  BackendBasicData get basicData => _basicData;

  /// 每次调用都重新拉（2026-10-21 用户「读取到的数据不做任何缓存」，原先默认拉到一次就
  /// 复用，只有「我的」页强制重拉）：协议页、「我的」页进来和开始扫描时都现拉。拉失败
  /// 保留本次登录上一次拉到的那份，页面不变空。
  Future<BackendBasicData> loadBasicData() async {
    if (!_backend.enabled || !_backend.hasSession) return _basicData;
    try {
      _basicData = await _backend.getBasicData();
      notifyListeners();
    } catch (_) {
      // 后台没配就用 App 内置的那份文案。
    }
    return _basicData;
  }

  /// 帮助中心的常见问题。拉不到就返回空，页面画空态。
  ///
  /// 2026-09-12 接口加了 `broadcastId` 筛选（后台产品表那个字段，界面上现在叫
  /// 「涂鸦产品ID」）。App 这边用 [faqBroadcastId] 解析出来的值带上去，让常见问题
  /// 只出本产品的那几条。
  ///
  /// 请求本身只打在 debug 控制台，产品在真机上看不到——所以带了什么参数、回来几条，
  /// 在联调日志里记一行（2026-09-14 产品要核对「接口是不是传了产品 ID」）。
  Future<List<BackendFaq>> loadFaqs({String? productId}) async {
    if (!_backend.enabled || !_backend.hasSession) {
      // 以前这一支静默返回空：页面画「暂无常见问题」，联调日志里什么都没有，看起来
      // 就像「后台配了数据却不显示」。没发请求要说出来（2026-09-14）。
      //
      // ⚠️ 先让出一次：帮助中心是在 `didChangeDependencies` 里调进来的，这一支没有别的
      // await，直接记日志会在 build 期间 notifyListeners 而抛异常。
      await Future<void>.value();
      final reason = _backend.enabled
          ? 'APP 后端登录态已失效（userToken 为空）'
          : 'APP 后端未启用';
      _logInteraction('帮助中心 ✗ 未请求 getProductFaqList：$reason');
      return const <BackendFaq>[];
    }
    // 产品 ID：每次进帮助中心先拉一次基础数据，取 `deviceIdList` 第一个（见 [_faqProductId]）。
    // **不写死兜底**（2026-09-14 产品：「不要写死数据」）：拿不到就不带 broadcastId。
    Object? basicError;
    try {
      _basicData = await _backend.getBasicData();
    } catch (error) {
      basicError = error;
    }
    // 不传就是花盆那条：同样**先在 deviceIdList 里找花盆的产品 ID**，找不到才退回第一个。
    // ⚠️ 这一行不能省——后台把割草机也加进同一个列表之后，「取第一个」会随后台排序
    // 把花盆的常见问题换成割草机的。
    //
    // ⚠️ **调用方明确给了产品 ID（割草机设置页传 `MowerDp.productId`）就一定用它**
    // （2026-09-23：割草机帮助中心出不来）。原来它不在 `deviceIdList` 里时也会退回列表
    // 第一个——那是花盆的，等于拿花盆的产品 ID 去查割草机的帮助。回落只留给「没指定」
    // 的花盆那条路。
    final ids = _basicData.deviceIdList;
    final (resolved, source) = productId != null && productId.isNotEmpty
        ? (
            productId,
            '调用方指定（${ids.contains(productId) ? '在' : '⚠️ 不在'} getBasicData deviceIdList 里）',
          )
        : _faqProductId(basicError, TuyaConfig.productId);
    final request = resolved.isEmpty
        ? 'getProductFaqList 未带 broadcastId（$source）'
        : 'getProductFaqList broadcastId=$resolved（取自$source）';
    _logInteraction(
      '帮助中心 → 语言=$_languageCode deviceIdList=$ids'
      '${basicError == null ? '' : ' getBasicData 失败：$basicError'}',
    );
    try {
      final faqs = await _backend.getFaqs(broadcastId: resolved);
      _logInteraction('帮助中心 ← $request，返回 ${faqs.length} 条');
      return faqs;
    } catch (error) {
      _logInteraction('帮助中心 ✗ $request：$error');
      return const <BackendFaq>[];
    }
  }

  /// 常见问题筛选用的产品 ID，即请求参数 `broadcastId` 的值；拿不到为空串（不带这个参数）。
  ///
  /// **口径（2026-09-14 产品）**：取 `/Client/Basic/getBasicData` 返回的 `deviceIdList`
  /// （「平台设备id集合」）的**第一个**——「取第一个，目前是，后面再说」。
  ///
  /// ⛔ **不写死兜底**（产品：「不要写死数据」）。拿不到（接口失败、列表为空）就不带
  /// broadcastId，原因记进联调日志。
  ///
  /// ⛔ **不取设备的 `productId`**：涂鸦 SDK `DeviceBean.getProductId()` 对这台花盆报的是
  /// `ehbx83xdh9jkmxvz`（BLE 广播标识），和后台的产品 ID `yciq4kssu1fv8umn` 不是一个值。
  /// 2026-09-12～14 这里一直优先取设备值，后台那条常见问题就筛不出来。
  ///
  /// ⛔ 也不走 `/Client/Product/getProductList`：那条路径在 swagger 里没有，线上返回和
  /// 不存在的路径一模一样的 500（2026-09-14 已从 App 里整条删掉）。
  String get faqBroadcastId => _faqProductId(null, TuyaConfig.productId).$1;

  /// [faqBroadcastId] 连同它是从哪来的，调试信息里要把来源一起打出来。
  ///
  /// ⚠️ **2026-09-18 起 `deviceIdList` 里不止一款产品**（后台新增了割草机
  /// `mz7g3yzaufvoh4ls`）。再无脑「取第一个」，花盆的常见问题会随后台排序变成割草机的。
  /// 所以这里先按 [preferred] 在列表里**找本产品**，找到就用它；找不到才退回原来的
  /// 「取第一个」——**仍然不写死兜底**（产品 2026-09-14「不要写死数据」）：
  /// 回落用的是接口给的第一个，不是 App 里的常量。
  (String, String) _faqProductId([Object? basicDataError, String? preferred]) {
    final ids = _basicData.deviceIdList;
    if (preferred != null && preferred.isNotEmpty && ids.contains(preferred)) {
      return (
        preferred,
        'getBasicData deviceIdList 里匹配到本产品（共 ${ids.length} 个）',
      );
    }
    if (ids.isNotEmpty) {
      final why = preferred == null || preferred.isEmpty
          ? 'getBasicData deviceIdList 第 1 个（共 ${ids.length} 个）'
          : 'getBasicData deviceIdList 里没有本产品 $preferred，退回第 1 个（共 ${ids.length} 个）';
      return (ids.first, why);
    }
    final why = basicDataError == null
        ? 'getBasicData 没有返回 deviceIdList'
        : 'getBasicData 请求失败：$basicDataError';
    return ('', why);
  }

  Future<void> setLanguage(String code) async {
    _languageCode = code;
    _backend.setLanguage(code);
    notifyListeners();
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString('languageCode', code);
  }

  /// Storage key for [_memorials].
  static const String _memorialsKey = 'deviceMemorials';

  Future<void> _persistMemorials() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(
        _memorialsKey,
        jsonEncode(<String, Object?>{
          for (final entry in _memorials.entries)
            entry.key: <Object?>[
              for (final item in entry.value)
                <String, Object?>{
                  'id': item.id,
                  'date': item.date == null
                      ? null
                      : TuyaMemorialCodec.dateValue(item.date!),
                  'type': item.type.code,
                  'content': item.content,
                  'enabled': item.enabled,
                  'title': item.title,
                },
            ],
        }),
      );
    } catch (_) {
      // 存不下来不该让这次保存失败：设备那边已经写进去了。
    }
  }

  void _restoreMemorials(String? raw) {
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, Object?>) return;
      decoded.forEach((deviceId, value) {
        if (value is! List<Object?>) return;
        _memorials[deviceId] = <MemorialEntry>[
          for (final item in value)
            if (item is Map<String, Object?>)
              MemorialEntry(
                id: (item['id'] as num?)?.toInt() ?? 0,
                date: item['date'] == null
                    ? null
                    : TuyaMemorialCodec.dateFromValue(
                        (item['date'] as num).toInt(),
                      ),
                type: MemorialContentType.fromCode(
                  (item['type'] as num?)?.toInt() ?? 1,
                ),
                content: (item['content'] ?? '').toString(),
                enabled: item['enabled'] as bool? ?? true,
                title: (item['title'] ?? '').toString(),
              ),
        ];
      });
    } catch (_) {
      // 存档格式变了或者被写坏了，按「本机还没有记录」处理。
    }
  }

  Future<void> setNotifications(bool enabled) async {
    _notificationsEnabled = enabled;
    notifyListeners();
    final preferences = await SharedPreferences.getInstance();
    await preferences.setBool('notificationsEnabled', enabled);
  }

  void _listenForDeviceUpdates() {
    _deviceUpdates?.cancel();
    _deviceUpdates = _repository.deviceUpdates.listen((update) {
      final device = update.device;
      // 割草机：只更新列表里那一行（在线、名字），DP 交给 `MowerDevice` 按原始值解，
      // 不走下面花盆那套（植物、引导窗、历史曲线）。
      if (device != null && isMowerDevice(device)) {
        _applyDeviceUpdate(update);
        _mowerReports.add((
          deviceId: device.id,
          changedDps: update.changedDps,
          reportedDps: update.reportedDps,
        ));
        unawaited(_recordMowerMachineUpdate(update));
        return;
      }
      if (device != null) {
        _logInteraction(
          '上报 ← 116=${device.plantVariety.isEmpty ? '-' : device.plantVariety}'
          ' 162=${device.plantConfirmRaw.isEmpty ? '-' : device.plantConfirmRaw}'
          ' 电量=${device.battery}%'
          ' 在线=${device.online ? '是' : '否'}',
        );
      } else if (update.removedId != null) {
        _logInteraction('上报 ← 设备被解绑 ${update.removedId}');
      }
      _applyDeviceUpdate(update);
      if (device != null) _noteOpReceipt(device.id, update.reportedDps);
      if (device != null) _noteMemorialReport(device.id, update.reportedDps);
      // ⚠️ **必须放在 [_applyDeviceUpdate] 之后**：计数一变页面就会重建并去读
      // `plantGuidePending`，而那个读的是合并后的设备快照。先记数的话，页面会拿
      // 着**上一版**状态判定「不用弹」，把这次上报白白消耗掉。
      if (device != null) _notePlantGuideReport(device, update.changedDps);
    });
    _otaUpdates?.cancel();
    _otaUpdates = _repository.otaUpdates.listen(_applyOtaProgress);
  }

  /// 这条上报里如果真的带了 162 且值为 true，就把计数 +1。
  ///
  /// **必须看 [DeviceUpdate.changedDps]**：设备快照是历史 DP 合并后的样子，只看
  /// `device.plantConfirm` 的话，温度、电量那些无关上报也会被当成"162 又报了一次"。
  void _notePlantGuideReport(SmartPlanterDevice device, Set<int> changedDps) {
    final dpId = TuyaConfig.dp['plant_present'];
    final previous = _lastPlantConfirm[device.id];
    _lastPlantConfirm[device.id] = device.plantConfirm;
    if (device.plantConfirm != PlantConfirmState.prompt) return;

    // 「设备又要求弹一次」有两条到货路径，都要认：
    //
    // ① 这条报文里确实带了 162——`onDpUpdate` 那条路，`dps` 里能看到 DP 号。
    // ② 162 由别的值翻成 prompt——`onDevInfoUpdate` 那条路整包快照下来，事件里
    //    没有逐条 DP，`changedDps` 是空的，只能靠前后值对比看出来。
    //
    // 反过来，**整包快照里 162 本来就是 true** 的情况不算（例如设备列表刚拉回来）：
    // 那不是一次新的上报，进页面那次检查已经负责弹了。
    final carried = dpId != null && changedDps.contains(dpId);
    final flipped = previous != null && previous != PlantConfirmState.prompt;
    if (!carried && !flipped) return;

    final count = (_plantGuideSignals[device.id] ?? 0) + 1;
    _plantGuideSignals[device.id] = count;
    _logInteraction(
      '上报 ← DP${dpId ?? 162} 植物确认=true（第 $count 次，'
      '${carried ? '报文带了该 DP' : '整包快照翻转'}）',
    );
  }

  /// 上一次**从设备收到的** 162 值，用来认出「整包快照里 162 翻成了 true」。
  ///
  /// 只由 [_notePlantGuideReport] 写——App 自己下发的 false 不进这里，理由见
  /// [_notePlantGuideReset]。
  final Map<String, PlantConfirmState> _lastPlantConfirm =
      <String, PlantConfirmState>{};

  /// 固件升级的实时进度。
  ///
  /// 升级要几分钟，期间设备一直在下载和烧录，所以版本号只在收到 success 时才
  /// 更新——`startOta` 返回只代表升级发起成功。失败和进度都留在这里给界面读。
  int? _otaPercent(int? incoming, int? previous) {
    if (incoming == null || incoming < 0 || incoming > 100) return previous;
    return previous != null && previous > incoming ? previous : incoming;
  }

  OtaStage? _otaStage(OtaStage? incoming, OtaStage? previous) {
    if (incoming == null) return previous;
    int rank(OtaStage stage) => switch (stage) {
      OtaStage.preparing => 0,
      OtaStage.waitingWake => 1,
      OtaStage.upgrading => 2,
      OtaStage.installing => 3,
    };
    return previous != null && rank(previous) > rank(incoming)
        ? previous
        : incoming;
  }

  void _applyOtaProgress(
    OtaProgress incoming, {
    bool definitiveFailure = false,
  }) {
    final previous = _otaProgress[incoming.deviceId];
    OtaDebugLog.app(
      '进度 ← ${_otaDescribe(incoming)}${definitiveFailure ? '（明确失败）' : ''}；'
      '之前 ${_otaDescribe(previous)}',
      deviceId: incoming.deviceId,
    );
    // 已确认的终态保持；有升级进度后SDK报错先核验版本，不提前锁死失败。
    if (previous != null && previous.status != OtaStatus.running) {
      if (incoming.status == OtaStatus.success &&
          _otaLateWanted(incoming.deviceId)) {
        _resolveLateOta(incoming.deviceId, 'SDK 报告升级成功');
        return;
      }
      OtaDebugLog.app('已是终态 ${previous.status.name}，忽略这条', deviceId: incoming.deviceId);
      return;
    }
    final timing = _otaTiming[incoming.deviceId];
    if (incoming.status != OtaStatus.running) {
      timing?.mark('signal_${incoming.status.name}');
    }
    if (incoming.stage != null) {
      timing?.mark('stage_${incoming.stage!.name}');
    }
    if (incoming.status == OtaStatus.running) {
      timing?.recordProgress(incoming.percent);
    }
    var progress = incoming;
    final previousStage = previous?.displayStage;
    if (incoming.status == OtaStatus.failed &&
        !definitiveFailure &&
        !_definitiveOtaCodes.contains(incoming.code) &&
        (_pendingOtaVersion[incoming.deviceId]?.trim().isNotEmpty ?? false) &&
        previous != null &&
        (previous.verifyingVersion ||
            previousStage == OtaStage.upgrading ||
            previousStage == OtaStage.installing)) {
      // 已经有真实升级进度（升级中 / 安装中）后SDK才报失败或超时：设备可能还在装、
      // 在重启，或者已经装好，只是SDK那一侧先放弃了。先保留目标版本去核验，不提前
      // 锁死失败（2026-10-21 用户：「OTA升级还是会失败，但是其实已经成功了」）。
      // 准备阶段一点进度都没有的失败，设备还没拿到固件，照旧直接失败。
      final first = !_otaVerificationStartedAt.containsKey(incoming.deviceId);
      _otaVerificationStartedAt.putIfAbsent(incoming.deviceId, _otaNow);
      progress = OtaProgress(
        deviceId: incoming.deviceId,
        status: OtaStatus.running,
        percent: previous.percent,
        stage: previous.stage,
        message: incoming.message,
        verifyingVersion: true,
      );
      if (first) {
        timing?.mark('version_verification');
        _logInteraction(
          'OTA 待核验 ← '
          '${previousStage == OtaStage.installing ? '安装' : '升级'}阶段SDK报告失败：'
          '${incoming.message ?? "未提供原因"}；保留目标版本，现读设备版本核验',
        );
      }
    }
    if (incoming.status == OtaStatus.running) {
      // 只报阶段（涂鸦状态码）的事件不带百分比，只报百分比的不带阶段：两样各自沿用上一次的，
      // 别把进度条打回 0，也别丢了「固件已下载到设备」。
      progress = OtaProgress(
        deviceId: incoming.deviceId,
        status: OtaStatus.running,
        percent: _otaPercent(incoming.percent, previous?.percent),
        stage: _otaStage(incoming.stage, previous?.stage),
        verifyingVersion: previous?.verifyingVersion ?? false,
        message: previous?.verifyingVersion == true ? previous?.message : null,
      );
      if (previous != null &&
          previous.percent == progress.percent &&
          previous.stage == progress.stage) {
        return;
      }
    }
    _otaProgress[progress.deviceId] = progress;
    OtaDebugLog.app('合并后 ${_otaDescribe(progress)}', deviceId: progress.deviceId);
    if (progress.status == OtaStatus.running &&
        progress.displayStage == OtaStage.installing) {
      timing?.mark(
        'installing',
        detail: 'percent=${progress.percent ?? "unknown"}',
      );
    }
    // Repeated SDK snapshots are not forward movement. They must not keep a
    // permanently stuck preparation alive, nor move a progress bar backwards.
    if (previous == null ||
        previous.status != progress.status ||
        previous.percent != progress.percent ||
        previous.stage != progress.stage) {
      _otaUpdatedAt[progress.deviceId] = _otaNow();
    }
    if (progress.status != OtaStatus.running) {
      timing?.mark('result_${progress.status.name}');
      _otaTiming.remove(progress.deviceId);
      _reportedOtaVersion.remove(progress.deviceId);
      _otaVerificationStartedAt.remove(progress.deviceId);
      _otaBaseline.remove(progress.deviceId);
      _otaBaselineRead.remove(progress.deviceId);
      _otaProbeAgain.remove(progress.deviceId);
    }
    if (progress.status == OtaStatus.success) {
      // 装上了就不再是「待装」，小红点跟着灭掉。
      _firmwareQueries.remove(progress.deviceId);
      _availableFirmware.remove(progress.deviceId);
      _otaInterruptedAt.remove(progress.deviceId);
      final target = _pendingOtaVersion.remove(progress.deviceId);
      if (target != null) {
        _replaceDevice(
          progress.deviceId,
          (device) => device.copyWith(firmwareVersion: target),
        );
      }
    } else if (progress.status == OtaStatus.failed) {
      _pendingOtaVersion.remove(progress.deviceId);
      // SDK 失败/超时（不是明确拒绝）：断网、息屏时涂鸦可能先放弃了，设备还在装。
      // 记下来，回前台 / 网络恢复时重新问 SDK，还在升级就接回（见 _resumeOtaTasks）。
      if (definitiveFailure || _definitiveOtaCodes.contains(incoming.code)) {
        _otaInterruptedAt.remove(progress.deviceId);
      } else {
        _otaInterruptedAt[progress.deviceId] = _otaNow();
      }
    } else if (_confirmOtaByPendingReport(progress.deviceId)) {
      return;
    } else {
      _scheduleOtaProbe(progress.deviceId);
    }
    notifyListeners();
  }

  /// 安装中或SDK报错后核验中：现读一次 SDK 当前设备模型里的版本（不等事件）。
  ///
  /// 触发点：进入安装 / 核验时、这台设备的任何推送（上线、DP、设备信息）、前台在线
  /// 轮询、重新打开进度弹层。读的是 SDK 本地模型，不发云端请求、不下发任何 DP。
  void _scheduleOtaProbe(String deviceId) {
    if (!_otaProbeWanted(deviceId)) return;
    if (!_otaProbing.add(deviceId)) {
      _otaProbeAgain.add(deviceId);
      return;
    }
    unawaited(_runOtaProbe(deviceId, _sessionEpoch));
  }

  bool _otaProbeWanted(String deviceId) {
    if (_otaLateWanted(deviceId)) return true;
    final progress = _otaProgress[deviceId];
    return progress != null &&
        progress.status == OtaStatus.running &&
        _pendingOtaVersion.containsKey(deviceId) &&
        (progress.verifyingVersion ||
            progress.displayStage == OtaStage.installing);
  }

  Future<void> _runOtaProbe(String deviceId, int epoch) async {
    try {
      do {
        _otaProbeAgain.remove(deviceId);
        if (await _probeOtaVersionOnce(deviceId, epoch)) return;
      } while (epoch == _sessionEpoch &&
          _otaProbeAgain.contains(deviceId) &&
          _otaProbeWanted(deviceId));
    } finally {
      if (epoch == _sessionEpoch) _otaProbing.remove(deviceId);
    }
  }

  /// 现读要比的目标：进行中的本次目标，或核验到点收尾后留着的那个。
  String? _otaProbeTarget(String deviceId) =>
      _pendingOtaVersion[deviceId] ??
      (_otaLateWanted(deviceId) ? _otaLateTarget[deviceId] : null);

  /// 读一次；返回 true 表示不用再读（已判成功或会话已变）。
  Future<bool> _probeOtaVersionOnce(String deviceId, int epoch) async {
    final target = _otaProbeTarget(deviceId);
    if (target == null) return true;
    try {
      final baselineRead = _otaBaselineRead[deviceId];
      // 发起前没读到 SDK 版本基线：分不清现读到的值是不是另一个组件原本就有的，不拿它判。
      if (baselineRead == null || !await baselineRead) return true;
      final versions = await _repository.firmwareVersions(deviceId);
      OtaDebugLog.app(
        '核验现读 SDK 版本 $versions，目标 $target，发起前基线 ${_otaBaseline[deviceId]}',
        deviceId: deviceId,
      );
      if (epoch != _sessionEpoch) return true;
      if (_otaProbeTarget(deviceId) != target ||
          !_otaProbeWanted(deviceId)) {
        return false;
      }
      for (final version in versions) {
        if (!_otaVersionConfirms(deviceId, version, target)) continue;
        if (_otaLateWanted(deviceId)) {
          _resolveLateOta(deviceId, 'SDK 当前设备版本 $version');
          return true;
        }
        _otaTiming[deviceId]?.mark('target_version_match');
        _logInteraction('OTA 核验 ← SDK 当前设备版本 $version = 目标版本，按升级完成处理');
        _applyOtaProgress(
          OtaProgress(deviceId: deviceId, status: OtaStatus.success),
        );
        return true;
      }
    } catch (error) {
      // 读不到就等下一条事件或轮询再读：读失败不是升级失败。
      OtaDebugLog.app('核验现读 SDK 版本失败：${_otaError(error)}', deviceId: deviceId);
    }
    return false;
  }

  /// OTA 兜底：设备上报的版本号等于这次升级的**目标版本**，就按升级完成处理
  /// （2026-09-24 用户：花盆看 DP148、割草机看 DP112；目标版本是涂鸦 SDK 检测升级
  /// 返回的新版本号，不是设备当前版本号）。
  ///
  /// 涂鸦的成功回调可能丢（监听被回收、App 切后台），界面就会一直停在「固件安装中」。
  /// 设备装完重启、连上云端后会报一次版本号 DP，这里拿它补上结论：进度弹层随之换成
  /// 「升级完成」，红点熄灭，版本号更新。和涂鸦成功回调**并存**，谁先到谁算。
  ///
  /// 三个条件都要满足：
  /// - **只在「固件安装中」这一段判断**（2026-09-24 用户：「必须是 98% 以后，就是出现
  ///   固件安装中这个过程才去判断」）：仍在升级中，且 [OtaProgress.displayStage] 是
  ///   安装中（进度 ≥ [OtaProgress.installingPercent] 或涂鸦报了阶段 6）。已成功、已失败、
  ///   还在准备或下载的都不看；
  /// - **本次升级开始后真正上报过**版本号 DP（[DeviceUpdate.changedDps]），不看快照里的旧值；
  ///   版本先到时仅记录，安装阶段到达后重验；开始下一次升级或收尾后清除；
  /// - App 里发起过这次升级（有目标版本），且版本号相等（忽略前面的 `V`）。
  void _confirmOtaByReportedVersion(
    SmartPlanterDevice device,
    Set<int> changedDps, {
    Map<int, Object?> reportedDps = const <int, Object?>{},
  }) {
    final dpId = isMowerDevice(device)
        ? MowerDp.fwVersion
        : TuyaConfig.dp['firmware_version'];
    if (dpId == null || !changedDps.contains(dpId)) return;
    if (_otaLateWanted(device.id)) {
      final raw = reportedDps.containsKey(dpId)
          ? reportedDps[dpId]
          : device.firmwareVersion;
      final target = _otaLateTarget[device.id]!;
      if (raw is String && _otaVersionConfirms(device.id, raw, target)) {
        _resolveLateOta(device.id, '设备上报版本 DP$dpId=$raw');
      }
      return;
    }
    if (_otaProgress[device.id]?.status != OtaStatus.running ||
        !_pendingOtaVersion.containsKey(device.id)) {
      return;
    }
    final raw = reportedDps[dpId];
    if (reportedDps.containsKey(dpId) &&
        (raw is! String || raw.trim().isEmpty)) {
      _reportedOtaVersion.remove(device.id);
      return;
    }
    _otaTiming[device.id]?.mark('fresh_version_report');
    OtaDebugLog.app(
      '设备上报版本 DP$dpId=$raw，目标 ${_pendingOtaVersion[device.id]}，'
      '当前 ${_otaDescribe(_otaProgress[device.id])}',
      deviceId: device.id,
    );
    _reportedOtaVersion[device.id] = raw is String
        ? raw
        : device.firmwareVersion;
    _confirmOtaByPendingReport(device.id);
  }

  bool _confirmOtaByPendingReport(String deviceId) {
    final progress = _otaProgress[deviceId];
    // 正常进行中只在安装阶段判；SDK报错后的核验中，本次上报的目标版本随时可判成功。
    if (progress == null ||
        progress.status != OtaStatus.running ||
        (!progress.verifyingVersion &&
            progress.displayStage != OtaStage.installing)) {
      return false;
    }
    final reported = _reportedOtaVersion[deviceId];
    final target = _pendingOtaVersion[deviceId];
    if (reported == null || target == null) return false;
    if (!_otaVersionConfirms(deviceId, reported, target)) return false;
    _otaTiming[deviceId]?.mark('target_version_match');
    _logInteraction('OTA 兜底 ← 本次上报版本 $reported = 目标版本，按升级完成处理');
    _applyOtaProgress(
      OtaProgress(deviceId: deviceId, status: OtaStatus.success),
    );
    return true;
  }

  void _confirmOtaFromDeviceReport(DeviceUpdate update) {
    final device = update.device;
    if (device == null) return;
    // 同一报文含拒绝/失败和版本时，先收失败，不能用版本把设备错误盖成成功。
    if (isMowerDevice(device) &&
        update.changedDps.contains(MowerDp.otaStatus) &&
        _otaProgress[device.id]?.status == OtaStatus.running &&
        _pendingOtaVersion.containsKey(device.id)) {
      final code = '${update.reportedDps[MowerDp.otaStatus] ?? ''}'.trim();
      OtaDebugLog.app('设备上报 DP${MowerDp.otaStatus} ota_status=$code', deviceId: device.id);
      final message = switch (code) {
        '7' => '割草机当前状态不允许升级，请让机器待机后重试。',
        '20' => '割草机升级包校验失败，请重新发起升级。',
        _ => null,
      };
      if (message != null) {
        _logInteraction('OTA ✗ DP${MowerDp.otaStatus} 设备报 $code，结束本次升级');
        _applyOtaProgress(
          OtaProgress(
            deviceId: device.id,
            status: OtaStatus.failed,
            message: message,
          ),
          definitiveFailure: true,
        );
      }
    }
    _confirmOtaByReportedVersion(
      device,
      update.changedDps,
      reportedDps: update.reportedDps,
    );
    // 设备重新上线、设备信息（verSw）刷新、DP 上报都可能意味着新固件已经起来：
    // 安装中 / 核验中马上现读一次 SDK 当前版本，不等版本号 DP 单独推上来。
    _scheduleOtaProbe(device.id);
    // 花盆 DP168 曾按 `ota_result` 收尾升级；按 docs/app_DP_问题修正说明.md §6，168 是手动亮度，
    // 已不再参与 OTA 判定（涂鸦回调与 DP148 版本号兜底照旧）。
  }

  /// Applies a change the device pushed on its own.
  ///
  /// The device is authoritative here: the pushed snapshot already carries
  /// every DP the app knew plus the ones that just changed, so the local
  /// settings copy is refreshed from it rather than replayed over it — that
  /// copy only exists because the mock backend cannot persist a write, and a
  /// stale one would mask a switch pressed on the planter itself. DP 116 is
  /// reportable, so a recognized identifier also replaces the local plant.
  void _applyDeviceUpdate(DeviceUpdate update) {
    final removedId = update.removedId;
    if (removedId != null) {
      if (_devices.every((device) => device.id != removedId)) return;
      _devices = _devices.where((device) => device.id != removedId).toList();
      _plantedDevices.remove(removedId);
      _backendDevices.remove(removedId);
      _backendAnimations.remove(removedId);
      _plantOverrides.remove(removedId);
      _settingsOverrides.remove(removedId);
      _dpReportRevisions.remove(removedId);
      _liveSamples.remove(removedId);
      clearOtaProgress(removedId);
      _firmwareQueries.remove(removedId);
      _availableFirmware.remove(removedId);
      if (_selectedDeviceId == removedId) {
        _selectedDeviceId = _devices.firstOrNull?.id;
      }
      notifyListeners();
      return;
    }
    final device = update.device;
    if (device == null) return;
    final index = _devices.indexWhere((item) => item.id == device.id);
    // A report for a device the session does not hold: the next list refresh
    // is what introduces it.
    if (index < 0) return;
    // 涂鸦设备名只随整台设备信息推送变化（iOS deviceInfoUpdate / Android onDevInfoUpdate）。
    // 页面显示走 deviceDisplayName，不直接用它；这里只留痕，便于核对推送里的原始名
    // （激活时自动取名可能带序号，如「花盆test4」，个别推送里也可能为空）。
    final previousName = _devices[index].name;
    if (previousName != device.name) {
      _logInteraction(
        '设备名 ← ${device.id} 推送里的涂鸦设备名「$previousName」→「${device.name}」',
      );
    }
    final revisions = _dpReportRevisions.putIfAbsent(device.id, () => {});
    for (final dp in update.changedDps) {
      revisions[dp] = (revisions[dp] ?? 0) + 1;
    }
    // 割草机：列表那一行换成最新快照（在线态、名字）就够了。下面是花盆专用的——
    // 割草机的 DP116 是升级状态，当成植物 id 去后端查只会白发请求。
    if (isMowerDevice(device)) {
      _devices[index] = device;
      _syncMowerShutdownOnline();
      if (update.changedDps.contains(MowerDp.shutdownReport)) {
        unawaited(_noteMowerShutdownReport(device, update.reportedDps));
      }
      _confirmOtaFromDeviceReport(update);
      notifyListeners();
      return;
    }
    _recordLiveSamples(device, update.changedDps);
    _settingsOverrides[device.id] = device.settings;
    // 116 报 -1 = 植物被拔走了。`SmartPlanterDevice.plant` 是非空字段（详情页
    // 各处都直接读它），所以这里不动那个对象，只把本地的「这台设备有植物」缓存
    // 清掉——界面一律以 `plantMissing()` / `hasPlant()` 判断，读的是 116 本身。
    if (PlantVariety.isMissing(device.plantVariety)) {
      _plantOverrides.remove(device.id);
      _plantedDevices.remove(device.id);
      _devices[index] = device;
      _confirmOtaFromDeviceReport(update);
      notifyListeners();
      return;
    }
    final reportedPlant = _plantForIdentifier(device.plantVariety);
    if (reportedPlant != null) {
      _plantOverrides[device.id] = reportedPlant;
      _plantedDevices.add(device.id);
    }
    _devices[index] = device.copyWith(
      plant: reportedPlant ?? _localPlantFor(device),
    );
    _confirmOtaFromDeviceReport(update);
    notifyListeners();
    // 设备换到了一株 App 目录里还没有的植物——用户在引导窗里点「确认」、或者换了
    // NFC 芯片之后设备重新上报 116 就是这条路径。补拉一次目录再解析，成功了由
    // ensurePlantProfile 自己刷新界面。必须放在上面这次替换之后：它读的是设备
    // 当前的 116。只在这条报文带了 116（或整台设备信息）时拉：其它 DP 上报与植物
    // 无关，不为它们反复打接口。
    final plantDp = TuyaConfig.dp['plant_variety'];
    if (reportedPlant == null &&
        device.plantVariety.trim().isNotEmpty &&
        (update.changedDps.isEmpty || update.changedDps.contains(plantDp))) {
      unawaited(ensurePlantProfile(device.id));
    }
  }

  /// 本机选过的植物，只在它和设备当前 DP 116 是同一株时拿来显示。设备已经换报另一株
  /// （目录里还对不上）时显示「植物资料暂未获取」，不拿上一株顶替；设备还没报过 116
  /// 时沿用本机选择。
  PlantProfile? _localPlantFor(SmartPlanterDevice device) {
    final local = _plantOverrides[device.id];
    if (local == null) return null;
    final reported = _plantKey(device.plantVariety);
    if (reported.isEmpty || reported == _plantKey(local.tuyaIdentifier)) {
      return local;
    }
    return null;
  }

  @override
  void dispose() {
    _firmwareQueries.clear();
    _sessionEpoch++;
    _onlinePoll?.cancel();
    _onlinePoll = null;
    _deviceUpdates?.cancel();
    _otaUpdates?.cancel();
    unawaited(_mowerReports.close());
    unawaited(_opReceipts.close());
    _clearMowerMachineLogs();
    // BLE 扫描在原生侧握着 Activity、还在耗电，状态对象没了更没人去停它。
    //
    // ⚠️ **这里不能调 `stopBleDiscovery()`**：它 `await` 之后还要 `notifyListeners()`，
    // 而那一刻 `super.dispose()` 已经跑完，`ChangeNotifier` 会抛「used after being
    // disposed」。所以拆开手写，只做释放、不通知——已经没人在听了。
    unawaited(_bleSub?.cancel() ?? Future<void>.value());
    _bleSub = null;
    unawaited(_bleStopSub?.cancel() ?? Future<void>.value());
    _bleStopSub = null;
    _stopBleSweep();
    if (_bleScanning) {
      _bleScanning = false;
      unawaited(_repository.stopBleScan().catchError((Object _) {}));
    }
    _backend.close();
    super.dispose();
  }

  void _replaceDevice(
    String id,
    SmartPlanterDevice Function(SmartPlanterDevice device) replace,
  ) {
    final index = _devices.indexWhere((device) => device.id == id);
    if (index >= 0) _devices[index] = replace(_devices[index]);
    notifyListeners();
  }

  /// **给排查用的**来源标签，形如 `接口-406 ...` / `涂鸦-1006 ...` / `APP-busy ...`：
  ///
  /// - `接口-<code>`：APP 后端 REST 返回的失败（`retCode` 或 HTTP 状态码）；
  /// - `涂鸦-<code>`：涂鸦 SDK 原生层返回的失败，与 APP 后端无关；
  /// - `APP-<code>`：APP 自己产生的失败（本地校验、网络层、未预期异常）。
  ///
  /// 涂鸦单列而不并进「接口」：两者是不同的服务，混成一类会把涂鸦拒绝的登录
  /// 指向 APP 后端，排查方向正好反了。
  ///
  /// ⚠️ **只用在诊断行上，不进 toast**（2026-09-10 产品要求：toast 直接给内容）。
  /// 用户看到「接口-406」帮不上任何忙，而排查需要的来源信息仍然在
  /// `ActionResult.code` 里，以及设备列表页底部那行 `sessionDiagnostics`。
  static String _diagnostic(String source, Object code, String message) =>
      '$source-$code $message';

  /// 后端的 `retCode` 与 HTTP 状态码都是数字；APP 网络层自己抛的是
  /// `NETWORK_TIMEOUT` 这类大写字符串常量，据此区分 [ApiException] 的来源。
  static String _apiSource(Object code) => code is int ? '接口' : 'APP';

  Future<ActionResult> _guard(Future<ActionResult> Function() action) async {
    if (_busy) {
      return const ActionResult(false, '请等待当前操作完成', code: 'busy');
    }
    _busy = true;
    notifyListeners();
    try {
      return await _run(action);
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// 异常收口，不占用 [_busy]。
  ///
  Future<ActionResult> _run(Future<ActionResult> Function() action) async {
    final epoch = _sessionEpoch;
    try {
      return await action();
    } on AuthValidationException catch (error) {
      return ActionResult(false, error.message, code: 'invalid_input');
    } on TuyaException catch (error) {
      // 涂鸦的错误码分不出是不是手机没网：交给「网络异常」弹窗去查一次，网是通的
      // 就什么都不发生。APP 后端那边由 ApiClient 自己上报。
      NetworkStatus.reportFailure(NetworkFailureSource.tuya);
      return ActionResult(false, error.message, code: error.code);
    } on ApiException catch (error) {
      if (error.isAuthError && epoch == _sessionEpoch) {
        _handleBackendSessionExpired(error);
      }
      return ActionResult(false, error.message, code: error.code.toString());
    } catch (error) {
      return ActionResult(false, '操作失败：$error', code: 'unexpected_error');
    }
  }

  /// APP 后端业务码 406（登录失效）时的处置。
  ///
  /// **只清后端会话，不动涂鸦会话和设备列表。** 设备清单、DP 上报、配网、固件
  /// 全部走涂鸦，和 APP 后端的 token 没有任何关系；以前这里直接 `_clearLocalSession()`，
  /// 一次 406 就把用户整个踢回登录页。现在只处理明确的 406，不按时间或 401
  /// 推定 Token 过期。真正需要后端的功能（图库、
  /// 植物目录、意见反馈）会各自报「APP 后端登录状态已失效，请重新登录」。
  void _handleBackendSessionExpired(ApiException error) {
    _backend.clearSession();
    _backendSessionError = _diagnostic(
      _apiSource(error.code),
      error.code,
      error.message,
    );
    DebugLogGate.log('[session] $_backendSessionError');
    notifyListeners();
  }

  /// 一次会话开始：换代、把上次记下的家庭钉给原生，再拉设备列表。
  ///
  /// 顺序不能反——家庭没钉住就拉列表，等于又让原生自己从家庭列表里挑一次。
  Future<void> _startSession() async {
    _sessionEpoch++;
    await _restoreBackendUserId();
    await _applyHomeTag();
    await _pinKnownHome();
    await _restoreCustomDeviceNames();
    await _refreshDevicesForSession(ignoreErrors: true);
  }

  /// 手机现在有没有网。判断不了时当有网：宁可落到原来的页面，也不冤枉网络。
  static Future<bool> _networkAvailable() async {
    try {
      return await NetworkStatus.probe();
    } catch (_) {
      return true;
    }
  }

  static String _homeKey(String key) => 'tuyaHome:$key';

  static String _accountKeyStore(String uid) => 'backendUserId:$uid';

  /// 本次会话已知的后端 `userId`，登录时拿到，会话恢复时从本地读回。
  String? _backendUserId;

  /// 家庭归属用的账号键：优先后端 `userId`，取不到退回涂鸦 uid（即 `userNo`）。
  ///
  /// 家庭 id 只能由涂鸦分配，这个键不是 id，而是"哪个家庭属于哪个账号"的依据：
  /// 家庭名标记和本地缓存都按它来。两者都跟账号走、不跟手机走，所以换手机登录
  /// 同一个账号，认到的仍是同一个家庭。
  String get _accountKey {
    final backendId = _backendUserId?.trim() ?? '';
    if (backendId.isNotEmpty) return backendId;
    return _user?.id ?? '';
  }

  /// 登录时拿到后端 `userId` 就记下来（按涂鸦 uid 存），下次会话恢复时接得上。
  Future<void> _rememberBackendUserId(String? userId) async {
    final id = userId?.trim() ?? '';
    final uid = _user?.id ?? '';
    if (id.isEmpty) return;
    _backendUserId = id;
    if (uid.isEmpty) return;
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(_accountKeyStore(uid), id);
    } catch (_) {
      // 记不住只是下次退回用涂鸦 uid 当键，家庭仍然稳定，只是键换了一次。
    }
  }

  Future<void> _restoreBackendUserId() async {
    if (_backendUserId != null) return;
    final uid = _user?.id ?? '';
    if (uid.isEmpty) return;
    try {
      final preferences = await SharedPreferences.getInstance();
      _backendUserId = preferences.getString(_accountKeyStore(uid));
    } catch (_) {
      // 读不到就用涂鸦 uid。
    }
  }

  /// 家庭名标记：`YS-<账号键>`，账号键优先用后端 `userId`，没有则用涂鸦 uid
  /// （即后端下发的 `userNo`）。
  ///
  /// 家庭 id 只能由涂鸦分配，这两个值都当不了 id（涂鸦查不到这个家庭，还可能撞上
  /// 别人的）；但家庭**名字**是我们能定的，所以用它承载「这个家庭属于哪个账号」
  /// 这件事：建家时用这个名字，认领时优先认名字。
  static String homeTagFor(String accountKey) => 'YS-$accountKey';

  Future<void> _applyHomeTag() async {
    final key = _accountKey;
    if (key.isEmpty) return;
    try {
      await _repository.useHomeTag(homeTagFor(key));
    } catch (_) {
      // 桥接不支持就退回原来的挑选规则。
    }
  }

  /// 把上次记下的家庭固定给原生。
  ///
  /// 家庭是涂鸦账号下的东西，既不依赖设备也不依赖 APP 后端：账号没变就该一直用
  /// 同一个家庭。每次登录都重新从 `queryHomeList` 里挑，是「重新登录后读不到已
  /// 绑定设备」的根源之一（列表顺序不保证一致，账号里又可能有第二个空家庭），
  /// 所以第一次解析到之后就按账号记在本地，之后每次会话开始先钉回去。
  Future<void> _pinKnownHome() async {
    // 后端刚在登录响应里给过家庭，那份优先，不要被本地缓存覆盖。
    if (_pinnedHome != null) return;
    final key = _accountKey;
    if (key.isEmpty) return;
    try {
      final preferences = await SharedPreferences.getInstance();
      final stored = preferences.getString(_homeKey(key)) ?? '';
      if (stored.isEmpty) return;
      await _repository.useHome(stored);
      _pinnedHome = stored;
      _lastHomeId = stored;
    } catch (_) {
      // 本地存储或桥接不支持时按「没有固定家庭」处理，退回原生自己解析。
    }
  }

  /// 后端在登录响应里带回来的家庭 id（`tuYaHomeId`）。
  ///
  /// 这一份最权威：家庭 id 是涂鸦云端分配的，后端按账号存一份，换手机、重装、
  /// 清数据之后仍然能用同一个家庭——本地缓存做不到。拿到就立刻钉给涂鸦，同时写
  /// 进本地缓存，之后即使某次登录后端没带也接得上。后端还没下发时什么都不做，
  /// 退回本地缓存 + 涂鸦家庭列表解析。
  Future<void> _applyBackendHome(String? homeId) async {
    final id = homeId?.trim() ?? '';
    if (id.isEmpty || id == '0') return;
    try {
      await _repository.useHome(id);
      _pinnedHome = id;
      _lastHomeId = id;
      await _rememberHome(id);
    } catch (_) {
      // 桥接不支持就退回本地缓存那条路。
    }
  }

  /// 丢掉本地钉住的家庭，让原生按涂鸦返回的列表重新解析一次。
  ///
  /// **涂鸦给的永远是准的**，本地这份只是让「每次登录选到同一个家庭」这件事稳定
  /// 下来的缓存。缓存一旦指向一个读不出设备的家庭（用户在涂鸦 App 里删了它、
  /// 换了账号、或者当初就记错了），必须立刻作废，不能让它把人锁死在 0 台上。
  Future<void> _dropPinnedHome() async {
    final key = _accountKey;
    _pinnedHome = null;
    try {
      await _repository.useHome('');
      if (key.isNotEmpty) {
        final preferences = await SharedPreferences.getInstance();
        await preferences.remove(_homeKey(key));
      }
    } catch (_) {
      // 清不掉也不要紧：下一次成功读到设备时会用新的家庭覆盖掉。
    }
  }

  /// 记下这次真正用上的家庭，供下次会话固定使用。
  Future<void> _rememberHome(String homeId) async {
    final key = _accountKey;
    if (key.isEmpty || homeId.isEmpty || homeId == '?' || homeId == '0') return;
    try {
      final preferences = await SharedPreferences.getInstance();
      if (preferences.getString(_homeKey(key)) == homeId) return;
      await preferences.setString(_homeKey(key), homeId);
    } catch (_) {
      // 记不住只是下次要重新解析，不影响这次。
    }
  }

  // ══════════════ 在线状态：心跳推送 + 前台轮询兜底 ══════════════
  //
  // 在线/离线的**第一来源是涂鸦 SDK 的 MQTT 心跳**：设备掉线 → 云端按心跳超时判定
  // → 推给 SDK → SDK 更新 `DeviceBean` 并回调 `IDevListener.onStatusChanged`，原生侧
  // 的 `devListenerProxy` 把它转成 `{deviceId, online}` 事件送上来。这条路本身没问题。
  //
  // ⚠️ **但它会漏**（2026-09-12 产品反馈「设备关机了，App 还显示在线」）：
  //
  // 1. App 切到后台、或 MQTT 断开重连期间发生的状态变化**不会补发**，重连之后
  //    SDK 只是把 bean 更新到最新，不会再回放一次 `onStatusChanged`。
  // 2. 在这次改动之前，App **没有任何主动刷新**——设备清单只有下拉刷新会重拉。
  //    所以只要漏掉那一次回调，页面就一直停在「在线」。
  //
  // 云端判定本身的延迟（心跳超时，通常几十秒）是设备和云侧的事，App 改不了；
  // 能改的是别再漏。所以前台每 [onlinePollInterval] 读一次 SDK 的设备缓存
  // （[TuyaRepository.deviceOnlineStates]，**不发网络请求**），发现和本地不一致就更正。

  /// 前台轮询在线状态的间隔。读的是 SDK 本地缓存，没有网络开销。
  ///
  /// 2026-10-21 用户「读取涂鸦SDK的值都及时刷新，不延迟」：由 8 秒缩到 3 秒；同一拍顺带
  /// 让安装中 / 核验中的 OTA 现读一次 SDK 当前版本。
  static const Duration onlinePollInterval = Duration(seconds: 3);

  Timer? _onlinePoll;

  /// App 回到前台：立刻对一次在线状态，再把设备清单整体刷一遍，然后开始轮询。
  void resumeDeviceWatch() {
    if (!authenticated) return;
    for (final entry in _otaProgress.entries) {
      OtaDebugLog.app('App 回到前台，本地 ${_otaDescribe(entry.value)}', deviceId: entry.key);
    }
    // 切后台期间升级回调可能丢了、涂鸦也可能先放弃了：马上问一次 SDK，还在升级就接回。
    _resumeOtaTasks(afterBackground: true);
    unawaited(_pollOnlineStates());
    unawaited(_refreshDevicesForSession(ignoreErrors: true));
    _ensureOnlinePolling();
  }

  /// App 进后台：停轮询。后台读缓存没意义，回前台时会立刻补一次。
  void pauseDeviceWatch() {
    for (final entry in _otaProgress.entries) {
      if (entry.value.status == OtaStatus.running) {
        OtaDebugLog.app('App 进入后台，升级进行中 ${_otaDescribe(entry.value)}', deviceId: entry.key);
      }
    }
    _onlinePoll?.cancel();
    _onlinePoll = null;
  }

  void _ensureOnlinePolling() {
    if (_onlinePoll != null || !authenticated) return;
    _onlinePoll = Timer.periodic(onlinePollInterval, (timer) {
      if (!authenticated) {
        timer.cancel();
        _onlinePoll = null;
        return;
      }
      unawaited(_pollOnlineStates(periodic: true));
    });
  }

  /// 把 SDK 缓存里的在线标志对一遍，不一致就更正并记一条日志。
  Future<void> _pollOnlineStates({bool periodic = false}) async {
    if (!authenticated || _devices.isEmpty) return;
    // 推送漏了（MQTT 重连、切后台回来）时 OTA 结果也靠这一拍补读。
    for (final id in _otaProgress.keys.toList()) {
      checkOtaVerificationDeadline(id);
      // 前台弹层已每秒检查，三秒定时器不重复读。回前台、停滞和迟到核验仍照常补读。
      if (periodic &&
          OtaProgressLayer.isOpenFor(id) &&
          _otaProgress[id]?.status == OtaStatus.running &&
          !otaStalled(id)) {
        continue;
      }
      _scheduleOtaProbe(id);
    }
    // 网络恢复没有单独的监听：断网期间这一拍照样在跑，问 SDK 失败就等下一拍
    // （同一台最多 10 秒问一次），网一通就接回中断的升级。
    _resumeOtaTasks(afterBackground: false);
    final epoch = _sessionEpoch;
    final queried = {for (final device in _devices) device.id: device};
    final ids = _devices.map((device) => device.id).toList(growable: false);
    Map<String, bool> states;
    try {
      states = await _repository.deviceOnlineStates(ids);
    } catch (_) {
      // 读不到就算了，下一轮再说——这只是兜底，不该把任何东西拦下来。
      return;
    }
    if (epoch != _sessionEpoch || states.isEmpty) return;
    var changed = false;
    final next = <SmartPlanterDevice>[];
    for (final device in _devices) {
      final online = states[device.id];
      // A newer SDK event or refreshed snapshot takes precedence over this read.
      if (!identical(device, queried[device.id]) ||
          online == null ||
          online == device.online) {
        next.add(device);
        continue;
      }
      changed = true;
      _logInteraction('心跳 ← ${device.name} 变为${online ? '在线' : '离线'}');
      next.add(device.copyWith(online: online));
    }
    if (!changed) return;
    _devices = next;
    _syncMowerShutdownOnline();
    notifyListeners();
  }

  Future<void> _refreshDevicesForSession({required bool ignoreErrors}) async {
    final epoch = _sessionEpoch;
    // 清单查询期间到达的推送已由仓库逐个DP叠进新清单；这里只需要保护清单返回
    // **之后**（查家庭期间）才到的推送，所以基准取清单返回那一刻的设备。
    var listed = <String, SmartPlanterDevice>{};
    // 刷新开始时已有的设备：刷新期间被移出的，不能被这份旧清单带回来。
    final before = {for (final device in _devices) device.id};
    try {
      var devices = await _repository.getDevices();
      if (epoch != _sessionEpoch) return;
      listed = {for (final device in _devices) device.id: device};
      // 用缓存的家庭却一台设备都没读到：极可能这个家庭已经不是设备所在的那个
      // （用户在涂鸦 App 里删过家庭、或者当初记错了）。作废缓存，让涂鸦的家庭
      // 列表重新决定一次——以涂鸦返回的为准，本地那份只是缓存。
      if (devices.isEmpty && _pinnedHome != null) {
        await _dropPinnedHome();
        if (epoch != _sessionEpoch) return;
        devices = await _repository.getDevices();
        if (epoch != _sessionEpoch) return;
        listed = {for (final device in _devices) device.id: device};
      }
      _deviceLoadError = null;
      _deviceLoadOffline = false;
      // 设备清单是按家庭查的，把这次用的家庭一起记下来：上面那次 getDevices 已经
      // 把家庭解析并缓存在原生侧，这里只是把它读回来，不会再触发一次云端查询。
      final home = await _repository.currentHomeId().catchError((_) => '?');
      _lastHomeId = home;
      await _rememberHome(home);
      if (epoch != _sessionEpoch) return;
      // 设备清单以涂鸦为准。登录后不再顺带拉 getUserInfo / getUserProductList /
      // getUserProductPlantList——主流程只允许 getProductPlantList 一个后端调用。
      final latest = {for (final device in _devices) device.id: device};
      devices = [
        for (final device in devices)
          if (!before.contains(device.id) || latest.containsKey(device.id))
            device,
      ];
      _devices = devices.map((device) {
        final current = latest[device.id];
        if (current != null && !identical(current, listed[device.id])) {
          return current;
        }
        // A fresh SDK snapshot replaces old optimistic control values.
        _settingsOverrides[device.id] = device.settings;
        return _withLocalOverrides(device);
      }).toList();
      if (_devices.isEmpty) {
        _selectedDeviceId = null;
      } else if (_devices.every((item) => item.id != _selectedDeviceId)) {
        _selectedDeviceId = _devices.first.id;
      }
      _logDevices();
      _ensureOnlinePolling();
      _syncMowerShutdownOnline();
      notifyListeners();
      unawaited(_seedMowerShutdown(epoch));
      _refreshProductNames();
    } catch (error) {
      if (epoch != _sessionEpoch) return;
      // 失败不清空已有列表：断网重进时保留上一次拿到的设备，比直接白屏好。
      _deviceLoadError = _deviceLoadMessage(error);
      _deviceLoadOffline = !await _networkAvailable();
      if (epoch != _sessionEpoch) return;
      _logDevices();
      logDeviceListSnapshot();
      notifyListeners();
      if (!ignoreErrors) rethrow;
    }
  }

  /// 每次读设备列表都留一行日志（`adb logcat -s flutter` / Xcode 控制台可见）。
  /// 用户不再进联调页之后，这是现场唯一能翻到的记录，所以不按 debug 模式过滤。
  void _logDevices() => DebugLogGate.log('[devices] $sessionDiagnostics');

  static String _deviceLoadMessage(Object error) => switch (error) {
    TuyaException tuya => _diagnostic('涂鸦', tuya.code, tuya.message),
    ApiException api => _diagnostic(
      _apiSource(api.code),
      api.code,
      api.message,
    ),
    _ => _diagnostic('APP', 'device_list_failed', '设备列表读取失败：$error'),
  };

  SmartPlanterDevice _withLocalOverrides(SmartPlanterDevice device) {
    final plant =
        _plantForIdentifier(device.plantVariety) ?? _localPlantFor(device);
    final settings = _settingsOverrides[device.id];
    if (plant != null) {
      _plantOverrides[device.id] = plant;
      _plantedDevices.add(device.id);
    }
    if (plant == null && settings == null) return device;
    return device.copyWith(plant: plant, settings: settings);
  }

  Future<AppUser> _loginTuyaAccount(BackendAuthAccount backendAccount) async {
    try {
      await _repository.loginWithUid(
        uid: backendAccount.tuyaAccount,
        password: backendAccount.tuyaPassword,
        countryCode: backendAccount.countryCode,
      );
    } catch (_) {
      // Do not leave a valid APP token paired with a failed Tuya session.
      _backend.clearSession();
      rethrow;
    }
    return AppUser(
      id: backendAccount.tuyaAccount,
      nickname: backendAccount.nickname,
      account: backendAccount.account,
      avatarUrl: backendAccount.avatarUrl,
    );
  }

  /// 没有后端会话时按「登录失效」报错，图库上传和纪念日保存共用
  /// 这一句，避免无 token 的请求打出去再靠 401 兜回来。
  void _requireBackendSession() {
    if (_backend.enabled && _backend.hasSession) return;
    throw const ApiException('BACKEND_SESSION_REQUIRED', 'APP 后端登录状态已失效，请重新登录');
  }

  Future<void> _refreshBackendImages(String deviceId) async {
    final images = await _backend.getImages(deviceId);
    _backendAnimations[deviceId] = images
        .map(
          (image) => AnimationAsset(
            id: image.id.toString(),
            name: image.name,
            path: image.url,
            createdAt: DateTime.now(),
            synced: true,
          ),
        )
        .toList(growable: true);
    notifyListeners();
  }

  void _rememberPlants(Iterable<PlantProfile> plants) {
    for (final plant in plants) {
      final identifier = _plantKey(plant.tuyaIdentifier);
      if (identifier.isNotEmpty) _knownPlantsByIdentifier[identifier] = plant;
    }
  }

  /// 植物标识的归一化键。
  ///
  /// 新契约里 DP 116 与后台「涂鸦标识 ID」都是数字，但两边到手时的形态不一定
  /// 一样（设备可能报 `0`、`"0"` 甚至 `0.0`，后台字段是字符串）。能解析成整数就
  /// 一律按整数比，解析不出来才退回小写字符串——老固件报的 `tuYaRemark` 标识符
  /// 走的就是后面这条。
  static String _plantKey(String value) {
    final normalized = value.trim().toLowerCase();
    if (normalized.isEmpty) return '';
    final id = PlantVariety.parse(normalized);
    return id == null ? normalized : '$id';
  }

  PlantProfile? _plantForIdentifier(String identifier) {
    final normalized = _plantKey(identifier);
    if (normalized.isEmpty) return null;
    return _knownPlantsByIdentifier[normalized];
  }

  void _setPlantSelection(
    String deviceId,
    PlantProfile plant, {
    bool notify = true,
  }) {
    _rememberPlants(<PlantProfile>[plant]);
    _plantedDevices.add(deviceId);
    _plantOverrides[deviceId] = plant;
    final index = _devices.indexWhere((device) => device.id == deviceId);
    if (index >= 0) {
      _devices[index] = _devices[index].copyWith(
        plant: plant,
        plantVariety: plant.tuyaIdentifier,
      );
    }
    if (notify) notifyListeners();
  }

  void _clearLocalSession() {
    _sessionEpoch++;
    _user = null;
    _devices = <SmartPlanterDevice>[];
    _productNames.clear();
    _productNameProbes.clear();
    _customDeviceNames.clear();
    _otaProgress.clear();
    _otaTiming.clear();
    _otaUpdatedAt.clear();
    _otaVerificationStartedAt.clear();
    _pendingOtaVersion.clear();
    _reportedOtaVersion.clear();
    _otaBaseline.clear();
    _otaBaselineRead.clear();
    _otaProbing.clear();
    _otaProbeAgain.clear();
    _otaLateTarget.clear();
    _otaConcludedAt.clear();
    _otaConcluding.clear();
    _otaConclusionNotices.clear();
    _otaInterruptedAt.clear();
    _otaResumeCheckedAt.clear();
    _otaResuming.clear();
    _firmwareQueries.clear();
    _availableFirmware.clear();
    _mowerShutdown.clear();
    _clearMowerMachineLogs();
    _deviceLoadError = null;
    _deviceLoadOffline = false;
    _pinnedHome = null;
    _backendSessionError = null;
    _plantedDevices.clear();
    _plantOverrides.clear();
    _settingsOverrides.clear();
    _dpReportRevisions.clear();
    _liveSamples.clear();
    _chartSeriesCache.clear();
    _backendDevices.clear();
    _backendAnimations.clear();
    _knownPlantsByIdentifier.clear();
    _animations.clear();
    // `_memorials` deliberately survives a logout: without the backend it is
    // the only record of which DP 154 ids exist and what they are titled. It
    // is keyed by device id, which belongs to the planter rather than to the
    // account. The session-only DP 154 bookkeeping below does not.
    _reportedMemorials.clear();
    _memorialsSaving.clear();
    _memorialsDeleted.clear();
    _rePairingFrom = null;
    _selectedDeviceId = null;
    _backendUserId = null;
    // The native token belongs to the account that fetched it.
    _activatorTokenAt = null;
    ImageCacheCleanup.clearAll();
  }

  String _normalizeAccount(String account, LoginRegion region) {
    final normalized = account.trim();
    return AuthValidator.account(normalized, region);
  }
}
