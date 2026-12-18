import 'dart:convert';
import 'package:flutter/material.dart';
import '../services/thermal_governor.dart';

// =====================================================================
// APPLE LIQUID GLASS DUAL-POLARITY + OLED & HERO ACCENT TOKENS
// =====================================================================
enum AppThemeMode {
  daylight(
    label: 'Bright Daylight',
    shortLabel: 'Daylight',
    subtitle: 'Sunlit iOS 26 pastel-prism Liquid Glass',
  ),
  dark(
    label: 'Vibrant Dark',
    shortLabel: 'Dark',
    subtitle: 'Luminous twilight indigo Liquid Glass',
  ),
  amoled(
    label: 'Obsidian OLED',
    shortLabel: 'OLED',
    subtitle: 'True #000000 pitch-black neon prism glass',
  );

  final String label;
  final String shortLabel;
  final String subtitle;

  const AppThemeMode({
    required this.label,
    required this.shortLabel,
    required this.subtitle,
  });

  bool get isAmoled => this == AppThemeMode.amoled;
  bool get isDarkLike => this != AppThemeMode.daylight;
}

enum CyberAccentPreset {
  violet(
    label: 'Iridescent Violet',
    subtitle: 'VisionOS Violet & Magenta',
    primary: Color(0xFFC084FC),
    secondary: Color(0xFFF472B6),
    accent: Color(0xFFFF2E93),
    daylightPrimary: Color(0xFF7C3AED),
    daylightSecondary: Color(0xFFEC4899),
  ),
  cobalt(
    label: 'Electric Azure',
    subtitle: 'Apple Sky & Cobalt',
    primary: Color(0xFF60A5FA),
    secondary: Color(0xFF8B5CF6),
    accent: Color(0xFFFF2A6D),
    daylightPrimary: Color(0xFF2563EB),
    daylightSecondary: Color(0xFF0EA5E9),
  ),
  cyan(
    label: 'Aqua Cyan',
    subtitle: 'Ocean Aqua & Indigo',
    primary: Color(0xFF22D3EE),
    secondary: Color(0xFF818CF8),
    accent: Color(0xFFFF0055),
    daylightPrimary: Color(0xFF0891B2),
    daylightSecondary: Color(0xFF6366F1),
  ),
  emerald(
    label: 'Bio Mint',
    subtitle: 'Vibrant Emerald & Mint',
    primary: Color(0xFF34D399),
    secondary: Color(0xFF22D3EE),
    accent: Color(0xFFFF4D6D),
    daylightPrimary: Color(0xFF059669),
    daylightSecondary: Color(0xFF06B6D4),
  ),
  rose(
    label: 'Coral Rose',
    subtitle: 'Poppy Rose & Coral',
    primary: Color(0xFFFB7185),
    secondary: Color(0xFFFB923C),
    accent: Color(0xFFFF0055),
    daylightPrimary: Color(0xFFE11D48),
    daylightSecondary: Color(0xFFF97316),
  ),
  amber(
    label: 'Solar Amber',
    subtitle: 'Sunlit Gold & Flame',
    primary: Color(0xFFFBBF24),
    secondary: Color(0xFFF97316),
    accent: Color(0xFFFF2A6D),
    daylightPrimary: Color(0xFFD97706),
    daylightSecondary: Color(0xFFF97316),
  ),
  acid(
    label: 'Acid Lime',
    subtitle: 'High-Voltage Lime & Purple',
    primary: Color(0xFFA3FF12),
    secondary: Color(0xFFC084FC),
    accent: Color(0xFF22D3EE),
    daylightPrimary: Color(0xFF3F6212),
    daylightSecondary: Color(0xFF6D28D9),
  ),
  crimson(
    label: 'Crimson Magma',
    subtitle: 'Molten Neon Crimson & Ember',
    primary: Color(0xFFFF4D79),
    secondary: Color(0xFFFF9248),
    accent: Color(0xFFFBBF24),
    daylightPrimary: Color(0xFFBE123C),
    daylightSecondary: Color(0xFFC2410C),
  ),
  chrome(
    label: 'Mercury Chrome',
    subtitle: 'Polished Silver & Sky Specular',
    primary: Color(0xFFE2E8F0),
    secondary: Color(0xFF38BDF8),
    accent: Color(0xFFC4B5FD),
    daylightPrimary: Color(0xFF334155),
    daylightSecondary: Color(0xFF0369A1),
  ),
  ultraviolet(
    label: 'Ultra Vapor',
    subtitle: 'Cyber Magenta & Hyper Cyan',
    primary: Color(0xFFFF5CA8),
    secondary: Color(0xFF22E6FF),
    accent: Color(0xFFA78BFA),
    daylightPrimary: Color(0xFFA21CAF),
    daylightSecondary: Color(0xFF0E7490),
  );

  final String label;
  final String subtitle;
  final Color primary;
  final Color secondary;
  final Color accent;
  final Color daylightPrimary;
  final Color daylightSecondary;

  const CyberAccentPreset({
    required this.label,
    required this.subtitle,
    required this.primary,
    required this.secondary,
    required this.accent,
    required this.daylightPrimary,
    required this.daylightSecondary,
  });

  Color resolvedPrimary(AppThemeMode mode) =>
      mode == AppThemeMode.daylight ? daylightPrimary : primary;

  Color resolvedSecondary(AppThemeMode mode) =>
      mode == AppThemeMode.daylight ? daylightSecondary : secondary;
}

enum GlassIntensity {
  minimal(
    label: 'Frosted',
    subtitle: 'Crisp high-contrast matte & battery saver',
    blurSigma: 0.0,
    fillAlpha: 0.88,
  ),
  balanced(
    label: 'Liquid Glass',
    subtitle: 'Signature Apple Liquid Glass depth',
    blurSigma: 14.0,
    fillAlpha: 0.66,
  ),
  ultra(
    label: 'Crystal',
    subtitle: 'Ultra-clear prismatic refraction',
    blurSigma: 22.0,
    fillAlpha: 0.44,
  ),
  mercury(
    label: 'Liquid Mercury',
    subtitle: 'Dense chrome refraction & deep optical blur',
    blurSigma: 26.0,
    fillAlpha: 0.56,
  );

