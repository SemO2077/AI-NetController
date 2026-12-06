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

export type ThemeMode = 'light' | 'dark';
export type AccentColorPreset = 'violet' | 'cyan' | 'emerald' | 'rose' | 'amber' | 'cobalt';
export type FontFamilyPreset = 'geometric' | 'jakarta' | 'system' | 'mono';
export type GlassIntensityPreset = 'clear' | 'balanced' | 'frosted';
export type AmbientModePreset = 'fluid' | 'aurora' | 'cyber' | 'minimal';

export interface PendingAiLaunchContext {
  prompt?: string;
  targetHostIds?: string[];
  scope?: 'single' | 'selected' | 'all' | 'group';
  attachScreen?: boolean;
  attachedImage?: { hostId: string; hostName: string; mime: string; base64: string };
  autoSend?: boolean;
}

export interface UIState {
  activeTab: NavTab;
  activeModal: ModalType;
  modalPayload: any | null;
  isOmnibarOpen: boolean;
  language: Language;
  selectedModel: string;
  pendingChatPrompt: string | null;
  pendingAiContext: PendingAiLaunchContext | null;
  hasCompletedOnboarding: boolean;

  // Apple Liquid Glass, Dual Polarity & Appearance Customization
  themeMode: ThemeMode;
  accentColor: AccentColorPreset;
  fontFamily: FontFamilyPreset;
  glassIntensity: GlassIntensityPreset;
  ambientMode: AmbientModePreset;
  isCustomizationOpen: boolean;

  isAutoDiscovery: boolean;
  isHitlEnabled: boolean;
  isBiometricEnabled: boolean;
  isCommandConfirmations: boolean;
  isSystemStateAlerts: boolean;

