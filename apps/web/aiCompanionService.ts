import crypto from 'crypto';
import fs from 'fs';
import net from 'net';
import os from 'os';
import path from 'path';
import { spawn } from 'child_process';
import { GoogleGenAI } from '@google/genai';
import { runEncryptedAgentRpc } from './agentRpc.ts';
import { validateLanAgentHost } from './src/utils/networkGuard.ts';

// =====================================================================
// TYPES & SHARED SCHEMAS
// =====================================================================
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

export type AutonomyMode = 'ask_always' | 'smart_auto' | 'full_auto';
export type TargetScopeMode = 'single' | 'selected' | 'all' | 'group';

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
  endpointUrl?: string;
  relayHostIp?: string;
  relayHostPort?: number;
  relayBackend?: 'ollama' | 'lmstudio' | 'openai_local';
}

export interface ProviderConfigRecord {
  id: AiProviderKind;
  name: string;
  category: 'cloud_byok' | 'open_source_free' | 'self_hosted' | 'custom';
  endpointUrl: string;
  apiKeyEnc?: string; // DPAPI-sealed on Windows; mode 0600 on POSIX
  apiKeyHint?: string;
  enabled: boolean;
  requiresApiKey: boolean;
  docsHint: string;
}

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

export interface AppRef {
  id: string;
  name: string;
  category?: string;
  executable?: string;
  args?: string[];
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

export interface HostGroup {
  id: string;
  name: string;
  hostIds: string[];
  color?: string;
  createdAt: number;
}

export interface AiRoutine {
  id: string;
  name: string;
  description: string;
  prompt: string;
  defaultScope: TargetScopeMode;
  targetHostIds?: string[];
  targetGroupId?: string;
  icon?: string;
  isBuiltIn?: boolean;
  createdAt: number;
}

export interface FleetHostRef {
  id: string;
  name: string;
  ip: string;
  port?: number;
  mac?: string;
  os?: 'windows' | 'linux' | string;
  isOnline?: boolean;
  ping?: number;
  cpuUsage?: number;
  ramUsage?: number;
  diskUsage?: string;
  tags?: string[];
  authToken?: string;
  tlsFingerprint?: string;
}

export interface PerHostExecutionResult {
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
  choices?: AppRef[];
  category?: string;
  url?: string;
  app?: AppRef;
  imageBase64?: string;
  health?: Record<string, any>;
}

export interface DisambiguationPrompt {
  id: string;
  hostId: string;
  hostName: string;
  hostIp: string;
  hostPort?: number;
  category: string;
  url?: string;
  choices: AppRef[];
  resolved?: boolean;
  chosenAppId?: string;
}

export interface ActionPlanStep {
  id: string;
  tool: string;
  label: string;
  args: Record<string, any>;
  targetHostIds: string[];
  targetNames: string[];
  risk: 'safe' | 'moderate' | 'high';
  scopeExpansion?: boolean;
  status: 'pending' | 'executed' | 'partial' | 'cancelled' | 'failed';
  results?: PerHostExecutionResult[];
}

export interface MemoryChangeEvent {
  id: string;
  hostId: string;
  hostName: string;
  kind: 'set_default' | 'clear_default' | 'add_fact' | 'remove_fact';
  summary: string;
  undoPayload: Record<string, any>;
}

export interface ServerBridgeDeps {
  rootDir: string;
  appDataDir: string;
  getPythonBin: () => string;
  getControlSecret: () => Promise<string>;
  loadDaemonConfig: () => Promise<Record<string, any>>;
  inspectCommandSecurity: (cmd: unknown) => {
    blocked: boolean;
    requiresConfirmation: boolean;
    riskLevel: string;
    reason?: string;
    sanitizedCmd: string;
  };
  sendRealWolPacket: (mac: string, broadcastIp?: string, port?: number) => Promise<void>;
  validateExternalHttpUrl: (
    rawUrl: string,
    options?: { requireHttps?: boolean; allowLoopback?: boolean }
  ) => Promise<{ valid: boolean; normalized?: string; error?: string }>;
  isAllowedAgentTargetIp: (ip: string) => boolean;
  probeTcpPortWithRtt: (ip: string, port: number, timeoutMs?: number) => Promise<{ open: boolean; rttMs: number }>;
  dispatchLiveAgentCommand: (
    targetHost: string,
    port: number,
    messagePayload: Record<string, unknown>,
    awaitEvent?: string,
    timeoutMs?: number,
    authToken?: string
  ) => Promise<{ ok: boolean; response?: any; error?: string; requiresHostApproval?: boolean }>;
  addServerLog: (level: 'INFO' | 'SECURITY' | 'DIAG' | 'WARN' | 'ALERT', message: string) => void;
}

// =====================================================================
// BUILT-IN MULTI-PROVIDER & OPEN-SOURCE MODEL CATALOG
// =====================================================================
const DEFAULT_OLLAMA_BASE = (process.env.OLLAMA_HOST || 'http://127.0.0.1:11434').replace(/\/+$/, '');
const DEFAULT_LMSTUDIO_BASE = (process.env.LMSTUDIO_HOST || 'http://127.0.0.1:1234/v1').replace(/\/+$/, '');
const DEFAULT_LLAMACPP_BASE = (process.env.LLAMACPP_HOST || 'http://127.0.0.1:8080/v1').replace(/\/+$/, '');

export const DEFAULT_PROVIDERS: ProviderConfigRecord[] = [
  {
    id: 'gemini',
    name: 'Google Gemini',
    category: 'cloud_byok',
    endpointUrl: 'https://generativelanguage.googleapis.com',
    enabled: true,
    requiresApiKey: true,
    docsHint: 'Google AI Studio API key (free tier available)',
  },
  {
    id: 'openai',
    name: 'OpenAI',
    category: 'cloud_byok',
    endpointUrl: 'https://api.openai.com/v1/chat/completions',
    enabled: true,
    requiresApiKey: true,
    docsHint: 'OpenAI API key (sk-...)',
  },
  {
    id: 'anthropic',
    name: 'Anthropic Claude',
    category: 'cloud_byok',
    endpointUrl: 'https://api.anthropic.com/v1/messages',
    enabled: true,
    requiresApiKey: true,
    docsHint: 'Anthropic Console API key (sk-ant-...)',
  },
  {
    id: 'openrouter',
    name: 'OpenRouter (Open-Source + Free Tier)',
    category: 'open_source_free',
    endpointUrl: 'https://openrouter.ai/api/v1/chat/completions',
    enabled: true,
    requiresApiKey: true,
    docsHint: 'Includes free open-source :free models (Llama 3.3, Qwen 2.5, DeepSeek-R1, Gemma 3)',
  },
  {
    id: 'groq',
    name: 'Groq (Fast Open-Source Free Tier)',
    category: 'open_source_free',
    endpointUrl: 'https://api.groq.com/openai/v1/chat/completions',
    enabled: true,
    requiresApiKey: true,
    docsHint: 'Ultra-fast open-source inference with free tier (gsk_...)',
  },
  {
    id: 'huggingface',
    name: 'Hugging Face Inference (Open-Source)',
    category: 'open_source_free',
    endpointUrl: 'https://router.huggingface.co/v1/chat/completions',
    enabled: true,
    requiresApiKey: true,
    docsHint: 'Hugging Face access token (hf_...) for open-source models',
  },
  {
    id: 'deepseek',
    name: 'DeepSeek Cloud',
    category: 'cloud_byok',
    endpointUrl: 'https://api.deepseek.com/v1/chat/completions',
    enabled: true,
    requiresApiKey: true,
    docsHint: 'DeepSeek Platform API key',
  },
  {
    id: 'ollama',
    name: 'Ollama (Self-Hosted Local / LAN)',
    category: 'self_hosted',
    endpointUrl: DEFAULT_OLLAMA_BASE,
    enabled: true,
    requiresApiKey: false,
    docsHint: '100% private local or LAN Ollama server — auto-discovers installed models',
  },
  {
    id: 'lmstudio',
    name: 'LM Studio (Self-Hosted Local / LAN)',
    category: 'self_hosted',
    endpointUrl: DEFAULT_LMSTUDIO_BASE,
    enabled: true,
    requiresApiKey: false,
    docsHint: 'Local LM Studio OpenAI-compatible server (default :1234/v1)',
  },
  {
    id: 'llamacpp',
    name: 'llama.cpp / vLLM (Self-Hosted)',
    category: 'self_hosted',
    endpointUrl: DEFAULT_LLAMACPP_BASE,
    enabled: true,
    requiresApiKey: false,
    docsHint: 'Self-hosted llama-server, vLLM, or LocalAI OpenAI-compatible server',
  },
  {
    id: 'host_relay',
    name: 'Host-PC AI Relay (Encrypted WS)',
    category: 'self_hosted',
    endpointUrl: 'ws://host-agent/op-llm-stream',
    enabled: true,
    requiresApiKey: false,
    docsHint: 'Runs open-source Ollama/LM Studio on any connected PC via encrypted WebSocket 0x0B',
  },
];

export const DEFAULT_BUILTIN_MODELS: AiModelEntry[] = [
  // Cloud BYO-Key
  {
    id: 'gemini-2.5-flash',
    name: 'Gemini 2.5 Flash',
    provider: 'gemini',
    description: 'Fast multimodal reasoning + screen vision for real-time fleet orchestration',
    contextWindow: '1.0M',
    supportsVision: true,
  },
  {
    id: 'gemini-2.5-pro',
    name: 'Gemini 2.5 Pro',
    provider: 'gemini',
    description: 'Deep reasoning, security auditing, and complex multi-PC planning',
    contextWindow: '1.0M',
    supportsVision: true,
  },
  {
    id: 'gpt-4o',
    name: 'OpenAI GPT-4o',
    provider: 'openai',
    description: 'Flagship multimodal OpenAI model with screen vision and reliable tool calls',
    contextWindow: '128k',
    supportsVision: true,
  },
  {
    id: 'gpt-4o-mini',
    name: 'OpenAI GPT-4o Mini',
    provider: 'openai',
    description: 'Fast, low-cost OpenAI model with vision support',
    contextWindow: '128k',
    supportsVision: true,
  },
  {
    id: 'claude-sonnet-4-20250514',
    name: 'Claude Sonnet 4',
    provider: 'anthropic',
    description: 'Anthropic Claude with strong system administration reasoning & vision',
    contextWindow: '200k',
    supportsVision: true,
  },
  {
    id: 'claude-3-5-haiku-latest',
    name: 'Claude 3.5 Haiku',
    provider: 'anthropic',
    description: 'Fast, lightweight Anthropic model for rapid commands',
    contextWindow: '200k',
    supportsVision: true,
  },
  {
    id: 'deepseek-chat',
    name: 'DeepSeek V3 (Cloud)',
    provider: 'deepseek',
    description: 'Strong open-weight model hosted on DeepSeek API',
    contextWindow: '128k',
  },
  // Open-Source Cloud Free-Tier Presets
  {
    id: 'meta-llama/llama-3.3-70b-instruct:free',
    name: 'Llama 3.3 70B (OpenRouter Free)',
    provider: 'openrouter',
    description: 'Open-source Meta Llama 3.3 70B on OpenRouter free tier',
    contextWindow: '128k',
    isFreeTier: true,
  },
  {
    id: 'qwen/qwen-2.5-coder-32b-instruct:free',
    name: 'Qwen 2.5 Coder 32B (OpenRouter Free)',
    provider: 'openrouter',
    description: 'Open-source coding & shell automation model on OpenRouter free tier',
    contextWindow: '32k',
    isFreeTier: true,
  },
  {
    id: 'deepseek/deepseek-r1:free',
    name: 'DeepSeek-R1 (OpenRouter Free)',
    provider: 'openrouter',
    description: 'Open-source DeepSeek-R1 reasoning model on OpenRouter free tier',
    contextWindow: '128k',
    isFreeTier: true,
  },
  {
    id: 'google/gemma-3-27b-it:free',
    name: 'Gemma 3 27B Vision (OpenRouter Free)',
    provider: 'openrouter',
    description: 'Open-source Google Gemma 3 multimodal model on OpenRouter free tier',
    contextWindow: '96k',
    supportsVision: true,
    isFreeTier: true,
  },
  {
    id: 'llama-3.3-70b-versatile',
    name: 'Llama 3.3 70B (Groq Free Tier)',
    provider: 'groq',
    description: 'Ultra-low-latency open-source Llama 3.3 hosted on Groq',
    contextWindow: '128k',
    isFreeTier: true,
  },
  {
    id: 'deepseek-r1-distill-llama-70b',
    name: 'DeepSeek-R1 Distill 70B (Groq)',
    provider: 'groq',
    description: 'Fast reasoning open-source model on Groq',
    contextWindow: '128k',
    isFreeTier: true,
  },
  {
    id: 'Qwen/Qwen2.5-Coder-32B-Instruct',
    name: 'Qwen 2.5 Coder 32B (Hugging Face)',
    provider: 'huggingface',
    description: 'Open-source Qwen 2.5 Coder via Hugging Face Inference Router',
    contextWindow: '32k',
    isFreeTier: true,
  },
  // Self-Hosted Open-Source Presets
  {
    id: 'qwen2.5-coder:latest',
    name: 'Qwen 2.5 Coder (Ollama Local)',
    provider: 'ollama',
    description: 'Private local open-source coding & PC control assistant via Ollama',
    contextWindow: '128k',
    isSelfHosted: true,
    endpointUrl: DEFAULT_OLLAMA_BASE,
  },
  {
    id: 'llama3.3:latest',
    name: 'Llama 3.3 (Ollama Local)',
    provider: 'ollama',
    description: 'Private self-hosted Meta Llama 3.3 via Ollama',
    contextWindow: '128k',
    isSelfHosted: true,
    endpointUrl: DEFAULT_OLLAMA_BASE,
  },
  {
    id: 'deepseek-r1:latest',
    name: 'DeepSeek-R1 (Ollama Local)',
    provider: 'ollama',
    description: 'Private offline reasoning model via Ollama',
    contextWindow: '128k',
    isSelfHosted: true,
    endpointUrl: DEFAULT_OLLAMA_BASE,
  },
  {
    id: 'gemma3:latest',
    name: 'Gemma 3 Vision (Ollama Local)',
    provider: 'ollama',
    description: 'Private local multimodal model supporting screen vision via Ollama',
    contextWindow: '128k',
    supportsVision: true,
    isSelfHosted: true,
    endpointUrl: DEFAULT_OLLAMA_BASE,
  },
  {
    id: 'local-model',
    name: 'Active LM Studio Model (Local)',
    provider: 'lmstudio',
    description: 'Uses whichever open-source GGUF/MLX model is loaded in LM Studio',
    contextWindow: '32k',
    isSelfHosted: true,
    endpointUrl: DEFAULT_LMSTUDIO_BASE,
  },
];

export const DEFAULT_ROUTINES: AiRoutine[] = [
  {
    id: 'routine-health-audit',
    name: 'Fleet Health Audit',
    description: 'Inspect CPU, RAM, disk, top processes & anomalies across targeted PCs',
    prompt: 'Run a comprehensive fleet health & anomaly audit on all targeted PCs and report any bottlenecks or recommended fixes.',
    defaultScope: 'all',
    icon: 'activity',
    isBuiltIn: true,
    createdAt: 1700000001000,
  },
  {
    id: 'routine-open-browsers',
    name: 'Open Default Browser',
    description: 'Launch each PC’s remembered default browser (asks you once if multiple are installed)',
    prompt: 'Open the browser on the targeted PC(s) using each PC’s remembered default browser.',
    defaultScope: 'selected',
    icon: 'globe',
    isBuiltIn: true,
    createdAt: 1700000002000,
  },
  {
    id: 'routine-morning-workspace',
    name: 'Morning Workspace',
    description: 'Open each PC’s preferred browser and code editor to start the day',
    prompt: 'Prepare my workspace on the targeted PC(s): open the default browser and default code editor.',
    defaultScope: 'all',
    icon: 'sparkles',
    isBuiltIn: true,
    createdAt: 1700000003000,
  },
  {
    id: 'routine-quiet-focus',
    name: 'Mute All PCs',
    description: 'Toggle mute across all targeted workstations instantly',
    prompt: 'Mute audio on all targeted PCs now.',
    defaultScope: 'all',
    icon: 'volume',
    isBuiltIn: true,
    createdAt: 1700000004000,
  },
  {
    id: 'routine-lock-all',
    name: 'Lock Workstations',
    description: 'Lock screen across targeted PCs (asks confirmation in Smart Auto)',
    prompt: 'Lock the screen on all targeted PCs.',
    defaultScope: 'all',
    icon: 'lock',
    isBuiltIn: true,
    createdAt: 1700000005000,
  },
];

// =====================================================================
// FILE, VALIDATION & DPAPI HELPERS
// =====================================================================
const VALID_PROVIDERS = new Set<AiProviderKind>([
  'gemini',
  'openai',
  'anthropic',
  'openrouter',
  'groq',
  'deepseek',
  'huggingface',
  'ollama',
  'lmstudio',
  'llamacpp',
  'host_relay',
  'custom',
]);

const FORBIDDEN_OBJECT_KEYS = new Set(['__proto__', 'constructor', 'prototype', 'tostring', 'valueof']);

function isSafeObjectKey(key: string): boolean {
  const clean = key.trim();
  return clean.length > 0 && clean.length <= 128 && !FORBIDDEN_OBJECT_KEYS.has(clean.toLowerCase());
}

export function isValidWakeableMac(mac?: string | null): boolean {
  if (!mac || typeof mac !== 'string') return false;
  const trimmed = mac.trim();
  const isDelimited = /^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$/.test(trimmed);
  const isBareHex = /^[0-9A-Fa-f]{12}$/.test(trimmed);
  if (!isDelimited && !isBareHex) return false;
  const normalized = trimmed.replace(/[:-]/g, '').toUpperCase();
  return normalized !== '000000000000' && normalized !== 'FFFFFFFFFFFF';
}

const SCRUBBED_DPAPI_ENV_KEYS = new Set([
  'GEMINI_API_KEY',
  'API_KEY',
  'OPENAI_API_KEY',
  'ANTHROPIC_API_KEY',
  'OPENROUTER_API_KEY',
  'GROQ_API_KEY',
  'DEEPSEEK_API_KEY',
  'HF_TOKEN',
  'HUGGINGFACE_API_KEY',
  'GITHUB_TOKEN',
  'GH_TOKEN',
  'GITLAB_TOKEN',
  'GL_TOKEN',
  'AWS_SECRET_ACCESS_KEY',
  'NPM_TOKEN',
  'WEB_CONTROL_SECRET',
  'AI_AGENT_SECRET',
  'CST_AGENT_SECRET',
]);

function createSafeDpapiEnv(): NodeJS.ProcessEnv {
  const safeEnv: NodeJS.ProcessEnv = {};
  for (const [k, v] of Object.entries(process.env)) {
    if (!SCRUBBED_DPAPI_ENV_KEYS.has(k.toUpperCase())) {
      safeEnv[k] = v;
    }
  }
  return safeEnv;
}

function writeJsonAtomic(filePath: string, data: unknown): void {
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  const serialized = JSON.stringify(data, null, 2);
  const tmpPath = `${filePath}.${process.pid}.${crypto.randomBytes(4).toString('hex')}.tmp`;
  try {
    fs.writeFileSync(tmpPath, serialized, { encoding: 'utf-8', mode: 0o600 });
    fs.renameSync(tmpPath, filePath);
  } catch {
    try {
      if (fs.existsSync(tmpPath)) fs.unlinkSync(tmpPath);
    } catch {
      // ignore temp cleanup failure
    }
    fs.writeFileSync(filePath, serialized, { encoding: 'utf-8', mode: 0o600 });
  }
}

function readJsonSafe<T>(filePath: string, fallback: T): T {
  try {
    if (!fs.existsSync(filePath)) return fallback;
    const raw = JSON.parse(fs.readFileSync(filePath, 'utf-8'));
    return (raw ?? fallback) as T;
  } catch {
    return fallback;
  }
}

function statFileStamp(filePath: string): { exists: boolean; mtimeMs: number; size: number } {
  try {
    const st = fs.statSync(filePath);
    return { exists: true, mtimeMs: st.mtimeMs, size: st.size };
  } catch {
    return { exists: false, mtimeMs: 0, size: 0 };
  }
}

function maskApiKey(key: string): string {
  const clean = key.trim();
  if (!clean) return '';
  if (clean.length <= 8) return '••••';
  return `${clean.slice(0, 4)}••••${clean.slice(-4)}`;
}

async function dpapiTransform(
  deps: ServerBridgeDeps,
  mode: 'protect' | 'unprotect',
  value: string
): Promise<string> {
  if (!value) return '';
  if (process.platform !== 'win32') return value;
  if (mode === 'protect' && value.startsWith('dpapi_v1:')) return value;
  if (mode === 'unprotect' && !value.startsWith('dpapi_v1:')) return value;

  return new Promise<string>((resolve, reject) => {
    const fn = mode === 'protect' ? '_dpapi_protect' : '_dpapi_unprotect';
    const pyScript = `import sys; sys.path.insert(0,"agent"); from daemon_config import ${fn}; data=sys.stdin.read(); res=${fn}(data); sys.stdout.write(res or "")`;
    let settled = false;
    const finishOk = (out: string) => {
      if (!settled) {
        settled = true;
        clearTimeout(timer);
        resolve(out);
      }
    };
    const finishFail = (reason: string) => {
      if (!settled) {
        settled = true;
        clearTimeout(timer);
        if (mode === 'protect') {
          reject(new Error(`Windows DPAPI encryption failed (${reason}); refusing to persist API key in plaintext.`));
        } else {
          resolve('');
        }
      }
    };

    const child = spawn(deps.getPythonBin(), ['-c', pyScript], {
      cwd: deps.rootDir,
      stdio: ['pipe', 'pipe', 'pipe'],
      windowsHide: true,
      env: createSafeDpapiEnv(),
    });
    let stdout = '';
    const timer = setTimeout(() => {
      try {
        child.kill();
      } catch {
        // ignore kill errors
      }
      finishFail('timeout');
    }, 3500);
    child.stdout.on('data', (chunk) => {
      stdout += String(chunk);
    });
    child.stdin.on('error', () => finishFail('stdin error'));
    child.on('error', (err) => finishFail(err?.message || 'spawn error'));
    child.on('close', (code) => {
      if (code === 0 && stdout) {
        if (mode === 'protect' && !stdout.startsWith('dpapi_v1:')) {
          finishFail('invalid DPAPI output');
          return;
        }
        finishOk(stdout);
      } else {
        finishFail(`exit code ${code ?? 'unknown'}`);
      }
    });
    try {
      child.stdin.write(value, 'utf-8');
      child.stdin.end();
    } catch {
      finishFail('stdin write failed');
    }
  });
}

function isSelfHostedProvider(provider: AiProviderKind): boolean {
  return provider === 'ollama' || provider === 'lmstudio' || provider === 'llamacpp' || provider === 'host_relay';
}

export function isPrivateLanOrLoopbackUrl(rawUrl: string): { valid: boolean; normalized?: string; error?: string } {
  let parsed: URL;
  try {
    parsed = new URL(rawUrl.trim());
  } catch {
    return { valid: false, error: 'Malformed endpoint URL' };
  }
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    return { valid: false, error: 'Endpoint URL must use http:// or https://' };
  }
  if (parsed.username || parsed.password) {
    return { valid: false, error: 'Embedded URL credentials are forbidden' };
  }
  const host = parsed.hostname.toLowerCase().replace(/^\[|\]$/g, '');
  if (
    host === '169.254.169.254' ||
    host.startsWith('169.254.') ||
    host === 'metadata.google.internal' ||
    host.endsWith('.internal')
  ) {
    return { valid: false, error: 'Cloud metadata endpoints are forbidden' };
  }
  if (host === 'localhost' || host === '127.0.0.1' || host === '::1') {
    return { valid: true, normalized: parsed.toString().replace(/\/+$/, '') };
  }
  if (net.isIPv4(host)) {
    const [a, b] = host.split('.').map(Number);
    if (a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168)) {
      return { valid: true, normalized: parsed.toString().replace(/\/+$/, '') };
    }
  }
  return { valid: false, error: 'Self-hosted provider URL must be localhost or a private LAN IP (10.x / 172.16-31.x / 192.168.x)' };
}

