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

    // 残差が小さい（よく重なっている）こと
    expect(result.residual, lessThan(0.6));
  });
}