  final String label;
  final String subtitle;
  final double blurSigma;
  final double fillAlpha;

  const GlassIntensity({
    required this.label,
    required this.subtitle,
    required this.blurSigma,
    required this.fillAlpha,
  });
}

enum AmbientBackdropMode {
  caustics(label: 'Caustics', subtitle: 'Liquid light refractions'),
  aurora(label: 'Aurora', subtitle: 'Drifting solar ribbons'),
  fluid(label: 'Fluid', subtitle: 'Slow organic color blobs'),
  cyber(label: 'Cyber Grid', subtitle: 'Perspective neon horizon'),
  starfield(label: 'Starfield', subtitle: 'Deep space parallax warp'),
  bokeh(label: 'Bokeh', subtitle: 'Luminous optical bokeh spheres'),
  waves(label: 'Waves', subtitle: 'Harmonic interference ribbons'),
  minimal(label: 'Minimal', subtitle: 'Zero-distraction solid canvas');

  final String label;
  final String subtitle;
  const AmbientBackdropMode({required this.label, required this.subtitle});
}

enum GlassRimStyle {
  chromatic(label: 'Chromatic', subtitle: 'Iridescent prism bevel'),
  accent(label: 'Neon Accent', subtitle: 'Focused accent edge glow'),
  frosted(label: 'Frosted Specular', subtitle: 'Clean white glass catchlight'),
  minimal(label: 'Minimal', subtitle: 'Hairline structural divider');

  final String label;
  final String subtitle;
  const GlassRimStyle({required this.label, required this.subtitle});
}

enum CornerStyle {
  pill(label: 'Liquid Pill', cardRadius: 28.0),
  squircle(label: 'Squircle', cardRadius: 20.0),
  sharp(label: 'Cyber Sharp', cardRadius: 12.0);

  final String label;
  final double cardRadius;
  const CornerStyle({required this.label, required this.cardRadius});
}

enum CardDensity {
  spacious(label: 'Spacious', cardPadding: 18.0),
  balanced(label: 'Balanced', cardPadding: 14.0),
  compact(label: 'Compact', cardPadding: 10.0);

  final String label;
  final double cardPadding;
  const CardDensity({required this.label, required this.cardPadding});
}

enum BackdropSpeed {
  still(label: 'Still', speedMultiplier: 0.0),
  calm(label: 'Calm', speedMultiplier: 0.55),
  live(label: 'Live', speedMultiplier: 1.0),
  energetic(label: 'Energetic', speedMultiplier: 1.65);

  final String label;
  final double speedMultiplier;
  const BackdropSpeed({required this.label, required this.speedMultiplier});
}

enum BackdropIntensity {
  subtle(label: 'Subtle', opacityMultiplier: 0.55),
  vivid(label: 'Vivid', opacityMultiplier: 1.0),
  bold(label: 'Bold', opacityMultiplier: 1.45);

  final String label;
  final double opacityMultiplier;
  const BackdropIntensity({
    required this.label,
    required this.opacityMultiplier,
  });
}

enum UiHandedness {
  right(label: 'Right Thumb'),
  left(label: 'Left Thumb'),
  center(label: 'Centered');

  final String label;
  const UiHandedness({required this.label});
}

enum CardDoubleTapAction {
  stream(label: 'Stream Desktop'),
  terminal(label: 'Open Terminal'),
  expand(label: 'Expand Preview'),
  none(label: 'Disabled');

  final String label;
  const CardDoubleTapAction({required this.label});
}

@immutable
class AtmosphereTheme {
  final String id;
  final String name;
  final String tagline;
  final AppThemeMode themeMode;
  final CyberAccentPreset accent;
  final GlassIntensity glassIntensity;
  final AmbientBackdropMode ambientMode;
  final GlassRimStyle rimStyle;
  final CornerStyle cornerStyle;
  final BackdropSpeed backdropSpeed;
  final BackdropIntensity backdropIntensity;

  const AtmosphereTheme({
    required this.id,
    required this.name,
    required this.tagline,
    required this.themeMode,
    required this.accent,
    required this.glassIntensity,
    required this.ambientMode,
    required this.rimStyle,
    required this.cornerStyle,
    required this.backdropSpeed,
    required this.backdropIntensity,
  });
}