// =====================================================================
// MAIN AI COMPANION SERVICE CLASS
// =====================================================================
interface PersistedAiStore {
  providers: Record<string, ProviderConfigRecord>;
  customModels: AiModelEntry[];
  customModelKeysEnc: Record<string, string>;
  activeModelId: string;
}

interface MtimeCacheEntry<T> {
  exists: boolean;
  mtimeMs: number;
  size: number;
  data: T;
}

const MAX_CACHE_ENTRIES = 200;

export class AiCompanionService {
  private deps: ServerBridgeDeps;
  private decryptedKeyCache = new Map<string, string>();
  private hostTokenCache = new Map<string, string>();
  private storeCache: MtimeCacheEntry<PersistedAiStore> | null = null;
  private memoryCache: MtimeCacheEntry<Record<string, HostAiMemoryRecord>> | null = null;
  private memoryWriteQueue: Promise<unknown> = Promise.resolve();
  private groupsCache: MtimeCacheEntry<HostGroup[]> | null = null;
  private routinesCache: MtimeCacheEntry<AiRoutine[]> | null = null;

  constructor(deps: ServerBridgeDeps) {
    this.deps = deps;
  }

  private setBoundedCache(map: Map<string, string>, key: string, value: string): void {
    if (map.size >= MAX_CACHE_ENTRIES && !map.has(key)) {
      const oldest = map.keys().next().value;
      if (oldest !== undefined) map.delete(oldest);
    }
    map.set(key, value);
  }

  private get providersFile(): string {
    return path.join(this.deps.appDataDir, 'ai_providers.json');
  }
  private get memoryFile(): string {
    return path.join(this.deps.appDataDir, 'host_memory.json');
  }
  private get groupsFile(): string {
    return path.join(this.deps.appDataDir, 'ai_groups.json');
  }
  private get routinesFile(): string {
    return path.join(this.deps.appDataDir, 'ai_routines.json');
  }

  // -------------------------------------------------------------------
  // 1. PROVIDERS, MODELS & ENCRYPTED API KEY MANAGEMENT
  // -------------------------------------------------------------------
  private loadStore(): PersistedAiStore {
    const stamp = statFileStamp(this.providersFile);
    if (
      this.storeCache &&
      this.storeCache.exists === stamp.exists &&
      this.storeCache.mtimeMs === stamp.mtimeMs &&
      this.storeCache.size === stamp.size
    ) {
      return structuredClone(this.storeCache.data);
    }
    const fallback: PersistedAiStore = {
      providers: {},
      customModels: [],
      customModelKeysEnc: {},
      activeModelId: 'gemini-2.5-flash',
    };
    const raw = readJsonSafe<Partial<PersistedAiStore>>(this.providersFile, fallback);
    const providersMap: Record<string, ProviderConfigRecord> = {};
    for (const def of DEFAULT_PROVIDERS) {
      const saved = raw.providers?.[def.id];
      providersMap[def.id] = {
        ...def,
        ...(saved || {}),
        id: def.id,
        category: def.category,
        requiresApiKey: def.requiresApiKey,
      };
    }
    const keysEnc: Record<string, string> = {};
    if (raw.customModelKeysEnc && typeof raw.customModelKeysEnc === 'object') {
      for (const [k, v] of Object.entries(raw.customModelKeysEnc)) {
        if (isSafeObjectKey(k) && typeof v === 'string') {
          keysEnc[k] = v;
        }
      }
    }
    const normalized: PersistedAiStore = {
      providers: providersMap,
      customModels: Array.isArray(raw.customModels) ? raw.customModels : [],
      customModelKeysEnc: keysEnc,
      activeModelId: typeof raw.activeModelId === 'string' && raw.activeModelId ? raw.activeModelId : 'gemini-2.5-flash',
    };
    this.storeCache = { ...stamp, data: structuredClone(normalized) };
    return normalized;
  }

  private saveStore(store: PersistedAiStore): void {
    writeJsonAtomic(this.providersFile, store);
    const stamp = statFileStamp(this.providersFile);
    this.storeCache = { ...stamp, data: structuredClone(store) };
  }

  private getEnvKeyForProvider(provider: AiProviderKind): string {
    switch (provider) {
      case 'gemini':
        return (process.env.GEMINI_API_KEY || '').trim();
      case 'openai':
        return (process.env.OPENAI_API_KEY || '').trim();
      case 'anthropic':
        return (process.env.ANTHROPIC_API_KEY || '').trim();
      case 'openrouter':
        return (process.env.OPENROUTER_API_KEY || '').trim();
      case 'groq':
        return (process.env.GROQ_API_KEY || '').trim();
      case 'deepseek':
        return (process.env.DEEPSEEK_API_KEY || '').trim();
      case 'huggingface':
        return (process.env.HF_TOKEN || process.env.HUGGINGFACE_API_KEY || '').trim();
      default:
        return '';
    }
  }

  async resolveProviderApiKey(provider: AiProviderKind, customModelId?: string): Promise<string> {
    const store = this.loadStore();
    if (customModelId && store.customModelKeysEnc[customModelId]) {
      const cacheKey = `model:${customModelId}`;
      if (this.decryptedKeyCache.has(cacheKey)) return this.decryptedKeyCache.get(cacheKey)!;
      const dec = await dpapiTransform(this.deps, 'unprotect', store.customModelKeysEnc[customModelId]);
      if (dec) this.setBoundedCache(this.decryptedKeyCache, cacheKey, dec);
      return dec;
    }
    const rec = store.providers[provider];
    if (rec?.apiKeyEnc) {
      const cacheKey = `prov:${provider}`;
      if (this.decryptedKeyCache.has(cacheKey)) return this.decryptedKeyCache.get(cacheKey)!;
      const dec = await dpapiTransform(this.deps, 'unprotect', rec.apiKeyEnc);
      if (dec) this.setBoundedCache(this.decryptedKeyCache, cacheKey, dec);
      return dec;
    }
    return this.getEnvKeyForProvider(provider);
  }

  private buildPublicProviders(store: PersistedAiStore): PublicProviderStatus[] {
    return DEFAULT_PROVIDERS.map((def) => {
      const rec = store.providers[def.id] || def;
      const hasUiKey = Boolean(rec.apiKeyEnc);
      const envKey = this.getEnvKeyForProvider(def.id);
      return {
        id: def.id,
        name: rec.name || def.name,
        category: def.category,
        endpointUrl: rec.endpointUrl || def.endpointUrl,
        hasApiKey: hasUiKey || Boolean(envKey),
        apiKeySource: hasUiKey ? 'ui' : envKey ? 'env' : 'none',
        apiKeyHint: rec.apiKeyHint || (envKey ? maskApiKey(envKey) : ''),
        enabled: rec.enabled !== false,
        requiresApiKey: def.requiresApiKey,
        docsHint: def.docsHint,
      };
    });
  }

  getPublicProviders(): PublicProviderStatus[] {
    return this.buildPublicProviders(this.loadStore());
  }

