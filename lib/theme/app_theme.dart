import 'package:flutter/material.dart';

class AppColors {
  static const Color background = Color(0xFF0B0F1A);
  static const Color cardSurface = Color(0xFF131B2E);
  static const Color cardSurfaceElevated = Color(0xFF19233B);
  static const Color border = Color(0xFF1E293B);
  static const Color primaryStart = Color(0xFF7C3AED);
  static const Color primaryEnd = Color(0xFF4F46E5);
  static const Color success = Color(0xFF10B981);
  static const Color warning = Color(0xFFF59E0B);
  static const Color danger = Color(0xFFEF4444);
  static const Color textPrimary = Color(0xFFF8FAFC);
  static const Color textSecondary = Color(0xFF94A3B8);
  static const Color textMuted = Color(0xFF64748B);

  // Light palette counterparts
  static const Color lightBackground = Color(0xFFF4F6FB);
  static const Color lightCardSurface = Color(0xFFFFFFFF);
  static const Color lightCardSurfaceElevated = Color(0xFFEEF2FF);
  static const Color lightBorder = Color(0xFFD8E0EE);
  static const Color lightTextPrimary = Color(0xFF0F172A);
  static const Color lightTextSecondary = Color(0xFF475569);
  static const Color lightTextMuted = Color(0xFF64748B);

  static const LinearGradient primaryGradient = LinearGradient(
    colors: [primaryStart, primaryEnd],
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
  );
}

class AppPalette {
  final bool isDark;
  final Color background;
  final Color cardSurface;
  final Color cardSurfaceElevated;
  final Color border;
  final Color textPrimary;
  final Color textSecondary;
  final Color textMuted;

  const AppPalette({
    required this.isDark,
    required this.background,
    required this.cardSurface,
    required this.cardSurfaceElevated,
    required this.border,
    required this.textPrimary,
    required this.textSecondary,
    required this.textMuted,
  });

  static const AppPalette dark = AppPalette(
    isDark: true,
    background: AppColors.background,
    cardSurface: AppColors.cardSurface,
    cardSurfaceElevated: AppColors.cardSurfaceElevated,
    border: AppColors.border,
    textPrimary: AppColors.textPrimary,
    textSecondary: AppColors.textSecondary,
    textMuted: AppColors.textMuted,
  );

  static const AppPalette light = AppPalette(
    isDark: false,
    background: AppColors.lightBackground,
    cardSurface: AppColors.lightCardSurface,
    cardSurfaceElevated: AppColors.lightCardSurfaceElevated,
    border: AppColors.lightBorder,
    textPrimary: AppColors.lightTextPrimary,
    textSecondary: AppColors.lightTextSecondary,
    textMuted: AppColors.lightTextMuted,
  );

  static AppPalette of(BuildContext context) {
    return Theme.of(context).brightness == Brightness.dark ? dark : light;
  }
}

class AppTheme {
  static const String khmerFontFamily = 'Kantumruy Pro';
  static const List<String> fontFallbacks = [
    'Noto Sans Khmer',
    'Roboto',
    'sans-serif',
  ];

  static ThemeData get darkTheme => buildDarkTheme();
  static ThemeData get lightTheme => buildLightTheme();

  static ThemeData buildDarkTheme() {
    return _buildTheme(palette: AppPalette.dark, brightness: Brightness.dark);
  }

  static ThemeData buildLightTheme() {
    return _buildTheme(palette: AppPalette.light, brightness: Brightness.light);
  }

