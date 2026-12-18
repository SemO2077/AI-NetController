import { create } from 'zustand';
import { readStorage, writeStorage } from '../utils/storage';
import { NavTab } from '../components/layout/FloatingPillNav';
import { Language } from '../i18n/translations';

export type ModalType =
  | 'none'
  | 'wol'
  | 'screen'
  | 'memory'
  | 'code'
  | 'wsConfig'
  | 'update'
  | 'hitl'
  | 'hostDetails'
  | 'addHost'
  | 'pcDaemonGui'
  | 'quickSetup'
  | 'shortcuts'
  | 'onboarding';

export type ThemeMode = 'dark' | 'amoled' | 'light';
export type AccentColorPreset =
  | 'violet'
  | 'cobalt'
  | 'cyan'
  | 'emerald'
  | 'rose'
  | 'amber'
  | 'acid'
  | 'crimson'
  | 'chrome'
  | 'ultraviolet'
  | 'custom';
export type FontFamilyPreset = 'geometric' | 'jakarta' | 'system' | 'mono';
export type GlassIntensityPreset = 'clear' | 'balanced' | 'mercury' | 'frosted';
export type AmbientModePreset =
  | 'caustics'
  | 'aurora'
  | 'fluid'
  | 'cyber'
  | 'starfield'
  | 'bokeh'
  | 'waves'
  | 'minimal';
export type RimStylePreset = 'chromatic' | 'accent' | 'frosted' | 'minimal';
export type CornerStylePreset = 'pill' | 'squircle' | 'sharp';
export type CardDensityPreset = 'spacious' | 'balanced' | 'compact';
export type BackdropSpeedPreset = 'calm' | 'live' | 'energetic';
export type BackdropIntensityPreset = 'subtle' | 'vivid' | 'bold';
export type HandednessPreset = 'right' | 'left';
export type CardDoubleTapAction = 'stream_or_wake' | 'expand' | 'terminal' | 'ai';
export type SettingsHubTab = 'overview' | 'appearance' | 'wol' | 'audit' | 'ai_security';

export interface AtmosphereThemeDefinition {
  id: string;
  name: string;
  nameBg: string;
  tagline: string;
  taglineBg: string;
  previewGradient: string;
  themeMode: ThemeMode;
  accentColor: AccentColorPreset;
  glassIntensity: GlassIntensityPreset;
  ambientMode: AmbientModePreset;
  rimStyle: RimStylePreset;
  cornerStyle: CornerStylePreset;
  backdropIntensity: BackdropIntensityPreset;
  backdropSpeed: BackdropSpeedPreset;
}

export const ATMOSPHERE_THEMES: AtmosphereThemeDefinition[] = [
  {
    id: 'neon_cyber',
    name: 'Neon Cyber-Glass',
    nameBg: 'Неон Кибер-Стъкло',
    tagline: 'Prismatic violet, liquid caustics & chromatic edges',
    taglineBg: 'Призматично виолетово, течна каустика и хроматични ръбове',
    previewGradient: 'from-[#1a103d] via-[#7c3aed] to-[#ec4899]',
    themeMode: 'dark',
    accentColor: 'violet',
    glassIntensity: 'balanced',
    ambientMode: 'caustics',
    rimStyle: 'chromatic',
    cornerStyle: 'squircle',
    backdropIntensity: 'vivid',
    backdropSpeed: 'live',
  },
  {
    id: 'obsidian_chrome',
    name: 'Obsidian Chrome',
    nameBg: 'Обсидиан Хром',
    tagline: 'Pure OLED black + liquid mercury chrome bevels',
    taglineBg: 'Истинско OLED черно + течен живачен хром',
    previewGradient: 'from-[#000000] via-[#334155] to-[#38bdf8]',
    themeMode: 'amoled',
    accentColor: 'chrome',
    glassIntensity: 'mercury',
    ambientMode: 'starfield',
    rimStyle: 'frosted',
    cornerStyle: 'squircle',
    backdropIntensity: 'vivid',
    backdropSpeed: 'calm',
  },
  {
    id: 'acid_overdrive',
    name: 'Acid Overdrive',
    nameBg: 'Киселинен Овърдрайв',
    tagline: 'High-voltage lime & ultraviolet 3D horizon grid',
    taglineBg: 'Високоволтов лайм и ултравиолетов 3D хоризонт',
    previewGradient: 'from-[#090b1c] via-[#84cc16] to-[#a855f7]',
    themeMode: 'amoled',
    accentColor: 'acid',
    glassIntensity: 'clear',
    ambientMode: 'cyber',
    rimStyle: 'accent',
    cornerStyle: 'sharp',
    backdropIntensity: 'bold',
    backdropSpeed: 'energetic',
  },
  {
    id: 'solaris_magma',
    name: 'Solaris Magma',
    nameBg: 'Соларис Магма',
    tagline: 'Molten crimson glass with sweeping plasma waves',
    taglineBg: 'Разтопено пурпурно стъкло и плазмени вълни',
    previewGradient: 'from-[#280914] via-[#ff2e63] to-[#fb923c]',
    themeMode: 'dark',
    accentColor: 'crimson',
    glassIntensity: 'mercury',
    ambientMode: 'waves',
    rimStyle: 'chromatic',
    cornerStyle: 'squircle',
    backdropIntensity: 'bold',
    backdropSpeed: 'live',
  },
  {
    id: 'abyssal_biolume',
    name: 'Abyssal Biolume',
    nameBg: 'Дълбоководен Биолум',
    tagline: 'Deep ocean aqua & emerald orbital plasma mesh',
    taglineBg: 'Дълбоководно аква и изумрудена орбитална плазма',
    previewGradient: 'from-[#041f28] via-[#06b6d4] to-[#34d399]',
    themeMode: 'dark',
    accentColor: 'emerald',
    glassIntensity: 'clear',
    ambientMode: 'fluid',
    rimStyle: 'accent',
    cornerStyle: 'pill',
    backdropIntensity: 'vivid',
    backdropSpeed: 'live',
  },
  {
    id: 'synthwave_pulse',
    name: 'Synthwave Pulse',
    nameBg: 'Синтуейв Импулс',
    tagline: 'Hot fuchsia, laser cyan & drifting prismatic bokeh',
    taglineBg: 'Гореща фуксия, лазерен циан и призматичен боке',
    previewGradient: 'from-[#1a0836] via-[#ff2e93] to-[#00f0ff]',
    themeMode: 'dark',
    accentColor: 'ultraviolet',
    glassIntensity: 'balanced',
    ambientMode: 'bokeh',
    rimStyle: 'chromatic',
    cornerStyle: 'pill',
    backdropIntensity: 'bold',
    backdropSpeed: 'energetic',
  },
  {
    id: 'sunlit_crystal',
    name: 'Sunlit Crystal',
    nameBg: 'Слънчев Кристал',
    tagline: 'Bright iOS daylight prism with azure optical glass',
    taglineBg: 'Слънчева iOS призма с лазурно оптично стъкло',
    previewGradient: 'from-[#eef2ff] via-[#60a5fa] to-[#a78bfa]',
    themeMode: 'light',
    accentColor: 'cobalt',
    glassIntensity: 'clear',
    ambientMode: 'aurora',
    rimStyle: 'frosted',
    cornerStyle: 'squircle',
    backdropIntensity: 'vivid',
    backdropSpeed: 'calm',
  },
  {
    id: 'sakura_quartz',
    name: 'Sakura Quartz',
    nameBg: 'Сакура Кварц',
    tagline: 'Soft rose-gold daylight glass with silk waves',
    taglineBg: 'Нежно розово-златно стъкло с копринени вълни',
    previewGradient: 'from-[#fff1f2] via-[#fb7185] to-[#fbbf24]',
    themeMode: 'light',
    accentColor: 'rose',
    glassIntensity: 'balanced',
    ambientMode: 'waves',
    rimStyle: 'chromatic',
    cornerStyle: 'pill',
    backdropIntensity: 'subtle',
    backdropSpeed: 'calm',
  },
];