const List<AtmosphereTheme> kAtmosphereThemes = <AtmosphereTheme>[
  AtmosphereTheme(
    id: 'neon_cyber',
    name: 'Neon Cyber-Glass',
    tagline: 'Prismatic violet, liquid caustics & chromatic rims',
    themeMode: AppThemeMode.dark,
    accent: CyberAccentPreset.violet,
    glassIntensity: GlassIntensity.balanced,
    ambientMode: AmbientBackdropMode.caustics,
    rimStyle: GlassRimStyle.chromatic,
    cornerStyle: CornerStyle.squircle,
    backdropSpeed: BackdropSpeed.live,
    backdropIntensity: BackdropIntensity.vivid,
  ),
  AtmosphereTheme(
    id: 'obsidian_chrome',
    name: 'Obsidian Chrome',
    tagline: 'True OLED black + liquid mercury chrome bevels',
    themeMode: AppThemeMode.amoled,
    accent: CyberAccentPreset.chrome,
    glassIntensity: GlassIntensity.mercury,
    ambientMode: AmbientBackdropMode.starfield,
    rimStyle: GlassRimStyle.frosted,
    cornerStyle: CornerStyle.squircle,
    backdropSpeed: BackdropSpeed.calm,
    backdropIntensity: BackdropIntensity.vivid,
  ),
  AtmosphereTheme(
    id: 'acid_overdrive',
    name: 'Acid Overdrive',
    tagline: 'High-voltage lime & ultraviolet 3D horizon grid',
    themeMode: AppThemeMode.amoled,
    accent: CyberAccentPreset.acid,
    glassIntensity: GlassIntensity.ultra,
    ambientMode: AmbientBackdropMode.cyber,
    rimStyle: GlassRimStyle.accent,
    cornerStyle: CornerStyle.sharp,
    backdropSpeed: BackdropSpeed.energetic,
    backdropIntensity: BackdropIntensity.bold,
  ),
  AtmosphereTheme(
    id: 'solaris_magma',
    name: 'Solaris Magma',
    tagline: 'Molten crimson glass with harmonic plasma waves',
    themeMode: AppThemeMode.dark,
    accent: CyberAccentPreset.crimson,
    glassIntensity: GlassIntensity.mercury,
    ambientMode: AmbientBackdropMode.waves,
    rimStyle: GlassRimStyle.chromatic,
    cornerStyle: CornerStyle.squircle,
    backdropSpeed: BackdropSpeed.live,
    backdropIntensity: BackdropIntensity.bold,
  ),
  AtmosphereTheme(
    id: 'abyssal_biolume',
    name: 'Abyssal Biolume',
    tagline: 'Bioluminescent emerald depth & organic fluid drift',
    themeMode: AppThemeMode.dark,
    accent: CyberAccentPreset.emerald,
    glassIntensity: GlassIntensity.ultra,
    ambientMode: AmbientBackdropMode.fluid,
    rimStyle: GlassRimStyle.accent,
    cornerStyle: CornerStyle.pill,
    backdropSpeed: BackdropSpeed.calm,
    backdropIntensity: BackdropIntensity.vivid,
  ),
  AtmosphereTheme(
    id: 'daylight_prism',
    name: 'Daylight Prism',
    tagline: 'Sunlit iOS prism glass & soft pastel bokeh',
    themeMode: AppThemeMode.daylight,
    accent: CyberAccentPreset.cobalt,
    glassIntensity: GlassIntensity.balanced,
    ambientMode: AmbientBackdropMode.bokeh,
    rimStyle: GlassRimStyle.frosted,
    cornerStyle: CornerStyle.pill,
    backdropSpeed: BackdropSpeed.calm,
    backdropIntensity: BackdropIntensity.vivid,
  ),
  AtmosphereTheme(
    id: 'vapor_sakura',
    name: 'Vapor Sakura',
    tagline: 'Cyber magenta shimmer with aurora borealis ribbon',
    themeMode: AppThemeMode.dark,
    accent: CyberAccentPreset.ultraviolet,
    glassIntensity: GlassIntensity.balanced,
    ambientMode: AmbientBackdropMode.aurora,
    rimStyle: GlassRimStyle.chromatic,
    cornerStyle: CornerStyle.pill,
    backdropSpeed: BackdropSpeed.live,
    backdropIntensity: BackdropIntensity.bold,
  ),
  AtmosphereTheme(
    id: 'stealth_radar',
    name: 'Stealth Radar',
    tagline: 'Pitch-black zero-distraction tactical terminal glass',
    themeMode: AppThemeMode.amoled,
    accent: CyberAccentPreset.cyan,
    glassIntensity: GlassIntensity.minimal,
    ambientMode: AmbientBackdropMode.minimal,
    rimStyle: GlassRimStyle.minimal,
    cornerStyle: CornerStyle.sharp,
    backdropSpeed: BackdropSpeed.still,
    backdropIntensity: BackdropIntensity.subtle,
  ),
];

/// Compact sharable theme codec (`AINET1:<base64url>`).
class ThemeCodeCodec {
  static const String prefix = 'AINET1:';

  static String encode(Map<String, Object?> payload) {
    final jsonStr = jsonEncode(payload);
    final encoded = base64UrlEncode(utf8.encode(jsonStr)).replaceAll('=', '');
    return '$prefix$encoded';
  }

  static Map<String, dynamic>? decode(String raw) {
    final trimmed = raw.trim();
    if (!trimmed.startsWith(prefix)) return null;
    final b64 = trimmed.substring(prefix.length).trim();
    if (b64.isEmpty) return null;
    try {
      final padLen = (4 - (b64.length % 4)) % 4;
      final normalized = b64 + ('=' * padLen);
      final bytes = base64Url.decode(normalized);
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) {
        return <String, dynamic>{
          for (final entry in decoded.entries) entry.key.toString(): entry.value,
        };
      }
      return null;
    } catch (_) {
      return null;
    }
  }
}

Color? parseHexColorOrNull(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim().replaceFirst('#', '');
  if (!RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(trimmed)) return null;
  final val = int.tryParse(trimmed, radix: 16);
  if (val == null) return null;
  return Color(0xFF000000 | val);
}

/// Static legacy token aliases retained for backwards compatibility in tests.
class CyberColors {
  static const Color background = Color(0xFF040812);
  static const Color surface = Color(0xFF0A1628);
  static const Color surfaceElevated = Color(0xFF102038);
  static const Color primary = Color(0xFF00F0FF);
  static const Color secondary = Color(0xFF8A2BE2);
  static const Color accent = Color(0xFFFF0055);
  static const Color success = Color(0xFF00FF9D);
  static const Color warning = Color(0xFFFFB800);
  static const Color textPrimary = Color(0xFFE2F1FF);
  static const Color textSecondary = Color(0xFF7A93B2);
  static const Color textTertiary = Color(0xFF4A607A);

  static const Color glassSurface = Color(0x220A1628);
  static const Color glassBorder = Color(0x3300F0FF);
  static const Color glassBorderIdle = Color(0x1AFFFFFF);
  static const Color glassHighlight = Color(0x1A00F0FF);
}