  static ThemeData _buildTheme({
    required AppPalette palette,
    required Brightness brightness,
  }) {
    final base = brightness == Brightness.dark
        ? ThemeData.dark().textTheme
        : ThemeData.light().textTheme;
    final baseTextTheme = base.apply(
      fontFamily: khmerFontFamily,
      fontFamilyFallback: fontFallbacks,
      bodyColor: palette.textPrimary,
      displayColor: palette.textPrimary,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      fontFamily: khmerFontFamily,
      scaffoldBackgroundColor: palette.background,
      colorScheme: (brightness == Brightness.dark
              ? const ColorScheme.dark(
                  primary: AppColors.primaryStart,
                  secondary: AppColors.primaryEnd,
                  surface: AppColors.cardSurface,
                  error: AppColors.danger,
                  onPrimary: Colors.white,
                  onSecondary: Colors.white,
                  onSurface: AppColors.textPrimary,
                  outline: AppColors.border,
                )
              : const ColorScheme.light(
                  primary: AppColors.primaryStart,
                  secondary: AppColors.primaryEnd,
                  surface: AppColors.lightCardSurface,
                  error: AppColors.danger,
                  onPrimary: Colors.white,
                  onSecondary: Colors.white,
                  onSurface: AppColors.lightTextPrimary,
                  outline: AppColors.lightBorder,
                )),
      textTheme: baseTextTheme.copyWith(
        titleLarge: baseTextTheme.titleLarge?.copyWith(
          fontSize: 17.5,
          fontWeight: FontWeight.w700,
          height: 1.32,
          color: palette.textPrimary,
        ),
        titleMedium: baseTextTheme.titleMedium?.copyWith(
          fontSize: 14.5,
          fontWeight: FontWeight.w600,
          height: 1.35,
          color: palette.textPrimary,
        ),
        bodyLarge: baseTextTheme.bodyLarge?.copyWith(
          fontSize: 13.5,
          height: 1.4,
          color: palette.textPrimary,
        ),
        bodyMedium: baseTextTheme.bodyMedium?.copyWith(
          fontSize: 12.5,
          height: 1.4,
          color: palette.textPrimary,
        ),
        bodySmall: baseTextTheme.bodySmall?.copyWith(
          fontSize: 11,
          height: 1.38,
          color: palette.textSecondary,
        ),
      ),
      cardTheme: CardThemeData(
        color: palette.cardSurface,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(13),
          side: BorderSide(color: palette.border, width: 1),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: palette.background,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 11,
          vertical: 9,
        ),
        hintStyle: TextStyle(
          color: palette.textMuted,
          fontSize: 12.5,
          height: 1.4,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: palette.border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: palette.border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: const BorderSide(color: AppColors.primaryStart, width: 1.5),
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return Colors.white;
          return palette.textSecondary;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return AppColors.primaryStart;
          }
          return palette.border;
        }),
        trackOutlineColor: WidgetStateProperty.all(Colors.transparent),
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: AppColors.primaryStart,
        inactiveTrackColor: palette.border,
        thumbColor: palette.isDark ? Colors.white : AppColors.primaryStart,
        overlayColor: AppColors.primaryStart.withValues(alpha: 0.2),
        trackHeight: 3.5,
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: palette.cardSurfaceElevated,
        contentTextStyle: TextStyle(
          fontFamily: khmerFontFamily,
          color: palette.textPrimary,
          fontSize: 12.5,
          height: 1.35,
        ),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: palette.border),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: palette.border,
        thickness: 1,
      ),
    );
  }
}

class GradientButton extends StatelessWidget {
  final VoidCallback? onPressed;
  final Widget child;
  final double height;
  final double borderRadius;

  const GradientButton({
    super.key,
    required this.onPressed,
    required this.child,
    this.height = 42,
    this.borderRadius = 11,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    return Opacity(
      opacity: enabled ? 1.0 : 0.45,
      child: Container(
        height: height,
        decoration: BoxDecoration(
          gradient: AppColors.primaryGradient,
          borderRadius: BorderRadius.circular(borderRadius),
          boxShadow: enabled
              ? [
                  BoxShadow(
                    color: AppColors.primaryStart.withValues(alpha: 0.30),
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  ),
                ]
              : null,
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(borderRadius),
            onTap: onPressed,
            child: Center(child: child),
          ),
        ),
      ),
    );
  }
}