export interface PendingAiLaunchContext {
  prompt?: string;
  targetHostIds?: string[];
  scope?: 'single' | 'selected' | 'all' | 'group';
  attachScreen?: boolean;
  attachedImage?: { hostId: string; hostName: string; mime: string; base64: string };
  autoSend?: boolean;
}

export interface AppearancePrefsSnapshot {
  themeMode: ThemeMode;
  accentColor: AccentColorPreset;
  fontFamily: FontFamilyPreset;
  glassIntensity: GlassIntensityPreset;
  ambientMode: AmbientModePreset;
  rimStyle: RimStylePreset;
  cornerStyle: CornerStylePreset;
  cardDensity: CardDensityPreset;
  backdropSpeed: BackdropSpeedPreset;
  backdropIntensity: BackdropIntensityPreset;
  glassBlurScale: number;
  customPrimaryHex: string;
  customSecondaryHex: string;
  handedness: HandednessPreset;
  enableSwipeNav: boolean;
  enableCardGestures: boolean;
  cardDoubleTapAction: CardDoubleTapAction;
  reducedMotionOverride: boolean;
}

export interface UIState extends AppearancePrefsSnapshot {
  activeTab: NavTab;
  requestedSettingsTab: SettingsHubTab | null;
  activeModal: ModalType;
  modalPayload: any | null;
  isOmnibarOpen: boolean;
  language: Language;
  selectedModel: string;
  pendingChatPrompt: string | null;
  pendingAiContext: PendingAiLaunchContext | null;
  hasCompletedOnboarding: boolean;
  isCustomizationOpen: boolean;
  activeAtmosphereId: string | null;

  isAutoDiscovery: boolean;
  isHitlEnabled: boolean;
  isBiometricEnabled: boolean;
  isCommandConfirmations: boolean;
  isSystemStateAlerts: boolean;

  setActiveTab: (tab: NavTab) => void;
  openSettingsTab: (tab: SettingsHubTab) => void;
  clearRequestedSettingsTab: () => void;
  openModal: (type: ModalType, payload?: any) => void;
  closeModal: () => void;
  toggleOmnibar: () => void;
  setOmnibarOpen: (isOpen: boolean) => void;
  setLanguage: (lang: Language) => void;
  toggleLanguage: () => void;
  setSelectedModel: (model: string) => void;
  setPendingChatPrompt: (prompt: string | null) => void;
  setPendingAiContext: (ctx: PendingAiLaunchContext | null) => void;
  openAiCompanionWith: (ctx: PendingAiLaunchContext) => void;
  setCompletedOnboarding: () => void;

