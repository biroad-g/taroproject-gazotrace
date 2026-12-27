import 'package:flutter/material.dart';

/// スタイル2：朱の落款印モチーフ＋和紙テクスチャ＋ゴールド＆深紅のカラーパレット
class AppColors {
  static const Color crimson = Color(0xFF9B1B1B);
  static const Color vermilion = Color(0xFFD6482F);
  static const Color gold = Color(0xFFC9A227);
  static const Color washi = Color(0xFFF7F1E4);
  static const Color washiDark = Color(0xFFEDE3CE);
  static const Color ink = Color(0xFF2B2320);
  static const Color inkSoft = Color(0xFF6B5F57);
  static const Color teal = Color(0xFF2F7D74);
}

ThemeData buildAppTheme() {
  final base = ThemeData(
    useMaterial3: true,
    colorScheme: ColorScheme.fromSeed(
      seedColor: AppColors.crimson,
      primary: AppColors.crimson,
      secondary: AppColors.gold,
      tertiary: AppColors.teal,
      surface: AppColors.washi,
    ),
  );

  return base.copyWith(
    scaffoldBackgroundColor: AppColors.washi,
    cardTheme: CardThemeData(
      color: Colors.white,
      elevation: 2,
      shadowColor: AppColors.ink.withValues(alpha: 0.08),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: Colors.transparent,
      elevation: 0,
      foregroundColor: AppColors.ink,
      centerTitle: true,
      titleTextStyle: TextStyle(
        color: AppColors.ink,
        fontSize: 18,
        fontWeight: FontWeight.w700,
        letterSpacing: 1.2,
      ),
    ),
    sliderTheme: base.sliderTheme.copyWith(
      activeTrackColor: AppColors.crimson,
      inactiveTrackColor: AppColors.washiDark,
      thumbColor: Colors.white,
      overlayColor: AppColors.crimson.withValues(alpha: 0.12),
      trackHeight: 5,
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 11),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: AppColors.ink,
      contentTextStyle: const TextStyle(color: Colors.white),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
    textTheme: base.textTheme.apply(
      bodyColor: AppColors.ink,
      displayColor: AppColors.ink,
    ),
  );
}
