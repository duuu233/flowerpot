import '../../core/config/debug_log_gate.dart';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;

/// 上传前在前端把图片压成花盆能下载、能显示的那一张（2026-09-17 口径，随固件
/// 1.0.12 的「图片下载」一起定的）。
///
/// 两处上传共用：定制动画（`AnimationsPage`，走 `setUserProductUpload`，再由
/// DP142 `dl_url` 通知花盆下载）和纪念日图片（`MemorialEditPage`，走
/// `setFileUpload`，URL 进 DP154 的帧）。两条路最终都是**花盆自己把图下载下来、
/// 在那块 320 × 240 的屏幕上显示**，固件的解码器只认一种图：
///
/// - **JPG Baseline，不能是 Progressive**。`package:image` 的 JPEG 编码器只写
///   `SOF0`（baseline），根本没有渐进模式，这一条由编码器保证。
/// - **4:2:0 采样**：`img.JpegChroma.yuv420`。⚠️ `encodeJpg` 的默认值是
///   `yuv444`，**必须显式传**，漏了就是 4:4:4。
/// - **尺寸 ≤ [maxWidth] × [maxHeight]**：宽、高**各自**不超过一边，等比缩放，
///   任意宽高比都行（设备居中显示）。**小图不放大。**
/// - **宽、高都必须是偶数**（设备端 1.0.13 §1.1 新增的硬约束，`w &= ~1; h &= ~1`）：
///   设备输出 RGB565，宽度为奇数时解码器直接失败、屏上显示失败页，而**手机这边
///   一点提示都没有**。实测案例：179 × 240 除了宽是奇数其余全合格，照样解不出来；
///   9:16 的竖图（1080 × 1920）等比缩进框会得到 135 × 240，同样中招 —— 也就是说
///   凡是非 4:3 的图都可能踩上，不是个别现象。
/// - **单文件 ≤ [maxBytes]**。
///
/// ⚠️ 尺寸口径和 2026-09-16 那一版不一样：上一版是「总像素 ≤ 480,000」，按总像素
/// 算竖图能留到 600 × 800；现在这个 320 × 240 是**设备屏幕的框**，一张 240 × 320
/// 的竖图总像素没超、高度却超出屏幕一截，设备居中显示就只能把上下裁掉。所以这一
/// 版按框缩，不按总像素。
///
/// 实现上解码和缩放交给 `dart:ui`（Skia，原生、按目标尺寸解码，不会先把整张
/// 4000×3000 铺成 48 MB 的位图），只有 JPEG 编码用 `package:image`——`dart:ui`
/// 只能编 PNG，也给不了 4:2:0。编码放在 [compute] 的后台 isolate 里，不卡 UI。
///
/// ⚠️ **压不出合格的图就不传**（2026-09-17 改口径）：[prepare] 返回 null，两处
/// 调用都提示「图片处理失败」并中止上传。上一版是「压不动就原样传原图」，那时候
/// 压缩只是省流量；现在格式是**设备解码器的硬要求**，传一张 Progressive 或者超框
/// 的图上去，花盆下载完显示不出来，手机上却一切正常——比当场报错难查得多。
///
/// ⚠️ **两条解码路**（2026-11-30：iOS 新增纪念日选图提示「图片处理失败」，Android
/// 正常）：先走上面的 `dart:ui`；它给不出可靠的 8 位 sRGB 像素时，改用
/// `package:image` 纯 Dart 解码（[encodeWithDart]），出图规则完全一样。
///
/// - iOS 上 Flutter 默认开广色域（Info.plist 没写 `FLTEnableWideGamut` 即为开），
///   iPhone 拍的照片是 Display P3，选图器转成 JPEG 时保留 P3 色彩配置，引擎把它
///   解成 10 位扩展 sRGB 的纹理，之后的缩放、读回 RGBA 都走这种格式；Android
///   不开广色域，照片解出来就是普通 8 位 RGBA，所以只有 iOS 出问题。服务器上没法
///   真机确认具体断在解码、缩放还是读回，于是按结果分流：解出来 `colorSpace` 不是
///   sRGB 的一律不读回（上游有过 iPhone 照片读回后颜色错乱的问题），读不到像素、
///   像素长度和宽高对不上、或者任何一步抛错，也都改走 Dart 解码，不直接判失败。
/// - Dart 解码不读 ICC：P3 的数值按 sRGB 理解，颜色比原图略淡，对设备那块小屏可以
///   接受。它要把整张原图铺开再缩，比 `dart:ui` 慢、占内存多（后台 isolate 里跑，
///   页面上有进度圈），所以只当退路，不当主路。EXIF 方向照样摆正（JPEG 解码时
///   自带，其余格式 `bakeOrientation`），与 `dart:ui` 一致。
/// - 不让选图器先缩图（`pickImage` 的 `maxWidth` / `maxHeight`）：现用的
///   image_picker_ios 0.8.13+6 早于上游「修复 iOS 缩放 10 位图片」（0.8.13+8），
///   iPhone 照片正是 10 位，开了反而可能在选图器那一步出问题。
/// - 每次处理在联调日志里留一行「图片处理 ✓ / ↻ / ✗」（[prepare] 的 `log`），
///   写明原图格式、大小、走的哪条路和失败原因，iOS 再出问题看这一行即可。
abstract final class UploadImage {
  /// 宽度上限，就是设备屏幕的宽。
  static const maxWidth = 320;