  setThemeMode: (mode: ThemeMode) => void;
  toggleThemeMode: () => void;
  cycleThemeMode: () => ThemeMode;
  setAccentColor: (color: AccentColorPreset) => void;
  setCustomAccentColors: (primaryHex: string, secondaryHex: string) => void;
  setFontFamily: (font: FontFamilyPreset) => void;
  setGlassIntensity: (glass: GlassIntensityPreset) => void;
  setGlassBlurScale: (scale: number) => void;
  setAmbientMode: (mode: AmbientModePreset) => void;
  setRimStyle: (rim: RimStylePreset) => void;
  setCornerStyle: (corners: CornerStylePreset) => void;
  setCardDensity: (density: CardDensityPreset) => void;
  setBackdropSpeed: (speed: BackdropSpeedPreset) => void;
  setBackdropIntensity: (intensity: BackdropIntensityPreset) => void;
  setHandedness: (hand: HandednessPreset) => void;
  setEnableSwipeNav: (enabled: boolean) => void;
  setEnableCardGestures: (enabled: boolean) => void;
  setCardDoubleTapAction: (action: CardDoubleTapAction) => void;
  setReducedMotionOverride: (reduced: boolean) => void;
  applyAtmosphereTheme: (id: string) => void;
  randomizeAppearance: () => AtmosphereThemeDefinition;
  exportThemeCode: () => string;
  importThemeCode: (code: string) => { ok: boolean; error?: string };
  setCustomizationOpen: (open: boolean) => void;
  toggleCustomizationOpen: () => void;
  resetAppearance: () => void;
  setAutoDiscovery: (val: boolean) => void;
  setHitlEnabled: (val: boolean) => void;
  setBiometricEnabled: (val: boolean) => void;
  setCommandConfirmations: (val: boolean) => void;
  setSystemStateAlerts: (val: boolean) => void;
  hydrateSecuritySettings: (
    settings: Partial<{
      isAutoDiscovery: boolean;
      isHitlEnabled: boolean;
      isBiometricEnabled: boolean;
      isCommandConfirmations: boolean;
      isSystemStateAlerts: boolean;
    }>
  ) => void;
}

const VALID_THEMES: ThemeMode[] = ['dark', 'amoled', 'light'];
const VALID_ACCENTS: AccentColorPreset[] = [
  'violet',
  'cobalt',
  'cyan',
  'emerald',
  'rose',
  'amber',
  'acid',
  'crimson',
  'chrome',
  'ultraviolet',
  'custom',
];
const VALID_FONTS: FontFamilyPreset[] = ['geometric', 'jakarta', 'system', 'mono'];
const VALID_GLASS: GlassIntensityPreset[] = ['clear', 'balanced', 'mercury', 'frosted'];
const VALID_AMBIENT: AmbientModePreset[] = [
  'caustics',
  'aurora',
  'fluid',
  'cyber',
  'starfield',
  'bokeh',
  'waves',
  'minimal',
];
const VALID_RIMS: RimStylePreset[] = ['chromatic', 'accent', 'frosted', 'minimal'];
const VALID_CORNERS: CornerStylePreset[] = ['pill', 'squircle', 'sharp'];
const VALID_DENSITY: CardDensityPreset[] = ['spacious', 'balanced', 'compact'];
const VALID_SPEEDS: BackdropSpeedPreset[] = ['calm', 'live', 'energetic'];
const VALID_INTENSITIES: BackdropIntensityPreset[] = ['subtle', 'vivid', 'bold'];
const VALID_HANDS: HandednessPreset[] = ['right', 'left'];
const VALID_DOUBLE_TAP: CardDoubleTapAction[] = ['stream_or_wake', 'expand', 'terminal', 'ai'];

const HEX_COLOR_RE = /^#[0-9a-fA-F]{6}$/;

export const DEFAULT_APPEARANCE: AppearancePrefsSnapshot = {
  themeMode: 'dark',
  accentColor: 'violet',
  fontFamily: 'geometric',
  glassIntensity: 'balanced',
  ambientMode: 'caustics',
  rimStyle: 'chromatic',
  cornerStyle: 'squircle',
  cardDensity: 'balanced',
  backdropSpeed: 'live',
  backdropIntensity: 'vivid',
  glassBlurScale: 1.0,
  customPrimaryHex: '#a855f7',
  customSecondaryHex: '#22d3ee',
  handedness: 'right',
  enableSwipeNav: true,
  enableCardGestures: true,
  cardDoubleTapAction: 'stream_or_wake',
  reducedMotionOverride: false,
};

function sanitizeHexColor(hex: string | null | undefined, fallback: string): string {
  const trimmed = typeof hex === 'string' ? hex.trim() : '';
  return HEX_COLOR_RE.test(trimmed) ? trimmed.toLowerCase() : fallback;
}

function clampBlurScale(val: number): number {
  if (!Number.isFinite(val)) return 1.0;
  return Math.round(Math.min(1.4, Math.max(0.5, val)) * 100) / 100;
}

function hexToRgbTuple(hex: string): [number, number, number] {
  const safe = sanitizeHexColor(hex, '#a855f7');
  const num = parseInt(safe.slice(1), 16);
  return [(num >> 16) & 255, (num >> 8) & 255, num & 255];
}

function rgbaFromHex(hex: string, alpha: number): string {
  const [r, g, b] = hexToRgbTuple(hex);
  return `rgba(${r}, ${g}, ${b}, ${alpha})`;
}

const CUSTOM_VAR_KEYS = [
  '--theme-accent',
  '--theme-accent-bright',
  '--theme-accent-strong',
  '--theme-secondary',
  '--theme-tertiary',
  '--theme-accent-glow',
  '--theme-accent-soft',
  '--theme-accent-border',
  '--theme-hero-gradient',
  '--aurora-orb-1',
  '--aurora-orb-2',
  '--aurora-orb-3',
  '--aurora-orb-4',
  '--color-cyan-300',
  '--color-cyan-400',
  '--color-cyan-500',
  '--color-cyan-600',
] as const;

