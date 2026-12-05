import React, { useState, useMemo, useEffect } from 'react';
import { motion, AnimatePresence } from 'motion/react';
import {
  RefreshCw,
  CheckCircle2,
  ArrowDownCircle,
  Cpu,
  Brain,
  ShieldCheck,
  ShieldAlert,
  Terminal,
  Zap,
  X,
  Search,
  GitCompare,
  Server,
  ChevronDown,
  ChevronUp,
  Sparkles,
  ExternalLink,
  AlertTriangle,
} from 'lucide-react';
import { triggerHapticFeedback } from '../../services/hapticService';
import { useTranslation } from '../../i18n/useTranslation';
import { MODAL_BUBBLE_VARIANTS, SPRING_BUBBLY, SPRING_POP } from '../../utils/springPhysics';
import { APP_VERSION_TAG, APP_VERSION_LABEL } from '../../constants/version';
import { compareSemver } from '../../utils/semver';
import {
  UpdatableComponent,
  UpdateVerificationInfo,
  UpdateMirrorsInfo,
  HostAgentUpdateState,
  reconcileUpdateComponentsFromServer,
  applyUpdateExecutionOutcome,
} from '../../utils/updateStateHelpers';

export type {
  ComponentCategory,
  EngineType,
  ComponentStatus,
  DriftSeverity,
  UpdatableComponent,
} from '../../utils/updateStateHelpers';

const INITIAL_COMPONENTS: UpdatableComponent[] = [
  {
    id: 'cst-host-agent',
    name: 'Windows Host Agent (Live Connected Daemon)',
    category: 'core_system',
    engineType: 'host_daemon',
    currentVersion: 'checking...',
    latestVersion: APP_VERSION_TAG,
    description: 'Live connected Windows Host Agent daemon (Binary AEAD WebSocket + A/B Self-Updater)',
    size: 'Release Bundle',
    status: 'checking',
    progress: 0,
    driftSeverity: 'none',
    driftDescription: 'Querying live Host Agent telemetry...',
    compatibilityRequirement: 'Requires encrypted RPC connection to local or remote Host Agent.',
    lastCheckedAt: 'Pending check',
  },
  {
    id: 'control-server',
    name: 'Control Server & Web Console',
    category: 'core_system',
    engineType: 'host_daemon',
    currentVersion: APP_VERSION_TAG,
    latestVersion: APP_VERSION_TAG,
    description: 'Local Node Control Server, Release Verifier, & Vite Web Console SPA',
    size: 'Node + Vite SPA',
    status: 'up_to_date',
    progress: 100,
    driftSeverity: 'none',
    driftDescription: `Running ${APP_VERSION_LABEL}`,
    compatibilityRequirement: 'Verified against RELEASE_MANIFEST.json',
    lastCheckedAt: 'Pending check',
  },
];

interface LatestReleaseBannerState {
  tag: string;
  source: string;
  channel: string;
  verification: UpdateVerificationInfo;
  mirrors: UpdateMirrorsInfo;
  releaseNotes: string;
}

interface SystemUpdateModalProps {
  isOpen: boolean;
  onClose: () => void;
  onNotify?: (message: string, type: 'info' | 'success' | 'warning') => void;
}