/// Dynamic Material 3 ThemeExtension carrying active Daylight / Vibrant Dark Liquid Glass palette.
@immutable
class CyberPalette extends ThemeExtension<CyberPalette> {
  final AppThemeMode themeMode;
  final CyberAccentPreset preset;
  final GlassIntensity glass;
  final GlassRimStyle rimStyle;
  final CornerStyle cornerStyle;
  final CardDensity cardDensity;
  final double glassBlurScale;
  final String customPrimaryHex;
  final String customSecondaryHex;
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
  final double thermalBlurScale;
  final double thermalShadowScale;
  final bool thermalForceFlatAcrylic;

  const CyberPalette({
    this.themeMode = AppThemeMode.dark,
    required this.preset,
    required this.glass,
    this.rimStyle = GlassRimStyle.chromatic,
    this.cornerStyle = CornerStyle.squircle,
    this.cardDensity = CardDensity.balanced,
    this.glassBlurScale = 1.0,
    this.customPrimaryHex = '',
    this.customSecondaryHex = '',
    required this.background,
    required this.surface,
    required this.surfaceElevated,
    required this.primary,
    required this.secondary,
    required this.accent,
    required this.success,
    required this.warning,
    this.sky = const Color(0xFF0EA5E9),
    required this.textPrimary,
    required this.textSecondary,
    required this.textTertiary,
    this.terminalBackground = const Color(0xB8FFFFFF),
    this.terminalText = const Color(0xFF141530),
    this.thermalBlurScale = 1.0,
    this.thermalShadowScale = 1.0,
    this.thermalForceFlatAcrylic = false,
  });

  double get effectiveBlurSigma {
    if (thermalForceFlatAcrylic || glass.blurSigma <= 0.0) return 0.0;
    final scaled = glass.blurSigma * glassBlurScale * thermalBlurScale;
    return scaled.clamp(0.0, 36.0);
  }

  double get cardRadius => cornerStyle.cardRadius;
  double get cardPadding => cardDensity.cardPadding;

  List<Color> rimGradientColors({bool isSelected = false}) {
    switch (rimStyle) {
      case GlassRimStyle.chromatic:
        return [
          primary.withValues(alpha: isSelected ? 0.85 : 0.45),
          secondary.withValues(alpha: isSelected ? 0.72 : 0.34),
          accent.withValues(alpha: isSelected ? 0.65 : 0.25),
        ];
      case GlassRimStyle.accent:
        return [
          primary.withValues(alpha: isSelected ? 0.90 : 0.55),
          primary.withValues(alpha: isSelected ? 0.55 : 0.22),
          secondary.withValues(alpha: isSelected ? 0.72 : 0.32),
        ];
      case GlassRimStyle.frosted:
        return isDaylight
            ? [
                Colors.white.withValues(alpha: 0.95),
                Colors.white.withValues(alpha: 0.70),
                primary.withValues(alpha: isSelected ? 0.35 : 0.14),
              ]
            : [
                Colors.white.withValues(alpha: isSelected ? 0.52 : 0.28),
                Colors.white.withValues(alpha: isSelected ? 0.22 : 0.10),
                primary.withValues(alpha: isSelected ? 0.42 : 0.16),
              ];
      case GlassRimStyle.minimal:
        return [
          glassBorderIdle,
          glassBorderIdle,
        ];
    }
  }

  /// Derives a thermally-adjusted palette that degrades blur and elevation
  /// shadows automatically under thermal pressure or low battery.
  CyberPalette withThermalConfig(ThermalConfig config) {
    final double blurScale;
    final double shadowScale;
    if (config.forceFlatAcrylic || config.blurSigma <= 0.0) {
      blurScale = 0.0;
      shadowScale = config.targetFps <= 15 ? 0.0 : 0.3;
    } else if (config.blurSigma <= 8.0) {
      blurScale = (config.blurSigma / 24.0).clamp(0.0, 1.0);
      shadowScale = 0.55;
    } else if (config.blurSigma <= 16.0) {
      blurScale = 0.8;
      shadowScale = 0.85;
    } else {
      blurScale = 1.0;
      shadowScale = 1.0;
    }
    return copyWith(
      thermalBlurScale: blurScale,
      thermalShadowScale: shadowScale,
      thermalForceFlatAcrylic: config.forceFlatAcrylic,
    );
  }

  bool get isDaylight => themeMode == AppThemeMode.daylight;
  bool get isAmoled => themeMode == AppThemeMode.amoled;
  Brightness get brightness => isDaylight ? Brightness.light : Brightness.dark;

