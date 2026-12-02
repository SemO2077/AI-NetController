import React, { useState, useEffect, useCallback, useRef } from 'react';
import { motion, AnimatePresence } from 'motion/react';
import QRCode from 'qrcode';
import {
  Sparkles,
  CheckCircle2,
  X,
  ArrowRight,
  ArrowLeft,
  Laptop,
  Smartphone,
  Bot,
  Compass,
  Rocket,
  Download,
  Copy,
  Check,
  RefreshCw,
  Wifi,
  KeyRound,
  Cpu,
  ShieldCheck,
  Sun,
  Moon,
  LayoutGrid,
  MonitorPlay,
  Activity,
  Settings,
  Database,
  Layers,
  Terminal,
  ExternalLink,
  AlertCircle,
} from 'lucide-react';
import { HostDevice } from '../../types';
import {
  useUIStore,
  AccentColorPreset,
} from '../../store/uiStore';
import { triggerHapticFeedback } from '../../services/hapticService';
import { SPRING_BUBBLY, MODAL_BUBBLE_VARIANTS } from '../../utils/springPhysics';
import {
  APP_VERSION_TAG,
  WIN_EXE_FILENAME,
  WIN_EXE_URL,
  APK_ARM64_FILENAME,
  APK_ARM64_URL,
} from '../../constants/version';

export interface AutoPairHostInput {
  ip: string;
  port: number;
  pin?: string;
  hostname?: string;
}

export interface OnboardingModalProps {
  isOpen: boolean;
  onClose: () => void;
  hosts: HostDevice[];
  isConnected: boolean;
  onAutoPairHost: (input: AutoPairHostInput) => Promise<void> | void;
  onRescanMdns?: () => void;
  onOpenQuickSetup?: () => void;
  onOpenAiTab?: () => void;
}

interface SetupInfoPayload {
  lanIp?: string;
  webPort?: number;
  webUrl?: string;
  daemonRunning?: boolean;
  daemonPort?: number;
  daemonPin?: string | null;
  pairingUri?: string | null;
  hostname?: string;
  localIps?: string[];
}

interface AiProviderSummary {
  id: string;
  name?: string;
  hasApiKey?: boolean;
  requiresApiKey?: boolean;
  enabled?: boolean;
}

const TOTAL_STEPS = 6;

const ONBOARDING_ACCENTS: Array<{ id: AccentColorPreset; label: string; color: string }> = [
  { id: 'cyan', label: 'Cyan', color: '#06b6d4' },
  { id: 'cobalt', label: 'Cobalt', color: '#3b82f6' },
  { id: 'violet', label: 'Violet', color: '#8b5cf6' },
  { id: 'emerald', label: 'Emerald', color: '#10b981' },
  { id: 'amber', label: 'Amber', color: '#f59e0b' },
  { id: 'rose', label: 'Rose', color: '#f43f5e' },
];

