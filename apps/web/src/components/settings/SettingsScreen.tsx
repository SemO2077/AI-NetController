import React, { useState, useMemo } from 'react';
import {
  Brain,
  Radio,
  FileText,
  ShieldAlert,
  Fingerprint,
  Bell,
  Activity,
  ArrowUpCircle,
  ChevronRight,
  ChevronDown,
  Terminal,
  Check,
  RefreshCw,
  Clock,
  Languages,
  Monitor,
  ShieldCheck,
  QrCode,
  Sparkles,
  Palette,
  Type,
  Layers,
  RotateCcw,
  Eye,
  EyeOff,
  Code2,
  Trash2,
  AlertTriangle,
  Sun,
  Moon,
  Search,
  Zap,
  LayoutGrid,
  X,
  Dices,
  Contrast,
  Copy,
  Download,
  Hand,
  Gauge,
} from 'lucide-react';
import { HostDevice, WolPacketPayload, WolPacketTriggerSource, WolSchedule } from '../../types';
import { WolEnergyCalculator } from '../wol/WolEnergyCalculator';
import { WolHistoryLogViewer } from '../wol/WolHistoryLogViewer';
import { AuditLogViewer, ExecutionAuditEntry } from './AuditLogViewer';
import { useTranslation } from '../../i18n/useTranslation';
import { LanguageToggle } from '../ui/LanguageToggle';
import { ThemeQuickControls } from '../ui/ThemeQuickControls';
import { Presence } from '../ui/Presence';
import {
  useUIStore,
  ThemeMode,
  AccentColorPreset,
  FontFamilyPreset,
  GlassIntensityPreset,
  AmbientModePreset,
  RimStylePreset,
  CornerStylePreset,
  CardDensityPreset,
  BackdropSpeedPreset,
  BackdropIntensityPreset,
  HandednessPreset,
  CardDoubleTapAction,
  ATMOSPHERE_THEMES,
} from '../../store/uiStore';
import { copyToClipboard } from '../../utils/clipboard';
import { useFleetStore } from '../../store/fleetStore';
import { useWorkerStore } from '../../store/workerStore';
import { APP_VERSION_TAG } from '../../constants/version';

type SettingsHubTab = 'overview' | 'appearance' | 'wol' | 'audit' | 'ai_security';

const DEFAULT_BUILTIN_MODEL_IDS = new Set([
  'gemini-2.5-flash',
  'gemini-2.5-pro',
  'gemini-2.0-flash',
  'gemini-flash-latest',
  'deepseek-r1:latest',
  'qwen2.5-coder:latest',
]);

const CyberToggle = React.memo(
  ({
    checked,
    onChange,
    label = 'Toggle setting',
  }: {
    checked: boolean;
    onChange: (v: boolean) => void;
    label?: string;
  }) => (
    <button
      type="button"
      role="switch"
      aria-checked={checked}
      onClick={() => onChange(!checked)}
      className="motion-btn p-1.5 min-w-[44px] min-h-[40px] flex items-center justify-center shrink-0 cursor-pointer focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--theme-accent)] rounded-full"
      aria-label={label}
    >
      <div
        className={`w-12 h-7 rounded-full p-0.5 transition-all duration-200 flex items-center relative border ${
          checked ? 'liquid-hero-btn border-white/45' : 'liquid-control-pill'
        }`}
      >
        <div
          className={`w-5.5 h-5.5 rounded-full bg-white shadow-[0_2px_8px_rgba(15,23,42,0.28)] transition-transform duration-200 ${
            checked ? 'translate-x-5 scale-[1.04]' : 'translate-x-0 scale-[0.96]'
          }`}
        />
      </div>
    </button>
  )
);
CyberToggle.displayName = 'CyberToggle';

interface SettingsScreenProps {
  onOpenPersistentInstructions: () => void;
  onOpenCodeViewer: () => void;
  onOpenWsConfig: () => void;
  onOpenTerminalLogs: () => void;
  onOpenUpdateCenter?: () => void;
  onOpenWolScheduler?: () => void;
  activeWolSchedulesCount?: number;
  wolSchedules?: WolSchedule[];
  hostsCount?: number;
  hosts?: HostDevice[];
  onSendWolPacket?: (
    payload: WolPacketPayload,
    deviceId: string,
    source?: WolPacketTriggerSource,
    customDeviceName?: string
  ) => void;
  executionLogs?: ExecutionAuditEntry[];
}