  async updateProviderConfig(
    providerId: AiProviderKind,
    patch: { apiKey?: string; clearApiKey?: boolean; endpointUrl?: string; enabled?: boolean }
  ): Promise<{ ok: boolean; error?: string; providers?: PublicProviderStatus[] }> {
    if (!VALID_PROVIDERS.has(providerId)) {
      return { ok: false, error: `Unknown provider: ${String(providerId)}` };
    }
    const store = this.loadStore();
    const existing = store.providers[providerId];
    if (!existing) {
      return { ok: false, error: `Unknown provider: ${providerId}` };
    }

    if (typeof patch.endpointUrl === 'string' && patch.endpointUrl.trim()) {
      const urlStr = patch.endpointUrl.trim();
      if (isSelfHostedProvider(providerId) && providerId !== 'host_relay') {
        const lanCheck = isPrivateLanOrLoopbackUrl(urlStr);
        if (!lanCheck.valid) {
          return { ok: false, error: lanCheck.error };
        }
        existing.endpointUrl = lanCheck.normalized!;
      } else if (providerId !== 'host_relay') {
        const check = await this.deps.validateExternalHttpUrl(urlStr, { requireHttps: true, allowLoopback: false });
        if (!check.valid) return { ok: false, error: check.error };
        existing.endpointUrl = check.normalized!.replace(/\/+$/, '');
      }
    }

    if (patch.clearApiKey) {
      delete existing.apiKeyEnc;
      existing.apiKeyHint = '';
      this.decryptedKeyCache.delete(`prov:${providerId}`);
    } else if (typeof patch.apiKey === 'string' && patch.apiKey.trim()) {
      const cleanKey = patch.apiKey.trim();
      try {
        existing.apiKeyEnc = await dpapiTransform(this.deps, 'protect', cleanKey);
      } catch (err: unknown) {
        return {
          ok: false,
          error: err instanceof Error ? err.message : 'Failed to encrypt API key with DPAPI',
        };
      }
      existing.apiKeyHint = maskApiKey(cleanKey);
      this.setBoundedCache(this.decryptedKeyCache, `prov:${providerId}`, cleanKey);
    }

    if (typeof patch.enabled === 'boolean') {
      existing.enabled = patch.enabled;
    }

    store.providers[providerId] = existing;
    this.saveStore(store);
    this.deps.addServerLog('INFO', `Updated AI provider configuration: ${providerId}`);
    return { ok: true, providers: this.buildPublicProviders(store) };
  }

  getAllModels(): Array<AiModelEntry & { isBuiltIn: boolean; hasApiKey: boolean }> {
    const store = this.loadStore();
    const provStatus = new Map(this.buildPublicProviders(store).map((p) => [p.id, p]));
    const builtinIds = new Set(DEFAULT_BUILTIN_MODELS.map((m) => m.id));
    const merged: Array<AiModelEntry & { isBuiltIn: boolean; hasApiKey: boolean }> = [];

    for (const m of DEFAULT_BUILTIN_MODELS) {
      const p = provStatus.get(m.provider);
      merged.push({
        ...m,
        endpointUrl: m.isSelfHosted ? p?.endpointUrl || m.endpointUrl : m.endpointUrl,
        isBuiltIn: true,
        hasApiKey: m.isSelfHosted ? true : Boolean(p?.hasApiKey),
      });
    }
    for (const cm of store.customModels) {
      if (builtinIds.has(cm.id)) continue;
      const p = provStatus.get(cm.provider);
      const hasCustomKey = Boolean(store.customModelKeysEnc[cm.id]);
      merged.push({
        ...cm,
        isBuiltIn: false,
        isCustom: true,
        hasApiKey: hasCustomKey || isSelfHostedProvider(cm.provider) || Boolean(p?.hasApiKey),
      });
    }
    return merged;
  }

  async addOrUpdateCustomModel(input: {
    id: string;
    name: string;
    provider: AiProviderKind;
    description?: string;
    contextWindow?: string;
    supportsVision?: boolean;
    endpointUrl?: string;
    apiKey?: string;
    relayHostIp?: string;
    relayHostPort?: number;
    relayBackend?: 'ollama' | 'lmstudio' | 'openai_local';
  }): Promise<{ ok: boolean; error?: string; model?: AiModelEntry; models?: ReturnType<AiCompanionService['getAllModels']> }> {
    const cleanId = String(input.id || '')
      .trim()
      .replace(/[^a-zA-Z0-9_.:/@-]/g, '-')
      .slice(0, 128);
    const cleanName = String(input.name || '').trim().slice(0, 120);
    if (!cleanId || !cleanName || !isSafeObjectKey(cleanId)) {
      return { ok: false, error: 'Model ID and Display Name are required.' };
    }
    const provider = String(input.provider || 'custom').trim().toLowerCase() as AiProviderKind;
    if (!VALID_PROVIDERS.has(provider)) {
      return { ok: false, error: `Unsupported AI provider: ${provider}` };
    }

    let validatedRelayIp: string | undefined;
    if (input.relayHostIp && input.relayHostIp.trim()) {
      const relayCheck = validateLanAgentHost(input.relayHostIp.trim());
      if (!relayCheck.ok) {
        return { ok: false, error: relayCheck.error || 'Invalid relay host IP (LAN/loopback only)' };
      }
      validatedRelayIp = relayCheck.host;
    }

    let validatedEndpoint: string | undefined;
    if (input.endpointUrl && input.endpointUrl.trim()) {
      const rawUrl = input.endpointUrl.trim();
      if (isSelfHostedProvider(provider) && provider !== 'host_relay') {
        const lanCheck = isPrivateLanOrLoopbackUrl(rawUrl);
        if (!lanCheck.valid) return { ok: false, error: lanCheck.error };
        validatedEndpoint = lanCheck.normalized;
      } else if (provider !== 'host_relay') {
        const check = await this.deps.validateExternalHttpUrl(rawUrl, { requireHttps: true, allowLoopback: false });
        if (!check.valid) return { ok: false, error: check.error };
        validatedEndpoint = check.normalized;
      }
    } else if (provider === 'custom') {
      return { ok: false, error: 'Endpoint URL is required for custom OpenAI-compatible models.' };
    }

    const store = this.loadStore();
    const safeRelayPort =
      Number.isInteger(input.relayHostPort) && (input.relayHostPort as number) >= 1 && (input.relayHostPort as number) <= 65535
        ? input.relayHostPort
        : undefined;
    const entry: AiModelEntry = {
      id: cleanId,
      name: cleanName,
      provider,
      description: String(input.description || '').trim().slice(0, 300) || `Custom ${provider} model`,
      contextWindow: String(input.contextWindow || '128k').trim().slice(0, 40),
      supportsVision: Boolean(input.supportsVision),
      isSelfHosted: isSelfHostedProvider(provider),
      isCustom: true,
      endpointUrl: validatedEndpoint,
      relayHostIp: validatedRelayIp,
      relayHostPort: safeRelayPort,
      relayBackend: input.relayBackend,
    };

    const idx = store.customModels.findIndex((m) => m.id === cleanId);
    if (idx < 0 && store.customModels.length >= 64) {
      return { ok: false, error: 'Maximum custom model registry limit (64) reached.' };
    }
    if (idx >= 0) {
      store.customModels[idx] = entry;
    } else {
      store.customModels.push(entry);
    }

    if (typeof input.apiKey === 'string' && input.apiKey.trim()) {
      const cleanKey = input.apiKey.trim();
      try {
        store.customModelKeysEnc[cleanId] = await dpapiTransform(this.deps, 'protect', cleanKey);
      } catch (err: unknown) {
        return {
          ok: false,
          error: err instanceof Error ? err.message : 'Failed to encrypt model API key with DPAPI',
        };
      }
      this.setBoundedCache(this.decryptedKeyCache, `model:${cleanId}`, cleanKey);
    }

    this.saveStore(store);
    return { ok: true, model: entry, models: this.getAllModels() };
  }

  deleteCustomModel(modelId: string): { ok: boolean; error?: string; models?: ReturnType<AiCompanionService['getAllModels']> } {
    if (DEFAULT_BUILTIN_MODELS.some((m) => m.id === modelId)) {
      return { ok: false, error: 'Built-in models cannot be removed.' };
    }
    const store = this.loadStore();
    store.customModels = store.customModels.filter((m) => m.id !== modelId);
    delete store.customModelKeysEnc[modelId];
    this.decryptedKeyCache.delete(`model:${modelId}`);
    this.saveStore(store);
    return { ok: true, models: this.getAllModels() };
  }

  async discoverLocalModels(options?: {
    ollamaUrl?: string;
    lmstudioUrl?: string;
    llamacppUrl?: string;
    relayHosts?: FleetHostRef[];
  }): Promise<{ models: AiModelEntry[]; sources: Record<string, { online: boolean; count: number; error?: string }> }> {
    const store = this.loadStore();
    const discovered: AiModelEntry[] = [];
    const sources: Record<string, { online: boolean; count: number; error?: string }> = {};

    // 1. Ollama /api/tags
    const ollamaUrl = (options?.ollamaUrl || store.providers.ollama?.endpointUrl || DEFAULT_OLLAMA_BASE).replace(/\/+$/, '');
    const ollamaCheck = isPrivateLanOrLoopbackUrl(ollamaUrl);
    if (ollamaCheck.valid) {
      try {
        const res = await fetch(`${ollamaCheck.normalized}/api/tags`, {
          redirect: 'manual',
          signal: AbortSignal.timeout(2500),
        });
        if (res.status >= 300 && res.status < 400) {
          sources.ollama = { online: false, count: 0, error: 'Redirect rejected (SSRF protection)' };
        } else if (res.ok) {
          const data: any = await res.json();
          const list = Array.isArray(data?.models) ? data.models : [];
          for (const m of list) {
            const mid = String(m?.name || m?.model || '').trim();
            if (!mid) continue;
            const visionHint = /llava|vision|gemma3|qwen2\.5vl|minicpm-v|moondream/i.test(mid);
            discovered.push({
              id: mid,
              name: `${mid} (Ollama)`,
              provider: 'ollama',
              description: `Discovered local Ollama model (${ollamaCheck.normalized})`,
              contextWindow: '128k',
              supportsVision: visionHint,
              isSelfHosted: true,
              endpointUrl: ollamaCheck.normalized,
            });
          }
          sources.ollama = { online: true, count: list.length };
        } else {
          sources.ollama = { online: false, count: 0, error: `HTTP ${res.status}` };
        }
      } catch (err: unknown) {
        sources.ollama = { online: false, count: 0, error: err instanceof Error ? err.message : 'Offline' };
      }
    }

    // 2. LM Studio & llama.cpp (/v1/models)
    for (const [provKey, fallbackUrl, label] of [
      ['lmstudio', DEFAULT_LMSTUDIO_BASE, 'LM Studio'],
      ['llamacpp', DEFAULT_LLAMACPP_BASE, 'llama.cpp'],
    ] as const) {
      const base = (
        (provKey === 'lmstudio' ? options?.lmstudioUrl : options?.llamacppUrl) ||
        store.providers[provKey]?.endpointUrl ||
        fallbackUrl
      ).replace(/\/+$/, '');
      const check = isPrivateLanOrLoopbackUrl(base);
      if (!check.valid) continue;
      const modelsUrl = check.normalized!.endsWith('/v1') ? `${check.normalized}/models` : `${check.normalized}/v1/models`;
      try {
        const res = await fetch(modelsUrl, { redirect: 'manual', signal: AbortSignal.timeout(2000) });
        if (res.status >= 300 && res.status < 400) {
          sources[provKey] = { online: false, count: 0, error: 'Redirect rejected (SSRF protection)' };
        } else if (res.ok) {
          const data: any = await res.json();
          const list = Array.isArray(data?.data) ? data.data : [];
          for (const m of list) {
            const mid = String(m?.id || '').trim();
            if (!mid) continue;
            discovered.push({
              id: `${provKey}::${mid}`,
              name: `${mid} (${label})`,
              provider: provKey,
              description: `Discovered ${label} model (${check.normalized})`,
              contextWindow: '32k',
              supportsVision: /vision|llava|vl|gemma-3/i.test(mid),
              isSelfHosted: true,
              endpointUrl: check.normalized,
            });
          }
          sources[provKey] = { online: true, count: list.length };
        } else {
          sources[provKey] = { online: false, count: 0, error: `HTTP ${res.status}` };
        }
      } catch (err: unknown) {
        sources[provKey] = { online: false, count: 0, error: err instanceof Error ? err.message : 'Offline' };
      }
    }

    // 3. Optional Host-PC AI Relay discovery over OP_LLM_STREAM
    if (Array.isArray(options?.relayHosts)) {
      const onlineHosts = options.relayHosts.filter((h) => h && h.isOnline && h.ip).slice(0, 4);
      await Promise.all(
        onlineHosts.map(async (host) => {
          const relayRes = await this.dispatchLlmRelay(host, { action: 'list_models' }, 3500);
          if (relayRes.ok && Array.isArray(relayRes.models)) {
            for (const rm of relayRes.models) {
              const mid = String(rm.id || '').trim();
              if (!mid) continue;
              discovered.push({
                id: `relay@${host.id}/${mid}`,
                name: `${mid} (via ${host.name})`,
                provider: 'host_relay',
                description: `Encrypted WebSocket AI Relay on ${host.name} (${host.ip})`,
                contextWindow: '128k',
                supportsVision: /llava|vision|gemma3|vl/i.test(mid),
                isSelfHosted: true,
                relayHostIp: host.ip,
                relayHostPort: host.port || 8765,
                relayBackend: rm.backend === 'lmstudio' ? 'lmstudio' : 'ollama',
              });
            }
            sources[`relay:${host.id}`] = { online: true, count: relayRes.models.length };
          }
        })
      );
    }

    return { models: discovered, sources };
  }

  async testModel(modelId: string): Promise<{ ok: boolean; latencyMs: number; status?: string; error?: string }> {
    const start = performance.now();
    const allModels = this.getAllModels();
    const model = allModels.find((m) => m.id === modelId);
    if (!model) {
      return { ok: false, latencyMs: 1, error: `Unknown or unsupported AI model: "${modelId}"` };
    }
    try {
      if (model.provider === 'gemini') {
        const key = await this.resolveProviderApiKey('gemini', model.isCustom ? model.id : undefined);
        if (!key) return { ok: false, latencyMs: 1, error: 'Gemini API key is not configured.' };
        const ai = new GoogleGenAI({ apiKey: key });
        await ai.models.get({ model: model.id });
        return { ok: true, latencyMs: Math.max(1, Math.round(performance.now() - start)), status: 'online' };
      }

      if (model.provider === 'anthropic') {
        const key = await this.resolveProviderApiKey('anthropic', model.isCustom ? model.id : undefined);
        if (!key) return { ok: false, latencyMs: 1, error: 'Anthropic API key is not configured.' };
        const resp = await fetch('https://api.anthropic.com/v1/models', {
          redirect: 'manual',
          headers: { 'x-api-key': key, 'anthropic-version': '2023-06-01' },
          signal: AbortSignal.timeout(5000),
        });
        const latencyMs = Math.max(1, Math.round(performance.now() - start));
        if (resp.status >= 300 && resp.status < 400) {
          return { ok: false, latencyMs, error: 'Anthropic redirect rejected (SSRF protection)' };
        }
        return resp.ok
          ? { ok: true, latencyMs, status: 'online' }
          : { ok: false, latencyMs, error: `Anthropic returned HTTP ${resp.status}` };
      }

      if (model.provider === 'ollama') {
        const store = this.loadStore();
        const base = (model.endpointUrl || store.providers.ollama?.endpointUrl || DEFAULT_OLLAMA_BASE).replace(/\/+$/, '');
        const check = isPrivateLanOrLoopbackUrl(base);
        if (!check.valid) return { ok: false, latencyMs: 1, error: check.error };
        const resp = await fetch(`${check.normalized}/api/tags`, {
          redirect: 'manual',
          signal: AbortSignal.timeout(4000),
        });
        const latencyMs = Math.max(1, Math.round(performance.now() - start));
        if (resp.status >= 300 && resp.status < 400) {
          return { ok: false, latencyMs, error: 'Ollama redirect rejected (SSRF protection)' };
        }
        return resp.ok
          ? { ok: true, latencyMs, status: 'online' }
          : { ok: false, latencyMs, error: `Ollama returned HTTP ${resp.status}` };
      }

      if (model.provider === 'host_relay') {
        if (!model.relayHostIp) {
          return { ok: false, latencyMs: 1, error: 'No Host-PC relay IP configured for this model.' };
        }
        const r = await this.dispatchLlmRelay(
          { id: 'relay', name: 'Relay Host', ip: model.relayHostIp, port: model.relayHostPort || 8765 },
          { action: 'list_models' },
          4500
        );
        const latencyMs = Math.max(1, Math.round(performance.now() - start));
        return r.ok
          ? { ok: true, latencyMs, status: `online (${(r.models || []).length} models)` }
          : { ok: false, latencyMs, error: r.error || 'Relay host unreachable' };
      }

      // OpenAI-compatible (OpenAI, OpenRouter, Groq, DeepSeek, HF, LM Studio, llama.cpp, Custom)
      const store = this.loadStore();
      const baseEndpoint = (model.endpointUrl || store.providers[model.provider]?.endpointUrl || '').replace(/\/+$/, '');
      const key = await this.resolveProviderApiKey(model.provider, model.isCustom ? model.id : undefined);
      if (!isSelfHostedProvider(model.provider) && !key && model.provider !== 'custom') {
        return { ok: false, latencyMs: 1, error: `API key for ${model.provider} is not configured.` };
      }
      const probeUrl = baseEndpoint.replace(/\/chat\/completions$/i, '/models');
      if (isSelfHostedProvider(model.provider)) {
        const lanCheck = isPrivateLanOrLoopbackUrl(probeUrl);
        if (!lanCheck.valid) return { ok: false, latencyMs: 1, error: lanCheck.error };
      } else {
        const extCheck = await this.deps.validateExternalHttpUrl(probeUrl, { requireHttps: true, allowLoopback: false });
        if (!extCheck.valid) return { ok: false, latencyMs: 1, error: extCheck.error };
      }
      const resp = await fetch(probeUrl, {
        redirect: 'manual',
        headers: key ? { Authorization: `Bearer ${key}` } : undefined,
        signal: AbortSignal.timeout(5000),
      });
      const latencyMs = Math.max(1, Math.round(performance.now() - start));
      if (resp.status >= 300 && resp.status < 400) {
        return { ok: false, latencyMs, error: 'Provider redirect rejected (SSRF protection)' };
      }
      if (resp.ok || resp.status === 405) {
        return { ok: true, latencyMs, status: 'online' };
      }
      return { ok: false, latencyMs, error: `Endpoint returned HTTP ${resp.status}` };
    } catch (err: unknown) {
      return {
        ok: false,
        latencyMs: Math.max(1, Math.round(performance.now() - start)),
        error: err instanceof Error ? err.message : 'Connection failed',
      };
    }
  }

