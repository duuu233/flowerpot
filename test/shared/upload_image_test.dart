import 'dart:typed_data';

import 'package:flowerpot/src/shared/media/upload_image.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// 2026-09-17（随固件 1.0.12 的图片下载）：定制动画和纪念日图片上传前压成设备能
/// 显示的那一张——JPG Baseline、4:2:0、**≤ 320 × 240**、≤ 500 KB。
///
/// 尺寸口径从 09-16 那版的「总像素 ≤ 480,000」换成了**设备屏幕的框**：屏幕只有
/// 240 高，按总像素算出来的 240 × 320 竖图高度超出屏幕，居中显示会被裁掉两头。
///
/// 这里只测算尺寸那一步——解码、编码要跑 Skia 和后台 isolate，真机上才有意义；
/// 会算错的地方全在这个纯函数里。Baseline 和 4:2:0 由 `package:image` 的编码器
/// 保证（它只写 `SOF0`，chroma 显式传 `yuv420`），不在这里测。
void main() {
  test('上限就是设备屏幕的 320 × 240 和 500 KB', () {
    expect(UploadImage.maxWidth, 320);
    expect(UploadImage.maxHeight, 240);
    expect(UploadImage.maxBytes, 500 * 1024);
  });

  test('框里的图原样返回，小图不放大', () {
    expect(UploadImage.targetSize(320, 240), (320, 240));
    expect(UploadImage.targetSize(200, 150), (200, 150));
    expect(UploadImage.targetSize(120, 200), (120, 200));
    // 退化尺寸按取偶规则兜到 2（设备端 1.0.13，见 upload_image_even_size_test）。
    expect(UploadImage.targetSize(1, 1), (2, 2));
  });

  test('横图缩到贴着 320 那一边，长宽比不变', () {
    expect(UploadImage.targetSize(4000, 3000), (320, 240));

    final (width, height) = UploadImage.targetSize(4000, 2000);

    expect(width, 320);
    expect(height, 160);
  });

  test('竖图缩到贴着 240 那一边，高度不许超出屏幕', () {
    final (width, height) = UploadImage.targetSize(3000, 4000);

    expect(height, 240);
    expect(width, 180);
    // 按总像素算会得到 240 × 320——总像素没超，高度却超出屏幕一截。
    expect(height, lessThanOrEqualTo(UploadImage.maxHeight));
  });

  test('只超一边的图也按框缩', () {
    // 宽没超、高超了：只按高度缩。
    expect(UploadImage.targetSize(300, 480), (150, 240));
    // 高没超、宽超了：只按宽度缩。
    expect(UploadImage.targetSize(640, 200), (320, 100));
  });

  test('极端长宽比也压得进框，且不会算出 0', () {
    for (final size in const <(int, int)>[
      (100000, 4),
      (4, 100000),
      (20000, 1),
      (9000, 9000),
    ]) {
      final (width, height) = UploadImage.targetSize(size.$1, size.$2);
      expect(width, greaterThan(0), reason: '$size');
      expect(height, greaterThan(0), reason: '$size');
      expect(width, lessThanOrEqualTo(UploadImage.maxWidth), reason: '$size');
      expect(height, lessThanOrEqualTo(UploadImage.maxHeight), reason: '$size');
    }
  });

  test('拿不到尺寸时不硬算', () {
    expect(UploadImage.targetSize(0, 0), (0, 0));
    expect(UploadImage.targetSize(-1, 10), (-1, 10));
  });

  // 2026-11-30：iOS 上 iPhone 照片是 Display P3，`dart:ui` 解成广色域后读不回可靠的
  // 8 位像素，改走 `package:image` 纯 Dart 解码。这条路不碰 Skia，测试里能直接跑。
  group('Dart 解码退路', () {
    test('竖拍照片按 EXIF 方向摆正后再进框，成品是 Baseline 4:2:0', () {
      // 按传感器方向存成 640 × 480 横图，EXIF 方向 6（显示时顺时针转 90°）= 竖拍。
      final source = img.Image(width: 640, height: 480);
      source.exif.imageIfd.orientation = 6;

      final result = UploadImage.encodeWithDart(img.encodeJpg(source));

      expect(result, isNotNull);
      expect((result!.width, result.height), (180, 240));
      final sof = _sof0(result.bytes);
      expect(sof, isNotNull, reason: '必须是 Baseline（SOF0），不能是 Progressive');
      expect((sof!.width, sof.height), (180, 240));
      expect(sof.lumaSampling, 0x22, reason: '4:2:0 的亮度采样因子是 2×2');
      expect(result.bytes.length, lessThanOrEqualTo(UploadImage.maxBytes));
    });

    test('成品不带 EXIF：方向已经摆正，只留 JFIF 头', () {
      final source = img.Image(width: 640, height: 480);
      source.exif.imageIfd.orientation = 6;

      final result = UploadImage.encodeWithDart(img.encodeJpg(source))!;
      final markers = _markersBeforeScan(result.bytes);

      expect(markers.first, 0xE0, reason: 'JFIF APP0');
      expect(markers, isNot(contains(0xE1)), reason: 'EXIF APP1');
      expect(markers, isNot(contains(0xE2)), reason: 'ICC APP2');
    });

    test('16 位 PNG 先转 8 位再编码，照样进框', () {
      final source = img.Image(
        width: 400,
        height: 300,
        format: img.Format.uint16,
      );

      final result = UploadImage.encodeWithDart(img.encodePng(source));

      expect(result, isNotNull);
      expect((result!.width, result.height), (320, 240));
      expect(_sof0(result.bytes)?.lumaSampling, 0x22);
    });

    test('解不开的数据（HEIF 头）返回 null，交给调用方提示失败', () {
      final heif = Uint8List.fromList([
        0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, // size + 'ftyp'
        0x68, 0x65, 0x69, 0x63, 0x00, 0x00, 0x00, 0x00, // 'heic'
        0x6D, 0x69, 0x66, 0x31, 0x68, 0x65, 0x69, 0x63, // 'mif1heic'
        ...List<int>.filled(16, 0),
      ]);

      expect(UploadImage.encodeWithDart(heif), isNull);
    });
  });
}

/// 扫描数据（SOS）之前的所有段标记，例如 `[0xE0, 0xDB, 0xC0, 0xC4]`。
List<int> _markersBeforeScan(Uint8List jpeg) {
  final markers = <int>[];
  var i = 2; // 跳过 SOI
  while (i + 4 <= jpeg.length && jpeg[i] == 0xFF) {
    final marker = jpeg[i + 1];
    if (marker == 0xDA) break;
    markers.add(marker);
    i += 2 + ((jpeg[i + 2] << 8) | jpeg[i + 3]);
  }
  return markers;
}

/// SOF0（Baseline）里的宽、高和第一个分量（亮度）的采样因子；没有 SOF0 返回 null。
({int width, int height, int lumaSampling})? _sof0(Uint8List jpeg) {
  var i = 2;
  while (i + 4 <= jpeg.length && jpeg[i] == 0xFF) {
    final marker = jpeg[i + 1];
    if (marker == 0xDA) return null;
    if (marker == 0xC0 && i + 11 < jpeg.length) {
      return (
        height: (jpeg[i + 5] << 8) | jpeg[i + 6],
        width: (jpeg[i + 7] << 8) | jpeg[i + 8],
        lumaSampling: jpeg[i + 11],
      );
    }
    i += 2 + ((jpeg[i + 2] << 8) | jpeg[i + 3]);
  }
  return null;
}
