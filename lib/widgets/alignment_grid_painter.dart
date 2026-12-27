import 'package:flutter/material.dart';

/// 位置合わせの補助線（3等分グリッド＋中央十字）を描く。
class AlignmentGridPainter extends CustomPainter {
  AlignmentGridPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final linePaint = Paint()
      ..color = color
      ..strokeWidth = 1.0
      ..style = PaintingStyle.stroke;

    // 3等分の縦線・横線
    for (var i = 1; i < 3; i++) {
      final dx = size.width * i / 3;
      final dy = size.height * i / 3;
      canvas.drawLine(Offset(dx, 0), Offset(dx, size.height), linePaint);
      canvas.drawLine(Offset(0, dy), Offset(size.width, dy), linePaint);
    }

    // 外周
    canvas.drawRect(Offset.zero & size, linePaint);

    // 中央十字（中心合わせ用）
    final center = Offset(size.width / 2, size.height / 2);
    final crossPaint = Paint()
      ..color = color
      ..strokeWidth = 1.4
      ..style = PaintingStyle.stroke;

    const arm = 18.0;
    canvas.drawLine(center.translate(-arm, 0), center.translate(arm, 0), crossPaint);
    canvas.drawLine(center.translate(0, -arm), center.translate(0, arm), crossPaint);

    // 大学士印風の四隅マーク
    final cornerPaint = Paint()
      ..color = color
      ..strokeWidth = 2.0
      ..style = PaintingStyle.stroke;
    const c = 14.0;
    final w = size.width;
    final h = size.height;

    void corner(Offset p, double sx, double sy) {
      canvas.drawLine(p, p.translate(c * sx, 0), cornerPaint);
      canvas.drawLine(p, p.translate(0, c * sy), cornerPaint);
    }

    corner(const Offset(0, 0), 1, 1);
    corner(Offset(w, 0), -1, 1);
    corner(Offset(0, h), 1, -1);
    corner(Offset(w, h), -1, -1);
  }

  @override
  bool shouldRepaint(covariant AlignmentGridPainter oldDelegate) =>
      oldDelegate.color != color;
}
