import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image_overlay_compare/utils/card_detect.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('detect corners on business card photos', () async {
    for (final name in ['meishi_base.jpg', 'meishi_overlay.jpg']) {
      final bytes = File('assets/samples/$name').readAsBytesSync();
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      final corners = await detectCardCorners(frame.image);
      // ignore: avoid_print
      print('$name -> $corners');
      expect(corners, isNotNull);
    }
  });
}
