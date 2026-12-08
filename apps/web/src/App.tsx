import React, { useCallback, useEffect } from 'react';
import { FloatingPillNav } from './components/layout/FloatingPillNav';
import { FleetDashboard } from './components/fleet/FleetDashboard';
import { GlobalErrorBoundary } from './components/layout/GlobalErrorBoundary';
import { initFleetLifecycle, useFleetStore } from './store/fleetStore';
import { initWorkerLifecycle, useWorkerStore } from './store/workerStore';
import { useUIStore, applyAppearanceToDocument } from './store/uiStore';
import {
  buildHostWsUri,
  pairHostWithPin,
  saveAuthToken,
} from './services/securityService';
import { AlertTriangle, KeyRound, ShieldAlert, X } from 'lucide-react';
import { Presence } from './components/ui/Presence';

const ModalManager = React.lazy(() =>
  import('./components/modals/ModalManager').then((module) => ({
    default: module.ModalManager,
  }))
);
const CommandOmnibar = React.lazy(() =>
  import('./components/terminal/CommandOmnibar').then((module) => ({
    default: module.CommandOmnibar,
  }))
);
const HitlApprovalModal = React.lazy(() =>
  import('./components/modals/HitlApprovalModal').then((module) => ({
    default: module.HitlApprovalModal,
  }))
);

const CommandTerminal = React.lazy(() =>
  import('./components/terminal/CommandTerminal').then((module) => ({
    default: module.CommandTerminal,
  }))
);
const AiCompanionTab = React.lazy(() =>
  import('./components/ai/AiCompanionTab').then((module) => ({
    default: module.AiCompanionTab,
  }))
);
const SettingsScreen = React.lazy(() =>
  import('./components/settings/SettingsScreen').then((module) => ({
    default: module.SettingsScreen,
  }))
);

const TabLoadingFallback = () => (
  <div
    className="grid min-h-[280px] flex-1 place-items-center"
    aria-busy="true"
  >
    <div
      className="h-6 w-6 animate-spin rounded-full border-2 border-cyan-400 border-t-transparent"
      aria-hidden="true"
    />
  </div>
);

/** Isolated leaf subscriber for worker alerts so root App never re-renders on worker status changes. */
const WorkerAlertBanners: React.FC<{ language: string }> = React.memo(({ language }) => {
  const unreachableAlert = useWorkerStore((s) => s.unreachableAlert);
  const securityAlert = useWorkerStore((s) => s.securityAlert);

  return (
    <>
      <Presence show={Boolean(unreachableAlert)} exitMs={130}>
        {(isExiting) => (
          <div
            className={`fixed top-[calc(env(safe-area-inset-top,8px)+0.6rem)] left-1/2 -translate-x-1/2 z-[90] w-[calc(100%-1.5rem)] max-w-lg glass-liquid-elevated border border-rose-500/45 rounded-3xl p-3 flex items-center justify-between gap-3 ${
              isExiting ? 'motion-toast-out' : 'motion-toast-in'
            }`}
          >
            <div className="flex items-center gap-2.5 min-w-0">
              <div className="w-7 h-7 rounded-xl squircle-rose flex items-center justify-center shrink-0">
                <AlertTriangle className="w-3.5 h-3.5" />
              </div>
              <div className="text-xs font-medium leading-snug truncate ink-primary">{unreachableAlert?.message}</div>
            </div>
            <button
              onClick={useWorkerStore.getState().clearUnreachableAlert}
              className="w-8 h-8 flex items-center justify-center rounded-full liquid-control-pill shrink-0"
              aria-label={language === 'bg' ? 'Затвори' : 'Close'}
            >
              <X className="w-4 h-4" />
            </button>
          </div>
        )}
      </Presence>

      <Presence show={Boolean(securityAlert)} exitMs={130}>
        {(isExiting) => (
          <div
            className={`fixed top-[calc(env(safe-area-inset-top,8px)+3.8rem)] left-1/2 -translate-x-1/2 z-[95] w-[calc(100%-1.5rem)] max-w-lg glass-liquid-elevated border border-amber-500/50 rounded-3xl p-3 flex items-center justify-between gap-3 ${
              isExiting ? 'motion-toast-out' : 'motion-toast-in'
            }`}
          >
            <div className="flex items-center gap-2.5 min-w-0">
              <div className="w-7 h-7 rounded-xl squircle-amber flex items-center justify-center shrink-0">
                <ShieldAlert className="w-3.5 h-3.5" />
              </div>
              <div className="min-w-0">
                <div className="text-xs font-bold ink-primary truncate">{securityAlert?.title}</div>
                <div className="text-[11px] leading-snug ink-secondary mt-0.5 break-words">{securityAlert?.reason}</div>
              </div>
            </div>
            <button
              onClick={useWorkerStore.getState().clearSecurityAlert}
              className="w-8 h-8 flex items-center justify-center rounded-full liquid-control-pill shrink-0"
              aria-label={language === 'bg' ? 'Затвори' : 'Close'}
            >
              <X className="w-4 h-4" />
            </button>
          </div>
        )}
      </Presence>
    </>
  );
});
WorkerAlertBanners.displayName = 'WorkerAlertBanners';