  // -------------------------------------------------------------------
  // 2. PER-PC + GLOBAL PERSISTENT MEMORY (HYBRID HOST-SYNCED + LOCAL CACHE)
  // -------------------------------------------------------------------
  private sanitizeAppMap(raw: unknown): Record<string, AppRef> {
    const out: Record<string, AppRef> = {};
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return out;
    for (const [k, v] of Object.entries(raw as Record<string, unknown>)) {
      if (!isSafeObjectKey(k) || !v || typeof v !== 'object' || Array.isArray(v)) continue;
      out[k] = { ...(v as AppRef) };
    }
    return out;
  }

  private normalizeMemoryRecord(raw: any): HostAiMemoryRecord {
    const persistentRaw = Array.isArray(raw?.persistent)
      ? raw.persistent
      : Array.isArray(raw?.facts)
      ? raw.facts
      : [];
    const sessionRaw = Array.isArray(raw?.session) ? raw.session : [];

    return {
      defaults: this.sanitizeAppMap(raw?.defaults),
      aliases: this.sanitizeAppMap(raw?.aliases),
      persistent: persistentRaw.map((x: unknown) => String(x || '').trim()).filter(Boolean).slice(0, 200),
      session: sessionRaw.map((x: unknown) => String(x || '').trim()).filter(Boolean).slice(0, 100),
      discoveredApps: Array.isArray(raw?.discoveredApps) ? raw.discoveredApps : undefined,
      updatedAt:
        typeof raw?.updatedAt === 'number'
          ? raw.updatedAt
          : typeof raw?.updated_at === 'number'
          ? raw.updated_at * 1000
          : Date.now(),
    };
  }

  readAllMemory(): Record<string, HostAiMemoryRecord> {
    const stamp = statFileStamp(this.memoryFile);
    if (
      this.memoryCache &&
      this.memoryCache.exists === stamp.exists &&
      this.memoryCache.mtimeMs === stamp.mtimeMs &&
      this.memoryCache.size === stamp.size
    ) {
      return structuredClone(this.memoryCache.data);
    }
    const raw = readJsonSafe<Record<string, unknown>>(this.memoryFile, {});
    const out: Record<string, HostAiMemoryRecord> = {};
    for (const [k, v] of Object.entries(raw || {})) {
      if (!isSafeObjectKey(k)) continue;
      out[k] = this.normalizeMemoryRecord(v);
    }
    this.memoryCache = { ...stamp, data: structuredClone(out) };
    return out;
  }

  getHostMemory(hostId: string): HostAiMemoryRecord {
    if (!isSafeObjectKey(hostId)) {
      return { defaults: {}, aliases: {}, persistent: [], session: [], updatedAt: 0 };
    }
    const all = this.readAllMemory();
    return Object.prototype.hasOwnProperty.call(all, hostId)
      ? all[hostId]
      : { defaults: {}, aliases: {}, persistent: [], session: [], updatedAt: 0 };
  }

  private runMemoryMutex<T>(fn: () => Promise<T> | T): Promise<T> {
    const run = this.memoryWriteQueue.then(() => fn());
    this.memoryWriteQueue = run.catch(() => {});
    return run;
  }

  private mutateHostMemorySerialized(
    hostId: string,
    mutator: (current: HostAiMemoryRecord) => HostAiMemoryRecord | void
  ): Promise<HostAiMemoryRecord> {
    if (!isSafeObjectKey(hostId)) {
      return Promise.resolve({ defaults: {}, aliases: {}, persistent: [], session: [], updatedAt: 0 });
    }
    return this.runMemoryMutex(() => {
      // Force fresh read inside mutex to prevent mtime/size-collision stale cache reads
      this.memoryCache = null;
      const all = this.readAllMemory();
      const current: HostAiMemoryRecord = Object.prototype.hasOwnProperty.call(all, hostId)
        ? all[hostId]
        : { defaults: {}, aliases: {}, persistent: [], session: [], updatedAt: 0 };
      const maybeReplacement = mutator(current);
      const nextRaw = maybeReplacement ?? current;
      const clean = this.normalizeMemoryRecord({ ...nextRaw, updatedAt: nextRaw.updatedAt || Date.now() });
      clean.updatedAt = Date.now();
      all[hostId] = clean;
      writeJsonAtomic(this.memoryFile, all);
      const stamp = statFileStamp(this.memoryFile);
      this.memoryCache = { ...stamp, data: structuredClone(all) };
      return clean;
    });
  }

  saveHostMemoryLocal(hostId: string, record: HostAiMemoryRecord): HostAiMemoryRecord {
    if (!isSafeObjectKey(hostId)) {
      return { defaults: {}, aliases: {}, persistent: [], session: [], updatedAt: 0 };
    }
    this.memoryCache = null;
    const all = this.readAllMemory();
    const clean = this.normalizeMemoryRecord({ ...record, updatedAt: record.updatedAt || Date.now() });
    clean.updatedAt = Date.now();
    all[hostId] = clean;
    writeJsonAtomic(this.memoryFile, all);
    const stamp = statFileStamp(this.memoryFile);
    this.memoryCache = { ...stamp, data: structuredClone(all) };
    return clean;
  }

  async updateHostMemoryHybrid(
    hostId: string,
    patch: {
      op?: 'set_default' | 'clear_default' | 'add_fact' | 'remove_fact' | 'set_facts' | 'set_session' | 'merge';
      category?: string;
      app?: AppRef;
      fact?: string;
      facts?: string[];
      session?: string[];
      defaults?: Record<string, AppRef>;
    },
    hostRef?: FleetHostRef
  ): Promise<{ memory: HostAiMemoryRecord; syncedToHost: boolean; syncError?: string }> {
    if (!isSafeObjectKey(hostId)) {
      return {
        memory: { defaults: {}, aliases: {}, persistent: [], session: [], updatedAt: 0 },
        syncedToHost: false,
        syncError: 'Invalid hostId',
      };
    }
    const op = patch.op || 'merge';
    const saved = await this.mutateHostMemorySerialized(hostId, (current) => {
      if (op === 'set_default' && patch.category && patch.app) {
        const catKey = patch.category.trim().toLowerCase();
        if (isSafeObjectKey(catKey)) {
          current.defaults[catKey] = { ...patch.app, category: catKey };
        }
      } else if (op === 'clear_default' && patch.category) {
        const catKey = patch.category.trim().toLowerCase();
        if (isSafeObjectKey(catKey)) {
          delete current.defaults[catKey];
        }
      } else if (op === 'add_fact' && patch.fact?.trim()) {
        const text = patch.fact.trim();
        if (!current.persistent.some((f) => f.toLowerCase() === text.toLowerCase())) {
          current.persistent = [...current.persistent, text].slice(0, 200);
        }
      } else if (op === 'remove_fact' && patch.fact?.trim()) {
        const needle = patch.fact.trim().toLowerCase();
        current.persistent = current.persistent.filter((f) => !f.toLowerCase().includes(needle));
      } else if (op === 'set_facts' && Array.isArray(patch.facts)) {
        current.persistent = patch.facts.map((x) => String(x || '').trim()).filter(Boolean).slice(0, 200);
      } else if (op === 'set_session' && Array.isArray(patch.session)) {
        current.session = patch.session.map((x) => String(x || '').trim()).filter(Boolean).slice(0, 100);
      } else {
        if (patch.defaults && typeof patch.defaults === 'object') {
          current.defaults = { ...current.defaults, ...this.sanitizeAppMap(patch.defaults) };
        }
        if (Array.isArray(patch.facts)) {
          current.persistent = patch.facts.map((x) => String(x || '').trim()).filter(Boolean).slice(0, 200);
        }
        if (Array.isArray(patch.session)) {
          current.session = patch.session.map((x) => String(x || '').trim()).filter(Boolean).slice(0, 100);
        }
      }
    });
    let syncedToHost = false;
    let syncError: string | undefined;

    if (hostId !== '__global__' && hostRef?.ip) {
      const rpc = await this.dispatchAiControl(
        hostRef,
        {
          action: 'memory_update',
          op: op === 'merge' ? 'replace' : op,
          category: patch.category,
          app: patch.app,
          fact: patch.fact,
          facts: saved.persistent,
          session: saved.session,
          defaults: saved.defaults,
          memory: {
            defaults: saved.defaults,
            aliases: saved.aliases,
            facts: saved.persistent,
            session: saved.session,
          },
        },
        4500
      );
      if (rpc.ok) {
        syncedToHost = true;
      } else {
        syncError = rpc.error;
      }
    }

    return { memory: saved, syncedToHost, syncError };
  }

  async syncHostMemoryFromAgent(host: FleetHostRef, includeApps = true): Promise<{ ok: boolean; memory: HostAiMemoryRecord; apps?: AppRef[]; error?: string }> {
    const rpc = await this.dispatchAiControl(host, { action: 'memory_get', include_apps: includeApps }, 4500);
    if (!rpc.ok || !rpc.memory) {
      const local = this.getHostMemory(host.id);
      return { ok: false, memory: local, apps: local.discoveredApps, error: rpc.error };
    }
    const remote = this.normalizeMemoryRecord(rpc.memory);
    let mergedApps: AppRef[] | undefined;
    const merged = await this.mutateHostMemorySerialized(host.id, (local) => {
      // Merge inside mutex: keep non-conflicting defaults & facts from both, preferring newer timestamp on conflict
      const mergedDefaults: Record<string, AppRef> =
        remote.updatedAt >= local.updatedAt
          ? { ...local.defaults, ...remote.defaults }
          : { ...remote.defaults, ...local.defaults };
      const mergedFacts = Array.from(new Set([...local.persistent, ...remote.persistent])).slice(0, 200);
      const mergedSession = remote.session.length > 0 ? remote.session : local.session;
      mergedApps = Array.isArray(rpc.apps) ? rpc.apps : local.discoveredApps;
      return {
        defaults: mergedDefaults,
        aliases: { ...local.aliases, ...remote.aliases },
        persistent: mergedFacts,
        session: mergedSession,
        discoveredApps: mergedApps,
        updatedAt: Math.max(local.updatedAt, remote.updatedAt, Date.now()),
      };
    });

    return { ok: true, memory: merged, apps: mergedApps };
  }

  // -------------------------------------------------------------------
  // 3. GROUPS & SAVED AI ROUTINES
  // -------------------------------------------------------------------
  getGroups(): HostGroup[] {
    const stamp = statFileStamp(this.groupsFile);
    if (
      this.groupsCache &&
      this.groupsCache.exists === stamp.exists &&
      this.groupsCache.mtimeMs === stamp.mtimeMs &&
      this.groupsCache.size === stamp.size
    ) {
      return structuredClone(this.groupsCache.data);
    }
    const raw = readJsonSafe<HostGroup[]>(this.groupsFile, []);
    const list = Array.isArray(raw) ? raw : [];
    this.groupsCache = { ...stamp, data: structuredClone(list) };
    return list;
  }

  saveGroup(group: Omit<HostGroup, 'id' | 'createdAt'> & { id?: string }): HostGroup[] {
    const all = this.getGroups();
    const id = group.id?.trim() || `grp-${Date.now()}-${crypto.randomBytes(2).toString('hex')}`;
    const entry: HostGroup = {
      id,
      name: String(group.name || 'Group').trim().slice(0, 60),
      hostIds: Array.isArray(group.hostIds) ? Array.from(new Set(group.hostIds.map((h) => String(h).trim()).filter(Boolean))) : [],
      color: group.color || 'cyan',
      createdAt: Date.now(),
    };
    const idx = all.findIndex((g) => g.id === id);
    if (idx >= 0) all[idx] = entry;
    else all.push(entry);
    const bounded = all.slice(0, 32);
    writeJsonAtomic(this.groupsFile, bounded);
    const stamp = statFileStamp(this.groupsFile);
    this.groupsCache = { ...stamp, data: structuredClone(bounded) };
    return bounded;
  }

  deleteGroup(id: string): HostGroup[] {
    const next = this.getGroups().filter((g) => g.id !== id);
    writeJsonAtomic(this.groupsFile, next);
    const stamp = statFileStamp(this.groupsFile);
    this.groupsCache = { ...stamp, data: structuredClone(next) };
    return next;
  }

  private readCustomRoutines(): AiRoutine[] {
    const stamp = statFileStamp(this.routinesFile);
    if (
      this.routinesCache &&
      this.routinesCache.exists === stamp.exists &&
      this.routinesCache.mtimeMs === stamp.mtimeMs &&
      this.routinesCache.size === stamp.size
    ) {
      return structuredClone(this.routinesCache.data);
    }
    const custom = readJsonSafe<AiRoutine[]>(this.routinesFile, []);
    const customList = Array.isArray(custom) ? custom : [];
    this.routinesCache = { ...stamp, data: structuredClone(customList) };
    return customList;
  }

  getRoutines(): AiRoutine[] {
    const customList = this.readCustomRoutines();
    const builtInIds = new Set(DEFAULT_ROUTINES.map((r) => r.id));
    return [...DEFAULT_ROUTINES, ...customList.filter((r) => !builtInIds.has(r.id))];
  }

  saveRoutine(routine: Omit<AiRoutine, 'id' | 'createdAt'> & { id?: string }): AiRoutine[] {
    const custom = this.readCustomRoutines().filter((r) => !r.isBuiltIn);
    const id = routine.id?.trim() || `rtn-${Date.now()}-${crypto.randomBytes(2).toString('hex')}`;
    const entry: AiRoutine = {
      id,
      name: String(routine.name || 'Custom Routine').trim().slice(0, 80),
      description: String(routine.description || '').trim().slice(0, 240),
      prompt: String(routine.prompt || '').trim().slice(0, 2000),
      defaultScope: routine.defaultScope || 'selected',
      targetHostIds: Array.isArray(routine.targetHostIds) ? routine.targetHostIds : undefined,
      targetGroupId: routine.targetGroupId,
      icon: routine.icon || 'zap',
      isBuiltIn: false,
      createdAt: Date.now(),
    };
    const idx = custom.findIndex((r) => r.id === id);
    if (idx >= 0) custom[idx] = entry;
    else custom.push(entry);
    const bounded = custom.slice(0, 48);
    writeJsonAtomic(this.routinesFile, bounded);
    const stamp = statFileStamp(this.routinesFile);
    this.routinesCache = { ...stamp, data: structuredClone(bounded) };
    return this.getRoutines();
  }