  /// 高度上限，就是设备屏幕的高。
  static const maxHeight = 240;

  /// 单文件上限，500 KB。
  static const maxBytes = 500 * 1024;

  /// JPEG 质量档：先按第一档编，超了 [maxBytes] 再往下降。
  ///
  /// 320 × 240 的 4:2:0 图按 85 编出来通常就二三十 KB，离 500 KB 差着一个数量级，
  /// 后面几档实际上用不到；留着是为了「上限是硬的」这句话在代码里也成立。
  static const _qualitySteps = <int>[85, 75, 65, 55, 45, 35];

  /// 把 [sourcePath] 处理成可以上传的文件，返回处理后的路径。
  ///
  /// 返回 null 表示**没能做出一张合格的图**（两条解码路都没解开、编码失败、或者
  /// 降到最低质量仍然超过 [maxBytes]）。调用方必须中止上传并告诉用户，不要退回原图。
  ///
  /// 原图就算已经够小也照样重编一遍：选图器交上来的那张是什么采样、是不是
  /// Progressive，App 这边看不出来，只有经过自己的编码器才能保证 Baseline +
  /// 4:2:0。重编一张 320 × 240 的图只有几毫秒。
  ///
  /// [log] 收联调日志行（页面传 `FlowerpotState.logNote`），成功、改走 Dart 解码、
  /// 失败各一行；同样的内容也打到控制台。
  static Future<String?> prepare(
    String sourcePath, {
    void Function(String line)? log,
  }) async {
    void note(String line) {
      DebugLogGate.log('[upload] $line');
      log?.call(line);
    }

    final Uint8List bytes;
    try {
      bytes = await File(sourcePath).readAsBytes();
    } catch (error) {
      note('图片处理 ✗ 读不到选中的图片：$error');
      return null;
    }
    final source = _describe(bytes);

    _Encoded? result;
    String route;
    try {
      final (pixels, sourceSize) = await _decodeNative(bytes);
      final encoded = await compute(_encodeJpeg, pixels);
      if (encoded == null) {
        throw _NativeUnavailable(
          '$sourceSize 编码后仍超过 ${maxBytes ~/ 1024} KB',
        );
      }
      result = encoded;
      route = '系统解码 $sourceSize';
    } catch (error) {
      final reason = error is _NativeUnavailable ? error.reason : '$error';
      note('图片处理 ↻ $source 系统解码不可用（$reason），改用 Dart 解码');
      try {
        result = await compute(encodeWithDart, bytes);
      } catch (dartError) {
        note('图片处理 ✗ $source Dart 解码出错：$dartError');
        return null;
      }
      route = 'Dart 解码';
    }
    if (result == null) {
      note(
        '图片处理 ✗ $source Dart 解码也没做出合格的图'
        '（解不开，或压不到 ${maxBytes ~/ 1024} KB 以内）',
      );
      return null;
    }
    try {
      final path = await _write(result.bytes, sourcePath);
      note(
        '图片处理 ✓ $source $route → '
        '${result.width}×${result.height} · ${_size(result.bytes.length)}',
      );
      return path;
    } catch (error) {
      note('图片处理 ✗ 写临时文件失败：$error');
      return null;
    }
  }