export const SystemUpdateModal: React.FC<SystemUpdateModalProps> = ({
  isOpen,
  onClose,
  onNotify,
}) => {
  const { language } = useTranslation();
  const isBg = language === 'bg';
  const [components, setComponents] = useState<UpdatableComponent[]>(INITIAL_COMPONENTS);
  const [latestReleaseInfo, setLatestReleaseInfo] = useState<LatestReleaseBannerState | null>(null);
  const [connectedAgentVersion, setConnectedAgentVersion] = useState<string | null>(null);
  const [agentReachable, setAgentReachable] = useState<boolean>(false);
  const [agentUpdateState, setAgentUpdateState] = useState<HostAgentUpdateState | null>(null);
  const [isUpdatingAll, setIsUpdatingAll] = useState(false);
  const [isCheckingAll, setIsCheckingAll] = useState(false);
  const [isCheckingAiEngine, setIsCheckingAiEngine] = useState(false);
  const [isCheckingHostDaemon, setIsCheckingHostDaemon] = useState(false);
  const [checkingComponentId, setCheckingComponentId] = useState<string | null>(null);
  const [filterCategory, setFilterCategory] = useState<'all' | 'ai_model' | 'core_system'>('all');
  const [expandedCompId, setExpandedCompId] = useState<string | null>('cst-host-agent');
  const [showAuditLog, setShowAuditLog] = useState(false);
  const [lastSystemAuditTime, setLastSystemAuditTime] = useState<string>('Pending');
  const [isRunningAiAdvisor, setIsRunningAiAdvisor] = useState(false);
  const [aiAdvisory, setAiAdvisory] = useState<{
    analysis: string;
    securityScore: number;
    modelUsed: string;
  } | null>(null);

  const nextLogIdRef = React.useRef<number>(3);
  const [updateLogs, setUpdateLogs] = useState<Array<{ id: number; text: string }>>([
    { id: 1, text: `[INIT] Update Center initialized (Control Server ${APP_VERSION_TAG}).` },
    { id: 2, text: '[READY] Querying /api/update/status and live Host Agent telemetry...' },
  ]);

  const appendLog = (msg: string) => {
    const timestamp = new Date().toLocaleTimeString('en-GB', { hour12: false });
    const id = nextLogIdRef.current++;
    setUpdateLogs((prev) => [...prev.slice(-100), { id, text: `[${timestamp}] ${msg}` }]);
  };

  const syncMetadataFromResponse = (data: any) => {
    if (typeof data?.agentReachable === 'boolean') {
      setAgentReachable(data.agentReachable);
    }
    setConnectedAgentVersion(data?.agentVersion ? String(data.agentVersion) : null);
    if (data?.agentUpdateState && typeof data.agentUpdateState === 'object') {
      setAgentUpdateState(data.agentUpdateState);
    }
    if (data?.latestRelease && typeof data.latestRelease === 'object') {
      setLatestReleaseInfo({
        tag: String(data.latestRelease.tag || APP_VERSION_TAG),
        source: String(data.latestRelease.source || 'local'),
        channel: String(data.latestRelease.channel || 'beta'),
        verification: data.latestRelease.verification || {
          ed25519Status: 'unverified_no_sig',
          sha256ValidCount: 0,
          sha256TotalCount: 0,
          sigPresent: false,
        },
        mirrors: data.latestRelease.mirrors || {},
        releaseNotes: String(data.latestRelease.releaseNotes || ''),
      });
    }
  };

  useEffect(() => {
    if (!isOpen) return;
    const controller = new AbortController();
    fetch('/api/update/status', { credentials: 'include', signal: controller.signal })
      .then((res) => (res.ok ? res.json() : Promise.reject(new Error(`HTTP ${res.status}`))))
      .then((data) => {
        if (controller.signal.aborted) return;
        syncMetadataFromResponse(data);
        if (Array.isArray(data?.components)) {
          setComponents((prev) => reconcileUpdateComponentsFromServer(prev, data.components));
        }
        if (data?.agentReachable && data?.agentVersion) {
          appendLog(`[HOST AGENT] Connected live daemon version: ${data.agentVersion}`);
        } else if (data?.agentReachable === false) {
          appendLog('[HOST AGENT] Offline — start AI_NetController_HostAgent to inspect live version.');
        }
      })
      .catch(() => {
        if (!controller.signal.aborted) {
          appendLog('[WARN] /api/update/status unreachable; start Control Server for live status.');
        }
      });
    return () => {
      controller.abort();
    };
  }, [isOpen]);

  const handleRunAiAdvisor = async () => {
    triggerHapticFeedback('medium');
    setIsRunningAiAdvisor(true);
    appendLog('[AI ADVISOR] Requesting release drift & compatibility analysis...');
    try {
      const res = await fetch('/api/update/ai-analyze', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ language }),
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok || !data.success) {
        throw new Error(data?.error || `HTTP ${res.status}`);
      }
      setAiAdvisory({
        analysis: data.analysis,
        securityScore: data.securityScore ?? 94,
        modelUsed: data.modelUsed || 'ai-advisor',
      });
      appendLog(
        `[AI ADVISOR] Drift report generated by ${data.modelUsed || 'AI'} (Score: ${data.securityScore ?? '--'}/100).`
      );
    } catch (err: any) {
      appendLog(`[AI ADVISOR ERROR] ${err?.message || 'Failed to generate AI analysis'}`);
    } finally {
      setIsRunningAiAdvisor(false);
    }
  };

  const systemCompatibility = useMemo(() => {
    const daemonComp = components.find((c) => c.id === 'cst-host-agent');
    const daemonVersion = connectedAgentVersion || daemonComp?.currentVersion || 'offline';
    const isDaemonLatest = daemonComp?.status === 'up_to_date';

    const aiModels = components.filter((c) => c.category === 'ai_model');
    const availableAiUpdates = aiModels.filter((c) => c.status === 'available').length;
    const availableDaemonUpdates = components.filter(
      (c) => c.engineType === 'host_daemon' && c.status === 'available'
    ).length;

    const minAgentVer = daemonComp?.minRequiredDaemonVersion;
    const agentBelowMin =
      Boolean(connectedAgentVersion && minAgentVer) &&
      compareSemver(connectedAgentVersion, minAgentVer) < 0;

    const hasDrift = components.some((c) => c.status === 'available');
    const sigInvalid = latestReleaseInfo?.verification?.ed25519Status === 'invalid';

    let status: 'compatible' | 'drift_warning' | 'incompatible' = 'compatible';
    let summary = !agentReachable
      ? isBg
        ? 'Хост агентът е офлайн — свържете го за проверка на живо.'
        : 'Host Agent is offline — launch the daemon to verify live compatibility.'
      : isBg
      ? 'Хост агентът и контролният сървър са синхронизирани без разминаване.'
      : 'Connected Host Agent and Control Server are synchronized.';
    let badgeColor =
      'bg-emerald-500/15 text-emerald-700 dark:text-emerald-300 border-emerald-500/30';

    if (sigInvalid || agentBelowMin) {
      status = 'incompatible';
      summary = sigInvalid
        ? isBg
          ? 'ВНИМАНИЕ: Невалиден Ed25519 подпис на манифеста!'
          : 'SECURITY ALERT: Release manifest Ed25519 signature verification failed!'
        : isBg
        ? `Хост агентът (${daemonVersion}) е под минималната съвместима версия (${minAgentVer}).`
        : `Connected Host Agent (${daemonVersion}) is below minimum compatible version (${minAgentVer}).`;
      badgeColor = 'bg-rose-500/15 text-rose-700 dark:text-rose-300 border-rose-500/35';
    } else if (hasDrift) {
      status = 'drift_warning';
      summary = isBg
        ? `Налични са ${availableDaemonUpdates} системни и ${availableAiUpdates} AI актуализации.`
        : `${availableDaemonUpdates} system update(s) and ${availableAiUpdates} AI model update(s) available.`;
      badgeColor =
        'bg-[var(--theme-accent)]/15 text-[var(--theme-accent)] border-[var(--theme-accent)]/35';
    } else if (!agentReachable) {
      status = 'drift_warning';
      badgeColor = 'bg-amber-500/15 text-amber-700 dark:text-amber-300 border-amber-500/35';
    }

    return {
      status,
      summary,
      badgeColor,
      daemonVersion,
      isDaemonLatest,
      availableAiUpdates,
      availableDaemonUpdates,
      totalAvailable: availableAiUpdates + availableDaemonUpdates,
    };
  }, [components, isBg, connectedAgentVersion, agentReachable, latestReleaseInfo]);

  useEffect(() => {
    const handleKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape' && !isUpdatingAll && !isCheckingAll) {
        onClose();
      }
    };
    if (isOpen) {
      window.addEventListener('keydown', handleKeyDown);
    }
    return () => window.removeEventListener('keydown', handleKeyDown);
  }, [isOpen, onClose, isUpdatingAll, isCheckingAll]);

  const runServerCheck = async (
    scope: 'all' | 'ai_engine' | 'host_daemon',
    targetComponentId?: string
  ) => {
    const nowStr = new Date().toISOString().replace('T', ' ').substring(0, 19);
    const res = await fetch('/api/update/check', {
      method: 'POST',
      credentials: 'include',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ scope, componentId: targetComponentId }),
    });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) {
      throw new Error(data?.error || `HTTP ${res.status}`);
    }
    syncMetadataFromResponse(data);
    if (data.systemInfo) {
      appendLog(
        `[SYSTEM INFO] Node ${data.systemInfo.nodeVersion} (${data.systemInfo.platform}/${data.systemInfo.arch})`
      );
    }
    if (data.remoteCheckError) {
      appendLog(`[REMOTE WARN] ${data.remoteCheckError}`);
    }
    setLastSystemAuditTime(nowStr);
    const checkedList = Array.isArray(data.checkedComponents) ? data.checkedComponents : [];
    setComponents((prev) => reconcileUpdateComponentsFromServer(prev, checkedList, nowStr));
    return data;
  };

  const handleCheckAllUpdates = async () => {
    triggerHapticFeedback('medium');
    setIsCheckingAll(true);
    appendLog('[CHECK ALL] Querying GitHub/GitLab manifests (ETag), Ed25519 sig, and live Host Agent...');
    try {
      await runServerCheck('all');
      appendLog('[CHECK COMPLETE] Verified manifest & live Host Agent state.');
      onNotify?.(
        isBg ? 'Системната проверка завърши успешно.' : 'System update check completed.',
        'success'
      );
    } catch (err: any) {
      appendLog(`[CHECK ERROR] ${err?.message || err}`);
    } finally {
      setIsCheckingAll(false);
      triggerHapticFeedback('light');
    }
  };

  const handleCheckAiEngine = async () => {
    triggerHapticFeedback('medium');
    setIsCheckingAiEngine(true);
    appendLog('[CHECK: AI ENGINE] Querying local Ollama runtime via /api/update/check...');
    try {
      const data = await runServerCheck('ai_engine');
      const checked = Array.isArray(data?.checkedComponents) ? data.checkedComponents : [];
      const aiCount = checked.filter((c: any) => c.category === 'ai_model').length;
      appendLog(`[AI ENGINE CHECK] Found ${aiCount} local Ollama model(s).`);
      onNotify?.(
        isBg
          ? `AI двигател: открити ${aiCount} локални модела.`
          : `AI Model Engine: ${aiCount} local model(s) detected.`,
        'info'
      );
    } catch (err: any) {
      appendLog(`[AI CHECK ERROR] ${err?.message || err}`);
    } finally {
      setIsCheckingAiEngine(false);
      triggerHapticFeedback('light');
    }
  };

  const handleCheckHostDaemon = async () => {
    triggerHapticFeedback('medium');
    setIsCheckingHostDaemon(true);
    appendLog('[CHECK: HOST AGENT] Querying connected Host Agent RPC & RELEASE_MANIFEST...');
    try {
      const data = await runServerCheck('host_daemon');
      const ver = data?.agentVersion || 'offline';
      appendLog(`[HOST AGENT CHECK] Live version=${ver}, latest=${data?.latestRelease?.tag || 'unknown'}.`);
      onNotify?.(
        isBg ? `Хост агент: ${ver}` : `Host Agent: ${ver}`,
        data?.agentReachable ? 'success' : 'warning'
      );
    } catch (err: any) {
      appendLog(`[DAEMON CHECK ERROR] ${err?.message || err}`);
    } finally {
      setIsCheckingHostDaemon(false);
      triggerHapticFeedback('light');
    }
  };

  const handleCheckSingleComponent = async (componentId: string) => {
    const item = components.find((c) => c.id === componentId);
    if (!item) return;

    triggerHapticFeedback('light');
    setCheckingComponentId(componentId);
    appendLog(`[COMPONENT AUDIT] Checking verified manifest for ${item.name}...`);
    try {
      const data = await runServerCheck(item.engineType, componentId);
      const refreshed = Array.isArray(data?.checkedComponents)
        ? data.checkedComponents.find((s: any) => s.id === componentId)
        : undefined;
      const curVer = refreshed?.currentVersion || item.currentVersion;
      const latVer = refreshed?.latestVersion || item.latestVersion;
      appendLog(`[AUDIT FINISHED] ${item.name}: Current ${curVer} | Latest ${latVer}.`);
    } catch (err: any) {
      appendLog(`[AUDIT ERROR] ${item.name}: ${err?.message || err}`);
    } finally {
      setCheckingComponentId(null);
    }
  };

  const executeComponentUpdate = async (item: UpdatableComponent) => {
    const res = await fetch('/api/update/execute', {
      method: 'POST',
      credentials: 'include',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ componentId: item.id }),
    });
    const data = await res.json().catch(() => ({}));
    if (Array.isArray(data.logs)) {
      data.logs.forEach((logLine: string) => appendLog(logLine));
    }
    if (data?.agentUpdateState) {
      setAgentUpdateState(data.agentUpdateState);
    }
    if (!res.ok || data.success === false) {
      setComponents((prev) =>
        applyUpdateExecutionOutcome(prev, item.id, {
          ok: false,
          updateStatus: data?.updateStatus || 'error',
          serverComponents: data?.components,
          error: data?.error || `HTTP ${res.status}`,
          updateState: data?.agentUpdateState,
        })
      );
      throw new Error(data?.error || `HTTP ${res.status}`);
    }
    setComponents((prev) =>
      applyUpdateExecutionOutcome(prev, item.id, {
        ok: true,
        updateStatus: data?.updateStatus,
        serverComponents: data?.components,
        updateState: data?.agentUpdateState,
      })
    );
    return data;
  };

  const handleUpdateAll = async () => {
    triggerHapticFeedback('heavy');
    setIsUpdatingAll(true);

    const pending = components.filter((c) => c.status === 'available');
    if (pending.length === 0) {
      appendLog('[OK] No pending updates available.');
      setIsUpdatingAll(false);
      return;
    }

    appendLog(`[BATCH UPDATE] Dispatching ${pending.length} real update(s)...`);
    let failedCount = 0;

    for (const item of pending) {
      setComponents((prev) =>
        prev.map((c) => (c.id === item.id ? { ...c, status: 'updating', progress: 30 } : c))
      );
      try {
        await executeComponentUpdate(item);
      } catch (err: any) {
        failedCount += 1;
        appendLog(`[UPDATE FAILED] ${item.name}: ${err?.message || err}`);
      }
    }

    setIsUpdatingAll(false);
    triggerHapticFeedback('medium');
    onNotify?.(
      failedCount === 0
        ? isBg
          ? 'Командата за обновяване е изпратена успешно.'
          : 'Update command dispatched cleanly.'
        : isBg
        ? `${failedCount} обновяване(ия) не успяха. Вижте дневника.`
        : `${failedCount} update(s) did not complete. Check audit log for details.`,
      failedCount === 0 ? 'success' : 'warning'
    );
  };

  const handleUpdateSingle = async (componentId: string) => {
    const item = components.find((c) => c.id === componentId);
    if (!item) return;

    triggerHapticFeedback('medium');
    appendLog(`[UPDATE] Dispatching update for ${item.name}...`);

    setComponents((prev) =>
      prev.map((c) => (c.id === componentId ? { ...c, status: 'updating', progress: 30 } : c))
    );

    try {
      const data = await executeComponentUpdate(item);
      const st = data?.updateStatus;
      const msg =
        st === 'applying' || st === 'staged' || st === 'restarting'
          ? isBg
            ? `${item.name} подготвя актуализацията (${st})...`
            : `${item.name} update staged (${st}) — awaiting restart & health commit.`
          : st === 'up_to_date'
          ? isBg
            ? `${item.name} вече е актуален.`
            : `${item.name} is already up to date.`
          : isBg
          ? `${item.name} е обновен.`
          : `${item.name} updated.`;
      appendLog(`[RESULT] ${msg}`);
      onNotify?.(msg, 'success');
    } catch (err: any) {
      appendLog(`[UPDATE FAILED] ${item.name}: ${err?.message || err}`);
      onNotify?.(
        isBg
          ? `Неуспешно обновяване на ${item.name}: ${err?.message || 'Грешка'}`
          : `Update failed for ${item.name}: ${err?.message || 'Error'}`,
        'warning'
      );
    }
  };

  const availableCount = components.filter((c) => c.status === 'available').length;
  const filteredList =
    filterCategory === 'all'
      ? components
      : components.filter((c) => c.category === filterCategory);
  const aiModelsCount = components.filter((c) => c.category === 'ai_model').length;

  const verInfo = latestReleaseInfo?.verification;
  const sigBadge = (() => {
    if (!verInfo) return null;
    if (verInfo.ed25519Status === 'verified') {
      return {
        label: `Ed25519 Verified · SHA-256 (${verInfo.sha256ValidCount}/${verInfo.sha256TotalCount})`,
        cls: 'bg-emerald-500/15 text-emerald-700 dark:text-emerald-300 border-emerald-500/30',
        icon: <ShieldCheck className="w-3.5 h-3.5 shrink-0" />,
      };
    }
    if (verInfo.ed25519Status === 'invalid') {
      return {
        label: 'Ed25519 Signature INVALID',
        cls: 'bg-rose-500/15 text-rose-700 dark:text-rose-300 border-rose-500/35',
        icon: <ShieldAlert className="w-3.5 h-3.5 shrink-0" />,
      };
    }
    return {
      label:
        verInfo.ed25519Status === 'unverified_no_sig'
          ? `Unsigned Manifest · SHA-256 (${verInfo.sha256ValidCount}/${verInfo.sha256TotalCount})`
          : `Ed25519 Key Missing · SHA-256 (${verInfo.sha256ValidCount}/${verInfo.sha256TotalCount})`,
      cls: 'bg-amber-500/15 text-amber-700 dark:text-amber-300 border-amber-500/30',
      icon: <AlertTriangle className="w-3.5 h-3.5 shrink-0" />,
    };
  })();

  return (
    <AnimatePresence>
      {isOpen && (
        <div
          id="system-update-modal-backdrop"
          role="dialog"
          aria-modal="true"
          aria-label={isBg ? 'Център за системни и AI обновления' : 'System & AI Update Center'}
          onClick={(e) => {
            if (e.target === e.currentTarget && !isUpdatingAll && !isCheckingAll) {
              triggerHapticFeedback('light');
              onClose();
            }
          }}
          style={{ backgroundColor: 'var(--backdrop-scrim)' }}
          className="fixed inset-0 z-50 flex items-center justify-center p-2.5 sm:p-5 backdrop-blur-md select-none"
        >
          <motion.div
            id="system-update-modal"
            variants={MODAL_BUBBLE_VARIANTS}
            initial="initial"
            animate="animate"
            exit="exit"
            className="w-full max-w-5xl glass-liquid-modal rounded-[28px] flex flex-col max-h-[92dvh] overflow-hidden"
          >
            <div className="h-1 w-full bg-gradient-to-r from-[var(--theme-accent)] via-[var(--theme-secondary)] to-[var(--theme-tertiary)] shrink-0" />

            {/* Header */}
            <div className="p-4 sm:p-5 border-b border-[var(--surface-border-subtle)] flex flex-col gap-3 shrink-0">
              <div className="flex items-start justify-between gap-3">
                <div className="flex items-start gap-3 min-w-0 flex-1">
                  <div className="w-10 h-10 squircle-badge squircle-hero shrink-0 mt-0.5">
                    <RefreshCw className={`w-5 h-5 ${isUpdatingAll || isCheckingAll ? 'animate-spin' : ''}`} />
                  </div>
                  <div className="min-w-0 flex-1">
                    <div className="flex items-center gap-2 flex-wrap">
                      <h2 className="text-sm sm:text-base lg:text-lg font-extrabold font-display tracking-tight ink-primary break-words">
                        {isBg ? 'Център за системни и AI обновления' : 'System & AI Update Center'}
                      </h2>
                      <span className="px-2.5 py-0.5 rounded-full text-[10px] font-mono font-bold bg-[var(--theme-accent)]/14 text-[var(--theme-accent)] border border-[var(--theme-accent)]/30 shrink-0">
                        Console {APP_VERSION_TAG}
                      </span>
                      {sigBadge && (
                        <span className={`inline-flex items-center gap-1 px-2.5 py-0.5 rounded-full text-[10px] font-mono font-bold border shrink-0 ${sigBadge.cls}`}>
                          {sigBadge.icon}
                          <span>{sigBadge.label}</span>
                        </span>
                      )}
                    </div>
                    <p className="text-xs ink-secondary mt-0.5 break-words leading-snug">
                      {isBg
                        ? 'Проследяване на реалната версия на свързания хост агент, Ed25519 подписи и A/B обновления'
                        : 'Live connected Host Agent version inspection, Ed25519 manifest verification & A/B updates'}
                    </p>
                  </div>
                </div>

                <button
                  id="close-update-modal-btn"
                  type="button"
                  onClick={onClose}
                  className="w-10 h-10 min-w-[40px] min-h-[40px] rounded-full liquid-control-pill flex items-center justify-center ink-secondary hover:ink-primary transition cursor-pointer shrink-0"
                  aria-label={isBg ? 'Затвори' : 'Close'}
                >
                  <X className="w-4 h-4" />
                </button>
              </div>

              {/* Action Buttons Row */}
              <div className="flex items-center gap-2 flex-wrap">
                <button
                  id="ai-advisor-btn"
                  type="button"
                  onClick={handleRunAiAdvisor}
                  disabled={isRunningAiAdvisor || isUpdatingAll}
                  className="min-h-[38px] flex-1 sm:flex-initial flex items-center justify-center gap-1.5 px-3.5 py-1.5 rounded-full bg-violet-500/15 hover:bg-violet-500/22 text-violet-700 dark:text-violet-300 border border-violet-500/35 font-display text-xs font-bold transition cursor-pointer disabled:opacity-50"
                >
                  <Sparkles className={`w-3.5 h-3.5 shrink-0 ${isRunningAiAdvisor ? 'animate-pulse' : ''}`} />
                  <span className="truncate">
                    {isRunningAiAdvisor
                      ? isBg ? 'AI Анализ...' : 'AI Analyzing...'
                      : isBg ? 'AI Одит на версиите' : 'AI Drift Advisor'}
                  </span>
                </button>

                <button
                  id="check-all-updates-btn"
                  type="button"
                  onClick={handleCheckAllUpdates}
                  disabled={isCheckingAll || isUpdatingAll}
                  className="min-h-[38px] flex-1 sm:flex-initial flex items-center justify-center gap-1.5 px-3.5 py-1.5 rounded-full liquid-control-pill ink-primary font-display text-xs font-bold transition cursor-pointer disabled:opacity-50"
                >
                  <Search className={`w-3.5 h-3.5 text-[var(--theme-accent)] shrink-0 ${isCheckingAll ? 'animate-spin' : ''}`} />
                  <span className="truncate">
                    {isCheckingAll
                      ? isBg ? 'Проверка...' : 'Checking...'
                      : isBg ? 'Провери всички' : 'Check All'}
                  </span>
                </button>

                <motion.button
                  id="update-all-btn"
                  type="button"
                  whileHover={availableCount > 0 ? { scale: 1.02 } : undefined}
                  whileTap={availableCount > 0 ? { scale: 0.96 } : undefined}
                  transition={SPRING_POP}
                  onClick={handleUpdateAll}
                  disabled={isUpdatingAll || isCheckingAll || availableCount === 0}
                  className={`min-h-[38px] w-full sm:w-auto sm:ml-auto flex items-center justify-center gap-2 px-4 py-1.5 rounded-full font-display text-xs font-bold transition-all ${
                    availableCount > 0
                      ? 'liquid-hero-btn preserve-white cursor-pointer'
                      : 'liquid-control-pill ink-muted opacity-70 cursor-not-allowed'
                  }`}
                >
                  {isUpdatingAll ? (
                    <>
                      <RefreshCw className="w-4 h-4 animate-spin shrink-0" />
                      <span>{isBg ? 'Обновяване...' : 'Updating...'}</span>
                    </>
                  ) : (
                    <>
                      <Zap className="w-4 h-4 shrink-0" />
                      <span>
                        {availableCount > 0
                          ? isBg ? `Обнови наличните (${availableCount})` : `Update Available (${availableCount})`
                          : isBg ? 'Няма налични' : 'Up to Date'}
                      </span>
                    </>
                  )}
                </motion.button>
              </div>
            </div>

            {/* Scrollable Body */}
            <div className="flex-1 overflow-y-auto overflow-x-hidden p-4 sm:p-5 space-y-4 bouncy-scroll">
              {/* Host Agent Rollback / A/B Progress Banner */}
              {agentUpdateState && (agentUpdateState.rolledBack || (agentUpdateState.state && agentUpdateState.state !== 'IDLE')) && (
                <div
                  className={`p-3.5 rounded-3xl border text-xs flex items-start gap-3 ${
                    agentUpdateState.rolledBack
                      ? 'bg-amber-500/12 border-amber-500/35 text-amber-800 dark:text-amber-200'
                      : 'glass-liquid-subtle border-[var(--theme-accent)]/35 ink-primary'
                  }`}
                >
                  <AlertTriangle className="w-4 h-4 shrink-0 mt-0.5" />
                  <div className="space-y-1 min-w-0 flex-1">
                    <div className="font-display font-bold">
                      Host Agent A/B Updater State: {agentUpdateState.state || (agentUpdateState.rolledBack ? 'ROLLED_BACK' : 'ACTIVE')}
                      {agentUpdateState.pendingVersion ? ` → ${agentUpdateState.pendingVersion}` : ''}
                    </div>
                    {agentUpdateState.rollbackReason && (
                      <div className="opacity-90">Rollback reason: {agentUpdateState.rollbackReason}</div>
                    )}
                    {agentUpdateState.lastError && (
                      <div className="opacity-90">Last error: {agentUpdateState.lastError}</div>
                    )}
                  </div>
                </div>
              )}

              {/* AI Drift & Compatibility Report Banner */}
              <AnimatePresence>
                {aiAdvisory && (
                  <motion.div
                    initial={{ opacity: 0, y: -8 }}
                    animate={{ opacity: 1, y: 0 }}
                    exit={{ opacity: 0, y: -8 }}
                    className="p-4 rounded-3xl glass-liquid-subtle border border-violet-500/35 flex items-start justify-between gap-3"
                  >
                    <div className="space-y-1.5 text-xs ink-primary leading-relaxed whitespace-pre-wrap break-words min-w-0 flex-1">
                      <div className="flex items-center gap-2 flex-wrap font-display text-xs font-bold text-violet-700 dark:text-violet-300">
                        <Brain className="w-4 h-4 shrink-0" />
                        <span>{isBg ? 'AI Доклад' : 'AI Drift Report'} ({aiAdvisory.modelUsed})</span>
                        <span className="px-2.5 py-0.5 rounded-full bg-emerald-500/15 text-emerald-700 dark:text-emerald-300 border border-emerald-500/30 font-mono text-[10.5px]">
                          {isBg ? `Сигурност: ${aiAdvisory.securityScore}/100` : `Score: ${aiAdvisory.securityScore}/100`}
                        </span>
                      </div>
                      <div className="break-words ink-secondary">{aiAdvisory.analysis}</div>
                    </div>
                    <button
                      type="button"
                      onClick={() => setAiAdvisory(null)}
                      className="w-8 h-8 rounded-full liquid-control-pill flex items-center justify-center ink-secondary hover:ink-primary cursor-pointer shrink-0"
                    >
                      <X className="w-3.5 h-3.5" />
                    </button>
                  </motion.div>
                )}
              </AnimatePresence>

              {/* 3 Hero KPI Summary Cards */}
              <div className="grid grid-cols-1 md:grid-cols-3 gap-3">
                <div className="p-4 rounded-3xl glass-liquid-subtle border border-[var(--surface-border-subtle)] flex flex-col justify-between gap-3 min-w-0">
                  <div className="space-y-2 min-w-0">
                    <div className="flex items-center justify-between gap-2 flex-wrap">
                      <div className="flex items-center gap-2">
                        <div className="w-8 h-8 squircle-badge squircle-emerald shrink-0">
                          <GitCompare className="w-4 h-4" />
                        </div>
                        <span className="text-xs font-display font-bold ink-primary">
                          {isBg ? 'Съвместимост' : 'Compatibility'}
                        </span>
                      </div>
                      <span className={`text-[10px] font-mono font-bold px-2.5 py-0.5 rounded-full border shrink-0 ${systemCompatibility.badgeColor}`}>
                        {systemCompatibility.status === 'compatible'
                          ? isBg ? 'СИНХРОНИЗИРАНО' : 'SYNCED'
                          : systemCompatibility.status === 'incompatible'
                          ? isBg ? 'ПРЕДУПРЕЖДЕНИЕ' : 'ALERT'
                          : isBg ? 'СТАТУС' : 'STATUS'}
                      </span>
                    </div>
                    <p className="text-[11.5px] ink-secondary leading-snug break-words">
                      {systemCompatibility.summary}
                    </p>
                  </div>
                  <div className="pt-2 border-t border-[var(--surface-border-subtle)] flex items-center justify-between gap-2 text-[10.5px] font-mono ink-muted">
                    <span>{isBg ? 'Последна проверка:' : 'Last checked:'}</span>
                    <span className="text-[var(--theme-accent)] font-semibold tabular-nums">
                      {lastSystemAuditTime.split(' ')[1] || lastSystemAuditTime}
                    </span>
                  </div>
                </div>

                <div className="p-4 rounded-3xl glass-liquid-subtle border border-[var(--surface-border-subtle)] flex flex-col justify-between gap-3 min-w-0">
                  <div className="space-y-2 min-w-0">
                    <div className="flex items-center justify-between gap-2 flex-wrap">
                      <div className="flex items-center gap-2">
                        <div className="w-8 h-8 squircle-badge squircle-violet shrink-0">
                          <Brain className="w-4 h-4" />
                        </div>
                        <span className="text-xs font-display font-bold ink-primary">
                          {isBg ? 'AI Двигател' : 'Local AI Runtime'}
                        </span>
                      </div>
                      <span className="text-[10px] font-mono font-semibold px-2 py-0.5 rounded-full bg-violet-500/15 text-violet-700 dark:text-violet-300 border border-violet-500/30 shrink-0">
                        Ollama
                      </span>
                    </div>
                    <p className="text-[11.5px] ink-secondary leading-snug break-words">
                      {aiModelsCount > 0
                        ? isBg
                          ? `Открити ${aiModelsCount} локални Ollama модела.`
                          : `${aiModelsCount} local Ollama model(s) installed.`
                        : isBg
                        ? 'Няма открити локални Ollama модели (или услугата е спряна).'
                        : 'No local Ollama models detected (or Ollama offline).'}
                    </p>
                  </div>
                  <div className="pt-2 border-t border-[var(--surface-border-subtle)] flex items-center justify-between gap-2 flex-wrap">
                    <span className="text-[10.5px] font-mono ink-muted">127.0.0.1:11434</span>
                    <button
                      id="check-ai-engine-btn"
                      type="button"
                      onClick={handleCheckAiEngine}
                      disabled={isCheckingAiEngine || isUpdatingAll}
                      className="flex items-center gap-1 px-2.5 py-1 rounded-full text-[11px] font-display font-bold liquid-control-pill ink-primary transition cursor-pointer"
                    >
                      <Search className={`w-3 h-3 text-violet-500 ${isCheckingAiEngine ? 'animate-spin' : ''}`} />
                      <span>{isCheckingAiEngine ? (isBg ? 'Проверка...' : 'Checking...') : (isBg ? 'Провери AI' : 'Check AI')}</span>
                    </button>
                  </div>
                </div>

                <div className="p-4 rounded-3xl glass-liquid-subtle border border-[var(--surface-border-subtle)] flex flex-col justify-between gap-3 min-w-0">
                  <div className="space-y-2 min-w-0">
                    <div className="flex items-center justify-between gap-2 flex-wrap">
                      <div className="flex items-center gap-2">
                        <div className="w-8 h-8 squircle-badge squircle-sky shrink-0">
                          <Server className="w-4 h-4" />
                        </div>
                        <span className="text-xs font-display font-bold ink-primary">
                          {isBg ? 'Хост агент' : 'Connected Host Agent'}
                        </span>
                      </div>
                      <span className="text-[10px] font-mono font-bold px-2 py-0.5 rounded-full bg-sky-500/15 text-sky-700 dark:text-sky-300 border border-sky-500/30 shrink-0">
                        {connectedAgentVersion || (agentReachable ? 'connected' : 'offline')}
                      </span>
                    </div>
                    <p className="text-[11.5px] ink-secondary leading-snug break-words">
                      {latestReleaseInfo
                        ? `${isBg ? 'Последна версия:' : 'Latest release:'} ${latestReleaseInfo.tag} (${latestReleaseInfo.source}, ${latestReleaseInfo.channel})`
                        : isBg
                        ? 'Проверете манифеста на последното издание.'
                        : 'Query /api/releases/latest for remote manifest.'}
                    </p>
                  </div>
                  <div className="pt-2 border-t border-[var(--surface-border-subtle)] flex items-center justify-between gap-2 flex-wrap">
                    <span className="text-[10.5px] font-mono ink-muted">
                      {agentReachable ? 'Live AEAD RPC' : 'Offline'}
                    </span>
                    <button
                      id="check-host-daemon-btn"
                      type="button"
                      onClick={handleCheckHostDaemon}
                      disabled={isCheckingHostDaemon || isUpdatingAll}
                      className="flex items-center gap-1 px-2.5 py-1 rounded-full text-[11px] font-display font-bold liquid-control-pill ink-primary transition cursor-pointer"
                    >
                      <Search className={`w-3 h-3 text-sky-500 ${isCheckingHostDaemon ? 'animate-spin' : ''}`} />
                      <span>{isCheckingHostDaemon ? (isBg ? 'Проверка...' : 'Checking...') : (isBg ? 'Провери агент' : 'Check Agent')}</span>
                    </button>
                  </div>
                </div>
              </div>

              {/* Sliding Pill Category Filters */}
              <div className="p-1.5 rounded-full glass-liquid-subtle border border-[var(--surface-border-subtle)] flex items-center gap-1 overflow-x-auto scrollbar-none">
                {([
                  { id: 'all', label: isBg ? `Всички (${components.length})` : `All (${components.length})` },
                  { id: 'core_system', label: isBg ? 'Системни компоненти' : 'System & Host Agent' },
                  { id: 'ai_model', label: isBg ? 'Локални AI модели' : 'Local AI Models' },
                ] as const).map((cat) => {
                  const active = filterCategory === cat.id;
                  return (
                    <button
                      key={cat.id}
                      type="button"
                      onClick={() => {
                        triggerHapticFeedback('light');
                        setFilterCategory(cat.id);
                      }}
                      className={`relative px-3.5 py-1.5 rounded-full transition-colors whitespace-nowrap text-xs font-display font-semibold cursor-pointer shrink-0 z-10 ${
                        active ? 'preserve-white' : 'ink-secondary hover:ink-primary'
                      }`}
                    >
                      {active && (
                        <motion.div
                          layoutId="systemUpdateCategoryPill"
                          transition={SPRING_BUBBLY}
                          className="absolute inset-0 rounded-full liquid-hero-btn -z-10 transform-gpu"
                        />
                      )}
                      <span>{cat.label}</span>
                    </button>
                  );
                })}
              </div>

              {/* Real Component Cards */}
              <div className="space-y-2.5">
                {filteredList.map((comp) => {
                  const isUpToDate = comp.status === 'up_to_date' || comp.status === 'completed';
                  const isUpdating = comp.status === 'updating' || comp.status === 'applying';
                  const isTargetChecking = checkingComponentId === comp.id;
                  const isExpanded = expandedCompId === comp.id;
                  const badgeVariant = comp.category === 'ai_model' ? 'squircle-violet' : 'squircle-sky';

                  return (
                    <div
                      key={comp.id}
                      id={`update-comp-${comp.id}`}
                      className={`p-3.5 sm:p-4 rounded-3xl glass-liquid-subtle border transition-all ${
                        isUpdating
                          ? 'border-[var(--theme-accent)]/60 shadow-md'
                          : 'border-[var(--surface-border-subtle)] hover:border-[var(--theme-accent)]/40'
                      }`}
                    >
                      <div className="flex flex-col md:flex-row md:items-start justify-between gap-3">
                        <div className="flex items-start gap-3 min-w-0 flex-1">
                          <div className={`w-9 h-9 squircle-badge ${badgeVariant} shrink-0 mt-0.5`}>
                            {comp.category === 'ai_model' ? <Brain className="w-4 h-4" /> : <Cpu className="w-4 h-4" />}
                          </div>

                          <div className="min-w-0 flex-1 space-y-1.5">
                            <div className="flex items-center gap-2 flex-wrap">
                              <span className="font-display text-xs sm:text-sm font-bold ink-primary break-words">
                                {comp.name}
                              </span>
                              <span className="text-[10px] font-mono px-2 py-0.5 rounded-full liquid-control-pill ink-muted shrink-0">
                                {comp.size}
                              </span>

                              {isUpToDate ? (
                                <span className="inline-flex items-center gap-1 text-[10px] font-mono font-bold px-2.5 py-0.5 rounded-full bg-emerald-500/15 text-emerald-700 dark:text-emerald-300 border border-emerald-500/30 shrink-0">
                                  <CheckCircle2 className="w-3 h-3 shrink-0" />
                                  <span>{comp.currentVersion}</span>
                                </span>
                              ) : comp.status === 'offline' || comp.status === 'error' ? (
                                <span className="inline-flex items-center gap-1 text-[10px] font-mono font-bold px-2.5 py-0.5 rounded-full bg-rose-500/15 text-rose-700 dark:text-rose-300 border border-rose-500/30 shrink-0">
                                  <AlertTriangle className="w-3 h-3 shrink-0" />
                                  <span>{comp.currentVersion}</span>
                                </span>
                              ) : (
                                <span className="inline-flex items-center gap-1 text-[10px] font-mono font-bold px-2.5 py-0.5 rounded-full bg-amber-500/15 text-amber-700 dark:text-amber-300 border border-amber-500/30 shrink-0">
                                  <ArrowDownCircle className="w-3 h-3 shrink-0" />
                                  <span>
                                    {comp.currentVersion} → {comp.latestVersion}
                                  </span>
                                </span>
                              )}
                            </div>

                            <p className="text-xs ink-secondary leading-relaxed break-words">{comp.description}</p>

                            <button
                              type="button"
                              onClick={() => setExpandedCompId((prev) => (prev === comp.id ? null : comp.id))}
                              className="inline-flex items-center gap-1 text-[11px] font-display font-semibold text-[var(--theme-accent)] hover:underline cursor-pointer"
                            >
                              <span>
                                {isExpanded
                                  ? isBg ? 'Скрий детайли и бележки' : 'Hide release notes & verification'
                                  : isBg ? 'Бележки, SHA-256 и огледала' : 'Release notes, SHA-256 & mirrors'}
                              </span>
                              {isExpanded ? <ChevronUp className="w-3.5 h-3.5" /> : <ChevronDown className="w-3.5 h-3.5" />}
                            </button>
                          </div>
                        </div>

                        {/* Actions */}
                        <div className="flex items-center justify-end gap-2 shrink-0 pt-2 md:pt-0 border-t md:border-t-0 border-[var(--surface-border-subtle)]">
                          <button
                            type="button"
                            onClick={() => handleCheckSingleComponent(comp.id)}
                            disabled={isTargetChecking || isUpdating}
                            className="min-h-[34px] flex items-center gap-1.5 px-3 py-1 rounded-full liquid-control-pill font-display text-[11px] font-semibold ink-primary transition cursor-pointer"
                          >
                            <Search className={`w-3 h-3 shrink-0 ${isTargetChecking ? 'animate-spin text-[var(--theme-accent)]' : 'ink-muted'}`} />
                            <span>{isTargetChecking ? (isBg ? 'Проверка...' : 'Checking...') : (isBg ? 'Провери' : 'Check')}</span>
                          </button>

                          {comp.status === 'available' && (
                            <button
                              type="button"
                              onClick={() => handleUpdateSingle(comp.id)}
                              disabled={isUpdating || isUpdatingAll}
                              className="min-h-[34px] flex items-center gap-1.5 px-3.5 py-1 rounded-full liquid-hero-btn preserve-white font-display text-[11px] font-bold transition cursor-pointer disabled:opacity-50"
                            >
                              <ArrowDownCircle className="w-3.5 h-3.5 shrink-0" />
                              <span>{isBg ? 'Обнови' : 'Update'}</span>
                            </button>
                          )}
                          {isUpdating && (
                            <span className="min-h-[34px] inline-flex items-center gap-1.5 px-3 py-1 rounded-full liquid-control-pill font-mono text-[11px] font-bold text-[var(--theme-accent)]">
                              <RefreshCw className="w-3.5 h-3.5 animate-spin shrink-0" />
                              <span>{comp.status === 'applying' ? 'Applying' : `${comp.progress}%`}</span>
                            </span>
                          )}
                        </div>
                      </div>

                      <AnimatePresence initial={false}>
                        {isExpanded && (
                          <motion.div
                            initial={{ height: 0, opacity: 0 }}
                            animate={{ height: 'auto', opacity: 1 }}
                            exit={{ height: 0, opacity: 0 }}
                            className="overflow-hidden"
                          >
                            <div className="mt-3 pt-3 border-t border-[var(--surface-border-subtle)] space-y-2 text-[11px]">
                              <div className="flex flex-wrap items-center gap-1.5 font-mono">
                                <span className="px-2.5 py-0.5 rounded-full liquid-terminal-entry border border-[var(--surface-border-subtle)] ink-secondary">
                                  Current: <strong className="ink-primary">{comp.currentVersion}</strong>
                                </span>
                                <span className="px-2.5 py-0.5 rounded-full liquid-terminal-entry border border-[var(--surface-border-subtle)] ink-secondary">
                                  Latest: <strong className="text-[var(--theme-accent)]">{comp.latestVersion}</strong>
                                </span>
                                {comp.sha256 && (
                                  <span className="px-2.5 py-0.5 rounded-full liquid-terminal-entry border border-[var(--surface-border-subtle)] ink-secondary">
                                    SHA-256: <strong className="ink-primary">{comp.sha256.slice(0, 16)}…</strong>
                                  </span>
                                )}
                                {comp.ed25519Status && (
                                  <span className="px-2.5 py-0.5 rounded-full liquid-terminal-entry border border-[var(--surface-border-subtle)] ink-secondary">
                                    Sig: <strong className="ink-primary">{comp.ed25519Status}</strong>
                                  </span>
                                )}
                              </div>
                              <p className="ink-secondary">{comp.driftDescription} · {comp.compatibilityRequirement}</p>
                              {comp.mirrors && (comp.mirrors.github || comp.mirrors.gitlab || comp.mirrors.local) && (
                                <div className="flex flex-wrap items-center gap-2">
                                  {comp.mirrors.github && (
                                    <a
                                      href={comp.mirrors.github}
                                      target="_blank"
                                      rel="noreferrer"
                                      className="inline-flex items-center gap-1 px-2.5 py-1 rounded-full liquid-control-pill text-[10.5px] font-semibold text-[var(--theme-accent)] hover:underline"
                                    >
                                      <span>GitHub Release</span>
                                      <ExternalLink className="w-3 h-3" />
                                    </a>
                                  )}
                                  {comp.mirrors.gitlab && (
                                    <a
                                      href={comp.mirrors.gitlab}
                                      target="_blank"
                                      rel="noreferrer"
                                      className="inline-flex items-center gap-1 px-2.5 py-1 rounded-full liquid-control-pill text-[10.5px] font-semibold text-[var(--theme-accent)] hover:underline"
                                    >
                                      <span>GitLab Mirror</span>
                                      <ExternalLink className="w-3 h-3" />
                                    </a>
                                  )}
                                </div>
                              )}
                              {comp.releaseNotes && (
                                <div className="p-2.5 rounded-2xl liquid-terminal-entry border border-[var(--surface-border-subtle)] ink-secondary leading-relaxed whitespace-pre-wrap max-h-40 overflow-y-auto bouncy-scroll">
                                  {comp.releaseNotes}
                                </div>
                              )}
                            </div>
                          </motion.div>
                        )}
                      </AnimatePresence>

                      {isUpdating && (
                        <div className="mt-3 w-full bg-[var(--surface-border-subtle)] rounded-full h-2 overflow-hidden">
                          <div
                            className="bg-gradient-to-r from-[var(--theme-accent)] to-[var(--theme-secondary)] h-2 rounded-full transition-all duration-200"
                            style={{ width: `${comp.progress}%` }}
                          />
                        </div>
                      )}
                    </div>
                  );
                })}
              </div>

              {/* Collapsible Orchestration Audit Log Drawer */}
              <div className="rounded-2xl glass-liquid-subtle border border-[var(--surface-border-subtle)] overflow-hidden">
                <button
                  type="button"
                  onClick={() => {
                    triggerHapticFeedback('light');
                    setShowAuditLog((v) => !v);
                  }}
                  className="w-full px-4 py-3 flex items-center justify-between gap-2 text-xs font-display font-bold ink-primary hover:bg-[var(--surface-pill-hover)] transition cursor-pointer"
                >
                  <span className="flex items-center gap-2">
                    <Terminal className="w-4 h-4 text-[var(--theme-accent)] shrink-0" />
                    <span>{isBg ? 'Журнал на обновленията' : 'Update Orchestration & Verification Log'}</span>
                    <span className="px-2 py-0.5 rounded-full text-[10px] font-mono liquid-control-pill ink-muted tabular-nums">
                      {updateLogs.length}
                    </span>
                  </span>
                  {showAuditLog ? <ChevronUp className="w-4 h-4 ink-muted shrink-0" /> : <ChevronDown className="w-4 h-4 ink-muted shrink-0" />}
                </button>
                <AnimatePresence initial={false}>
                  {showAuditLog && (
                    <motion.div
                      initial={{ height: 0, opacity: 0 }}
                      animate={{ height: 'auto', opacity: 1 }}
                      exit={{ height: 0, opacity: 0 }}
                      className="overflow-hidden border-t border-[var(--surface-border-subtle)]"
                    >
                      <div className="p-3">
                        <div className="liquid-terminal-entry rounded-xl p-3 max-h-36 overflow-y-auto bouncy-scroll space-y-1 border border-[var(--surface-border-subtle)] ink-secondary font-mono text-[10.5px]">
                          {updateLogs.slice(-16).map((entry) => (
                            <div key={entry.id} className="leading-snug break-words">
                              {entry.text}
                            </div>
                          ))}
                        </div>
                      </div>
                    </motion.div>
                  )}
                </AnimatePresence>
              </div>
            </div>
          </motion.div>
        </div>
      )}
    </AnimatePresence>
  );
};