  deleteRoutine(id: string): AiRoutine[] {
    const custom = this.readCustomRoutines().filter((r) => r.id !== id);
    writeJsonAtomic(this.routinesFile, custom);
    const stamp = statFileStamp(this.routinesFile);
    this.routinesCache = { ...stamp, data: structuredClone(custom) };
    return this.getRoutines();
  }

  // -------------------------------------------------------------------
  // 4. ENCRYPTED AEAD WEBSOCKET RPC FOR OP_AI_CONTROL (0x0F) & OP_LLM_STREAM (0x0B)
  // -------------------------------------------------------------------
  rememberHostToken(hostIp: string, token?: string): void {
    if (hostIp && token && token.trim()) {
      this.setBoundedCache(this.hostTokenCache, hostIp.trim(), token.trim());
    }
  }

  private async resolveHostSecret(host: FleetHostRef): Promise<string> {
    if (host.authToken && host.authToken.trim()) {
      this.setBoundedCache(this.hostTokenCache, host.ip.trim(), host.authToken.trim());
      return host.authToken.trim();
    }
    const cached = this.hostTokenCache.get(host.ip.trim());
    if (cached) return cached;
    return this.deps.getControlSecret();
  }

  async dispatchAiControl(
    host: FleetHostRef,
    payloadObj: Record<string, any>,
    timeoutMs = 7000
  ): Promise<Record<string, any> & { ok: boolean; error?: string }> {
    const secret = await this.resolveHostSecret(host);
    const reqId = `req-${Date.now()}-${crypto.randomBytes(3).toString('hex')}`;
    const body = Buffer.from(JSON.stringify({ ...payloadObj, req_id: reqId }), 'utf-8');

    return runEncryptedAgentRpc<Record<string, any> & { ok: boolean; error?: string }>({
      targetHost: host.ip,
      port: host.port || 8765,
      secret,
      tlsFingerprint: host.tlsFingerprint,
      timeoutMs,
      probeTimeoutMs: 600,
      closeReason: 'OP_AI_CONTROL complete',
      probeTcpPort: this.deps.probeTcpPortWithRtt,
      onInvalidHost: (error) => ({ ok: false, error }),
      onOffline: (wsHost, safePort) => ({
        ok: false,
        offline: true,
        error: `Host Agent offline (${wsHost}:${safePort})`,
      }),
      onError: (error) => ({ ok: false, error }),
      onTimeout: () => ({ ok: false, error: `Timed out awaiting OP_AI_CONTROL on ${host.name}` }),
      onVaultReady: (sendEncrypted) => {
        sendEncrypted(0x0f, body);
      },
      onDecryptedFrame: (effOp, effPayload, finish) => {
        if (effOp === 0xee) {
          finish({ ok: false, error: Buffer.from(effPayload).toString('utf-8') || 'Host error' });
          return;
        }
        if (effOp === 0x0f) {
          try {
            const parsed = JSON.parse(Buffer.from(effPayload).toString('utf-8'));
            if (parsed.req_id && parsed.req_id !== reqId) return;
            finish({ ok: Boolean(parsed.ok), ...parsed });
          } catch {
            finish({ ok: false, error: 'Malformed OP_AI_CONTROL JSON response' });
          }
        }
      },
    });
  }

  async dispatchLlmRelay(
    host: FleetHostRef,
    payloadObj: Record<string, any>,
    timeoutMs = 45000
  ): Promise<{ ok: boolean; text?: string; models?: any[]; error?: string }> {
    const secret = await this.resolveHostSecret(host);
    const reqId = `llm-${Date.now()}-${crypto.randomBytes(3).toString('hex')}`;
    const body = Buffer.from(JSON.stringify({ ...payloadObj, req_id: reqId }), 'utf-8');
    const MAX_RELAY_CHARS = 512 * 1024;
    let collected = '';

    const appendRelayText = (
      chunk: string,
      finish: (res: { ok: boolean; text?: string; models?: any[]; error?: string }) => void
    ): boolean => {
      if (!chunk) return true;
      if (collected.length + chunk.length > MAX_RELAY_CHARS) {
        finish({
          ok: false,
          error: `Host AI Relay response exceeded ${MAX_RELAY_CHARS} character safety limit`,
        });
        return false;
      }
      collected += chunk;
      return true;
    };

    return runEncryptedAgentRpc<{ ok: boolean; text?: string; models?: any[]; error?: string }>({
      targetHost: host.ip,
      port: host.port || 8765,
      secret,
      tlsFingerprint: host.tlsFingerprint,
      timeoutMs,
      probeTimeoutMs: 600,
      closeReason: 'OP_LLM_STREAM complete',
      probeTcpPort: this.deps.probeTcpPortWithRtt,
      onInvalidHost: (error) => ({ ok: false, error }),
      onOffline: () => ({ ok: false, error: `Relay host ${host.name} is offline` }),
      onError: (error) => ({ ok: false, error }),
      onTimeout: () => ({ ok: false, error: 'Host AI Relay timed out' }),
      onCloseBeforeFinish: () => (collected ? { ok: true, text: collected } : { ok: false, error: 'Relay closed' }),
      onVaultReady: (sendEncrypted) => {
        sendEncrypted(0x0b, body);
      },
      onDecryptedFrame: (effOp, effPayload, finish) => {
        if (effOp === 0xee) {
          finish({ ok: false, error: Buffer.from(effPayload).toString('utf-8') || 'Relay error' });
          return;
        }
        if (effOp === 0x0b) {
          const txt = Buffer.from(effPayload).toString('utf-8');
          if (txt.startsWith('{')) {
            try {
              const obj = JSON.parse(txt);
              if (obj.error) {
                finish({ ok: false, error: String(obj.error) });
                return;
              }
              if (Array.isArray(obj.models)) {
                finish({ ok: true, models: obj.models });
                return;
              }
              if (typeof obj.token === 'string') {
                if (!appendRelayText(obj.token, finish)) return;
              }
              if (obj.done) {
                finish({ ok: true, text: collected });
              }
              return;
            } catch {
              // raw text fallback
            }
          }
          appendRelayText(txt, finish);
        }
      },
    });
  }