  /// `dart:ui` 那条路：按目标尺寸解码，读回 8 位 RGBA，连同原图尺寸（日志用）一起
  /// 返回。给不出**可靠的 8 位 sRGB 像素**就抛 [_NativeUnavailable]，由 [prepare]
  /// 改走 [encodeWithDart]。
  static Future<((Uint8List, int, int), String)> _decodeNative(
    Uint8List bytes,
  ) async {
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? image;
    try {
      // 缓冲区不手动 dispose：`ImageDescriptor` 拿着它，Flutter 自己的
      // `PaintingBinding.instantiateImageCodecWithSize` 也是只放 descriptor。
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final sourceSize = '${descriptor.width}×${descriptor.height}';
      final (targetWidth, targetHeight) = targetSize(
        descriptor.width,
        descriptor.height,
      );
      codec = await descriptor.instantiateCodec(
        targetWidth: targetWidth,
        targetHeight: targetHeight,
      );
      image = (await codec.getNextFrame()).image;
      // iOS 广色域：P3 照片解成扩展 sRGB，读回 8 位 RGBA 不可靠，交给 Dart 解码。
      if (image.colorSpace != ui.ColorSpace.sRGB) {
        throw _NativeUnavailable('$sourceSize 广色域 ${image.colorSpace.name}');
      }
      // Skia 有时会给出比请求值大一点的尺寸（按整数倍采样），按它实际给的算，
      // 否则 RGBA 的字节数和宽高对不上，编出来是一张斜的图。超出框的那点差额由
      // [_encodeJpeg] 再收一次——320 × 240 是设备的硬框，不能「大一点点」。
      final decodedWidth = image.width;
      final decodedHeight = image.height;
      final raw = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (raw == null) {
        throw _NativeUnavailable('$sourceSize 读不回像素');
      }
      if (raw.lengthInBytes != decodedWidth * decodedHeight * 4) {
        throw _NativeUnavailable(
          '$sourceSize 读回 ${raw.lengthInBytes} 字节，'
          '与 $decodedWidth×$decodedHeight 对不上',
        );
      }
      final rgba = raw.buffer.asUint8List(raw.offsetInBytes, raw.lengthInBytes);
      return ((rgba, decodedWidth, decodedHeight), sourceSize);
    } finally {
      image?.dispose();
      codec?.dispose();
      descriptor?.dispose();
    }
  }

  /// 等比缩进 [maxWidth] × [maxHeight] 的框、并把宽高各自**向下取偶**之后的尺寸。
  /// 已经在框里的不放大，但奇数边仍会被削掉 1 像素（取偶是设备的硬约束，见类文档）。
  ///
  /// 单独抽出来是为了能直接测：这一步是整段逻辑里唯一会算错的地方（缩放系数、
  /// 取整之后又超回去、1 像素宽的图被算成 0）。
  static (int, int) targetSize(int width, int height) {
    if (width <= 0 || height <= 0) return (width, height);
    // 已经在框里也要过一遍取偶：**奇数边本身就是不合格的图**，不只是超框才要处理
    //（135 × 240 就在框里，设备照样解不出来）。
    if (width <= maxWidth && height <= maxHeight) {
      return (_even(width), _even(height));
    }
    // 先判**哪条边先顶到框**，再让那条边取整数框值、另一条按比例算。
    //
    // ⚠️ 原来是「算一个 scale 再两边各乘一遍」，会被浮点咬：16:9 的 1920 × 1080
    // 走 `scale = 320/1920 = 0.16666666666666666`，`1920 × scale = 319.99999999999994`，
    // floor 之后是 **319**（高同理成 179）—— 最常见的手机横拍照片反而两边都成了奇数，
    // 正是设备解不出来的那种图。按下面这样算，先顶到框的那条边直接取 320 / 240，
    // 另一条是整数乘除（`1080 × 320 ÷ 1920 = 180.0`，没有误差）。
    final widthHitsFirst = maxWidth * height <= maxHeight * width;
    final fitWidth = widthHitsFirst
        ? maxWidth
        : math.max(1, (width * maxHeight / height).floor());
    final fitHeight = widthHitsFirst
        ? math.max(1, (height * maxWidth / width).floor())
        : maxHeight;
    return (_even(fitWidth), _even(fitHeight));
  }

  /// 向下取偶，**下限 2**（设备端 1.0.13 §1.1 #4：`w &= ~1`）。
  ///
  /// 往下取而不是往上取：往上会超出 320 × 240 那个框。下限给 2 而不是 0 ——
  /// 1 像素宽的图取偶会变成 0，那就没有图了；这种退化尺寸本来也显示不出什么，
  /// 给 2 只是别让它变成一张非法的空图。
  static int _even(int value) => value <= 2 ? 2 : value & ~1;

  /// 后台 isolate 里跑：`dart:ui` 读回的 RGBA → Baseline 4:2:0 JPEG，见 [_fitAndEncode]。
  static _Encoded? _encodeJpeg((Uint8List, int, int) job) {
    final (rgba, width, height) = job;
    final image = img.Image.fromBytes(
      width: width,
      height: height,
      bytes: rgba.buffer,
      bytesOffset: rgba.offsetInBytes,
      numChannels: 4,
    );
    return _fitAndEncode(image);
  }

