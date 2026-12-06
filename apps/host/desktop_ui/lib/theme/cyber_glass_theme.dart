import 'package:flutter/material.dart';

/// Dual-polarity Cyber-Glass theme tokens adapted from
/// `apps/mobile/lib/theme/fluid_theme.dart`.
///
/// Intentionally lightweight: renders specular bevel gradients and pre-blended
/// translucent glass surfaces with zero `BackdropFilter` passes over animated
/// content so desktop idle GPU usage stays near zero.
enum AppThemeMode {
  dark(
    label: 'Vibrant Dark',
    subtitle: 'Luminous twilight indigo Cyber-Glass',
  ),
  daylight(
    label: 'Bright Daylight',
    subtitle: 'Sunlit high-contrast pastel Liquid Glass',
  );

  const AppThemeMode({required this.label, required this.subtitle});
  final String label;
  final String subtitle;
}

enum CyberAccentPreset {
  cyan(
    label: 'Aqua Cyan',
    primary: Color(0xFF22D3EE),
    secondary: Color(0xFF818CF8),
    accent: Color(0xFFFF0055),
    daylightPrimary: Color(0xFF0891B2),
    daylightSecondary: Color(0xFF6366F1),
  ),
  violet(
    label: 'Iridescent Violet',
    primary: Color(0xFFC084FC),
    secondary: Color(0xFFF472B6),
    accent: Color(0xFFFF2E93),
    daylightPrimary: Color(0xFF7C3AED),
    daylightSecondary: Color(0xFFEC4899),
  ),
  cobalt(
    label: 'Electric Azure',
    primary: Color(0xFF60A5FA),
    secondary: Color(0xFF8B5CF6),
    accent: Color(0xFFFF2A6D),
    daylightPrimary: Color(0xFF2563EB),
    daylightSecondary: Color(0xFF0EA5E9),
  ),
  emerald(
    label: 'Bio Mint',
    primary: Color(0xFF34D399),
    secondary: Color(0xFF22D3EE),
    accent: Color(0xFFFF4D6D),
    daylightPrimary: Color(0xFF059669),
    daylightSecondary: Color(0xFF06B6D4),
  ),
  rose(
    label: 'Coral Rose',
    primary: Color(0xFFFB7185),
    secondary: Color(0xFFFB923C),
    accent: Color(0xFFFF0055),
    daylightPrimary: Color(0xFFE11D48),
    daylightSecondary: Color(0xFFF97316),
  ),
  amber(
    label: 'Solar Amber',
    primary: Color(0xFFFBBF24),
    secondary: Color(0xFFF97316),
    accent: Color(0xFFFF2A6D),
    daylightPrimary: Color(0xFFD97706),
    daylightSecondary: Color(0xFFF97316),
  );

  const CyberAccentPreset({
    required this.label,
    required this.primary,
    required this.secondary,
    required this.accent,
    required this.daylightPrimary,
    required this.daylightSecondary,
  });

  final String label;
  final Color primary;
  final Color secondary;
  final Color accent;
  final Color daylightPrimary;
  final Color daylightSecondary;

  Color resolvedPrimary(AppThemeMode mode) =>
      mode == AppThemeMode.daylight ? daylightPrimary : primary;

  Color resolvedSecondary(AppThemeMode mode) =>
      mode == AppThemeMode.daylight ? daylightSecondary : secondary;
}

@immutable
class CyberPalette extends ThemeExtension<CyberPalette> {
  const CyberPalette({
    required this.themeMode,
    required this.preset,
    required this.background,
    required this.surface,
    required this.surfaceElevated,
    required this.primary,
    required this.secondary,
    required this.accent,
    required this.success,
    required this.warning,
    required this.sky,
    required this.textPrimary,
    required this.textSecondary,
    required this.textTertiary,
    required this.terminalBackground,
    required this.terminalText,
  });