  // -------------------------------------------------------------------
  // 5. UNIFIED MULTI-PROVIDER LLM COMPLETION (TEXT + VISION)
  // -------------------------------------------------------------------
  async callLlm(params: {
    modelId: string;
    systemInstruction: string;
    messages: Array<{ role: 'user' | 'assistant'; content: string; images?: Array<{ mime: string; base64: string }> }>;
    temperature?: number;
    fleetHosts?: FleetHostRef[];
  }): Promise<{ text: string; modelUsed: string; providerUsed: AiProviderKind }> {
    const store = this.loadStore();
    const allModels = this.getAllModels();
    let resolvedModel: AiModelEntry | undefined = allModels.find((m) => m.id === params.modelId);

    // Handle dynamically discovered model IDs like `lmstudio::...`, `llamacpp::...`, `relay@HOST/model`, or Ollama tags
    if (!resolvedModel) {
      if (params.modelId.startsWith('relay@')) {
        const rest = params.modelId.slice(6);
        const slashIdx = rest.indexOf('/');
        const hostId = slashIdx > 0 ? rest.slice(0, slashIdx) : '';
        const realModel = slashIdx > 0 ? rest.slice(slashIdx + 1) : rest;
        const relayHost = (params.fleetHosts || []).find((h) => h.id === hostId || h.name === hostId);
        resolvedModel = {
          id: realModel,
          name: params.modelId,
          provider: 'host_relay',
          description: 'Host-PC Relay',
          isSelfHosted: true,
          relayHostIp: relayHost?.ip,
          relayHostPort: relayHost?.port || 8765,
        };
      } else if (params.modelId.startsWith('lmstudio::') || params.modelId.startsWith('llamacpp::')) {
        const sep = params.modelId.indexOf('::');
        const prov = params.modelId.slice(0, sep);
        const realId = params.modelId.slice(sep + 2);
        resolvedModel = {
          id: realId,
          name: realId,
          provider: prov as AiProviderKind,
          description: 'Self-hosted local model',
          isSelfHosted: true,
          endpointUrl: store.providers[prov]?.endpointUrl,
        };
      } else if (params.modelId.includes(':')) {
        resolvedModel = {
          id: params.modelId,
          name: params.modelId,
          provider: 'ollama',
          description: 'Ollama model',
          isSelfHosted: true,
          endpointUrl: store.providers.ollama?.endpointUrl || DEFAULT_OLLAMA_BASE,
        };
      } else if (!params.modelId || !params.modelId.trim()) {
        resolvedModel = allModels.find((m) => m.id === store.activeModelId) || DEFAULT_BUILTIN_MODELS[0];
      } else {
        throw new Error(`Unknown or unsupported AI model ID: "${params.modelId}"`);
      }
    }
    const model: AiModelEntry = resolvedModel;

    const provider = model.provider;
    const temperature = params.temperature ?? 0.4;

    // A. Host-PC Encrypted WS Relay
    if (provider === 'host_relay') {
      const relayHost =
        (params.fleetHosts || []).find((h) => h.ip === model!.relayHostIp) ||
        (model.relayHostIp ? { id: 'relay', name: 'Relay Host', ip: model.relayHostIp, port: model.relayHostPort || 8765 } : undefined) ||
        (params.fleetHosts || []).find((h) => h.isOnline);
      if (!relayHost) {
        throw new Error('No online Host-PC available for AI Relay.');
      }
      const relayModelId = model.id.startsWith('relay@') ? model.id.split('/').slice(1).join('/') : model.id;
      const relayMsgs = [
        { role: 'system', content: params.systemInstruction },
        ...params.messages.slice(-16).map((m) => ({
          role: m.role,
          content: m.content.slice(0, 12000),
          ...(m.images?.length ? { images: m.images.map((i) => i.base64) } : {}),
        })),
      ];
      const res = await this.dispatchLlmRelay(relayHost, {
        action: 'chat',
        model: relayModelId,
        backend: model.relayBackend || 'ollama',
        messages: relayMsgs,
      });
      if (!res.ok) throw new Error(res.error || 'Host-PC AI Relay failed');
      return { text: res.text || '', modelUsed: model.id, providerUsed: 'host_relay' };
    }

    // B. Google Gemini
    if (provider === 'gemini') {
      const apiKey = await this.resolveProviderApiKey('gemini', model.isCustom ? model.id : undefined);
      if (!apiKey) {
        throw new Error('Gemini API key is not configured. Add your key in AI Settings or switch to a local Ollama / Open-Source model.');
      }
      const ai = new GoogleGenAI({ apiKey });
      const contents = params.messages.slice(-20).map((m) => {
        const parts: any[] = [{ text: m.content.slice(0, 12000) }];
        if (m.images?.length) {
          for (const img of m.images.slice(0, 3)) {
            parts.push({ inlineData: { mimeType: img.mime || 'image/jpeg', data: img.base64 } });
          }
        }
        return { role: m.role === 'assistant' ? 'model' : 'user', parts };
      });
      const response = await ai.models.generateContent({
        model: model.id,
        contents,
        config: { systemInstruction: params.systemInstruction, temperature },
      });
      return { text: response.text || '', modelUsed: model.id, providerUsed: 'gemini' };
    }

    // C. Anthropic Claude
    if (provider === 'anthropic') {
      const apiKey = await this.resolveProviderApiKey('anthropic', model.isCustom ? model.id : undefined);
      if (!apiKey) {
        throw new Error('Anthropic API key is not configured. Add your key in AI Settings.');
      }
      const endpoint = store.providers.anthropic?.endpointUrl || 'https://api.anthropic.com/v1/messages';
      const check = await this.deps.validateExternalHttpUrl(endpoint, { requireHttps: true, allowLoopback: false });
      if (!check.valid) throw new Error(check.error);

      const anthropicMsgs = params.messages.slice(-20).map((m) => {
        if (m.images?.length) {
          const blocks: any[] = m.images.slice(0, 3).map((img) => ({
            type: 'image',
            source: { type: 'base64', media_type: img.mime || 'image/jpeg', data: img.base64 },
          }));
          blocks.push({ type: 'text', text: m.content.slice(0, 12000) });
          return { role: m.role, content: blocks };
        }
        return { role: m.role, content: m.content.slice(0, 12000) };
      });

      const resp = await fetch(check.normalized!, {
        method: 'POST',
        redirect: 'manual',
        headers: {
          'Content-Type': 'application/json',
          'x-api-key': apiKey,
          'anthropic-version': '2023-06-01',
        },
        body: JSON.stringify({
          model: model.id,
          max_tokens: 2048,
          temperature,
          system: params.systemInstruction,
          messages: anthropicMsgs,
        }),
        signal: AbortSignal.timeout(45_000),
      });
      if (resp.status >= 300 && resp.status < 400) {
        throw new Error('Anthropic redirect rejected (SSRF protection).');
      }
      if (!resp.ok) {
        const errBody = await resp.text().catch(() => '');
        throw new Error(`Anthropic HTTP ${resp.status}: ${errBody.slice(0, 220)}`);
      }
      const data: any = await resp.json();
      const text = Array.isArray(data?.content)
        ? data.content.filter((b: any) => b?.type === 'text').map((b: any) => b.text).join('')
        : '';
      return { text, modelUsed: model.id, providerUsed: 'anthropic' };
    }

    // D. Self-Hosted Ollama (/api/chat)
    if (provider === 'ollama') {
      const base = (model.endpointUrl || store.providers.ollama?.endpointUrl || DEFAULT_OLLAMA_BASE).replace(/\/+$/, '');
      const check = isPrivateLanOrLoopbackUrl(base);
      if (!check.valid) throw new Error(check.error);

      const resp = await fetch(`${check.normalized}/api/chat`, {
        method: 'POST',
        redirect: 'manual',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          model: model.id,
          stream: false,
          options: { temperature },
          messages: [
            { role: 'system', content: params.systemInstruction },
            ...params.messages.slice(-16).map((m) => ({
              role: m.role,
              content: m.content.slice(0, 12000),
              ...(m.images?.length ? { images: m.images.slice(0, 3).map((i) => i.base64) } : {}),
            })),
          ],
        }),
        signal: AbortSignal.timeout(60_000),
      });
      if (resp.status >= 300 && resp.status < 400) {
        throw new Error('Ollama redirect rejected (SSRF protection).');
      }
      if (!resp.ok) {
        throw new Error(`Ollama returned HTTP ${resp.status} — ensure Ollama is running and model '${model.id}' is pulled.`);
      }
      const data: any = await resp.json();
      return { text: String(data?.message?.content || ''), modelUsed: model.id, providerUsed: 'ollama' };
    }

    // E. OpenAI-Compatible (OpenAI, OpenRouter, Groq, DeepSeek, HF, LM Studio, llama.cpp, Custom)
    const apiKey = await this.resolveProviderApiKey(provider, model.isCustom ? model.id : undefined);
    if (!isSelfHostedProvider(provider) && provider !== 'custom' && !apiKey) {
      throw new Error(`API key for ${store.providers[provider]?.name || provider} is not configured. Add it in the AI Providers drawer.`);
    }

    let endpointUrl = (model.endpointUrl || store.providers[provider]?.endpointUrl || '').trim().replace(/\/+$/, '');
    if ((provider === 'lmstudio' || provider === 'llamacpp') && !endpointUrl.endsWith('/chat/completions')) {
      endpointUrl = endpointUrl.endsWith('/v1') ? `${endpointUrl}/chat/completions` : `${endpointUrl}/v1/chat/completions`;
    }

    let normalizedUrl: string;
    if (isSelfHostedProvider(provider)) {
      const lanCheck = isPrivateLanOrLoopbackUrl(endpointUrl);
      if (!lanCheck.valid) throw new Error(lanCheck.error);
      normalizedUrl = lanCheck.normalized!;
    } else {
      const extCheck = await this.deps.validateExternalHttpUrl(endpointUrl, { requireHttps: true, allowLoopback: false });
      if (!extCheck.valid) throw new Error(extCheck.error);
      normalizedUrl = extCheck.normalized!;
    }

    const headers: Record<string, string> = { 'Content-Type': 'application/json' };
    if (apiKey) headers.Authorization = `Bearer ${apiKey}`;
    if (provider === 'openrouter') {
      headers['HTTP-Referer'] = 'https://ai-netcontroller.local';
      headers['X-Title'] = 'AI NetController Companion';
    }

    const sepIdx = model.id.indexOf('::');
    const realModelId = sepIdx >= 0 ? model.id.slice(sepIdx + 2) : model.id;
    const oaiMessages: any[] = [
      { role: 'system', content: params.systemInstruction },
      ...params.messages.slice(-20).map((m) => {
        if (m.images?.length && model!.supportsVision) {
          return {
            role: m.role,
            content: [
              { type: 'text', text: m.content.slice(0, 12000) },
              ...m.images.slice(0, 3).map((img) => ({
                type: 'image_url',
                image_url: { url: `data:${img.mime || 'image/jpeg'};base64,${img.base64}` },
              })),
            ],
          };
        }
        return { role: m.role, content: m.content.slice(0, 12000) };
      }),
    ];

    const resp = await fetch(normalizedUrl, {
      method: 'POST',
      redirect: 'manual',
      headers,
      body: JSON.stringify({
        model: realModelId,
        messages: oaiMessages,
        temperature,
      }),
      signal: AbortSignal.timeout(45_000),
    });
    if (resp.status >= 300 && resp.status < 400) {
      throw new Error('Provider redirect rejected (SSRF protection).');
    }
    if (!resp.ok) {
      const errTxt = await resp.text().catch(() => '');
      throw new Error(`${provider} returned HTTP ${resp.status}: ${errTxt.slice(0, 220)}`);
    }
    const data: any = await resp.json();
    const reply = String(data?.choices?.[0]?.message?.content || data?.reply || '');
    return { text: reply, modelUsed: model.id, providerUsed: provider };
  }

  // -------------------------------------------------------------------
  // 6. MULTI-PC TARGET RESOLUTION, TOOL EXECUTION & AGENTIC LOOP
  // -------------------------------------------------------------------
  resolveTargetHosts(params: {
    allHosts: FleetHostRef[];
    scope: TargetScopeMode;
    selectedHostIds: string[];
    groupId?: string;
    userMessage: string;
  }): {
    activeHosts: FleetHostRef[];
    onlineHosts: FleetHostRef[];
    offlineHosts: FleetHostRef[];
    mentionedExplicitly: boolean;
    explicitWakeRequested: boolean;
  } {
    const allHosts = params.allHosts || [];
    const groups = this.getGroups();
    const msg = params.userMessage || '';
    const explicitWakeRequested = /\b(wake|wol|turn\s+on|boot|power\s+on|събуди)\b/i.test(msg);

    // 1. Check inline @mentions first (`@All`, `@GroupName`, `@HostId`, `@HostName`), ignoring email addresses
    const mentionMatches = Array.from(msg.matchAll(/(?:^|[\s(])@([A-Za-z0-9._-]+)/g)).map((m) => m[1].toLowerCase());
    if (mentionMatches.length > 0) {
      if (mentionMatches.includes('all') || mentionMatches.includes('fleet') || mentionMatches.includes('everyone')) {
        return {
          activeHosts: allHosts,
          onlineHosts: allHosts.filter((h) => h.isOnline),
          offlineHosts: allHosts.filter((h) => !h.isOnline),
          mentionedExplicitly: true,
          explicitWakeRequested,
        };
      }
      const matchedSet = new Map<string, FleetHostRef>();
      for (const token of mentionMatches) {
        const grp = groups.find((g) => g.name.toLowerCase().replace(/\s+/g, '-') === token || g.name.toLowerCase() === token);
        if (grp) {
          for (const hid of grp.hostIds) {
            const h = allHosts.find((x) => x.id === hid);
            if (h) matchedSet.set(h.id, h);
          }
        }
        const host = allHosts.find(
          (h) =>
            h.id.toLowerCase() === token ||
            h.name.toLowerCase().replace(/\s+/g, '-') === token ||
            h.name.toLowerCase() === token
        );
        if (host) matchedSet.set(host.id, host);
      }
      if (matchedSet.size > 0) {
        const list = Array.from(matchedSet.values());
        return {
          activeHosts: list,
          onlineHosts: list.filter((h) => h.isOnline),
          offlineHosts: list.filter((h) => !h.isOnline),
          mentionedExplicitly: true,
          explicitWakeRequested,
        };
      }
    }

    // 2. Otherwise honor active Scope Bar selection
    let activeHosts: FleetHostRef[] = [];
    if (params.scope === 'all') {
      activeHosts = [...allHosts];
    } else if (params.scope === 'group' && params.groupId) {
      const grp = groups.find((g) => g.id === params.groupId);
      const idSet = new Set(grp?.hostIds || []);
      activeHosts = allHosts.filter((h) => idSet.has(h.id));
    } else if (params.scope === 'selected') {
      const idSet = new Set(params.selectedHostIds || []);
      activeHosts = allHosts.filter((h) => idSet.has(h.id));
    } else {
      const firstId = params.selectedHostIds?.[0];
      const found = firstId ? allHosts.find((h) => h.id === firstId) : allHosts[0];
      activeHosts = found ? [found] : [];
    }

    if (activeHosts.length === 0 && allHosts.length > 0 && params.scope === 'single') {
      activeHosts = [allHosts[0]];
    }

    return {
      activeHosts,
      onlineHosts: activeHosts.filter((h) => h.isOnline),
      offlineHosts: activeHosts.filter((h) => !h.isOnline),
      mentionedExplicitly: false,
      explicitWakeRequested,
    };
  }

  private buildSystemPrompt(params: {
    allHosts: FleetHostRef[];
    activeHosts: FleetHostRef[];
    scope: TargetScopeMode;
    autonomy: AutonomyMode;
    language?: string;
  }): string {
    const allMem = this.readAllMemory();
    const globalMem = allMem.__global__;

    const hostLines = params.allHosts.map((h) => {
      const targeted = params.activeHosts.some((a) => a.id === h.id) ? '[TARGETED]' : '[unselected]';
      const mem = allMem[h.id];
      const defSummary = mem?.defaults && Object.keys(mem.defaults).length > 0
        ? Object.entries(mem.defaults).map(([cat, app]) => `${cat}=${app.name}(${app.id})`).join(', ')
        : 'none';
      const factsSummary = mem?.persistent?.length ? mem.persistent.slice(0, 8).join('; ') : 'none';
      const appsSummary = mem?.discoveredApps?.length
        ? mem.discoveredApps.slice(0, 12).map((a) => `${a.name}[${a.id}/${a.category}]`).join(', ')
        : 'not scanned yet';
      return `- ${targeted} id="${h.id}" name="${h.name}" ip=${h.ip} os=${h.os || 'windows'} online=${Boolean(h.isOnline)} cpu=${h.cpuUsage ?? '?'}% ram=${h.ramUsage ?? '?'}% mac=${h.mac || 'none'}
    Saved Defaults: ${defSummary}
    Persistent Memory Facts: ${factsSummary}
    Known Apps: ${appsSummary}`;
    });

    const globalLines = globalMem
      ? [
          Object.keys(globalMem.defaults || {}).length
            ? `Global Defaults: ${Object.entries(globalMem.defaults).map(([k, v]) => `${k}=${v.name}`).join(', ')}`
            : '',
          globalMem.persistent.length ? `Global Rules: ${globalMem.persistent.join('; ')}` : '',
        ]
          .filter(Boolean)
          .join('\n')
      : '';

    return `You are **AI NetController Companion**, an intelligent multi-PC assistant that controls one, selected, or all PCs on the user's LAN seamlessly while honoring each PC's individual persistent memory.

Active Control Scope: ${params.scope.toUpperCase()} (${params.activeHosts.length} targeted PC(s): ${params.activeHosts.map((h) => h.id).join(', ') || 'none'})
Autonomy Mode: ${params.autonomy}
${params.language === 'bg' ? 'Respond in Bulgarian unless the user writes in English.' : 'Respond concisely in the user’s language.'}

[FLEET INVENTORY & PER-PC PERSISTENT MEMORY]
${hostLines.join('\n') || '(No PCs registered yet)'}
${globalLines ? `\n[GLOBAL FLEET MEMORY]\n${globalLines}` : ''}

[TOOL CALLING PROTOCOL]
Whenever you need to inspect or control PC(s) or save memory, emit one or more JSON tool blocks on their own lines in this exact format:
[TOOL:{"tool":"<tool_name>","args":{...}}]

Available tools:
1. "launch_app": Open an app or category (browser/editor/terminal/media/utility) safely without shell!
   Args: {"targets":["HOST_ID"|...]|"ACTIVE", "category":"browser"|"editor"|"terminal"|"media"|"utility", "app_id?":"zen", "app_name?":"Zen Browser", "url?":"https://...", "remember?":true}
   IMPORTANT: When the user asks to "open the browser" (without naming a specific one), call launch_app with {"targets":"ACTIVE","category":"browser"} (and optional url). The host automatically uses its saved default browser OR returns an interactive choice list (Zen, Chrome, Firefox, etc.) so the user can choose & remember! NEVER guess or use shell_exec to open a browser!
2. "discover_apps": Scan installed browsers, editors, terminals & apps on target PC(s).
   Args: {"targets":"ACTIVE"|["HOST_ID"], "category?":"browser"}
3. "shell_exec": Run a shell command (guarded by AST Firewall + HITL).
   Args: {"targets":"ACTIVE"|["HOST_ID"], "command":"ipconfig /all"}
4. "media_control": Control media/volume/lock.
   Args: {"targets":"ACTIVE"|["HOST_ID"], "command":"play_pause"|"volume_up"|"volume_down"|"mute"|"next"|"prev"|"lock_pc"}
5. "keyboard_type": Type text on target PC(s).
   Args: {"targets":"ACTIVE"|["HOST_ID"], "text":"...", "press_enter":true}
6. "keyboard_hotkey": Send hotkey combo on target PC(s).
   Args: {"targets":"ACTIVE"|["HOST_ID"], "keys":["ctrl","shift","esc"]}
7. "mouse_click" | "mouse_double_click" | "mouse_move" | "mouse_scroll":
   Args: {"targets":"ACTIVE"|["HOST_ID"], "x":960, "y":540, "button":"left", "dy":-300}
8. "capture_screen": Grab live desktop screenshot(s) from target PC(s) so you can inspect what is on screen.
   Args: {"targets":"ACTIVE"|["HOST_ID"]}
9. "host_health": Collect live CPU, RAM, disk, battery, top processes & anomalies from target PC(s).
   Args: {"targets":"ACTIVE"|["HOST_ID"]}
10. "clipboard_read": Read clipboard text from target PC(s).
    Args: {"targets":"ACTIVE"|["HOST_ID"]}
11. "clipboard_write": Push text to clipboard on target PC(s).
    Args: {"targets":"ACTIVE"|["HOST_ID"], "text":"..."}
12. "wol_wake": Send Wake-on-LAN magic packet to sleeping/offline PC(s).
    Args: {"targets":"ACTIVE"|["HOST_ID"], "wait_online?":true}
13. "memory_set_default": Remember an app default for a specific PC.
    Args: {"target":"HOST_ID", "category":"browser"|"editor"|"terminal"|"media", "app_id":"zen", "app_name":"Zen Browser"}
14. "memory_save": Persist a freeform fact/rule for a PC (or "GLOBAL" for all PCs).
    Args: {"target":"HOST_ID"|"GLOBAL", "fact":"..."}
15. "memory_forget": Remove a saved fact or clear a category default on a PC (or "GLOBAL").
    Args: {"target":"HOST_ID"|"GLOBAL", "query":"...", "category?":"browser"}

Rules:
- Default "targets" to "ACTIVE" unless the user explicitly names specific PCs.
- Only emit [TOOL:...] when the user wants an inspection, action, or memory update.
- After tools execute and results are fed back to you, summarize clearly for each PC (including any offline PCs or choice prompts). Do not repeat already-completed tool calls.`;
  }

  private scanBalancedJsonEnd(text: string, jsonStart: number): number {
    let depth = 0;
    let inStr = false;
    let escaped = false;
    for (let i = jsonStart; i < text.length; i++) {
      const ch = text[i];
      if (inStr) {
        if (escaped) {
          escaped = false;
        } else if (ch === '\\') {
          escaped = true;
        } else if (ch === '"') {
          inStr = false;
        }
      } else {
        if (ch === '"') inStr = true;
        else if (ch === '{') depth++;
        else if (ch === '}') {
          depth--;
          if (depth === 0) {
            return i;
          }
        }
      }
    }
    return -1;
  }

  parseToolCalls(text: string): Array<{ tool: string; args: Record<string, any> }> {
    const calls: Array<{ tool: string; args: Record<string, any> }> = [];
    // Match [TOOL:{...}] case-insensitively supporting nested braces cleanly via scanner
    const markerRe = /\[tool\s*:/gi;
    let pos = 0;
    while (pos < text.length) {
      markerRe.lastIndex = pos;
      const m = markerRe.exec(text);
      if (!m) break;
      const markerEnd = m.index + m[0].length;
      const jsonStart = text.indexOf('{', markerEnd);
      if (jsonStart < 0) break;
      if (text.slice(markerEnd, jsonStart).trim() !== '') {
        pos = markerEnd;
        continue;
      }
      const endIdx = this.scanBalancedJsonEnd(text, jsonStart);
      if (endIdx > jsonStart) {
        const rawJson = text.slice(jsonStart, endIdx + 1);
        try {
          const parsed = JSON.parse(rawJson);
          if (parsed && typeof parsed.tool === 'string') {
            calls.push({
              tool: parsed.tool.trim().toLowerCase(),
              args: parsed.args && typeof parsed.args === 'object' ? parsed.args : {},
            });
          }
        } catch {
          // ignore malformed JSON tool block
        }
        pos = endIdx + 1;
      } else {
        break;
      }
    }
    return calls.slice(0, 8);
  }

  stripToolTags(text: string): string {
    const markerRe = /\[tool\s*:/gi;
    let out = '';
    let pos = 0;
    while (pos < text.length) {
      markerRe.lastIndex = pos;
      const m = markerRe.exec(text);
      if (!m) {
        out += text.slice(pos);
        break;
      }
      const idx = m.index;
      const markerEnd = idx + m[0].length;
      const jsonStart = text.indexOf('{', markerEnd);
      if (jsonStart < 0 || text.slice(markerEnd, jsonStart).trim() !== '') {
        out += text.slice(pos, markerEnd);
        pos = markerEnd;
        continue;
      }
      const endIdx = this.scanBalancedJsonEnd(text, jsonStart);
      if (endIdx < 0) {
        out += text.slice(pos, markerEnd);
        pos = markerEnd;
        continue;
      }
      let closeEnd = endIdx + 1;
      while (closeEnd < text.length && /\s/.test(text[closeEnd])) closeEnd++;
      if (text[closeEnd] === ']') closeEnd++;
      out += text.slice(pos, idx);
      pos = closeEnd;
    }

    return out
      .replace(/\[ACTION:[^\]]+\]/gi, '')
      .replace(/\n{3,}/g, '\n\n')
      .trim();
  }

  private classifyToolRisk(
    tool: string,
    args: Record<string, any>,
    targetCount: number,
    scopeExpansion: boolean
  ): { risk: 'safe' | 'moderate' | 'high'; autoRunInSmartAuto: boolean; isReadOnly: boolean } {
    if (scopeExpansion) {
      return { risk: 'high', autoRunInSmartAuto: false, isReadOnly: false };
    }
    const readOnlyTools = new Set(['discover_apps', 'capture_screen', 'host_health', 'clipboard_read']);
    if (readOnlyTools.has(tool)) {
      return { risk: 'safe', autoRunInSmartAuto: true, isReadOnly: true };
    }
    if (tool === 'memory_save' || tool === 'memory_set_default' || tool === 'memory_forget') {
      return { risk: 'safe', autoRunInSmartAuto: true, isReadOnly: false };
    }
    if (tool === 'launch_app') {
      return { risk: 'safe', autoRunInSmartAuto: true, isReadOnly: false };
    }
    if (tool === 'media_control') {
      const cmd = String(args.command || '').toLowerCase();
      if (cmd === 'lock_pc') return { risk: 'high', autoRunInSmartAuto: false, isReadOnly: false };
      return { risk: 'safe', autoRunInSmartAuto: true, isReadOnly: false };
    }
    if (tool === 'wol_wake') {
      return { risk: 'safe', autoRunInSmartAuto: true, isReadOnly: false };
    }
    if (tool === 'clipboard_write') {
      return { risk: targetCount > 1 ? 'moderate' : 'safe', autoRunInSmartAuto: targetCount <= 1, isReadOnly: false };
    }
    if (tool === 'shell_exec') {
      const insp = this.deps.inspectCommandSecurity(String(args.command || ''));
      if (insp.blocked || insp.requiresConfirmation) {
        return { risk: 'high', autoRunInSmartAuto: false, isReadOnly: false };
      }
      return { risk: 'moderate', autoRunInSmartAuto: false, isReadOnly: false };
    }
    // mouse / keyboard macros
    return { risk: 'moderate', autoRunInSmartAuto: false, isReadOnly: false };
  }

  private formatToolLabel(tool: string, args: Record<string, any>): string {
    switch (tool) {
      case 'launch_app':
        return `Open ${args.app_name || args.app_id || args.category || 'app'}${args.url ? ` (${args.url})` : ''}`;
      case 'discover_apps':
        return `Scan installed ${args.category || 'apps'}`;
      case 'shell_exec':
        return `Shell: ${args.command || ''}`;
      case 'media_control':
        return `Media/OS: ${String(args.command || 'play_pause').toUpperCase()}`;
      case 'keyboard_type':
        return `Type: "${String(args.text || '').slice(0, 40)}"`;
      case 'keyboard_hotkey':
        return `Hotkey: [${Array.isArray(args.keys) ? args.keys.join('+').toUpperCase() : 'CTRL+C'}]`;
      case 'mouse_click':
      case 'mouse_double_click':
      case 'mouse_move':
      case 'mouse_scroll':
        return `${tool.replace(/_/g, ' ')} (${args.x ?? 0}, ${args.y ?? 0})`;
      case 'capture_screen':
        return 'Capture live screen snapshot';
      case 'host_health':
        return 'Collect live health & anomaly metrics';
      case 'clipboard_read':
        return 'Read host clipboard';
      case 'clipboard_write':
        return `Write clipboard (${String(args.text || '').length} chars)`;
      case 'wol_wake':
        return 'Send Wake-on-LAN Magic Packet';
      case 'memory_set_default':
        return `Remember default ${args.category}: ${args.app_name || args.app_id}`;
      case 'memory_save':
        return `Remember fact: "${String(args.fact || '').slice(0, 50)}"`;
      case 'memory_forget':
        return `Forget memory: "${String(args.query || args.category || '').slice(0, 40)}"`;
      default:
        return tool;
    }
  }

  async executeToolOnTargets(params: {
    tool: string;
    args: Record<string, any>;
    targets: FleetHostRef[];
    allHosts: FleetHostRef[];
    confirmed?: boolean;
  }): Promise<{
    results: PerHostExecutionResult[];
    disambiguations: DisambiguationPrompt[];
    memoryEvents: MemoryChangeEvent[];
    capturedImages: Array<{ hostId: string; hostName: string; mime: string; base64: string }>;
  }> {
    const { tool, args, targets, allHosts } = params;
    const disambiguations: DisambiguationPrompt[] = [];
    const memoryEvents: MemoryChangeEvent[] = [];
    const capturedImages: Array<{ hostId: string; hostName: string; mime: string; base64: string }> = [];

    // Memory tools
    if (tool === 'memory_save' || tool === 'memory_set_default' || tool === 'memory_forget') {
      const targetSpec = String(args.target || targets[0]?.id || '__global__').trim();
      const isGlobal = targetSpec.toUpperCase() === 'GLOBAL' || targetSpec === '__global__';
      const hostObj = isGlobal
        ? undefined
        : allHosts.find((h) => h.id.toLowerCase() === targetSpec.toLowerCase() || h.name.toLowerCase() === targetSpec.toLowerCase()) || targets[0];
      const memHostId = isGlobal ? '__global__' : hostObj?.id || targetSpec;
      const memHostName = isGlobal ? 'All PCs (Global)' : hostObj?.name || memHostId;

      if (tool === 'memory_set_default') {
        const category = String(args.category || 'browser').toLowerCase();
        const prev = this.getHostMemory(memHostId).defaults[category];
        const appRef: AppRef = {
          id: String(args.app_id || args.app_name || 'app').toLowerCase(),
          name: String(args.app_name || args.app_id || 'App'),
          category,
          executable: args.executable ? String(args.executable) : undefined,
        };
        const upd = await this.updateHostMemoryHybrid(memHostId, { op: 'set_default', category, app: appRef }, hostObj);
        memoryEvents.push({
          id: `mem-${Date.now()}-${crypto.randomBytes(2).toString('hex')}`,
          hostId: memHostId,
          hostName: memHostName,
          kind: 'set_default',
          summary: `Default ${category} on ${memHostName} → ${appRef.name}`,
          undoPayload: prev
            ? { hostId: memHostId, op: 'set_default', category, app: prev }
            : { hostId: memHostId, op: 'clear_default', category },
        });
        return {
          results: [
            {
              hostId: memHostId,
              hostName: memHostName,
              hostIp: hostObj?.ip || 'local',
              status: 'success',
              summary: `Saved default ${category}: ${appRef.name}${upd.syncedToHost ? ' (synced to PC)' : ' (cached locally)'}`,
            },
          ],
          disambiguations,
          memoryEvents,
          capturedImages,
        };
      }

      if (tool === 'memory_save') {
        const fact = String(args.fact || '').trim();
        if (!fact) {
          return {
            results: [{ hostId: memHostId, hostName: memHostName, hostIp: hostObj?.ip || 'local', status: 'error', summary: 'Empty fact' }],
            disambiguations,
            memoryEvents,
            capturedImages,
          };
        }
        const upd = await this.updateHostMemoryHybrid(memHostId, { op: 'add_fact', fact }, hostObj);
        memoryEvents.push({
          id: `mem-${Date.now()}-${crypto.randomBytes(2).toString('hex')}`,
          hostId: memHostId,
          hostName: memHostName,
          kind: 'add_fact',
          summary: `Remembered on ${memHostName}: "${fact}"`,
          undoPayload: { hostId: memHostId, op: 'remove_fact', fact },
        });
        return {
          results: [
            {
              hostId: memHostId,
              hostName: memHostName,
              hostIp: hostObj?.ip || 'local',
              status: 'success',
              summary: `Saved memory for ${memHostName}${upd.syncedToHost ? ' (synced to PC)' : ' (cached locally)'}`,
            },
          ],
          disambiguations,
          memoryEvents,
          capturedImages,
        };
      }

      // memory_forget
      const cat = args.category ? String(args.category).toLowerCase() : '';
      const query = String(args.query || '').trim();
      if (cat) {
        const prev = this.getHostMemory(memHostId).defaults[cat];
        await this.updateHostMemoryHybrid(memHostId, { op: 'clear_default', category: cat }, hostObj);
        memoryEvents.push({
          id: `mem-${Date.now()}-${crypto.randomBytes(2).toString('hex')}`,
          hostId: memHostId,
          hostName: memHostName,
          kind: 'clear_default',
          summary: `Cleared default ${cat} on ${memHostName}`,
          undoPayload: prev ? { hostId: memHostId, op: 'set_default', category: cat, app: prev } : {},
        });
      } else if (query) {
        await this.updateHostMemoryHybrid(memHostId, { op: 'remove_fact', fact: query }, hostObj);
        memoryEvents.push({
          id: `mem-${Date.now()}-${crypto.randomBytes(2).toString('hex')}`,
          hostId: memHostId,
          hostName: memHostName,
          kind: 'remove_fact',
          summary: `Removed matching memory "${query}" on ${memHostName}`,
          undoPayload: {},
        });
      }
      return {
        results: [{ hostId: memHostId, hostName: memHostName, hostIp: hostObj?.ip || 'local', status: 'success', summary: `Updated memory on ${memHostName}` }],
        disambiguations,
        memoryEvents,
        capturedImages,
      };
    }

    // Parallel multi-PC fan-out for all host tools
    const results = await Promise.all(
      targets.map(async (host): Promise<PerHostExecutionResult> => {
        const t0 = Date.now();
        const safePort = Number.isInteger(host.port) && (host.port as number) >= 1 && (host.port as number) <= 65535 ? (host.port as number) : 8765;

        // WoL Wake works specifically on offline hosts!
        if (tool === 'wol_wake') {
          if (!isValidWakeableMac(host.mac)) {
            return {
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: 'error',
              summary: `No valid unicast MAC address saved for ${host.name}`,
              durationMs: Date.now() - t0,
            };
          }
          const mac = host.mac!.trim();
          try {
            await this.deps.sendRealWolPacket(mac, '255.255.255.255', 9);
            let woke = false;
            if (args.wait_online && host.ip) {
              const hostCheck = validateLanAgentHost(host.ip);
              if (hostCheck.ok) {
                const deadline = Date.now() + 18_000;
                while (Date.now() < deadline) {
                  const probe = await this.deps.probeTcpPortWithRtt(hostCheck.host, safePort, 500);
                  if (probe.open) {
                    woke = true;
                    break;
                  }
                  await new Promise((r) => setTimeout(r, 1500));
                }
              }
            }
            return {
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: 'success',
              summary: woke
                ? `Woke ${host.name} via WoL and confirmed online!`
                : `Dispatched Wake-on-LAN Magic Packet to ${host.name} (${mac})`,
              durationMs: Date.now() - t0,
            };
          } catch (err: unknown) {
            return {
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: 'error',
              summary: err instanceof Error ? err.message : 'WoL failed',
              durationMs: Date.now() - t0,
            };
          }
        }

        // SSRF check before any TCP probe or WebSocket connection
        const hostCheck = validateLanAgentHost(host.ip);
        if (!hostCheck.ok) {
          return {
            hostId: host.id,
            hostName: host.name,
            hostIp: host.ip,
            status: 'blocked',
            summary: hostCheck.error || 'Blocked target IP (LAN/loopback only)',
            durationMs: Date.now() - t0,
          };
        }

        // Fast reachability check for sleeping/offline hosts
        const probe = await this.deps.probeTcpPortWithRtt(hostCheck.host, safePort, 550);
        if (!probe.open) {
          return {
            hostId: host.id,
            hostName: host.name,
            hostIp: host.ip,
            status: 'offline',
            summary: `${host.name} is offline/sleeping`,
            wakeable: isValidWakeableMac(host.mac),
            mac: host.mac,
            durationMs: Date.now() - t0,
          };
        }

        // OP_AI_CONTROL tools
        if (tool === 'discover_apps') {
          const rpc = await this.dispatchAiControl(host, { action: 'discover_apps', category: args.category, force_refresh: true }, 7000);
          if (!rpc.ok) {
            return { hostId: host.id, hostName: host.name, hostIp: host.ip, status: 'error', summary: rpc.error || 'App scan failed', durationMs: Date.now() - t0 };
          }
          const apps: AppRef[] = Array.isArray(rpc.apps) ? rpc.apps : [];
          await this.mutateHostMemorySerialized(host.id, (mem) => {
            mem.discoveredApps = apps;
            if (rpc.defaults && typeof rpc.defaults === 'object') {
              mem.defaults = { ...mem.defaults, ...this.sanitizeAppMap(rpc.defaults) };
            }
          });
          return {
            hostId: host.id,
            hostName: host.name,
            hostIp: host.ip,
            status: 'success',
            summary: `Detected ${apps.length} apps on ${host.name}`,
            output: apps.map((a) => `${a.name} (${a.id}, ${a.category})`).join(', '),
            durationMs: Date.now() - t0,
          };
        }

        if (tool === 'launch_app') {
          const category = args.category ? String(args.category).toLowerCase() : undefined;
          let appId = args.app_id ? String(args.app_id) : undefined;
          let appName = args.app_name ? String(args.app_name) : undefined;

          // Consult local cached per-PC default if host memory hasn't synced yet
          if (!appId && !appName && category) {
            const localMem = this.getHostMemory(host.id);
            const saved = localMem.defaults[category];
            if (saved) {
              appId = saved.id;
              appName = saved.name;
            }
          }

          const rpc = await this.dispatchAiControl(
            host,
            {
              action: 'launch_app',
              category,
              app_id: appId,
              app_name: appName,
              url: args.url,
              remember: Boolean(args.remember),
            },
            8000
          );

          if (rpc.needs_choice && Array.isArray(rpc.choices)) {
            disambiguations.push({
              id: `choice-${host.id}-${Date.now()}-${crypto.randomBytes(2).toString('hex')}`,
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              hostPort: safePort,
              category: String(rpc.category || category || 'browser'),
              url: rpc.url || args.url,
              choices: rpc.choices,
            });
            return {
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: 'needs_choice',
              summary: `Multiple ${rpc.category || category || 'apps'} installed on ${host.name} — awaiting your default choice`,
              choices: rpc.choices,
              category: rpc.category || category,
              url: rpc.url || args.url,
              durationMs: Date.now() - t0,
            };
          }

          if (rpc.blocked_by_view_only) {
            return {
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: 'blocked',
              summary: rpc.error || 'Blocked by View-Only Mode',
              durationMs: Date.now() - t0,
            };
          }

          if (!rpc.ok) {
            return {
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: 'error',
              summary: rpc.error || 'App launch failed',
              durationMs: Date.now() - t0,
            };
          }

          if (rpc.memory_saved && rpc.app && (rpc.category || category)) {
            const cat = String(rpc.category || category);
            await this.updateHostMemoryHybrid(host.id, { op: 'set_default', category: cat, app: rpc.app });
          }

          return {
            hostId: host.id,
            hostName: host.name,
            hostIp: host.ip,
            status: 'success',
            summary: rpc.summary || `Launched ${rpc.app?.name || appName || appId} on ${host.name}`,
            app: rpc.app,
            durationMs: Date.now() - t0,
          };
        }

        if (tool === 'capture_screen') {
          const rpc = await this.dispatchAiControl(
            host,
            { action: 'capture_snapshot', max_width: 1280, max_height: 720, quality: 70 },
            9000
          );
          if (!rpc.ok || !rpc.image_base64) {
            return {
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: 'error',
              summary: rpc.error || 'Screen capture failed',
              durationMs: Date.now() - t0,
            };
          }
          capturedImages.push({
            hostId: host.id,
            hostName: host.name,
            mime: rpc.mime || 'image/jpeg',
            base64: rpc.image_base64,
          });
          return {
            hostId: host.id,
            hostName: host.name,
            hostIp: host.ip,
            status: 'success',
            summary: `Captured screen snapshot from ${host.name} (${Math.round((rpc.bytes || 0) / 1024)} KB)`,
            imageBase64: rpc.image_base64,
            durationMs: Date.now() - t0,
          };
        }

        if (tool === 'host_health') {
          const rpc = await this.dispatchAiControl(host, { action: 'health_snapshot' }, 7000);
          if (!rpc.ok || !rpc.health) {
            return {
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: 'error',
              summary: rpc.error || 'Health check failed',
              durationMs: Date.now() - t0,
            };
          }
          const h = rpc.health;
          const anomalies = Array.isArray(h.anomalies) ? h.anomalies : [];
          return {
            hostId: host.id,
            hostName: host.name,
            hostIp: host.ip,
            status: 'success',
            summary: `CPU ${h.cpu_percent ?? '?'}% · RAM ${h.ram_percent ?? '?'}% (${h.ram_used_gb ?? '?'}/${h.ram_total_gb ?? '?'} GB) · Disk ${h.disk_percent ?? '?'}%${anomalies.length ? ` · ⚠ ${anomalies.join('; ')}` : ' · Healthy'}`,
            output: JSON.stringify(h),
            health: h,
            durationMs: Date.now() - t0,
          };
        }

        if (tool === 'clipboard_read') {
          const rpc = await this.dispatchAiControl(host, { action: 'clipboard_read' }, 5000);
          if (!rpc.ok) {
            return { hostId: host.id, hostName: host.name, hostIp: host.ip, status: 'error', summary: rpc.error || 'Clipboard read failed', durationMs: Date.now() - t0 };
          }
          const txt = String(rpc.text || '');
          return {
            hostId: host.id,
            hostName: host.name,
            hostIp: host.ip,
            status: 'success',
            summary: `Read ${txt.length} chars from ${host.name} clipboard`,
            output: txt.slice(0, 4000),
            durationMs: Date.now() - t0,
          };
        }

        if (tool === 'clipboard_write') {
          const rpc = await this.dispatchAiControl(host, { action: 'clipboard_write', text: String(args.text || '') }, 5000);
          if (!rpc.ok) {
            return {
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: rpc.blocked_by_view_only ? 'blocked' : 'error',
              summary: rpc.error || 'Clipboard write failed',
              durationMs: Date.now() - t0,
            };
          }
          return {
            hostId: host.id,
            hostName: host.name,
            hostIp: host.ip,
            status: 'success',
            summary: `Pushed ${rpc.chars ?? 0} chars to ${host.name} clipboard`,
            durationMs: Date.now() - t0,
          };
        }

        const hostSecret = await this.resolveHostSecret(host);

        // Shell execution (guarded by AST firewall + Host HITL)
        if (tool === 'shell_exec') {
          const rawCmd = String(args.command || '').trim();
          const inspection = this.deps.inspectCommandSecurity(rawCmd);
          if (inspection.blocked) {
            return {
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: 'blocked',
              summary: `Blocked by AST Firewall: ${inspection.reason}`,
              durationMs: Date.now() - t0,
            };
          }
          if (inspection.requiresConfirmation && !params.confirmed) {
            return {
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: 'requires_confirmation',
              summary: inspection.reason || 'Requires operator confirmation',
              durationMs: Date.now() - t0,
            };
          }
          const execRes = await this.deps.dispatchLiveAgentCommand(
            host.ip,
            safePort,
            { action: 'EXECUTE_PROMPT', command: inspection.sanitizedCmd, command_id: `ai-${Date.now()}` },
            'EXECUTION_RESULT',
            15_000,
            hostSecret
          );
          if (execRes.requiresHostApproval) {
            return {
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: 'requires_hitl',
              summary: execRes.error || 'Waiting for Host Desktop HITL approval',
              durationMs: Date.now() - t0,
            };
          }
          if (!execRes.ok) {
            return {
              hostId: host.id,
              hostName: host.name,
              hostIp: host.ip,
              status: 'error',
              summary: execRes.error || 'Command dispatch failed',
              durationMs: Date.now() - t0,
            };
          }
          return {
            hostId: host.id,
            hostName: host.name,
            hostIp: host.ip,
            status: execRes.response?.status === 'success' ? 'success' : 'error',
            summary: `Executed "${inspection.sanitizedCmd}" on ${host.name}`,
            output: String(execRes.response?.output || '').slice(0, 4000),
            durationMs: Date.now() - t0,
          };
        }

        // Input & Media opcodes (0x08 / 0x09)
        let wsInputPayload: Record<string, unknown>;
        if (tool === 'media_control') {
          wsInputPayload = { action: 'INPUT_EVENT', kind: 'media', command: String(args.command || 'play_pause').toLowerCase() };
        } else if (tool === 'keyboard_type') {
          wsInputPayload = { action: 'INPUT_EVENT', kind: 'type', text: String(args.text || ''), press_enter: args.press_enter !== false };
        } else if (tool === 'keyboard_hotkey') {
          const keys = Array.isArray(args.keys)
            ? args.keys.map((k: any) => String(k).trim()).filter(Boolean)
            : String(args.keys || 'ctrl,c').split(',').map((k) => k.trim()).filter(Boolean);
          wsInputPayload = { action: 'INPUT_EVENT', kind: 'hotkey', keys };
        } else if (tool === 'mouse_click' || tool === 'mouse_double_click') {
          wsInputPayload = {
            action: 'INPUT_EVENT',
            kind: tool === 'mouse_double_click' ? 'double_click' : 'click',
            x: Number(args.x ?? 960),
            y: Number(args.y ?? 540),
            button: args.button || 'left',
          };
        } else if (tool === 'mouse_move') {
          wsInputPayload = { action: 'INPUT_EVENT', kind: 'move_to', x: Number(args.x ?? 960), y: Number(args.y ?? 540) };
        } else if (tool === 'mouse_scroll') {
          wsInputPayload = { action: 'INPUT_EVENT', kind: 'scroll', dy: Number(args.dy ?? -300) };
        } else {
          return { hostId: host.id, hostName: host.name, hostIp: host.ip, status: 'error', summary: `Unknown tool: ${tool}`, durationMs: Date.now() - t0 };
        }

        const sendRes = await this.deps.dispatchLiveAgentCommand(host.ip, safePort, wsInputPayload, undefined, 6000, hostSecret);
        return {
          hostId: host.id,
          hostName: host.name,
          hostIp: host.ip,
          status: sendRes.ok ? 'success' : 'error',
          summary: sendRes.ok ? `Delivered ${tool} to ${host.name}` : sendRes.error || `Failed ${tool}`,
          durationMs: Date.now() - t0,
        };
      })
    );

    return { results, disambiguations, memoryEvents, capturedImages };
  }

  // -------------------------------------------------------------------
  // 7. FULL AGENTIC CHAT TURN (UP TO 5 BOUNDED STEPS)
  // -------------------------------------------------------------------
  async runAgenticChat(params: {
    messages: Array<{ role: 'user' | 'model' | 'assistant'; content: string; images?: Array<{ mime: string; base64: string }> }>;
    modelId: string;
    scope: TargetScopeMode;
    selectedHostIds: string[];
    groupId?: string;
    autonomy: AutonomyMode;
    hosts: FleetHostRef[];
    language?: string;
    attachScreenFromTargets?: boolean;
  }): Promise<{
    reply: string;
    modelUsed: string;
    providerUsed: AiProviderKind;
    stepsExecuted: number;
    targetedHosts: Array<{ id: string; name: string; isOnline: boolean }>;
    offlineTargets: Array<{ id: string; name: string; mac?: string; wakeable: boolean }>;
    planSteps: ActionPlanStep[];
    disambiguations: DisambiguationPrompt[];
    memoryEvents: MemoryChangeEvent[];
    capturedImages: Array<{ hostId: string; hostName: string; mime: string; base64: string }>;
    durationMs: number;
  }> {
    const startTime = Date.now();
    const allHosts = Array.isArray(params.hosts) ? params.hosts.filter((h) => Boolean(h && typeof h === 'object')) : [];
    for (const h of allHosts) {
      if (h.ip && h.authToken) this.rememberHostToken(h.ip, h.authToken);
    }

    const safeMessages = (Array.isArray(params.messages) ? params.messages : []).filter(
      (m): m is { role: 'user' | 'model' | 'assistant'; content: string; images?: Array<{ mime: string; base64: string }> } =>
        Boolean(m && typeof m === 'object')
    );

    const lastUserMsg = [...safeMessages].reverse().find((m) => m.role === 'user')?.content || '';
    const resolved = this.resolveTargetHosts({
      allHosts,
      scope: params.scope,
      selectedHostIds: params.selectedHostIds,
      groupId: params.groupId,
      userMessage: lastUserMsg,
    });

    // Optional proactive screen capture when user clicked "See My Screen"
    const initialCapturedImages: Array<{ hostId: string; hostName: string; mime: string; base64: string }> = [];
    if (params.attachScreenFromTargets && resolved.onlineHosts.length > 0) {
      const snapTargets = resolved.onlineHosts.slice(0, 3);
      const snapRes = await this.executeToolOnTargets({
        tool: 'capture_screen',
        args: {},
        targets: snapTargets,
        allHosts,
      });
      initialCapturedImages.push(...snapRes.capturedImages);
    }

    const workingMessages: Array<{ role: 'user' | 'assistant'; content: string; images?: Array<{ mime: string; base64: string }> }> =
      safeMessages.slice(-18).map((m, idx, arr) => {
        const isLast = idx === arr.length - 1;
        const combinedImages = [
          ...(Array.isArray(m.images) ? m.images : []),
          ...(isLast && m.role === 'user' ? initialCapturedImages.map((i) => ({ mime: i.mime, base64: i.base64 })) : []),
        ];
        return {
          role: m.role === 'user' ? 'user' : 'assistant',
          content: String(m.content || ''),
          ...(combinedImages.length > 0 ? { images: combinedImages } : {}),
        };
      });

    const systemInstruction = this.buildSystemPrompt({
      allHosts,
      activeHosts: resolved.activeHosts,
      scope: params.scope,
      autonomy: params.autonomy,
      language: params.language,
    });

    const planSteps: ActionPlanStep[] = [];
    const disambiguations: DisambiguationPrompt[] = [];
    const memoryEvents: MemoryChangeEvent[] = [];
    const capturedImages = [...initialCapturedImages];
    let finalReply = '';
    let modelUsed = params.modelId;
    let providerUsed: AiProviderKind = 'gemini';
    let stepsExecuted = 0;
    const MAX_AGENT_STEPS = 5;

    const activeIdSet = new Set(resolved.activeHosts.map((h) => h.id));

    for (let step = 0; step < MAX_AGENT_STEPS; step++) {
      stepsExecuted = step + 1;
      const llmRes = await this.callLlm({
        modelId: params.modelId,
        systemInstruction,
        messages: workingMessages,
        fleetHosts: allHosts,
      });
      modelUsed = llmRes.modelUsed;
      providerUsed = llmRes.providerUsed;
      const rawReply = llmRes.text || '';
      const toolCalls = this.parseToolCalls(rawReply);

      if (toolCalls.length === 0) {
        finalReply = this.stripToolTags(rawReply);
        break;
      }

      const stepObservations: string[] = [];
      const newVisionImages: Array<{ mime: string; base64: string }> = [];
      let queuedPendingPlan = false;
      let hitDisambiguation = false;

      for (const call of toolCalls) {
        // Resolve per-call target PCs + detect scope expansion
        let callTargets = resolved.activeHosts;
        let scopeExpansion = false;
        const rawT = call.args.targets ?? (call.args.target ? [call.args.target] : 'ACTIVE');
        if (Array.isArray(rawT) && rawT.length > 0 && rawT[0] !== 'ACTIVE') {
          const matched = rawT
            .map((tid: any) => {
              const s = String(tid || '').trim().toLowerCase();
              return allHosts.find((h) => h.id.toLowerCase() === s || h.name.toLowerCase() === s);
            })
            .filter(Boolean) as FleetHostRef[];
          if (matched.length > 0) {
            callTargets = matched;
            scopeExpansion = !resolved.mentionedExplicitly && matched.some((h) => !activeIdSet.has(h.id));
          }
        } else if (typeof rawT === 'string' && rawT.toUpperCase() === 'ALL') {
          callTargets = allHosts;
          scopeExpansion = !resolved.mentionedExplicitly && allHosts.some((h) => !activeIdSet.has(h.id));
        }

        const riskInfo = this.classifyToolRisk(call.tool, call.args, callTargets.length, scopeExpansion);
        const shouldAutoExecute =
          !scopeExpansion &&
          (riskInfo.isReadOnly ||
            params.autonomy === 'full_auto' ||
            (params.autonomy === 'smart_auto' && riskInfo.autoRunInSmartAuto));

        const stepId = `plan-${Date.now()}-${crypto.randomBytes(2).toString('hex')}`;
        const label = this.formatToolLabel(call.tool, call.args);

        if (!shouldAutoExecute) {
          queuedPendingPlan = true;
          planSteps.push({
            id: stepId,
            tool: call.tool,
            label,
            args: call.args,
            targetHostIds: callTargets.map((h) => h.id),
            targetNames: callTargets.map((h) => h.name),
            risk: riskInfo.risk,
            scopeExpansion,
            status: 'pending',
          });
          stepObservations.push(
            `[QUEUED FOR OPERATOR CONFIRMATION] ${label} on ${callTargets.map((h) => h.name).join(', ')}${scopeExpansion ? ' (expands beyond selected scope)' : ''}`
          );
          continue;
        }

        const execOut = await this.executeToolOnTargets({
          tool: call.tool,
          args: call.args,
          targets: callTargets,
          allHosts,
          confirmed: params.autonomy === 'full_auto',
        });

        disambiguations.push(...execOut.disambiguations);
        memoryEvents.push(...execOut.memoryEvents);
        capturedImages.push(...execOut.capturedImages);
        for (const img of execOut.capturedImages) {
          newVisionImages.push({ mime: img.mime, base64: img.base64 });
        }
        if (execOut.disambiguations.length > 0) hitDisambiguation = true;

        const allOk = execOut.results.every((r) => r.status === 'success');
        const anyOk = execOut.results.some((r) => r.status === 'success');
        planSteps.push({
          id: stepId,
          tool: call.tool,
          label,
          args: call.args,
          targetHostIds: callTargets.map((h) => h.id),
          targetNames: callTargets.map((h) => h.name),
          risk: riskInfo.risk,
          scopeExpansion,
          status: allOk ? 'executed' : anyOk ? 'partial' : 'failed',
          results: execOut.results,
        });

        stepObservations.push(
          `[TOOL RESULT: ${call.tool}]\n` +
            execOut.results
              .map((r) => `- ${r.hostName} (${r.hostId}): ${r.status.toUpperCase()} — ${r.summary}${r.output ? `\n  Output: ${r.output.slice(0, 1200)}` : ''}`)
              .join('\n')
        );
      }

      // If we queued actions for user approval or need browser disambiguation, finish cleanly after feeding summary
      if (queuedPendingPlan || hitDisambiguation || step === MAX_AGENT_STEPS - 1) {
        const cleaned = this.stripToolTags(rawReply);
        if (cleaned) {
          finalReply = cleaned;
        } else if (hitDisambiguation) {
          finalReply =
            params.language === 'bg'
              ? 'Открих няколко инсталирани приложения. Изберете кое да се отваря по подразбиране за съответния компютър по-долу:'
              : 'I found multiple matching apps installed. Pick which one to open and remember as default for each PC below:';
        } else if (queuedPendingPlan) {
          finalReply =
            params.language === 'bg'
              ? 'Подготвих план за изпълнение. Прегледайте избраните компютри и потвърдете по-долу:'
              : 'I prepared an execution plan below. Review the targeted PCs and click Execute to proceed:';
        } else {
          finalReply = stepObservations.join('\n\n');
        }
        break;
      }

      // Feed real tool observations (and any captured vision frames!) back to the AI for the next bounded step
      workingMessages.push({ role: 'assistant', content: rawReply });
      workingMessages.push({
        role: 'user',
        content: `[SYSTEM TOOL OBSERVATIONS — Step ${step + 1}/${MAX_AGENT_STEPS}]\n${stepObservations.join('\n\n')}\n\nNow provide your clear response to the user (or emit another [TOOL:...] only if another step is required to finish their request).`,
        ...(newVisionImages.length > 0 ? { images: newVisionImages } : {}),
      });
    }

    return {
      reply: finalReply || 'Done.',
      modelUsed,
      providerUsed,
      stepsExecuted,
      targetedHosts: resolved.activeHosts.map((h) => ({ id: h.id, name: h.name, isOnline: Boolean(h.isOnline) })),
      offlineTargets: resolved.offlineHosts.map((h) => ({
        id: h.id,
        name: h.name,
        mac: h.mac,
        wakeable: isValidWakeableMac(h.mac),
      })),
      planSteps,
      disambiguations,
      memoryEvents,
      capturedImages,
      durationMs: Date.now() - startTime,
    };
  }
}
