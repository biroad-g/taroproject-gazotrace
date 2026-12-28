import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:image_overlay_compare/utils/perspective.dart';
import 'package:vector_math/vector_math_64.dart';

void main() {
  test('homography maps the four source corners onto the target corners', () {
    final src = [
      const Offset(0, 0),
      const Offset(100, 0),
      const Offset(100, 100),
      const Offset(0, 100),
    ];
    final dst = [
      const Offset(10, 5),
      const Offset(90, 20),
      const Offset(80, 95),
      const Offset(5, 80),
    ];
    final m = homographyFromQuad(src, dst);
    for (var i = 0; i < 4; i++) {
      final v = Vector3(src[i].dx, src[i].dy, 1.0);
      final p = m.perspectiveTransform(v);
      expect(p.x, closeTo(dst[i].dx, 0.001), reason: 'x$i');
      expect(p.y, closeTo(dst[i].dy, 0.001), reason: 'y$i');
    }
  });

  test('containRect centers the image', () {
    final r = containRect(const Size(400, 200), const Size(200, 200));
    expect(r.width, 200);
    expect(r.height, 100);
    expect(r.top, 50);
    expect(r.left, 0);
  });
}
