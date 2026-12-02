import React, { useEffect, useState } from 'react';
import { motion, AnimatePresence } from 'motion/react';
import {
  X,
  KeyRound,
  Cpu,
  Globe,
  Sparkles,
  RefreshCw,
  Check,
  Plus,
  Trash2,
  Brain,
  HardDrive,
  Play,
  Radar,
  ShieldCheck,
  Eye,
  Zap,
  Server,
  Cloud,
  CheckCircle2,
  AlertTriangle,
} from 'lucide-react';
import { HostDevice } from '../../types';
import { triggerHapticFeedback } from '../../services/hapticService';
import { buildHostWsUri, getStoredAuthToken } from '../../services/securityService';
import { SPRING_POP, MODAL_BUBBLE_VARIANTS } from '../../utils/springPhysics';

function toAuthorizedHostPayload(h: HostDevice) {
  const port = h.port || 8765;
  const uri = buildHostWsUri(h.ip, port);
  const token = getStoredAuthToken(uri) || getStoredAuthToken();
  return {
    id: h.id,
    name: h.name,
    ip: h.ip,
    port,
    isOnline: h.isOnline,
    ...(h.mac ? { mac: h.mac } : {}),
    ...(token ? { authToken: token } : {}),
  };
}

export type AiProviderKind =
  | 'gemini'
  | 'openai'
  | 'anthropic'
  | 'openrouter'
  | 'groq'
  | 'deepseek'
  | 'huggingface'
  | 'ollama'
  | 'lmstudio'
  | 'llamacpp'
  | 'host_relay'
  | 'custom';

export interface PublicProviderStatus {
  id: AiProviderKind;
  name: string;
  category: 'cloud_byok' | 'open_source_free' | 'self_hosted' | 'custom';
  endpointUrl: string;
  hasApiKey: boolean;
  apiKeySource: 'ui' | 'env' | 'none';
  apiKeyHint: string;
  enabled: boolean;
  requiresApiKey: boolean;
  docsHint: string;
}

export interface AiModelEntry {
  id: string;
  name: string;
  provider: AiProviderKind;
  description: string;
  contextWindow?: string;
  supportsVision?: boolean;
  isFreeTier?: boolean;
  isSelfHosted?: boolean;
  isCustom?: boolean;
  isBuiltIn?: boolean;
  hasApiKey?: boolean;
  endpointUrl?: string;
  relayHostIp?: string;
  relayHostPort?: number;
  relayBackend?: 'ollama' | 'lmstudio' | 'openai_local';
}

export interface AppRef {
  id: string;
  name: string;
  category?: string;
  executable?: string;
  source?: string;
}

export interface HostAiMemoryRecord {
  defaults: Record<string, AppRef>;
  aliases: Record<string, AppRef>;
  persistent: string[];
  session: string[];
  discoveredApps?: AppRef[];
  updatedAt: number;
}

export interface AiRoutine {
  id: string;
  name: string;
  description: string;
  prompt: string;
  defaultScope: 'single' | 'selected' | 'all' | 'group';
  icon?: string;
  isBuiltIn?: boolean;
}

// =====================================================================
// 1. PROVIDERS, API KEYS & MODELS DRAWER
// =====================================================================
interface ProvidersDrawerProps {
  isOpen: boolean;
  isBg: boolean;
  onClose: () => void;
  providers: PublicProviderStatus[];
  models: AiModelEntry[];
  discoveredModels: AiModelEntry[];
  selectedModel: string;
  hosts: HostDevice[];
  onSelectModel: (id: string) => void;
  onRefreshData: () => Promise<void>;
  onDiscoveredModels: (models: AiModelEntry[]) => void;
  onToast?: (msg: string) => void;
}

