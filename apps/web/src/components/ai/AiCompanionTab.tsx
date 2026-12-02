import React, { useState, useRef, useEffect, useMemo, useCallback } from 'react';
import { motion, AnimatePresence } from 'motion/react';
import {
  ArrowUp,
  Square,
  Trash2,
  Copy,
  Check,
  Sparkles,
  Shield,
  Bot,
  Clock,
  Monitor,
  CheckCircle2,
  AlertTriangle,
  Play,
  Brain,
  HardDrive,
  Zap,
  Eye,
  Activity,
  Clipboard,
  Power,
  Layers,
  Users,
  Plus,
  X,
  RotateCcw,
  ChevronDown,
  Globe,
  Cpu,
} from 'lucide-react';
import { HostDevice, WolSchedule } from '../../types';
import { triggerHapticFeedback } from '../../services/hapticService';
import { copyToClipboard } from '../../utils/clipboard';
import { buildHostWsUri, getStoredAuthToken } from '../../services/securityService';
import { useTranslation } from '../../i18n/useTranslation';
import { useUIStore } from '../../store/uiStore';
import { ThemeQuickControls } from '../ui/ThemeQuickControls';
import { SPRING_JELLY, SPRING_POP } from '../../utils/springPhysics';
import {
  AiProvidersDrawer,
  AiMemoryDrawer,
  AiRoutinesDrawer,
  AiModelEntry,
  PublicProviderStatus,
  HostAiMemoryRecord,
  AiRoutine,
  AppRef,
} from './AiCompanionDrawers';

type AutonomyMode = 'ask_always' | 'smart_auto' | 'full_auto';
type TargetScopeMode = 'single' | 'selected' | 'all' | 'group';

interface HostGroup {
  id: string;
  name: string;
  hostIds: string[];
  color?: string;
}

interface PerHostResult {
  hostId: string;
  hostName: string;
  hostIp: string;
  status:
    | 'success'
    | 'needs_choice'
    | 'offline'
    | 'blocked'
    | 'requires_confirmation'
    | 'requires_hitl'
    | 'error'
    | 'pending';
  summary: string;
  output?: string;
  durationMs?: number;
  wakeable?: boolean;
  mac?: string;
  app?: AppRef;
}

interface ActionPlanStep {
  id: string;
  tool: string;
  label: string;
  args: Record<string, any>;
  targetHostIds: string[];
  targetNames: string[];
  risk: 'safe' | 'moderate' | 'high';
  scopeExpansion?: boolean;
  status: 'pending' | 'executed' | 'partial' | 'cancelled' | 'failed';
  results?: PerHostResult[];
}

interface DisambiguationPrompt {
  id: string;
  hostId: string;
  hostName: string;
  hostIp: string;
  hostPort?: number;
  category: string;
  url?: string;
  choices: AppRef[];
  resolved?: boolean;
  chosenAppName?: string;
}

interface MemoryChangeEvent {
  id: string;
  hostId: string;
  hostName: string;
  kind: string;
  summary: string;
  undoPayload?: Record<string, any>;
  undone?: boolean;
}

interface CompanionMessage {
  id: string;
  role: 'user' | 'model';
  content: string;
  timestamp: number;
  modelUsed?: string;
  providerUsed?: string;
  durationMs?: number;
  stepsExecuted?: number;
  targetedHosts?: Array<{ id: string; name: string; isOnline: boolean }>;
  offlineTargets?: Array<{ id: string; name: string; mac?: string; wakeable: boolean }>;
  planSteps?: ActionPlanStep[];
  disambiguations?: DisambiguationPrompt[];
  memoryEvents?: MemoryChangeEvent[];
  capturedImages?: Array<{ hostId: string; hostName: string; mime: string; base64: string }>;
}

export interface AiCompanionTabProps {
  hosts: HostDevice[];
  selectedTarget: string;
  onSelectHost?: (hostId: string) => void;
  onSendWol?: (device: HostDevice) => void;
  onToast?: (msg: string) => void;
  wolSchedules?: WolSchedule[];
}

const CHAT_STORAGE_KEY = 'ai_net_companion_messages_v1';
const AUTONOMY_STORAGE_KEY = 'ai_net_companion_autonomy_v1';
const SCOPE_STORAGE_KEY = 'ai_net_companion_scope_v1';