  setActiveTab: (tab: NavTab) => void;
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
  setAccentColor: (color: AccentColorPreset) => void;
  setFontFamily: (font: FontFamilyPreset) => void;
  setGlassIntensity: (glass: GlassIntensityPreset) => void;
  setAmbientMode: (mode: AmbientModePreset) => void;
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

const VALID_THEMES: ThemeMode[] = ['light', 'dark'];
const VALID_ACCENTS: AccentColorPreset[] = ['violet', 'cyan', 'emerald', 'rose', 'amber', 'cobalt'];
const VALID_FONTS: FontFamilyPreset[] = ['geometric', 'jakarta', 'system', 'mono'];
const VALID_GLASS: GlassIntensityPreset[] = ['clear', 'balanced', 'frosted'];
const VALID_AMBIENT: AmbientModePreset[] = ['fluid', 'aurora', 'cyber', 'minimal'];

export const applyAppearanceToDocument = (prefs: {
  themeMode: ThemeMode;
  accentColor: AccentColorPreset;
  fontFamily: FontFamilyPreset;
  glassIntensity: GlassIntensityPreset;
  ambientMode: AmbientModePreset;
}) => {
  if (typeof document === 'undefined') return;
  const root = document.documentElement;
  root.setAttribute('data-theme', prefs.themeMode);
  root.setAttribute('data-accent', prefs.accentColor);
  root.setAttribute('data-font', prefs.fontFamily);
  root.setAttribute('data-glass', prefs.glassIntensity);
  root.setAttribute('data-ambient', prefs.ambientMode);

  const canvasHex = prefs.themeMode === 'dark' ? '#090b1c' : '#f1f4ff';
  const metaTheme = document.querySelector('meta[name="theme-color"]');
  if (metaTheme) {
    metaTheme.setAttribute('content', canvasHex);
  }
};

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

const getInitialThemeMode = (): ThemeMode => {
  const saved = readStorage('ai_netcontroller_theme_mode') as ThemeMode | null;
  if (saved && VALID_THEMES.includes(saved)) return saved;
  return 'light';
};

const getInitialAccent = (): AccentColorPreset => {
  const saved = readStorage('ai_netcontroller_accent') as AccentColorPreset | null;
  if (saved && VALID_ACCENTS.includes(saved)) return saved;
  return 'violet';
};

const getInitialFont = (): FontFamilyPreset => {
  const saved = readStorage('ai_netcontroller_font') as FontFamilyPreset | null;
  if (saved && VALID_FONTS.includes(saved)) return saved;
  return 'geometric';
};

const getInitialGlass = (): GlassIntensityPreset => {
  const saved = readStorage('ai_netcontroller_glass') as GlassIntensityPreset | null;
  if (saved && VALID_GLASS.includes(saved)) return saved;
  return 'balanced';
};

const getInitialAmbient = (): AmbientModePreset => {
  const saved = readStorage('ai_netcontroller_ambient');
  if (saved === 'vibrant') return 'fluid';
  if (saved === 'subtle') return 'aurora';
  if (saved && VALID_AMBIENT.includes(saved as AmbientModePreset)) {
    return saved as AmbientModePreset;
  }
  return 'aurora';
};

const getInitialCustomizationOpen = (): boolean => {
  const saved = readStorage('ai_netcontroller_customization_open');
  if (saved !== null) return saved === 'true';
  return true;
};

const initialAppearance = {
  themeMode: getInitialThemeMode(),
  accentColor: getInitialAccent(),
  fontFamily: getInitialFont(),
  glassIntensity: getInitialGlass(),
  ambientMode: getInitialAmbient(),
};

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

export const useUIStore = create<UIState>((set, get) => ({
  activeTab: 'fleet',
  activeModal: 'none',
  modalPayload: null,
  isOmnibarOpen: false,
  language: getInitialLanguage(),
  selectedModel: getInitialModel(),
  pendingChatPrompt: null,
  pendingAiContext: null,
  hasCompletedOnboarding: getInitialOnboardingStatus(),

  themeMode: initialAppearance.themeMode,
  accentColor: initialAppearance.accentColor,
  fontFamily: initialAppearance.fontFamily,
  glassIntensity: initialAppearance.glassIntensity,
  ambientMode: initialAppearance.ambientMode,
  isCustomizationOpen: getInitialCustomizationOpen(),

  isAutoDiscovery: initialSecuritySettings.isAutoDiscovery,
  isHitlEnabled: initialSecuritySettings.isHitlEnabled,
  isBiometricEnabled: initialSecuritySettings.isBiometricEnabled,
  isCommandConfirmations: initialSecuritySettings.isCommandConfirmations,
  isSystemStateAlerts: initialSecuritySettings.isSystemStateAlerts,

  setActiveTab: (tab) => set({ activeTab: tab }),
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
    writeStorage('ai_netcontroller_theme_mode', themeMode);
    const s = get();
    applyAppearanceToDocument({
      themeMode,
      accentColor: s.accentColor,
      fontFamily: s.fontFamily,
      glassIntensity: s.glassIntensity,
      ambientMode: s.ambientMode,
    });
    set({ themeMode });
  },

  toggleThemeMode: () => {
    const next: ThemeMode = get().themeMode === 'light' ? 'dark' : 'light';
    get().setThemeMode(next);
  },

  setAccentColor: (accentColor) => {
    writeStorage('ai_netcontroller_accent', accentColor);
    const s = get();
    applyAppearanceToDocument({
      themeMode: s.themeMode,
      accentColor,
      fontFamily: s.fontFamily,
      glassIntensity: s.glassIntensity,
      ambientMode: s.ambientMode,
    });
    set({ accentColor });
  },

  setFontFamily: (fontFamily) => {
    writeStorage('ai_netcontroller_font', fontFamily);
    const s = get();
    applyAppearanceToDocument({
      themeMode: s.themeMode,
      accentColor: s.accentColor,
      fontFamily,
      glassIntensity: s.glassIntensity,
      ambientMode: s.ambientMode,
    });
    set({ fontFamily });
  },

  setGlassIntensity: (glassIntensity) => {
    writeStorage('ai_netcontroller_glass', glassIntensity);
    const s = get();
    applyAppearanceToDocument({
      themeMode: s.themeMode,
      accentColor: s.accentColor,
      fontFamily: s.fontFamily,
      glassIntensity,
      ambientMode: s.ambientMode,
    });
    set({ glassIntensity });
  },

  setAmbientMode: (ambientMode) => {
    writeStorage('ai_netcontroller_ambient', ambientMode);
    const s = get();
    applyAppearanceToDocument({
      themeMode: s.themeMode,
      accentColor: s.accentColor,
      fontFamily: s.fontFamily,
      glassIntensity: s.glassIntensity,
      ambientMode,
    });
    set({ ambientMode });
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
    const defaults = {
      themeMode: 'light' as ThemeMode,
      accentColor: 'violet' as AccentColorPreset,
      fontFamily: 'geometric' as FontFamilyPreset,
      glassIntensity: 'balanced' as GlassIntensityPreset,
      ambientMode: 'aurora' as AmbientModePreset,
    };
    writeStorage('ai_netcontroller_theme_mode', defaults.themeMode);
    writeStorage('ai_netcontroller_accent', defaults.accentColor);
    writeStorage('ai_netcontroller_font', defaults.fontFamily);
    writeStorage('ai_netcontroller_glass', defaults.glassIntensity);
    writeStorage('ai_netcontroller_ambient', defaults.ambientMode);
    applyAppearanceToDocument(defaults);
    set(defaults);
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
}));
