import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:image_overlay_compare/app_theme.dart';

void main() {
  testWidgets('テーマが生成される', (WidgetTester tester) async {
    final theme = buildAppTheme();
    expect(theme.colorScheme.primary, AppColors.crimson);

    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: const Scaffold(body: Center(child: Text('test'))),
      ),
    );
    expect(find.text('test'), findsOneWidget);
  });
}