  factory CyberPalette.fromPreset(
    CyberAccentPreset preset, {
    AppThemeMode themeMode = AppThemeMode.dark,
  }) {
    if (themeMode == AppThemeMode.daylight) {
      return CyberPalette(
        themeMode: AppThemeMode.daylight,
        preset: preset,
        background: const Color(0xFFEEF2FF),
        surface: const Color(0xFFF7F8FF),
        surfaceElevated: const Color(0xFFFFFFFF),
        primary: preset.daylightPrimary,
        secondary: preset.daylightSecondary,
        accent: const Color(0xFFE11D48),
        success: const Color(0xFF047857),
        warning: const Color(0xFFB45309),
        sky: const Color(0xFF0369A1),
        textPrimary: const Color(0xFF141530),
        textSecondary: const Color(0xFF43476B),
        textTertiary: const Color(0xFF5E648F),
        terminalBackground: const Color(0xFFE6EAF9),
        terminalText: const Color(0xFF161836),
      );
    }

    return CyberPalette(
      themeMode: AppThemeMode.dark,
      preset: preset,
      background: const Color(0xFF060B16),
      surface: const Color(0xFF0C152B),
      surfaceElevated: const Color(0xFF14203E),
      primary: preset.primary,
      secondary: preset.secondary,
      accent: preset.accent,
      success: const Color(0xFF34D399),
      warning: const Color(0xFFFBBF24),
      sky: const Color(0xFF38BDF8),
      textPrimary: const Color(0xFFF3F7FF),
      textSecondary: const Color(0xFFA9B8D9),
      textTertiary: const Color(0xFF7283AB),
      terminalBackground: const Color(0xFF040812),
      terminalText: const Color(0xFFE2F1FF),
    );
  }

  static final CyberPalette defaultPalette = CyberPalette.fromPreset(
    CyberAccentPreset.cyan,
    themeMode: AppThemeMode.dark,
  );

  static CyberPalette of(BuildContext context) =>
      Theme.of(context).extension<CyberPalette>() ?? defaultPalette;

  static Color contrastInkFor(Color bg) =>
      bg.computeLuminance() > 0.184 ? const Color(0xFF070916) : Colors.white;

  final AppThemeMode themeMode;
  final CyberAccentPreset preset;
  final Color background;
  final Color surface;
  final Color surfaceElevated;
  final Color primary;
  final Color secondary;
  final Color accent;
  final Color success;
  final Color warning;
  final Color sky;
  final Color textPrimary;
  final Color textSecondary;
  final Color textTertiary;
  final Color terminalBackground;
  final Color terminalText;

  bool get isDaylight => themeMode == AppThemeMode.daylight;
  Brightness get brightness => isDaylight ? Brightness.light : Brightness.dark;

  Color get onPrimary => contrastInkFor(primary);
  Color get onAccent => contrastInkFor(accent);
  Color get onWarning => contrastInkFor(warning);

  Color get glassBorderIdle => isDaylight
      ? primary.withValues(alpha: 0.18)
      : Colors.white.withValues(alpha: 0.12);

  Color get glassBorderActive =>
      primary.withValues(alpha: isDaylight ? 0.55 : 0.62);

  Color get dividerColor => isDaylight
      ? primary.withValues(alpha: 0.14)
      : Colors.white.withValues(alpha: 0.10);