export const applyAppearanceToDocument = (prefs: Partial<AppearancePrefsSnapshot> & {
  themeMode: ThemeMode;
  accentColor: AccentColorPreset;
  fontFamily: FontFamilyPreset;
  glassIntensity: GlassIntensityPreset;
  ambientMode: AmbientModePreset;
}) => {
  if (typeof document === 'undefined') return;
  const root = document.documentElement;
  const merged: AppearancePrefsSnapshot = {
    ...DEFAULT_APPEARANCE,
    ...prefs,
    glassBlurScale: clampBlurScale(prefs.glassBlurScale ?? DEFAULT_APPEARANCE.glassBlurScale),
    customPrimaryHex: sanitizeHexColor(prefs.customPrimaryHex, DEFAULT_APPEARANCE.customPrimaryHex),
    customSecondaryHex: sanitizeHexColor(
      prefs.customSecondaryHex,
      DEFAULT_APPEARANCE.customSecondaryHex
    ),
  };

  root.setAttribute('data-theme', merged.themeMode);
  root.setAttribute('data-accent', merged.accentColor);
  root.setAttribute('data-font', merged.fontFamily);
  root.setAttribute('data-glass', merged.glassIntensity);
  root.setAttribute('data-ambient', merged.ambientMode);
  root.setAttribute('data-rim', merged.rimStyle);
  root.setAttribute('data-corners', merged.cornerStyle);
  root.setAttribute('data-density', merged.cardDensity);
  root.setAttribute('data-speed', merged.backdropSpeed);
  root.setAttribute('data-intensity', merged.backdropIntensity);
  root.setAttribute('data-hand', merged.handedness);
  if (merged.reducedMotionOverride) {
    root.setAttribute('data-reduced-motion', 'true');
  } else {
    root.removeAttribute('data-reduced-motion');
  }

  root.style.setProperty('--glass-blur-scale', String(merged.glassBlurScale));

  const speedMult =
    merged.backdropSpeed === 'calm' ? 1.65 : merged.backdropSpeed === 'energetic' ? 0.62 : 1.0;
  root.style.setProperty('--ambient-speed-mult', String(speedMult));

  const intensityMult =
    merged.backdropIntensity === 'subtle'
      ? 0.58
      : merged.backdropIntensity === 'bold'
      ? 1.38
      : 1.0;
  root.style.setProperty('--ambient-opacity-mult', String(intensityMult));

  if (merged.accentColor === 'custom') {
    const pHex = merged.customPrimaryHex;
    const sHex = merged.customSecondaryHex;
    root.style.setProperty('--theme-accent', pHex);
    root.style.setProperty('--theme-accent-bright', sHex);
    root.style.setProperty('--theme-accent-strong', pHex);
    root.style.setProperty('--theme-secondary', sHex);
    root.style.setProperty('--theme-tertiary', sHex);
    root.style.setProperty(
      '--theme-accent-glow',
      rgbaFromHex(pHex, merged.themeMode === 'light' ? 0.30 : 0.46)
    );
    root.style.setProperty(
      '--theme-accent-soft',
      rgbaFromHex(pHex, merged.themeMode === 'light' ? 0.14 : 0.22)
    );
    root.style.setProperty(
      '--theme-accent-border',
      rgbaFromHex(pHex, merged.themeMode === 'light' ? 0.46 : 0.60)
    );
    root.style.setProperty(
      '--theme-hero-gradient',
      `linear-gradient(135deg, ${pHex} 0%, ${sHex} 100%)`
    );
    root.style.setProperty('--aurora-orb-1', rgbaFromHex(pHex, 0.54));
    root.style.setProperty('--aurora-orb-2', rgbaFromHex(sHex, 0.46));
    root.style.setProperty('--aurora-orb-3', rgbaFromHex(pHex, 0.34));
    root.style.setProperty('--aurora-orb-4', rgbaFromHex(sHex, 0.30));
    root.style.setProperty('--color-cyan-300', sHex);
    root.style.setProperty('--color-cyan-400', pHex);
    root.style.setProperty('--color-cyan-500', pHex);
    root.style.setProperty('--color-cyan-600', pHex);
  } else {
    for (const k of CUSTOM_VAR_KEYS) {
      root.style.removeProperty(k);
    }
  }

  const canvasHex =
    merged.themeMode === 'amoled'
      ? '#000000'
      : merged.themeMode === 'dark'
      ? '#090b1c'
      : '#f1f4ff';
  const metaTheme = document.querySelector('meta[name="theme-color"]');
  if (metaTheme) {
    metaTheme.setAttribute('content', canvasHex);
  }
};

function readEnumStorage<T extends string>(key: string, valid: T[], fallback: T): T {
  const saved = readStorage(key);
  if (saved && valid.includes(saved as T)) return saved as T;
  return fallback;
}

function readBoolStorage(key: string, fallback: boolean): boolean {
  const saved = readStorage(key);
  if (saved === 'true') return true;
  if (saved === 'false') return false;
  return fallback;
}