export const AiProvidersDrawer: React.FC<ProvidersDrawerProps> = ({
  isOpen,
  isBg,
  onClose,
  providers,
  models,
  discoveredModels,
  selectedModel,
  hosts,
  onSelectModel,
  onRefreshData,
  onDiscoveredModels,
  onToast,
}) => {
  const [section, setSection] = useState<'models' | 'keys' | 'custom'>('models');
  const [keyDrafts, setKeyDrafts] = useState<Record<string, string>>({});
  const [urlDrafts, setUrlDrafts] = useState<Record<string, string>>({});
  const [savingProv, setSavingProv] = useState<string | null>(null);
  const [discovering, setDiscovering] = useState(false);
  const [testingId, setTestingId] = useState<string | null>(null);
  const [testBadges, setTestBadges] = useState<Record<string, { ok: boolean; msg: string }>>({});
  const [statusMsg, setStatusMsg] = useState<string | null>(null);

  // Add custom model state
  const [cId, setCId] = useState('');
  const [cName, setCName] = useState('');
  const [cProvider, setCProvider] = useState<AiProviderKind>('custom');
  const [cEndpoint, setCEndpoint] = useState('');
  const [cApiKey, setCApiKey] = useState('');
  const [cVision, setCVision] = useState(false);
  const [cDesc, setCDesc] = useState('');

  useEffect(() => {
    if (!isOpen) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') onClose();
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [isOpen, onClose]);

  if (!isOpen) return null;

  const allModels = [
    ...models,
    ...discoveredModels.filter((dm) => !models.some((m) => m.id === dm.id)),
  ];

  const handleSaveProvider = async (provId: AiProviderKind, clearApiKey = false) => {
    setSavingProv(provId);
    setStatusMsg(null);
    try {
      const res = await fetch(`/api/ai/providers/${encodeURIComponent(provId)}`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify({
          ...(clearApiKey ? { clearApiKey: true } : keyDrafts[provId]?.trim() ? { apiKey: keyDrafts[provId].trim() } : {}),
          ...(urlDrafts[provId]?.trim() ? { endpointUrl: urlDrafts[provId].trim() } : {}),
        }),
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok || !data.success) {
        setStatusMsg(data.error || `HTTP ${res.status}`);
      } else {
        setKeyDrafts((p) => ({ ...p, [provId]: '' }));
        await onRefreshData();
        onToast?.(isBg ? `✓ ${provId} е запазен шифрирано` : `✓ Saved ${provId} credentials securely`);
      }
    } catch {
      setStatusMsg(isBg ? 'Грешка при връзка със сървъра.' : 'Failed to reach control server.');
    } finally {
      setSavingProv(null);
    }
  };

  const handleDiscoverLocal = async () => {
    setDiscovering(true);
    setStatusMsg(null);
    try {
      const res = await fetch('/api/ai/models/discover', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify({
          relayHosts: hosts.filter((h) => h.isOnline).map(toAuthorizedHostPayload),
        }),
      });
      const data = await res.json().catch(() => ({}));
      if (res.ok && Array.isArray(data.models)) {
        onDiscoveredModels(data.models);
        setStatusMsg(
          data.models.length > 0
            ? isBg
              ? `Открити ${data.models.length} локални / LAN / Host-PC модела!`
              : `Discovered ${data.models.length} self-hosted / Host-PC Relay model(s)!`
            : isBg
            ? 'Няма стартиран Ollama / LM Studio на локалния или свързаните компютри.'
            : 'No running Ollama or LM Studio detected locally or on connected PCs.'
        );
      }
    } catch {
      setStatusMsg(isBg ? 'Грешка при сканиране на локални модели.' : 'Failed to scan local models.');
    } finally {
      setDiscovering(false);
    }
  };

  const handleTestModel = async (modelId: string) => {
    setTestingId(modelId);
    try {
      const res = await fetch('/api/ai/models/test', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify({ modelId }),
      });
      const data = await res.json().catch(() => ({}));
      setTestBadges((prev) => ({
        ...prev,
        [modelId]: {
          ok: Boolean(res.ok && data.success),
          msg: res.ok && data.success ? `${data.status || 'OK'} (${data.latencyMs}ms)` : data.error || `HTTP ${res.status}`,
        },
      }));
    } catch {
      setTestBadges((prev) => ({ ...prev, [modelId]: { ok: false, msg: 'Offline' } }));
    } finally {
      setTestingId(null);
    }
  };

  const handleAddCustom = async (e: React.FormEvent) => {
    e.preventDefault();
    setStatusMsg(null);
    try {
      const res = await fetch('/api/ai/models', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify({
          id: cId.trim(),
          name: cName.trim(),
          provider: cProvider,
          endpointUrl: cEndpoint.trim() || undefined,
          apiKey: cApiKey.trim() || undefined,
          supportsVision: cVision,
          description: cDesc.trim() || undefined,
        }),
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok || !data.success) {
        setStatusMsg(data.error || `HTTP ${res.status}`);
        return;
      }
      await onRefreshData();
      onSelectModel(data.model.id);
      setCId('');
      setCName('');
      setCEndpoint('');
      setCApiKey('');
      setCDesc('');
      setSection('models');
      onToast?.(isBg ? `✓ Добавен модел ${data.model.name}` : `✓ Added model ${data.model.name}`);
    } catch {
      setStatusMsg('Connection error');
    }
  };

  const handleDeleteModel = async (id: string) => {
    try {
      await fetch(`/api/ai/models/${encodeURIComponent(id)}`, { method: 'DELETE', credentials: 'include' });
      await onRefreshData();
    } catch {}
  };

  const groupedModels = [
    {
      title: isBg ? 'Облачни (Собствен API ключ)' : 'Cloud BYO API Key',
      icon: Cloud,
      items: allModels.filter((m) => !m.isFreeTier && !m.isSelfHosted && !m.isCustom),
    },
    {
      title: isBg ? 'Open-Source Облак (Безплатен план)' : 'Open-Source Cloud (Free Tier Presets)',
      icon: Sparkles,
      items: allModels.filter((m) => m.isFreeTier && !m.isSelfHosted),
    },
    {
      title: isBg ? 'Самостоятелни / Локални (Ollama · LM Studio · PC Relay)' : 'Self-Hosted Open-Source (Ollama · LM Studio · Host-PC Relay)',
      icon: Server,
      items: allModels.filter((m) => m.isSelfHosted),
    },
    {
      title: isBg ? 'Персонализирани модели' : 'Custom Endpoints',
      icon: Cpu,
      items: allModels.filter((m) => m.isCustom && !m.isSelfHosted),
    },
  ].filter((g) => g.items.length > 0);

  return (
    <div
      className="fixed inset-0 z-[115] flex items-center justify-center p-3 sm:p-5 backdrop-blur-md modal-backdrop-scrim"
      style={{ backgroundColor: 'var(--backdrop-scrim)' }}
      onClick={(e) => e.target === e.currentTarget && onClose()}
    >
      <motion.div
        variants={MODAL_BUBBLE_VARIANTS}
        initial="initial"
        animate="animate"
        exit="exit"
        className="w-full max-w-3xl max-h-[88dvh] flex flex-col rounded-[28px] glass-liquid-modal overflow-hidden ink-primary"
      >
        {/* Header */}
        <div className="px-5 py-4 border-b border-[var(--surface-border-subtle)] flex items-center justify-between gap-3">
          <div className="flex items-center gap-3 min-w-0">
            <div className="w-9 h-9 squircle-badge squircle-hero flex items-center justify-center shrink-0">
              <Brain className="w-4.5 h-4.5" />
            </div>
            <div className="min-w-0">
              <h3 className="font-display font-extrabold text-sm sm:text-base truncate">
                {isBg ? 'AI Модели, API Ключове и Локални Сървъри' : 'AI Models, API Keys & Self-Hosted Engines'}
              </h3>
              <p className="text-[11px] ink-muted truncate">
                {isBg
                  ? 'API ключовете се шифрират на диска (Windows DPAPI) и никога не се връщат в чист текст.'
                  : 'API keys are sealed on disk (Windows DPAPI) and never exposed back in plaintext.'}
              </p>
            </div>
          </div>
          <button
            type="button"
            onClick={onClose}
            className="w-8 h-8 rounded-full liquid-control-pill flex items-center justify-center cursor-pointer"
          >
            <X className="w-4 h-4" />
          </button>
        </div>

        {/* Beginner Tip */}
        <div className="px-5 pt-2.5 text-[11px] ink-secondary">
          {isBg
            ? 'Съвет: Безплатните локални модели (Ollama / LM Studio) работят без API ключ — натиснете „Открий локални“ или добавете ваш ключ.'
            : 'Tip: Self-hosted models (Ollama / LM Studio) need zero API key — click "Detect Local" or add your Gemini / OpenAI / Anthropic key below.'}
        </div>

        {/* Sub-nav */}
        <div className="px-5 pt-3 flex items-center justify-between gap-2 flex-wrap">
          <div className="flex items-center gap-1 p-1 rounded-full glass-liquid-subtle">
            {(
              [
                ['models', isBg ? 'Модели' : 'Select Model'],
                ['keys', isBg ? 'API Ключове & Сървъри' : 'API Keys & Self-Hosted'],
                ['custom', isBg ? '+ Добави модел' : '+ Add Custom'],
              ] as const
            ).map(([tabId, label]) => (
              <button
                key={tabId}
                type="button"
                onClick={() => {
                  triggerHapticFeedback('selection');
                  setSection(tabId);
                }}
                className={`px-3.5 py-1.5 rounded-full text-xs font-display font-bold transition cursor-pointer ${
                  section === tabId ? 'liquid-hero-btn preserve-white' : 'ink-secondary hover:ink-primary'
                }`}
              >
                {label}
              </button>
            ))}
          </div>

          <button
            type="button"
            disabled={discovering}
            onClick={() => void handleDiscoverLocal()}
            className="px-3.5 py-1.5 rounded-full liquid-control-pill text-xs font-semibold text-cyan-400 flex items-center gap-1.5 cursor-pointer"
          >
            <Radar className={`w-3.5 h-3.5 ${discovering ? 'animate-spin' : ''}`} />
            <span>{isBg ? 'Открий локални модели' : 'Discover Local & Relay'}</span>
          </button>
        </div>

        {statusMsg && (
          <div className="mx-5 mt-2.5 px-3.5 py-2 rounded-2xl bg-cyan-500/12 border border-cyan-400/30 text-xs ink-primary flex items-center gap-2">
            <Sparkles className="w-3.5 h-3.5 text-cyan-400 shrink-0" />
            <span>{statusMsg}</span>
          </div>
        )}

        {/* Scrollable Content */}
        <div className="flex-1 overflow-y-auto p-5 space-y-5 bouncy-scroll">
          {section === 'models' &&
            groupedModels.map((group) => {
              const Icon = group.icon;
              return (
                <div key={group.title} className="space-y-2">
                  <div className="flex items-center gap-1.5 text-[11px] font-display font-bold uppercase tracking-wider text-cyan-400 px-1">
                    <Icon className="w-3.5 h-3.5" />
                    <span>{group.title}</span>
                  </div>
                  <div className="grid grid-cols-1 sm:grid-cols-2 gap-2">
                    {group.items.map((m) => {
                      const active = selectedModel === m.id;
                      const testInfo = testBadges[m.id];
                      return (
                        <div
                          key={m.id}
                          onClick={() => {
                            triggerHapticFeedback('selection');
                            onSelectModel(m.id);
                          }}
                          className={`rounded-2xl p-3 border transition cursor-pointer flex flex-col justify-between gap-2 ${
                            active
                              ? 'bg-cyan-500/14 border-cyan-400/55 shadow-sm'
                              : 'glass-liquid-subtle hover:border-cyan-400/35'
                          }`}
                        >
                          <div className="flex items-start justify-between gap-2">
                            <div className="min-w-0">
                              <div className="text-xs font-display font-bold ink-primary flex items-center gap-1.5 flex-wrap">
                                <span className="truncate">{m.name}</span>
                                {m.supportsVision && (
                                  <span className="px-1.5 py-0.5 rounded-full bg-violet-500/18 text-violet-300 text-[9.5px] font-mono inline-flex items-center gap-0.5">
                                    <Eye className="w-2.5 h-2.5" /> Vision
                                  </span>
                                )}
                                {m.isFreeTier && (
                                  <span className="px-1.5 py-0.5 rounded-full bg-emerald-500/18 text-emerald-400 text-[9.5px] font-mono">
                                    Free OSS
                                  </span>
                                )}
                                {m.isSelfHosted && (
                                  <span className="px-1.5 py-0.5 rounded-full bg-sky-500/18 text-sky-400 text-[9.5px] font-mono">
                                    Local
                                  </span>
                                )}
                              </div>
                              <p className="text-[11px] ink-muted mt-0.5 line-clamp-2">{m.description}</p>
                            </div>
                            {active && <Check className="w-4 h-4 text-cyan-400 shrink-0" />}
                          </div>

                          <div className="flex items-center justify-between gap-2 pt-1 border-t border-white/[0.06] text-[10px] font-mono">
                            <span className={m.hasApiKey || m.isSelfHosted ? 'text-emerald-400' : 'text-amber-400'}>
                              {m.isSelfHosted
                                ? m.provider.toUpperCase()
                                : m.hasApiKey
                                ? `${m.provider.toUpperCase()} • Key Ready`
                                : `${m.provider.toUpperCase()} • Needs API Key`}
                            </span>
                            <div className="flex items-center gap-1.5">
                              {testInfo && (
                                <span className={testInfo.ok ? 'text-emerald-400' : 'text-rose-400'}>
                                  {testInfo.msg.slice(0, 26)}
                                </span>
                              )}
                              <button
                                type="button"
                                onClick={(e) => {
                                  e.stopPropagation();
                                  void handleTestModel(m.id);
                                }}
                                className="px-2 py-0.5 rounded-full liquid-control-pill text-cyan-400 cursor-pointer"
                              >
                                {testingId === m.id ? '...' : isBg ? 'Тест' : 'Test'}
                              </button>
                              {!m.isBuiltIn && m.isCustom && (
                                <button
                                  type="button"
                                  onClick={(e) => {
                                    e.stopPropagation();
                                    void handleDeleteModel(m.id);
                                  }}
                                  className="p-1 text-rose-400 hover:bg-rose-500/15 rounded-full cursor-pointer"
                                  aria-label="Delete model"
                                >
                                  <Trash2 className="w-3 h-3" />
                                </button>
                              )}
                            </div>
                          </div>
                        </div>
                      );
                    })}
                  </div>
                </div>
              );
            })}

          {section === 'keys' && (
            <div className="space-y-3">
              {providers.map((p) => (
                <div key={p.id} className="rounded-2xl glass-liquid-subtle p-3.5 space-y-2.5">
                  <div className="flex items-center justify-between gap-2 flex-wrap">
                    <div>
                      <div className="text-xs font-display font-bold ink-primary flex items-center gap-2">
                        <span>{p.name}</span>
                        {p.requiresApiKey ? (
                          <span
                            className={`px-2 py-0.5 rounded-full text-[10px] font-mono ${
                              p.hasApiKey
                                ? 'bg-emerald-500/16 text-emerald-400 border border-emerald-400/30'
                                : 'bg-amber-500/14 text-amber-400 border border-amber-400/30'
                            }`}
                          >
                            {p.hasApiKey ? `Key: ${p.apiKeyHint || 'Configured'} (${p.apiKeySource})` : 'No API Key'}
                          </span>
                        ) : (
                          <span className="px-2 py-0.5 rounded-full text-[10px] font-mono bg-sky-500/16 text-sky-400 border border-sky-400/30">
                            No Key Needed
                          </span>
                        )}
                      </div>
                      <p className="text-[11px] ink-muted mt-0.5">{p.docsHint}</p>
                    </div>
                  </div>

                  {p.id !== 'host_relay' && (
                    <div className="flex flex-col sm:flex-row gap-2">
                      {p.requiresApiKey && (
                        <input
                          type="password"
                          autoComplete="off"
                          value={keyDrafts[p.id] || ''}
                          onChange={(e) => setKeyDrafts((prev) => ({ ...prev, [p.id]: e.target.value }))}
                          placeholder={p.hasApiKey ? 'Enter new API key to replace...' : 'Paste your API key...'}
                          className="flex-1 min-w-0 px-3.5 py-2 rounded-full liquid-terminal-entry text-xs font-mono ink-primary outline-none focus:border-cyan-400"
                        />
                      )}
                      {p.category === 'self_hosted' && (
                        <input
                          type="url"
                          value={urlDrafts[p.id] ?? p.endpointUrl}
                          onChange={(e) => setUrlDrafts((prev) => ({ ...prev, [p.id]: e.target.value }))}
                          placeholder={p.endpointUrl}
                          className="flex-1 min-w-0 px-3.5 py-2 rounded-full liquid-terminal-entry text-xs font-mono ink-primary outline-none focus:border-cyan-400"
                        />
                      )}
                      <div className="flex items-center gap-1.5 shrink-0">
                        <button
                          type="button"
                          disabled={savingProv === p.id}
                          onClick={() => void handleSaveProvider(p.id, false)}
                          className="px-3.5 py-2 rounded-full liquid-hero-btn preserve-white text-xs font-bold cursor-pointer"
                        >
                          {savingProv === p.id ? '...' : isBg ? 'Запази' : 'Save'}
                        </button>
                        {p.requiresApiKey && p.apiKeySource === 'ui' && (
                          <button
                            type="button"
                            onClick={() => void handleSaveProvider(p.id, true)}
                            className="px-3 py-2 rounded-full liquid-control-pill text-xs text-rose-400 font-semibold cursor-pointer"
                          >
                            {isBg ? 'Изтрий' : 'Clear'}
                          </button>
                        )}
                      </div>
                    </div>
                  )}
                </div>
              ))}
            </div>
          )}

          {section === 'custom' && (
            <form onSubmit={handleAddCustom} className="space-y-3 max-w-lg mx-auto">
              <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                <div>
                  <label className="block text-[11px] font-semibold ink-secondary mb-1">Model ID *</label>
                  <input
                    required
                    value={cId}
                    onChange={(e) => setCId(e.target.value)}
                    placeholder="e.g. mistral-large-latest or llama3.2:3b"
                    className="w-full px-3.5 py-2 rounded-full liquid-terminal-entry text-xs font-mono ink-primary outline-none"
                  />
                </div>
                <div>
                  <label className="block text-[11px] font-semibold ink-secondary mb-1">Display Name *</label>
                  <input
                    required
                    value={cName}
                    onChange={(e) => setCName(e.target.value)}
                    placeholder="e.g. My Local Llama 3.2"
                    className="w-full px-3.5 py-2 rounded-full liquid-terminal-entry text-xs ink-primary outline-none"
                  />
                </div>
              </div>

              <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
                <div>
                  <label className="block text-[11px] font-semibold ink-secondary mb-1">Provider</label>
                  <select
                    value={cProvider}
                    onChange={(e) => setCProvider(e.target.value as AiProviderKind)}
                    className="w-full px-3.5 py-2 rounded-full liquid-terminal-entry text-xs ink-primary outline-none"
                  >
                    <option value="custom">Custom OpenAI-Compatible</option>
                    <option value="ollama">Ollama (Self-Hosted)</option>
                    <option value="lmstudio">LM Studio (Self-Hosted)</option>
                    <option value="llamacpp">llama.cpp / vLLM</option>
                    <option value="openrouter">OpenRouter</option>
                    <option value="openai">OpenAI</option>
                    <option value="anthropic">Anthropic</option>
                    <option value="gemini">Google Gemini</option>
                    <option value="groq">Groq</option>
                    <option value="huggingface">Hugging Face</option>
                    <option value="deepseek">DeepSeek</option>
                  </select>
                </div>
                <div className="flex items-end pb-2">
                  <label className="flex items-center gap-2 text-xs font-semibold ink-primary cursor-pointer">
                    <input
                      type="checkbox"
                      checked={cVision}
                      onChange={(e) => setCVision(e.target.checked)}
                      className="rounded accent-cyan-400"
                    />
                    <span>{isBg ? 'Поддържа екранна визия (Vision)' : 'Supports Screen Vision (Multimodal)'}</span>
                  </label>
                </div>
              </div>

              <div>
                <label className="block text-[11px] font-semibold ink-secondary mb-1">
                  Endpoint URL {cProvider === 'custom' ? '*' : '(optional override)'}
                </label>
                <input
                  type="url"
                  required={cProvider === 'custom'}
                  value={cEndpoint}
                  onChange={(e) => setCEndpoint(e.target.value)}
                  placeholder={
                    cProvider === 'ollama'
                      ? 'http://192.168.1.50:11434'
                      : 'https://api.example.com/v1/chat/completions'
                  }
                  className="w-full px-3.5 py-2 rounded-full liquid-terminal-entry text-xs font-mono ink-primary outline-none"
                />
              </div>

              <div>
                <label className="block text-[11px] font-semibold ink-secondary mb-1">
                  API Key (optional — uses provider key if blank)
                </label>
                <input
                  type="password"
                  autoComplete="off"
                  value={cApiKey}
                  onChange={(e) => setCApiKey(e.target.value)}
                  placeholder="sk-..."
                  className="w-full px-3.5 py-2 rounded-full liquid-terminal-entry text-xs font-mono ink-primary outline-none"
                />
              </div>

              <div>
                <label className="block text-[11px] font-semibold ink-secondary mb-1">Description</label>
                <input
                  value={cDesc}
                  onChange={(e) => setCDesc(e.target.value)}
                  placeholder="Short description..."
                  className="w-full px-3.5 py-2 rounded-full liquid-terminal-entry text-xs ink-primary outline-none"
                />
              </div>

              <button
                type="submit"
                className="w-full py-2.5 rounded-full liquid-hero-btn preserve-white text-xs font-display font-bold cursor-pointer"
              >
                {isBg ? 'Запази и избери модела' : 'Save & Select Model'}
              </button>
            </form>
          )}
        </div>
      </motion.div>
    </div>
  );
};