  factory CyberPalette.fromPreset(
    CyberAccentPreset preset, {
    GlassIntensity glass = GlassIntensity.balanced,
    AppThemeMode themeMode = AppThemeMode.dark,
    GlassRimStyle rimStyle = GlassRimStyle.chromatic,
    CornerStyle cornerStyle = CornerStyle.squircle,
    CardDensity cardDensity = CardDensity.balanced,
    double glassBlurScale = 1.0,
    String customPrimaryHex = '',
    String customSecondaryHex = '',
  }) {
    final overridePrimary = parseHexColorOrNull(customPrimaryHex);
    final overrideSecondary = parseHexColorOrNull(customSecondaryHex);
    final safeBlurScale = glassBlurScale.isNaN
        ? 1.0
        : glassBlurScale.clamp(0.4, 1.6).toDouble();

    final isLight = themeMode == AppThemeMode.daylight;
    if (isLight) {
      return CyberPalette(
        themeMode: AppThemeMode.daylight,
        preset: preset,
        glass: glass,
        rimStyle: rimStyle,
        cornerStyle: cornerStyle,
        cardDensity: cardDensity,
        glassBlurScale: safeBlurScale,
        customPrimaryHex: customPrimaryHex,
        customSecondaryHex: customSecondaryHex,
        background: const Color(0xFFEEF2FF),
        surface: const Color(0xFFF7F8FF),
        surfaceElevated: const Color(0xFFFFFFFF),
        primary: overridePrimary ?? preset.daylightPrimary,
        secondary: overrideSecondary ?? preset.daylightSecondary,
        accent: const Color(0xFFE11D48),
        success: const Color(0xFF047857),
        warning: const Color(0xFFB45309),
        sky: const Color(0xFF0369A1),
        textPrimary: const Color(0xFF141530),
        textSecondary: const Color(0xFF43476B),
        textTertiary: const Color(0xFF5E648F),
        terminalBackground: const Color(0xCCFFFFFF),
        terminalText: const Color(0xFF161836),
      );
    }

    if (themeMode == AppThemeMode.amoled) {
      return CyberPalette(
        themeMode: AppThemeMode.amoled,
        preset: preset,
        glass: glass,
        rimStyle: rimStyle,
        cornerStyle: cornerStyle,
        cardDensity: cardDensity,
        glassBlurScale: safeBlurScale,
        customPrimaryHex: customPrimaryHex,
        customSecondaryHex: customSecondaryHex,
        background: const Color(0xFF000000),
        surface: const Color(0xFF07080F),
        surfaceElevated: const Color(0xFF101321),
        primary: overridePrimary ?? preset.primary,
        secondary: overrideSecondary ?? preset.secondary,
        accent: preset.accent,
        success: const Color(0xFF34D399),
        warning: const Color(0xFFFBBF24),
        sky: const Color(0xFF38BDF8),
        textPrimary: const Color(0xFFFFFFFF),
        textSecondary: const Color(0xFFC2CCEB),
        textTertiary: const Color(0xFF8B97BF),
        terminalBackground: const Color(0xE6020307),
        terminalText: const Color(0xFFF1F5FF),
      );
    }

    return CyberPalette(
      themeMode: AppThemeMode.dark,
      preset: preset,
      glass: glass,
      rimStyle: rimStyle,
      cornerStyle: cornerStyle,
      cardDensity: cardDensity,
      glassBlurScale: safeBlurScale,
      customPrimaryHex: customPrimaryHex,
      customSecondaryHex: customSecondaryHex,
      background: const Color(0xFF090B1D),
      surface: const Color(0xFF141838),
      surfaceElevated: const Color(0xFF1C214A),
      primary: overridePrimary ?? preset.primary,
      secondary: overrideSecondary ?? preset.secondary,
      accent: preset.accent,
      success: const Color(0xFF34D399),
      warning: const Color(0xFFFBBF24),
      sky: const Color(0xFF38BDF8),
      textPrimary: const Color(0xFFF7F9FF),
      textSecondary: const Color(0xFFBDC7E8),
      textTertiary: const Color(0xFF8E99C4),
      terminalBackground: const Color(0xCC0D112B),
      terminalText: const Color(0xFFEEF2FF),
    );
  }

  static final CyberPalette defaultPalette = CyberPalette.fromPreset(
    CyberAccentPreset.violet,
    themeMode: AppThemeMode.dark,
  );

  static CyberPalette of(BuildContext context) {
    return Theme.of(context).extension<CyberPalette>() ?? defaultPalette;
  }

  /// High-contrast foreground colors computed from relative luminance (WCAG
  /// crossover ~0.184) so light & dark accent pills/buttons maintain >= 4.4:1
  /// contrast across all 6 presets in both Daylight and Dark modes.
  static Color contrastInkFor(Color background) =>
      background.computeLuminance() > 0.184
          ? const Color(0xFF070916)
          : Colors.white;

  Color get onPrimary => contrastInkFor(primary);
  Color get onSecondary => contrastInkFor(secondary);
  Color get onWarning => contrastInkFor(warning);
  Color get onAccent => contrastInkFor(accent);

  Color get onHeroGradient {
    final mid = Color.lerp(primary, secondary, 0.5) ?? primary;
    return contrastInkFor(mid);
  }

  Color get glassBorderActive => primary.withValues(alpha: isDaylight ? 0.56 : 0.62);
  Color get glassBorderIdle => isDaylight
      ? (glass == GlassIntensity.minimal
          ? primary.withValues(alpha: 0.20)
          : Colors.white.withValues(alpha: 0.86))
      : Colors.white.withValues(alpha: 0.19);

  Color get dividerColor => isDaylight
      ? primary.withValues(alpha: 0.16)
      : Colors.white.withValues(alpha: 0.12);

  Color get cardSurfaceTop => isDaylight
      ? Colors.white.withValues(alpha: (glass.fillAlpha + 0.14).clamp(0.45, 0.94))
      : Color.lerp(surfaceElevated, primary, 0.12)!
          .withValues(alpha: glass.fillAlpha);

  Color get cardSurfaceBottom => isDaylight
      ? Color.lerp(Colors.white, primary, 0.04)!
          .withValues(alpha: glass.fillAlpha.clamp(0.36, 0.88))
      : Color.lerp(surface, Colors.black, 0.20)!
          .withValues(alpha: (glass.fillAlpha + 0.12).clamp(0.0, 0.95));