const getInitialAppearance = (): AppearancePrefsSnapshot => {
  const rawAmbient = readStorage('ai_netcontroller_ambient');
  let ambientMode = DEFAULT_APPEARANCE.ambientMode;
  if (rawAmbient === 'vibrant') {
    ambientMode = 'fluid';
  } else if (rawAmbient === 'subtle') {
    ambientMode = 'aurora';
  } else if (rawAmbient && VALID_AMBIENT.includes(rawAmbient as AmbientModePreset)) {
    ambientMode = rawAmbient as AmbientModePreset;
  }

  const rawBlur = parseFloat(readStorage('ai_netcontroller_blur_scale') || '');

  return {
    themeMode: readEnumStorage('ai_netcontroller_theme_mode', VALID_THEMES, DEFAULT_APPEARANCE.themeMode),
    accentColor: readEnumStorage('ai_netcontroller_accent', VALID_ACCENTS, DEFAULT_APPEARANCE.accentColor),
    fontFamily: readEnumStorage('ai_netcontroller_font', VALID_FONTS, DEFAULT_APPEARANCE.fontFamily),
    glassIntensity: readEnumStorage('ai_netcontroller_glass', VALID_GLASS, DEFAULT_APPEARANCE.glassIntensity),
    ambientMode,
    rimStyle: readEnumStorage('ai_netcontroller_rim', VALID_RIMS, DEFAULT_APPEARANCE.rimStyle),
    cornerStyle: readEnumStorage('ai_netcontroller_corners', VALID_CORNERS, DEFAULT_APPEARANCE.cornerStyle),
    cardDensity: readEnumStorage('ai_netcontroller_density', VALID_DENSITY, DEFAULT_APPEARANCE.cardDensity),
    backdropSpeed: readEnumStorage('ai_netcontroller_speed', VALID_SPEEDS, DEFAULT_APPEARANCE.backdropSpeed),
    backdropIntensity: readEnumStorage(
      'ai_netcontroller_intensity',
      VALID_INTENSITIES,
      DEFAULT_APPEARANCE.backdropIntensity
    ),
    glassBlurScale: Number.isFinite(rawBlur) ? clampBlurScale(rawBlur) : DEFAULT_APPEARANCE.glassBlurScale,
    customPrimaryHex: sanitizeHexColor(
      readStorage('ai_netcontroller_custom_primary'),
      DEFAULT_APPEARANCE.customPrimaryHex
    ),
    customSecondaryHex: sanitizeHexColor(
      readStorage('ai_netcontroller_custom_secondary'),
      DEFAULT_APPEARANCE.customSecondaryHex
    ),
    handedness: readEnumStorage('ai_netcontroller_hand', VALID_HANDS, DEFAULT_APPEARANCE.handedness),
    enableSwipeNav: readBoolStorage('ai_netcontroller_swipe_nav', DEFAULT_APPEARANCE.enableSwipeNav),
    enableCardGestures: readBoolStorage(
      'ai_netcontroller_card_gestures',
      DEFAULT_APPEARANCE.enableCardGestures
    ),
    cardDoubleTapAction: readEnumStorage(
      'ai_netcontroller_card_dbltap',
      VALID_DOUBLE_TAP,
      DEFAULT_APPEARANCE.cardDoubleTapAction
    ),
    reducedMotionOverride: readBoolStorage(
      'ai_netcontroller_reduced_motion',
      DEFAULT_APPEARANCE.reducedMotionOverride
    ),
  };
};

function persistAppearanceSnapshot(snap: AppearancePrefsSnapshot) {
  writeStorage('ai_netcontroller_theme_mode', snap.themeMode);
  writeStorage('ai_netcontroller_accent', snap.accentColor);
  writeStorage('ai_netcontroller_font', snap.fontFamily);
  writeStorage('ai_netcontroller_glass', snap.glassIntensity);
  writeStorage('ai_netcontroller_ambient', snap.ambientMode);
  writeStorage('ai_netcontroller_rim', snap.rimStyle);
  writeStorage('ai_netcontroller_corners', snap.cornerStyle);
  writeStorage('ai_netcontroller_density', snap.cardDensity);
  writeStorage('ai_netcontroller_speed', snap.backdropSpeed);
  writeStorage('ai_netcontroller_intensity', snap.backdropIntensity);
  writeStorage('ai_netcontroller_blur_scale', String(snap.glassBlurScale));
  writeStorage('ai_netcontroller_custom_primary', snap.customPrimaryHex);
  writeStorage('ai_netcontroller_custom_secondary', snap.customSecondaryHex);
  writeStorage('ai_netcontroller_hand', snap.handedness);
  writeStorage('ai_netcontroller_swipe_nav', String(snap.enableSwipeNav));
  writeStorage('ai_netcontroller_card_gestures', String(snap.enableCardGestures));
  writeStorage('ai_netcontroller_card_dbltap', snap.cardDoubleTapAction);
  writeStorage('ai_netcontroller_reduced_motion', String(snap.reducedMotionOverride));
}

function snapshotFromState(s: AppearancePrefsSnapshot): AppearancePrefsSnapshot {
  return {
    themeMode: s.themeMode,
    accentColor: s.accentColor,
    fontFamily: s.fontFamily,
    glassIntensity: s.glassIntensity,
    ambientMode: s.ambientMode,
    rimStyle: s.rimStyle,
    cornerStyle: s.cornerStyle,
    cardDensity: s.cardDensity,
    backdropSpeed: s.backdropSpeed,
    backdropIntensity: s.backdropIntensity,
    glassBlurScale: s.glassBlurScale,
    customPrimaryHex: s.customPrimaryHex,
    customSecondaryHex: s.customSecondaryHex,
    handedness: s.handedness,
    enableSwipeNav: s.enableSwipeNav,
    enableCardGestures: s.enableCardGestures,
    cardDoubleTapAction: s.cardDoubleTapAction,
    reducedMotionOverride: s.reducedMotionOverride,
  };
}

function encodeBase64UrlUtf8(input: string): string {
  const bytes = new TextEncoder().encode(input);
  let bin = '';
  for (let i = 0; i < bytes.length; i++) {
    bin += String.fromCharCode(bytes[i]);
  }
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '');
}

function decodeBase64UrlUtf8(code: string): string {
  const padLen = (4 - (code.length % 4)) % 4;
  const padded = code.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat(padLen);
  const bin = atob(padded);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) {
    bytes[i] = bin.charCodeAt(i);
  }
  return new TextDecoder().decode(bytes);
}

const getInitialOnboardingStatus = (): boolean => {
  return (
    readStorage('ai_netcontroller_onboarding_completed') === 'true' ||
    readStorage('cst_onboarding_completed') === 'true'
  );
};

const getInitialLanguage = (): Language => {
  const saved = readStorage('wakeflow_language');
  if (saved === 'bg' || saved === 'en') return saved;
  if (typeof navigator !== 'undefined' && navigator.language?.toLowerCase().startsWith('bg')) {
    return 'bg';
  }
  return 'en';
};

const getInitialModel = (): string => {
  const saved = readStorage('wakeflow_selected_model');
  if (saved) {
    if (/^gemini-(?:1\.[05]|3\.\d)/i.test(saved)) {
      return 'gemini-2.5-flash';
    }
    return saved;
  }
  return 'gemini-2.5-flash';
};