// =====================================================================
// 2. PER-PC STRUCTURED PERSISTENT MEMORY DRAWER
// =====================================================================
interface MemoryDrawerProps {
  isOpen: boolean;
  isBg: boolean;
  onClose: () => void;
  hosts: HostDevice[];
  initialHostId?: string;
  memoryMap: Record<string, HostAiMemoryRecord>;
  onRefreshMemory: () => Promise<void>;
  onToast?: (msg: string) => void;
}

const DEFAULT_CATEGORIES = [
  { id: 'browser', labelEn: 'Default Browser', labelBg: 'Браузър по подразбиране' },
  { id: 'editor', labelEn: 'Default Editor / IDE', labelBg: 'Редактор / IDE' },
  { id: 'terminal', labelEn: 'Default Terminal', labelBg: 'Терминал' },
  { id: 'media', labelEn: 'Default Media App', labelBg: 'Медия приложение' },
];

export const AiMemoryDrawer: React.FC<MemoryDrawerProps> = ({
  isOpen,
  isBg,
  onClose,
  hosts,
  initialHostId,
  memoryMap,
  onRefreshMemory,
  onToast,
}) => {
  const [selectedId, setSelectedId] = useState<string>(initialHostId || hosts[0]?.id || '__global__');
  const [newFact, setNewFact] = useState('');
  const [isSyncing, setIsSyncing] = useState(false);
  const [syncBadge, setSyncBadge] = useState<string | null>(null);

  useEffect(() => {
    if (!isOpen) return;
    if (initialHostId && (initialHostId === '__global__' || hosts.some((h) => h.id === initialHostId))) {
      setSelectedId(initialHostId);
    }
  }, [isOpen, initialHostId, hosts]);

  useEffect(() => {
    if (!isOpen) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') onClose();
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [isOpen, onClose]);

  if (!isOpen) return null;

  const effectiveSelectedId =
    selectedId === '__global__' || hosts.some((h) => h.id === selectedId)
      ? selectedId
      : '__global__';
  const isGlobal = effectiveSelectedId === '__global__';
  const hostObj = hosts.find((h) => h.id === effectiveSelectedId);
  const record: HostAiMemoryRecord = memoryMap[effectiveSelectedId] || {
    defaults: {},
    aliases: {},
    persistent: [],
    session: [],
    discoveredApps: [],
    updatedAt: 0,
  };

  const handleSyncFromHost = async () => {
    if (!hostObj) return;
    setIsSyncing(true);
    setSyncBadge(null);
    try {
      const res = await fetch(`/api/ai/memory/${encodeURIComponent(hostObj.id)}/sync`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify({ host: toAuthorizedHostPayload(hostObj), includeApps: true }),
      });
      const data = await res.json().catch(() => ({}));
      await onRefreshMemory();
      setSyncBadge(
        data.synced
          ? isBg
            ? `Синхронизирано с ${hostObj.name} (${(data.apps || []).length} приложения)`
            : `Synced with ${hostObj.name} (${(data.apps || []).length} apps detected)`
          : data.error || (isBg ? 'Хостът е офлайн — показан е локалният кеш' : 'Host offline — showing local cache')
      );
    } catch {
      setSyncBadge('Sync failed');
    } finally {
      setIsSyncing(false);
    }
  };

  const handleUpdateMem = async (patch: Record<string, any>) => {
    try {
      const res = await fetch(`/api/ai/memory/${encodeURIComponent(effectiveSelectedId)}/update`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify({ ...patch, ...(hostObj ? { host: toAuthorizedHostPayload(hostObj) } : {}) }),
      });
      if (res.ok) {
        await onRefreshMemory();
        onToast?.(isBg ? '✓ Паметта е обновена' : '✓ Memory updated');
      }
    } catch {}
  };

  const handleAddFact = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!newFact.trim()) return;
    const text = newFact.trim();
    setNewFact('');
    await handleUpdateMem({ op: 'add_fact', fact: text });
  };

  const discoveredApps = record.discoveredApps || [];

  return (
    <div
      className="fixed inset-0 z-[115] flex items-center justify-center p-3 sm:p-5 backdrop-blur-md modal-backdrop-scrim"
      style={{ backgroundColor: 'var(--backdrop-scrim)' }}
      onClick={(e) => e.target === e.currentTarget && onClose()}
    >
      <motion.div
        variants={MODAL_BUBBLE_VARIANTS}
        initial="initial"
        animate="animate"
        exit="exit"
        className="w-full max-w-2xl max-h-[88dvh] flex flex-col rounded-[28px] glass-liquid-modal overflow-hidden ink-primary"
      >
        <div className="px-5 py-4 border-b border-[var(--surface-border-subtle)] flex items-center justify-between gap-3">
          <div className="flex items-center gap-3 min-w-0">
            <div className="w-9 h-9 squircle-badge squircle-violet flex items-center justify-center shrink-0">
              <HardDrive className="w-4.5 h-4.5" />
            </div>
            <div className="min-w-0">
              <h3 className="font-display font-extrabold text-sm sm:text-base truncate">
                {isBg ? 'Персонална AI Памет по Компютър' : 'Per-PC Persistent AI Memory'}
              </h3>
              <p className="text-[11px] ink-muted truncate">
                {isBg
                  ? 'Синхронизира се с всеки PC агент + локален кеш за спящи устройства'
                  : 'Host-synced to each PC’s ai_memory.json + offline local cache'}
              </p>
            </div>
          </div>
          <button type="button" onClick={onClose} className="w-8 h-8 rounded-full liquid-control-pill flex items-center justify-center cursor-pointer">
            <X className="w-4 h-4" />
          </button>
        </div>

        {/* Beginner Tip */}
        <div className="px-5 pt-2.5 text-[11px] ink-secondary">
          {isBg
            ? 'Съвет: Изберете компютър по-долу, за да зададете любимия му браузър (Zen, Chrome, Firefox) или приложения — AI ги помни за всяко PC поотделно.'
            : 'Tip: Pick a PC below to set its default browser (e.g., Zen, Chrome, Firefox) or custom shortcuts — AI remembers them per PC.'}
        </div>

        {/* Host selector + Sync */}
        <div className="px-5 pt-3.5 flex flex-wrap items-center gap-2">
          <select
            value={effectiveSelectedId}
            onChange={(e) => {
              setSelectedId(e.target.value);
              setSyncBadge(null);
            }}
            className="flex-1 min-w-[200px] px-3.5 py-2 rounded-full liquid-control-pill text-xs font-mono font-bold ink-primary outline-none cursor-pointer"
          >
            <option value="__global__">🌐 {isBg ? 'Глобална памет (Всички PC)' : 'Global Fleet Memory (All PCs)'}</option>
            {hosts.map((h) => (
              <option key={h.id} value={h.id}>
                {h.isOnline ? '🟢' : '🟠'} {h.name} ({h.ip})
              </option>
            ))}
          </select>

          {!isGlobal && hostObj && (
            <button
              type="button"
              disabled={isSyncing}
              onClick={() => void handleSyncFromHost()}
              className="px-3.5 py-2 rounded-full liquid-hero-btn preserve-white text-xs font-bold flex items-center gap-1.5 cursor-pointer"
            >
              <RefreshCw className={`w-3.5 h-3.5 ${isSyncing ? 'animate-spin' : ''}`} />
              <span>{isBg ? 'Синхронизирай & Сканирай' : 'Sync & Scan Apps'}</span>
            </button>
          )}
        </div>

        {syncBadge && (
          <div className="mx-5 mt-2.5 px-3 py-1.5 rounded-2xl bg-cyan-500/12 border border-cyan-400/30 text-[11px] ink-primary">
            {syncBadge}
          </div>
        )}

        <div className="flex-1 overflow-y-auto p-5 space-y-5 bouncy-scroll">
          {/* Structured App Defaults */}
          <div className="space-y-2.5">
            <div className="text-[11px] font-display font-bold uppercase tracking-wider text-cyan-400">
              {isBg ? 'Приложения по подразбиране' : 'Remembered App Defaults'}
            </div>
            <div className="grid grid-cols-1 sm:grid-cols-2 gap-2.5">
              {DEFAULT_CATEGORIES.map((cat) => {
                const currentDef = record.defaults?.[cat.id];
                const candidates = discoveredApps.filter((a) => a.category === cat.id);
                return (
                  <div key={cat.id} className="rounded-2xl glass-liquid-subtle p-3 space-y-2">
                    <div className="flex items-center justify-between gap-2">
                      <span className="text-xs font-bold ink-primary">{isBg ? cat.labelBg : cat.labelEn}</span>
                      {currentDef && (
                        <button
                          type="button"
                          onClick={() => void handleUpdateMem({ op: 'clear_default', category: cat.id })}
                          className="text-[10px] text-rose-400 hover:underline cursor-pointer"
                        >
                          {isBg ? 'Изчисти' : 'Clear'}
                        </button>
                      )}
                    </div>

                    {candidates.length > 0 ? (
                      <select
                        value={currentDef?.id || ''}
                        onChange={(e) => {
                          const chosen = candidates.find((c) => c.id === e.target.value);
                          if (chosen) {
                            void handleUpdateMem({ op: 'set_default', category: cat.id, app: chosen });
                          } else {
                            void handleUpdateMem({ op: 'clear_default', category: cat.id });
                          }
                        }}
                        className="w-full px-3 py-1.5 rounded-full liquid-terminal-entry text-xs ink-primary outline-none"
                      >
                        <option value="">{isBg ? '— Питай ме всеки път —' : '— Ask me when prompted —'}</option>
                        {candidates.map((app) => (
                          <option key={app.id} value={app.id}>
                            {app.name}
                          </option>
                        ))}
                      </select>
                    ) : (
                      <div className="text-[11px] font-mono ink-secondary">
                        {currentDef ? (
                          <span className="text-emerald-400 font-semibold">✓ {currentDef.name}</span>
                        ) : (
                          <span className="ink-muted">
                            {isBg ? 'Не е зададено (сканирай PC или попитай AI)' : 'Unset (Scan Apps or ask AI to open)'}
                          </span>
                        )}
                      </div>
                    )}
                  </div>
                );
              })}
            </div>
          </div>

          {/* Persistent Freeform Facts */}
          <div className="space-y-2.5">
            <div className="text-[11px] font-display font-bold uppercase tracking-wider text-emerald-400">
              {isBg ? 'Запомнени правила и факти' : 'Persistent Facts & Rules'} ({record.persistent.length})
            </div>

            <form onSubmit={handleAddFact} className="flex gap-2">
              <input
                value={newFact}
                onChange={(e) => setNewFact(e.target.value)}
                placeholder={
                  isBg
                    ? 'напр. "Проектите са в D:\\Dev" или "Никога не спирай Docker"'
                    : 'e.g. "Projects are in D:\\Dev" or "Never close Docker"'
                }
                className="flex-1 px-3.5 py-2 rounded-full liquid-terminal-entry text-xs ink-primary outline-none focus:border-cyan-400"
              />
              <button
                type="submit"
                disabled={!newFact.trim()}
                className="px-4 py-2 rounded-full liquid-hero-btn preserve-white disabled:opacity-45 text-xs font-bold flex items-center gap-1 cursor-pointer"
              >
                <Plus className="w-3.5 h-3.5" />
                <span>{isBg ? 'Добави' : 'Add'}</span>
              </button>
            </form>

            {record.persistent.length === 0 ? (
              <div className="text-xs ink-muted text-center py-5 rounded-2xl border border-dashed border-[var(--surface-border-subtle)]">
                {isBg
                  ? 'Все още няма запомнени факти. Можете да кажете на AI „Запомни, че...“ в чата!'
                  : 'No persistent facts saved yet. You can also tell the AI "Remember that..." in chat!'}
              </div>
            ) : (
              <div className="space-y-1.5">
                {record.persistent.map((fact, idx) => (
                  <div key={idx} className="flex items-center justify-between gap-2 px-3.5 py-2.5 rounded-2xl liquid-terminal-entry text-xs">
                    <span className="break-words min-w-0 flex-1">{fact}</span>
                    <button
                      type="button"
                      onClick={() => void handleUpdateMem({ op: 'remove_fact', fact })}
                      className="p-1.5 rounded-full text-rose-400 hover:bg-rose-500/15 cursor-pointer shrink-0"
                      aria-label="Delete fact"
                    >
                      <Trash2 className="w-3.5 h-3.5" />
                    </button>
                  </div>
                ))}
              </div>
            )}
          </div>
        </div>
      </motion.div>
    </div>
  );
};