  LinearGradient get heroGradient => LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [primary, secondary],
  );

  LinearGradient squircleGradient(Color start, Color end) => LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [start, end],
  );

  LinearGradient cardBevelGradient({bool isSelected = false}) {
    if (isDaylight) {
      final top = Colors.white.withValues(
        alpha: isSelected
            ? (glass.fillAlpha + 0.22).clamp(0.58, 0.96)
            : (glass.fillAlpha + 0.16).clamp(0.48, 0.94),
      );
      final mid = Color.lerp(
        Colors.white,
        primary,
        isSelected ? 0.09 : 0.025,
      )!.withValues(alpha: glass.fillAlpha.clamp(0.38, 0.90));
      final bottom = Color.lerp(
        const Color(0xFFF6F7FF),
        secondary,
        isSelected ? 0.07 : 0.02,
      )!.withValues(alpha: (glass.fillAlpha + 0.04).clamp(0.42, 0.92));
      return LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        stops: const [0.0, 0.48, 1.0],
        colors: [top, mid, bottom],
      );
    }

    final topColor = Color.lerp(
      surfaceElevated,
      primary,
      isSelected ? 0.24 : 0.11,
    )!.withValues(alpha: (glass.fillAlpha + 0.06).clamp(0.0, 0.96));
    final midColor = Color.lerp(
      surfaceElevated,
      secondary,
      isSelected ? 0.14 : 0.05,
    )!.withValues(alpha: glass.fillAlpha);
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      stops: const [0.0, 0.45, 1.0],
      colors: [topColor, midColor, cardSurfaceBottom],
    );
  }

  LinearGradient specularBorderGradient({bool isSelected = false}) {
    if (isDaylight) {
      return LinearGradient(
        begin: Alignment.centerLeft,
        end: Alignment.centerRight,
        colors: [
          Colors.white.withValues(alpha: 0.95),
          isSelected
              ? primary.withValues(alpha: 0.48)
              : Colors.white.withValues(alpha: 0.72),
          secondary.withValues(alpha: isSelected ? 0.34 : 0.12),
        ],
      );
    }
    return LinearGradient(
      begin: Alignment.centerLeft,
      end: Alignment.centerRight,
      colors: [
        Colors.white.withValues(alpha: isSelected ? 0.46 : 0.26),
        primary.withValues(alpha: isSelected ? 0.68 : 0.28),
        secondary.withValues(alpha: isSelected ? 0.42 : 0.08),
      ],
    );
  }

  List<BoxShadow> elevationShadows({
    bool isSelected = false,
    Color? glowColor,
  }) {
    if (thermalShadowScale <= 0.0) {
      return const <BoxShadow>[];
    }
    final glow = glowColor ?? primary;
    final s = thermalShadowScale.clamp(0.0, 1.0);
    if (isDaylight) {
      final primaryShadow = BoxShadow(
        color: const Color(0xFF4C3E94)
            .withValues(alpha: (isSelected ? 0.16 : 0.10) * s),
        blurRadius: (isSelected ? 26 : 18) * s,
        spreadRadius: isSelected ? 1 : -2,
        offset: Offset(0, 10 * s),
      );
      if (s < 0.5) return [primaryShadow];
      return [
        primaryShadow,
        BoxShadow(
          color: glow.withValues(alpha: (isSelected ? 0.24 : 0.08) * s),
          blurRadius: (isSelected ? 22 : 12) * s,
          offset: Offset(0, 3 * s),
        ),
      ];
    }
    final darkShadow = BoxShadow(
      color: Colors.black.withValues(alpha: (isSelected ? 0.56 : 0.44) * s),
      blurRadius: (isSelected ? 26 : 18) * s,
      spreadRadius: isSelected ? 1 : 0,
      offset: Offset(0, 10 * s),
    );
    if (s < 0.5) return [darkShadow];
    return [
      darkShadow,
      BoxShadow(
        color: glow.withValues(alpha: (isSelected ? 0.30 : 0.10) * s),
        blurRadius: (isSelected ? 24 : 14) * s,
        spreadRadius: isSelected ? 1 : -2,
        offset: Offset(0, 2 * s),
      ),
    ];
  }

  @override
  CyberPalette copyWith({
    AppThemeMode? themeMode,
    CyberAccentPreset? preset,
    GlassIntensity? glass,
    GlassRimStyle? rimStyle,
    CornerStyle? cornerStyle,
    CardDensity? cardDensity,
    double? glassBlurScale,
    String? customPrimaryHex,
    String? customSecondaryHex,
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
    double? thermalBlurScale,
    double? thermalShadowScale,
    bool? thermalForceFlatAcrylic,
  }) {
    return CyberPalette(
      themeMode: themeMode ?? this.themeMode,
      preset: preset ?? this.preset,
      glass: glass ?? this.glass,
      rimStyle: rimStyle ?? this.rimStyle,
      cornerStyle: cornerStyle ?? this.cornerStyle,
      cardDensity: cardDensity ?? this.cardDensity,
      glassBlurScale: glassBlurScale ?? this.glassBlurScale,
      customPrimaryHex: customPrimaryHex ?? this.customPrimaryHex,
      customSecondaryHex: customSecondaryHex ?? this.customSecondaryHex,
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
      thermalBlurScale: thermalBlurScale ?? this.thermalBlurScale,
      thermalShadowScale: thermalShadowScale ?? this.thermalShadowScale,
      thermalForceFlatAcrylic:
          thermalForceFlatAcrylic ?? this.thermalForceFlatAcrylic,
    );
  }

  @override
  CyberPalette lerp(ThemeExtension<CyberPalette>? other, double t) {
    if (other is! CyberPalette) return this;
    return CyberPalette(
      themeMode: t < 0.5 ? themeMode : other.themeMode,
      preset: t < 0.5 ? preset : other.preset,
      glass: t < 0.5 ? glass : other.glass,
      rimStyle: t < 0.5 ? rimStyle : other.rimStyle,
      cornerStyle: t < 0.5 ? cornerStyle : other.cornerStyle,
      cardDensity: t < 0.5 ? cardDensity : other.cardDensity,
      glassBlurScale: glassBlurScale + (other.glassBlurScale - glassBlurScale) * t,
      customPrimaryHex: t < 0.5 ? customPrimaryHex : other.customPrimaryHex,
      customSecondaryHex: t < 0.5 ? customSecondaryHex : other.customSecondaryHex,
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
      thermalBlurScale:
          thermalBlurScale + (other.thermalBlurScale - thermalBlurScale) * t,
      thermalShadowScale: thermalShadowScale +
          (other.thermalShadowScale - thermalShadowScale) * t,
      thermalForceFlatAcrylic:
          t < 0.5 ? thermalForceFlatAcrylic : other.thermalForceFlatAcrylic,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is CyberPalette &&
        other.themeMode == themeMode &&
        other.preset == preset &&
        other.glass == glass &&
        other.rimStyle == rimStyle &&
        other.cornerStyle == cornerStyle &&
        other.cardDensity == cardDensity &&
        other.glassBlurScale == glassBlurScale &&
        other.customPrimaryHex == customPrimaryHex &&
        other.customSecondaryHex == customSecondaryHex &&
        other.background == background &&
        other.surface == surface &&
        other.surfaceElevated == surfaceElevated &&
        other.primary == primary &&
        other.secondary == secondary &&
        other.accent == accent &&
        other.success == success &&
        other.warning == warning &&
        other.sky == sky &&
        other.textPrimary == textPrimary &&
        other.textSecondary == textSecondary &&
        other.textTertiary == textTertiary &&
        other.terminalBackground == terminalBackground &&
        other.terminalText == terminalText &&
        other.thermalBlurScale == thermalBlurScale &&
        other.thermalShadowScale == thermalShadowScale &&
        other.thermalForceFlatAcrylic == thermalForceFlatAcrylic;
  }

  @override
  int get hashCode => Object.hashAll([
        themeMode,
        preset,
        glass,
        rimStyle,
        cornerStyle,
        cardDensity,
        glassBlurScale,
        customPrimaryHex,
        customSecondaryHex,
        background,
        surface,
        surfaceElevated,
        primary,
        secondary,
        accent,
        success,
        warning,
        sky,
        textPrimary,
        textSecondary,
        textTertiary,
        terminalBackground,
        terminalText,
        thermalBlurScale,
        thermalShadowScale,
        thermalForceFlatAcrylic,
      ]);
}