/** Isolated leaf subscriber for HITL prompts so root App never re-renders on worker ticks. */
const HitlGateOverlay: React.FC = React.memo(() => {
  const activeHitlEvent = useWorkerStore((s) => s.activeHitlEvent);
  if (!activeHitlEvent) return null;
  return (
    <React.Suspense fallback={null}>
      <HitlApprovalModal
        event={activeHitlEvent}
        isOpen={true}
        onDecision={useWorkerStore.getState().resolveHitl}
      />
    </React.Suspense>
  );
});
HitlGateOverlay.displayName = 'HitlGateOverlay';

export default function App() {
  const activeTab = useUIStore((s) => s.activeTab);
  const setActiveTab = useUIStore((s) => s.setActiveTab);
  const activeModal = useUIStore((s) => s.activeModal);
  const openModal = useUIStore((s) => s.openModal);
  const isOmnibarOpen = useUIStore((s) => s.isOmnibarOpen);
  const setOmnibarOpen = useUIStore((s) => s.setOmnibarOpen);
  const language = useUIStore((s) => s.language);
  const themeMode = useUIStore((s) => s.themeMode);
  const accentColor = useUIStore((s) => s.accentColor);
  const fontFamily = useUIStore((s) => s.fontFamily);
  const glassIntensity = useUIStore((s) => s.glassIntensity);
  const ambientMode = useUIStore((s) => s.ambientMode);
  const [lanAuthRequired, setLanAuthRequired] = React.useState(false);
  const [sessionChecked, setSessionChecked] = React.useState(false);
  const [lanAuthInput, setLanAuthInput] = React.useState('');
  const [lanAuthError, setLanAuthError] = React.useState<string | null>(null);
  const [isSubmittingLanAuth, setIsSubmittingLanAuth] = React.useState(false);
  const hasAutoOpenedOnboardingRef = React.useRef(false);

  useEffect(() => {
    document.documentElement.lang = language;
  }, [language]);

  useEffect(() => {
    applyAppearanceToDocument({ themeMode, accentColor, fontFamily, glassIntensity, ambientMode });
  }, [themeMode, accentColor, fontFamily, glassIntensity, ambientMode]);

  // Pause ambient GPU backdrop animations when the browser tab is backgrounded
  useEffect(() => {
    const syncVisibility = () => {
      if (document.hidden) {
        document.documentElement.setAttribute('data-page-hidden', 'true');
      } else {
        document.documentElement.removeAttribute('data-page-hidden');
      }
    };
    syncVisibility();
    document.addEventListener('visibilitychange', syncVisibility);
    return () => {
      document.removeEventListener('visibilitychange', syncVisibility);
      document.documentElement.removeAttribute('data-page-hidden');
    };
  }, []);

  // Pause ambient GPU backdrop animations while the remote stream modal is active
  useEffect(() => {
    if (activeModal === 'screen') {
      document.documentElement.setAttribute('data-stream-active', 'true');
    } else {
      document.documentElement.removeAttribute('data-stream-active');
    }
    return () => {
      document.documentElement.removeAttribute('data-stream-active');
    };
  }, [activeModal]);

  // Headless initialization of Fleet persistence/schedules and Web Worker transport (zero root re-render)
  useEffect(() => {
    const stopFleet = initFleetLifecycle();
    const stopWorker = initWorkerLifecycle();
    return () => {
      stopWorker();
      stopFleet();
    };
  }, []);

  // Allow Escape key to dismiss the LAN Session Sign-In modal
  useEffect(() => {
    if (!lanAuthRequired) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        setLanAuthRequired(false);
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [lanAuthRequired]);

  const handleInspectWol = useCallback(
    (dev: any) => openModal('wol', { device: dev, tab: 'direct' }),
    [openModal]
  );

  const handleOpenMemory = useCallback(() => openModal('memory'), [openModal]);
  const handleOpenCode = useCallback(() => openModal('code'), [openModal]);
  const handleOpenWs = useCallback(() => openModal('wsConfig'), [openModal]);
  const handleOpenTerminal = useCallback(() => setActiveTab('terminal'), [setActiveTab]);
  const handleOpenUpdate = useCallback(() => openModal('update'), [openModal]);
  const handleOpenWolScheduler = useCallback(() => openModal('wol', { tab: 'schedules' }), [openModal]);

  const [qolToast, setQolToast] = React.useState<string | null>(null);
  const triggerToast = useCallback((msg: string) => {
    setQolToast(msg);
  }, []);

  useEffect(() => {
    if (!qolToast) return;
    const id = setTimeout(() => setQolToast(null), 2400);
    return () => clearTimeout(id);
  }, [qolToast]);

  // Zero-Typing URL Auto-Pairing (QR Scan on Phone, reading secrets from URL # fragment first)
  useEffect(() => {
    let cancelled = false;
    try {
      const searchParams = new URLSearchParams(window.location.search);
      const rawHash = window.location.hash.startsWith('#') ? window.location.hash.slice(1) : '';
      const hashParams = new URLSearchParams(rawHash);
      const getParam = (key: string) => hashParams.get(key) || searchParams.get(key);

      const pairIp = getParam('pair_ip');
      const setupFlag = getParam('setup');
      const tourFlag = getParam('tour') || getParam('onboarding');

      if (pairIp) {
        const parsedPort = Number(getParam('pair_port') || '8765');
        const pairPort = Number.isInteger(parsedPort) && parsedPort >= 1 && parsedPort <= 65535 ? parsedPort : 8765;
        const pairName = getParam('pair_name') || `PC-${pairIp.split('.').pop() || 'HOST'}`;
        const pairMac = getParam('pair_mac') || '';
        const pairOs = getParam('pair_os') === 'linux' ? 'linux' : 'windows';
        const pairToken = getParam('pair_token') || getParam('token');
        const pairPin = getParam('pair_pin') || getParam('pin');
        const wsUri = buildHostWsUri(pairIp, pairPort);

        useFleetStore.getState().addCustomHost({
          id: pairName.toUpperCase().replace(/[^A-Z0-9-]/g, '-'),
          name: pairName,
          ip: pairIp,
          mac: pairMac,
          port: pairPort,
          os: pairOs,
          deviceType: 'pc',
          isOnline: false,
          lastSeen: 'Pairing...',
          tags: ['QR-Paired', `Port-${pairPort}`],
        });
        const workerActions = useWorkerStore.getState();
        workerActions.setWsUrl(wsUri);
        if (pairToken) {
          saveAuthToken(pairToken, wsUri);
          workerActions.connect(wsUri);
          fetch('/api/auth/session', {
            method: 'POST',
            credentials: 'include',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ token: pairToken }),
          })
            .then((r) => {
              if (!cancelled && r.ok) setLanAuthRequired(false);
            })
            .catch(() => {});
          triggerToast(
            language === 'bg'
              ? `✓ Свързване с ${pairName} (${pairIp})`
              : `✓ Connecting to ${pairName} (${pairIp})`
          );
        } else if (pairPin) {
          fetch('/api/auth/session', {
            method: 'POST',
            credentials: 'include',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ pin: pairPin }),
          })
            .then((r) => {
              if (!cancelled && r.ok) setLanAuthRequired(false);
            })
            .catch(() => {});
          void pairHostWithPin(wsUri, pairPin).then((tok) => {
            if (cancelled) return;
            if (tok) {
              useWorkerStore.getState().connect(wsUri);
              triggerToast(
                language === 'bg'
                  ? `✓ Автоматично сдвоен с ${pairName} (${pairIp})`
                  : `✓ Automatically paired with ${pairName} (${pairIp})`
              );
            } else {
              triggerToast(
                language === 'bg'
                  ? `Неуспешно сдвояване с ${pairName} — проверете PIN кода или хост агента.`
                  : `PIN pairing failed for ${pairName} — check PIN or host agent.`
              );
            }
          });
        } else {
          workerActions.connect(wsUri);
          triggerToast(
            language === 'bg'
              ? `Свързване с ${pairName} (${pairIp})...`
              : `Connecting to ${pairName} (${pairIp})...`
          );
        }
        window.history.replaceState({}, document.title, window.location.pathname);
      } else if (setupFlag === '1' || setupFlag === 'true') {
        openModal('quickSetup');
        window.history.replaceState({}, document.title, window.location.pathname);
      } else if (tourFlag === '1' || tourFlag === 'true') {
        openModal('onboarding');
        window.history.replaceState({}, document.title, window.location.pathname);
      }
    } catch {
      // Ignore URL parsing errors
    }
    return () => {
      cancelled = true;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  const hydrateAfterAuth = useCallback(
    (signal?: AbortSignal) => {
      fetch('/api/settings', { credentials: 'include', signal })
        .then((res) => (res.ok ? res.json() : null))
        .then((data) => {
          if (signal?.aborted) return;
          if (data?.settings) {
            useUIStore.getState().hydrateSecuritySettings(data.settings);
          }
          const autoDiscovery =
            typeof data?.settings?.isAutoDiscovery === 'boolean'
              ? data.settings.isAutoDiscovery
              : useUIStore.getState().isAutoDiscovery;
          if (autoDiscovery) {
            void useFleetStore.getState().scanMdns();
          }
        })
        .catch(() => {
          if (!signal?.aborted && useUIStore.getState().isAutoDiscovery) {
            void useFleetStore.getState().scanMdns();
          }
        });
    },
    []
  );

  // Verify Control Server session & hydrate persisted security/automation settings on startup
  useEffect(() => {
    const controller = new AbortController();
    fetch('/api/auth/session', { credentials: 'include', signal: controller.signal })
      .then((res) => (res.ok ? res.json() : null))
      .then((sessionData) => {
        if (controller.signal.aborted) return;
        if (sessionData && sessionData.authenticated === false) {
          setLanAuthRequired(true);
          return;
        }
        setLanAuthRequired(false);
        hydrateAfterAuth(controller.signal);
      })
      .catch(() => {
        if (!controller.signal.aborted) {
          hydrateAfterAuth(controller.signal);
        }
      })
      .finally(() => {
        if (!controller.signal.aborted) {
          setSessionChecked(true);
        }
      });
    return () => controller.abort();
  }, [hydrateAfterAuth]);

  // Auto-open the Guided Onboarding Wizard on genuine first launch once session check settles
  useEffect(() => {
    if (!sessionChecked || lanAuthRequired || hasAutoOpenedOnboardingRef.current) return;
    hasAutoOpenedOnboardingRef.current = true;
    const state = useUIStore.getState();
    const search = window.location.search + window.location.hash;
    const hasDeepLink =
      search.includes('pair_ip=') || search.includes('setup=') || search.includes('tour=');
    if (!state.hasCompletedOnboarding && state.activeModal === 'none' && !hasDeepLink) {
      openModal('onboarding');
    }
  }, [sessionChecked, lanAuthRequired, openModal]);

  const handleSubmitLanAuth = async (e: React.FormEvent) => {
    e.preventDefault();
    const raw = lanAuthInput.trim();
    if (!raw || isSubmittingLanAuth) return;
    setIsSubmittingLanAuth(true);
    setLanAuthError(null);
    const isSixDigitPin = /^\d{6}$/.test(raw);
    try {
      const res = await fetch('/api/auth/session', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(isSixDigitPin ? { pin: raw } : { token: raw }),
      });
      const data = await res.json().catch(() => ({}));
      if (res.ok && data?.authenticated) {
        setLanAuthRequired(false);
        setLanAuthInput('');
        triggerToast(
          language === 'bg' ? '✓ Сесията е удостоверена' : '✓ Session authenticated'
        );
        hydrateAfterAuth();
      } else {
        setLanAuthError(
          data?.error ||
            (language === 'bg'
              ? 'Невалиден 6-цифрен PIN или ключ за достъп.'
              : 'Invalid 6-digit PIN or control secret.')
        );
      }
    } catch {
      setLanAuthError(
        language === 'bg'
          ? 'Няма връзка с контролния сървър.'
          : 'Unable to reach control server.'
      );
    } finally {
      setIsSubmittingLanAuth(false);
    }
  };

  // Global QoL Keyboard Shortcuts (Cmd/Ctrl+K Omnibar, 1-4 Tabs, R Rescan, / Omnibar)
  useEffect(() => {
    const handleGlobalKeyDown = (e: KeyboardEvent) => {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        setOmnibarOpen(!isOmnibarOpen);
        return;
      }

      const target = e.target as HTMLElement | null;
      const isEditable =
        target &&
        (target.tagName === 'INPUT' ||
          target.tagName === 'TEXTAREA' ||
          target.tagName === 'SELECT' ||
          target.isContentEditable);

      if (isEditable || e.metaKey || e.ctrlKey) return;

      if (e.key === '1') {
        e.preventDefault();
        setActiveTab('fleet');
      } else if (e.key === '2') {
        e.preventDefault();
        setActiveTab('terminal');
      } else if (e.key === '3') {
        e.preventDefault();
        setActiveTab('chat');
      } else if (e.key === '4') {
        e.preventDefault();
        setActiveTab('settings');
      } else if (e.key.toLowerCase() === 'r' && !e.shiftKey && !e.altKey) {
        e.preventDefault();
        void useFleetStore.getState().scanMdns();
        triggerToast(language === 'bg' ? 'Сканиране на локалната мрежа...' : 'Scanning local network...');
      } else if (e.key === '?' || (e.key === '/' && e.shiftKey)) {
        e.preventDefault();
        useUIStore.getState().openModal('shortcuts');
      } else if (e.key === '/' && !isOmnibarOpen && !e.shiftKey) {
        e.preventDefault();
        setOmnibarOpen(true);
      }
    };

    window.addEventListener('keydown', handleGlobalKeyDown);
    return () => window.removeEventListener('keydown', handleGlobalKeyDown);
  }, [setActiveTab, isOmnibarOpen, setOmnibarOpen, language, triggerToast]);

  return (
    <GlobalErrorBoundary>
      <div
        className="h-[100dvh] w-full max-w-full ink-primary flex flex-col font-sans selection:bg-cyan-500/30 relative overflow-hidden"
        style={{ background: 'var(--canvas-gradient)' }}
      >
        {/* 120Hz Hardware-Accelerated Energetic Shifting Aurora & Liquid Backdrop Canvas */}
        {ambientMode !== 'minimal' && (
          <div
            className="fixed inset-0 pointer-events-none z-0 overflow-hidden select-none"
            style={{ contain: 'strict' }}
            aria-hidden="true"
          >
            {ambientMode === 'fluid' && (
              <>
                <div
                  className="fluid-vortex-layer absolute top-1/2 left-1/2 w-[150vmax] h-[150vmax] rounded-full opacity-55"
                  style={{
                    background:
                      'conic-gradient(from 0deg at 50% 50%, var(--aurora-orb-1) 0deg, transparent 85deg, var(--aurora-orb-2) 170deg, transparent 255deg, var(--aurora-orb-3) 340deg, var(--aurora-orb-1) 360deg)',
                  }}
                />
                <div
                  className="fluid-blob-1 absolute -top-[22%] -left-[18%] w-[92vw] h-[86vh] rounded-full"
                  style={{
                    background:
                      'radial-gradient(ellipse closest-side at 50% 50%, var(--aurora-orb-1) 0%, var(--aurora-orb-2) 48%, transparent 100%)',
                  }}
                />
                <div
                  className="fluid-blob-2 absolute top-[8%] -right-[20%] w-[90vw] h-[88vh] rounded-full"
                  style={{
                    background:
                      'radial-gradient(ellipse closest-side at 50% 50%, var(--aurora-orb-2) 0%, var(--aurora-orb-3) 48%, transparent 100%)',
                  }}
                />
                <div
                  className="fluid-blob-3 absolute -bottom-[24%] left-[4%] w-[96vw] h-[84vh] rounded-full"
                  style={{
                    background:
                      'radial-gradient(ellipse closest-side at 50% 50%, var(--aurora-orb-3) 0%, var(--aurora-orb-4) 46%, transparent 100%)',
                  }}
                />
              </>
            )}

            {ambientMode === 'aurora' && (
              <>
                <div
                  className="aurora-ribbon-1 absolute -top-[24%] -left-[20%] w-[144%] h-[78%] rounded-full"
                  style={{
                    background:
                      'radial-gradient(ellipse closest-side at 50% 50%, var(--aurora-orb-1) 0%, var(--aurora-orb-2) 50%, transparent 100%)',
                  }}
                />
                <div
                  className="aurora-ribbon-2 absolute -bottom-[26%] -right-[20%] w-[144%] h-[80%] rounded-full"
                  style={{
                    background:
                      'radial-gradient(ellipse closest-side at 50% 50%, var(--aurora-orb-3) 0%, var(--aurora-orb-1) 48%, transparent 100%)',
                  }}
                />
                <div
                  className="aurora-ribbon-3 absolute top-[14%] left-[10%] w-[84vw] h-[76vh] rounded-full"
                  style={{
                    background:
                      'radial-gradient(ellipse closest-side at 50% 50%, var(--aurora-orb-4) 0%, var(--aurora-orb-2) 45%, transparent 100%)',
                  }}
                />
              </>
            )}

            {ambientMode === 'cyber' && (
              <>
                <div className="cyber-grid-pattern absolute inset-0 opacity-90" />
                <div
                  className="cyber-core-pulse absolute top-1/2 left-1/2 w-[96vw] h-[96vh] rounded-full"
                  style={{
                    background:
                      'radial-gradient(ellipse closest-side at 50% 50%, var(--aurora-orb-1) 0%, var(--aurora-orb-2) 44%, transparent 100%)',
                  }}
                />
                <div
                  className="cyber-scan-beam absolute inset-x-0 h-44 opacity-40"
                  style={{
                    background:
                      'linear-gradient(to bottom, transparent 0%, var(--theme-accent-glow) 50%, transparent 100%)',
                  }}
                />
              </>
            )}
          </div>
        )}

        {/* Floating Toast Feedback */}
        <Presence show={Boolean(qolToast)} exitMs={130}>
          {(isExiting) => (
            <div
              role="status"
              aria-live="polite"
              className={`fixed top-[calc(env(safe-area-inset-top,8px)+0.6rem)] left-1/2 -translate-x-1/2 z-[96] max-w-[calc(100vw-2rem)] px-4 py-2 rounded-full glass-liquid-elevated border border-cyan-400/45 ink-primary text-xs font-bold shadow-lg pointer-events-none truncate ${
                isExiting ? 'motion-toast-out' : 'motion-toast-in'
              }`}
            >
              {qolToast}
            </div>
          )}
        </Presence>

        <WorkerAlertBanners language={language} />

        {/* Scrollable Native App Viewport */}
        <main className="relative z-10 w-full max-w-full flex-1 overflow-y-auto overflow-x-hidden bouncy-scroll">
          <div className="w-full max-w-full ultrawide-canvas mx-auto px-3.5 sm:px-6 lg:px-8 pt-3.5 pb-[calc(env(safe-area-inset-bottom,8px)+5.8rem)] landscape-compact-shell min-h-full flex flex-col">
            {activeTab === 'fleet' && (
              <div key="fleet" className="flex-1 flex flex-col motion-tab-in">
                <FleetDashboard onToast={triggerToast} />
              </div>
            )}

            {activeTab === 'terminal' && (
              <div key="terminal" className="flex-1 flex flex-col motion-tab-in">
                <React.Suspense fallback={<TabLoadingFallback />}>
                  <CommandTerminal />
                </React.Suspense>
              </div>
            )}

            {activeTab === 'chat' && (
              <div key="chat" className="flex-1 flex flex-col motion-tab-in">
                <React.Suspense fallback={<TabLoadingFallback />}>
                  <AiCompanionTab
                    onSendWol={handleInspectWol}
                    onToast={triggerToast}
                  />
                </React.Suspense>
              </div>
            )}

            {activeTab === 'settings' && (
              <div key="settings" className="flex-1 flex flex-col motion-tab-in">
                <React.Suspense fallback={<TabLoadingFallback />}>
                  <SettingsScreen
                    onOpenPersistentInstructions={handleOpenMemory}
                    onOpenCodeViewer={handleOpenCode}
                    onOpenWsConfig={handleOpenWs}
                    onOpenTerminalLogs={handleOpenTerminal}
                    onOpenUpdateCenter={handleOpenUpdate}
                    onOpenWolScheduler={handleOpenWolScheduler}
                  />
                </React.Suspense>
              </div>
            )}
          </div>
        </main>

        {/* Bottom Navigation Bar */}
        <FloatingPillNav
          activeTab={activeTab}
          onChangeTab={setActiveTab}
          onOpenNetworkConfig={handleOpenWs}
        />

        {/* Spotlight Command Palette */}
        {isOmnibarOpen && (
          <React.Suspense fallback={null}>
            <CommandOmnibar onSendWolDirect={handleInspectWol} />
          </React.Suspense>
        )}

        <Presence show={lanAuthRequired}>
          {(isExiting) => (
            <div
              style={{ backgroundColor: 'var(--backdrop-scrim)' }}
              className={`fixed inset-0 z-[105] flex items-center justify-center p-4 backdrop-blur-md modal-backdrop-scrim ${
                isExiting ? 'motion-fade-out' : 'motion-fade-in'
              }`}
            >
              <div
                className={`w-full max-w-md rounded-[2rem] glass-liquid-modal p-6 space-y-4 ${
                  isExiting ? 'motion-modal-out' : 'motion-modal-in'
                }`}
              >
                <div className="flex items-start justify-between gap-3">
                  <div className="flex items-center gap-3">
                    <div className="w-11 h-11 squircle-badge squircle-hero flex items-center justify-center shrink-0">
                      <KeyRound className="w-5 h-5" />
                    </div>
                    <div>
                      <h2 className="font-display text-base font-bold ink-primary">
                        {language === 'bg' ? 'Удостоверяване в LAN' : 'LAN Session Sign-In'}
                      </h2>
                      <p className="text-xs ink-muted">
                        {language === 'bg'
                          ? 'Въведете 6-цифрения PIN от PC агента или секретния ключ'
                          : 'Enter the 6-digit PIN from the PC Agent or your control secret'}
                      </p>
                    </div>
                  </div>
                  <button
                    type="button"
                    onClick={() => setLanAuthRequired(false)}
                    className="w-8 h-8 rounded-full liquid-control-pill flex items-center justify-center cursor-pointer"
                    aria-label={language === 'bg' ? 'Затвори' : 'Close'}
                  >
                    <X className="w-4 h-4" />
                  </button>
                </div>

                <form onSubmit={handleSubmitLanAuth} className="space-y-3">
                  <input
                    type="text"
                    inputMode="text"
                    autoComplete="off"
                    value={lanAuthInput}
                    onChange={(e) => setLanAuthInput(e.target.value)}
                    placeholder={language === 'bg' ? '6-цифрен PIN (напр. 482910) или ключ' : '6-digit PIN (e.g. 482910) or token'}
                    className="w-full px-4 py-3 rounded-2xl glass-liquid-subtle focus:border-cyan-400 text-sm font-mono ink-primary outline-none"
                  />
                  {lanAuthError && (
                    <div className="text-xs text-rose-300 bg-rose-500/15 border border-rose-500/30 rounded-2xl px-3.5 py-2">
                      {lanAuthError}
                    </div>
                  )}
                  <div className="flex items-center justify-end gap-2 pt-1">
                    <button
                      type="button"
                      onClick={() => setLanAuthRequired(false)}
                      className="min-h-[42px] px-4 py-2 rounded-full liquid-control-pill text-xs font-semibold cursor-pointer"
                    >
                      {language === 'bg' ? 'По-късно' : 'Later'}
                    </button>
                    <button
                      type="submit"
                      disabled={!lanAuthInput.trim() || isSubmittingLanAuth}
                      className="min-h-[42px] px-5 py-2 rounded-full liquid-hero-btn disabled:opacity-45 text-xs font-bold cursor-pointer"
                    >
                      {isSubmittingLanAuth
                        ? language === 'bg'
                          ? 'Проверка...'
                          : 'Verifying...'
                        : language === 'bg'
                        ? 'Влез'
                        : 'Unlock Console'}
                    </button>
                  </div>
                </form>
              </div>
            </div>
          )}
        </Presence>

        <HitlGateOverlay />

        {activeModal !== 'none' && (
          <React.Suspense fallback={null}>
            <ModalManager onToast={triggerToast} />
          </React.Suspense>
        )}
      </div>
    </GlobalErrorBoundary>
  );
}