export const OnboardingModal: React.FC<OnboardingModalProps> = ({
  isOpen,
  onClose,
  hosts,
  isConnected,
  onAutoPairHost,
  onRescanMdns,
  onOpenQuickSetup,
  onOpenAiTab,
}) => {
  const language = useUIStore((s) => s.language);
  const setLanguage = useUIStore((s) => s.setLanguage);
  const themeMode = useUIStore((s) => s.themeMode);
  const setThemeMode = useUIStore((s) => s.setThemeMode);
  const accentColor = useUIStore((s) => s.accentColor);
  const setAccentColor = useUIStore((s) => s.setAccentColor);
  const setCompletedOnboarding = useUIStore((s) => s.setCompletedOnboarding);
  const setSelectedModel = useUIStore((s) => s.setSelectedModel);
  const isBg = language === 'bg';

  const [step, setStep] = useState(0);
  const [dontShowAgain, setDontShowAgain] = useState(true);

  // Step 2: PC setup + live detection + inline pair
  const [setupInfo, setSetupInfo] = useState<SetupInfoPayload | null>(null);
  const [loadingSetup, setLoadingSetup] = useState(false);
  const [pairIp, setPairIp] = useState('');
  const [pairPort, setPairPort] = useState('8765');
  const [pairPin, setPairPin] = useState('');
  const [pairName, setPairName] = useState('');
  const [isPairing, setIsPairing] = useState(false);
  const [pairStatus, setPairStatus] = useState<{ ok: boolean; msg: string } | null>(null);
  const [copiedId, setCopiedId] = useState<string | null>(null);

  // Step 3: Phone QR
  const [qrTab, setQrTab] = useState<'android' | 'pwa'>('android');
  const [qrDataUrl, setQrDataUrl] = useState<string | null>(null);

  // Step 4: AI quick setup
  const [aiProvId, setAiProvId] = useState<'gemini' | 'openai' | 'anthropic' | 'ollama'>('gemini');
  const [aiApiKey, setAiApiKey] = useState('');
  const [aiAutonomy, setAiAutonomy] = useState<'confirm' | 'auto'>('confirm');
  const [aiProviders, setAiProviders] = useState<AiProviderSummary[]>([]);
  const [discoveredCount, setDiscoveredCount] = useState(0);
  const [isSavingAi, setIsSavingAi] = useState(false);
  const [isScanningAi, setIsScanningAi] = useState(false);
  const [aiStatus, setAiStatus] = useState<{ ok: boolean; msg: string } | null>(null);

  const timerRef = useRef<number | null>(null);

  const copyText = useCallback((id: string, text: string) => {
    navigator.clipboard?.writeText(text).catch(() => {});
    setCopiedId(id);
    triggerHapticFeedback('light');
    if (timerRef.current) window.clearTimeout(timerRef.current);
    timerRef.current = window.setTimeout(() => setCopiedId(null), 1800);
  }, []);

  useEffect(() => {
    return () => {
      if (timerRef.current) window.clearTimeout(timerRef.current);
    };
  }, []);

  const refreshSetupInfo = useCallback(async () => {
    setLoadingSetup(true);
    try {
      const res = await fetch('/api/setup/info', { credentials: 'include' });
      if (res.ok) {
        const data = await res.json();
        const daemon = data.daemonStatus || {};
        const lanIp =
          (Array.isArray(data.lanIps) && data.lanIps[0]) ||
          data.lanIp ||
          window.location.hostname ||
          '127.0.0.1';
        const webPort = Number(data.webPort || window.location.port || 3000);
        const daemonPort = Number(daemon.port || 8765);
        const daemonPin = daemon.pairingPin || null;
        const hostName = daemon.hostname || data.hostname || 'THIS-PC';
        const pairingUri =
          daemon.pairingUri ||
          (daemon.running && daemonPin
            ? `ainet://pair?host=${encodeURIComponent(lanIp)}&port=${daemonPort}&pin=${encodeURIComponent(daemonPin)}&name=${encodeURIComponent(hostName)}`
            : `ainet://pair?host=${encodeURIComponent(lanIp)}&port=${daemonPort}&name=${encodeURIComponent(hostName)}`);

        setSetupInfo({
          lanIp,
          webPort,
          webUrl: `http://${lanIp}:${webPort}`,
          daemonRunning: Boolean(daemon.running),
          daemonPort,
          daemonPin,
          pairingUri,
          hostname: hostName,
          localIps: Array.isArray(data.lanIps) ? data.lanIps : [lanIp],
        });
        setPairIp((prev) => prev || (daemon.running ? '127.0.0.1' : lanIp));
        if (daemonPin && !pairPin) {
          setPairPin(String(daemonPin));
        }
        if (hostName && !pairName) {
          setPairName(hostName);
        }
      }
    } catch {
      // Offline / static preview fallback
    } finally {
      setLoadingSetup(false);
    }
  }, [pairName, pairPin]);

  const refreshAiState = useCallback(async () => {
    try {
      const res = await fetch('/api/ai/providers', { credentials: 'include' });
      if (res.ok) {
        const data = await res.json();
        if (Array.isArray(data.providers)) {
          setAiProviders(data.providers);
        }
      }
    } catch {
      // Ignore transient load error
    }
  }, []);

  useEffect(() => {
    if (!isOpen) return;
    refreshSetupInfo();
    refreshAiState();
  }, [isOpen, refreshSetupInfo, refreshAiState]);

  useEffect(() => {
    if (!isOpen) return;
    const targetUrl =
      qrTab === 'android'
        ? setupInfo?.pairingUri ||
          `ainet://pair?host=${encodeURIComponent(setupInfo?.lanIp || window.location.hostname)}&port=${setupInfo?.daemonPort || 8765}`
        : setupInfo?.webUrl || window.location.origin;

    QRCode.toDataURL(targetUrl, {
      width: 200,
      margin: 2,
      color: { dark: '#040915', light: '#FFFFFF' },
    })
      .then(setQrDataUrl)
      .catch(() => setQrDataUrl(null));
  }, [isOpen, qrTab, setupInfo]);

  useEffect(() => {
    if (!isOpen) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        handleFinish(false);
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  });

  if (!isOpen) return null;

  const hasPairedHost = hosts.length > 0;
  const hasOnlineHost = hosts.some((h) => h.isOnline);
  const hasAiReady =
    aiProviders.some((p) => p.hasApiKey) ||
    discoveredCount > 0 ||
    aiStatus?.ok === true;

  const handleFinish = (openAiAfter = false) => {
    triggerHapticFeedback('medium');
    if (dontShowAgain) setCompletedOnboarding();
    onClose();
    if (openAiAfter && onOpenAiTab) {
      onOpenAiTab();
    }
  };

  const handleQuickPairSubmit = async (customPin?: string, customIp?: string, customName?: string) => {
    const ipToUse = (customIp ?? pairIp).trim();
    const portToUse = Number(pairPort) || 8765;
    const pinToUse = (customPin ?? pairPin).trim();
    if (!ipToUse) {
      setPairStatus({
        ok: false,
        msg: isBg ? 'Въведете IP адрес на компютъра.' : 'Please enter the PC IP address.',
      });
      return;
    }
    setIsPairing(true);
    setPairStatus(null);
    try {
      await onAutoPairHost({
        ip: ipToUse,
        port: portToUse,
        pin: pinToUse || undefined,
        hostname: (customName ?? pairName).trim() || undefined,
      });
      setPairStatus({
        ok: true,
        msg: isBg
          ? `✓ Свързан с ${ipToUse}:${portToUse}`
          : `✓ Paired with ${ipToUse}:${portToUse}`,
      });
    } catch (err: any) {
      setPairStatus({
        ok: false,
        msg: err?.message || (isBg ? 'Неуспешно сдвояване.' : 'Pairing failed.'),
      });
    } finally {
      setIsPairing(false);
    }
  };

  const handleSaveAiKey = async () => {
    if (!aiApiKey.trim()) {
      setAiStatus({
        ok: false,
        msg: isBg ? 'Поставете API ключ първо.' : 'Paste an API key first.',
      });
      return;
    }
    setIsSavingAi(true);
    setAiStatus(null);
    try {
      const res = await fetch(`/api/ai/providers/${encodeURIComponent(aiProvId)}`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify({ apiKey: aiApiKey.trim() }),
      });
      const data = await res.json().catch(() => ({}));
      if (res.ok && data.success) {
        setAiApiKey('');
        await refreshAiState();
        setAiStatus({
          ok: true,
          msg: isBg
            ? `✓ ${aiProvId.toUpperCase()} ключът е шифриран и активен`
            : `✓ ${aiProvId.toUpperCase()} key encrypted & ready`,
        });
      } else {
        setAiStatus({ ok: false, msg: data.error || `HTTP ${res.status}` });
      }
    } catch {
      setAiStatus({
        ok: false,
        msg: isBg ? 'Сървърът не отговаря.' : 'Control server unreachable.',
      });
    } finally {
      setIsSavingAi(false);
    }
  };

  const handleScanLocalAi = async () => {
    setIsScanningAi(true);
    setAiStatus(null);
    try {
      const res = await fetch('/api/ai/models/discover', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify({
          relayHosts: hosts
            .filter((h) => h.isOnline)
            .map((h) => ({
              id: h.id,
              name: h.name,
              ip: h.ip,
              port: h.port || 8765,
              isOnline: h.isOnline,
            })),
        }),
      });
      const data = await res.json().catch(() => ({}));
      const found = Array.isArray(data.models) ? data.models : [];
      setDiscoveredCount(found.length);
      if (found.length > 0) {
        setSelectedModel(found[0].id);
        setAiStatus({
          ok: true,
          msg: isBg
            ? `✓ Открити ${found.length} безплатни локални модела (${found[0].id})`
            : `✓ Found ${found.length} free local model(s) — selected ${found[0].id}`,
        });
      } else {
        setAiStatus({
          ok: false,
          msg: isBg
            ? 'Не е открит Ollama / LM Studio. Можете да използвате вградените безплатни модели или API ключ.'
            : 'No Ollama or LM Studio detected right now. Free hosted models or API keys still work anytime.',
        });
      }
    } catch {
      setAiStatus({
        ok: false,
        msg: isBg ? 'Грешка при локално сканиране.' : 'Local AI scan failed.',
      });
    } finally {
      setIsScanningAi(false);
    }
  };

  const stepMeta = [
    {
      icon: Sparkles,
      title: isBg ? 'Добре дошли и стил' : 'Welcome & Style',
      subtitle: isBg ? 'Език, тема и бърз преглед' : 'Language, look & 2-min overview',
    },
    {
      icon: Laptop,
      title: isBg ? 'Свържете компютър' : 'Connect Your PC',
      subtitle: isBg ? 'Агент и 1-клик PIN сдвояване' : 'Install agent & 1-click PIN pair',
    },
    {
      icon: Smartphone,
      title: isBg ? 'Свържете телефон' : 'Phone & QR Setup',
      subtitle: isBg ? 'Android APK или браузър за 10 сек' : 'Android APK or Web App in 10s',
    },
    {
      icon: Bot,
      title: isBg ? 'Настройте AI спътник' : 'AI Companion Setup',
      subtitle: isBg ? 'API ключ, локален Ollama или безплатен AI' : 'API key, local Ollama, or free OSS',
    },
    {
      icon: Compass,
      title: isBg ? 'Обиколка на приложението' : 'App Tour & Memory',
      subtitle: isBg ? '4 раздела + контрол на много PC' : '4 tabs, Broadcast & Per-PC Memory',
    },
    {
      icon: Rocket,
      title: isBg ? 'Готови за старт!' : "You're All Set!",
      subtitle: isBg ? 'Проверка и мигновено стартиране' : 'Live readiness check & launch',
    },
  ];

  const currentMeta = stepMeta[step];
  const StepIcon = currentMeta.icon;

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center p-3 sm:p-5 bg-slate-950/75 backdrop-blur-md"
      role="dialog"
      aria-modal="true"
      aria-label={isBg ? 'Съветник за първоначално настройване' : 'Guided First-Run Setup'}
    >
      <motion.div
        variants={MODAL_BUBBLE_VARIANTS}
        initial="hidden"
        animate="visible"
        exit="exit"
        className="w-full max-w-3xl max-h-[92vh] rounded-[28px] glass-liquid-strong border border-[var(--surface-border-strong)] shadow-2xl flex flex-col overflow-hidden"
      >
        {/* Header + Progress */}
        <div className="px-5 py-4 border-b border-[var(--surface-border-subtle)] glass-liquid-subtle flex items-center justify-between gap-3 shrink-0">
          <div className="flex items-center gap-3 min-w-0">
            <div className="w-10 h-10 rounded-2xl bg-[var(--theme-accent)]/15 border border-[var(--theme-accent)]/35 flex items-center justify-center text-[var(--theme-accent)] shrink-0">
              <StepIcon className="w-5 h-5" />
            </div>
            <div className="min-w-0">
              <div className="flex items-center gap-2 flex-wrap">
                <h2 className="text-base sm:text-lg font-display font-extrabold ink-primary truncate">
                  {currentMeta.title}
                </h2>
                <span className="px-2 py-0.5 rounded-full text-[10px] font-mono font-bold bg-[var(--theme-accent)]/14 text-[var(--theme-accent)] border border-[var(--theme-accent)]/30">
                  {APP_VERSION_TAG}
                </span>
              </div>
              <p className="text-xs ink-secondary truncate">{currentMeta.subtitle}</p>
            </div>
          </div>

          <div className="flex items-center gap-2 shrink-0">
            <span className="text-[11px] font-mono font-bold ink-muted px-2.5 py-1 rounded-full glass-liquid border border-[var(--surface-border-subtle)]">
              {step + 1} / {TOTAL_STEPS}
            </span>
            <button
              type="button"
              onClick={() => handleFinish(false)}
              aria-label={isBg ? 'Затвори съветника' : 'Close setup wizard'}
              className="w-9 h-9 rounded-full liquid-control-pill flex items-center justify-center ink-secondary hover:ink-primary cursor-pointer transition"
            >
              <X className="w-4 h-4" />
            </button>
          </div>
        </div>

        {/* Clickable Stepper Pills */}
        <div className="px-5 pt-3 pb-2 flex items-center gap-1.5 overflow-x-auto no-scrollbar border-b border-[var(--surface-border-subtle)] shrink-0">
          {stepMeta.map((item, idx) => {
            const Icon = item.icon;
            const isActive = idx === step;
            const isDone = idx < step;
            return (
              <button
                key={item.title}
                type="button"
                onClick={() => {
                  triggerHapticFeedback('light');
                  setStep(idx);
                }}
                className={`flex items-center gap-1.5 px-3 py-1.5 rounded-full text-xs font-semibold transition cursor-pointer shrink-0 ${
                  isActive
                    ? 'liquid-hero-btn preserve-white shadow-sm'
                    : isDone
                    ? 'bg-emerald-500/14 text-emerald-700 dark:text-emerald-300 border border-emerald-500/30'
                    : 'glass-liquid ink-muted border border-[var(--surface-border-subtle)] hover:ink-primary'
                }`}
              >
                {isDone ? (
                  <CheckCircle2 className="w-3.5 h-3.5" />
                ) : (
                  <Icon className="w-3.5 h-3.5" />
                )}
                <span className="hidden sm:inline">{item.title}</span>
                <span className="sm:hidden">{idx + 1}</span>
              </button>
            );
          })}
        </div>

        {/* Scrollable Step Body */}
        <div className="flex-1 overflow-y-auto px-5 py-4 space-y-4">
          <AnimatePresence mode="wait">
            <motion.div
              key={step}
              initial={{ opacity: 0, y: 8 }}
              animate={{ opacity: 1, y: 0 }}
              exit={{ opacity: 0, y: -8 }}
              transition={{ ...SPRING_BUBBLY, duration: 0.22 }}
              className="space-y-4"
            >
              {/* STEP 0: WELCOME & CUSTOMIZE */}
              {step === 0 && (
                <>
                  <div className="rounded-2xl p-4 sm:p-5 glass-liquid border border-[var(--surface-border-subtle)] space-y-2">
                    <div className="inline-flex items-center gap-1.5 px-2.5 py-1 rounded-full bg-[var(--theme-accent)]/12 text-[var(--theme-accent)] text-[11px] font-bold">
                      <Sparkles className="w-3.5 h-3.5" />
                      <span>{isBg ? 'Бърза настройка за начинаещи' : 'Beginner-Friendly Setup'}</span>
                    </div>
                    <h3 className="text-lg font-display font-extrabold ink-primary">
                      {isBg
                        ? 'Управлявайте всички ваши компютри от едно място — с телефон, браузър или AI.'
                        : 'Control all your PCs from anywhere — with live screen view, mouse/keyboard, and an AI Companion.'}
                    </h3>
                    <p className="text-xs sm:text-sm ink-secondary leading-relaxed">
                      {isBg
                        ? 'Този съветник отнема под 2 минути: 1) Сложете малкия агент на компютъра си, 2) Свържете телефон или този браузър с 6-цифрен PIN, 3) Добавете AI модел по избор.'
                        : 'Setup takes under 2 minutes: (1) Run the tiny Host Agent on your PC, (2) Pair with a 6-digit PIN or QR code, and (3) Pick an AI brain that can control one PC, several PCs, or all of them at once.'}
                    </p>
                  </div>

                  {/* Live Language & Theme & Accent Pickers */}
                  <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                    <div className="rounded-2xl p-4 glass-liquid border border-[var(--surface-border-subtle)] space-y-2.5">
                      <span className="text-xs font-display font-bold ink-primary block">
                        {isBg ? '1. Език (Language)' : '1. Language'}
                      </span>
                      <div className="grid grid-cols-2 gap-2">
                        {(['en', 'bg'] as const).map((lang) => (
                          <button
                            key={lang}
                            type="button"
                            onClick={() => {
                              triggerHapticFeedback('light');
                              setLanguage(lang);
                            }}
                            className={`py-2 px-3 rounded-xl text-xs font-bold border transition cursor-pointer ${
                              language === lang
                                ? 'bg-[var(--theme-accent)]/18 border-[var(--theme-accent)] text-[var(--theme-accent)]'
                                : 'glass-liquid-subtle border-[var(--surface-border-subtle)] ink-secondary hover:ink-primary'
                            }`}
                          >
                            {lang === 'en' ? 'English (EN)' : 'Български (BG)'}
                          </button>
                        ))}
                      </div>
                    </div>

                    <div className="rounded-2xl p-4 glass-liquid border border-[var(--surface-border-subtle)] space-y-2.5">
                      <span className="text-xs font-display font-bold ink-primary block">
                        {isBg ? '2. Тема (Dark / Daylight)' : '2. Theme Polarity'}
                      </span>
                      <div className="grid grid-cols-2 gap-2">
                        <button
                          type="button"
                          onClick={() => {
                            triggerHapticFeedback('light');
                            setThemeMode('dark');
                          }}
                          className={`py-2 px-3 rounded-xl text-xs font-bold border flex items-center justify-center gap-1.5 transition cursor-pointer ${
                            themeMode === 'dark'
                              ? 'bg-[var(--theme-accent)]/18 border-[var(--theme-accent)] text-[var(--theme-accent)]'
                              : 'glass-liquid-subtle border-[var(--surface-border-subtle)] ink-secondary hover:ink-primary'
                          }`}
                        >
                          <Moon className="w-3.5 h-3.5" />
                          <span>Obsidian</span>
                        </button>
                        <button
                          type="button"
                          onClick={() => {
                            triggerHapticFeedback('light');
                            setThemeMode('light');
                          }}
                          className={`py-2 px-3 rounded-xl text-xs font-bold border flex items-center justify-center gap-1.5 transition cursor-pointer ${
                            themeMode === 'light'
                              ? 'bg-[var(--theme-accent)]/18 border-[var(--theme-accent)] text-[var(--theme-accent)]'
                              : 'glass-liquid-subtle border-[var(--surface-border-subtle)] ink-secondary hover:ink-primary'
                          }`}
                        >
                          <Sun className="w-3.5 h-3.5" />
                          <span>Daylight</span>
                        </button>
                      </div>
                    </div>
                  </div>

                  {/* Accent Color Swatches */}
                  <div className="rounded-2xl p-4 glass-liquid border border-[var(--surface-border-subtle)] flex items-center justify-between gap-3 flex-wrap">
                    <span className="text-xs font-display font-bold ink-primary">
                      {isBg ? '3. Акцентен цвят' : '3. Accent Glow Color'}
                    </span>
                    <div className="flex items-center gap-2">
                      {ONBOARDING_ACCENTS.map((swatch) => {
                        const active = accentColor === swatch.id;
                        return (
                          <button
                            key={swatch.id}
                            type="button"
                            onClick={() => {
                              triggerHapticFeedback('light');
                              setAccentColor(swatch.id);
                            }}
                            aria-label={swatch.label}
                            className={`w-7 h-7 rounded-full transition cursor-pointer flex items-center justify-center border-2 ${
                              active ? 'scale-110 border-white shadow-md' : 'border-transparent opacity-80 hover:opacity-100'
                            }`}
                            style={{ backgroundColor: swatch.color }}
                          >
                            {active && <Check className="w-3.5 h-3.5 text-white drop-shadow" />}
                          </button>
                        );
                      })}
                    </div>
                  </div>

                  <div className="grid grid-cols-1 sm:grid-cols-3 gap-2.5 text-xs">
                    <div className="rounded-xl p-3 glass-liquid-subtle border border-[var(--surface-border-subtle)]">
                      <div className="font-bold ink-primary flex items-center gap-1.5 mb-1">
                        <ShieldCheck className="w-4 h-4 text-emerald-500" />
                        <span>{isBg ? 'Криптирана локална мрежа' : 'Private & Encrypted'}</span>
                      </div>
                      <p className="ink-secondary leading-snug">
                        {isBg
                          ? 'Всичко остава във вашата Wi-Fi/LAN мрежа. Ключовете се пазят криптирано.'
                          : 'Runs directly over your local Wi-Fi/LAN with PIN + encrypted keys — no cloud lock-in.'}
                      </p>
                    </div>
                    <div className="rounded-xl p-3 glass-liquid-subtle border border-[var(--surface-border-subtle)]">
                      <div className="font-bold ink-primary flex items-center gap-1.5 mb-1">
                        <Layers className="w-4 h-4 text-[var(--theme-accent)]" />
                        <span>{isBg ? 'Един или всички PC' : '1 PC or All PCs at Once'}</span>
                      </div>
                      <p className="ink-secondary leading-snug">
                        {isBg
                          ? 'Задайте команда на 1 компютър, избрана група или целия флот наведнъж.'
                          : 'Target 1 PC, a custom selection of PCs, or broadcast a task to all PCs simultaneously.'}
                      </p>
                    </div>
                    <div className="rounded-xl p-3 glass-liquid-subtle border border-[var(--surface-border-subtle)]">
                      <div className="font-bold ink-primary flex items-center gap-1.5 mb-1">
                        <Database className="w-4 h-4 text-violet-500" />
                        <span>{isBg ? 'Постоянна памет за PC' : 'Per-PC AI Memory'}</span>
                      </div>
                      <p className="ink-secondary leading-snug">
                        {isBg
                          ? 'AI помни предпочитания браузър или приложения на всеки компютър поотделно.'
                          : 'AI remembers each PC’s preferred browser (Zen, Chrome, Firefox) & personal habits.'}
                      </p>
                    </div>
                  </div>
                </>
              )}

              {/* STEP 1: CONNECT YOUR PC */}
              {step === 1 && (
                <>
                  {/* Live Local Daemon Detection Banner */}
                  <div
                    className={`rounded-2xl p-4 border flex items-center justify-between gap-3 flex-wrap ${
                      setupInfo?.daemonRunning
                        ? 'bg-emerald-500/10 border-emerald-500/35'
                        : 'glass-liquid border-[var(--surface-border-subtle)]'
                    }`}
                  >
                    <div className="flex items-start gap-3 min-w-0">
                      <div
                        className={`w-9 h-9 rounded-xl flex items-center justify-center shrink-0 ${
                          setupInfo?.daemonRunning
                            ? 'bg-emerald-500/20 text-emerald-700 dark:text-emerald-300'
                            : 'bg-amber-500/15 text-amber-700 dark:text-amber-300'
                        }`}
                      >
                        <Laptop className="w-4 h-4" />
                      </div>
                      <div className="min-w-0">
                        <div className="text-xs font-display font-extrabold ink-primary flex items-center gap-2 flex-wrap">
                          <span>
                            {setupInfo?.daemonRunning
                              ? isBg
                                ? `Открит активен PC агент (${setupInfo.hostname || 'localhost'})`
                                : `Host Agent Detected on This PC (${setupInfo.hostname || 'localhost'})`
                              : isBg
                              ? 'Този компютър все още няма стартиран агент'
                              : 'No Host Agent Detected Locally Yet'}
                          </span>
                          {setupInfo?.daemonPin && (
                            <span className="font-mono text-[11px] px-2 py-0.5 rounded-full bg-emerald-500/20 text-emerald-700 dark:text-emerald-300">
                              PIN: {setupInfo.daemonPin}
                            </span>
                          )}
                        </div>
                        <p className="text-xs ink-secondary mt-0.5">
                          {setupInfo?.daemonRunning
                            ? isBg
                              ? 'Натиснете „Свържи веднага“, за да добавите този компютър с 1 клик.'
                              : 'Click "Pair This PC Now" below to connect immediately using the active PIN.'
                            : isBg
                            ? 'Свалете .EXE файла по-долу на компютъра, който искате да управлявате (или сканирайте мрежата за друг PC).'
                            : 'Run the .EXE agent on the Windows PC you want to control (or run LAN Scan if pairing another PC).'}
                        </p>
                      </div>
                    </div>

                    <div className="flex items-center gap-2 shrink-0 flex-wrap">
                      {setupInfo?.daemonRunning && (
                        <button
                          type="button"
                          disabled={isPairing}
                          onClick={() =>
                            handleQuickPairSubmit(
                              setupInfo.daemonPin || pairPin,
                              '127.0.0.1',
                              setupInfo.hostname || 'This-PC'
                            )
                          }
                          className="px-3.5 py-2 rounded-full liquid-hero-btn preserve-white text-xs font-bold flex items-center gap-1.5 cursor-pointer disabled:opacity-50"
                        >
                          <Wifi className="w-3.5 h-3.5" />
                          <span>{isBg ? 'Свържи веднага' : 'Pair This PC Now'}</span>
                        </button>
                      )}
                      <button
                        type="button"
                        onClick={refreshSetupInfo}
                        className="px-3 py-2 rounded-full liquid-control-pill text-xs font-semibold ink-primary flex items-center gap-1.5 cursor-pointer"
                      >
                        <RefreshCw className={`w-3.5 h-3.5 ${loadingSetup ? 'animate-spin' : ''}`} />
                        <span>{isBg ? 'Обнови' : 'Re-check'}</span>
                      </button>
                    </div>
                  </div>

                  {/* Option A / B Install Cards */}
                  <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                    <div className="rounded-2xl p-4 glass-liquid border border-[var(--surface-border-subtle)] space-y-2.5 flex flex-col justify-between">
                      <div>
                        <span className="inline-block px-2 py-0.5 rounded-full text-[10px] font-bold bg-[var(--theme-accent)]/14 text-[var(--theme-accent)] mb-1.5">
                          {isBg ? 'Препоръчително • Без инсталация на Python' : 'Recommended • Zero Python Needed'}
                        </span>
                        <h4 className="text-sm font-display font-bold ink-primary">
                          {isBg ? 'Windows Host Agent (.EXE)' : 'Standalone Windows .EXE Agent'}
                        </h4>
                        <p className="text-xs ink-secondary mt-1">
                          {isBg
                            ? 'Просто стартирайте файла на компютъра. Ще се отвори прозорец с вашия 6-цифрен PIN и QR код.'
                            : 'Double-click on any Windows 10/11 PC you want to control. It opens a simple window with your 6-digit PIN & QR.'}
                        </p>
                      </div>
                      <a
                        href={WIN_EXE_URL}
                        download={WIN_EXE_FILENAME}
                        onClick={() => triggerHapticFeedback('medium')}
                        className="w-full py-2.5 px-3 rounded-xl liquid-hero-btn preserve-white text-xs font-bold flex items-center justify-center gap-2 transition"
                      >
                        <Download className="w-4 h-4" />
                        <span>{isBg ? `Свали ${WIN_EXE_FILENAME}` : `Download ${WIN_EXE_FILENAME}`}</span>
                      </a>
                    </div>

                    <div className="rounded-2xl p-4 glass-liquid border border-[var(--surface-border-subtle)] space-y-2.5 flex flex-col justify-between">
                      <div>
                        <span className="inline-block px-2 py-0.5 rounded-full text-[10px] font-bold bg-slate-500/15 ink-secondary mb-1.5">
                          {isBg ? 'За разработчици / Linux / macOS' : 'Developer / Source / Linux'}
                        </span>
                        <h4 className="text-sm font-display font-bold ink-primary">
                          {isBg ? 'Стартиране с 1 команда' : 'Run From Source (1 Command)'}
                        </h4>
                        <p className="text-xs ink-secondary mt-1">
                          {isBg
                            ? 'Стартира сървъра и графичния интерфейс на агента заедно:'
                            : 'Starts the Host Agent daemon and tray GUI cleanly:'}
                        </p>
                      </div>
                      <div className="flex items-center gap-2">
                        <code className="flex-1 px-2.5 py-2 rounded-xl bg-black/25 dark:bg-black/40 border border-[var(--surface-border-subtle)] text-[11px] font-mono ink-primary truncate">
                          python scripts/ainet.py start
                        </code>
                        <button
                          type="button"
                          onClick={() => copyText('cmd', 'python scripts/ainet.py start')}
                          className="p-2 rounded-xl liquid-control-pill ink-primary cursor-pointer"
                          title="Copy command"
                        >
                          {copiedId === 'cmd' ? <Check className="w-4 h-4 text-emerald-500" /> : <Copy className="w-4 h-4" />}
                        </button>
                      </div>
                    </div>
                  </div>

                  {/* Quick Inline Pair Form + LAN Rescan */}
                  <div className="rounded-2xl p-4 glass-liquid border border-[var(--surface-border-subtle)] space-y-3">
                    <div className="flex items-center justify-between gap-2 flex-wrap">
                      <h4 className="text-xs font-display font-extrabold ink-primary uppercase tracking-wider">
                        {isBg ? 'Свържете друг компютър в мрежата' : 'Pair a PC Right Here'}
                      </h4>
                      {onRescanMdns && (
                        <button
                          type="button"
                          onClick={() => {
                            triggerHapticFeedback('light');
                            onRescanMdns();
                          }}
                          className="px-3 py-1 rounded-full liquid-control-pill text-[11px] font-semibold ink-primary flex items-center gap-1.5 cursor-pointer"
                        >
                          <Wifi className="w-3.5 h-3.5 text-[var(--theme-accent)]" />
                          <span>{isBg ? 'Сканирай Wi-Fi (mDNS)' : 'Scan Wi-Fi (mDNS)'}</span>
                        </button>
                      )}
                    </div>

                    <div className="grid grid-cols-1 sm:grid-cols-12 gap-2">
                      <input
                        type="text"
                        value={pairIp}
                        onChange={(e) => setPairIp(e.target.value)}
                        placeholder={isBg ? 'IP адрес (напр. 192.168.1.50)' : 'PC IP (e.g. 192.168.1.50)'}
                        className="sm:col-span-5 px-3 py-2 rounded-xl liquid-input text-xs font-mono ink-primary"
                      />
                      <input
                        type="text"
                        value={pairPort}
                        onChange={(e) => setPairPort(e.target.value)}
                        placeholder="8765"
                        className="sm:col-span-2 px-3 py-2 rounded-xl liquid-input text-xs font-mono ink-primary"
                      />
                      <input
                        type="text"
                        value={pairPin}
                        onChange={(e) => setPairPin(e.target.value)}
                        placeholder={isBg ? '6-цифрен PIN' : '6-digit PIN'}
                        className="sm:col-span-3 px-3 py-2 rounded-xl liquid-input text-xs font-mono ink-primary"
                      />
                      <button
                        type="button"
                        disabled={isPairing}
                        onClick={() => handleQuickPairSubmit()}
                        className="sm:col-span-2 px-3 py-2 rounded-xl liquid-hero-btn preserve-white text-xs font-bold cursor-pointer disabled:opacity-50"
                      >
                        {isPairing ? '...' : isBg ? 'Свържи' : 'Pair'}
                      </button>
                    </div>

                    {pairStatus && (
                      <div
                        className={`text-xs font-semibold flex items-center gap-1.5 ${
                          pairStatus.ok
                            ? 'text-emerald-700 dark:text-emerald-300'
                            : 'text-rose-600 dark:text-rose-400'
                        }`}
                      >
                        {pairStatus.ok ? <CheckCircle2 className="w-4 h-4" /> : <AlertCircle className="w-4 h-4" />}
                        <span>{pairStatus.msg}</span>
                      </div>
                    )}

                    {hasPairedHost && (
                      <div className="text-xs text-emerald-700 dark:text-emerald-300 font-semibold flex items-center gap-1.5">
                        <CheckCircle2 className="w-4 h-4" />
                        <span>
                          {isBg
                            ? `Свързани компютри: ${hosts.length}`
                            : `${hosts.length} PC(s) already in your Fleet (${hosts.filter((h) => h.isOnline).length} online)`}
                        </span>
                      </div>
                    )}
                  </div>
                </>
              )}

              {/* STEP 2: PHONE & QR SETUP */}
              {step === 2 && (
                <div className="grid grid-cols-1 md:grid-cols-12 gap-4 items-start">
                  <div className="md:col-span-5 rounded-2xl p-4 glass-liquid border border-[var(--surface-border-subtle)] flex flex-col items-center space-y-3">
                    <div className="grid grid-cols-2 gap-1.5 w-full p-1 rounded-xl glass-liquid-subtle border border-[var(--surface-border-subtle)]">
                      <button
                        type="button"
                        onClick={() => setQrTab('android')}
                        className={`py-1.5 px-2 rounded-lg text-[11px] font-bold transition cursor-pointer ${
                          qrTab === 'android'
                            ? 'liquid-hero-btn preserve-white'
                            : 'ink-secondary hover:ink-primary'
                        }`}
                      >
                        {isBg ? 'Android Приложение' : 'Android App QR'}
                      </button>
                      <button
                        type="button"
                        onClick={() => setQrTab('pwa')}
                        className={`py-1.5 px-2 rounded-lg text-[11px] font-bold transition cursor-pointer ${
                          qrTab === 'pwa'
                            ? 'liquid-hero-btn preserve-white'
                            : 'ink-secondary hover:ink-primary'
                        }`}
                      >
                        {isBg ? 'Браузър на телефон' : 'Phone Web Console'}
                      </button>
                    </div>

                    <div className="bg-white p-3 rounded-2xl shadow-md">
                      {qrDataUrl ? (
                        <img
                          src={qrDataUrl}
                          alt="Quick Pairing QR Code"
                          className="w-44 h-44 object-contain"
                        />
                      ) : (
                        <div className="w-44 h-44 flex items-center justify-center text-xs text-slate-500">
                          Generating QR...
                        </div>
                      )}
                    </div>

                    <p className="text-[11px] ink-secondary text-center leading-snug">
                      {qrTab === 'android'
                        ? isBg
                          ? 'Отворете AI NetController на телефона -> Добави PC -> Сканирай QR.'
                          : 'Open AI NetController on Android -> Add PC -> Scan QR to auto-fill IP, Port & PIN.'
                        : isBg
                        ? 'Сканирайте с камерата на iPhone/Android, за да отворите тази конзола директно.'
                        : 'Scan with your phone camera to open this exact Web Console over your Wi-Fi.'}
                    </p>
                  </div>

                  <div className="md:col-span-7 space-y-3">
                    <div className="rounded-2xl p-4 glass-liquid border border-[var(--surface-border-subtle)] space-y-2.5">
                      <h4 className="text-sm font-display font-bold ink-primary">
                        {isBg ? 'Инсталирайте Android приложението' : 'Install Android Mobile Controller'}
                      </h4>
                      <p className="text-xs ink-secondary">
                        {isBg
                          ? 'Управлявайте мишката с жестове, клавиатура, глас, скрийнстрийм и AI директно от телефона.'
                          : 'Trackpad gestures, 60 FPS live screen view, quick macros, and full AI Companion on the go.'}
                      </p>
                      <a
                        href={APK_ARM64_URL}
                        download={APK_ARM64_FILENAME}
                        className="inline-flex items-center gap-2 px-4 py-2.5 rounded-xl liquid-hero-btn preserve-white text-xs font-bold"
                      >
                        <Download className="w-4 h-4" />
                        <span>{isBg ? `Свали ${APK_ARM64_FILENAME}` : `Download ${APK_ARM64_FILENAME}`}</span>
                      </a>
                    </div>

                    <div className="rounded-2xl p-4 glass-liquid border border-[var(--surface-border-subtle)] space-y-2">
                      <div className="text-xs font-display font-bold ink-primary">
                        {isBg ? 'Ръчни данни за свързване' : 'Manual Quick Details'}
                      </div>
                      <div className="flex items-center justify-between gap-2 text-xs py-1 border-b border-[var(--surface-border-subtle)]">
                        <span className="ink-muted">LAN IP & Port</span>
                        <div className="flex items-center gap-1.5 font-mono ink-primary">
                          <span>{setupInfo?.lanIp || window.location.hostname}:{setupInfo?.daemonPort || 8765}</span>
                          <button
                            type="button"
                            onClick={() =>
                              copyText('lan', `${setupInfo?.lanIp || window.location.hostname}:${setupInfo?.daemonPort || 8765}`)
                            }
                            className="p-1 rounded-lg hover:bg-[var(--surface-pill-hover)] cursor-pointer"
                          >
                            {copiedId === 'lan' ? <Check className="w-3.5 h-3.5 text-emerald-500" /> : <Copy className="w-3.5 h-3.5" />}
                          </button>
                        </div>
                      </div>
                      <div className="flex items-center justify-between gap-2 text-xs py-1">
                        <span className="ink-muted">{isBg ? 'Активен PIN код' : 'Live 6-Digit PIN'}</span>
                        <div className="flex items-center gap-1.5 font-mono ink-primary">
                          <span>{setupInfo?.daemonPin || (isBg ? 'Вижте прозореца на PC агента' : 'Shown in PC Agent window')}</span>
                          {setupInfo?.daemonPin && (
                            <button
                              type="button"
                              onClick={() => copyText('pin', setupInfo.daemonPin || '')}
                              className="p-1 rounded-lg hover:bg-[var(--surface-pill-hover)] cursor-pointer"
                            >
                              {copiedId === 'pin' ? <Check className="w-3.5 h-3.5 text-emerald-500" /> : <Copy className="w-3.5 h-3.5" />}
                            </button>
                          )}
                        </div>
                      </div>
                      {onOpenQuickSetup && (
                        <button
                          type="button"
                          onClick={() => {
                            onClose();
                            onOpenQuickSetup();
                          }}
                          className="text-[11px] font-semibold text-[var(--theme-accent)] hover:underline flex items-center gap-1 pt-1 cursor-pointer"
                        >
                          <span>{isBg ? 'Отвори подробната страница за сдвояване' : 'Open Full Quick-Setup & IP Switcher'}</span>
                          <ExternalLink className="w-3 h-3" />
                        </button>
                      )}
                    </div>
                  </div>
                </div>
              )}

              {/* STEP 3: AI COMPANION SETUP */}
              {step === 3 && (
                <>
                  <div className="rounded-2xl p-4 glass-liquid border border-[var(--surface-border-subtle)] space-y-3">
                    <div className="flex items-center justify-between gap-2 flex-wrap">
                      <div>
                        <h4 className="text-sm font-display font-bold ink-primary flex items-center gap-2">
                          <KeyRound className="w-4 h-4 text-[var(--theme-accent)]" />
                          <span>{isBg ? 'Вариант A: Добавете собствен API ключ' : 'Option A: Bring Your Own API Key'}</span>
                        </h4>
                        <p className="text-xs ink-secondary">
                          {isBg
                            ? 'Ключовете се съхраняват шифрирано само на вашето устройство.'
                            : 'Keys stay encrypted on your own controller — never sent anywhere except your chosen AI.'}
                        </p>
                      </div>
                      {hasAiReady && (
                        <span className="px-2.5 py-0.5 rounded-full text-[11px] font-bold bg-emerald-500/15 text-emerald-700 dark:text-emerald-300 border border-emerald-500/30">
                          {isBg ? '✓ AI е готов' : '✓ AI Configured'}
                        </span>
                      )}
                    </div>

                    <div className="grid grid-cols-3 gap-2">
                      {(['gemini', 'openai', 'anthropic'] as const).map((p) => {
                        const configured = aiProviders.some((item) => item.id === p && item.hasApiKey);
                        return (
                          <button
                            key={p}
                            type="button"
                            onClick={() => setAiProvId(p)}
                            className={`py-2 px-3 rounded-xl text-xs font-bold border flex items-center justify-center gap-1.5 transition cursor-pointer ${
                              aiProvId === p
                                ? 'bg-[var(--theme-accent)]/18 border-[var(--theme-accent)] text-[var(--theme-accent)]'
                                : 'glass-liquid-subtle border-[var(--surface-border-subtle)] ink-secondary hover:ink-primary'
                            }`}
                          >
                            <span className="capitalize">{p}</span>
                            {configured && <CheckCircle2 className="w-3.5 h-3.5 text-emerald-500" />}
                          </button>
                        );
                      })}
                    </div>

                    <div className="flex items-center gap-2">
                      <input
                        type="password"
                        value={aiApiKey}
                        onChange={(e) => setAiApiKey(e.target.value)}
                        placeholder={
                          aiProvId === 'gemini'
                            ? 'AIza...'
                            : aiProvId === 'openai'
                            ? 'sk-...'
                            : 'sk-ant-...'
                        }
                        className="flex-1 px-3 py-2 rounded-xl liquid-input text-xs font-mono ink-primary"
                      />
                      <button
                        type="button"
                        disabled={isSavingAi}
                        onClick={handleSaveAiKey}
                        className="px-4 py-2 rounded-xl liquid-hero-btn preserve-white text-xs font-bold cursor-pointer disabled:opacity-50"
                      >
                        {isSavingAi ? '...' : isBg ? 'Запази ключ' : 'Save & Encrypt'}
                      </button>
                    </div>
                  </div>

                  {/* Option B: Free Open-Source / Self-Hosted */}
                  <div className="rounded-2xl p-4 glass-liquid border border-[var(--surface-border-subtle)] flex items-center justify-between gap-3 flex-wrap">
                    <div className="space-y-1 max-w-md">
                      <h4 className="text-sm font-display font-bold ink-primary flex items-center gap-2">
                        <Cpu className="w-4 h-4 text-emerald-500" />
                        <span>{isBg ? 'Вариант B: Безплатен локален AI (Ollama / LM Studio)' : 'Option B: Free Self-Hosted AI (Ollama / LM Studio)'}</span>
                      </h4>
                      <p className="text-xs ink-secondary">
                        {isBg
                          ? 'Без API ключ и без месечна такса. Натиснете, за да проверим дали Ollama или LM Studio работят на този компютър или в мрежата.'
                          : 'Zero API fees. Scan locally or across paired PCs for running Ollama or LM Studio models — or skip this and use free open-source presets.'}
                      </p>
                    </div>
                    <button
                      type="button"
                      disabled={isScanningAi}
                      onClick={handleScanLocalAi}
                      className="px-4 py-2 rounded-xl liquid-control-pill text-xs font-bold ink-primary flex items-center gap-2 cursor-pointer disabled:opacity-50"
                    >
                      <RefreshCw className={`w-3.5 h-3.5 ${isScanningAi ? 'animate-spin' : ''}`} />
                      <span>{isBg ? 'Открий локален AI' : 'Detect Local AI'}</span>
                    </button>
                  </div>

                  {/* Autonomy Preset */}
                  <div className="rounded-2xl p-4 glass-liquid border border-[var(--surface-border-subtle)] space-y-2">
                    <div className="text-xs font-display font-bold ink-primary">
                      {isBg ? 'Как да действа AI спътникът?' : 'Safety Preference (Change anytime in AI tab)'}
                    </div>
                    <div className="grid grid-cols-1 sm:grid-cols-2 gap-2">
                      <button
                        type="button"
                        onClick={() => setAiAutonomy('confirm')}
                        className={`p-3 rounded-xl border text-left transition cursor-pointer ${
                          aiAutonomy === 'confirm'
                            ? 'bg-emerald-500/12 border-emerald-500/45 ink-primary'
                            : 'glass-liquid-subtle border-[var(--surface-border-subtle)] ink-secondary'
                        }`}
                      >
                        <div className="text-xs font-bold flex items-center gap-1.5">
                          <ShieldCheck className="w-3.5 h-3.5 text-emerald-500" />
                          <span>{isBg ? 'Питай преди изпълнение (Препоръчано)' : 'Ask Before Acting (Recommended)'}</span>
                        </div>
                        <p className="text-[11px] ink-muted mt-0.5">
                          {isBg ? 'Виждате командата и потвърждавате с 1 клик.' : 'Shows planned actions first with a 1-tap Approve button.'}
                        </p>
                      </button>
                      <button
                        type="button"
                        onClick={() => setAiAutonomy('auto')}
                        className={`p-3 rounded-xl border text-left transition cursor-pointer ${
                          aiAutonomy === 'auto'
                            ? 'bg-amber-500/12 border-amber-500/45 ink-primary'
                            : 'glass-liquid-subtle border-[var(--surface-border-subtle)] ink-secondary'
                        }`}
                      >
                        <div className="text-xs font-bold flex items-center gap-1.5">
                          <Sparkles className="w-3.5 h-3.5 text-amber-500" />
                          <span>{isBg ? 'Бързо изпълнение' : 'Autonomous Safe Commands'}</span>
                        </div>
                        <p className="text-[11px] ink-muted mt-0.5">
                          {isBg ? 'Опасните системни команди пак изискват вашето разрешение.' : 'High-risk system commands still require approval.'}
                        </p>
                      </button>
                    </div>
                  </div>

                  {aiStatus && (
                    <div
                      className={`text-xs font-semibold flex items-center gap-1.5 ${
                        aiStatus.ok
                          ? 'text-emerald-700 dark:text-emerald-300'
                          : 'text-amber-700 dark:text-amber-300'
                      }`}
                    >
                      {aiStatus.ok ? <CheckCircle2 className="w-4 h-4" /> : <AlertCircle className="w-4 h-4" />}
                      <span>{aiStatus.msg}</span>
                    </div>
                  )}
                </>
              )}

              {/* STEP 4: APP TOUR & MULTI-PC + PER-PC MEMORY */}
              {step === 4 && (
                <>
                  <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                    {[
                      {
                        icon: LayoutGrid,
                        title: isBg ? '1. Флот (Fleet)' : '1. Fleet Dashboard',
                        desc: isBg
                          ? 'Виждате всички компютри, CPU/RAM на живо, събуждане (Wake-on-LAN) и бързо отваряне на екран.'
                          : 'All paired PCs at a glance: live CPU/RAM cards, 1-tap Wake-on-LAN, Screen Stream, and Terminal.',
                      },
                      {
                        icon: Bot,
                        title: isBg ? '2. AI Спътник (AI Companion)' : '2. AI Companion',
                        desc: isBg
                          ? 'Пишете на естествен език: „Отвори браузъра“ или „Почисти кеша“ с избор на 1, няколко или ВСИЧКИ компютри.'
                          : 'Ask AI in plain English to control 1 PC, a custom selection, or Broadcast to ALL PCs at once.',
                      },
                      {
                        icon: Activity,
                        title: isBg ? '3. Топология (Topology)' : '3. Live Topology',
                        desc: isBg
                          ? 'Интерактивна карта на мрежата между контролера, рутера и всеки свързан компютър.'
                          : 'Visual map showing live latency and connection health across every PC in your home or studio.',
                      },
                      {
                        icon: Settings,
                        title: isBg ? '4. Настройки (Settings)' : '4. Settings & Security',
                        desc: isBg
                          ? 'Теми, език, графици за Wake-on-LAN, журнал на командите и сигурност.'
                          : 'Appearance, Wake-on-LAN schedules, command audit history, and security controls.',
                      },
                    ].map((card) => {
                      const CardIcon = card.icon;
                      return (
                        <div
                          key={card.title}
                          className="rounded-2xl p-3.5 glass-liquid border border-[var(--surface-border-subtle)] space-y-1.5"
                        >
                          <div className="text-xs font-display font-extrabold ink-primary flex items-center gap-2">
                            <CardIcon className="w-4 h-4 text-[var(--theme-accent)] shrink-0" />
                            <span>{card.title}</span>
                          </div>
                          <p className="text-xs ink-secondary leading-relaxed">{card.desc}</p>
                        </div>
                      );
                    })}
                  </div>

                  {/* Multi-PC Scopes + Per-PC Memory Example */}
                  <div className="rounded-2xl p-4 glass-liquid border border-[var(--surface-border-subtle)] space-y-2.5">
                    <div className="text-xs font-display font-extrabold ink-primary flex items-center gap-2">
                      <Database className="w-4 h-4 text-violet-500" />
                      <span>
                        {isBg
                          ? 'Суперсилата на AI: Обхват + Индивидуална памет на всяко PC'
                          : 'AI Superpowers: Target Scopes + Per-PC Memory'}
                      </span>
                    </div>
                    <p className="text-xs ink-secondary leading-relaxed">
                      {isBg
                        ? '• Пример за памет: На Главния компютър кажете „Винаги отваряй Zen Browser по подразбиране“, а на Лаптопа — „Използвай Chrome“. Когато просто кажете „Отвори браузъра“, всеки компютър ще отвори правилния браузър автоматично!'
                        : '• Persistent Per-PC Memory Example: Tell the AI "On Desktop-PC, my default browser is Zen Browser" and "On Laptop, use Firefox". Next time you say "Open my browser" across both PCs, each machine opens its own remembered browser!' }
                    </p>
                    <div className="flex flex-wrap gap-1.5 pt-1 text-[11px] font-mono">
                      <span className="px-2.5 py-1 rounded-full bg-emerald-500/12 text-emerald-700 dark:text-emerald-300 border border-emerald-500/30">
                        All PCs (Broadcast)
                      </span>
                      <span className="px-2.5 py-1 rounded-full bg-cyan-500/12 text-cyan-700 dark:text-cyan-300 border border-cyan-500/30">
                        Selected Subset
                      </span>
                      <span className="px-2.5 py-1 rounded-full bg-violet-500/12 text-violet-700 dark:text-violet-300 border border-violet-500/30">
                        Single PC
                      </span>
                      <span className="px-2.5 py-1 rounded-full glass-liquid-subtle ink-secondary border border-[var(--surface-border-subtle)] flex items-center gap-1">
                        <MonitorPlay className="w-3 h-3" />
                        <span>Screen Vision</span>
                      </span>
                      <span className="px-2.5 py-1 rounded-full glass-liquid-subtle ink-secondary border border-[var(--surface-border-subtle)] flex items-center gap-1">
                        <Terminal className="w-3 h-3" />
                        <span>Smart Shell</span>
                      </span>
                    </div>
                  </div>
                </>
              )}

              {/* STEP 5: LIVE READINESS CHECKLIST & LAUNCH */}
              {step === 5 && (
                <>
                  <div className="rounded-2xl p-4 sm:p-5 glass-liquid border border-[var(--surface-border-subtle)] space-y-3">
                    <h3 className="text-base font-display font-extrabold ink-primary">
                      {isBg ? 'Моментна проверка на готовността' : 'Live Setup Readiness Checklist'}
                    </h3>

                    <div className="space-y-2">
                      {[
                        {
                          done: isConnected || Boolean(setupInfo?.daemonRunning) || hasPairedHost,
                          title: isBg ? 'Сървърът за управление работи' : 'Web Control Console Active',
                          hint: setupInfo?.webUrl || window.location.origin,
                        },
                        {
                          done: hasPairedHost,
                          title: isBg ? 'Поне 1 компютър е добавен във флота' : 'At Least 1 PC Paired in Fleet',
                          hint: hasPairedHost
                            ? isBg
                              ? `${hosts.length} компютър(а) добавени (${hasOnlineHost ? 'има онлайн' : 'офлайн/WoL'})`
                              : `${hosts.length} PC(s) paired`
                            : isBg
                            ? 'Можете да се върнете на стъпка 2 или да добавите от бутона "+ Добави PC".'
                            : 'Optional now — jump back to Step 2 or click "+ Add PC" on Fleet anytime.',
                        },
                        {
                          done: hasAiReady,
                          title: isBg ? 'AI доставчик или локален модел е конфигуриран' : 'AI Provider or Local Ollama Ready',
                          hint: hasAiReady
                            ? isBg
                              ? 'AI спътникът е готов за команди.'
                              : 'Ready for multi-PC commands & per-PC memory.'
                            : isBg
                            ? 'Можете да добавите ключ по всяко време в раздел „AI Спътник“.'
                            : 'Free built-in / self-hosted models work out of the box; add keys anytime in AI tab.',
                        },
                      ].map((row) => (
                        <div
                          key={row.title}
                          className={`rounded-xl p-3 border flex items-start gap-3 ${
                            row.done
                              ? 'bg-emerald-500/10 border-emerald-500/35'
                              : 'glass-liquid-subtle border-[var(--surface-border-subtle)]'
                          }`}
                        >
                          <div
                            className={`w-6 h-6 rounded-full flex items-center justify-center shrink-0 mt-0.5 ${
                              row.done
                                ? 'bg-emerald-500 text-white'
                                : 'bg-slate-500/20 ink-muted'
                            }`}
                          >
                            <Check className="w-3.5 h-3.5" />
                          </div>
                          <div className="min-w-0">
                            <div className="text-xs font-bold ink-primary">{row.title}</div>
                            <div className="text-[11px] ink-secondary break-all">{row.hint}</div>
                          </div>
                        </div>
                      ))}
                    </div>
                  </div>

                  <label className="flex items-center gap-2.5 text-xs ink-secondary cursor-pointer px-1 select-none">
                    <input
                      type="checkbox"
                      checked={dontShowAgain}
                      onChange={(e) => setDontShowAgain(e.target.checked)}
                      className="rounded accent-[var(--theme-accent)] w-4 h-4"
                    />
                    <span>
                      {isBg
                        ? 'Не показвай този съветник автоматично при следващо отваряне (достъпен е от бутона "Помощ / Тур").'
                        : "Don't auto-open on future launches (you can reopen anytime from Quick Setup / Help)."}
                    </span>
                  </label>
                </>
              )}
            </motion.div>
          </AnimatePresence>
        </div>

        {/* Footer Navigation */}
        <div className="px-5 py-3.5 border-t border-[var(--surface-border-subtle)] glass-liquid-subtle flex items-center justify-between gap-2 flex-wrap shrink-0">
          <button
            type="button"
            onClick={() => {
              if (step > 0) {
                triggerHapticFeedback('light');
                setStep((s) => s - 1);
              } else {
                handleFinish(false);
              }
            }}
            className="px-4 py-2 rounded-full liquid-control-pill text-xs font-bold ink-primary flex items-center gap-1.5 cursor-pointer"
          >
            {step > 0 ? (
              <>
                <ArrowLeft className="w-3.5 h-3.5" />
                <span>{isBg ? 'Назад' : 'Back'}</span>
              </>
            ) : (
              <span>{isBg ? 'Пропусни' : 'Skip Tour'}</span>
            )}
          </button>

          <div className="flex items-center gap-2">
            {step < TOTAL_STEPS - 1 ? (
              <button
                type="button"
                onClick={() => {
                  triggerHapticFeedback('light');
                  setStep((s) => Math.min(TOTAL_STEPS - 1, s + 1));
                }}
                className="px-5 py-2 rounded-full liquid-hero-btn preserve-white text-xs font-bold flex items-center gap-1.5 cursor-pointer"
              >
                <span>{isBg ? 'Напред' : 'Next Step'}</span>
                <ArrowRight className="w-3.5 h-3.5" />
              </button>
            ) : (
              <>
                <button
                  type="button"
                  onClick={() => handleFinish(false)}
                  className="px-4 py-2 rounded-full liquid-control-pill text-xs font-bold ink-primary cursor-pointer"
                >
                  {isBg ? 'Отвори Флота' : 'Go to Fleet'}
                </button>
                {onOpenAiTab && (
                  <button
                    type="button"
                    onClick={() => handleFinish(true)}
                    className="px-5 py-2 rounded-full liquid-hero-btn preserve-white text-xs font-bold flex items-center gap-1.5 cursor-pointer"
                  >
                    <Bot className="w-3.5 h-3.5" />
                    <span>{isBg ? 'Отвори AI Спътник' : 'Open AI Companion'}</span>
                  </button>
                )}
              </>
            )}
          </div>
        </div>
      </motion.div>
    </div>
  );
};