// =====================================================================
// 3. SAVED AI ROUTINES / PLAYBOOKS DRAWER
// =====================================================================
interface RoutinesDrawerProps {
  isOpen: boolean;
  isBg: boolean;
  onClose: () => void;
  routines: AiRoutine[];
  onRunRoutine: (routine: AiRoutine) => void;
  onRefreshRoutines: () => Promise<void>;
}

export const AiRoutinesDrawer: React.FC<RoutinesDrawerProps> = ({
  isOpen,
  isBg,
  onClose,
  routines,
  onRunRoutine,
  onRefreshRoutines,
}) => {
  const [creating, setCreating] = useState(false);
  const [rName, setRName] = useState('');
  const [rDesc, setRDesc] = useState('');
  const [rPrompt, setRPrompt] = useState('');
  const [rScope, setRScope] = useState<'single' | 'selected' | 'all' | 'group'>('all');

  useEffect(() => {
    if (!isOpen) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') onClose();
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [isOpen, onClose]);

  if (!isOpen) return null;

  const handleSave = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!rName.trim() || !rPrompt.trim()) return;
    try {
      const res = await fetch('/api/ai/routines', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'include',
        body: JSON.stringify({
          name: rName.trim(),
          description: rDesc.trim() || rPrompt.trim().slice(0, 90),
          prompt: rPrompt.trim(),
          defaultScope: rScope,
        }),
      });
      if (!res.ok) return;
      setRName('');
      setRDesc('');
      setRPrompt('');
      setCreating(false);
      await onRefreshRoutines();
    } catch {
      // network error handled gracefully without unhandled rejection
    }
  };

  const handleDelete = async (id: string) => {
    try {
      const res = await fetch(`/api/ai/routines/${encodeURIComponent(id)}`, { method: 'DELETE', credentials: 'include' });
      if (res.ok) {
        await onRefreshRoutines();
      }
    } catch {
      // network error handled gracefully
    }
  };

  return (
    <div
      className="fixed inset-0 z-[115] flex items-center justify-center p-3 sm:p-5 backdrop-blur-md modal-backdrop-scrim"
      style={{ backgroundColor: 'var(--backdrop-scrim)' }}
      onClick={(e) => e.target === e.currentTarget && onClose()}
    >
      <motion.div
        variants={MODAL_BUBBLE_VARIANTS}
        initial="initial"
        animate="animate"
        exit="exit"
        className="w-full max-w-2xl max-h-[86dvh] flex flex-col rounded-[28px] glass-liquid-modal overflow-hidden ink-primary"
      >
        <div className="px-5 py-4 border-b border-[var(--surface-border-subtle)] flex items-center justify-between gap-3">
          <div className="flex items-center gap-3">
            <div className="w-9 h-9 squircle-badge squircle-emerald flex items-center justify-center shrink-0">
              <Zap className="w-4.5 h-4.5" />
            </div>
            <div>
              <h3 className="font-display font-extrabold text-sm sm:text-base">
                {isBg ? 'AI Рутини и Multi-PC Плейбуци' : 'Saved AI Routines & Multi-PC Playbooks'}
              </h3>
              <p className="text-[11px] ink-muted">
                {isBg ? 'Стартирайте сложни команди на 1, избрани или всички PC с 1 клик' : 'Run reusable multi-step AI workflows across 1, selected, or all PCs'}
              </p>
            </div>
          </div>
          <div className="flex items-center gap-2">
            <button
              type="button"
              onClick={() => setCreating((v) => !v)}
              className="px-3 py-1.5 rounded-full liquid-hero-btn preserve-white text-xs font-bold flex items-center gap-1 cursor-pointer"
            >
              <Plus className="w-3.5 h-3.5" />
              <span>{creating ? (isBg ? 'Назад' : 'Back') : isBg ? 'Нова рутина' : 'New Routine'}</span>
            </button>
            <button type="button" onClick={onClose} className="w-8 h-8 rounded-full liquid-control-pill flex items-center justify-center cursor-pointer">
              <X className="w-4 h-4" />
            </button>
          </div>
        </div>

        <div className="flex-1 overflow-y-auto p-5 space-y-3 bouncy-scroll">
          {creating ? (
            <form onSubmit={handleSave} className="space-y-3">
              <input
                required
                value={rName}
                onChange={(e) => setRName(e.target.value)}
                placeholder={isBg ? 'Име на рутината (напр. Сутрешен старт)' : 'Routine name (e.g. Morning Workspace)'}
                className="w-full px-4 py-2.5 rounded-full liquid-terminal-entry text-xs ink-primary outline-none"
              />
              <input
                value={rDesc}
                onChange={(e) => setRDesc(e.target.value)}
                placeholder={isBg ? 'Кратко описание' : 'Short description'}
                className="w-full px-4 py-2.5 rounded-full liquid-terminal-entry text-xs ink-primary outline-none"
              />
              <textarea
                required
                rows={3}
                value={rPrompt}
                onChange={(e) => setRPrompt(e.target.value)}
                placeholder={isBg ? 'AI инструкция (напр. Отвори браузъра и провери здравето на всички компютри)' : 'AI prompt to execute (e.g. Open my default browser and run a health check)'}
                className="w-full px-4 py-2.5 rounded-2xl liquid-terminal-entry text-xs ink-primary outline-none resize-none"
              />
              <div className="flex items-center justify-between gap-2">
                <select
                  value={rScope}
                  onChange={(e) => setRScope(e.target.value as 'single' | 'selected' | 'all' | 'group')}
                  className="px-3.5 py-2 rounded-full liquid-control-pill text-xs ink-primary"
                >
                  <option value="all">{isBg ? 'По подразбиране: Всички PC' : 'Default scope: All PCs'}</option>
                  <option value="selected">{isBg ? 'По подразбиране: Избраните' : 'Default scope: Selected PCs'}</option>
                  <option value="single">{isBg ? 'По подразбиране: 1 PC' : 'Default scope: Single PC'}</option>
                </select>
                <button type="submit" className="px-5 py-2 rounded-full liquid-hero-btn preserve-white text-xs font-bold cursor-pointer">
                  {isBg ? 'Запази рутината' : 'Save Routine'}
                </button>
              </div>
            </form>
          ) : (
            <div className="grid grid-cols-1 sm:grid-cols-2 gap-2.5">
              {routines.map((rt) => (
                <div key={rt.id} className="rounded-2xl glass-liquid-subtle p-3.5 flex flex-col justify-between gap-3">
                  <div>
                    <div className="flex items-center justify-between gap-2">
                      <span className="font-display font-bold text-xs ink-primary">{rt.name}</span>
                      <span className="px-2 py-0.5 rounded-full bg-cyan-500/14 text-cyan-400 text-[10px] font-mono uppercase">
                        {rt.defaultScope}
                      </span>
                    </div>
                    <p className="text-[11px] ink-muted mt-1 line-clamp-2">{rt.description}</p>
                  </div>
                  <div className="flex items-center justify-between gap-2 pt-2 border-t border-white/[0.06]">
                    <motion.button
                      type="button"
                      whileTap={{ scale: 0.93 }}
                      transition={SPRING_POP}
                      onClick={() => {
                        onRunRoutine(rt);
                        onClose();
                      }}
                      className="px-3.5 py-1.5 rounded-full liquid-hero-btn preserve-white text-xs font-bold flex items-center gap-1.5 cursor-pointer"
                    >
                      <Play className="w-3 h-3 fill-current" />
                      <span>{isBg ? 'Изпълни' : 'Run Now'}</span>
                    </motion.button>
                    {!rt.isBuiltIn && (
                      <button
                        type="button"
                        onClick={() => void handleDelete(rt.id)}
                        className="p-1.5 rounded-full text-rose-400 hover:bg-rose-500/15 cursor-pointer"
                        aria-label="Delete routine"
                      >
                        <Trash2 className="w-3.5 h-3.5" />
                      </button>
                    )}
                  </div>
                </div>
              ))}
            </div>
          )}
        </div>
      </motion.div>
    </div>
  );
};
