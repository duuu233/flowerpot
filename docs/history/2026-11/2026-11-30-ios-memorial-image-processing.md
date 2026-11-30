# iOS 新增纪念日上传图片提示「图片处理失败」

> 文档类型：Historical Change Record
> 日期：2026-11-30；环境：远程 SSH 服务器
> 分支与起始版本：main / bfe2ae2

## 依据与范围

用户反馈（花盆）：新增纪念日选「图片」上传，iOS 提示「图片处理失败，换一张图片再试」，Android 手机正常上传。

提示来自 `MemorialEditPage._pickImage`：选完图先经 `UploadImage.prepare` 压成设备口径（Baseline 4:2:0、≤ 320 × 240、宽高取偶、≤ 500 KB），返回 null 就弹这句、不上传。也就是说失败发生在压缩这一步，还没走到上传接口。

## 原因

`UploadImage.prepare` 用 `dart:ui` 解码并按目标尺寸缩放，再 `toByteData(rawRgba)` 读回 8 位像素交给 `package:image` 编码。两端走的是同一段 Dart 代码，iOS 与 Android 的差别在交给它的那张图和引擎的解码方式：

- **iOS 上 Flutter 默认开广色域**：Info.plist 没写 `FLTEnableWideGamut` 时引擎按开处理（硬件支持即开）。本项目没写这个键。
- **iPhone 拍的照片是 Display P3**（10 位 HEIF）。image_picker_ios（锁定 0.8.13+6）在设置了 `imageQuality` 时把 HEIF 转成 JPEG，保留 P3 色彩配置。
- 引擎遇到 P3 图会解成 10 位扩展 sRGB 纹理（不透明图 `BGR_101010x_XR`），之后的缩放、读回 RGBA 都要处理这种格式。Android 不开广色域，照片解出来就是普通 8 位 RGBA。上游也出过 iPhone 照片读回 PNG 后颜色错乱的问题（flutter/flutter#173400，引擎侧已修）。
- 原代码遇到读回为 null、编码失败时直接返回 null，**不写日志**，只有抛异常的那一路写了控制台日志，联调日志框里看不到任何原因。

服务器上无法真机确认到底断在解码、缩放还是读回哪一步，因此修法不押在某一步上，而是按结果分流，并补上日志。

## 改动

- `lib/src/shared/media/upload_image.dart`
  - 两条解码路：先走 `dart:ui`（快、按目标尺寸解码）。解出来 `ui.Image.colorSpace` 不是 sRGB（广色域）时不再读回；读回为 null、像素长度与宽高对不上、编码超限或任何一步抛错，也都改走 `package:image` 纯 Dart 解码（`encodeWithDart`），不直接判失败。
  - Dart 解码只解第一帧，EXIF 方向照样摆正（JPEG 解码时自带，其余格式调用 `bakeOrientation`），16 位图先转 8 位；之后和原来同一套出图规则（`_fitAndEncode`：进框、取偶、Baseline 4:2:0、按质量档压到 500 KB 以内）。成品去掉 EXIF / ICC，只留 JFIF 头，与 `dart:ui` 那条路编出来的段结构一致。
  - Dart 解码不读 ICC，P3 的数值按 sRGB 理解，颜色比原图略淡；它要把整张原图铺开，比 `dart:ui` 慢、占内存多，所以只当退路。
  - `prepare` 新增可选参数 `log`，每次处理写一行联调日志：`图片处理 ✓ <格式 大小> <系统解码 原图尺寸 / Dart 解码> → 宽×高 · 大小`、`图片处理 ↻ … 系统解码不可用（原因），改用 Dart 解码`、`图片处理 ✗ …`（同时打控制台）。
- `memorial_edit_page.dart`、`animations_page.dart`：调用 `prepare` 时传 `log: state.logNote`。自定义图片页目前没有入口，一并改是为了两处共用同一套行为。
- 没有让选图器先缩图（`pickImage` 的 `maxWidth` / `maxHeight`）：锁定的 image_picker_ios 0.8.13+6 早于上游「修复 iOS 缩放 10 位图片」（0.8.13+8），iPhone 照片正是 10 位，打开缩图反而可能在选图器那一步出问题。升级插件需要本地 `flutter pub upgrade` 并验证，本次没动依赖。
- 测试 `test/shared/upload_image_test.dart`：新增 Dart 解码退路四例（EXIF 方向 6 的 640 × 480 竖拍照片出 180 × 240 Baseline 4:2:0；成品无 EXIF / ICC 段；16 位 PNG 进框；HEIF 头返回 null）。顺带修正同文件里 `targetSize(1, 1)` 的旧期望：自 2026-09 设备端 1.0.13 取偶规则起，结果是 (2, 2)（`upload_image_even_size_test.dart` 已按此断言），原期望 (1, 1) 与代码不一致。

## 验证

- 服务器没有 Flutter / Dart 工具链，未运行 `dart analyze`、`flutter test`，未编译、未真机。
- 用到的 `package:image` 4.10.1 接口（`decodeImage(frame:)`、`exif.imageIfd.hasOrientation` / `orientation`、`bakeOrientation`、`Image.convert(format:)`、`Image.exif` / `iccProfile`、`ExifData()`、JPEG 编码器写 APP1 / APP2 的条件）已逐个对照该版本源码；`ui.Image.colorSpace` 对照 Flutter API 文档；iOS 默认开广色域对照引擎源码；image_picker_ios 把 HEIF 转 JPEG 对照的是插件主干源码（Swift 迁移版，锁定的 0.8.13+6 是迁移前的 Objective-C 版，按迁移说明为同一逻辑）。
- 需本地运行：`dart analyze lib test`、`flutter test test/shared/upload_image_test.dart test/upload_image_even_size_test.dart`。
- 需 iOS 真机：新增纪念日 → 图片 → 分别选相机拍的照片（含竖拍）、截图、从网上存的图，确认能预览并保存、颜色和方向正常，设备上能显示；联调日志里看「图片处理」那一行走的是哪条路、原图格式与尺寸。Android 同样选一张照片确认仍走「系统解码」、行为不变。

## 回滚

还原上述四个文件即可；不涉及存储、协议、接口与原生桥接。