// =====================================================================
// FLUID TYPOGRAPHY & CACHED INHERITED METRICS ENGINE
// =====================================================================
class FluidMetricsData {
  final Size size;
  final double scaleFactor;
  final bool isUltraCompact;
  final bool isShortViewport;
  final EdgeInsets pagePadding;
  final TextScaler clampedTextScaler;

  const FluidMetricsData({
    required this.size,
    required this.scaleFactor,
    required this.isUltraCompact,
    required this.isShortViewport,
    required this.pagePadding,
    required this.clampedTextScaler,
  });

  factory FluidMetricsData.compute(Size size, TextScaler rawScaler) {
    final scale = FluidSize.computeScaleFactor(size);
    final h = size.width < 340 ? 12.0 : (size.width < 600 ? 16.0 : 20.0);
    final v = size.height < 460 ? 10.0 : 14.0;
    final maxScale = (size.width < 340 || size.height < 440) ? 1.08 : 1.20;
    return FluidMetricsData(
      size: size,
      scaleFactor: scale,
      isUltraCompact: size.width < 340,
      isShortViewport: size.height < 480,
      pagePadding: EdgeInsets.symmetric(horizontal: h, vertical: v),
      clampedTextScaler: rawScaler.clamp(
        minScaleFactor: 0.85,
        maxScaleFactor: maxScale,
      ),
    );
  }

  @override
  bool operator ==(Object other) {
    return other is FluidMetricsData &&
        other.size == size &&
        other.scaleFactor == scaleFactor &&
        other.clampedTextScaler == clampedTextScaler;
  }

  @override
  int get hashCode => Object.hash(size, scaleFactor, clampedTextScaler);
}

/// Caches viewport dimensions, scale factor, and clamped [TextScaler] once at
/// the app root so leaf widgets never churn on `MediaQuery.sizeOf(context)`.
class FluidMetrics extends InheritedWidget {
  final FluidMetricsData data;

  const FluidMetrics({
    super.key,
    required this.data,
    required super.child,
  });

  static FluidMetricsData? maybeOf(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<FluidMetrics>()?.data;
  }

  @override
  bool updateShouldNotify(FluidMetrics oldWidget) => data != oldWidget.data;
}

class FluidSize {
  static const double baselineWidth = 390.0;
  static const double baselineHeight = 780.0;

  static double computeScaleFactor(Size size) {
    final shortest = size.shortestSide;
    final widthRatio = size.width / baselineWidth;
    final shortRatio = shortest / baselineWidth;
    final heightCap = (size.height / baselineHeight).clamp(0.76, 1.25);

    final blended = (shortRatio * 0.72) + (widthRatio * 0.28);
    final raw =
        blended < heightCap ? blended : (blended * 0.55 + heightCap * 0.45);
    return raw.clamp(0.75, 1.22);
  }

  static double getScaleFactor(BuildContext context) {
    final cached = FluidMetrics.maybeOf(context);
    if (cached != null) return cached.scaleFactor;
    return computeScaleFactor(MediaQuery.sizeOf(context));
  }

  static bool isUltraCompact(BuildContext context) =>
      FluidMetrics.maybeOf(context)?.isUltraCompact ??
      (MediaQuery.sizeOf(context).width < 340);

  static bool isShortViewport(BuildContext context) =>
      FluidMetrics.maybeOf(context)?.isShortViewport ??
      (MediaQuery.sizeOf(context).height < 480);

  static EdgeInsets pagePadding(BuildContext context) {
    final cached = FluidMetrics.maybeOf(context);
    if (cached != null) return cached.pagePadding;
    final size = MediaQuery.sizeOf(context);
    final h = size.width < 340 ? 12.0 : (size.width < 600 ? 16.0 : 20.0);
    final v = size.height < 460 ? 10.0 : 14.0;
    return EdgeInsets.symmetric(horizontal: h, vertical: v);
  }

