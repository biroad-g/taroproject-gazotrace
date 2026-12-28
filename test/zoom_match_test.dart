import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image_overlay_compare/utils/auto_align.dart';

Future<ui.Image> _load(String path) async {
  final bytes = File(path).readAsBytesSync();
  final codec = await ui.instantiateImageCodec(bytes);
  final frame = await codec.getNextFrame();
  return frame.image;
}

/// 同じ名刺を「拡大して撮った」写真でも同じものと判定できること。
///
/// 実写真はリポジトリに入れず、手元にあるときだけ検査する。
/// （`test/tmp/zoom.jpg` を置いておくと実行される）
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const zoomPath = 'test/tmp/zoom.jpg';

  test('zoomed photo of the same card is detected as the same thing', () async {
    if (!File(zoomPath).existsSync()) {
      // ignore: avoid_print
      print('skip: $zoomPath が無いため省略');
      return;
    }
    final base = await _load('assets/samples/meishi_base.jpg');
    final zoom = await _load(zoomPath);

    final r = await registerOverlayImages(base, zoom);
    expect(r, isNotNull);
    final s = await computeMatchScore(base, zoom, r!.homography,
        baseQuad: r.baseQuad, overlayQuad: r.overlayQuad);
    // ignore: avoid_print
    print('zoom score=${s.percent.toStringAsFixed(1)} overlap=${s.overlap}');

    // 拡大写真は基準画像のごく一部にしか対応しないので、
    // 重なり面積が小さくても「同じもの」と判定できる必要がある。
    expect(s.reliable, isTrue);
    expect(s.percent, greaterThan(85));
  });
}
