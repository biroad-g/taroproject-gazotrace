import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image_overlay_compare/utils/auto_align.dart';

Future<ui.Image> _load(String name) async {
  final bytes = File('assets/samples/$name').readAsBytesSync();
  final codec = await ui.instantiateImageCodec(bytes);
  final frame = await codec.getNextFrame();
  return frame.image;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('auto registration aligns the two business card photos', () async {
    final base = await _load('meishi_base.jpg');
    final overlay = await _load('meishi_overlay.jpg');

    final result = await registerOverlayImages(base, overlay);
    expect(result, isNotNull);
    // ignore: avoid_print
    print('residual=${result!.residual} refined=${result.refined}');
    // ignore: avoid_print
    print('h=${result.homography}');

    // 画像の四隅がどれだけ動いたか
    final mapped = kFullQuad
        .map((p) => applyHomography(result.homography, p))
        .toList();
    // ignore: avoid_print
    print('mapped corners=$mapped');

    // 4隅がすべて画像内に収まっていること
    for (final p in mapped) {
      expect(p.dx.isFinite && p.dy.isFinite, isTrue);
      expect(p.dx, inInclusiveRange(-0.5, 1.5));
      expect(p.dy, inInclusiveRange(-0.5, 1.5));
    }

    // 照合し終えたときの「一致率（0〜1）」が十分に高いこと。
    // residual は内部では残差ではなく、詰めた後の一致率を持つ。
    expect(result.residual, greaterThan(0.5));
  });

  test('match score is high when aligned and drops when shifted', () async {
    final base = await _load('meishi_base.jpg');
    final overlay = await _load('meishi_overlay.jpg');

    final result = await registerOverlayImages(base, overlay);
    expect(result, isNotNull);

    final aligned = await computeMatchScore(base, overlay, result!.homography);
    // ignore: avoid_print
    print('aligned  correlation=${aligned.correlation} '
        'percent=${aligned.percent.toStringAsFixed(1)} '
        'overlap=${aligned.overlap.toStringAsFixed(3)}');

    // ずらした（＝重なりの悪い）変換で比べる
    final shifted = List<double>.from(result.homography);
    shifted[2] += 0.25; // 横に 25% ずらす
    final off = await computeMatchScore(base, overlay, shifted);
    // ignore: avoid_print
    print('shifted  correlation=${off.correlation} '
        'percent=${off.percent.toStringAsFixed(1)} '
        'overlap=${off.overlap.toStringAsFixed(3)}');

    expect(aligned.overlap, greaterThan(0.15));
    expect(aligned.percent, greaterThan(50));
    expect(aligned.percent, greaterThan(off.percent));
  });
}