  static double font(BuildContext context, double baseSize) {
    return (baseSize * getScaleFactor(context) * 2.0).roundToDouble() / 2.0;
  }

  static double space(BuildContext context, double baseSpace) {
    return (baseSpace * getScaleFactor(context)).roundToDouble();
  }

  static TextScaler clampedTextScaler(BuildContext context) {
    final cached = FluidMetrics.maybeOf(context);
    if (cached != null) return cached.clampedTextScaler;
    final size = MediaQuery.sizeOf(context);
    final maxScale = (size.width < 340 || size.height < 440) ? 1.08 : 1.20;
    return MediaQuery.textScalerOf(context).clamp(
      minScaleFactor: 0.85,
      maxScaleFactor: maxScale,
    );
  }
}

extension FluidContext on BuildContext {
  double get screenWidth =>
      FluidMetrics.maybeOf(this)?.size.width ?? MediaQuery.sizeOf(this).width;
  double get screenHeight =>
      FluidMetrics.maybeOf(this)?.size.height ?? MediaQuery.sizeOf(this).height;
  double get devicePixelRatio => MediaQuery.devicePixelRatioOf(this);
  EdgeInsets get viewPadding => MediaQuery.paddingOf(this);
  EdgeInsets get viewInsets => MediaQuery.viewInsetsOf(this);

  double fluidFont(double base) => FluidSize.font(this, base);
  double fluidSpace(double base) => FluidSize.space(this, base);
  TextScaler get clampedScaler => FluidSize.clampedTextScaler(this);
  CyberPalette get palette => CyberPalette.of(this);

  bool get isCompact => screenWidth < 600;
  bool get isMedium => screenWidth >= 600 && screenWidth <= 840;
  bool get isExpanded => screenWidth > 840;
  bool get isUltraCompact => FluidSize.isUltraCompact(this);
  bool get isShortViewport => FluidSize.isShortViewport(this);
}

// =====================================================================
// APPLE LIQUID GLASS MATERIAL 3 THEME (DAYLIGHT + VIBRANT DARK)
// =====================================================================
class CyberTheme {
  static ThemeData get themeData => fromPalette(CyberPalette.defaultPalette);

  static ThemeData fromPalette(CyberPalette palette) {
    final colorScheme = palette.isDaylight
        ? ColorScheme.light(
            primary: palette.primary,
            secondary: palette.secondary,
            surface: palette.surface,
            error: palette.accent,
            onPrimary: palette.onPrimary,
            onSecondary: palette.onSecondary,
            onSurface: palette.textPrimary,
          )
        : ColorScheme.dark(
            primary: palette.primary,
            secondary: palette.secondary,
            surface: palette.surface,
            error: palette.accent,
            onPrimary: palette.onPrimary,
            onSecondary: palette.onSecondary,
            onSurface: palette.textPrimary,
          );

    return ThemeData(
      useMaterial3: true,
      brightness: palette.brightness,
      scaffoldBackgroundColor: palette.background,
      colorScheme: colorScheme,
      textTheme: (palette.isDaylight
              ? ThemeData.light().textTheme
              : ThemeData.dark().textTheme)
          .apply(
            bodyColor: palette.textPrimary,
            displayColor: palette.textPrimary,
          ),
      appBarTheme: AppBarTheme(
        backgroundColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: TextStyle(
          fontSize: 18,
          fontWeight: FontWeight.w800,
          letterSpacing: -0.4,
          color: palette.textPrimary,
        ),
      ),
      dividerTheme: DividerThemeData(
        color: palette.dividerColor,
        thickness: 1,
        space: 1,
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: palette.isDaylight
            ? const Color(0xF5FFFFFF)
            : palette.surfaceElevated,
        contentTextStyle: TextStyle(
          color: palette.textPrimary,
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: palette.primary.withValues(alpha: 0.40)),
        ),
      ),
      extensions: [palette],
    );
  }
}

/// Expressive bouncy jelly micro-interaction wrapper for pills, cards, and buttons.
class FluidPressScale extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final double pressedScale;
  final Duration duration;

  const FluidPressScale({
    super.key,
    required this.child,
    this.onTap,
    this.pressedScale = 0.93,
    this.duration = const Duration(milliseconds: 220),
  });

  @override
  State<FluidPressScale> createState() => _FluidPressScaleState();
}

class _FluidPressScaleState extends State<FluidPressScale> {
  bool _isPressed = false;

  void _setPressed(bool value) {
    if (_isPressed == value) return;
    setState(() => _isPressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    if (disableAnimations) {
      if (widget.onTap == null) return widget.child;
      return GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: widget.onTap,
        child: widget.child,
      );
    }

    final Widget scaled = AnimatedScale(
      scale: _isPressed ? widget.pressedScale : 1.0,
      duration: widget.duration,
      curve: _isPressed ? Curves.easeOutCubic : Curves.elasticOut,
      child: widget.child,
    );

    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => _setPressed(true),
      onPointerUp: (_) => _setPressed(false),
      onPointerCancel: (_) => _setPressed(false),
      child: widget.onTap != null
          ? GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: widget.onTap,
              child: scaled,
            )
          : scaled,
    );
  }
}

/// Top-edge specular highlight bar for Apple Liquid Glass curved bevel reflection.
class FluidSpecularBar extends StatelessWidget {
  final bool isSelected;
  final double height;
  final EdgeInsetsGeometry margin;

  const FluidSpecularBar({
    super.key,
    this.isSelected = false,
    this.height = 1.2,
    this.margin = const EdgeInsets.symmetric(horizontal: 12),
  });

  @override
  Widget build(BuildContext context) {
    final palette = CyberPalette.of(context);
    return Container(
      height: height,
      margin: margin,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(height),
        gradient: palette.specularBorderGradient(isSelected: isSelected),
      ),
    );
  }
}