  /// 退路：整张交给 `package:image` 纯 Dart 解码，再按同一套规则出图（后台 isolate
  /// 里跑）。解不开（例如 HEIF，选图器一般已经转成 JPEG）返回 null。
  ///
  /// 只解第一帧（动图不铺满所有帧）；EXIF 方向先摆正再算框，竖拍的照片才是竖图；
  /// 16 位 PNG 之类先转成 8 位再编码。
  ///
  /// 返回类型写全而不用 [_Encoded]，免得公开方法签名里出现私有类型。
  @visibleForTesting
  static ({Uint8List bytes, int width, int height})? encodeWithDart(
    Uint8List bytes,
  ) {
    final decoded = img.decodeImage(bytes, frame: 0);
    if (decoded == null) return null;
    final ifd = decoded.exif.imageIfd;
    var image = ifd.hasOrientation && ifd.orientation != 1
        ? img.bakeOrientation(decoded)
        : decoded;
    if (image.format != img.Format.uint8) {
      image = image.convert(format: img.Format.uint8);
    }
    return _fitAndEncode(image);
  }

  /// 缩进框（[targetSize]，已在框内的只取偶）后编成 Baseline 4:2:0 JPEG，超过
  /// [maxBytes] 就降一档质量重编；最低一档还超就返回 null（宁可不传，也不给设备
  /// 一张它显示不了的图）。
  static _Encoded? _fitAndEncode(img.Image source) {
    var image = source;
    // `dart:ui` 给大了的那点差额、Dart 解码的整张原图都在这里收进框。
    final (fitWidth, fitHeight) = targetSize(image.width, image.height);
    if (fitWidth != image.width || fitHeight != image.height) {
      image = img.copyResize(
        image,
        width: fitWidth,
        height: fitHeight,
        interpolation: img.Interpolation.average,
      );
    }
    // 成品只留像素：EXIF（方向已经摆正）和 ICC 不写进去，段结构和 `dart:ui` 那条路
    // 编出来的一样，只有 JFIF 头，免得设备解码器碰上它没见过的 APP 段。
    image
      ..exif = img.ExifData()
      ..iccProfile = null;
    var encoded = _encodeBaseline(image, _qualitySteps.first);
    for (final quality in _qualitySteps.skip(1)) {
      if (encoded.length <= maxBytes) break;
      encoded = _encodeBaseline(image, quality);
    }
    if (encoded.length > maxBytes) return null;
    return (bytes: encoded, width: image.width, height: image.height);
  }

  /// Baseline（`SOF0`）+ 4:2:0 的 JPEG。`chroma` 不传就是 4:4:4，设备不收。
  static Uint8List _encodeBaseline(img.Image image, int quality) =>
      img.encodeJpg(image, quality: quality, chroma: img.JpegChroma.yuv420);

  /// 写进系统临时目录，文件名沿用原图的主名 + `.jpg`。
  ///
  /// 上传走的是 `MultipartFile.fromPath`，文件名就是后端存下来的名字，所以名字
  /// 要保持可读；带上时间戳免得连传两张同名图时互相覆盖。
  static Future<String> _write(Uint8List bytes, String sourcePath) async {
    final directory = Directory(
      '${Directory.systemTemp.path}/flowerpot_upload',
    );
    if (!directory.existsSync()) await directory.create(recursive: true);
    final base = sourcePath
        .split(RegExp(r'[/\\]'))
        .last
        .replaceAll(RegExp(r'\.[^.]*$'), '');
    final stem = base.isEmpty ? 'image' : base;
    final file = File(
      '${directory.path}/${stem}_${DateTime.now().millisecondsSinceEpoch}.jpg',
    );
    await file.writeAsBytes(bytes, flush: true);
    return file.path;
  }

  /// 日志里的原图说明：按文件头认格式，加上大小，例如「JPEG 2.3 MB」。
  static String _describe(Uint8List bytes) =>
      '${_formatOf(bytes)} ${_size(bytes.length)}';

  static String _formatOf(Uint8List bytes) {
    bool at(int offset, List<int> magic) {
      if (bytes.length < offset + magic.length) return false;
      for (var i = 0; i < magic.length; i++) {
        if (bytes[offset + i] != magic[i]) return false;
      }
      return true;
    }

    if (at(0, const [0xFF, 0xD8])) return 'JPEG';
    if (at(0, const [0x89, 0x50, 0x4E, 0x47])) return 'PNG';
    if (at(0, const [0x47, 0x49, 0x46])) return 'GIF';
    if (at(0, const [0x52, 0x49, 0x46, 0x46]) &&
        at(8, const [0x57, 0x45, 0x42, 0x50])) {
      return 'WebP';
    }
    if (at(4, const [0x66, 0x74, 0x79, 0x70])) return 'HEIF';
    return '未知格式';
  }

  static String _size(int bytes) => bytes >= 1024 * 1024
      ? '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB'
      : '${(bytes / 1024).ceil()} KB';
}

/// 压好的一张图：JPEG 字节与成品宽高。
typedef _Encoded = ({Uint8List bytes, int width, int height});

/// `dart:ui` 那条路给不出可靠像素，[UploadImage.prepare] 据此改走 Dart 解码。
class _NativeUnavailable implements Exception {
  const _NativeUnavailable(this.reason);

  final String reason;

  @override
  String toString() => reason;
}