const getInitialCustomizationOpen = (): boolean => {
  const saved = readStorage('ai_netcontroller_customization_open');
  if (saved !== null) return saved === 'true';
  return true;
};

const initialAppearance = getInitialAppearance();

const INITIAL_SECURITY_SETTINGS = {
  isAutoDiscovery: true,
  isHitlEnabled: true,
  isBiometricEnabled: false,
  isCommandConfirmations: true,
  isSystemStateAlerts: true,
};

type SecuritySettingsKey = keyof typeof INITIAL_SECURITY_SETTINGS;

const getInitialSecuritySettings = () => {
  try {
    const raw = readStorage('ai_net_ui_settings_v1');
    if (raw) {
      const parsed = JSON.parse(raw);
      if (parsed && typeof parsed === 'object') {
        return {
          isAutoDiscovery:
            typeof parsed.isAutoDiscovery === 'boolean'
              ? parsed.isAutoDiscovery
              : INITIAL_SECURITY_SETTINGS.isAutoDiscovery,
          isHitlEnabled:
            typeof parsed.isHitlEnabled === 'boolean'
              ? parsed.isHitlEnabled
              : INITIAL_SECURITY_SETTINGS.isHitlEnabled,
          isBiometricEnabled:
            typeof parsed.isBiometricEnabled === 'boolean'
              ? parsed.isBiometricEnabled
              : INITIAL_SECURITY_SETTINGS.isBiometricEnabled,
          isCommandConfirmations:
            typeof parsed.isCommandConfirmations === 'boolean'
              ? parsed.isCommandConfirmations
              : INITIAL_SECURITY_SETTINGS.isCommandConfirmations,
          isSystemStateAlerts:
            typeof parsed.isSystemStateAlerts === 'boolean'
              ? parsed.isSystemStateAlerts
              : INITIAL_SECURITY_SETTINGS.isSystemStateAlerts,
        };
      }
    }
  } catch {}
  return { ...INITIAL_SECURITY_SETTINGS };
};

const initialSecuritySettings = getInitialSecuritySettings();

const persistSecuritySetting = (patch: Partial<Record<SecuritySettingsKey, boolean>>) => {
  try {
    const current = getInitialSecuritySettings();
    writeStorage('ai_net_ui_settings_v1', JSON.stringify({ ...current, ...patch }));
  } catch {}
};

applyAppearanceToDocument(initialAppearance);