  LinearGradient cardGradient({bool highlighted = false}) {
    if (isDaylight) {
      return LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: <Color>[
          Colors.white,
          Color.lerp(surface, primary, highlighted ? 0.08 : 0.025)!,
        ],
      );
    }
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: <Color>[
        Color.lerp(surfaceElevated, primary, highlighted ? 0.16 : 0.05)!,
        Color.lerp(surface, Colors.black, 0.15)!,
      ],
    );
  }

  LinearGradient get backgroundGradient {
    if (isDaylight) {
      return LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: <Color>[
          background,
          Color.lerp(background, primary, 0.05)!,
          Color.lerp(background, secondary, 0.05)!,
        ],
      );
    }
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: <Color>[
        background,
        Color.lerp(background, surface, 0.55)!,
        Color.lerp(background, secondary, 0.08)!,
      ],
    );
  }

  @override
  CyberPalette copyWith({
    AppThemeMode? themeMode,
    CyberAccentPreset? preset,
    Color? background,
    Color? surface,
    Color? surfaceElevated,
    Color? primary,
    Color? secondary,
    Color? accent,
    Color? success,
    Color? warning,
    Color? sky,
    Color? textPrimary,
    Color? textSecondary,
    Color? textTertiary,
    Color? terminalBackground,
    Color? terminalText,
  }) {
    return CyberPalette(
      themeMode: themeMode ?? this.themeMode,
      preset: preset ?? this.preset,
      background: background ?? this.background,
      surface: surface ?? this.surface,
      surfaceElevated: surfaceElevated ?? this.surfaceElevated,
      primary: primary ?? this.primary,
      secondary: secondary ?? this.secondary,
      accent: accent ?? this.accent,
      success: success ?? this.success,
      warning: warning ?? this.warning,
      sky: sky ?? this.sky,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      textTertiary: textTertiary ?? this.textTertiary,
      terminalBackground: terminalBackground ?? this.terminalBackground,
      terminalText: terminalText ?? this.terminalText,
    );
  }

  @override
  CyberPalette lerp(ThemeExtension<CyberPalette>? other, double t) {
    if (other is! CyberPalette) return this;
    return CyberPalette(
      themeMode: t < 0.5 ? themeMode : other.themeMode,
      preset: t < 0.5 ? preset : other.preset,
      background: Color.lerp(background, other.background, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      surfaceElevated: Color.lerp(surfaceElevated, other.surfaceElevated, t)!,
      primary: Color.lerp(primary, other.primary, t)!,
      secondary: Color.lerp(secondary, other.secondary, t)!,
      accent: Color.lerp(accent, other.accent, t)!,
      success: Color.lerp(success, other.success, t)!,
      warning: Color.lerp(warning, other.warning, t)!,
      sky: Color.lerp(sky, other.sky, t)!,
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t)!,
      textSecondary: Color.lerp(textSecondary, other.textSecondary, t)!,
      textTertiary: Color.lerp(textTertiary, other.textTertiary, t)!,
      terminalBackground:
          Color.lerp(terminalBackground, other.terminalBackground, t)!,
      terminalText: Color.lerp(terminalText, other.terminalText, t)!,
    );
  }
}

ThemeData buildCyberGlassTheme(CyberPalette palette) {
  final scheme = ColorScheme(
    brightness: palette.brightness,
    primary: palette.primary,
    onPrimary: palette.onPrimary,
    secondary: palette.secondary,
    onSecondary: CyberPalette.contrastInkFor(palette.secondary),
    error: palette.accent,
    onError: palette.onAccent,
    surface: palette.surface,
    onSurface: palette.textPrimary,
    outline: palette.glassBorderIdle,
  );

  return ThemeData(
    useMaterial3: true,
    brightness: palette.brightness,
    colorScheme: scheme,
    scaffoldBackgroundColor: palette.background,
    dividerColor: palette.dividerColor,
    extensions: <ThemeExtension<dynamic>>[palette],
    fontFamily: 'Segoe UI',
    textTheme: TextTheme(
      headlineSmall: TextStyle(
        fontSize: 20,
        fontWeight: FontWeight.w700,
        color: palette.textPrimary,
        letterSpacing: -0.2,
      ),
      titleMedium: TextStyle(
        fontSize: 15,
        fontWeight: FontWeight.w600,
        color: palette.textPrimary,
      ),
      titleSmall: TextStyle(
        fontSize: 13,
        fontWeight: FontWeight.w600,
        color: palette.textPrimary,
      ),
      bodyMedium: TextStyle(
        fontSize: 13,
        color: palette.textPrimary,
      ),
      bodySmall: TextStyle(
        fontSize: 12,
        color: palette.textSecondary,
      ),
      labelSmall: TextStyle(
        fontSize: 11,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.6,
        color: palette.textSecondary,
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return palette.onPrimary;
        return palette.textSecondary;
      }),
      trackColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return palette.primary;
        return palette.surfaceElevated;
      }),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: palette.primary,
        foregroundColor: palette.onPrimary,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: palette.textPrimary,
        side: BorderSide(color: palette.glassBorderIdle),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: palette.terminalBackground,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: palette.glassBorderIdle),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: palette.glassBorderIdle),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: palette.primary, width: 1.5),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: palette.surfaceElevated,
      contentTextStyle: TextStyle(color: palette.textPrimary),
      behavior: SnackBarBehavior.floating,
    ),
  );
}