const AiCompanionTabComponent: React.FC<AiCompanionTabProps> = ({
  hosts,
  selectedTarget,
  onSelectHost,
  onToast,
}) => {
  const { language } = useTranslation();
  const isBg = language === 'bg';

  const selectedModel = useUIStore((s) => s.selectedModel);
  const setSelectedModel = useUIStore((s) => s.setSelectedModel);
  const pendingChatPrompt = useUIStore((s) => s.pendingChatPrompt);
  const setPendingChatPrompt = useUIStore((s) => s.setPendingChatPrompt);
  const pendingAiContext = useUIStore((s) => s.pendingAiContext);
  const setPendingAiContext = useUIStore((s) => s.setPendingAiContext);

  // Provider, Model, Memory, Groups & Routines state
  const [providers, setProviders] = useState<PublicProviderStatus[]>([]);
  const [models, setModels] = useState<AiModelEntry[]>([]);
  const [discoveredModels, setDiscoveredModels] = useState<AiModelEntry[]>([]);
  const [memoryMap, setMemoryMap] = useState<Record<string, HostAiMemoryRecord>>({});
  const [groups, setGroups] = useState<HostGroup[]>([]);
  const [routines, setRoutines] = useState<AiRoutine[]>([]);

  // Targeting state
  const [scope, setScope] = useState<TargetScopeMode>(() => {
    try {
      const saved = localStorage.getItem(SCOPE_STORAGE_KEY) as TargetScopeMode;
      if (saved && ['single', 'selected', 'all', 'group'].includes(saved)) return saved;
    } catch {}
    return 'single';
  });
  const [selectedHostIds, setSelectedHostIds] = useState<string[]>(() =>
    selectedTarget ? [selectedTarget] : hosts[0] ? [hosts[0].id] : []
  );
  const [activeGroupId, setActiveGroupId] = useState<string>('');
  const [showTargetPicker, setShowTargetPicker] = useState(false);
  const [newGroupName, setNewGroupName] = useState('');

  // Autonomy state
  const [autonomy, setAutonomy] = useState<AutonomyMode>(() => {
    try {
      const saved = localStorage.getItem(AUTONOMY_STORAGE_KEY) as AutonomyMode;
      if (saved && ['ask_always', 'smart_auto', 'full_auto'].includes(saved)) return saved;
    } catch {}
    return 'smart_auto';
  });

  // Drawers & utility popovers
  const [showProvidersDrawer, setShowProvidersDrawer] = useState(false);
  const [showMemoryDrawer, setShowMemoryDrawer] = useState(false);
  const [showRoutinesDrawer, setShowRoutinesDrawer] = useState(false);
  const [showClipboardPanel, setShowClipboardPanel] = useState(false);
  const [clipTextDraft, setClipTextDraft] = useState('');
  const [clipSourceHostId, setClipSourceHostId] = useState<string>(selectedTarget || hosts[0]?.id || '');

  // Vision attachment toggle
  const [attachVisionNext, setAttachVisionNext] = useState(false);
  const [pendingImages, setPendingImages] = useState<Array<{ hostId: string; hostName: string; mime: string; base64: string }>>([]);

  // Per-card local checkbox states for plan approval & remember choice
  const [planHostChecks, setPlanHostChecks] = useState<Record<string, string[]>>({});
  const [rememberChoiceMap, setRememberChoiceMap] = useState<Record<string, boolean>>({});
  const [busyStepId, setBusyStepId] = useState<string | null>(null);

  const welcomeMessage = useMemo<CompanionMessage>(
    () => ({
      id: 'welcome-ai',
      role: 'model',
      content: isBg
        ? 'Здравейте! Аз съм Вашият **AI NetController Companion**.\n\nМога да управлявам **1 компютър, избрана група или всички компютри едновременно**, помня настройките на всеки компютър поотделно (напр. кой браузър да отварям — Zen, Chrome, Firefox), виждам екраните и правя диагностика с облачни API ключове или локални Open-Source модели.'
        : 'Hello! I am your **AI NetController Companion**.\n\nI can control **a single PC, a chosen subset, or all PCs at once**, remember preferences per PC individually (like which default browser to open — Zen, Chrome, Firefox), inspect live screens, run fleet health audits, and work with your own API keys or self-hosted open-source models.',
      timestamp: Date.now(),
      modelUsed: selectedModel || 'gemini-2.5-flash',
    }),
    [isBg, selectedModel]
  );

  const [messages, setMessages] = useState<CompanionMessage[]>(() => {
    try {
      const saved = localStorage.getItem(CHAT_STORAGE_KEY);
      if (saved) {
        const parsed = JSON.parse(saved);
        if (Array.isArray(parsed) && parsed.length > 0) return parsed;
      }
    } catch {}
    return [welcomeMessage];
  });

  const [inputPrompt, setInputPrompt] = useState('');
  const [isLoading, setIsLoading] = useState(false);
  const [copiedId, setCopiedId] = useState<string | null>(null);
  const [confirmClear, setConfirmClear] = useState(false);

  const scrollRef = useRef<HTMLDivElement>(null);
  const textareaRef = useRef<HTMLTextAreaElement>(null);
  const abortRef = useRef<AbortController | null>(null);
  const copiedTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);

  useEffect(() => {
    return () => {
      abortRef.current?.abort();
      if (copiedTimerRef.current) clearTimeout(copiedTimerRef.current);
    };
  }, []);

  // Hydrate backend providers, models, memory, groups, routines
  const refreshProviders = useCallback(async () => {
    try {
      const res = await fetch('/api/ai/providers', { credentials: 'include' });
      if (res.ok) {
        const data = await res.json();
        if (Array.isArray(data.providers)) setProviders(data.providers);
        if (Array.isArray(data.models)) setModels(data.models);
      }
    } catch {}
  }, []);

  const refreshMemory = useCallback(async () => {
    try {
      const res = await fetch('/api/ai/memory', { credentials: 'include' });
      if (res.ok) {
        const data = await res.json();
        if (data.memory && typeof data.memory === 'object') setMemoryMap(data.memory);
      }
    } catch {}
  }, []);

  const refreshGroupsAndRoutines = useCallback(async () => {
    try {
      const [gRes, rRes] = await Promise.all([
        fetch('/api/ai/groups', { credentials: 'include' }),
        fetch('/api/ai/routines', { credentials: 'include' }),
      ]);
      if (gRes.ok) {
        const gd = await gRes.json();
        if (Array.isArray(gd.groups)) setGroups(gd.groups);
      }
      if (rRes.ok) {
        const rd = await rRes.json();
        if (Array.isArray(rd.routines)) setRoutines(rd.routines);
      }
    } catch {}
  }, []);

  useEffect(() => {
    void refreshProviders();
    void refreshMemory();
    void refreshGroupsAndRoutines();
  }, [refreshProviders, refreshMemory, refreshGroupsAndRoutines]);

  // Keep selectedHostIds aligned when fleet loads
  useEffect(() => {
    if (hosts.length > 0 && selectedHostIds.length === 0) {
      setSelectedHostIds([selectedTarget || hosts[0].id]);
    }
  }, [hosts, selectedTarget, selectedHostIds.length]);

  useEffect(() => {
    if (scrollRef.current) {
      scrollRef.current.scrollTo({ top: scrollRef.current.scrollHeight, behavior: 'smooth' });
    }
  }, [messages, isLoading]);

  useEffect(() => {
    if (messages.length <= 1 && !messages.some((m) => m.role === 'user')) return;
    try {
      // Strip large base64 screenshots from localStorage persistence
      const compact = messages.slice(-24).map((m) => ({
        ...m,
        capturedImages: undefined,
      }));
      localStorage.setItem(CHAT_STORAGE_KEY, JSON.stringify(compact));
    } catch {}
  }, [messages]);

  // Build host payload enriched with per-host session auth tokens for multi-PC fan-out
  const buildFleetPayload = useCallback(() => {
    return hosts.map((h) => {
      const uri = buildHostWsUri(h.ip, h.port || 8765);
      const token = getStoredAuthToken(uri) || getStoredAuthToken();
      return {
        id: h.id,
        name: h.name,
        ip: h.ip,
        port: h.port || 8765,
        mac: h.mac,
        os: h.os,
        isOnline: h.isOnline,
        ping: h.ping,
        cpuUsage: h.cpuUsage,
        ramUsage: h.ramUsage,
        diskUsage: h.diskUsage,
        tags: h.tags,
        ...(token ? { authToken: token } : {}),
      };
    });
  }, [hosts]);

  // Compute active targeted hosts for header badges
  const activeTargetedHosts = useMemo(() => {
    if (scope === 'all') return hosts;
    if (scope === 'group' && activeGroupId) {
      const grp = groups.find((g) => g.id === activeGroupId);
      const set = new Set(grp?.hostIds || []);
      return hosts.filter((h) => set.has(h.id));
    }
    if (scope === 'selected') {
      const set = new Set(selectedHostIds);
      return hosts.filter((h) => set.has(h.id));
    }
    const id = selectedHostIds[0] || selectedTarget || hosts[0]?.id;
    const found = hosts.find((h) => h.id === id);
    return found ? [found] : [];
  }, [scope, hosts, activeGroupId, groups, selectedHostIds, selectedTarget]);

  const totalMemoryCount = useMemo(() => {
    let count = 0;
    const ids = ['__global__', ...activeTargetedHosts.map((h) => h.id)];
    for (const id of ids) {
      const rec = memoryMap[id];
      if (!rec) continue;
      count += Object.keys(rec.defaults || {}).length + (rec.persistent?.length || 0);
    }
    return count;
  }, [memoryMap, activeTargetedHosts]);

  // Inline @mention suggestions
  const mentionSuggestions = useMemo(() => {
    const match = /(?:^|\s)@([A-Za-z0-9._-]*)$/.exec(inputPrompt);
    if (!match) return [];
    const q = match[1].toLowerCase();
    const list: Array<{ token: string; label: string; sub: string }> = [
      { token: '@All', label: '@All', sub: isBg ? `Всички PC (${hosts.length})` : `All PCs (${hosts.length})` },
      ...groups.map((g) => ({
        token: `@${g.name.replace(/\s+/g, '-')}`,
        label: `@${g.name}`,
        sub: `${g.hostIds.length} PC(s)`,
      })),
      ...hosts.map((h) => ({
        token: `@${h.id}`,
        label: `@${h.name}`,
        sub: `${h.ip} · ${h.isOnline ? 'Online' : 'Sleeping'}`,
      })),
    ];
    return list.filter((x) => x.token.toLowerCase().includes(`@${q}`) || x.label.toLowerCase().includes(q)).slice(0, 6);
  }, [inputPrompt, hosts, groups, isBg]);

  const insertMention = (token: string) => {
    setInputPrompt((prev) => prev.replace(/@([A-Za-z0-9._-]*)$/, `${token} `));
    textareaRef.current?.focus();
  };

  const handleScopeChange = (next: TargetScopeMode) => {
    triggerHapticFeedback('selection');
    setScope(next);
    try {
      localStorage.setItem(SCOPE_STORAGE_KEY, next);
    } catch {}
    if (next === 'selected' || next === 'group' || next === 'single') {
      setShowTargetPicker(true);
    } else {
      setShowTargetPicker(false);
    }
  };

  const toggleHostInSubset = (hostId: string) => {
    triggerHapticFeedback('light');
    if (scope === 'single') {
      setSelectedHostIds([hostId]);
      onSelectHost?.(hostId);
      setShowTargetPicker(false);
      return;
    }
    setSelectedHostIds((prev) =>
      prev.includes(hostId) ? (prev.length > 1 ? prev.filter((id) => id !== hostId) : prev) : [...prev, hostId]
    );
  };

  const handleCreateGroup = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!newGroupName.trim() || selectedHostIds.length === 0) return;
    try {
      const res = await fetch('/api/ai/groups', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify({ name: newGroupName.trim(), hostIds: selectedHostIds }),
      });
      if (res.ok) {
        const data = await res.json().catch(() => ({}));
        if (Array.isArray(data.groups)) {
          setGroups(data.groups);
          const created = data.groups[data.groups.length - 1];
          if (created) {
            setActiveGroupId(created.id);
            setScope('group');
          }
        }
        setNewGroupName('');
        onToast?.(isBg ? '✓ Групата е създадена' : '✓ Saved PC group');
      } else {
        onToast?.(isBg ? 'Грешка при създаване на групата' : 'Failed to save PC group');
      }
    } catch {
      onToast?.(isBg ? 'Няма връзка със сървъра' : 'Failed to reach control server');
    }
  };

  const handleDeleteGroup = async (id: string) => {
    try {
      const res = await fetch(`/api/ai/groups/${encodeURIComponent(id)}`, { method: 'DELETE', credentials: 'include' });
      if (res.ok) {
        const data = await res.json().catch(() => ({}));
        if (Array.isArray(data.groups)) setGroups(data.groups);
        if (activeGroupId === id) setActiveGroupId('');
      } else {
        onToast?.(isBg ? 'Грешка при изтриване на групата' : 'Failed to delete PC group');
      }
    } catch {
      onToast?.(isBg ? 'Няма връзка със сървъра' : 'Failed to reach control server');
    }
  };

  const sendMessage = useCallback(
    async (
      overrideText?: string,
      opts?: {
        scopeOverride?: TargetScopeMode;
        targetIdsOverride?: string[];
        attachScreen?: boolean;
        extraImages?: Array<{ hostId: string; hostName: string; mime: string; base64: string }>;
      }
    ) => {
      const text = (overrideText ?? inputPrompt).trim();
      if (!text || isLoading) return;
      triggerHapticFeedback('light');
      if (overrideText === undefined) setInputPrompt('');

      const attachedImgs = [...pendingImages, ...(opts?.extraImages || [])];
      const shouldGrabScreen = Boolean(opts?.attachScreen ?? attachVisionNext);
      setAttachVisionNext(false);
      setPendingImages([]);

      const userMsg: CompanionMessage = {
        id: `user-${Date.now()}`,
        role: 'user',
        content: text,
        timestamp: Date.now(),
        capturedImages: attachedImgs.length > 0 ? attachedImgs : undefined,
      };
      const nextThread = [...messages, userMsg];
      setMessages(nextThread);
      setIsLoading(true);

      if (abortRef.current) abortRef.current.abort();
      const ctrl = new AbortController();
      abortRef.current = ctrl;

      try {
        const res = await fetch('/api/ai/chat', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          credentials: 'include',
          signal: ctrl.signal,
          body: JSON.stringify({
            messages: nextThread.slice(-16).map((m) => ({
              role: m.role,
              content: m.content,
              ...(m.capturedImages?.length
                ? { images: m.capturedImages.map((img) => ({ mime: img.mime, base64: img.base64 })) }
                : {}),
            })),
            model: selectedModel || 'gemini-2.5-flash',
            scope: opts?.scopeOverride || scope,
            selectedHostIds: opts?.targetIdsOverride || selectedHostIds,
            groupId: activeGroupId || undefined,
            autonomy,
            hosts: buildFleetPayload(),
            language,
            attachScreenFromTargets: shouldGrabScreen,
          }),
        });

        const data = await res.json().catch(() => ({}));
        if (!res.ok) {
          throw new Error(data.error || `HTTP ${res.status}`);
        }

        const botMsg: CompanionMessage = {
          id: `bot-${Date.now()}`,
          role: 'model',
          content: data.reply || '',
          timestamp: Date.now(),
          modelUsed: data.modelUsed || selectedModel,
          providerUsed: data.providerUsed,
          durationMs: data.durationMs,
          stepsExecuted: data.stepsExecuted,
          targetedHosts: data.targetedHosts,
          offlineTargets: data.offlineTargets,
          planSteps: data.planSteps,
          disambiguations: data.disambiguations,
          memoryEvents: data.memoryEvents,
          capturedImages: data.capturedImages,
        };

        // Pre-populate per-PC checkboxes for any pending plan steps & remember toggles for disambiguations
        if (Array.isArray(data.planSteps)) {
          const checks: Record<string, string[]> = {};
          for (const st of data.planSteps) {
            if (st.status === 'pending') checks[st.id] = [...(st.targetHostIds || [])];
          }
          setPlanHostChecks((prev) => ({ ...prev, ...checks }));
        }
        if (Array.isArray(data.disambiguations)) {
          const rem: Record<string, boolean> = {};
          for (const d of data.disambiguations) rem[d.id] = true;
          setRememberChoiceMap((prev) => ({ ...prev, ...rem }));
        }
        if (Array.isArray(data.memoryEvents) && data.memoryEvents.length > 0) {
          void refreshMemory();
        }

        setMessages((prev) => [...prev, botMsg]);
        triggerHapticFeedback('medium');
      } catch (err: any) {
        if (err?.name === 'AbortError') return;
        setMessages((prev) => [
          ...prev,
          {
            id: `err-${Date.now()}`,
            role: 'model',
            content: isBg
              ? `⚠️ Грешка от AI двигателя: ${err?.message || 'Unknown error'}`
              : `⚠️ AI Engine error: ${err?.message || 'Unknown error'}`,
            timestamp: Date.now(),
            modelUsed: selectedModel,
          },
        ]);
        triggerHapticFeedback('warning');
      } finally {
        setIsLoading(false);
        abortRef.current = null;
      }
    },
    [
      inputPrompt,
      isLoading,
      pendingImages,
      attachVisionNext,
      messages,
      selectedModel,
      scope,
      selectedHostIds,
      activeGroupId,
      autonomy,
      buildFleetPayload,
      language,
      refreshMemory,
      isBg,
    ]
  );

  // Consume contextual jumps from Fleet Cards, Terminal Errors, Screen Viewer & Omnibar
  useEffect(() => {
    if (pendingAiContext && !isLoading) {
      const ctx = pendingAiContext;
      setPendingAiContext(null);
      if (ctx.scope) setScope(ctx.scope);
      if (ctx.targetHostIds?.length) setSelectedHostIds(ctx.targetHostIds);
      if (ctx.attachedImage) setPendingImages([ctx.attachedImage]);
      if (ctx.prompt) {
        if (ctx.autoSend !== false) {
          void sendMessage(ctx.prompt, {
            scopeOverride: ctx.scope,
            targetIdsOverride: ctx.targetHostIds,
            attachScreen: ctx.attachScreen,
            extraImages: ctx.attachedImage ? [ctx.attachedImage] : undefined,
          });
        } else {
          setInputPrompt(ctx.prompt);
          if (ctx.attachScreen) setAttachVisionNext(true);
        }
      } else if (ctx.attachScreen) {
        setAttachVisionNext(true);
      }
    }
  }, [pendingAiContext, isLoading, setPendingAiContext, sendMessage]);

  useEffect(() => {
    if (pendingChatPrompt && !isLoading) {
      const p = pendingChatPrompt;
      setPendingChatPrompt(null);
      void sendMessage(p);
    }
  }, [pendingChatPrompt, isLoading, setPendingChatPrompt, sendMessage]);

  // Resolve interactive Disambiguation Choice Card (e.g. Zen vs Chrome vs Firefox)
  const handleResolveChoice = async (msgId: string, card: DisambiguationPrompt, app: AppRef) => {
    const remember = rememberChoiceMap[card.id] !== false;
    setBusyStepId(card.id);
    const fleetPayload = buildFleetPayload();
    const hostObj = fleetPayload.find((h) => h.id === card.hostId) || {
      id: card.hostId,
      name: card.hostName,
      ip: card.hostIp,
      port: card.hostPort || 8765,
    };
    try {
      const res = await fetch('/api/ai/resolve-choice', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify({ host: hostObj, category: card.category, app, url: card.url, remember }),
      });
      const data = await res.json().catch(() => ({}));
      const succeeded = Boolean(res.ok && data.success);
      if (succeeded) {
        setMessages((prev) =>
          prev.map((m) => {
            if (m.id !== msgId) return m;
            return {
              ...m,
              disambiguations: m.disambiguations?.map((d) =>
                d.id === card.id ? { ...d, resolved: true, chosenAppName: app.name } : d
              ),
              memoryEvents: data.memoryEvent ? [...(m.memoryEvents || []), data.memoryEvent] : m.memoryEvents,
            };
          })
        );
        if (remember) void refreshMemory();
      }
      onToast?.(
        succeeded
          ? isBg
            ? `✓ Стартиран ${app.name} на ${card.hostName}${remember ? ' (запомнен по подразбиране)' : ''}`
            : `✓ Launched ${app.name} on ${card.hostName}${remember ? ' (remembered as default)' : ''}`
          : data.result?.summary || data.error || (isBg ? 'Грешка при стартиране' : 'Launch failed')
      );
      triggerHapticFeedback(succeeded ? 'heavy' : 'warning');
    } catch {
      onToast?.('Failed to reach control server');
    } finally {
      setBusyStepId(null);
    }
  };

  // Execute approved ActionPlanStep on checked PCs
  const handleExecutePlanStep = async (msgId: string, step: ActionPlanStep) => {
    const checkedIds = planHostChecks[step.id] || step.targetHostIds;
    if (checkedIds.length === 0) return;
    setBusyStepId(step.id);
    const fleetPayload = buildFleetPayload();
    const targets = fleetPayload.filter((h) => checkedIds.includes(h.id));
    try {
      const res = await fetch('/api/ai/execute-plan', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify({ tool: step.tool, args: step.args, targets, allHosts: fleetPayload }),
      });
      const data = await res.json().catch(() => ({}));
      const results: PerHostResult[] = Array.isArray(data.results) ? data.results : [];
      const allOk = results.length > 0 && results.every((r) => r.status === 'success');
      const anyOk = results.some((r) => r.status === 'success');

      setMessages((prev) =>
        prev.map((m) => {
          if (m.id !== msgId) return m;
          return {
            ...m,
            planSteps: m.planSteps?.map((ps) =>
              ps.id === step.id
                ? { ...ps, status: allOk ? 'executed' : anyOk ? 'partial' : 'failed', results }
                : ps
            ),
            disambiguations: data.disambiguations?.length
              ? [...(m.disambiguations || []), ...data.disambiguations]
              : m.disambiguations,
            memoryEvents: data.memoryEvents?.length
              ? [...(m.memoryEvents || []), ...data.memoryEvents]
              : m.memoryEvents,
          };
        })
      );
      triggerHapticFeedback(anyOk ? 'heavy' : 'warning');
    } catch {
      onToast?.('Plan execution failed');
    } finally {
      setBusyStepId(null);
    }
  };

  const handleCancelPlanStep = (msgId: string, stepId: string) => {
    setMessages((prev) =>
      prev.map((m) =>
        m.id === msgId
          ? { ...m, planSteps: m.planSteps?.map((ps) => (ps.id === stepId ? { ...ps, status: 'cancelled' } : ps)) }
          : m
      )
    );
  };

  // Wake sleeping/offline PCs via WoL and retry the step
  const handleWakeAndRetry = async (
    msgId: string,
    offlineIds: string[],
    retryStep?: ActionPlanStep
  ) => {
    const fleetPayload = buildFleetPayload();
    const targets = fleetPayload.filter((h) => offlineIds.includes(h.id) && h.mac);
    if (targets.length === 0) return;
    setBusyStepId(`wake-${msgId}`);
    onToast?.(isBg ? `Изпращане на WoL към ${targets.length} PC...` : `Waking ${targets.length} sleeping PC(s) via WoL...`);
    try {
      const res = await fetch('/api/ai/wake-and-retry', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify({
          hosts: targets,
          retryTool: retryStep?.tool,
          retryArgs: retryStep?.args,
          waitOnline: Boolean(retryStep),
        }),
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok || !data.success) {
        onToast?.(
          data.error ||
            data.wakeResults?.[0]?.summary ||
            (isBg ? 'Грешка при Wake-on-LAN' : 'Wake-on-LAN failed')
        );
        triggerHapticFeedback('warning');
        return;
      }
      if (data.retryResults && retryStep) {
        setMessages((prev) =>
          prev.map((m) =>
            m.id === msgId
              ? {
                  ...m,
                  planSteps: m.planSteps?.map((ps) =>
                    ps.id === retryStep.id
                      ? { ...ps, results: [...(ps.results || []).filter((r) => r.status !== 'offline'), ...data.retryResults] }
                      : ps
                  ),
                }
              : m
          )
        );
      }
      onToast?.(isBg ? '✓ WoL пакетите са изпратени!' : '✓ Wake-on-LAN dispatched!');
      triggerHapticFeedback('heavy');
    } catch {
      onToast?.('WoL dispatch error');
    } finally {
      setBusyStepId(null);
    }
  };

  const handleUndoMemory = async (msgId: string, ev: MemoryChangeEvent) => {
    if (!ev.undoPayload || !ev.undoPayload.hostId) return;
    const hostObj = buildFleetPayload().find((h) => h.id === ev.undoPayload!.hostId);
    try {
      const res = await fetch(`/api/ai/memory/${encodeURIComponent(String(ev.undoPayload.hostId))}/update`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify({ ...ev.undoPayload, ...(hostObj ? { host: hostObj } : {}) }),
      });
      if (!res.ok) {
        onToast?.(isBg ? 'Грешка при отмяна на промяната в паметта' : 'Failed to undo memory change');
        return;
      }
      setMessages((prev) =>
        prev.map((m) =>
          m.id === msgId
            ? { ...m, memoryEvents: m.memoryEvents?.map((x) => (x.id === ev.id ? { ...x, undone: true } : x)) }
            : m
        )
      );
      void refreshMemory();
      onToast?.(isBg ? '↩ Промяната в паметта е отменена' : '↩ Undid memory change');
    } catch {
      onToast?.(isBg ? 'Няма връзка със сървъра' : 'Failed to reach control server');
    }
  };

  // Cross-PC Smart Clipboard Relay
  const handleClipboardPush = async (fromSourceHost: boolean) => {
    const fleetPayload = buildFleetPayload();
    const targets = fleetPayload.filter((h) => activeTargetedHosts.some((a) => a.id === h.id) && h.isOnline);
    if (targets.length === 0) {
      onToast?.(isBg ? 'Няма онлайн целеви компютри' : 'No online target PCs selected');
      return;
    }
    const sourceHost = fromSourceHost ? fleetPayload.find((h) => h.id === clipSourceHostId) : undefined;
    try {
      const res = await fetch('/api/ai/clipboard-relay', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify({ sourceHost, targetHosts: targets, text: fromSourceHost ? '' : clipTextDraft }),
      });
      const data = await res.json().catch(() => ({}));
      if (res.ok && data.success) {
        onToast?.(
          isBg
            ? `✓ Клипбордът е синхронизиран към ${targets.length} PC`
            : `✓ Synced clipboard to ${targets.length} PC(s)`
        );
        setShowClipboardPanel(false);
      } else {
        onToast?.(data.error || 'Clipboard relay failed');
      }
    } catch {
      onToast?.(isBg ? 'Няма връзка със сървъра' : 'Failed to reach control server');
    }
  };

  const activeModelObj = [...models, ...discoveredModels].find((m) => m.id === selectedModel);
  const activeProvRecord = providers.find((p) => p.id === activeModelObj?.provider);
  const needsAiSetup =
    providers.length > 0 &&
    Boolean(
      activeProvRecord?.requiresApiKey
        ? !activeProvRecord.hasApiKey
        : !providers.some((p) => p.hasApiKey) &&
            discoveredModels.length === 0 &&
            !activeModelObj?.isFreeTier &&
            !activeModelObj?.isSelfHosted
    );
  const autonomyLabels: Record<AutonomyMode, { en: string; bg: string; cls: string }> = {
    ask_always: { en: 'Ask', bg: 'Питай', cls: 'liquid-control-pill ink-secondary' },
    smart_auto: { en: 'Smart Auto', bg: 'Умен Авто', cls: 'bg-cyan-500/16 border border-cyan-500/40 text-cyan-700 dark:text-cyan-400' },
    full_auto: { en: 'Full Auto', bg: 'Пълен Авто', cls: 'squircle-emerald preserve-white' },
  };
  const cycleAutonomy = () => {
    const order: AutonomyMode[] = ['ask_always', 'smart_auto', 'full_auto'];
    const next = order[(order.indexOf(autonomy) + 1) % order.length];
    triggerHapticFeedback('selection');
    setAutonomy(next);
    try {
      localStorage.setItem(AUTONOMY_STORAGE_KEY, next);
    } catch {}
  };

  const renderMarkdown = (text: string, msgId: string) => {
    const parts = text.split(/(```[\s\S]*?```)/g);
    return parts.map((part, idx) => {
      if (part.startsWith('```') && part.endsWith('```')) {
        const lines = part.slice(3, -3).trim().split('\n');
        const first = lines[0]?.trim() || '';
        const hasLang = /^[a-z0-9_-]+$/i.test(first);
        const code = (hasLang ? lines.slice(1) : lines).join('\n');
        const copyKey = `c-${msgId}-${idx}`;
        return (
          <div key={idx} className="my-2 rounded-xl liquid-terminal-entry border border-[var(--surface-border-subtle)] overflow-hidden text-[12px] font-mono">
            <div className="flex items-center justify-between px-3 py-1 border-b border-[var(--surface-border-subtle)] text-[10px] ink-muted">
              <span className="uppercase text-cyan-400 font-semibold">{hasLang ? first : 'CODE'}</span>
              <button
                type="button"
                onClick={() => {
                  copyToClipboard(code);
                  setCopiedId(copyKey);
                  if (copiedTimerRef.current) clearTimeout(copiedTimerRef.current);
                  copiedTimerRef.current = setTimeout(() => {
                    copiedTimerRef.current = null;
                    setCopiedId((prev) => (prev === copyKey ? null : prev));
                  }, 1500);
                }}
                className="flex items-center gap-1 cursor-pointer hover:ink-primary"
              >
                {copiedId === copyKey ? <Check className="w-3 h-3 text-emerald-400" /> : <Copy className="w-3 h-3" />}
                <span>{copiedId === copyKey ? 'Copied' : 'Copy'}</span>
              </button>
            </div>
            <pre className="p-3 overflow-x-auto select-text leading-relaxed">
              <code>{code}</code>
            </pre>
          </div>
        );
      }
      const tokens = part.split(/(\*\*[^*\n]+\*\*|`[^`\n]+`)/g);
      return (
        <div key={idx} className="whitespace-pre-wrap select-text leading-relaxed">
          {tokens.map((tok, ti) => {
            if (tok.startsWith('**') && tok.endsWith('**') && tok.length > 4) {
              return <strong key={ti} className="font-bold ink-primary">{tok.slice(2, -2)}</strong>;
            }
            if (tok.startsWith('`') && tok.endsWith('`') && tok.length > 2) {
              return (
                <code key={ti} className="px-1.5 py-0.5 rounded-md bg-cyan-500/12 border border-cyan-400/25 font-mono text-[0.9em] text-cyan-400">
                  {tok.slice(1, -1)}
                </code>
              );
            }
            return <React.Fragment key={ti}>{tok}</React.Fragment>;
          })}
        </div>
      );
    });
  };

  return (
    <div className="flex-1 flex flex-col justify-between w-full max-w-5xl 2xl:max-w-7xl mx-auto pb-1 select-none gap-2">
      {/* 1. HEADER: AI Companion Identity + Model Picker + Autonomy + Memory & Routines */}
      <header className="flex-none py-2.5 px-3.5 rounded-[26px] glass-liquid-elevated liquid-capsule-refract flex items-center justify-between gap-2 flex-wrap">
        <div className="flex items-center gap-2.5 min-w-0">
          <div className="w-10 h-10 squircle-badge squircle-violet flex items-center justify-center shrink-0">
            <Sparkles className="w-4.5 h-4.5 icon-sparkle-live" />
          </div>
          <div className="min-w-0">
            <h2 className="font-display text-xs sm:text-sm font-extrabold ink-primary tracking-tight truncate">
              AI Companion
            </h2>
            <button
              type="button"
              onClick={() => setShowProvidersDrawer(true)}
              className="text-[11px] font-mono text-cyan-700 dark:text-cyan-400 hover:underline font-semibold flex items-center gap-1 cursor-pointer max-w-[210px] sm:max-w-[300px]"
            >
              <span className="truncate">{activeModelObj?.name || selectedModel || 'gemini-2.5-flash'}</span>
              <ChevronDown className="w-3 h-3 shrink-0" />
            </button>
          </div>
        </div>

        <div className="flex items-center gap-1.5 flex-wrap ml-auto">
          <ThemeQuickControls showAccentDots={false} compact />

          {/* 3-Mode Autonomy Pill */}
          <motion.button
            type="button"
            whileTap={{ scale: 0.92 }}
            transition={SPRING_POP}
            onClick={cycleAutonomy}
            className={`h-8 px-3 rounded-full text-[11px] font-bold flex items-center gap-1.5 cursor-pointer ${autonomyLabels[autonomy].cls}`}
            title={
              isBg
                ? 'Режим на автономност: Питай / Умен Авто / Пълен Авто'
                : 'Autonomy mode: Ask Always / Smart Auto / Full Auto (click to cycle)'
            }
          >
            <Shield className="w-3 h-3" />
            <span>{isBg ? autonomyLabels[autonomy].bg : autonomyLabels[autonomy].en}</span>
          </motion.button>

          {/* Per-PC Memory Drawer Button */}
          <motion.button
            type="button"
            whileTap={{ scale: 0.92 }}
            onClick={() => {
              triggerHapticFeedback('light');
              setShowMemoryDrawer(true);
            }}
            className="h-8 px-2.5 rounded-full liquid-control-pill text-[11px] font-bold ink-primary flex items-center gap-1.5 cursor-pointer"
            title={isBg ? 'Персонална AI памет по компютър' : 'Per-PC Persistent Memory'}
          >
            <HardDrive className="w-3.5 h-3.5 text-violet-400" />
            <span className="hidden sm:inline">{isBg ? 'Памет' : 'Memory'}</span>
            {totalMemoryCount > 0 && (
              <span className="px-1.5 py-0.2 rounded-full bg-violet-500/20 text-violet-700 dark:text-violet-300 text-[10px] font-mono">
                {totalMemoryCount}
              </span>
            )}
          </motion.button>

          {/* Routines Drawer Button */}
          <motion.button
            type="button"
            whileTap={{ scale: 0.92 }}
            onClick={() => {
              triggerHapticFeedback('light');
              setShowRoutinesDrawer(true);
            }}
            className="h-8 px-2.5 rounded-full liquid-control-pill text-[11px] font-bold ink-primary flex items-center gap-1.5 cursor-pointer"
            title={isBg ? 'Запазени AI рутини и плейбуци' : 'Saved AI Routines & Playbooks'}
          >
            <Zap className="w-3.5 h-3.5 text-emerald-400" />
            <span className="hidden sm:inline">{isBg ? 'Рутини' : 'Routines'}</span>
          </motion.button>

          {/* Models & API Keys Button */}
          <motion.button
            type="button"
            whileTap={{ scale: 0.92 }}
            onClick={() => {
              triggerHapticFeedback('light');
              setShowProvidersDrawer(true);
            }}
            className="h-8 px-2.5 rounded-full liquid-control-pill text-[11px] font-bold ink-primary flex items-center gap-1.5 cursor-pointer"
            title={isBg ? 'AI доставчици, API ключове и локални модели' : 'AI Providers, API Keys & Self-Hosted Models'}
          >
            <Brain className="w-3.5 h-3.5 text-cyan-400" />
            <span className="hidden md:inline">{isBg ? 'Модели' : 'Models'}</span>
          </motion.button>

          {/* Clear Chat */}
          {messages.length > 1 &&
            (confirmClear ? (
              <div className="flex items-center gap-1 px-2 h-8 rounded-full bg-rose-500/15 border border-rose-500/35">
                <button
                  type="button"
                  onClick={() => {
                    setMessages([welcomeMessage]);
                    try {
                      localStorage.removeItem(CHAT_STORAGE_KEY);
                    } catch {}
                    setConfirmClear(false);
                  }}
                  className="px-2 py-0.5 rounded-full squircle-rose preserve-white text-[10.5px] font-bold cursor-pointer"
                >
                  {isBg ? 'Изчисти' : 'Clear'}
                </button>
                <button
                  type="button"
                  onClick={() => setConfirmClear(false)}
                  className="text-[10.5px] px-1 ink-secondary cursor-pointer"
                >
                  {isBg ? 'Отказ' : 'Cancel'}
                </button>
              </div>
            ) : (
              <button
                type="button"
                onClick={() => setConfirmClear(true)}
                className="w-8 h-8 rounded-full liquid-control-pill ink-secondary hover:text-rose-400 flex items-center justify-center cursor-pointer"
                aria-label="Clear chat"
              >
                <Trash2 className="w-3.5 h-3.5" />
              </button>
            ))}
        </div>
      </header>

      {/* 2. MULTI-PC TARGET SCOPE BAR (Single / Selected Subset / All PCs / Saved Groups) */}
      <div className="flex-none rounded-[22px] glass-liquid-subtle px-3 py-2 space-y-2">
        <div className="flex items-center justify-between gap-2 flex-wrap">
          <div className="flex items-center gap-1 p-0.5 rounded-full glass-liquid-subtle">
            {(
              [
                ['single', isBg ? '1 PC' : 'Single PC', Monitor],
                ['selected', isBg ? `Избрани (${selectedHostIds.length})` : `Selected (${selectedHostIds.length})`, Layers],
                ['all', isBg ? `Всички (${hosts.length})` : `All PCs (${hosts.length})`, Globe],
                ['group', isBg ? 'Групи' : 'Groups', Users],
              ] as const
            ).map(([modeId, label, Icon]) => {
              const active = scope === modeId;
              return (
                <button
                  key={modeId}
                  type="button"
                  onClick={() => handleScopeChange(modeId)}
                  className={`relative px-2.5 sm:px-3 h-7 rounded-full text-[11px] font-display font-bold flex items-center gap-1 transition cursor-pointer ${
                    active ? 'preserve-white' : 'ink-secondary hover:ink-primary'
                  }`}
                >
                  {active && (
                    <motion.span
                      layoutId="aiTargetScopePill"
                      transition={SPRING_JELLY}
                      className="absolute inset-0 rounded-full liquid-hero-btn pointer-events-none"
                    />
                  )}
                  <Icon className="w-3 h-3 relative z-10 shrink-0" />
                  <span className="relative z-10 whitespace-nowrap">{label}</span>
                </button>
              );
            })}
          </div>

          {/* Active targets summary + Quick AI Tools (Vision, Health, Clipboard) */}
          <div className="flex items-center gap-1.5 flex-wrap ml-auto">
            {scope !== 'all' && (
              <button
                type="button"
                onClick={() => setShowTargetPicker((v) => !v)}
                className="h-7 px-2.5 rounded-full liquid-control-pill text-[11px] font-mono text-cyan-400 flex items-center gap-1 cursor-pointer"
              >
                <span className="max-w-[140px] truncate">
                  {activeTargetedHosts.length > 0
                    ? activeTargetedHosts.map((h) => h.name).join(', ')
                    : isBg
                    ? 'Избери PC'
                    : 'Pick PCs'}
                </span>
                <ChevronDown className={`w-3 h-3 transition ${showTargetPicker ? 'rotate-180' : ''}`} />
              </button>
            )}

            <button
              type="button"
              onClick={() => {
                triggerHapticFeedback('light');
                setAttachVisionNext((v) => !v);
              }}
              className={`h-7 px-2.5 rounded-full text-[11px] font-bold flex items-center gap-1 cursor-pointer ${
                attachVisionNext ? 'bg-violet-500/22 border border-violet-500/50 text-violet-700 dark:text-violet-300' : 'liquid-control-pill ink-secondary'
              }`}
              title={isBg ? 'Прикачи снимка на екрана на целевите PC' : 'Attach live PC screen snapshot to next prompt (Vision)'}
            >
              <Eye className="w-3 h-3" />
              <span className="hidden sm:inline">{isBg ? 'Виж екрана' : 'See Screen'}</span>
            </button>

            <button
              type="button"
              disabled={isLoading || activeTargetedHosts.length === 0}
              onClick={() =>
                void sendMessage(
                  isBg
                    ? 'Направи пълен одит на здравето (CPU, RAM, диск, процеси и аномалии) на целевите компютри и предложи поправки.'
                    : 'Run a live Fleet Health & Anomaly Audit on the targeted PC(s) and recommend fixes for any issues.'
                )
              }
              className="h-7 px-2.5 rounded-full liquid-control-pill text-[11px] font-bold text-emerald-700 dark:text-emerald-400 flex items-center gap-1 cursor-pointer disabled:opacity-45"
            >
              <Activity className="w-3 h-3" />
              <span className="hidden sm:inline">{isBg ? 'Здраве' : 'Health Audit'}</span>
            </button>

            <button
              type="button"
              onClick={() => setShowClipboardPanel((v) => !v)}
              className={`h-7 px-2.5 rounded-full text-[11px] font-bold flex items-center gap-1 cursor-pointer ${
                showClipboardPanel ? 'liquid-hero-btn preserve-white' : 'liquid-control-pill ink-secondary'
              }`}
              title={isBg ? 'Умен клипборд между компютри' : 'Cross-PC Smart Clipboard Relay'}
            >
              <Clipboard className="w-3 h-3" />
              <span className="hidden md:inline">{isBg ? 'Клипборд' : 'Clipboard'}</span>
            </button>
          </div>
        </div>

        {/* Collapsible PC Multi-Selector & Groups Panel */}
        <AnimatePresence initial={false}>
          {showTargetPicker && (
            <motion.div
              initial={{ opacity: 0, height: 0 }}
              animate={{ opacity: 1, height: 'auto' }}
              exit={{ opacity: 0, height: 0 }}
              className="overflow-hidden pt-1 border-t border-white/[0.08] space-y-2"
            >
              {scope === 'group' && (
                <div className="flex flex-wrap items-center gap-1.5">
                  {groups.map((g) => (
                    <div
                      key={g.id}
                      className={`inline-flex items-center gap-1 rounded-full px-2.5 py-1 text-[11px] font-bold cursor-pointer ${
                        activeGroupId === g.id ? 'liquid-hero-btn preserve-white' : 'liquid-control-pill ink-primary'
                      }`}
                    >
                      <button type="button" onClick={() => setActiveGroupId(g.id)} className="cursor-pointer">
                        {g.name} ({g.hostIds.length})
                      </button>
                      <button
                        type="button"
                        onClick={() => void handleDeleteGroup(g.id)}
                        className="opacity-70 hover:opacity-100 cursor-pointer"
                        aria-label="Delete group"
                      >
                        <X className="w-3 h-3" />
                      </button>
                    </div>
                  ))}
                  <form onSubmit={handleCreateGroup} className="flex items-center gap-1 ml-auto">
                    <input
                      value={newGroupName}
                      onChange={(e) => setNewGroupName(e.target.value)}
                      placeholder={isBg ? 'Име на нова група...' : 'New group from selected...'}
                      className="h-7 px-3 rounded-full liquid-terminal-entry text-[11px] ink-primary outline-none w-44"
                    />
                    <button
                      type="submit"
                      disabled={!newGroupName.trim() || selectedHostIds.length === 0}
                      className="h-7 px-2.5 rounded-full liquid-hero-btn preserve-white text-[11px] font-bold disabled:opacity-40 cursor-pointer"
                    >
                      <Plus className="w-3 h-3" />
                    </button>
                  </form>
                </div>
              )}

              <div className="flex flex-wrap gap-1.5">
                {hosts.length === 0 ? (
                  <span className="text-[11px] ink-muted">
                    {isBg ? 'Няма добавени компютри във флота.' : 'No PCs added to your fleet yet.'}
                  </span>
                ) : (
                  hosts.map((h) => {
                    const checked = selectedHostIds.includes(h.id);
                    const defBrowser = memoryMap[h.id]?.defaults?.browser?.name;
                    return (
                      <button
                        key={h.id}
                        type="button"
                        onClick={() => toggleHostInSubset(h.id)}
                        className={`px-2.5 py-1 rounded-full text-[11px] font-semibold flex items-center gap-1.5 transition cursor-pointer ${
                          checked
                            ? 'bg-cyan-500/18 border border-cyan-500/50 text-cyan-700 dark:text-cyan-300'
                            : 'liquid-control-pill ink-secondary'
                        }`}
                      >
                        <span className={`w-2 h-2 rounded-full ${h.isOnline ? 'bg-emerald-400' : 'bg-amber-400'}`} />
                        <span>{h.name}</span>
                        {defBrowser && <span className="text-[9.5px] opacity-75 font-mono">({defBrowser})</span>}
                        {checked && <Check className="w-3 h-3 text-cyan-400" />}
                      </button>
                    );
                  })
                )}
              </div>
            </motion.div>
          )}
        </AnimatePresence>

        {/* Collapsible Cross-PC Smart Clipboard Bar */}
        <AnimatePresence initial={false}>
          {showClipboardPanel && (
            <motion.div
              initial={{ opacity: 0, height: 0 }}
              animate={{ opacity: 1, height: 'auto' }}
              exit={{ opacity: 0, height: 0 }}
              className="overflow-hidden pt-2 border-t border-white/[0.08] flex flex-col sm:flex-row items-stretch sm:items-center gap-2"
            >
              <div className="flex items-center gap-1.5 shrink-0">
                <select
                  value={clipSourceHostId}
                  onChange={(e) => setClipSourceHostId(e.target.value)}
                  className="h-8 px-2.5 rounded-full liquid-terminal-entry text-[11px] ink-primary"
                >
                  {hosts.map((h) => (
                    <option key={h.id} value={h.id}>
                      {isBg ? 'От' : 'From'}: {h.name}
                    </option>
                  ))}
                </select>
                <button
                  type="button"
                  onClick={() => void handleClipboardPush(true)}
                  className="h-8 px-3 rounded-full liquid-control-pill text-[11px] font-bold text-cyan-700 dark:text-cyan-400 cursor-pointer whitespace-nowrap"
                >
                  {isBg ? 'Копирай към целевите' : 'Relay PC Clipboard → Targets'}
                </button>
              </div>
              <div className="flex-1 flex items-center gap-1.5">
                <input
                  value={clipTextDraft}
                  onChange={(e) => setClipTextDraft(e.target.value)}
                  placeholder={isBg ? 'Или въведете текст за всички целеви PC...' : 'Or push custom text to targeted PC clipboards...'}
                  className="flex-1 h-8 px-3 rounded-full liquid-terminal-entry text-xs ink-primary outline-none"
                />
                <button
                  type="button"
                  disabled={!clipTextDraft.trim()}
                  onClick={() => void handleClipboardPush(false)}
                  className="h-8 px-3 rounded-full liquid-hero-btn preserve-white text-[11px] font-bold disabled:opacity-40 cursor-pointer"
                >
                  {isBg ? 'Прати' : 'Push'}
                </button>
              </div>
            </motion.div>
          )}
        </AnimatePresence>
      </div>

      {/* Inline First-Run AI Readiness Strip */}
      {needsAiSetup && (
        <div className="flex-none rounded-[20px] glass-liquid-subtle border border-amber-500/35 px-3.5 py-2.5 flex items-center justify-between gap-2.5 flex-wrap">
          <div className="flex items-center gap-2 min-w-0">
            <Sparkles className="w-4 h-4 text-amber-600 dark:text-amber-300 shrink-0" />
            <span className="text-xs ink-primary font-semibold truncate">
              {isBg
                ? 'Добавете API ключ (Gemini / OpenAI / Claude) или открийте локален Ollama модел за да активирате AI.'
                : 'Add your API key (Gemini / OpenAI / Claude) or detect free local Ollama / LM Studio models to start.'}
            </span>
          </div>
          <button
            type="button"
            onClick={() => {
              triggerHapticFeedback('light');
              setShowProvidersDrawer(true);
            }}
            className="h-7 px-3 rounded-full liquid-hero-btn preserve-white text-[11px] font-bold flex items-center gap-1 shrink-0 cursor-pointer"
          >
            <span>{isBg ? 'Настрой AI →' : 'Configure AI →'}</span>
          </button>
        </div>
      )}

      {/* 3. CONVERSATION THREAD */}
      <div ref={scrollRef} className="flex-1 overflow-y-auto py-1.5 px-1 space-y-3 bouncy-scroll">
        {messages.map((msg) => {
          const isUser = msg.role === 'user';
          const offlineWakeable = (msg.offlineTargets || []).filter((t) => t.wakeable);
          return (
            <motion.div
              key={msg.id}
              initial={{ opacity: 0, y: 8, scale: 0.98 }}
              animate={{ opacity: 1, y: 0, scale: 1 }}
              transition={SPRING_POP}
              className={`flex flex-col ${isUser ? 'items-end' : 'items-start'}`}
            >
              <div
                className={`text-xs sm:text-[13.5px] relative break-words overflow-hidden ${
                  isUser
                    ? 'liquid-hero-btn preserve-white rounded-[24px] rounded-tr-md px-4 py-2.5 max-w-[85%] lg:max-w-[75%]'
                    : 'glass-liquid ink-primary rounded-[26px] rounded-tl-md p-4 max-w-[96%] sm:max-w-[90%]'
                }`}
              >
                {!isUser && (
                  <div className="flex items-center justify-between gap-3 mb-2 text-[10.5px] text-cyan-400 font-mono border-b border-white/[0.08] pb-1.5">
                    <span className="flex items-center gap-1.5 font-bold truncate">
                      <Bot className="w-3.5 h-3.5 shrink-0" />
                      <span className="truncate">{msg.modelUsed || selectedModel}</span>
                      {msg.stepsExecuted && msg.stepsExecuted > 1 && (
                        <span className="px-1.5 py-0.5 rounded-full bg-cyan-500/15 text-[9.5px]">
                          {msg.stepsExecuted} steps
                        </span>
                      )}
                    </span>
                    <div className="flex items-center gap-2 shrink-0">
                      {msg.durationMs && (
                        <span className="flex items-center gap-0.5 ink-muted tabular-nums">
                          <Clock className="w-2.5 h-2.5" />
                          {msg.durationMs}ms
                        </span>
                      )}
                      <button
                        type="button"
                        onClick={() => {
                          copyToClipboard(msg.content);
                          setCopiedId(msg.id);
                          if (copiedTimerRef.current) clearTimeout(copiedTimerRef.current);
                          copiedTimerRef.current = setTimeout(() => {
                            copiedTimerRef.current = null;
                            setCopiedId((prev) => (prev === msg.id ? null : prev));
                          }, 1500);
                        }}
                        className="p-1 rounded-full ink-muted hover:text-cyan-400 cursor-pointer"
                      >
                        {copiedId === msg.id ? <Check className="w-3.5 h-3.5 text-emerald-400" /> : <Copy className="w-3.5 h-3.5" />}
                      </button>
                    </div>
                  </div>
                )}

                {/* Vision Snapshot Thumbnails */}
                {msg.capturedImages && msg.capturedImages.length > 0 && (
                  <div className="mb-2.5 flex flex-wrap gap-2">
                    {msg.capturedImages.map((img, i) => (
                      <div key={i} className="rounded-xl overflow-hidden border border-white/15 bg-black/30 max-w-[220px]">
                        <img
                          src={`data:${img.mime};base64,${img.base64}`}
                          alt={img.hostName}
                          className="w-full h-24 object-cover"
                        />
                        <div className="px-2 py-1 text-[10px] font-mono text-cyan-300 flex items-center gap-1">
                          <Eye className="w-2.5 h-2.5" />
                          <span className="truncate">{img.hostName}</span>
                        </div>
                      </div>
                    ))}
                  </div>
                )}

                {renderMarkdown(msg.content, msg.id)}

                {/* Memory Saved / Undo Chips */}
                {msg.memoryEvents && msg.memoryEvents.length > 0 && (
                  <div className="mt-3 flex flex-wrap gap-1.5">
                    {msg.memoryEvents.map((ev) => (
                      <div
                        key={ev.id}
                        className={`px-2.5 py-1 rounded-full text-[11px] font-medium flex items-center gap-1.5 border ${
                          ev.undone
                            ? 'bg-slate-500/10 border-slate-500/25 ink-muted line-through'
                            : 'bg-violet-500/14 border-violet-400/35 text-violet-300'
                        }`}
                      >
                        <HardDrive className="w-3 h-3 shrink-0" />
                        <span>{ev.summary}</span>
                        {!ev.undone && ev.undoPayload?.hostId && (
                          <button
                            type="button"
                            onClick={() => void handleUndoMemory(msg.id, ev)}
                            className="ml-1 underline text-[10px] font-bold hover:text-white cursor-pointer flex items-center gap-0.5"
                          >
                            <RotateCcw className="w-2.5 h-2.5" />
                            Undo
                          </button>
                        )}
                      </div>
                    ))}
                  </div>
                )}

                {/* INTERACTIVE DISAMBIGUATION CHOICE CARDS (e.g. Zen vs Chrome vs Firefox per PC!) */}
                {msg.disambiguations && msg.disambiguations.length > 0 && (
                  <div className="mt-3 space-y-2">
                    {msg.disambiguations.map((card) => {
                      const rememberChecked = rememberChoiceMap[card.id] !== false;
                      return (
                        <div key={card.id} className="rounded-2xl p-3.5 bg-cyan-500/10 border border-cyan-400/35 space-y-2.5">
                          <div className="flex items-center justify-between gap-2 flex-wrap">
                            <div className="text-xs font-display font-bold ink-primary flex items-center gap-1.5">
                              <Globe className="w-4 h-4 text-cyan-400 shrink-0" />
                              <span>
                                {isBg
                                  ? `Избери ${card.category} за ${card.hostName}`
                                  : `Choose default ${card.category} for ${card.hostName}`}
                              </span>
                            </div>
                            {card.resolved ? (
                              <span className="px-2.5 py-0.5 rounded-full bg-emerald-500/20 text-emerald-400 text-[10.5px] font-mono font-bold">
                                ✓ {card.chosenAppName}
                              </span>
                            ) : (
                              <label className="flex items-center gap-1.5 text-[11px] ink-secondary cursor-pointer">
                                <input
                                  type="checkbox"
                                  checked={rememberChecked}
                                  onChange={(e) =>
                                    setRememberChoiceMap((prev) => ({ ...prev, [card.id]: e.target.checked }))
                                  }
                                  className="rounded accent-cyan-400"
                                />
                                <span>{isBg ? `Запомни за ${card.hostName}` : `Remember for ${card.hostName}`}</span>
                              </label>
                            )}
                          </div>

                          {!card.resolved && (
                            <div className="flex flex-wrap gap-2">
                              {card.choices.map((app) => (
                                <motion.button
                                  key={app.id}
                                  type="button"
                                  whileTap={{ scale: 0.94 }}
                                  disabled={busyStepId === card.id}
                                  onClick={() => void handleResolveChoice(msg.id, card, app)}
                                  className="px-3.5 py-1.5 rounded-full liquid-hero-btn preserve-white text-xs font-bold flex items-center gap-1.5 cursor-pointer disabled:opacity-50"
                                >
                                  <Play className="w-3 h-3 fill-current" />
                                  <span>{app.name}</span>
                                </motion.button>
                              ))}
                            </div>
                          )}
                        </div>
                      );
                    })}
                  </div>
                )}

                {/* MULTI-PC EXECUTION PLAN & PER-PC RESULT MATRIX */}
                {msg.planSteps && msg.planSteps.length > 0 && (
                  <div className="mt-3 pt-3 border-t border-white/10 space-y-2.5">
                    {msg.planSteps.map((step) => {
                      const isPending = step.status === 'pending';
                      const checkedIds = planHostChecks[step.id] || step.targetHostIds;
                      return (
                        <div
                          key={step.id}
                          className={`rounded-2xl p-3 border space-y-2 ${
                            step.status === 'executed'
                              ? 'bg-emerald-500/8 border-emerald-500/30'
                              : step.status === 'failed'
                              ? 'bg-rose-500/8 border-rose-500/30'
                              : step.scopeExpansion
                              ? 'bg-amber-500/10 border-amber-400/45'
                              : 'glass-liquid-subtle'
                          }`}
                        >
                          <div className="flex items-center justify-between gap-2 flex-wrap">
                            <div className="min-w-0">
                              <div className="text-xs font-bold ink-primary flex items-center gap-1.5 flex-wrap">
                                <span>{step.label}</span>
                                {step.scopeExpansion && (
                                  <span className="px-2 py-0.5 rounded-full bg-amber-500/20 text-amber-300 text-[10px] font-mono">
                                    ⚠ Expands Target Scope
                                  </span>
                                )}
                              </div>
                              <div className="text-[10px] font-mono ink-muted">
                                {step.tool.toUpperCase()} · {step.targetNames.join(', ')}
                              </div>
                            </div>

                            {isPending ? (
                              <div className="flex items-center gap-1.5">
                                <button
                                  type="button"
                                  onClick={() => handleCancelPlanStep(msg.id, step.id)}
                                  className="px-2.5 py-1 rounded-full liquid-control-pill text-[11px] font-semibold ink-secondary cursor-pointer"
                                >
                                  {isBg ? 'Отказ' : 'Cancel'}
                                </button>
                                <button
                                  type="button"
                                  disabled={busyStepId === step.id || checkedIds.length === 0}
                                  onClick={() => void handleExecutePlanStep(msg.id, step)}
                                  className="px-3 py-1 rounded-full liquid-hero-btn preserve-white text-[11px] font-bold flex items-center gap-1 cursor-pointer disabled:opacity-45"
                                >
                                  <Play className="w-3 h-3 fill-current" />
                                  <span>
                                    {busyStepId === step.id
                                      ? '...'
                                      : isBg
                                      ? `Изпълни (${checkedIds.length})`
                                      : `Execute (${checkedIds.length})`}
                                  </span>
                                </button>
                              </div>
                            ) : (
                              <span
                                className={`px-2.5 py-0.5 rounded-full text-[10px] font-mono font-bold uppercase ${
                                  step.status === 'executed'
                                    ? 'bg-emerald-500/18 text-emerald-400'
                                    : step.status === 'cancelled'
                                    ? 'bg-slate-500/18 ink-muted'
                                    : 'bg-amber-500/18 text-amber-400'
                                }`}
                              >
                                {step.status}
                              </span>
                            )}
                          </div>

                          {/* Per-PC checkboxes when awaiting approval */}
                          {isPending && step.targetHostIds.length > 0 && (
                            <div className="flex flex-wrap gap-1.5 pt-1">
                              {step.targetHostIds.map((hid, idx) => {
                                const isChecked = checkedIds.includes(hid);
                                return (
                                  <label
                                    key={hid}
                                    className={`px-2.5 py-1 rounded-full text-[11px] font-semibold flex items-center gap-1.5 cursor-pointer border ${
                                      isChecked
                                        ? 'bg-cyan-500/15 border-cyan-400/45 text-cyan-300'
                                        : 'liquid-control-pill ink-muted'
                                    }`}
                                  >
                                    <input
                                      type="checkbox"
                                      checked={isChecked}
                                      onChange={(e) => {
                                        setPlanHostChecks((prev) => {
                                          const curr = prev[step.id] || step.targetHostIds;
                                          return {
                                            ...prev,
                                            [step.id]: e.target.checked
                                              ? Array.from(new Set([...curr, hid]))
                                              : curr.filter((x) => x !== hid),
                                          };
                                        });
                                      }}
                                      className="accent-cyan-400"
                                    />
                                    <span>{step.targetNames[idx] || hid}</span>
                                  </label>
                                );
                              })}
                            </div>
                          )}

                          {/* Per-PC execution results */}
                          {step.results && step.results.length > 0 && (
                            <div className="space-y-1.5 pt-1">
                              {step.results.map((r) => (
                                <div key={`${step.id}-${r.hostId}`} className="rounded-xl liquid-terminal-entry px-2.5 py-1.5 text-[11px]">
                                  <div className="flex items-center justify-between gap-2">
                                    <span className="font-bold ink-primary flex items-center gap-1.5">
                                      {r.status === 'success' ? (
                                        <CheckCircle2 className="w-3.5 h-3.5 text-emerald-400 shrink-0" />
                                      ) : (
                                        <AlertTriangle className="w-3.5 h-3.5 text-amber-400 shrink-0" />
                                      )}
                                      <span>{r.hostName}</span>
                                    </span>
                                    <span className="text-[10px] font-mono ink-muted">
                                      {r.status.toUpperCase()}
                                      {r.durationMs ? ` · ${r.durationMs}ms` : ''}
                                    </span>
                                  </div>
                                  <div className="ink-secondary mt-0.5">{r.summary}</div>
                                  {r.output && !r.output.startsWith('{') && (
                                    <pre className="mt-1 p-2 rounded-lg bg-black/25 text-[10px] font-mono text-emerald-400 overflow-x-auto max-h-24">
                                      {r.output}
                                    </pre>
                                  )}
                                </div>
                              ))}
                            </div>
                          )}
                        </div>
                      );
                    })}
                  </div>
                )}

                {/* Offline / Sleeping PCs Banner with 1-Tap Wake & Retry (WoL) */}
                {offlineWakeable.length > 0 && (
                  <div className="mt-3 p-2.5 rounded-2xl bg-amber-500/12 border border-amber-400/35 flex items-center justify-between gap-2 flex-wrap text-xs">
                    <div className="flex items-center gap-2 min-w-0">
                      <Power className="w-4 h-4 text-amber-400 shrink-0" />
                      <span className="ink-primary">
                        {isBg
                          ? `Спящи компютри: ${offlineWakeable.map((o) => o.name).join(', ')}`
                          : `Sleeping PCs skipped: ${offlineWakeable.map((o) => o.name).join(', ')}`}
                      </span>
                    </div>
                    <button
                      type="button"
                      disabled={busyStepId === `wake-${msg.id}`}
                      onClick={() =>
                        void handleWakeAndRetry(
                          msg.id,
                          offlineWakeable.map((o) => o.id),
                          msg.planSteps?.[0]
                        )
                      }
                      className="px-3 py-1 rounded-full squircle-amber preserve-white text-[11px] font-bold flex items-center gap-1 cursor-pointer"
                    >
                      <Power className="w-3 h-3" />
                      <span>{isBg ? 'Събуди и Повтори (WoL)' : 'Wake & Retry (WoL)'}</span>
                    </button>
                  </div>
                )}
              </div>
            </motion.div>
          );
        })}

        {isLoading && (
          <div className="flex items-center gap-2.5 px-4 py-2 rounded-full glass-liquid-elevated iridescent-active-rim text-cyan-400 text-xs font-mono font-semibold w-max">
            <div className="w-2.5 h-2.5 rounded-full bg-cyan-400 animate-ping" />
            <span>
              {isBg ? 'AI Companion анализира и действа...' : 'AI Companion reasoning & orchestrating...'}
            </span>
          </div>
        )}
      </div>

      {/* 4. COMPOSER WITH @MENTION AUTOCOMPLETE & VISION BADGE */}
      <footer className="flex-none pt-1 relative">
        <AnimatePresence>
          {mentionSuggestions.length > 0 && (
            <motion.div
              initial={{ opacity: 0, y: 6 }}
              animate={{ opacity: 1, y: 0 }}
              exit={{ opacity: 0, y: 6 }}
              className="absolute bottom-full left-2 mb-2 w-72 rounded-2xl dropdown-menu-surface p-1.5 space-y-0.5 z-50 shadow-xl"
            >
              {mentionSuggestions.map((s) => (
                <button
                  key={s.token}
                  type="button"
                  onClick={() => insertMention(s.token)}
                  className="w-full px-3 py-1.5 rounded-xl text-left hover:bg-white/[0.08] flex items-center justify-between gap-2 text-xs cursor-pointer"
                >
                  <span className="font-mono font-bold text-cyan-400 truncate">{s.label}</span>
                  <span className="text-[10px] ink-muted truncate">{s.sub}</span>
                </button>
              ))}
            </motion.div>
          )}
        </AnimatePresence>

        {(attachVisionNext || pendingImages.length > 0) && (
          <div className="mb-1.5 px-3 flex items-center gap-2 text-[11px] text-violet-300 font-mono">
            <Eye className="w-3.5 h-3.5" />
            <span>
              {pendingImages.length > 0
                ? `${pendingImages.length} screen frame(s) attached`
                : isBg
                ? `Ще се заснеме екранът на ${activeTargetedHosts.length} PC при изпращане`
                : `Will capture live screen from ${activeTargetedHosts.length} targeted PC(s)`}
            </span>
            <button
              type="button"
              onClick={() => {
                setAttachVisionNext(false);
                setPendingImages([]);
              }}
              className="ink-muted hover:ink-primary cursor-pointer"
            >
              <X className="w-3.5 h-3.5" />
            </button>
          </div>
        )}

        {/* 1-Tap Beginner Starter Prompt Chips */}
        {messages.length <= 1 && !isLoading && (
          <div className="flex items-center gap-1.5 overflow-x-auto no-scrollbar pb-1.5">
            {(isBg
              ? [
                  { label: 'Отвори браузъра ми', prompt: 'Отвори предпочитания ми браузър на избраните компютри.' },
                  { label: 'Одит на флота', prompt: 'Направи проверка на CPU, RAM и диска на всички свързани компютри.' },
                  { label: 'Виж екрана и помогни', prompt: 'Виж какво има на екрана ми в момента и ми кажи как можеш да помогнеш.' },
                  { label: 'Заглуши всички PC', prompt: 'Намали или заглуши звука на всички свързани компютри.' },
                ]
              : [
                  { label: 'Open my browser', prompt: 'Open my preferred browser on the targeted PC(s).' },
                  { label: 'Fleet Health Audit', prompt: 'Run a quick CPU, RAM, and disk health check across my connected PCs.' },
                  { label: 'Look at my screen', prompt: 'Inspect my live screen and suggest helpful next actions.' },
                  { label: 'Mute all PCs', prompt: 'Mute system audio on all connected PCs.' },
                ]
            ).map((chip) => (
              <button
                key={chip.label}
                type="button"
                onClick={() => {
                  triggerHapticFeedback('light');
                  if (activeTargetedHosts.length > 0 && !needsAiSetup) {
                    void sendMessage(chip.prompt);
                  } else {
                    setInputPrompt(chip.prompt);
                    textareaRef.current?.focus();
                  }
                }}
                className="px-3 py-1 rounded-full liquid-control-pill text-[11px] font-semibold ink-primary hover:border-[var(--theme-accent)]/50 transition whitespace-nowrap shrink-0 cursor-pointer"
              >
                {chip.label}
              </button>
            ))}
          </div>
        )}

        <form
          onSubmit={(e) => {
            e.preventDefault();
            void sendMessage();
          }}
          className="relative glass-liquid-elevated iridescent-active-rim rounded-[28px] p-2 pl-4 flex items-end gap-2"
        >
          <Sparkles className="w-4 h-4 text-cyan-400 shrink-0 mb-2.5" />
          <textarea
            ref={textareaRef}
            value={inputPrompt}
            onChange={(e) => setInputPrompt(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === 'Enter' && !e.shiftKey) {
                e.preventDefault();
                void sendMessage();
              }
            }}
            placeholder={
              isBg
                ? 'напр. „Отвори браузъра“, „@All Заглуши звука“, „Запомни, че Zen е по подразбиране“...'
                : 'e.g. "Open the browser", "@All Mute audio", "Remember Zen is default on PC-1"...'
            }
            rows={1}
            className="flex-1 bg-transparent py-2 text-xs sm:text-sm ink-primary placeholder:text-[var(--ink-secondary)] placeholder:opacity-75 focus:outline-none resize-none max-h-[120px] leading-relaxed font-medium"
          />

          {isLoading ? (
            <button
              type="button"
              onClick={() => {
                abortRef.current?.abort();
                setIsLoading(false);
              }}
              className="w-9 h-9 rounded-full squircle-rose preserve-white flex items-center justify-center shrink-0 cursor-pointer"
              aria-label="Stop generation"
            >
              <Square className="w-3.5 h-3.5 fill-current" />
            </button>
          ) : (
            <motion.button
              type="submit"
              whileTap={{ scale: 0.9 }}
              disabled={!inputPrompt.trim()}
              className="w-9 h-9 rounded-full liquid-hero-btn preserve-white disabled:opacity-40 flex items-center justify-center shrink-0 cursor-pointer"
              aria-label="Send prompt"
            >
              <ArrowUp className="w-4 h-4 stroke-[2.5]" />
            </motion.button>
          )}
        </form>
      </footer>

      {/* DRAWERS */}
      <AnimatePresence>
        {showProvidersDrawer && (
          <AiProvidersDrawer
            isOpen={showProvidersDrawer}
            isBg={isBg}
            onClose={() => setShowProvidersDrawer(false)}
            providers={providers}
            models={models}
            discoveredModels={discoveredModels}
            selectedModel={selectedModel}
            hosts={hosts}
            onSelectModel={(id) => setSelectedModel(id)}
            onRefreshData={refreshProviders}
            onDiscoveredModels={setDiscoveredModels}
            onToast={onToast}
          />
        )}
      </AnimatePresence>

      <AnimatePresence>
        {showMemoryDrawer && (
          <AiMemoryDrawer
            isOpen={showMemoryDrawer}
            isBg={isBg}
            onClose={() => setShowMemoryDrawer(false)}
            hosts={hosts}
            initialHostId={activeTargetedHosts[0]?.id}
            memoryMap={memoryMap}
            onRefreshMemory={refreshMemory}
            onToast={onToast}
          />
        )}
      </AnimatePresence>

      <AnimatePresence>
        {showRoutinesDrawer && (
          <AiRoutinesDrawer
            isOpen={showRoutinesDrawer}
            isBg={isBg}
            onClose={() => setShowRoutinesDrawer(false)}
            routines={routines}
            onRunRoutine={(rt) => {
              setScope(rt.defaultScope);
              void sendMessage(rt.prompt, { scopeOverride: rt.defaultScope });
            }}
            onRefreshRoutines={refreshGroupsAndRoutines}
          />
        )}
      </AnimatePresence>
    </div>
  );
};

export const AiCompanionTab = React.memo(AiCompanionTabComponent);