export const useUIStore = create<UIState>((set, get) => {
  const commitAppearancePatch = (
    patch: Partial<AppearancePrefsSnapshot>,
    atmosphereId: string | null = null
  ) => {
    const nextSnap = snapshotFromState({ ...get(), ...patch });
    persistAppearanceSnapshot(nextSnap);
    applyAppearanceToDocument(nextSnap);
    set({ ...nextSnap, activeAtmosphereId: atmosphereId });
  };

  return {
    activeTab: 'fleet',
    requestedSettingsTab: null,
    activeModal: 'none',
    modalPayload: null,
    isOmnibarOpen: false,
    language: getInitialLanguage(),
    selectedModel: getInitialModel(),
    pendingChatPrompt: null,
    pendingAiContext: null,
    hasCompletedOnboarding: getInitialOnboardingStatus(),

    ...initialAppearance,
    isCustomizationOpen: getInitialCustomizationOpen(),
    activeAtmosphereId: readStorage('ai_netcontroller_atmosphere_id'),

    isAutoDiscovery: initialSecuritySettings.isAutoDiscovery,
    isHitlEnabled: initialSecuritySettings.isHitlEnabled,
    isBiometricEnabled: initialSecuritySettings.isBiometricEnabled,
    isCommandConfirmations: initialSecuritySettings.isCommandConfirmations,
    isSystemStateAlerts: initialSecuritySettings.isSystemStateAlerts,

    setActiveTab: (tab) => set({ activeTab: tab }),
    openSettingsTab: (tab) =>
      set({
        activeTab: 'settings',
        requestedSettingsTab: tab,
        ...(tab === 'appearance' ? { isCustomizationOpen: true } : {}),
      }),
    clearRequestedSettingsTab: () => set({ requestedSettingsTab: null }),
    openModal: (type, payload = null) => set({ activeModal: type, modalPayload: payload }),
    closeModal: () => set({ activeModal: 'none', modalPayload: null }),
    toggleOmnibar: () => set((state) => ({ isOmnibarOpen: !state.isOmnibarOpen })),
    setOmnibarOpen: (isOpen) => set({ isOmnibarOpen: isOpen }),
    setCompletedOnboarding: () => {
      writeStorage('ai_netcontroller_onboarding_completed', 'true');
      writeStorage('cst_onboarding_completed', 'true');
      writeStorage('ai_netcontroller_onboarding_banner_dismissed', 'true');
      writeStorage('cst_onboarding_banner_dismissed', 'true');
      set({ hasCompletedOnboarding: true });
    },
    setLanguage: (lang) => {
      writeStorage('wakeflow_language', lang);
      set({ language: lang });
    },
    toggleLanguage: () =>
      set((state) => {
        const nextLang: Language = state.language === 'bg' ? 'en' : 'bg';
        writeStorage('wakeflow_language', nextLang);
        return { language: nextLang };
      }),
    setSelectedModel: (model) => {
      writeStorage('wakeflow_selected_model', model);
      set({ selectedModel: model });
    },
    setPendingChatPrompt: (prompt) => set({ pendingChatPrompt: prompt }),
    setPendingAiContext: (ctx) => set({ pendingAiContext: ctx }),
    openAiCompanionWith: (ctx) => set({ activeTab: 'chat', pendingAiContext: ctx }),

    setThemeMode: (themeMode) => {
      writeStorage('ai_netcontroller_atmosphere_id', '');
      commitAppearancePatch({ themeMode });
    },

    toggleThemeMode: () => {
      const current = get().themeMode;
      const next: ThemeMode = current === 'light' ? 'dark' : 'light';
      get().setThemeMode(next);
    },

    cycleThemeMode: () => {
      const current = get().themeMode;
      const next: ThemeMode =
        current === 'dark' ? 'amoled' : current === 'amoled' ? 'light' : 'dark';
      get().setThemeMode(next);
      return next;
    },

    setAccentColor: (accentColor) => {
      writeStorage('ai_netcontroller_atmosphere_id', '');
      commitAppearancePatch({ accentColor });
    },

    setCustomAccentColors: (primaryHex, secondaryHex) => {
      writeStorage('ai_netcontroller_atmosphere_id', '');
      commitAppearancePatch({
        accentColor: 'custom',
        customPrimaryHex: sanitizeHexColor(primaryHex, get().customPrimaryHex),
        customSecondaryHex: sanitizeHexColor(secondaryHex, get().customSecondaryHex),
      });
    },

    setFontFamily: (fontFamily) => commitAppearancePatch({ fontFamily }, get().activeAtmosphereId),
    setGlassIntensity: (glassIntensity) => {
      writeStorage('ai_netcontroller_atmosphere_id', '');
      commitAppearancePatch({ glassIntensity });
    },
    setGlassBlurScale: (scale) =>
      commitAppearancePatch({ glassBlurScale: clampBlurScale(scale) }, get().activeAtmosphereId),
    setAmbientMode: (ambientMode) => {
      writeStorage('ai_netcontroller_atmosphere_id', '');
      commitAppearancePatch({ ambientMode });
    },
    setRimStyle: (rimStyle) => {
      writeStorage('ai_netcontroller_atmosphere_id', '');
      commitAppearancePatch({ rimStyle });
    },
    setCornerStyle: (cornerStyle) => {
      writeStorage('ai_netcontroller_atmosphere_id', '');
      commitAppearancePatch({ cornerStyle });
    },
    setCardDensity: (cardDensity) =>
      commitAppearancePatch({ cardDensity }, get().activeAtmosphereId),
    setBackdropSpeed: (backdropSpeed) =>
      commitAppearancePatch({ backdropSpeed }, get().activeAtmosphereId),
    setBackdropIntensity: (backdropIntensity) =>
      commitAppearancePatch({ backdropIntensity }, get().activeAtmosphereId),
    setHandedness: (handedness) =>
      commitAppearancePatch({ handedness }, get().activeAtmosphereId),
    setEnableSwipeNav: (enableSwipeNav) =>
      commitAppearancePatch({ enableSwipeNav }, get().activeAtmosphereId),
    setEnableCardGestures: (enableCardGestures) =>
      commitAppearancePatch({ enableCardGestures }, get().activeAtmosphereId),
    setCardDoubleTapAction: (cardDoubleTapAction) =>
      commitAppearancePatch({ cardDoubleTapAction }, get().activeAtmosphereId),
    setReducedMotionOverride: (reducedMotionOverride) =>
      commitAppearancePatch({ reducedMotionOverride }, get().activeAtmosphereId),

    applyAtmosphereTheme: (id) => {
      const preset = ATMOSPHERE_THEMES.find((t) => t.id === id);
      if (!preset) return;
      writeStorage('ai_netcontroller_atmosphere_id', preset.id);
      commitAppearancePatch(
        {
          themeMode: preset.themeMode,
          accentColor: preset.accentColor,
          glassIntensity: preset.glassIntensity,
          ambientMode: preset.ambientMode,
          rimStyle: preset.rimStyle,
          cornerStyle: preset.cornerStyle,
          backdropIntensity: preset.backdropIntensity,
          backdropSpeed: preset.backdropSpeed,
        },
        preset.id
      );
    },

    randomizeAppearance: () => {
      const currentId = get().activeAtmosphereId;
      const pool = ATMOSPHERE_THEMES.filter((t) => t.id !== currentId);
      const chosen = pool[Math.floor(Math.random() * pool.length)] || ATMOSPHERE_THEMES[0];
      const randomModes: AmbientModePreset[] = [
        'caustics',
        'aurora',
        'fluid',
        'cyber',
        'starfield',
        'bokeh',
        'waves',
      ];
      const nonCustomAccents = VALID_ACCENTS.filter((a) => a !== 'custom');
      const accent =
        nonCustomAccents[Math.floor(Math.random() * nonCustomAccents.length)] || chosen.accentColor;
      const ambient =
        randomModes[Math.floor(Math.random() * randomModes.length)] || chosen.ambientMode;
      const glasses: GlassIntensityPreset[] = ['clear', 'balanced', 'mercury'];
      const glass = glasses[Math.floor(Math.random() * glasses.length)] || chosen.glassIntensity;

      writeStorage('ai_netcontroller_atmosphere_id', '');
      commitAppearancePatch(
        {
          themeMode: chosen.themeMode,
          accentColor: accent,
          glassIntensity: glass,
          ambientMode: ambient,
          rimStyle: chosen.rimStyle,
          cornerStyle: chosen.cornerStyle,
          backdropIntensity: chosen.backdropIntensity,
        },
        null
      );
      return { ...chosen, accentColor: accent, glassIntensity: glass, ambientMode: ambient };
    },

    exportThemeCode: () => {
      const s = snapshotFromState(get());
      return `AINET1:${encodeBase64UrlUtf8(JSON.stringify(s))}`;
    },

    importThemeCode: (rawCode) => {
      const trimmed = typeof rawCode === 'string' ? rawCode.trim() : '';
      if (!trimmed.startsWith('AINET1:') || trimmed.length < 12) {
        return { ok: false, error: 'Theme code must start with AINET1:' };
      }
      try {
        const jsonText = decodeBase64UrlUtf8(trimmed.slice(7));
        const parsed = JSON.parse(jsonText);
        if (!parsed || typeof parsed !== 'object') {
          return { ok: false, error: 'Invalid theme payload object.' };
        }
        const curr = snapshotFromState(get());
        const next: AppearancePrefsSnapshot = {
          themeMode: VALID_THEMES.includes(parsed.themeMode) ? parsed.themeMode : curr.themeMode,
          accentColor: VALID_ACCENTS.includes(parsed.accentColor)
            ? parsed.accentColor
            : curr.accentColor,
          fontFamily: VALID_FONTS.includes(parsed.fontFamily)
            ? parsed.fontFamily
            : curr.fontFamily,
          glassIntensity: VALID_GLASS.includes(parsed.glassIntensity)
            ? parsed.glassIntensity
            : curr.glassIntensity,
          ambientMode: VALID_AMBIENT.includes(parsed.ambientMode)
            ? parsed.ambientMode
            : curr.ambientMode,
          rimStyle: VALID_RIMS.includes(parsed.rimStyle) ? parsed.rimStyle : curr.rimStyle,
          cornerStyle: VALID_CORNERS.includes(parsed.cornerStyle)
            ? parsed.cornerStyle
            : curr.cornerStyle,
          cardDensity: VALID_DENSITY.includes(parsed.cardDensity)
            ? parsed.cardDensity
            : curr.cardDensity,
          backdropSpeed: VALID_SPEEDS.includes(parsed.backdropSpeed)
            ? parsed.backdropSpeed
            : curr.backdropSpeed,
          backdropIntensity: VALID_INTENSITIES.includes(parsed.backdropIntensity)
            ? parsed.backdropIntensity
            : curr.backdropIntensity,
          glassBlurScale:
            typeof parsed.glassBlurScale === 'number'
              ? clampBlurScale(parsed.glassBlurScale)
              : curr.glassBlurScale,
          customPrimaryHex: sanitizeHexColor(parsed.customPrimaryHex, curr.customPrimaryHex),
          customSecondaryHex: sanitizeHexColor(parsed.customSecondaryHex, curr.customSecondaryHex),
          handedness: VALID_HANDS.includes(parsed.handedness)
            ? parsed.handedness
            : curr.handedness,
          enableSwipeNav:
            typeof parsed.enableSwipeNav === 'boolean'
              ? parsed.enableSwipeNav
              : curr.enableSwipeNav,
          enableCardGestures:
            typeof parsed.enableCardGestures === 'boolean'
              ? parsed.enableCardGestures
              : curr.enableCardGestures,
          cardDoubleTapAction: VALID_DOUBLE_TAP.includes(parsed.cardDoubleTapAction)
            ? parsed.cardDoubleTapAction
            : curr.cardDoubleTapAction,
          reducedMotionOverride:
            typeof parsed.reducedMotionOverride === 'boolean'
              ? parsed.reducedMotionOverride
              : curr.reducedMotionOverride,
        };
        writeStorage('ai_netcontroller_atmosphere_id', '');
        commitAppearancePatch(next, null);
        return { ok: true };
      } catch {
        return { ok: false, error: 'Malformed or corrupted AINET1 theme code.' };
      }
    },

    setCustomizationOpen: (open) => {
      writeStorage('ai_netcontroller_customization_open', String(open));
      set({ isCustomizationOpen: open });
    },

    toggleCustomizationOpen: () =>
      set((state) => {
        const next = !state.isCustomizationOpen;
        writeStorage('ai_netcontroller_customization_open', String(next));
        return { isCustomizationOpen: next };
      }),

    resetAppearance: () => {
      writeStorage('ai_netcontroller_atmosphere_id', 'neon_cyber');
      commitAppearancePatch({ ...DEFAULT_APPEARANCE }, 'neon_cyber');
    },

    setAutoDiscovery: (val) => {
      persistSecuritySetting({ isAutoDiscovery: val });
      set({ isAutoDiscovery: val });
    },

    setHitlEnabled: (val) => {
      persistSecuritySetting({ isHitlEnabled: val });
      set({ isHitlEnabled: val });
    },

    setBiometricEnabled: (val) => {
      persistSecuritySetting({ isBiometricEnabled: val });
      set({ isBiometricEnabled: val });
    },

    setCommandConfirmations: (val) => {
      persistSecuritySetting({ isCommandConfirmations: val });
      set({ isCommandConfirmations: val });
    },

    setSystemStateAlerts: (val) => {
      persistSecuritySetting({ isSystemStateAlerts: val });
      set({ isSystemStateAlerts: val });
    },

    hydrateSecuritySettings: (settings) => {
      const cleanPatch: Partial<Record<SecuritySettingsKey, boolean>> = {};
      if (typeof settings.isAutoDiscovery === 'boolean') {
        cleanPatch.isAutoDiscovery = settings.isAutoDiscovery;
      }
      if (typeof settings.isHitlEnabled === 'boolean') {
        cleanPatch.isHitlEnabled = settings.isHitlEnabled;
      }
      if (typeof settings.isBiometricEnabled === 'boolean') {
        cleanPatch.isBiometricEnabled = settings.isBiometricEnabled;
      }
      if (typeof settings.isCommandConfirmations === 'boolean') {
        cleanPatch.isCommandConfirmations = settings.isCommandConfirmations;
      }
      if (typeof settings.isSystemStateAlerts === 'boolean') {
        cleanPatch.isSystemStateAlerts = settings.isSystemStateAlerts;
      }
      if (Object.keys(cleanPatch).length > 0) {
        persistSecuritySetting(cleanPatch);
        set(cleanPatch);
      }
    },
  };
});