const SettingsScreenComponent: React.FC<SettingsScreenProps> = ({
  onOpenPersistentInstructions,
  onOpenCodeViewer,
  onOpenWsConfig,
  onOpenTerminalLogs,
  onOpenUpdateCenter,
  onOpenWolScheduler,
  activeWolSchedulesCount: propActiveWolSchedulesCount,
  wolSchedules: propWolSchedules,
  hostsCount: propHostsCount,
  hosts: propHosts,
  onSendWolPacket: propSendWolPacket,
  executionLogs: propExecutionLogs,
}) => {
  const storeHosts = useFleetStore((s) => s.hosts);
  const storeWolSchedules = useFleetStore((s) => s.wolSchedules);
  const storeActiveWolSchedulesCount = useFleetStore((s) => s.activeWolSchedulesCount);
  const lastExecutionResult = useWorkerStore((s) => s.lastExecutionResult);

  const hosts = propHosts ?? storeHosts;
  const hostsCount = propHostsCount ?? hosts.length;
  const wolSchedules = propWolSchedules ?? storeWolSchedules;
  const activeWolSchedulesCount = propActiveWolSchedulesCount ?? storeActiveWolSchedulesCount;
  const onSendWolPacket = propSendWolPacket ?? useFleetStore.getState().sendWolPacket;
  const executionLogs = useMemo<ExecutionAuditEntry[]>(
    () =>
      propExecutionLogs ??
      (lastExecutionResult
        ? [
            {
              id: lastExecutionResult.command_id || 'latest-exec',
              timestamp: lastExecutionResult.timestamp,
              target_id: lastExecutionResult.target_id,
              status: lastExecutionResult.status,
              output: lastExecutionResult.output,
              exitCode: lastExecutionResult.exit_code,
              execution_time_ms: lastExecutionResult.execution_time_ms,
            },
          ]
        : []),
    [propExecutionLogs, lastExecutionResult]
  );
  const { t, language } = useTranslation();
  const isBg = language === 'bg';
  const [activeSettingsTab, setActiveSettingsTab] = useState<SettingsHubTab>('overview');
  const [settingsSearch, setSettingsSearch] = useState('');

  const selectedModel = useUIStore((s) => s.selectedModel);
  const setSelectedModel = useUIStore((s) => s.setSelectedModel);
  const themeMode = useUIStore((s) => s.themeMode);
  const setThemeMode = useUIStore((s) => s.setThemeMode);
  const accentColor = useUIStore((s) => s.accentColor);
  const setAccentColor = useUIStore((s) => s.setAccentColor);
  const fontFamily = useUIStore((s) => s.fontFamily);
  const setFontFamily = useUIStore((s) => s.setFontFamily);
  const glassIntensity = useUIStore((s) => s.glassIntensity);
  const setGlassIntensity = useUIStore((s) => s.setGlassIntensity);
  const ambientMode = useUIStore((s) => s.ambientMode);
  const setAmbientMode = useUIStore((s) => s.setAmbientMode);
  const rimStyle = useUIStore((s) => s.rimStyle);
  const setRimStyle = useUIStore((s) => s.setRimStyle);
  const cornerStyle = useUIStore((s) => s.cornerStyle);
  const setCornerStyle = useUIStore((s) => s.setCornerStyle);
  const cardDensity = useUIStore((s) => s.cardDensity);
  const setCardDensity = useUIStore((s) => s.setCardDensity);
  const backdropSpeed = useUIStore((s) => s.backdropSpeed);
  const setBackdropSpeed = useUIStore((s) => s.setBackdropSpeed);
  const backdropIntensity = useUIStore((s) => s.backdropIntensity);
  const setBackdropIntensity = useUIStore((s) => s.setBackdropIntensity);
  const glassBlurScale = useUIStore((s) => s.glassBlurScale);
  const setGlassBlurScale = useUIStore((s) => s.setGlassBlurScale);
  const customPrimaryHex = useUIStore((s) => s.customPrimaryHex);
  const customSecondaryHex = useUIStore((s) => s.customSecondaryHex);
  const setCustomAccentColors = useUIStore((s) => s.setCustomAccentColors);
  const handedness = useUIStore((s) => s.handedness);
  const setHandedness = useUIStore((s) => s.setHandedness);
  const enableSwipeNav = useUIStore((s) => s.enableSwipeNav);
  const setEnableSwipeNav = useUIStore((s) => s.setEnableSwipeNav);
  const enableCardGestures = useUIStore((s) => s.enableCardGestures);
  const setEnableCardGestures = useUIStore((s) => s.setEnableCardGestures);
  const cardDoubleTapAction = useUIStore((s) => s.cardDoubleTapAction);
  const setCardDoubleTapAction = useUIStore((s) => s.setCardDoubleTapAction);
  const reducedMotionOverride = useUIStore((s) => s.reducedMotionOverride);
  const setReducedMotionOverride = useUIStore((s) => s.setReducedMotionOverride);
  const activeAtmosphereId = useUIStore((s) => s.activeAtmosphereId);
  const applyAtmosphereTheme = useUIStore((s) => s.applyAtmosphereTheme);
  const randomizeAppearance = useUIStore((s) => s.randomizeAppearance);
  const exportThemeCode = useUIStore((s) => s.exportThemeCode);
  const importThemeCode = useUIStore((s) => s.importThemeCode);
  const requestedSettingsTab = useUIStore((s) => s.requestedSettingsTab);
  const clearRequestedSettingsTab = useUIStore((s) => s.clearRequestedSettingsTab);
  const [themeCodeInput, setThemeCodeInput] = useState('');
  const [themeCodeNotice, setThemeCodeNotice] = useState<string | null>(null);
  const isCustomizationOpen = useUIStore((s) => s.isCustomizationOpen);
  const toggleCustomizationOpen = useUIStore((s) => s.toggleCustomizationOpen);
  const resetAppearance = useUIStore((s) => s.resetAppearance);

  React.useEffect(() => {
    if (requestedSettingsTab) {
      setActiveSettingsTab(requestedSettingsTab);
      clearRequestedSettingsTab();
    }
  }, [requestedSettingsTab, clearRequestedSettingsTab]);
  const isAutoDiscovery = useUIStore((s) => s.isAutoDiscovery);
  const setAutoDiscovery = useUIStore((s) => s.setAutoDiscovery);
  const isHitlEnabled = useUIStore((s) => s.isHitlEnabled);
  const setHitlEnabled = useUIStore((s) => s.setHitlEnabled);
  const isBiometricEnabled = useUIStore((s) => s.isBiometricEnabled);
  const setBiometricEnabled = useUIStore((s) => s.setBiometricEnabled);
  const isCommandConfirmations = useUIStore((s) => s.isCommandConfirmations);
  const setCommandConfirmations = useUIStore((s) => s.setCommandConfirmations);
  const isSystemStateAlerts = useUIStore((s) => s.isSystemStateAlerts);
  const setSystemStateAlerts = useUIStore((s) => s.setSystemStateAlerts);
  const hydrateSecuritySettings = useUIStore((s) => s.hydrateSecuritySettings);

  const [isModelDropdownOpen, setIsModelDropdownOpen] = useState(false);
  const [isAddModelOpen, setIsAddModelOpen] = useState(false);
  const [newModelId, setNewModelId] = useState('');
  const [newModelName, setNewModelName] = useState('');
  const [newModelProvider, setNewModelProvider] = useState<
    'gemini' | 'ollama' | 'deepseek' | 'custom'
  >('gemini');
  const [newModelDesc, setNewModelDesc] = useState('');
  const [newModelEndpointUrl, setNewModelEndpointUrl] = useState('');
  const [newModelApiKey, setNewModelApiKey] = useState('');
  const [addModelError, setAddModelError] = useState<string | null>(null);
  const [isSavingModel, setIsSavingModel] = useState(false);
  const [testResult, setTestResult] = useState<string | null>(null);
  const [isTestingModel, setIsTestingModel] = useState(false);
  const [settingsSyncError, setSettingsSyncError] = useState<string | null>(null);
  const [biometricNotice, setBiometricNotice] = useState<string | null>(null);

  React.useEffect(() => {
    if (!isAddModelOpen && !isModelDropdownOpen) return;
    const handleKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.preventDefault();
        if (isAddModelOpen) {
          setIsAddModelOpen(false);
          setAddModelError(null);
        } else if (isModelDropdownOpen) {
          setIsModelDropdownOpen(false);
        }
      }
    };
    window.addEventListener('keydown', handleKeyDown);
    return () => window.removeEventListener('keydown', handleKeyDown);
  }, [isAddModelOpen, isModelDropdownOpen]);

  const persistSettingPatch = async (
    patch: Partial<{
      isAutoDiscovery: boolean;
      isHitlEnabled: boolean;
      isBiometricEnabled: boolean;
      isCommandConfirmations: boolean;
      isSystemStateAlerts: boolean;
    }>
  ) => {
    setSettingsSyncError(null);
    if (typeof patch.isAutoDiscovery === 'boolean') setAutoDiscovery(patch.isAutoDiscovery);
    if (typeof patch.isHitlEnabled === 'boolean') setHitlEnabled(patch.isHitlEnabled);
    if (typeof patch.isBiometricEnabled === 'boolean') setBiometricEnabled(patch.isBiometricEnabled);
    if (typeof patch.isCommandConfirmations === 'boolean') {
      setCommandConfirmations(patch.isCommandConfirmations);
    }
    if (typeof patch.isSystemStateAlerts === 'boolean') {
      setSystemStateAlerts(patch.isSystemStateAlerts);
    }

    try {
      const res = await fetch('/api/settings', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify(patch),
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok) {
        setSettingsSyncError(
          data.error ||
            (language === 'bg'
              ? `Неуспешно запазване на настройката (HTTP ${res.status}).`
              : `Failed to persist setting (HTTP ${res.status}).`)
        );
        return;
      }
      if (data?.settings) {
        hydrateSecuritySettings(data.settings);
      }
    } catch {
      setSettingsSyncError(
        language === 'bg'
          ? 'Контролният сървър е офлайн — настройката е запазена локално.'
          : 'Control server offline — preference saved locally.'
      );
    }
  };

  const handleToggleBiometric = async (nextVal: boolean) => {
    setBiometricNotice(null);
    if (nextVal) {
      if (
        typeof window === 'undefined' ||
        !window.isSecureContext ||
        typeof window.PublicKeyCredential === 'undefined'
      ) {
        setBiometricNotice(
          language === 'bg'
            ? 'WebAuthn / биометричната защита изисква HTTPS или защитен локален контекст (localhost).'
            : 'WebAuthn biometric lock requires HTTPS or a secure localhost context.'
        );
        return;
      }
      try {
        const available =
          typeof window.PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable ===
          'function'
            ? await window.PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable()
            : true;
        if (!available) {
          setBiometricNotice(
            language === 'bg'
              ? 'Няма открит хардуерен биометричен/PIN модул (Platform Authenticator) на това устройство.'
              : 'No platform biometric authenticator detected on this device.'
          );
          return;
        }
      } catch {
        setBiometricNotice(
          language === 'bg'
            ? 'Неуспешна проверка на биометричния хардуерен модул.'
            : 'Unable to verify hardware biometric authenticator.'
        );
        return;
      }
    }
    await persistSettingPatch({ isBiometricEnabled: nextVal });
  };

  const handleDeleteCustomModel = async (modelId: string, e: React.MouseEvent) => {
    e.stopPropagation();
    if (DEFAULT_BUILTIN_MODEL_IDS.has(modelId)) return;
    setSettingsSyncError(null);
    try {
      const res = await fetch(`/api/ai/models/${encodeURIComponent(modelId)}`, {
        method: 'DELETE',
        credentials: 'include',
      });
      const data = await res.json().catch(() => ({}));
      if (res.ok && data.success && Array.isArray(data.models)) {
        setModelsList(data.models);
        if (selectedModel === modelId && data.models.length > 0) {
          setSelectedModel(data.models[0].id);
        }
      } else {
        setSettingsSyncError(
          data.error ||
            (language === 'bg' ? 'Неуспешно премахване на модела.' : 'Failed to remove custom model.')
        );
      }
    } catch {
      setSettingsSyncError(
        language === 'bg' ? 'Грешка при връзка със сървъра.' : 'Failed to reach control server.'
      );
    }
  };

  const [modelsList, setModelsList] = useState<
    Array<{
      id: string;
      name: string;
      nameBg?: string;
      description: string;
      descriptionBg?: string;
      provider: string;
      isBuiltIn?: boolean;
    }>
  >([
    {
      id: 'gemini-2.5-flash',
      name: 'Gemini 2.5 Flash (Recommended)',
      nameBg: 'Gemini 2.5 Flash (Препоръчителен)',
      description: 'Fast multimodal reasoning model for real-time fleet triage & control',
      descriptionBg:
        'Бърз мултимодален модел за диагностика на флота и управление в реално време',
      provider: 'gemini',
    },
    {
      id: 'gemini-2.5-pro',
      name: 'Gemini 2.5 Pro',
      nameBg: 'Gemini 2.5 Pro',
      description: 'Deep reasoning and complex PowerShell/Linux orchestration model',
      descriptionBg: 'Модел за дълбоко разсъждение и сложна PowerShell/Linux оркестрация',
      provider: 'gemini',
    },
    {
      id: 'gemini-2.0-flash',
      name: 'Gemini 2.0 Flash',
      nameBg: 'Gemini 2.0 Flash',
      description: 'Lightweight low-latency model for quick sysadmin tasks',
      descriptionBg: 'Лек модел с ниско закъснение за бързи системни задачи',
      provider: 'gemini',
    },
    {
      id: 'gemini-flash-latest',
      name: 'Gemini Flash Latest',
      nameBg: 'Gemini Flash Latest',
      description: 'High-speed agentic model with structured tool-use capabilities',
      descriptionBg: 'Високоскоростен агентен модел със структурирано извикване на инструменти',
      provider: 'gemini',
    },
    {
      id: 'deepseek-r1:latest',
      name: 'DeepSeek-R1 (Local / Ollama)',
      nameBg: 'DeepSeek-R1 (Локален / Ollama)',
      description: 'Reasoning model for offline air-gapped network management',
      descriptionBg: 'Локален модел за разсъждение и автономно управление в изолирани мрежи',
      provider: 'deepseek',
    },
  ]);

  React.useEffect(() => {
    const controller = new AbortController();
    fetch('/api/ai/models', { credentials: 'include', signal: controller.signal })
      .then((res) => (res.ok ? res.json() : null))
      .then((data) => {
        if (!controller.signal.aborted && Array.isArray(data?.models) && data.models.length > 0) {
          setModelsList(data.models);
        }
      })
      .catch(() => {});

    fetch('/api/settings', { credentials: 'include', signal: controller.signal })
      .then((res) => (res.ok ? res.json() : null))
      .then((data) => {
        if (!controller.signal.aborted && data?.settings) {
          hydrateSecuritySettings(data.settings);
        }
      })
      .catch(() => {});

    return () => {
      controller.abort();
    };
  }, [hydrateSecuritySettings]);

  const handleTestModel = async (modelId: string) => {
    setIsTestingModel(true);
    setTestResult(null);
    try {
      const res = await fetch('/api/ai/models/test', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify({ modelId }),
      });
      const data = await res.json().catch(() => ({}));
      if (res.ok && data.success) {
        setTestResult(`Online (${data.latencyMs}ms)`);
      } else {
        setTestResult(
          `${data.error || (!res.ok ? `HTTP ${res.status}` : language === 'bg' ? 'Неуспешен тест' : 'Test failed')}`
        );
      }
    } catch {
      setTestResult(language === 'bg' ? 'Грешка при връзка' : 'Connection error');
    } finally {
      setIsTestingModel(false);
    }
  };

  const handleAddCustomModel = async (e: React.FormEvent) => {
    e.preventDefault();
    const cleanId = newModelId.trim();
    const cleanName = newModelName.trim();
    const cleanEndpoint = newModelEndpointUrl.trim();
    setAddModelError(null);

    if (!cleanId || !cleanName) {
      setAddModelError(
        isBg ? 'Въведете ID и показвано име на модела.' : 'Enter both a model ID and display name.'
      );
      return;
    }
    if (modelsList.some((m) => m.id.toLowerCase() === cleanId.toLowerCase())) {
      setAddModelError(
        isBg ? 'Вече съществува модел с този ID.' : 'A model with this identifier already exists.'
      );
      return;
    }
    if (newModelProvider === 'custom' && !cleanEndpoint) {
      setAddModelError(
        isBg ? 'URL адресът е задължителен за персонализиран модел.' : 'Endpoint URL is required for custom models.'
      );
      return;
    }
    if (cleanEndpoint && !/^https?:\/\/\S+/i.test(cleanEndpoint)) {
      setAddModelError(
        isBg ? 'URL адресът трябва да започва с http:// или https://' : 'Endpoint URL must start with http:// or https://'
      );
      return;
    }

    setIsSavingModel(true);
    try {
      const res = await fetch('/api/ai/models', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify({
          id: cleanId,
          name: cleanName,
          provider: newModelProvider,
          description: newModelDesc.trim() || 'Custom Model Endpoint',
          ...(cleanEndpoint ? { endpointUrl: cleanEndpoint } : {}),
          ...(newModelApiKey.trim() ? { apiKey: newModelApiKey.trim() } : {}),
        }),
      });
      const data = await res.json().catch(() => ({}));
      if (res.ok && data.success && data.models) {
        setModelsList(data.models);
        setSelectedModel(data.model.id);
        setTestResult(null);
        setNewModelId('');
        setNewModelName('');
        setNewModelDesc('');
        setNewModelEndpointUrl('');
        setNewModelApiKey('');
        setAddModelError(null);
        setIsAddModelOpen(false);
      } else {
        setAddModelError(
          data.error || (isBg ? `Грешка при запазване (HTTP ${res.status})` : `Failed to save model (HTTP ${res.status})`)
        );
      }
    } catch {
      setAddModelError(language === 'bg' ? 'Грешка при връзка със сървъра.' : 'Failed to reach control server.');
    } finally {
      setIsSavingModel(false);
    }
  };

  const settingsTabs: Array<{
    id: SettingsHubTab;
    label: string;
    icon: React.ComponentType<{ className?: string }>;
    badge?: string | number;
  }> = useMemo(
    () => [
      { id: 'overview', label: isBg ? 'Общ преглед' : 'Overview', icon: LayoutGrid },
      { id: 'appearance', label: isBg ? 'Облик' : 'Appearance', icon: Palette },
      {
        id: 'wol',
        label: isBg ? 'WoL & Енергия' : 'WoL & Energy',
        icon: Zap,
        badge:
          activeWolSchedulesCount !== undefined && activeWolSchedulesCount > 0
            ? activeWolSchedulesCount
            : undefined,
      },
      {
        id: 'audit',
        label: isBg ? 'Одит & Логове' : 'Audit & Logs',
        icon: ShieldCheck,
        badge: executionLogs.length > 0 ? executionLogs.length : undefined,
      },
      { id: 'ai_security', label: isBg ? 'AI & Сигурност' : 'AI & Security', icon: Brain },
    ],
    [isBg, activeWolSchedulesCount, executionLogs.length]
  );

  const searchableSettings = useMemo(
    () => [
      {
        id: 'pair',
        title: isBg ? 'Сдвои Телефон & PC (QR / PIN)' : 'Pair Phone & PC (QR / PIN)',
        keywords: 'qr pin pair setup phone mobile connect',
        tab: 'overview' as SettingsHubTab,
        action: () => useUIStore.getState().openModal('quickSetup'),
      },
      {
        id: 'daemon',
        title: isBg ? 'PC Демон Център' : 'PC Daemon Center',
        keywords: 'pc daemon host agent ban peers security',
        tab: 'overview' as SettingsHubTab,
        action: () => useUIStore.getState().openModal('pcDaemonGui'),
      },
      {
        id: 'ws',
        title: t('settings_ws_config'),
        keywords: 'websocket endpoint ws wss lan ip port vault crypto',
        tab: 'overview' as SettingsHubTab,
        action: () => onOpenWsConfig(),
      },
      {
        id: 'mdns',
        title: t('settings_autodiscovery'),
        keywords: 'mdns discovery network scan zeroconf auto',
        tab: 'overview' as SettingsHubTab,
      },
      {
        id: 'lang',
        title: t('settings_language'),
        keywords: 'language english bulgarian език български',
        tab: 'overview' as SettingsHubTab,
      },
      {
        id: 'appearance_studio',
        title: isBg ? 'Apple Liquid Glass Студио (Теми, Акценти, Шрифт)' : 'Apple Liquid Glass Studio (Daylight, Dark, Accent, Font)',
        keywords: 'theme daylight dark light violet accent glass frosted aurora font appearance',
        tab: 'appearance' as SettingsHubTab,
      },
      {
        id: 'wol_energy',
        title: isBg ? 'Зелена WoL Енергийна Ефективност & Седмична Графика' : 'Green WoL Energy Efficiency & Weekly Chart',
        keywords: 'wol energy calculator efficiency kwh co2 cost savings chart',
        tab: 'wol' as SettingsHubTab,
      },
      {
        id: 'wol_log',
        title: isBg ? 'Дневник на Magic пакетите (WoL)' : 'Magic Packet Log (WoL History)',
        keywords: 'wol magic packet log history mac broadcast secureon export csv json',
        tab: 'wol' as SettingsHubTab,
      },
      {
        id: 'wol_sched',
        title: t('settings_wol_scheduler'),
        keywords: 'wol schedule wake timer cron morning',
        tab: 'wol' as SettingsHubTab,
        action: () => onOpenWolScheduler?.(),
      },
      {
        id: 'audit_logs',
        title: isBg ? 'Одитен дневник за сигурност и команди' : 'Security & Command Audit Log',
        keywords: 'audit log security shell commands hitl daemon export',
        tab: 'audit' as SettingsHubTab,
      },
      {
        id: 'ai_model',
        title: t('settings_ai_model'),
        keywords: 'ai gemini ollama deepseek model custom copilot llm',
        tab: 'ai_security' as SettingsHubTab,
      },
      {
        id: 'memory',
        title: t('settings_memory'),
        keywords: 'memory rules persistent session instructions ai context',
        tab: 'ai_security' as SettingsHubTab,
        action: () => onOpenPersistentInstructions(),
      },
      {
        id: 'hitl_sec',
        title: t('settings_hitl'),
        keywords: 'hitl security firewall approval biometric lock alerts notifications',
        tab: 'ai_security' as SettingsHubTab,
      },
      {
        id: 'releases',
        title: isBg ? 'Бинарни Релийзи (.APK / .EXE) и Код' : 'Release Binaries (.APK / .EXE) & Source Code',
        keywords: 'download apk exe binary release source code update',
        tab: 'ai_security' as SettingsHubTab,
        action: () => onOpenCodeViewer(),
      },
    ],
    [isBg, t, onOpenWsConfig, onOpenWolScheduler, onOpenPersistentInstructions, onOpenCodeViewer]
  );

  const searchMatches = useMemo(() => {
    const q = settingsSearch.trim().toLowerCase();
    if (!q) return [];
    return searchableSettings.filter(
      (item) => item.title.toLowerCase().includes(q) || item.keywords.includes(q)
    );
  }, [settingsSearch, searchableSettings]);

  return (
    <div className="w-full max-w-6xl mx-auto pb-6 select-none space-y-4">
      {/* =====================================================================
          1. DETACHED FLOATING LIQUID GLASS SETTINGS HEADER
         ===================================================================== */}
      <header className="glass-liquid-elevated liquid-capsule-refract rounded-[26px] sm:rounded-[28px] px-4 py-3 flex items-center justify-between gap-3 flex-wrap">
        <div className="flex items-center gap-3 min-w-0">
          <div className="w-10 h-10 squircle-badge squircle-hero flex items-center justify-center shrink-0">
            <Palette className="w-5 h-5" />
          </div>
          <div className="min-w-0">
            <h1 className="text-fluid-title font-extrabold font-display ink-primary tracking-tight truncate">
              {isBg ? 'Настройки и Контролен Хъб' : 'Settings & Control Hub'}
            </h1>
            <p className="text-xs ink-muted truncate">
              {isBg
                ? 'Облик, WoL Енергия, Одитен дневник, AI и Zero-Trust сигурност'
                : 'Appearance studio, WoL & Energy, Audit Logs, AI & Zero-Trust'}
            </p>
          </div>
        </div>
        <div className="flex items-center gap-2 shrink-0 ml-auto">
          <ThemeQuickControls showAccentDots />
        </div>
      </header>

      {/* =====================================================================
          2. PILL-TABBED SETTINGS HUB SUB-NAV + INSTANT LIVE SEARCH
         ===================================================================== */}
      <div className="flex flex-col lg:flex-row items-stretch lg:items-center justify-between gap-2.5">
        <div
          role="tablist"
          aria-label={isBg ? 'Раздели за настройки' : 'Settings sections'}
          className="flex flex-wrap sm:flex-nowrap items-center gap-1 p-1.5 rounded-[22px] sm:rounded-full glass-liquid-subtle sm:overflow-x-auto scrollbar-none"
        >
          {settingsTabs.map((tab) => {
            const TabIcon = tab.icon;
            const active = activeSettingsTab === tab.id;
            return (
              <button
                key={tab.id}
                type="button"
                role="tab"
                aria-selected={active}
                onClick={() => setActiveSettingsTab(tab.id)}
                className={`relative h-9 px-2.5 sm:px-3.5 rounded-full text-xs font-display font-bold flex items-center gap-1.5 whitespace-nowrap shrink-0 transition cursor-pointer ${
                  active ? 'preserve-white' : 'ink-secondary hover:ink-primary'
                }`}
              >
                {active && (
                  <span className="absolute inset-0 rounded-full liquid-hero-btn pointer-events-none motion-pill-pop" />
                )}
                <TabIcon className="w-3.5 h-3.5 relative z-10 shrink-0" />
                <span className="relative z-10">{tab.label}</span>
                {tab.badge !== undefined && (
                  <span
                    className={`relative z-10 px-1.5 py-0.5 rounded-full text-[10px] font-mono leading-none ${
                      active ? 'bg-white/25 text-white' : 'bg-cyan-500/15 text-cyan-400'
                    }`}
                  >
                    {tab.badge}
                  </span>
                )}
              </button>
            );
          })}
        </div>

        <div className="relative lg:w-72 shrink-0">
          <Search className="w-3.5 h-3.5 text-cyan-400 absolute left-3.5 top-1/2 -translate-y-1/2 pointer-events-none z-10" />
          <input
            type="text"
            value={settingsSearch}
            onChange={(e) => setSettingsSearch(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === 'Escape' && settingsSearch) {
                e.preventDefault();
                setSettingsSearch('');
              } else if (e.key === 'Enter' && searchMatches.length > 0) {
                e.preventDefault();
                const first = searchMatches[0];
                setActiveSettingsTab(first.tab);
                if (first.action) first.action();
                setSettingsSearch('');
              }
            }}
            placeholder={isBg ? 'Търси в настройките...' : 'Search all settings...'}
            className="w-full h-10 pl-9 pr-8 rounded-full glass-liquid-subtle text-xs ink-primary placeholder:text-[var(--ink-secondary)] placeholder:opacity-80 focus:border-cyan-400/65 focus:outline-none"
          />
          {settingsSearch && (
            <button
              type="button"
              onClick={() => setSettingsSearch('')}
              className="absolute right-3 top-1/2 -translate-y-1/2 ink-muted hover:ink-primary cursor-pointer z-10"
              aria-label="Clear settings search"
            >
              <X className="w-3.5 h-3.5" />
            </button>
          )}
        </div>
      </div>

      {/* Instant Live Search Jump Results */}
      {settingsSearch.trim() && (
        <div className="glass-liquid rounded-[24px] p-3.5 space-y-2 motion-fade-in">
          <div className="flex items-center justify-between gap-2 px-1">
            <div className="text-[11px] font-mono font-bold text-cyan-400">
              {searchMatches.length > 0
                ? isBg
                  ? `Намерени настройки (${searchMatches.length})`
                  : `Matching settings (${searchMatches.length})`
                : isBg
                ? 'Няма намерени настройки за това търсене'
                : 'No settings match your search'}
            </div>
            {searchMatches.length > 0 && (
              <span className="hidden sm:inline text-[10px] font-mono ink-muted">
                Enter ↵ · Esc
              </span>
            )}
          </div>
          {searchMatches.length > 0 && (
            <div className="flex flex-wrap gap-2">
              {searchMatches.map((m) => {
                const tabMeta = settingsTabs.find((st) => st.id === m.tab);
                return (
                  <button
                    key={m.id}
                    type="button"
                    onClick={() => {
                      setActiveSettingsTab(m.tab);
                      if (m.action) m.action();
                      setSettingsSearch('');
                    }}
                    className="px-3 py-1.5 rounded-full liquid-control-pill text-xs font-semibold ink-primary flex items-center gap-1.5 cursor-pointer"
                  >
                    <span>{m.title}</span>
                    {tabMeta && (
                      <span className="px-1.5 py-0.5 rounded-full bg-cyan-500/12 text-[10px] font-mono ink-secondary">
                        {tabMeta.label}
                      </span>
                    )}
                    <ChevronRight className="w-3 h-3 text-cyan-400 shrink-0" />
                  </button>
                );
              })}
            </div>
          )}
        </div>
      )}

      {/* =====================================================================
          TAB: BOLD CYBER-GLASS APPEARANCE & GESTURE STUDIO
         ===================================================================== */}
      {activeSettingsTab === 'appearance' && (
      <div className="space-y-4 relative z-20">
        {/* Live Interactive Liquid Glass Preview Stage */}
        <div className="glass-liquid-elevated liquid-card-radius p-4 sm:p-5 relative overflow-hidden">
          <div
            aria-hidden="true"
            className="absolute inset-0 opacity-45 pointer-events-none"
            style={{
              background:
                'radial-gradient(circle at 18% 20%, var(--aurora-orb-1) 0%, transparent 55%), radial-gradient(circle at 82% 80%, var(--aurora-orb-2) 0%, transparent 55%)',
            }}
          />
          <div className="relative z-10 flex flex-col lg:flex-row lg:items-center justify-between gap-4">
            <div className="space-y-2 min-w-0 flex-1">
              <div className="flex items-center gap-2 flex-wrap">
                <span className="text-[11px] font-mono uppercase tracking-wider text-cyan-400 font-bold">
                  {isBg ? 'Жив Оптичен Преглед' : 'Live Optical Preview Stage'}
                </span>
                <span className="px-2 py-0.5 rounded-full bg-cyan-500/15 border border-cyan-400/35 text-[10px] font-mono font-bold text-cyan-400 uppercase">
                  {themeMode === 'amoled'
                    ? 'Obsidian OLED'
                    : themeMode === 'light'
                    ? isBg
                      ? 'Светъл Daylight'
                      : 'Bright Daylight'
                    : isBg
                    ? 'Тъмен Cyber-Glass'
                    : 'Vibrant Dark'}
                </span>
                <span className="px-2 py-0.5 rounded-full liquid-control-pill text-[10px] font-mono font-semibold ink-secondary uppercase">
                  {glassIntensity} · {rimStyle} · {ambientMode}
                </span>
              </div>
              <h2 className="font-display text-base sm:text-lg font-extrabold ink-primary tracking-tight">
                {isBg ? 'Болдиран Кибер-Стъкло Облик & Жестове' : 'Bold Cyber-Glass Studio & Ergonomics'}
              </h2>
              <p className="text-xs ink-muted max-w-xl">
                {isBg
                  ? 'Персонализирайте всяко оптично стъкло, 8 живи фона, хроматични ръбове, ъгли, плътност и жестове в реално време.'
                  : 'Customize optical Fresnel materials, 8 live GPU backdrops, chromatic rims, geometry, density, and touch/pointer gestures in real time.'}
              </p>
              <div className="flex flex-wrap items-center gap-2 pt-1">
                <button
                  type="button"
                  onClick={() => randomizeAppearance()}
                  className="motion-btn h-9 px-3.5 rounded-full liquid-hero-btn text-xs font-bold flex items-center gap-1.5 cursor-pointer"
                >
                  <Dices className="w-3.5 h-3.5" />
                  <span>{isBg ? 'Изненадай ме' : 'Surprise Me'}</span>
                </button>
                <button
                  type="button"
                  onClick={async () => {
                    const code = exportThemeCode();
                    await copyToClipboard(code);
                    setThemeCodeInput(code);
                    setThemeCodeNotice(isBg ? 'Кодът на темата е копиран!' : 'Theme code copied!');
                    window.setTimeout(() => setThemeCodeNotice(null), 2400);
                  }}
                  className="motion-btn h-9 px-3.5 rounded-full liquid-control-pill text-xs font-semibold flex items-center gap-1.5 cursor-pointer"
                >
                  <Copy className="w-3.5 h-3.5 text-cyan-400" />
                  <span>{isBg ? 'Копирай код' : 'Share Theme Code'}</span>
                </button>
                <button
                  type="button"
                  onClick={() => resetAppearance()}
                  className="motion-btn h-9 px-3.5 rounded-full liquid-control-pill text-xs font-semibold flex items-center gap-1.5 cursor-pointer"
                >
                  <RotateCcw className="w-3.5 h-3.5" />
                  <span>{isBg ? 'Нулирай' : 'Reset'}</span>
                </button>
              </div>
            </div>

            {/* Mini Interactive Workstation Preview Card */}
            <div className="glass-liquid liquid-card-radius p-3.5 w-full lg:w-72 shrink-0 iridescent-active-rim space-y-2.5">
              <div className="flex items-center justify-between gap-2">
                <div className="flex items-center gap-2 min-w-0">
                  <div className="w-8 h-8 squircle-badge squircle-hero flex items-center justify-center shrink-0">
                    <Monitor className="w-4 h-4" />
                  </div>
                  <div className="min-w-0">
                    <div className="text-xs font-display font-extrabold ink-primary truncate">WORKSTATION-01</div>
                    <div className="text-[10px] font-mono text-emerald-400 font-bold">ONLINE · 4ms</div>
                  </div>
                </div>
                <span className="px-2.5 py-1 rounded-full liquid-hero-btn text-[10px] font-bold shrink-0">
                  {isBg ? 'Екран' : 'Stream'}
                </span>
              </div>
              <div className="space-y-1">
                <div className="flex justify-between text-[10px] font-mono ink-secondary">
                  <span>CPU / GPU</span>
                  <span>38%</span>
                </div>
                <div className="h-1.5 rounded-full telemetry-track overflow-hidden">
                  <div
                    className="h-full w-[38%] rounded-full"
                    style={{ background: 'var(--theme-hero-gradient)' }}
                  />
                </div>
              </div>
            </div>
          </div>

          {/* Theme Code Import / Notice Bar */}
          <div className="relative z-10 mt-3 pt-3 border-t border-white/[0.08] flex flex-col sm:flex-row items-stretch sm:items-center gap-2">
            <input
              type="text"
              value={themeCodeInput}
              onChange={(e) => setThemeCodeInput(e.target.value)}
              placeholder={isBg ? 'Поставете AINET1:... код за импорт' : 'Paste AINET1:... theme code to import'}
              className="flex-1 h-9 px-3.5 rounded-full glass-liquid-subtle text-xs font-mono ink-primary focus:outline-none focus:border-cyan-400/60"
            />
            <button
              type="button"
              onClick={() => {
                const res = importThemeCode(themeCodeInput);
                setThemeCodeNotice(
                  res.ok
                    ? isBg
                      ? 'Темата е импортирана!'
                      : 'Theme imported!'
                    : res.error || 'Invalid theme code'
                );
                window.setTimeout(() => setThemeCodeNotice(null), 2600);
              }}
              className="h-9 px-4 rounded-full liquid-control-pill text-xs font-bold flex items-center justify-center gap-1.5 cursor-pointer shrink-0"
            >
              <Download className="w-3.5 h-3.5 text-cyan-400" />
              <span>{isBg ? 'Приложи код' : 'Apply Code'}</span>
            </button>
            {themeCodeNotice && (
              <span className="text-[11px] font-mono font-bold text-cyan-400 px-1">{themeCodeNotice}</span>
            )}
          </div>
        </div>

        <div className="glass-liquid liquid-card-radius w-full overflow-hidden">
          <div className="p-4 sm:px-5 flex items-center justify-between gap-3 flex-wrap">
            <button
              type="button"
              onClick={toggleCustomizationOpen}
              className="flex items-center gap-3 min-w-0 flex-1 text-left"
            >
              <div className="w-10 h-10 squircle-badge squircle-violet flex items-center justify-center shrink-0">
                <Sparkles className="w-5 h-5 icon-sparkle-live" />
              </div>
              <div className="min-w-0 flex-1">
                <span className="font-display text-sm font-extrabold ink-primary tracking-tight">
                  {isBg ? 'Всички Опции за Персонализация' : 'Full Customization Controls'}
                </span>
                <p className="text-fluid-meta ink-muted truncate mt-0.5">
                  {isBg
                    ? 'Атмосфери, полярност, 10 акцента + потребителски цвят, оптично стъкло, 8 фона и жестове'
                    : 'Atmospheres, polarity, 10 accents + custom picker, optical finish, 8 animated backdrops & gestures'}
                </p>
              </div>
            </button>

            <button
              type="button"
              onClick={toggleCustomizationOpen}
              className="motion-btn-sm h-8.5 px-3.5 rounded-full liquid-hero-btn text-[11px] font-mono font-bold flex items-center gap-1.5 cursor-pointer"
            >
              {isCustomizationOpen ? <EyeOff className="w-3.5 h-3.5" /> : <Eye className="w-3.5 h-3.5" />}
              <span>{isCustomizationOpen ? (isBg ? 'Скрий' : 'Hide') : (isBg ? 'Отвори' : 'Open')}</span>
              <ChevronDown
                className={`w-3.5 h-3.5 transition-transform duration-200 ${
                  isCustomizationOpen ? 'rotate-180' : ''
                }`}
              />
            </button>
          </div>

          {isCustomizationOpen && (
            <div className="motion-fade-in border-t border-white/[0.08] divide-y divide-white/[0.08] overflow-hidden">
              {/* 1. Curated 1-Tap Atmosphere Themes */}
              <div className="p-4 sm:px-5 space-y-3">
                <div className="flex items-center justify-between">
                  <span className="text-xs font-display font-bold ink-primary flex items-center gap-2">
                    <Sparkles className="w-4 h-4 text-cyan-400" />
                    <span>{isBg ? '1. Готови Атмосфери (1-Клик)' : '1. Signature Atmosphere Themes'}</span>
                  </span>
                </div>
                <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-2.5">
                  {ATMOSPHERE_THEMES.map((atmo) => {
                    const active = activeAtmosphereId === atmo.id;
                    return (
                      <button
                        key={atmo.id}
                        type="button"
                        onClick={() => applyAtmosphereTheme(atmo.id)}
                        className={`motion-btn-sm p-3 rounded-2xl border text-left transition flex items-start gap-2.5 cursor-pointer ${
                          active
                            ? 'glass-liquid-elevated iridescent-active-rim'
                            : 'glass-liquid-subtle hover:border-cyan-400/40'
                        }`}
                      >
                        <span
                          className={`w-8 h-8 rounded-xl bg-gradient-to-br ${atmo.previewGradient} border border-white/60 shadow-md shrink-0`}
                        />
                        <div className="min-w-0 flex-1">
                          <div className="text-xs font-display font-bold ink-primary truncate">
                            {isBg ? atmo.nameBg : atmo.name}
                          </div>
                          <div className="text-[10px] ink-muted line-clamp-2 mt-0.5 leading-snug">
                            {isBg ? atmo.taglineBg : atmo.tagline}
                          </div>
                        </div>
                      </button>
                    );
                  })}
                </div>
              </div>

              {/* 2. 3-Way Polarity: Vibrant Dark, Obsidian OLED, Bright Daylight */}
              <div className="p-4 sm:px-5 space-y-3">
                <span className="text-xs font-display font-bold ink-primary flex items-center gap-2">
                  <Contrast className="w-4 h-4 text-violet-400" />
                  <span>{isBg ? '2. Тема и Осветеност (Dark / OLED / Daylight)' : '2. Surface Polarity (Dark / Obsidian OLED / Daylight)'}</span>
                </span>
                <div className="grid grid-cols-1 sm:grid-cols-3 gap-2.5">
                  {(
                    [
                      {
                        id: 'dark' as ThemeMode,
                        label: isBg ? 'Ярък Тъмен Неон' : 'Vibrant Dark Glass',
                        desc: isBg ? 'Дълбок индиго с неонова призма' : 'Twilight indigo with luminous neon glow',
                        icon: Moon,
                        previewClass: 'from-[#0f102e] via-[#1f1247] to-[#2e1042] text-violet-300 border-violet-400/40',
                      },
                      {
                        id: 'amoled' as ThemeMode,
                        label: 'Obsidian OLED',
                        desc: isBg ? 'Истинско #000 черно и хром отблясъци' : 'Pitch-black canvas & sharp chromatic rims',
                        icon: Contrast,
                        previewClass: 'from-[#000000] via-[#0b0e1c] to-[#111827] text-cyan-300 border-white/40',
                      },
                      {
                        id: 'light' as ThemeMode,
                        label: isBg ? 'Светло Течно Стъкло' : 'Bright Daylight Glass',
                        desc: isBg ? 'Слънчева iOS пастелна призма' : 'Sunlit pastel-prism canvas & bright glass',
                        icon: Sun,
                        previewClass: 'from-[#f5f3ff] via-[#e0f2fe] to-[#fce7f3] text-amber-500 border-white/90',
                      },
                    ] as const
                  ).map((mode) => {
                    const active = themeMode === mode.id;
                    const ModeIcon = mode.icon;
                    return (
                      <button
                        key={mode.id}
                        type="button"
                        onClick={() => setThemeMode(mode.id)}
                        className={`motion-btn-sm p-3 rounded-2xl border flex items-center gap-3 text-left transition cursor-pointer ${
                          active
                            ? 'glass-liquid-elevated iridescent-active-rim'
                            : 'glass-liquid-subtle hover:border-cyan-400/40'
                        }`}
                      >
                        <div
                          className={`w-10 h-10 rounded-2xl bg-gradient-to-br ${mode.previewClass} border flex items-center justify-center shrink-0 shadow-md`}
                        >
                          <ModeIcon className="w-5 h-5" />
                        </div>
                        <div className="min-w-0 flex-1">
                          <div className="text-xs font-display font-bold ink-primary flex items-center justify-between gap-2">
                            <span className="truncate">{mode.label}</span>
                            {active && (
                              <span className="w-4.5 h-4.5 rounded-full liquid-hero-btn flex items-center justify-center shrink-0">
                                <Check className="w-3 h-3 stroke-[3]" />
                              </span>
                            )}
                          </div>
                          <p className="text-[10.5px] ink-muted truncate mt-0.5">{mode.desc}</p>
                        </div>
                      </button>
                    );
                  })}
                </div>
              </div>

              {/* 3. 10 Bold Hero Accents + Custom Dual-Color Picker */}
              <div className="p-4 sm:px-5 space-y-3">
                <div className="flex items-center justify-between flex-wrap gap-2">
                  <span className="text-xs font-display font-bold ink-primary flex items-center gap-2">
                    <Palette className="w-3.5 h-3.5 text-cyan-400" />
                    <span>{isBg ? '3. Водещ Цветов Акцент & Персонален Микс' : '3. Bold Accent Palette & Custom Dual-Hue Studio'}</span>
                  </span>
                  <span className="text-[11px] font-mono text-cyan-400 font-bold uppercase">{accentColor}</span>
                </div>

                <div className="grid grid-cols-2 sm:grid-cols-3 lg:grid-cols-5 gap-2.5">
                  {(
                    [
                      { id: 'violet' as AccentColorPreset, label: isBg ? 'Виолетов Неон' : 'Iridescent Violet', desc: 'VisionOS Prism', swatch: 'from-[#7c3aed] via-[#a855f7] to-[#ec4899]' },
                      { id: 'cobalt' as AccentColorPreset, label: isBg ? 'Електрик Синьо' : 'Electric Azure', desc: 'Sapphire Sky', swatch: 'from-[#2563eb] via-[#0ea5e9] to-[#6366f1]' },
                      { id: 'cyan' as AccentColorPreset, label: isBg ? 'Аква Циан' : 'Aqua Cyan', desc: 'Ocean Indigo', swatch: 'from-[#06b6d4] via-[#22d3ee] to-[#6366f1]' },
                      { id: 'emerald' as AccentColorPreset, label: isBg ? 'Био Мента' : 'Bio Mint', desc: 'Emerald Matrix', swatch: 'from-[#059669] via-[#10b981] to-[#2dd4bf]' },
                      { id: 'rose' as AccentColorPreset, label: isBg ? 'Коралова Роза' : 'Coral Rose', desc: 'Poppy Sunset', swatch: 'from-[#e11d48] via-[#f43f5e] to-[#fb923c]' },
                      { id: 'amber' as AccentColorPreset, label: isBg ? 'Соларен Кехлибар' : 'Solar Amber', desc: 'Gold Flame', swatch: 'from-[#d97706] via-[#f59e0b] to-[#f97316]' },
                      { id: 'acid' as AccentColorPreset, label: isBg ? 'Киселинен Лайм' : 'Acid Hyperlime', desc: 'Lime & UV', swatch: 'from-[#84cc16] via-[#a3ff12] to-[#a855f7]' },
                      { id: 'crimson' as AccentColorPreset, label: isBg ? 'Пурпурна Магма' : 'Crimson Plasma', desc: 'Magma Red', swatch: 'from-[#e11d48] via-[#ff2e63] to-[#ff7a00]' },
                      { id: 'chrome' as AccentColorPreset, label: isBg ? 'Течен Хром' : 'Liquid Chrome', desc: 'Silver Ice', swatch: 'from-[#94a3b8] via-[#e2e8f0] to-[#38bdf8]' },
                      { id: 'ultraviolet' as AccentColorPreset, label: isBg ? 'Синтуейв UV' : 'Synthwave UV', desc: 'Fuchsia & Laser', swatch: 'from-[#ff2e93] via-[#a855f7] to-[#00f0ff]' },
                    ] as const
                  ).map((item) => {
                    const isSelected = accentColor === item.id;
                    return (
                      <button
                        key={item.id}
                        type="button"
                        onClick={() => setAccentColor(item.id)}
                        className={`motion-btn-sm p-2.5 rounded-2xl border flex items-center gap-2.5 text-left transition cursor-pointer ${
                          isSelected
                            ? 'glass-liquid-elevated iridescent-active-rim'
                            : 'glass-liquid-subtle hover:border-cyan-400/40'
                        }`}
                      >
                        <span
                          className={`w-7 h-7 rounded-full bg-gradient-to-br ${item.swatch} flex items-center justify-center shadow-md border border-white/60 shrink-0 preserve-white`}
                        >
                          {isSelected && <Check className="w-3.5 h-3.5 text-white stroke-[3]" />}
                        </span>
                        <div className="min-w-0 flex-1">
                          <div className="text-xs truncate ink-primary font-bold">{item.label}</div>
                          <div className="text-[10px] ink-muted truncate">{item.desc}</div>
                        </div>
                      </button>
                    );
                  })}
                </div>

                {/* Custom Dual-Hue Studio */}
                <div className="p-3 rounded-2xl glass-liquid-subtle flex flex-wrap items-center justify-between gap-3">
                  <div className="flex items-center gap-2.5 min-w-0">
                    <button
                      type="button"
                      onClick={() => setCustomAccentColors(customPrimaryHex, customSecondaryHex)}
                      className={`h-8 px-3 rounded-full text-xs font-bold cursor-pointer ${
                        accentColor === 'custom' ? 'liquid-hero-btn preserve-white' : 'liquid-control-pill ink-primary'
                      }`}
                    >
                      {isBg ? 'Персонален Дуо-Цвят' : 'Custom Dual-Hue'}
                    </button>
                    <span className="text-[11px] font-mono ink-muted truncate">
                      {customPrimaryHex} → {customSecondaryHex}
                    </span>
                  </div>
                  <div className="flex items-center gap-3">
                    <label className="flex items-center gap-1.5 text-[11px] font-semibold ink-secondary cursor-pointer">
                      <span>{isBg ? 'Основен' : 'Primary'}</span>
                      <input
                        type="color"
                        value={customPrimaryHex}
                        onChange={(e) => setCustomAccentColors(e.target.value, customSecondaryHex)}
                        className="w-7 h-7 rounded-full border border-white/50 bg-transparent cursor-pointer"
                      />
                    </label>
                    <label className="flex items-center gap-1.5 text-[11px] font-semibold ink-secondary cursor-pointer">
                      <span>{isBg ? 'Вторичен' : 'Secondary'}</span>
                      <input
                        type="color"
                        value={customSecondaryHex}
                        onChange={(e) => setCustomAccentColors(customPrimaryHex, e.target.value)}
                        className="w-7 h-7 rounded-full border border-white/50 bg-transparent cursor-pointer"
                      />
                    </label>
                  </div>
                </div>
              </div>

              {/* 4. Optical Glass Finish, Rim Specular Style & Blur Scale */}
              <div className="p-4 sm:px-5 grid grid-cols-1 lg:grid-cols-2 gap-4">
                <div className="space-y-2.5">
                  <span className="text-xs font-display font-bold ink-primary flex items-center gap-2">
                    <Layers className="w-3.5 h-3.5 text-cyan-400" />
                    <span>{isBg ? '4. Оптичен Материал на Стъклото' : '4. Optical Glass Finish'}</span>
                  </span>
                  <div className="grid grid-cols-2 sm:grid-cols-4 gap-2">
                    {(
                      [
                        { id: 'clear' as GlassIntensityPreset, label: isBg ? 'Кристал' : 'Crystal', desc: isBg ? 'Висока призма' : 'Clear prism' },
                        { id: 'balanced' as GlassIntensityPreset, label: isBg ? 'Течно' : 'Liquid', desc: isBg ? 'iOS 26 стъкло' : 'Signature glass' },
                        { id: 'mercury' as GlassIntensityPreset, label: isBg ? 'Живачен Хром' : 'Mercury', desc: isBg ? 'Течен хром' : 'Wet chrome' },
                        { id: 'frosted' as GlassIntensityPreset, label: isBg ? 'Мат' : 'Frosted', desc: isBg ? 'Плътен контраст' : 'Matte depth' },
                      ] as const
                    ).map((g) => {
                      const active = glassIntensity === g.id;
                      return (
                        <button
                          key={g.id}
                          type="button"
                          onClick={() => setGlassIntensity(g.id)}
                          className={`motion-btn-sm p-2.5 rounded-2xl border text-left transition cursor-pointer ${
                            active ? 'liquid-hero-btn preserve-white' : 'glass-liquid-subtle ink-primary'
                          }`}
                        >
                          <div className="text-xs font-bold flex items-center justify-between gap-1">
                            <span className="truncate">{g.label}</span>
                            {active && <Check className="w-3 h-3 shrink-0" />}
                          </div>
                          <div className={`text-[10px] mt-1 ${active ? 'opacity-90' : 'ink-muted'}`}>{g.desc}</div>
                        </button>
                      );
                    })}
                  </div>

                  {/* Blur Intensity Slider */}
                  <div className="pt-1 space-y-1">
                    <div className="flex justify-between text-[11px] font-mono ink-secondary">
                      <span>{isBg ? 'Дълбочина на размазване (Blur)' : 'Optical Blur Scale'}</span>
                      <span className="font-bold text-cyan-400">{Math.round(glassBlurScale * 100)}%</span>
                    </div>
                    <input
                      type="range"
                      min="0.5"
                      max="1.4"
                      step="0.05"
                      value={glassBlurScale}
                      onChange={(e) => setGlassBlurScale(parseFloat(e.target.value))}
                      className="w-full accent-[var(--theme-accent)] cursor-pointer"
                    />
                  </div>
                </div>

                <div className="space-y-2.5">
                  <span className="text-xs font-display font-bold ink-primary flex items-center gap-2">
                    <Sparkles className="w-3.5 h-3.5 text-cyan-400" />
                    <span>{isBg ? '5. Стил на Оптичния Ръб (Specular Rim)' : '5. Optical Rim Glow Style'}</span>
                  </span>
                  <div className="grid grid-cols-2 sm:grid-cols-4 gap-2">
                    {(
                      [
                        { id: 'chromatic' as RimStylePreset, label: isBg ? 'Хроматичен' : 'Chromatic', desc: isBg ? 'Призма и дъга' : 'Prism Fresnel' },
                        { id: 'accent' as RimStylePreset, label: isBg ? 'Неонов' : 'Neon Rim', desc: isBg ? 'Ярък контур' : 'Accent glow' },
                        { id: 'frosted' as RimStylePreset, label: isBg ? 'Леден' : 'Frosted Edge', desc: isBg ? 'Бял кристал' : 'Crisp white' },
                        { id: 'minimal' as RimStylePreset, label: isBg ? 'Минимал' : 'Hairline', desc: isBg ? 'Тънък ръб' : 'Subtle seam' },
                      ] as const
                    ).map((r) => {
                      const active = rimStyle === r.id;
                      return (
                        <button
                          key={r.id}
                          type="button"
                          onClick={() => setRimStyle(r.id)}
                          className={`motion-btn-sm p-2.5 rounded-2xl border text-left transition cursor-pointer ${
                            active ? 'liquid-hero-btn preserve-white' : 'glass-liquid-subtle ink-primary'
                          }`}
                        >
                          <div className="text-xs font-bold flex items-center justify-between gap-1">
                            <span className="truncate">{r.label}</span>
                            {active && <Check className="w-3 h-3 shrink-0" />}
                          </div>
                          <div className={`text-[10px] mt-1 ${active ? 'opacity-90' : 'ink-muted'}`}>{r.desc}</div>
                        </button>
                      );
                    })}
                  </div>
                </div>
              </div>

              {/* 6. 8 Live Animated Backdrops + Speed & Intensity */}
              <div className="p-4 sm:px-5 space-y-3">
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <span className="text-xs font-display font-bold ink-primary flex items-center gap-2">
                    <Sparkles className="w-3.5 h-3.5 text-cyan-400" />
                    <span>{isBg ? '6. Живи Фонови Анимации (8 Двигателя)' : '6. Live Animated Backdrops (8 GPU Engines)'}</span>
                  </span>

                  <div className="flex flex-wrap items-center gap-2">
                    <div className="flex items-center gap-1 p-0.5 rounded-full glass-liquid-subtle">
                      {(
                        [
                          { id: 'calm' as BackdropSpeedPreset, label: isBg ? 'Бавен' : 'Calm' },
                          { id: 'live' as BackdropSpeedPreset, label: isBg ? 'Жив' : 'Live' },
                          { id: 'energetic' as BackdropSpeedPreset, label: isBg ? 'Бърз' : 'Energetic' },
                        ] as const
                      ).map((sp) => (
                        <button
                          key={sp.id}
                          type="button"
                          onClick={() => setBackdropSpeed(sp.id)}
                          className={`px-2.5 py-1 rounded-full text-[10px] font-bold cursor-pointer ${
                            backdropSpeed === sp.id ? 'liquid-hero-btn preserve-white' : 'ink-secondary'
                          }`}
                        >
                          {sp.label}
                        </button>
                      ))}
                    </div>

                    <div className="flex items-center gap-1 p-0.5 rounded-full glass-liquid-subtle">
                      {(
                        [
                          { id: 'subtle' as BackdropIntensityPreset, label: isBg ? 'Мек' : 'Subtle' },
                          { id: 'vivid' as BackdropIntensityPreset, label: isBg ? 'Наситен' : 'Vivid' },
                          { id: 'bold' as BackdropIntensityPreset, label: isBg ? 'Мощен' : 'Bold' },
                        ] as const
                      ).map((inten) => (
                        <button
                          key={inten.id}
                          type="button"
                          onClick={() => setBackdropIntensity(inten.id)}
                          className={`px-2.5 py-1 rounded-full text-[10px] font-bold cursor-pointer ${
                            backdropIntensity === inten.id ? 'liquid-hero-btn preserve-white' : 'ink-secondary'
                          }`}
                        >
                          {inten.label}
                        </button>
                      ))}
                    </div>
                  </div>
                </div>

                <div className="grid grid-cols-2 sm:grid-cols-4 gap-2">
                  {(
                    [
                      { id: 'caustics' as AmbientModePreset, label: isBg ? 'Течна Каустика' : 'Liquid Caustics', desc: isBg ? 'Оптични водни отблясъци' : 'Refracted optical light pools' },
                      { id: 'aurora' as AmbientModePreset, label: isBg ? 'Аврора' : 'Aurora Ribbons', desc: isBg ? 'Полярни светлинни вълни' : 'Sweeping twilight ribbons' },
                      { id: 'fluid' as AmbientModePreset, label: isBg ? 'Орбитална Плазма' : 'Orbital Plasma', desc: isBg ? 'Въртяща се течна призма' : 'Vortex orbital fluid mesh' },
                      { id: 'cyber' as AmbientModePreset, label: isBg ? 'Неон Хоризонт' : 'Neon Horizon', desc: isBg ? '3D кибер мрежа и лъч' : '3D horizon grid & scan beam' },
                      { id: 'starfield' as AmbientModePreset, label: isBg ? 'Мъглявина & Звезди' : 'Nebula Starfield', desc: isBg ? '3-слоен звезден паралакс' : 'Parallax cosmic star drift' },
                      { id: 'bokeh' as AmbientModePreset, label: isBg ? 'Призматично Боке' : 'Prismatic Bokeh', desc: isBg ? 'Меки светещи орби' : 'Luminous floating glass orbs' },
                      { id: 'waves' as AmbientModePreset, label: isBg ? 'Копринени Вълни' : 'Kinetic Waves', desc: isBg ? 'Плавни светлинни ленти' : 'Sweeping translucent silk' },
                      { id: 'minimal' as AmbientModePreset, label: isBg ? 'Статичен (0% GPU)' : 'Clean Static', desc: isBg ? 'Максимална батерия' : '0% idle GPU overhead' },
                    ] as const
                  ).map((m) => {
                    const active = ambientMode === m.id;
                    return (
                      <button
                        key={m.id}
                        type="button"
                        onClick={() => setAmbientMode(m.id)}
                        className={`motion-btn-sm p-2.5 rounded-2xl border text-left transition flex flex-col justify-between cursor-pointer ${
                          active ? 'liquid-hero-btn preserve-white' : 'glass-liquid-subtle ink-primary'
                        }`}
                      >
                        <div className="text-xs font-bold flex items-center justify-between gap-1">
                          <span className="truncate">{m.label}</span>
                          {active && <Check className="w-3 h-3 shrink-0" />}
                        </div>
                        <div className={`text-[10px] leading-snug mt-1 ${active ? 'opacity-90' : 'ink-muted'}`}>
                          {m.desc}
                        </div>
                      </button>
                    );
                  })}
                </div>
              </div>

              {/* 7. Geometry, Density, Ergonomics & Gestures */}
              <div className="p-4 sm:px-5 grid grid-cols-1 lg:grid-cols-2 gap-4">
                <div className="space-y-3">
                  <span className="text-xs font-display font-bold ink-primary flex items-center gap-2">
                    <Gauge className="w-3.5 h-3.5 text-cyan-400" />
                    <span>{isBg ? '7. Геометрия, Плътност & Удобство' : '7. Geometry, Card Density & Handedness'}</span>
                  </span>

                  <div className="grid grid-cols-3 gap-2">
                    {(
                      [
                        { id: 'pill' as CornerStylePreset, label: isBg ? 'Капсула (Pill)' : 'Pill Soft' },
                        { id: 'squircle' as CornerStylePreset, label: 'Apple Squircle' },
                        { id: 'sharp' as CornerStylePreset, label: isBg ? 'Остър Кибер' : 'Sharp Cyber' },
                      ] as const
                    ).map((c) => (
                      <button
                        key={c.id}
                        type="button"
                        onClick={() => setCornerStyle(c.id)}
                        className={`h-9 px-2.5 rounded-2xl border text-xs font-bold cursor-pointer ${
                          cornerStyle === c.id ? 'liquid-hero-btn preserve-white' : 'glass-liquid-subtle ink-primary'
                        }`}
                      >
                        {c.label}
                      </button>
                    ))}
                  </div>

                  <div className="grid grid-cols-3 gap-2">
                    {(
                      [
                        { id: 'spacious' as CardDensityPreset, label: isBg ? 'Просторен' : 'Spacious' },
                        { id: 'balanced' as CardDensityPreset, label: isBg ? 'Баланс' : 'Balanced' },
                        { id: 'compact' as CardDensityPreset, label: isBg ? 'Компактен' : 'Compact' },
                      ] as const
                    ).map((d) => (
                      <button
                        key={d.id}
                        type="button"
                        onClick={() => setCardDensity(d.id)}
                        className={`h-9 px-2.5 rounded-2xl border text-xs font-bold cursor-pointer ${
                          cardDensity === d.id ? 'liquid-hero-btn preserve-white' : 'glass-liquid-subtle ink-primary'
                        }`}
                      >
                        {d.label}
                      </button>
                    ))}
                  </div>

                  <div className="grid grid-cols-2 gap-2">
                    {(
                      [
                        { id: 'right' as HandednessPreset, label: isBg ? 'Дясна ръка (Thumb Right)' : 'Right-Handed Dock' },
                        { id: 'left' as HandednessPreset, label: isBg ? 'Лява ръка (Thumb Left)' : 'Left-Handed Dock' },
                      ] as const
                    ).map((h) => (
                      <button
                        key={h.id}
                        type="button"
                        onClick={() => setHandedness(h.id)}
                        className={`h-9 px-2.5 rounded-2xl border text-xs font-bold cursor-pointer ${
                          handedness === h.id ? 'liquid-hero-btn preserve-white' : 'glass-liquid-subtle ink-primary'
                        }`}
                      >
                        {h.label}
                      </button>
                    ))}
                  </div>
                </div>

                <div className="space-y-3">
                  <span className="text-xs font-display font-bold ink-primary flex items-center gap-2">
                    <Hand className="w-3.5 h-3.5 text-cyan-400" />
                    <span>{isBg ? '8. Жестове & Бързо Управление (QOL)' : '8. Gestures & Power-User QOL'}</span>
                  </span>

                  <div className="glass-liquid-subtle rounded-2xl divide-y divide-white/[0.08]">
                    <div className="px-3.5 py-2.5 flex items-center justify-between gap-2">
                      <div>
                        <div className="text-xs font-bold ink-primary">
                          {isBg ? 'Плъзгане между табове (Swipe)' : 'Horizontal Tab-Swipe Navigation'}
                        </div>
                        <div className="text-[10.5px] ink-muted">
                          {isBg ? 'Смяна на табове с хоризонтален жест или плъзгане по дока' : 'Swipe across views or drag-scrub the bottom pill dock'}
                        </div>
                      </div>
                      <CyberToggle checked={enableSwipeNav} onChange={setEnableSwipeNav} label="Toggle tab swipe" />
                    </div>

                    <div className="px-3.5 py-2.5 flex items-center justify-between gap-2">
                      <div>
                        <div className="text-xs font-bold ink-primary">
                          {isBg ? 'Плъзгане на PC карти' : 'Host Card Swipe Actions'}
                        </div>
                        <div className="text-[10.5px] ink-muted">
                          {isBg ? 'Надясно: Екран/Събуди · Наляво: Закачи/Терминал' : 'Swipe right for Stream/Wake · left for Pin/Terminal'}
                        </div>
                      </div>
                      <CyberToggle checked={enableCardGestures} onChange={setEnableCardGestures} label="Toggle card swipe gestures" />
                    </div>

                    <div className="px-3.5 py-2.5 flex items-center justify-between gap-2">
                      <div>
                        <div className="text-xs font-bold ink-primary">
                          {isBg ? 'Намалено движение' : 'Reduced Motion'}
                        </div>
                        <div className="text-[10.5px] ink-muted">
                          {isBg ? 'Спира фоновите анимации за пестене на батерия' : 'Pauses background animations for battery/accessibility'}
                        </div>
                      </div>
                      <CyberToggle checked={reducedMotionOverride} onChange={setReducedMotionOverride} label="Toggle reduced motion" />
                    </div>
                  </div>

                  <div className="flex items-center justify-between gap-2 p-2.5 rounded-2xl glass-liquid-subtle">
                    <span className="text-xs font-bold ink-primary px-1">
                      {isBg ? 'Двоен клик/тап върху PC карта' : 'Double-Tap Card Action'}
                    </span>
                    <select
                      value={cardDoubleTapAction}
                      onChange={(e) => setCardDoubleTapAction(e.target.value as CardDoubleTapAction)}
                      className="h-8 px-3 rounded-full liquid-control-pill text-xs font-bold ink-primary outline-none cursor-pointer"
                    >
                      <option value="stream_or_wake">{isBg ? 'Екран / Събуди' : 'Stream / Wake'}</option>
                      <option value="expand">{isBg ? 'Разгъни детайли' : 'Expand Drawer'}</option>
                      <option value="terminal">{isBg ? 'Отвори Терминал' : 'Open Terminal'}</option>
                      <option value="ai">{isBg ? 'Попитай AI' : 'Ask AI'}</option>
                    </select>
                  </div>
                </div>
              </div>

              {/* 9. Typography / Font Family Selector */}
              <div className="p-4 sm:px-5 space-y-2.5">
                <span className="text-xs font-display font-bold ink-primary flex items-center gap-2">
                  <Type className="w-3.5 h-3.5 text-cyan-400" />
                  <span>
                    {isBg
                      ? '9. Типография и Шрифт (Latin + Кирилица)'
                      : '9. Interface Typography (Latin + Cyrillic)'}
                  </span>
                </span>

                <div className="grid grid-cols-2 sm:grid-cols-4 gap-2">
                  {(
                    [
                      {
                        id: 'geometric' as FontFamilyPreset,
                        name: 'Apple Geometric',
                        desc: isBg ? 'Модерен заоблен sans' : 'Sleek Onest geometric',
                        sampleStyle: { fontFamily: '"Onest", sans-serif' },
                      },
                      {
                        id: 'jakarta' as FontFamilyPreset,
                        name: 'Jakarta Display',
                        desc: isBg ? 'Изразителен дисплеен' : 'Bold display contrast',
                        sampleStyle: { fontFamily: '"Plus Jakarta Sans", sans-serif' },
                      },
                      {
                        id: 'system' as FontFamilyPreset,
                        name: 'Native OS UI',
                        desc: isBg ? 'Системен шрифт' : 'SF Pro / System UI',
                        sampleStyle: {
                          fontFamily: '-apple-system, BlinkMacSystemFont, system-ui, sans-serif',
                        },
                      },
                      {
                        id: 'mono' as FontFamilyPreset,
                        name: 'JetBrains Mono',
                        desc: isBg ? 'Пълен моноспейс' : 'Full terminal monospace',
                        sampleStyle: { fontFamily: '"JetBrains Mono", monospace' },
                      },
                    ] as const
                  ).map((f) => {
                    const isSelected = fontFamily === f.id;
                    return (
                      <button
                        key={f.id}
                        type="button"
                        onClick={() => setFontFamily(f.id)}
                        style={f.sampleStyle}
                        className={`motion-btn-sm px-3 py-2.5 rounded-2xl border text-left transition flex items-center justify-between gap-2 cursor-pointer ${
                          isSelected
                            ? 'liquid-hero-btn preserve-white'
                            : 'glass-liquid-subtle ink-primary'
                        }`}
                      >
                        <div className="min-w-0">
                          <div className="text-xs font-bold truncate">{f.name}</div>
                          <div className={`text-[10px] truncate mt-0.5 ${isSelected ? 'opacity-90' : 'ink-muted'}`}>
                            {f.desc}
                          </div>
                        </div>
                        <span className="text-sm font-extrabold shrink-0">Aa</span>
                      </button>
                    );
                  })}
                </div>
              </div>
            </div>
          )}
        </div>
      </div>
      )}

      {/* =====================================================================
          TAB: OVERVIEW — APPEARANCE BANNER, QUICK-LAUNCH & CONNECTION/LANGUAGE
         ===================================================================== */}
      {activeSettingsTab === 'overview' && (
        <div className="space-y-5">
          {/* Elevated Compact Liquid Glass Studio Strip */}
          <div className="glass-liquid rounded-[26px] p-4 flex items-center justify-between gap-3 flex-wrap">
            <div className="flex items-center gap-3 min-w-0">
              <div className="w-10 h-10 squircle-badge squircle-violet flex items-center justify-center shrink-0">
                <Sparkles className="w-5 h-5 icon-sparkle-live" />
              </div>
              <div className="min-w-0">
                <div className="flex items-center gap-2 flex-wrap">
                  <span className="font-display text-sm font-extrabold ink-primary tracking-tight">
                    {isBg ? 'Apple Liquid Glass Студио' : 'Apple Liquid Glass Studio'}
                  </span>
                  <span className="px-2.5 py-0.5 rounded-full bg-cyan-500/14 border border-cyan-400/35 text-[10px] font-mono font-bold text-cyan-400 uppercase">
                    {themeMode === 'amoled'
                      ? 'Obsidian OLED'
                      : themeMode === 'light'
                      ? isBg
                        ? 'Светъл Daylight'
                        : 'Bright Daylight'
                      : isBg
                      ? 'Тъмен Prism'
                      : 'Vibrant Dark'}
                  </span>
                </div>
                <p className="text-xs ink-muted truncate mt-0.5">
                  {isBg
                    ? '8 атмосфери, OLED, 10+1 акцента, 4 стъкла, 8 живи фона и жестове'
                    : '8 atmospheres, Obsidian OLED, 10+1 accents, 4 glass finishes, 8 backdrops & gestures'}
                </p>
              </div>
            </div>
            <button
              type="button"
              onClick={() => setActiveSettingsTab('appearance')}
              className="motion-btn-sm h-9 px-4 rounded-full liquid-hero-btn text-xs font-bold flex items-center gap-1.5 cursor-pointer shrink-0 ml-auto"
            >
              <Palette className="w-3.5 h-3.5" />
              <span>{isBg ? 'Отвори Студио' : 'Open Studio'}</span>
              <ChevronRight className="w-3.5 h-3.5" />
            </button>
          </div>

          {/* Quick-Launch Control Centers */}
          <div className="space-y-2.5">
            <span className="text-[11px] font-display text-cyan-400 uppercase tracking-wider px-1 font-bold">
              {isBg ? 'Контролни центрове за бърз достъп' : 'Quick-Launch Control Centers'}
            </span>

            <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-3">
              {/* 1. Pair Phone & PC */}
              <button
                type="button"
                onClick={() => useUIStore.getState().openModal('quickSetup')}
                className="motion-btn-sm glass-liquid p-3.5 rounded-[24px] text-left flex items-start gap-3 cursor-pointer"
              >
                <div className="w-10 h-10 squircle-badge squircle-emerald flex items-center justify-center shrink-0">
                  <QrCode className="w-5 h-5 icon-bubbly" />
                </div>
                <div className="min-w-0 flex-1">
                  <div className="font-display text-xs sm:text-sm font-bold ink-primary truncate">
                    {isBg ? 'Сдвои Телефон & PC' : 'Pair Phone & PC'}
                  </div>
                  <div className="text-[11px] ink-muted line-clamp-2 leading-snug mt-0.5">
                    {isBg ? '1-клик QR код и 6-цифрен PIN' : '1-Tap QR & 6-Digit PIN Setup'}
                  </div>
                </div>
              </button>

              {/* 2. PC Daemon Control Center */}
              <button
                type="button"
                onClick={() => useUIStore.getState().openModal('pcDaemonGui')}
                className="motion-btn-sm glass-liquid p-3.5 rounded-[24px] text-left flex items-start gap-3 cursor-pointer"
              >
                <div className="w-10 h-10 squircle-badge squircle-hero flex items-center justify-center shrink-0">
                  <Monitor className="w-5 h-5 icon-bubbly" />
                </div>
                <div className="min-w-0 flex-1">
                  <div className="font-display text-xs sm:text-sm font-bold ink-primary truncate">
                    {isBg ? 'PC Демон Център' : 'PC Daemon Center'}
                  </div>
                  <div className="text-[11px] text-emerald-700 dark:text-emerald-300 font-mono font-semibold mt-0.5 flex items-center gap-1">
                    <ShieldCheck className="w-3 h-3 shrink-0" />
                    <span className="line-clamp-1">{isBg ? 'Защита и Сесии' : 'Safeguards & Peers'}</span>
                  </div>
                </div>
              </button>

              {/* 3. System & AI Update Center */}
              <button
                type="button"
                onClick={() => {
                  if (onOpenUpdateCenter) onOpenUpdateCenter();
                }}
                className="motion-btn-sm glass-liquid p-3.5 rounded-[24px] text-left flex items-start gap-3 cursor-pointer"
              >
                <div className="w-10 h-10 squircle-badge squircle-sky flex items-center justify-center shrink-0">
                  <RefreshCw className="w-5 h-5 icon-spin-bubbly" />
                </div>
                <div className="min-w-0 flex-1">
                  <div className="font-display text-xs sm:text-sm font-bold ink-primary truncate">
                    {isBg ? 'Системен & AI Център' : 'System & AI Center'}
                  </div>
                  <div className="text-[11px] text-cyan-700 dark:text-cyan-400 font-mono font-semibold line-clamp-1 mt-0.5">
                    Beta {APP_VERSION_TAG} • AI-NET/3.0
                  </div>
                </div>
              </button>

              {/* 4. WoL & Energy Hub Shortcut */}
              <button
                type="button"
                onClick={() => setActiveSettingsTab('wol')}
                className="motion-btn-sm glass-liquid p-3.5 rounded-[24px] text-left flex items-start gap-3 cursor-pointer"
              >
                <div className="w-10 h-10 squircle-badge squircle-amber flex items-center justify-center shrink-0">
                  <Zap className="w-5 h-5" />
                </div>
                <div className="min-w-0 flex-1">
                  <div className="font-display text-xs sm:text-sm font-bold ink-primary truncate">
                    {isBg ? 'WoL & Енергия' : 'WoL & Energy'}
                  </div>
                  <div className="text-[11px] ink-muted line-clamp-2 leading-snug mt-0.5">
                    {isBg ? 'Magic пакети, графици и CO₂' : 'Magic Packet Log & CO₂ savings'}
                  </div>
                </div>
              </button>

              {/* 5. Security & Command Audit Log Shortcut */}
              <button
                type="button"
                onClick={() => setActiveSettingsTab('audit')}
                className="motion-btn-sm glass-liquid p-3.5 rounded-[24px] text-left flex items-start gap-3 cursor-pointer"
              >
                <div className="w-10 h-10 squircle-badge squircle-violet flex items-center justify-center shrink-0">
                  <Terminal className="w-5 h-5" />
                </div>
                <div className="min-w-0 flex-1">
                  <div className="font-display text-xs sm:text-sm font-bold ink-primary truncate">
                    {isBg ? 'Одитен дневник' : 'Security Audit Log'}
                  </div>
                  <div className="text-[11px] ink-muted line-clamp-2 leading-snug mt-0.5">
                    {isBg ? 'Команди, HITL и Демон логове' : 'Commands, HITL & Daemon trail'}
                  </div>
                </div>
              </button>

              {/* 6. Interactive App Guide */}
              <button
                type="button"
                onClick={() => useUIStore.getState().openModal('onboarding')}
                className="motion-btn-sm glass-liquid p-3.5 rounded-[24px] text-left flex items-start gap-3 cursor-pointer"
              >
                <div className="w-10 h-10 squircle-badge squircle-rose flex items-center justify-center shrink-0">
                  <Sparkles className="w-5 h-5 icon-sparkle-live" />
                </div>
                <div className="min-w-0 flex-1">
                  <div className="font-display text-xs sm:text-sm font-bold ink-primary truncate">
                    {isBg ? 'Интерактивно ръководство' : 'Interactive Guide'}
                  </div>
                  <div className="text-[11px] ink-muted line-clamp-2 leading-snug mt-0.5">
                    {isBg ? 'Обиколка на функциите и помощ' : 'Guided walkthrough & tips'}
                  </div>
                </div>
              </button>
            </div>
          </div>

          {/* Connection, Discovery & Language Card */}
          <div className="space-y-2.5">
            <span className="text-[11px] font-display text-cyan-400 uppercase tracking-wider px-1 font-bold">
              {isBg ? 'Връзка, мрежово откриване и език' : 'Connection, Network & Language'}
            </span>

            <div className="glass-liquid w-full rounded-[26px] divide-y divide-white/[0.08] overflow-hidden">
              {/* WebSocket Endpoint Config */}
              <button
                type="button"
                onClick={onOpenWsConfig}
                className="w-full p-4 flex items-center justify-between gap-3 text-left hover:bg-white/[0.04] transition cursor-pointer"
              >
                <div className="flex items-center gap-3 min-w-0 flex-1">
                  <div className="w-9 h-9 squircle-badge squircle-emerald flex items-center justify-center shrink-0">
                    <ArrowUpCircle className="w-4 h-4" />
                  </div>
                  <div className="flex flex-col min-w-0 flex-1">
                    <span className="font-display text-xs sm:text-sm font-bold ink-primary tracking-tight truncate">
                      {t('settings_ws_config')}
                    </span>
                    <span className="text-fluid-meta ink-muted truncate">
                      {t('settings_ws_config_desc')}
                    </span>
                  </div>
                </div>
                <ChevronRight className="w-4 h-4 ink-muted shrink-0" />
              </button>

              {/* Auto Discovery (mDNS) */}
              <div className="p-4 flex items-center justify-between gap-3">
                <div className="flex items-center gap-3 min-w-0 flex-1">
                  <div className="w-9 h-9 squircle-badge squircle-sky flex items-center justify-center shrink-0">
                    <Radio className="w-4 h-4" />
                  </div>
                  <div className="flex flex-col min-w-0 flex-1">
                    <span className="font-display text-xs sm:text-sm font-bold ink-primary tracking-tight truncate">
                      {t('settings_autodiscovery')}
                    </span>
                    <span className="text-fluid-meta ink-muted truncate">
                      {t('settings_autodiscovery_desc')}
                    </span>
                  </div>
                </div>

                <button
                  type="button"
                  onClick={() => void persistSettingPatch({ isAutoDiscovery: !isAutoDiscovery })}
                  className={`px-3.5 py-1.5 h-8.5 rounded-full text-[10.5px] font-mono font-bold uppercase transition shrink-0 cursor-pointer ${
                    isAutoDiscovery
                      ? 'bg-emerald-500/20 text-emerald-800 dark:text-emerald-200 border border-emerald-500/45'
                      : 'liquid-control-pill ink-secondary'
                  }`}
                >
                  {isAutoDiscovery
                    ? isBg
                      ? 'mDNS Активен'
                      : 'mDNS Auto'
                    : isBg
                    ? 'Ръчен IP'
                    : 'Manual IP'}
                </button>
              </div>

              {/* Language Selector */}
              <div className="p-4 flex items-center justify-between gap-3">
                <div className="flex items-center gap-3 min-w-0 flex-1">
                  <div className="w-9 h-9 squircle-badge squircle-violet flex items-center justify-center shrink-0">
                    <Languages className="w-4 h-4" />
                  </div>
                  <div className="flex flex-col min-w-0 flex-1">
                    <span className="font-display text-xs sm:text-sm font-bold ink-primary tracking-tight truncate">
                      {t('settings_language')}
                    </span>
                    <span className="text-fluid-meta ink-muted truncate">
                      {t('settings_language_desc')}
                    </span>
                  </div>
                </div>
                <LanguageToggle variant="segmented" />
              </div>
            </div>
          </div>
        </div>
      )}

      {/* =====================================================================
          TAB: WOL & ENERGY HUB
         ===================================================================== */}
      {activeSettingsTab === 'wol' && (
        <div className="space-y-5">
          {/* Quick Action Ribbon for Schedules & Direct Packet */}
          <div className="glass-liquid rounded-[26px] p-4 flex items-center justify-between gap-3 flex-wrap">
            <div className="flex items-center gap-3 min-w-0">
              <div className="w-10 h-10 squircle-badge squircle-amber flex items-center justify-center shrink-0">
                <Clock className="w-5 h-5" />
              </div>
              <div className="min-w-0">
                <h2 className="font-display text-sm font-extrabold ink-primary tracking-tight">
                  {isBg ? 'Wake-on-LAN Автоматизация и Графици' : 'Wake-on-LAN Automation & Schedules'}
                </h2>
                <p className="text-xs ink-muted mt-0.5">
                  {activeWolSchedulesCount !== undefined && activeWolSchedulesCount > 0
                    ? isBg
                      ? `${activeWolSchedulesCount} активни графика за автоматично събуждане`
                      : `${activeWolSchedulesCount} active recurring wake schedules`
                    : isBg
                    ? 'Настройте графици за събуждане и спестете енергия автоматично'
                    : 'Configure automated wake schedules and maximize fleet power efficiency'}
                </p>
              </div>
            </div>

            <div className="flex items-center gap-2 shrink-0 ml-auto flex-wrap">
              <button
                type="button"
                onClick={() =>
                  useUIStore.getState().openModal('wol', { device: hosts?.[0] || null, tab: 'direct' })
                }
                className="motion-btn-sm h-9 px-3.5 rounded-full squircle-amber preserve-white text-xs font-bold flex items-center gap-1.5 cursor-pointer"
              >
                <Zap className="w-3.5 h-3.5" />
                <span>{isBg ? 'Директен пакет' : 'Direct Wake'}</span>
              </button>

              <button
                type="button"
                onClick={() => {
                  if (onOpenWolScheduler) onOpenWolScheduler();
                }}
                className="motion-btn-sm h-9 px-4 rounded-full liquid-hero-btn text-xs font-bold flex items-center gap-1.5 cursor-pointer"
              >
                <Clock className="w-3.5 h-3.5" />
                <span>{isBg ? 'Управлявай графици' : 'Manage Schedules'}</span>
              </button>
            </div>
          </div>

          <WolEnergyCalculator
            wolSchedules={wolSchedules}
            defaultHostCount={hostsCount !== undefined && hostsCount > 0 ? hostsCount : 1}
          />

          <WolHistoryLogViewer hosts={hosts} onSendWolPacket={onSendWolPacket} />
        </div>
      )}

      {/* =====================================================================
          TAB: AUDIT & LOGS (Shell Commands + Security/HITL + PC Daemon)
         ===================================================================== */}
      {activeSettingsTab === 'audit' && (
        <AuditLogViewer
          executionLogs={executionLogs}
          onOpenLiveConsole={onOpenTerminalLogs}
        />
      )}

      {/* =====================================================================
          TAB: AI & ZERO-TRUST SECURITY
         ===================================================================== */}
      {activeSettingsTab === 'ai_security' && (
        <div className="grid grid-cols-1 lg:grid-cols-12 gap-5 items-start">
          {/* LEFT: AI COPILOT ENGINE & MEMORY */}
          <div
            className={`lg:col-span-6 space-y-2.5 relative ${
              isModelDropdownOpen || isAddModelOpen ? 'z-[80]' : 'z-30'
            }`}
          >
            <span className="text-[11px] font-display text-cyan-400 uppercase tracking-wider px-1 font-bold">
              {isBg ? 'AI Двигател и Контекстна Памет' : 'AI Copilot Engine & Memory'}
            </span>

            <div className="glass-liquid w-full rounded-[26px] divide-y divide-white/[0.08] relative overflow-visible">
              {/* Row 1: Dynamic AI Model Selector */}
              <div className="p-4 flex flex-col space-y-2.5 relative">
                <div className="flex items-center justify-between gap-2.5 flex-wrap sm:flex-nowrap">
                  <div className="flex items-center gap-3 min-w-0 flex-1">
                    <div className="w-9 h-9 squircle-badge squircle-hero flex items-center justify-center shrink-0">
                      <Brain className="w-4 h-4" />
                    </div>
                    <div className="flex flex-col min-w-0 flex-1">
                      <span className="font-display text-xs sm:text-sm font-bold ink-primary tracking-tight truncate">
                        {t('settings_ai_model')}
                      </span>
                      <span className="text-fluid-meta ink-muted truncate">
                        {t('settings_ai_model_desc')}
                      </span>
                    </div>
                  </div>

                  <div className="flex items-center gap-1.5 shrink-0 ml-auto">
                    <button
                      type="button"
                      onClick={() => handleTestModel(selectedModel)}
                      disabled={isTestingModel}
                      className="h-9 px-3 rounded-full liquid-control-pill text-cyan-400 text-xs font-mono font-semibold flex items-center justify-center cursor-pointer"
                      title={isBg ? 'Тествай модела' : 'Test Model'}
                    >
                      {isTestingModel ? (
                        <RefreshCw className="w-3.5 h-3.5 animate-spin" />
                      ) : (
                        testResult || (isBg ? 'Тест' : 'Test')
                      )}
                    </button>

                    <button
                      type="button"
                      onClick={() => setIsModelDropdownOpen((prev) => !prev)}
                      className="h-9 px-3.5 rounded-full liquid-control-pill border border-cyan-400/40 text-cyan-400 text-xs font-mono font-semibold flex items-center gap-1.5 cursor-pointer"
                    >
                      <span className="max-w-[125px] sm:max-w-[175px] truncate">
                        {selectedModel}
                      </span>
                      <ChevronDown
                        className={`w-3.5 h-3.5 transition-transform duration-150 shrink-0 ${
                          isModelDropdownOpen ? 'rotate-180' : ''
                        }`}
                      />
                    </button>
                  </div>
                </div>

                {/* High-Contrast Liquid Dropdown Menu */}
                <Presence show={isModelDropdownOpen} exitMs={120}>
                  {(isExiting) => (
                    <div key="model-dropdown-layer">
                      <div
                        className={`fixed inset-0 ${isExiting ? 'motion-fade-out' : 'motion-fade-in'}`}
                        style={{ zIndex: 90, backgroundColor: 'var(--backdrop-scrim)' }}
                        onClick={() => setIsModelDropdownOpen(false)}
                      />
                      <div
                        style={{ zIndex: 95 }}
                        className={`absolute right-3 top-14 w-80 max-w-[calc(100vw-2rem)] rounded-[24px] dropdown-menu-surface p-2.5 space-y-1 max-h-80 overflow-y-auto bouncy-scroll ${
                          isExiting ? 'motion-popover-out' : 'motion-popover-in'
                        }`}
                      >
                        <div className="flex items-center justify-between px-2.5 py-1.5 text-[10px] font-mono ink-secondary uppercase tracking-wider border-b border-white/[0.10]">
                          <span>{isBg ? 'Налични AI Модели' : 'Available AI Models'}</span>
                          <button
                            type="button"
                            onClick={() => {
                              setIsModelDropdownOpen(false);
                              setAddModelError(null);
                              setIsAddModelOpen(true);
                            }}
                            className="text-cyan-400 hover:underline font-bold cursor-pointer"
                          >
                            {isBg ? '+ Добави модел' : '+ Add Custom'}
                          </button>
                        </div>

                        {modelsList.map((m) => (
                          <div
                            key={m.id}
                            className={`w-full rounded-2xl text-xs font-mono flex items-stretch transition ${
                              selectedModel === m.id
                                ? 'bg-cyan-500/16 text-cyan-400 font-semibold border border-cyan-400/40'
                                : 'ink-primary hover:bg-white/[0.06]'
                            }`}
                          >
                            <button
                              type="button"
                              onClick={() => {
                                setSelectedModel(m.id);
                                setTestResult(null);
                                setIsModelDropdownOpen(false);
                              }}
                              className="flex-1 min-w-0 text-left px-3 py-2.5 flex flex-col cursor-pointer"
                            >
                              <div className="flex items-center justify-between gap-2">
                                <span className="font-bold truncate">
                                  {isBg ? m.nameBg || m.name : m.name}
                                </span>
                                {selectedModel === m.id && (
                                  <Check className="w-3.5 h-3.5 text-cyan-400 shrink-0" />
                                )}
                              </div>
                              <span className="text-[10px] ink-muted line-clamp-2 mt-0.5 leading-snug">
                                {isBg ? m.descriptionBg || m.description : m.description}
                              </span>
                            </button>
                            {!(m.isBuiltIn ?? DEFAULT_BUILTIN_MODEL_IDS.has(m.id)) && (
                              <button
                                type="button"
                                onClick={(e) => void handleDeleteCustomModel(m.id, e)}
                                title={isBg ? 'Премахни модела' : 'Remove custom model'}
                                aria-label={isBg ? `Премахни ${m.name}` : `Remove ${m.name}`}
                                className="px-2.5 flex items-center justify-center ink-muted hover:text-rose-400 transition shrink-0 cursor-pointer"
                              >
                                <Trash2 className="w-3.5 h-3.5" />
                              </button>
                            )}
                          </div>
                        ))}
                      </div>
                    </div>
                  )}
                </Presence>

                {/* Add Custom AI Model Liquid Glass Modal */}
                <Presence show={isAddModelOpen}>
                  {(isExiting) => (
                    <div
                      className={`fixed inset-0 z-[110] flex items-center justify-center p-4 backdrop-blur-md modal-backdrop-scrim ${
                        isExiting ? 'motion-fade-out' : 'motion-fade-in'
                      }`}
                      style={{ backgroundColor: 'var(--backdrop-scrim)' }}
                      onClick={(e) => {
                        if (e.target === e.currentTarget && !isSavingModel) {
                          setIsAddModelOpen(false);
                          setAddModelError(null);
                        }
                      }}
                    >
                      <div
                        role="dialog"
                        aria-modal="true"
                        aria-label={isBg ? 'Добави персонализиран AI модел' : 'Add Custom AI Model'}
                        className={`w-full max-w-md max-h-[90dvh] overflow-y-auto bouncy-scroll rounded-[28px] glass-liquid-modal p-5 space-y-4 ink-primary ${
                          isExiting ? 'motion-modal-out' : 'motion-modal-in'
                        }`}
                      >
                        <div className="flex items-center justify-between border-b border-white/[0.10] pb-3">
                          <h3 className="text-sm sm:text-base font-display font-extrabold text-cyan-400">
                            {isBg ? 'Добави персонализиран AI модел' : 'Add Custom AI Model'}
                          </h3>
                          <button
                            type="button"
                            onClick={() => {
                              setIsAddModelOpen(false);
                              setAddModelError(null);
                            }}
                            className="w-8 h-8 rounded-full liquid-control-pill flex items-center justify-center cursor-pointer"
                            aria-label={isBg ? 'Затвори' : 'Close'}
                          >
                            <X className="w-4 h-4" />
                          </button>
                        </div>

                        {addModelError && (
                          <div className="flex items-center gap-2 px-3.5 py-2.5 rounded-2xl bg-rose-500/14 border border-rose-500/35 text-rose-500 dark:text-rose-300 text-xs font-mono">
                            <AlertTriangle className="w-4 h-4 shrink-0" />
                            <span>{addModelError}</span>
                          </div>
                        )}

                        <form onSubmit={handleAddCustomModel} className="space-y-3 font-mono text-xs">
                          <div>
                            <label className="block text-[11px] font-sans font-semibold ink-secondary mb-1">
                              {isBg ? 'Идентификатор (ID)' : 'Model Identifier (ID)'}
                            </label>
                            <input
                              type="text"
                              required
                              autoFocus
                              value={newModelId}
                              onChange={(e) => {
                                setNewModelId(e.target.value);
                                if (addModelError) setAddModelError(null);
                              }}
                              placeholder="e.g. gemini-2.5-flash or ollama/llama3.3"
                              className="w-full px-3.5 py-2.5 rounded-full liquid-terminal-entry ink-primary outline-none focus:border-cyan-400"
                            />
                          </div>

                          <div>
                            <label className="block text-[11px] font-sans font-semibold ink-secondary mb-1">
                              {isBg ? 'Показвано име' : 'Display Name'}
                            </label>
                            <input
                              type="text"
                              required
                              value={newModelName}
                              onChange={(e) => {
                                setNewModelName(e.target.value);
                                if (addModelError) setAddModelError(null);
                              }}
                              placeholder="e.g. Custom Gemini Flash"
                              className="w-full px-3.5 py-2.5 rounded-full liquid-terminal-entry ink-primary outline-none focus:border-cyan-400"
                            />
                          </div>

                          <div>
                            <label className="block text-[11px] font-sans font-semibold ink-secondary mb-1">
                              {isBg ? 'Доставчик' : 'Provider Type'}
                            </label>
                            <select
                              value={newModelProvider}
                              onChange={(e) => {
                                setNewModelProvider(
                                  e.target.value as 'gemini' | 'deepseek' | 'ollama' | 'custom'
                                );
                                if (addModelError) setAddModelError(null);
                              }}
                              className="w-full px-3.5 py-2.5 rounded-full liquid-terminal-entry ink-primary outline-none focus:border-cyan-400"
                            >
                              <option value="gemini">Google Gemini API</option>
                              <option value="deepseek">DeepSeek AI</option>
                              <option value="ollama">Local Ollama</option>
                              <option value="custom">Custom Endpoint</option>
                            </select>
                          </div>

                          <div>
                            <label className="block text-[11px] font-sans font-semibold ink-secondary mb-1">
                              {isBg ? 'Описание' : 'Description'}
                            </label>
                            <input
                              type="text"
                              value={newModelDesc}
                              onChange={(e) => setNewModelDesc(e.target.value)}
                              placeholder={
                                isBg ? 'Кратко описание' : 'Short description of capabilities'
                              }
                              className="w-full px-3.5 py-2.5 rounded-full liquid-terminal-entry ink-primary outline-none focus:border-cyan-400"
                            />
                          </div>

                          {(newModelProvider === 'custom' || newModelProvider === 'ollama') && (
                            <>
                              <div>
                                <label className="block text-[11px] font-sans font-semibold ink-secondary mb-1">
                                  {isBg ? 'URL на API крайната точка' : 'Endpoint URL'}{' '}
                                  {newModelProvider === 'custom' && (
                                    <span className="text-cyan-400">*</span>
                                  )}
                                </label>
                                <input
                                  type="url"
                                  required={newModelProvider === 'custom'}
                                  value={newModelEndpointUrl}
                                  onChange={(e) => {
                                    setNewModelEndpointUrl(e.target.value);
                                    if (addModelError) setAddModelError(null);
                                  }}
                                  placeholder={
                                    newModelProvider === 'ollama'
                                      ? 'http://127.0.0.1:11434'
                                      : 'https://api.example.com/v1/chat/completions'
                                  }
                                  className="w-full px-3.5 py-2.5 rounded-full liquid-terminal-entry ink-primary outline-none focus:border-cyan-400"
                                />
                              </div>
                              {newModelProvider === 'custom' && (
                                <div>
                                  <label className="block text-[11px] font-sans font-semibold ink-secondary mb-1">
                                    {isBg
                                      ? 'API ключ (По избор — съхранява се само на сървъра)'
                                      : 'API Key (Optional — stored server-side only)'}
                                  </label>
                                  <input
                                    type="password"
                                    autoComplete="off"
                                    value={newModelApiKey}
                                    onChange={(e) => setNewModelApiKey(e.target.value)}
                                    placeholder="sk-..."
                                    className="w-full px-3.5 py-2.5 rounded-full liquid-terminal-entry ink-primary outline-none focus:border-cyan-400"
                                  />
                                </div>
                              )}
                            </>
                          )}

                          <div className="pt-2 flex justify-end gap-2">
                            <button
                              type="button"
                              disabled={isSavingModel}
                              onClick={() => {
                                setIsAddModelOpen(false);
                                setAddModelError(null);
                              }}
                              className="px-4 py-2 rounded-full liquid-control-pill font-sans font-semibold disabled:opacity-45 cursor-pointer"
                            >
                              {isBg ? 'Отказ' : 'Cancel'}
                            </button>
                            <button
                              type="submit"
                              disabled={isSavingModel}
                              className="px-4 py-2 rounded-full liquid-hero-btn font-sans font-bold disabled:opacity-50 flex items-center gap-1.5 cursor-pointer"
                            >
                              {isSavingModel && <RefreshCw className="w-3.5 h-3.5 animate-spin" />}
                              <span>
                                {isSavingModel
                                  ? isBg
                                    ? 'Запазване...'
                                    : 'Saving...'
                                  : isBg
                                  ? 'Запази'
                                  : 'Save Model'}
                              </span>
                            </button>
                          </div>
                        </form>
                      </div>
                    </div>
                  )}
                </Presence>
              </div>

              {/* Row 2: Persistent AI Memory / Instructions */}
              <button
                type="button"
                onClick={onOpenPersistentInstructions}
                className="w-full p-4 flex items-center justify-between gap-3 text-left hover:bg-white/[0.04] transition cursor-pointer"
              >
                <div className="flex items-center gap-3 min-w-0 flex-1">
                  <div className="w-9 h-9 squircle-badge squircle-violet flex items-center justify-center shrink-0">
                    <FileText className="w-4 h-4" />
                  </div>
                  <div className="flex flex-col min-w-0 flex-1">
                    <span className="font-display text-xs sm:text-sm font-bold ink-primary tracking-tight truncate">
                      {t('settings_memory')}
                    </span>
                    <span className="text-fluid-meta ink-muted truncate">
                      {t('settings_memory_desc')}
                    </span>
                  </div>
                </div>
                <ChevronRight className="w-4 h-4 ink-muted shrink-0" />
              </button>

              {/* Row 3: Release Binaries & Source Code */}
              <button
                type="button"
                onClick={onOpenCodeViewer}
                className="w-full p-4 flex items-center justify-between gap-3 text-left hover:bg-white/[0.04] transition cursor-pointer"
              >
                <div className="flex items-center gap-3 min-w-0 flex-1">
                  <div className="w-9 h-9 squircle-badge squircle-sky flex items-center justify-center shrink-0">
                    <Code2 className="w-4 h-4" />
                  </div>
                  <div className="flex flex-col min-w-0 flex-1">
                    <span className="font-display text-xs sm:text-sm font-bold ink-primary tracking-tight truncate">
                      {isBg
                        ? 'Бинарни Релийзи (.APK / .EXE) и Сорс Код'
                        : 'Release Binaries (.APK / .EXE) & Source Code'}
                    </span>
                    <span className="text-fluid-meta ink-muted truncate">
                      {isBg
                        ? 'Изтегли компилирани пакети за Windows и Android'
                        : 'Download pre-built Windows & Android packages'}
                    </span>
                  </div>
                </div>
                <ChevronRight className="w-4 h-4 ink-muted shrink-0" />
              </button>
            </div>
          </div>

          {/* RIGHT: ZERO-TRUST SECURITY, ALERTS & AUDIT SHORTCUT */}
          <div className="lg:col-span-6 space-y-2.5 relative z-10">
            <span className="text-[11px] font-display text-cyan-400 uppercase tracking-wider px-1 font-bold">
              {isBg ? 'Zero-Trust Сигурност и Известия' : 'Zero-Trust Security & Alerts'}
            </span>

            {settingsSyncError && (
              <div className="flex items-center justify-between gap-2 px-3.5 py-2.5 rounded-2xl bg-rose-500/12 border border-rose-500/35 text-rose-500 dark:text-rose-400 text-xs font-mono">
                <div className="flex items-center gap-2 min-w-0">
                  <AlertTriangle className="w-4 h-4 shrink-0" />
                  <span>{settingsSyncError}</span>
                </div>
                <button
                  type="button"
                  onClick={() => setSettingsSyncError(null)}
                  aria-label={isBg ? 'Затвори' : 'Dismiss'}
                  className="p-1 ink-muted hover:ink-primary cursor-pointer shrink-0"
                >
                  <X className="w-3.5 h-3.5" />
                </button>
              </div>
            )}

            {biometricNotice && (
              <div className="flex items-center justify-between gap-2 px-3.5 py-2.5 rounded-2xl bg-amber-500/12 border border-amber-500/35 text-amber-700 dark:text-amber-400 text-xs font-mono">
                <div className="flex items-center gap-2 min-w-0">
                  <AlertTriangle className="w-4 h-4 shrink-0" />
                  <span>{biometricNotice}</span>
                </div>
                <button
                  type="button"
                  onClick={() => setBiometricNotice(null)}
                  aria-label={isBg ? 'Затвори' : 'Dismiss'}
                  className="p-1 ink-muted hover:ink-primary cursor-pointer shrink-0"
                >
                  <X className="w-3.5 h-3.5" />
                </button>
              </div>
            )}

            <div className="glass-liquid w-full rounded-[26px] divide-y divide-white/[0.08] overflow-hidden">
              {/* HITL Gate */}
              <div className="p-4 flex items-center justify-between gap-3">
                <div className="flex items-center gap-3 min-w-0 flex-1">
                  <div className="w-9 h-9 squircle-badge squircle-rose flex items-center justify-center shrink-0">
                    <ShieldAlert className="w-4 h-4" />
                  </div>
                  <div className="flex flex-col min-w-0 flex-1">
                    <span className="font-display text-xs sm:text-sm font-bold ink-primary tracking-tight truncate">
                      {t('settings_hitl')}
                    </span>
                    <span className="text-fluid-meta ink-muted truncate">
                      {t('settings_hitl_desc')}
                    </span>
                  </div>
                </div>
                <CyberToggle
                  label={t('settings_hitl')}
                  checked={isHitlEnabled}
                  onChange={(v) => void persistSettingPatch({ isHitlEnabled: v })}
                />
              </div>

              {/* Biometric Hardware Lock */}
              <div className="p-4 flex items-center justify-between gap-3">
                <div className="flex items-center gap-3 min-w-0 flex-1">
                  <div className="w-9 h-9 squircle-badge squircle-hero flex items-center justify-center shrink-0">
                    <Fingerprint className="w-4 h-4" />
                  </div>
                  <div className="flex flex-col min-w-0 flex-1">
                    <span className="font-display text-xs sm:text-sm font-bold ink-primary tracking-tight truncate">
                      {t('settings_biometric')}
                    </span>
                    <span className="text-fluid-meta ink-muted truncate">
                      {t('settings_biometric_desc')}
                    </span>
                  </div>
                </div>
                <CyberToggle
                  label={t('settings_biometric')}
                  checked={isBiometricEnabled}
                  onChange={(v) => void handleToggleBiometric(v)}
                />
              </div>

              {/* Command Confirmations */}
              <div className="p-4 flex items-center justify-between gap-3">
                <div className="flex items-center gap-3 min-w-0 flex-1">
                  <div className="w-9 h-9 squircle-badge squircle-amber flex items-center justify-center shrink-0">
                    <Bell className="w-4 h-4" />
                  </div>
                  <div className="flex flex-col min-w-0 flex-1">
                    <span className="font-display text-xs sm:text-sm font-bold ink-primary tracking-tight truncate">
                      {t('settings_confirmations')}
                    </span>
                    <span className="text-fluid-meta ink-muted truncate">
                      {t('settings_confirmations_desc')}
                    </span>
                  </div>
                </div>
                <CyberToggle
                  label={t('settings_confirmations')}
                  checked={isCommandConfirmations}
                  onChange={(v) => void persistSettingPatch({ isCommandConfirmations: v })}
                />
              </div>

              {/* Host State Alerts */}
              <div className="p-4 flex items-center justify-between gap-3">
                <div className="flex items-center gap-3 min-w-0 flex-1">
                  <div className="w-9 h-9 squircle-badge squircle-emerald flex items-center justify-center shrink-0">
                    <Activity className="w-4 h-4" />
                  </div>
                  <div className="flex flex-col min-w-0 flex-1">
                    <span className="font-display text-xs sm:text-sm font-bold ink-primary tracking-tight truncate">
                      {t('settings_alerts')}
                    </span>
                    <span className="text-fluid-meta ink-muted truncate">
                      {t('settings_alerts_desc')}
                    </span>
                  </div>
                </div>
                <CyberToggle
                  label={t('settings_alerts')}
                  checked={isSystemStateAlerts}
                  onChange={(v) => void persistSettingPatch({ isSystemStateAlerts: v })}
                />
              </div>

              {/* Dedicated Security Audit Log Shortcut */}
              <button
                type="button"
                onClick={() => setActiveSettingsTab('audit')}
                className="w-full p-4 flex items-center justify-between gap-3 text-left hover:bg-white/[0.04] transition cursor-pointer"
              >
                <div className="flex items-center gap-3 min-w-0 flex-1">
                  <div className="w-9 h-9 squircle-badge squircle-violet flex items-center justify-center shrink-0">
                    <Terminal className="w-4 h-4" />
                  </div>
                  <div className="flex flex-col min-w-0 flex-1">
                    <span className="font-display text-xs sm:text-sm font-bold ink-primary tracking-tight truncate">
                      {t('settings_system_logs')}
                    </span>
                    <span className="text-fluid-meta ink-muted truncate">
                      {t('settings_system_logs_desc')}
                    </span>
                  </div>
                </div>
                <ChevronRight className="w-4 h-4 ink-muted shrink-0" />
              </button>
            </div>
          </div>
        </div>
      )}
    </div>
  );
};

export const SettingsScreen = React.memo(SettingsScreenComponent);
