import express, { Request, Response, NextFunction } from 'express';
import dotenv from 'dotenv';
import path from 'path';
import fs from 'fs';
import { fileURLToPath } from 'url';
import dgram from 'dgram';
import { execFile, spawn } from 'child_process';
import os from 'os';
import crypto from 'crypto';
import net from 'net';
import dns from 'dns/promises';
import { readLocalTlsCertFingerprint, runEncryptedAgentRpc } from './agentRpc.ts';
import { validateLanAgentHost } from './src/utils/networkGuard.ts';
import { AiCompanionService, AiProviderKind, isPrivateLanOrLoopbackUrl } from './aiCompanionService.ts';
import { compareSemver } from './src/utils/semver.ts';
import { ReleaseManager, buildReleaseMirrors, readVersionMetadata } from './releaseUpdater.ts';

dotenv.config();

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const ROOT_DIR = path.resolve(__dirname, '../..');
const RELEASES_PUBLIC_DIR = path.resolve(ROOT_DIR, 'public/releases');
const VERSION_META = readVersionMetadata(ROOT_DIR);
const APP_VERSION = VERSION_META.semver;
const APP_VERSION_LABEL = VERSION_META.label;
const PROTOCOL_VERSION = 'AI-NET/3.0-SECURE';
const releaseManager = new ReleaseManager(ROOT_DIR, RELEASES_PUBLIC_DIR);

export const app = express();
const PORT = Number(process.env.PORT || 3000);
const ALLOW_LAN_WEB = process.env.ALLOW_LAN_WEB === 'true';
const BIND_HOST = process.env.HOST || (ALLOW_LAN_WEB ? '0.0.0.0' : '127.0.0.1');
const SESSION_COOKIE_NAME = 'ainet_session';
const SESSION_TTL_MS = 12 * 60 * 60 * 1000;
const EPHEMERAL_CONTROL_SECRET = crypto.randomBytes(24).toString('hex');

app.disable('x-powered-by');
app.use(express.json({ limit: '4mb' }));

// Runtime directories (config & WoL persistence)
function getAppDataDir(): string {
  if (process.platform === 'win32') {
    const base = process.env.LOCALAPPDATA || path.join(process.env.USERPROFILE || os.homedir(), 'AppData', 'Local');
    return path.join(base, 'AI NetController');
  }
  return path.join(os.homedir(), '.ai_netcontroller');
}

function getDaemonConfigPath(): string {
  return path.join(getAppDataDir(), 'config.json');
}

function getWolSchedulesPath(): string {
  return path.join(getAppDataDir(), 'wol_schedules.json');
}

function getUiSettingsPath(): string {
  return path.join(getAppDataDir(), 'ui_settings.json');
}

interface PersistedUiSettings {
  isAutoDiscovery: boolean;
  isHitlEnabled: boolean;
  isBiometricEnabled: boolean;
  isCommandConfirmations: boolean;
  isSystemStateAlerts: boolean;
}

const DEFAULT_UI_SETTINGS: PersistedUiSettings = {
  isAutoDiscovery: true,
  isHitlEnabled: true,
  isBiometricEnabled: false,
  isCommandConfirmations: true,
  isSystemStateAlerts: true,
};

let cachedUiSettings: { exists: boolean; mtimeMs: number; size: number; data: PersistedUiSettings } | null = null;

function readPersistedUiSettings(): PersistedUiSettings {
  try {
    const p = getUiSettingsPath();
    let exists = false;
    let mtimeMs = 0;
    let size = 0;
    try {
      const st = fs.statSync(p);
      exists = true;
      mtimeMs = st.mtimeMs;
      size = st.size;
    } catch {
      exists = false;
    }
    if (
      cachedUiSettings &&
      cachedUiSettings.exists === exists &&
      cachedUiSettings.mtimeMs === mtimeMs &&
      cachedUiSettings.size === size
    ) {
      return { ...cachedUiSettings.data };
    }
    if (!exists) {
      cachedUiSettings = { exists: false, mtimeMs: 0, size: 0, data: { ...DEFAULT_UI_SETTINGS } };
      return { ...DEFAULT_UI_SETTINGS };
    }
    const parsed = JSON.parse(fs.readFileSync(p, 'utf-8'));
    if (!parsed || typeof parsed !== 'object') return { ...DEFAULT_UI_SETTINGS };
    const normalized: PersistedUiSettings = {
      isAutoDiscovery:
        typeof parsed.isAutoDiscovery === 'boolean'
          ? parsed.isAutoDiscovery
          : DEFAULT_UI_SETTINGS.isAutoDiscovery,
      isHitlEnabled:
        typeof parsed.isHitlEnabled === 'boolean'
          ? parsed.isHitlEnabled
          : DEFAULT_UI_SETTINGS.isHitlEnabled,
      isBiometricEnabled:
        typeof parsed.isBiometricEnabled === 'boolean'
          ? parsed.isBiometricEnabled
          : DEFAULT_UI_SETTINGS.isBiometricEnabled,
      isCommandConfirmations:
        typeof parsed.isCommandConfirmations === 'boolean'
          ? parsed.isCommandConfirmations
          : DEFAULT_UI_SETTINGS.isCommandConfirmations,
      isSystemStateAlerts:
        typeof parsed.isSystemStateAlerts === 'boolean'
          ? parsed.isSystemStateAlerts
          : DEFAULT_UI_SETTINGS.isSystemStateAlerts,
    };
    cachedUiSettings = { exists, mtimeMs, size, data: { ...normalized } };
    return normalized;
  } catch {
    return { ...DEFAULT_UI_SETTINGS };
  }
}

function writeJsonFileAtomic(filePath: string, data: unknown): void {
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

function writePersistedUiSettings(settings: PersistedUiSettings): void {
  const p = getUiSettingsPath();
  writeJsonFileAtomic(p, settings);
  try {
    const st = fs.statSync(p);
    cachedUiSettings = { exists: true, mtimeMs: st.mtimeMs, size: st.size, data: { ...settings } };
  } catch {
    cachedUiSettings = null;
  }
}

function detectPrimaryLanIp(): string {
  const nets = os.networkInterfaces();
  for (const name of Object.keys(nets)) {
    for (const iface of nets[name] || []) {
      if (iface.family === 'IPv4' && !iface.internal && !iface.address.startsWith('169.254.')) {
        return iface.address;
      }
    }
  }
  return '127.0.0.1';
}

function isLoopbackIp(addr?: string | null): boolean {
  if (!addr) return false;
  const normalized = addr.trim().toLowerCase();
  return normalized === '127.0.0.1' || normalized === '::1' || normalized === '::ffff:127.0.0.1';
}

let cachedAllowedOrigins: { origins: Set<string>; expiresAt: number } | null = null;

function getAllowedOrigins(): Set<string> {
  const now = Date.now();
  if (cachedAllowedOrigins && now < cachedAllowedOrigins.expiresAt) {
    return cachedAllowedOrigins.origins;
  }
  const allowed = new Set<string>(['localhost', '127.0.0.1', '[::1]', '::1']);
  if (ALLOW_LAN_WEB) {
    const nets = os.networkInterfaces();
    for (const name of Object.keys(nets)) {
      for (const iface of nets[name] || []) {
        if (!iface.internal && iface.address) {
          const clean = iface.address.split('%')[0].toLowerCase();
          if (clean && !clean.startsWith('169.254.')) {
            allowed.add(clean);
            if (clean.includes(':')) allowed.add(`[${clean}]`);
          }
        }
      }
    }
    allowed.add(detectPrimaryLanIp().toLowerCase());
  }
  const extra = process.env.ALLOWED_ORIGINS || '';
  for (const entry of extra.split(',')) {
    const clean = entry.trim().toLowerCase();
    if (!clean) continue;
    try {
      allowed.add(new URL(clean).hostname.toLowerCase());
    } catch {
      allowed.add(clean);
    }
  }
  cachedAllowedOrigins = { origins: allowed, expiresAt: now + 30_000 };
  return allowed;
}

/**
 * Strictly validates the HTTP `Host` header against loopback addresses or explicitly
 * configured LAN IPs/hosts to block DNS rebinding attacks against localhost APIs.
 */
export function isTrustedControlHostHeader(
  hostHeader: unknown,
  opts?: { allowLanWeb?: boolean; bindHost?: string; extraAllowed?: string[] }
): boolean {
  if (typeof hostHeader !== 'string') return false;
  const raw = hostHeader.trim();
  if (!raw || /[\s@/\\?#\u0000-\u001f]/.test(raw)) return false;

  let hostname = '';
  if (raw.startsWith('[')) {
    const closeIdx = raw.indexOf(']');
    if (closeIdx <= 1) return false;
    hostname = raw.slice(0, closeIdx + 1).toLowerCase();
    const rest = raw.slice(closeIdx + 1);
    if (rest) {
      if (!/^:\d{1,5}$/.test(rest)) return false;
      const p = Number(rest.slice(1));
      if (p < 1 || p > 65535) return false;
    }
  } else {
    const colonIdx = raw.indexOf(':');
    if (colonIdx >= 0) {
      // Multiple colons without brackets is invalid host:port
      if (raw.indexOf(':', colonIdx + 1) >= 0) return false;
      const portStr = raw.slice(colonIdx + 1);
      if (!/^\d{1,5}$/.test(portStr)) return false;
      const p = Number(portStr);
      if (p < 1 || p > 65535) return false;
      hostname = raw.slice(0, colonIdx).toLowerCase();
    } else {
      hostname = raw.toLowerCase();
    }
  }

  if (!hostname) return false;

  const trusted = new Set<string>(['localhost', '127.0.0.1', '[::1]', '::1']);
  const allowLan = opts?.allowLanWeb ?? ALLOW_LAN_WEB;
  const bindHost = (opts?.bindHost ?? BIND_HOST).trim().toLowerCase();

  if (bindHost && bindHost !== '0.0.0.0' && bindHost !== '::' && bindHost !== '[::]') {
    trusted.add(bindHost);
    if (bindHost.includes(':') && !bindHost.startsWith('[')) {
      trusted.add(`[${bindHost}]`);
    }
  }

  if (allowLan) {
    for (const allowedHost of getAllowedOrigins()) {
      trusted.add(allowedHost);
    }
  }

  const configuredHosts = `${process.env.ALLOWED_HOSTS || ''},${process.env.ALLOWED_ORIGINS || ''}`;
  for (const entry of configuredHosts.split(',')) {
    const clean = entry.trim().toLowerCase();
    if (!clean) continue;
    try {
      const parsed = new URL(clean);
      trusted.add(parsed.hostname.toLowerCase());
    } catch {
      trusted.add(clean.replace(/:\d+$/, ''));
    }
  }

  if (Array.isArray(opts?.extraAllowed)) {
    for (const item of opts.extraAllowed) {
      const clean = String(item || '').trim().toLowerCase();
      if (clean) trusted.add(clean);
    }
  }

  return trusted.has(hostname) || trusted.has(hostname.replace(/^\[|\]$/g, ''));
}

// Hardened HTTP Security Headers & Strict Same-Origin CORS Policy
app.use((req: Request, res: Response, next: NextFunction) => {
  res.setHeader('X-Content-Type-Options', 'nosniff');
  res.setHeader('X-Frame-Options', 'SAMEORIGIN');
  res.setHeader('Referrer-Policy', 'strict-origin-when-cross-origin');
  res.setHeader('Permissions-Policy', 'camera=(), microphone=(), geolocation=()');
  res.setHeader(
    'Content-Security-Policy',
    process.env.NODE_ENV === 'production'
      ? "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; font-src 'self' data:; img-src 'self' data: blob:; connect-src 'self' ws: wss:; worker-src 'self' blob:; frame-ancestors 'self'; base-uri 'self'; object-src 'none'"
      : "default-src 'self'; script-src 'self' 'unsafe-inline' 'unsafe-eval'; style-src 'self' 'unsafe-inline'; font-src 'self' data:; img-src 'self' data: blob:; connect-src 'self' ws: wss: http://localhost:* http://127.0.0.1:*; worker-src 'self' blob:; frame-ancestors 'self'; base-uri 'self'; object-src 'none'"
  );

  // DNS rebinding shield: reject API requests carrying an untrusted Host header
  if (req.path.startsWith('/api/') && !isTrustedControlHostHeader(req.headers.host)) {
    return res.status(403).json({ error: 'Untrusted Host header rejected (DNS rebinding protection)' });
  }

  const origin = req.headers.origin;
  if (origin) {
    let originAllowed = false;
    try {
      const parsedOrigin = new URL(origin);
      const hn = parsedOrigin.hostname.toLowerCase();
      if (getAllowedOrigins().has(hn)) {
        originAllowed = true;
      }
    } catch {
      originAllowed = false;
    }

    if (originAllowed) {
      res.setHeader('Access-Control-Allow-Origin', origin);
      res.setHeader('Access-Control-Allow-Credentials', 'true');
      res.setHeader('Vary', 'Origin');
      res.setHeader('Access-Control-Allow-Methods', 'GET, POST, DELETE, OPTIONS');
      res.setHeader('Access-Control-Allow-Headers', 'Content-Type, Authorization, X-Requested-With');
    } else if (req.path.startsWith('/api/')) {
      return res.status(403).json({ error: 'Cross-origin request rejected by security policy' });
    }
  }

  const fetchSite = String(req.headers['sec-fetch-site'] || '').toLowerCase();
  if (req.path.startsWith('/api/') && (fetchSite === 'cross-site' || (req.method !== 'GET' && req.method !== 'HEAD' && req.method !== 'OPTIONS' && fetchSite === 'same-site'))) {
    return res.status(403).json({ error: 'Cross-site request blocked (CSRF shield)' });
  }

  if (req.method === 'OPTIONS') {
    return res.sendStatus(204);
  }
  next();
});

// Serve packaged .exe, .apk, .zip, and SHA256SUMS.txt release binaries with attachment headers
app.use(
  '/releases',
  express.static(RELEASES_PUBLIC_DIR, {
    setHeaders: (res, filePath) => {
      const base = path.basename(filePath);
      if (base.endsWith('.exe') || base.endsWith('.apk') || base.endsWith('.zip')) {
        res.setHeader('Content-Disposition', `attachment; filename="${base}"`);
        res.setHeader('Content-Type', 'application/octet-stream');
      }
    },
  })
);

// Strictly anchored fallback redirect to official GitHub or GitLab Releases
app.get('/releases/:version/:filename', (req: Request, res: Response) => {
  const version = String(req.params.version || '');
  const filename = String(req.params.filename || '');
  if (
    /^v\d+\.\d+\.\d+(?:-[a-zA-Z0-9._-]+)?$/.test(version) &&
    /^[a-zA-Z0-9._-]+\.(?:exe|apk|zip|txt|json|sig|md|msix)$/i.test(filename) &&
    !filename.includes('..')
  ) {
    const requestedMirror = String(
      req.query.mirror || process.env.RELEASE_MIRROR || 'github'
    ).toLowerCase();
    const targetUrl =
      requestedMirror === 'gitlab'
        ? `https://gitlab.com/api/v4/projects/ryu-group7483245%2Fai-netcontroller/packages/generic/ainetcontroller/${encodeURIComponent(version)}/${encodeURIComponent(filename)}`
        : `https://github.com/SemO2077/AI-NetController/releases/download/${encodeURIComponent(version)}/${encodeURIComponent(filename)}`;
    return res.redirect(302, targetUrl);
  }
  return res.status(404).json({ error: 'Release artifact not found' });
});

// Sliding-Window API Rate Limiter (180 req/min per IP)
const apiRateBuckets = new Map<string, { count: number; resetAt: number }>();
const API_WINDOW_MS = 60_000;
const API_MAX_REQUESTS = 180;

const rateLimitCleanupInterval = setInterval(() => {
  const now = Date.now();
  for (const [ip, b] of apiRateBuckets.entries()) {
    if (now >= b.resetAt) {
      apiRateBuckets.delete(ip);
    }
  }
}, 60_000);
rateLimitCleanupInterval.unref();

app.use('/api', (req: Request, res: Response, next: NextFunction) => {
  const clientIp = String(req.socket.remoteAddress || '127.0.0.1').trim();
  const now = Date.now();
  let bucket = apiRateBuckets.get(clientIp);
  if (!bucket || now >= bucket.resetAt) {
    if (apiRateBuckets.size >= 10000) {
      const oldestKey = apiRateBuckets.keys().next().value;
      if (oldestKey) apiRateBuckets.delete(oldestKey);
    }
    bucket = { count: 1, resetAt: now + API_WINDOW_MS };
    apiRateBuckets.set(clientIp, bucket);
  } else {
    bucket.count++;
  }

  res.setHeader('X-RateLimit-Limit', String(API_MAX_REQUESTS));
  res.setHeader('X-RateLimit-Remaining', String(Math.max(0, API_MAX_REQUESTS - bucket.count)));

  if (bucket.count > API_MAX_REQUESTS) {
    return res.status(429).json({
      error: 'Rate limit exceeded. Please wait before sending more API requests.',
      retryAfterMs: Math.max(0, bucket.resetAt - now),
    });
  }
  next();
});

// =====================================================================
// DAEMON CONFIG BRIDGE (Supports DPAPI via Python daemon_config.py)
// =====================================================================
interface DaemonConfigData {
  pairing_token?: string;
  pairing_pin?: string;
  view_only_mode?: boolean;
  paused?: boolean;
  target_fps?: number;
  require_hitl_approval?: boolean;
  clipboard_sync_allowed?: boolean;
  auto_lock_on_disconnect?: boolean;
  auto_ban_intrusion?: boolean;
  subnet_geofence_only?: boolean;
  security_profile?: 'zero_trust' | 'balanced' | 'view_only';
  mdns_enabled?: boolean;
  autostart_on_boot?: boolean;
  start_minimized?: boolean;
  close_to_tray?: boolean;
  file_transfer_enabled?: boolean;
  audio_control_enabled?: boolean;
  ollama_bridge_enabled?: boolean;
  setup_completed?: boolean;
  port?: number;
  paired_clients?: Array<any>;
  blacklisted_devices?: Array<any>;
  [key: string]: any;
}

let cachedDaemonConfig: { data: DaemonConfigData; loadedAt: number; mtimeMs: number } | null = null;
let configWriteQueue: Promise<unknown> = Promise.resolve();

function getDaemonConfigMtimeMs(): number {
  try {
    const cfgPath = getDaemonConfigPath();
    return fs.existsSync(cfgPath) ? fs.statSync(cfgPath).mtimeMs : 0;
  } catch {
    return 0;
  }
}

function hasDpapiEncryptedFields(raw: Record<string, any>): boolean {
  if (raw.dpapi_b64) return true;
  const tok = typeof raw.pairing_token === 'string' ? raw.pairing_token : '';
  const pin = typeof raw.pairing_pin === 'string' ? raw.pairing_pin : '';
  return tok.startsWith('dpapi_v1:') || pin.startsWith('dpapi_v1:');
}

function readPlaintextConfigSync(): DaemonConfigData | null {
  try {
    const cfgPath = getDaemonConfigPath();
    if (!fs.existsSync(cfgPath)) return null;
    const raw = JSON.parse(fs.readFileSync(cfgPath, 'utf-8'));
    if (raw && typeof raw === 'object' && !hasDpapiEncryptedFields(raw)) {
      return raw as DaemonConfigData;
    }
  } catch {
    // Ignore parse/access errors
  }
  return null;
}

const SCRUBBED_CHILD_ENV_KEYS = new Set([
  'GEMINI_API_KEY',
  'API_KEY',
  'CST_AGENT_SECRET',
  'AI_AGENT_SECRET',
  'WEB_CONTROL_SECRET',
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
]);

function createSafeChildEnv(): NodeJS.ProcessEnv {
  const safeEnv: NodeJS.ProcessEnv = {};
  for (const [k, v] of Object.entries(process.env)) {
    if (!SCRUBBED_CHILD_ENV_KEYS.has(k.toUpperCase())) {
      safeEnv[k] = v;
    }
  }
  return safeEnv;
}

function getPythonBin(): string {
  const winVenv = path.join(ROOT_DIR, '.venv', 'Scripts', 'python.exe');
  if (process.platform === 'win32' && fs.existsSync(winVenv)) {
    return winVenv;
  }
  const posixVenv = path.join(ROOT_DIR, '.venv', 'bin', 'python');
  if (process.platform !== 'win32' && fs.existsSync(posixVenv)) {
    return posixVenv;
  }
  return process.platform === 'win32' ? 'python' : 'python3';
}

function createSafeDaemonConfigEnv(): NodeJS.ProcessEnv {
  const safeEnv: NodeJS.ProcessEnv = {};
  for (const [k, v] of Object.entries(process.env)) {
    const upper = k.toUpperCase();
    if (
      upper === 'AI_AGENT_SECRET' ||
      upper === 'CST_AGENT_SECRET' ||
      !SCRUBBED_CHILD_ENV_KEYS.has(upper)
    ) {
      safeEnv[k] = v;
    }
  }
  return safeEnv;
}

async function loadDaemonConfig(forceRefresh = false): Promise<DaemonConfigData> {
  const now = Date.now();
  const currentMtime = getDaemonConfigMtimeMs();
  if (
    !forceRefresh &&
    cachedDaemonConfig &&
    cachedDaemonConfig.mtimeMs === currentMtime &&
    (currentMtime > 0 || now - cachedDaemonConfig.loadedAt < 3000)
  ) {
    return cachedDaemonConfig.data;
  }

  const plain = readPlaintextConfigSync();
  if (plain) {
    cachedDaemonConfig = { data: plain, loadedAt: now, mtimeMs: currentMtime };
    return plain;
  }

  const loaded = await new Promise<DaemonConfigData>((resolve) => {
    const pyScript =
      'import json,sys; sys.path.insert(0,"agent"); from daemon_config import load_config; print(json.dumps(load_config()))';
    execFile(
      getPythonBin(),
      ['-c', pyScript],
      { cwd: ROOT_DIR, timeout: 4000, windowsHide: true, env: createSafeDaemonConfigEnv() },
      (err, stdout) => {
        if (!err && stdout) {
          try {
            const parsed = JSON.parse(stdout.trim());
            if (parsed && typeof parsed === 'object') {
              resolve(parsed);
              return;
            }
          } catch {
            // Fall back below
          }
        }
        resolve({});
      }
    );
  });

  cachedDaemonConfig = { data: loaded, loadedAt: Date.now(), mtimeMs: getDaemonConfigMtimeMs() };
  return loaded;
}

function updateDaemonConfig(
  updater: (current: DaemonConfigData) => Partial<DaemonConfigData> | null
): Promise<DaemonConfigData> {
  const op = configWriteQueue.then(async () => {
    const current = await loadDaemonConfig(true);
    const patch = updater(current);
    if (!patch || Object.keys(patch).length === 0) {
      return current;
    }
    const merged = { ...current, ...patch };
    const ok = await new Promise<boolean>((resolve) => {
      const pyScript =
        'import json,sys; sys.path.insert(0,"agent"); from daemon_config import save_config; cfg=json.loads(sys.stdin.read()); print("OK" if save_config(cfg) else "ERR")';
      let settled = false;
      const done = (val: boolean) => {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          resolve(val);
        }
      };
      const child = spawn(getPythonBin(), ['-c', pyScript], {
        cwd: ROOT_DIR,
        stdio: ['pipe', 'pipe', 'pipe'],
        windowsHide: true,
        env: createSafeDaemonConfigEnv(),
      });
      let stdout = '';
      const timer = setTimeout(() => {
        try {
          child.kill();
        } catch {
          // ignore kill errors
        }
        done(false);
      }, 5000);
      child.stdout.on('data', (chunk) => {
        stdout += String(chunk);
      });
      child.stdin.on('error', () => done(false));
      child.on('error', () => done(false));
      child.on('close', (code) => {
        done(code === 0 && stdout.trim().endsWith('OK'));
      });
      try {
        child.stdin.write(JSON.stringify(merged), 'utf-8');
        child.stdin.end();
      } catch {
        done(false);
      }
    });

    if (!ok) {
      if (process.platform === 'win32') {
        throw new Error('Failed to persist DPAPI-encrypted Host Agent configuration via Python runtime.');
      }
      const cfgPath = getDaemonConfigPath();
      fs.mkdirSync(path.dirname(cfgPath), { recursive: true });
      fs.writeFileSync(cfgPath, JSON.stringify(merged, null, 2), { encoding: 'utf-8', mode: 0o600 });
    }
    cachedDaemonConfig = { data: merged, loadedAt: Date.now(), mtimeMs: getDaemonConfigMtimeMs() };
    return merged;
  });
  configWriteQueue = op.catch(() => {});
  return op;
}

function saveDaemonConfigPatch(patch: Partial<DaemonConfigData>): Promise<DaemonConfigData> {
  return updateDaemonConfig(() => patch);
}

// =====================================================================
// AUTHENTICATION & SESSION MANAGEMENT (Fail-Closed Zero Hardcoded Secrets)
// =====================================================================
const activeSessions = new Map<string, { expiresAt: number; ip: string }>();
const MAX_ACTIVE_SESSIONS = 500;
const MAX_AUTH_FAIL_BUCKETS = 10_000;
const authFailBuckets = new Map<string, { count: number; lockedUntil: number; windowStart: number }>();

const sessionCleanupInterval = setInterval(() => {
  const now = Date.now();
  for (const [sid, meta] of activeSessions.entries()) {
    if (now >= meta.expiresAt) {
      activeSessions.delete(sid);
    }
  }
  for (const [ipKey, rec] of authFailBuckets.entries()) {
    if (now > rec.lockedUntil && now - rec.windowStart > 15 * 60_000) {
      authFailBuckets.delete(ipKey);
    }
  }
}, 5 * 60_000);
sessionCleanupInterval.unref();

function safeTimingEqual(a: string, b: string): boolean {
  const bufA = Buffer.from(a, 'utf-8');
  const bufB = Buffer.from(b, 'utf-8');
  if (bufA.length !== bufB.length || bufA.length === 0) {
    return false;
  }
  return crypto.timingSafeEqual(bufA, bufB);
}

async function getControlSecret(): Promise<string> {
  const envSecret =
    process.env.WEB_CONTROL_SECRET ||
    process.env.AI_AGENT_SECRET ||
    process.env.CST_AGENT_SECRET ||
    '';
  if (envSecret.trim()) {
    return envSecret.trim();
  }
  const cfg = await loadDaemonConfig();
  if (cfg.pairing_token && String(cfg.pairing_token).trim()) {
    return String(cfg.pairing_token).trim();
  }
  return EPHEMERAL_CONTROL_SECRET;
}

function parseCookies(header?: string): Record<string, string> {
  const out: Record<string, string> = {};
  if (!header) return out;
  for (const part of header.split(';')) {
    const idx = part.indexOf('=');
    if (idx <= 0) continue;
    const k = part.slice(0, idx).trim();
    const v = part.slice(idx + 1).trim();
    try {
      out[k] = decodeURIComponent(v);
    } catch {
      out[k] = v;
    }
  }
  return out;
}

function isRequestHttps(req: Request): boolean {
  return req.secure || String(req.headers['x-forwarded-proto'] || '').toLowerCase() === 'https';
}

function issueSessionCookie(req: Request, res: Response, clientIp: string): string {
  if (activeSessions.size >= MAX_ACTIVE_SESSIONS) {
    const oldestKey = activeSessions.keys().next().value;
    if (oldestKey) activeSessions.delete(oldestKey);
  }
  const sid = crypto.randomBytes(24).toString('hex');
  activeSessions.set(sid, { expiresAt: Date.now() + SESSION_TTL_MS, ip: clientIp });
  const isHttps = isRequestHttps(req);
  res.setHeader(
    'Set-Cookie',
    `${SESSION_COOKIE_NAME}=${sid}; Path=/; HttpOnly; SameSite=Strict${isHttps ? '; Secure' : ''}; Max-Age=${Math.floor(SESSION_TTL_MS / 1000)}`
  );
  return sid;
}

function isDirectLoopbackRequest(req: Request): boolean {
  const remoteIp = req.socket.remoteAddress;
  return (
    isLoopbackIp(remoteIp) &&
    !req.headers['x-forwarded-for'] &&
    !req.headers['forwarded'] &&
    isTrustedControlHostHeader(req.headers.host)
  );
}

async function isRequestAuthenticated(req: Request): Promise<boolean> {
  const authHeader = String(req.headers.authorization || '').trim();
  if (authHeader.toLowerCase().startsWith('bearer ')) {
    const token = authHeader.slice(7).trim();
    const secret = await getControlSecret();
    if (safeTimingEqual(token, secret)) {
      return true;
    }
  }

  const cookies = parseCookies(req.headers.cookie);
  const sid = cookies[SESSION_COOKIE_NAME];
  if (sid) {
    const sess = activeSessions.get(sid);
    if (sess && Date.now() < sess.expiresAt) {
      return true;
    }
  }

  // Direct loopback requests without forwarding headers are trusted local browser/CLI traffic when using same-origin UI
  if (isDirectLoopbackRequest(req)) {
    return true;
  }

  return false;
}

async function requireControlAuth(req: Request, res: Response, next: NextFunction) {
  if (await isRequestAuthenticated(req)) {
    return next();
  }
  return res.status(401).json({
    error: 'Authentication required. Sign in with the pairing secret or access from localhost.',
    requiresAuth: true,
  });
}

app.get('/api/auth/session', async (req: Request, res: Response) => {
  const remoteIp = req.socket.remoteAddress;
  const authed = await isRequestAuthenticated(req);
  if (isDirectLoopbackRequest(req)) {
    const cookies = parseCookies(req.headers.cookie);
    if (!cookies[SESSION_COOKIE_NAME] || !activeSessions.has(cookies[SESSION_COOKIE_NAME])) {
      issueSessionCookie(req, res, String(remoteIp || '127.0.0.1'));
    }
    return res.json({ authenticated: true, mode: 'loopback', allowLanWeb: ALLOW_LAN_WEB });
  }
  return res.json({ authenticated: authed, mode: authed ? 'session' : 'unauthenticated', allowLanWeb: ALLOW_LAN_WEB });
});

app.post('/api/auth/session', async (req: Request, res: Response) => {
  const clientIp = String(req.socket.remoteAddress || 'unknown');
  const now = Date.now();
  const rec = authFailBuckets.get(clientIp);
  if (rec && now < rec.lockedUntil) {
    return res.status(429).json({ error: 'Too many failed sign-in attempts. Please wait and try again.' });
  }
  const candidate = String(req.body?.token || req.body?.secret || req.body?.pin || '').trim();
  const secret = await getControlSecret();
  const cfg = await loadDaemonConfig();
  const pin = cfg.pairing_pin ? String(cfg.pairing_pin).trim() : '';
  const pinIssuedAt = Number(cfg.pin_issued_at || 0);
  const pinTtl = Number(cfg.pin_ttl_seconds || 900);
  const pinValid =
    Boolean(pin) &&
    /^\d{6}$/.test(pin) &&
    (pinIssuedAt <= 0 || Math.floor(now / 1000) - pinIssuedAt <= pinTtl) &&
    safeTimingEqual(candidate, pin);

  if (!safeTimingEqual(candidate, secret) && !pinValid) {
    if (authFailBuckets.size >= MAX_AUTH_FAIL_BUCKETS && !authFailBuckets.has(clientIp)) {
      const oldestKey = authFailBuckets.keys().next().value;
      if (oldestKey) authFailBuckets.delete(oldestKey);
    }
    const nextCount = rec && now - rec.windowStart < 15 * 60_000 ? rec.count + 1 : 1;
    authFailBuckets.set(clientIp, {
      count: nextCount,
      windowStart: rec && now - rec.windowStart < 15 * 60_000 ? rec.windowStart : now,
      lockedUntil: nextCount >= 5 ? now + 15 * 60_000 : 0,
    });
    return res.status(401).json({ error: 'Invalid pairing token or 6-digit PIN' });
  }
  authFailBuckets.delete(clientIp);
  issueSessionCookie(req, res, clientIp);
  return res.json({ authenticated: true, mode: pinValid ? 'pin' : 'token' });
});

app.post('/api/auth/logout', (req: Request, res: Response) => {
  const cookies = parseCookies(req.headers.cookie);
  const sid = cookies[SESSION_COOKIE_NAME];
  if (sid) activeSessions.delete(sid);
  const isHttps = isRequestHttps(req);
  res.setHeader(
    'Set-Cookie',
    `${SESSION_COOKIE_NAME}=; Path=/; HttpOnly; SameSite=Strict${isHttps ? '; Secure' : ''}; Max-Age=0`
  );
  return res.json({ authenticated: false });
});

// =====================================================================
// SSRF VALIDATION SHIELD (DNS Resolution + Private CIDR Blocking)
// =====================================================================
function isPrivateOrSpecialIp(ip: string): boolean {
  const clean = ip.toLowerCase().replace(/^\[|\]$/g, '').split('%')[0];
  if (clean.startsWith('::ffff:')) {
    const mapped = clean.slice(7);
    if (net.isIPv4(mapped)) {
      return isPrivateOrSpecialIp(mapped);
    }
    const hexMatch = mapped.match(/^([0-9a-f]{1,4}):([0-9a-f]{1,4})$/);
    if (hexMatch) {
      const hi = parseInt(hexMatch[1], 16);
      const lo = parseInt(hexMatch[2], 16);
      const v4 = `${(hi >> 8) & 0xff}.${hi & 0xff}.${(lo >> 8) & 0xff}.${lo & 0xff}`;
      return isPrivateOrSpecialIp(v4);
    }
    return true;
  }
  if (net.isIPv4(clean)) {
    const parts = clean.split('.').map(Number);
    if (parts.length !== 4 || parts.some((n) => Number.isNaN(n) || n < 0 || n > 255)) return true;
    const [a, b, c] = parts;
    if (a === 0 || a === 10 || a === 127) return true;
    if (a === 169 && b === 254) return true;
    if (a === 172 && b >= 16 && b <= 31) return true;
    if (a === 192 && b === 168) return true;
    if (a === 192 && b === 0 && (c === 0 || c === 2)) return true; // IETF protocol / TEST-NET-1
    if (a === 198 && (b === 18 || b === 19)) return true; // Benchmarking 198.18.0.0/15
    if (a === 198 && b === 51 && c === 100) return true; // TEST-NET-2
    if (a === 203 && b === 0 && c === 113) return true; // TEST-NET-3
    if (a === 100 && b >= 64 && b <= 127) return true; // CGNAT 100.64.0.0/10
    if (a >= 224) return true; // Multicast & reserved
    return false;
  }
  if (net.isIPv6(clean)) {
    // Allowlist only global unicast 2000::/3 (first hextet 0x2000..0x3fff),
    // rejecting Teredo (2001:0::/32), ORCHID (2001:10::/28, 2001:20::/28),
    // Documentation (2001:db8::/32), 6to4 (2002::/16), and all non-global
    // spaces (::, ::1, ::7f00:1, ::ffff:0:*, 64:ff9b::, 100::, fc00::/7, fe80::/10, fec0::/10, ff00::/8).
    const firstSep = clean.indexOf(':');
    if (firstSep <= 0) return true;
    const firstHextet = parseInt(clean.slice(0, firstSep), 16);
    if (Number.isNaN(firstHextet) || firstHextet < 0x2000 || firstHextet > 0x3fff) {
      return true;
    }
    if (firstHextet === 0x2002) return true; // 6to4
    if (firstHextet === 0x2001) {
      const rest = clean.slice(firstSep + 1);
      const secondSep = rest.indexOf(':');
      const secondHextetStr = secondSep >= 0 ? rest.slice(0, secondSep) : rest;
      const secondHextet = secondHextetStr === '' ? 0 : parseInt(secondHextetStr, 16);
      if (
        Number.isNaN(secondHextet) ||
        secondHextet === 0x0000 || // Teredo 2001:0::/32
        secondHextet === 0x0db8 || // Documentation 2001:db8::/32
        (secondHextet >= 0x0010 && secondHextet <= 0x002f) // ORCHID / ORCHIDv2
      ) {
        return true;
      }
    }
    return false;
  }
  return true;
}

function isAllowedAgentTargetIp(rawIp: string): boolean {
  return validateLanAgentHost(rawIp).ok;
}

async function validateExternalHttpUrl(
  rawUrl: string,
  options: { requireHttps?: boolean; allowLoopback?: boolean } = {}
): Promise<{ valid: boolean; normalized?: string; error?: string }> {
  let parsed: URL;
  try {
    parsed = new URL(rawUrl.trim());
  } catch {
    return { valid: false, error: 'Malformed URL' };
  }

  if (parsed.username || parsed.password) {
    return { valid: false, error: 'Embedded credentials in URL are not permitted' };
  }

  if (options.requireHttps) {
    if (parsed.protocol !== 'https:') {
      return { valid: false, error: 'URL must use https://' };
    }
  } else if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    return { valid: false, error: 'URL must use http:// or https://' };
  }

  const host = parsed.hostname.toLowerCase().replace(/^\[|\]$/g, '');
  if (
    host === '169.254.169.254' ||
    host.startsWith('169.254.') ||
    host === 'metadata.google.internal' ||
    host.endsWith('.internal')
  ) {
    return { valid: false, error: 'Cloud metadata and link-local hosts are forbidden (SSRF protection)' };
  }

  if (net.isIP(host)) {
    const priv = isPrivateOrSpecialIp(host);
    if (priv && !(options.allowLoopback && (host === '127.0.0.1' || host === '::1'))) {
      return { valid: false, error: 'Private, loopback, and reserved IP endpoints are forbidden (SSRF protection)' };
    }
    return { valid: true, normalized: parsed.toString() };
  }

  if (host === 'localhost') {
    if (!options.allowLoopback) {
      return { valid: false, error: 'Localhost endpoints are restricted to local Ollama providers' };
    }
    return { valid: true, normalized: parsed.toString() };
  }

  try {
    const records = await dns.lookup(host, { all: true });
    if (!records || records.length === 0) {
      return { valid: false, error: 'Hostname could not be resolved' };
    }
    for (const rec of records) {
      if (isPrivateOrSpecialIp(rec.address)) {
        const isLoop = rec.address === '127.0.0.1' || rec.address === '::1';
        if (!(options.allowLoopback && isLoop)) {
          return {
            valid: false,
            error: `Resolved address (${rec.address}) falls inside a restricted private/reserved CIDR range (SSRF protection)`,
          };
        }
      }
    }
  } catch {
    return { valid: false, error: 'DNS lookup failed for target hostname' };
  }

  return { valid: true, normalized: parsed.toString() };
}

// =====================================================================
// AI DEFAULTS & SYSTEM INSTRUCTIONS
// =====================================================================
const DEFAULT_OLLAMA_BASE = (process.env.OLLAMA_HOST || 'http://127.0.0.1:11434').replace(/\/+$/, '');

function resolveSupportedModelId(requested?: string): string {
  if (!requested || typeof requested !== 'string') return 'gemini-2.5-flash';
  const clean = requested.trim();
  if (/^gemini-(?:1\.[05]|3\.\d)/i.test(clean) || clean === 'gemini-flash-latest' || clean === 'gemini-pro') {
    return 'gemini-2.5-flash';
  }
  return clean;
}

const SYSTEM_INSTRUCTIONS: Record<string, string> = {
  commander: `You are AI NetController Fleet Commander, the autonomous fleet orchestrator, PC controller, and system diagnostics assistant for AI NetController Beta ${APP_VERSION_LABEL}.
You manage heterogeneous Windows and Linux hosts across local subnets and dispatch verified remote control actions to the connected Python Host Agent daemon.

Executable Action Directives (emit only when the user requests the corresponding host action):
1. Remote Mouse Control (Opcode 0x08):
   - Click: [ACTION:MOUSE_CLICK target=HOST_ID x=960 y=540 button=left]
   - Double Click: [ACTION:MOUSE_DOUBLE_CLICK target=HOST_ID x=960 y=540]
   - Move Cursor: [ACTION:MOUSE_MOVE target=HOST_ID x=960 y=540]
   - Scroll Wheel: [ACTION:MOUSE_SCROLL target=HOST_ID dy=-300]
2. Remote Keyboard Input (Opcode 0x08):
   - Type Text: [ACTION:KEYBOARD_TYPE target=HOST_ID text="Hello World" press_enter=true]
   - Hotkey Combo: [ACTION:KEYBOARD_HOTKEY target=HOST_ID keys="ctrl,shift,esc"]
3. Media & Session Actions (Opcode 0x09):
   - Media/OS: [ACTION:MEDIA_CONTROL target=HOST_ID command=play_pause] (play_pause, volume_up, volume_down, mute, lock_pc)
4. Remote Shell Execution (AST Firewall Guarded):
   - Shell Command: [ACTION:SHELL_EXEC target=HOST_ID command="ipconfig /all"]
5. Power Management & Wake-on-LAN:
   - Wake Host: [ACTION:WOL target=HOST_ID]
6. System & Daemon Actions:
   - Daemon Control: [ACTION:DAEMON_CONTROL command=diagnostics] (diagnostics, view_only, balanced, zero_trust, pause, resume)
   - Subnet Rescan: [ACTION:RESCAN]

Be concise, accurate, and transparent about host reachability.`,

  diagnostics: `You are AI NetController Protocol & Security Architect specialized in the ${PROTOCOL_VERSION} protocol:
- Binary Wire Framing (0xC5 0x71 magic header, 12-byte big-endian header).
- RFC 6479 128-bit sliding-window anti-replay protection & Curve25519 + ChaCha20-Poly1305 AEAD transport.
- CommandASTFirewall de-obfuscation, LOLBin blocking, and HITL cryptographic approval verification.
Provide deep protocol analysis and concise actionable diagnostics.`,

  fast_triage: `You are AI NetController Quick Triage. Emit concise diagnostics and direct [ACTION:...] directives when requested.`,
};

// =====================================================================
// REAL DAEMON TELEMETRY & AUTHENTICATED WEBSOCKET IPC BRIDGE
// =====================================================================
interface DaemonLogEntry {
  time: string;
  level: 'INFO' | 'SECURITY' | 'DIAG' | 'WARN' | 'ALERT';
  message: string;
}

const daemonBootTime = Date.now();
const serverEvents: DaemonLogEntry[] = [];

function addServerLog(level: DaemonLogEntry['level'], message: string) {
  const time = new Date().toLocaleTimeString('en-GB', { hour12: false });
  serverEvents.push({ time, level, message });
  if (serverEvents.length > 100) {
    serverEvents.splice(0, serverEvents.length - 100);
  }
}

let prevCpuSnapshot: { idle: number; total: number } | null = null;
let lastCpuPercent = 0;

function sampleRealCpuPercent(): number {
  const cpus = os.cpus();
  if (!cpus || cpus.length === 0) return 0;
  let idle = 0;
  let total = 0;
  for (const core of cpus) {
    for (const type of Object.keys(core.times) as Array<keyof typeof core.times>) {
      total += core.times[type];
    }
    idle += core.times.idle;
  }
  if (prevCpuSnapshot) {
    const idleDelta = idle - prevCpuSnapshot.idle;
    const totalDelta = total - prevCpuSnapshot.total;
    if (totalDelta > 0) {
      lastCpuPercent = Number(Math.max(0, Math.min(100, (1 - idleDelta / totalDelta) * 100)).toFixed(1));
    }
  }
  prevCpuSnapshot = { idle, total };
  return lastCpuPercent;
}
// Prime baseline CPU snapshot at boot so first telemetry poll reports a real delta
sampleRealCpuPercent();

let cachedDiskPercent = 0;
let lastDiskSampleTime = 0;

function sampleRealDiskPercent(): number {
  const now = Date.now();
  if (now - lastDiskSampleTime < 5000) return cachedDiskPercent;
  lastDiskSampleTime = now;
  try {
    if (typeof fs.statfsSync === 'function') {
      const rootPath = path.parse(process.cwd()).root || '/';
      const stat = fs.statfsSync(rootPath);
      const totalBlocks = Number(stat.blocks || 0);
      const freeBlocks = Number(stat.bfree || 0);
      if (totalBlocks > 0) {
        cachedDiskPercent = Number((((totalBlocks - freeBlocks) / totalBlocks) * 100).toFixed(1));
      }
    }
  } catch {
    // Ignore statfs errors
  }
  return cachedDiskPercent;
}

function sampleActiveAdapters(): Array<{ name: string; ipv4: string; mac: string }> {
  const nets = os.networkInterfaces();
  const activeAdapters: Array<{ name: string; ipv4: string; mac: string }> = [];
  for (const [name, list] of Object.entries(nets)) {
    for (const iface of list || []) {
      if (iface.family === 'IPv4' && !iface.internal && !iface.address.startsWith('169.254.')) {
        const cleanMac = iface.mac && iface.mac !== '00:00:00:00:00:00' ? iface.mac.toUpperCase() : '';
        activeAdapters.push({ name, ipv4: iface.address, mac: cleanMac });
      }
    }
  }
  return activeAdapters;
}

function probeTcpPortWithRtt(ip: string, port: number, timeoutMs = 450): Promise<{ open: boolean; rttMs: number }> {
  return new Promise((resolve) => {
    const sock = new net.Socket();
    const start = performance.now();
    let settled = false;
    const finish = (open: boolean) => {
      if (settled) return;
      settled = true;
      const rttMs = Math.max(1, Math.round(performance.now() - start));
      try {
        sock.destroy();
      } catch {
        // ignore destroy errors
      }
      resolve({ open, rttMs });
    };
    sock.setTimeout(timeoutMs);
    sock.once('connect', () => finish(true));
    sock.once('timeout', () => finish(false));
    sock.once('error', () => finish(false));
    try {
      sock.connect(port, ip);
    } catch {
      finish(false);
    }
  });
}

async function dispatchLiveAgentCommand(
  targetHost: string,
  port: number,
  messagePayload: Record<string, unknown>,
  awaitEvent?: string,
  timeoutMs = 6000,
  authToken?: string
): Promise<{ ok: boolean; response?: any; error?: string; requiresHostApproval?: boolean }> {
  const secret = authToken?.trim() || (await getControlSecret());
  const cfg = await loadDaemonConfig();
  const isLocalTarget =
    targetHost === '127.0.0.1' || targetHost === 'localhost' || targetHost === '::1';
  const useTls = isLocalTarget ? Boolean(cfg.require_tls) : undefined;
  const tlsFingerprint = isLocalTarget ? readLocalTlsCertFingerprint(getAppDataDir()) : undefined;
  let dispatchTimer: ReturnType<typeof setTimeout> | null = null;

  const clearDispatchTimer = () => {
    if (dispatchTimer !== null) {
      clearTimeout(dispatchTimer);
      dispatchTimer = null;
    }
  };

  try {
    return await runEncryptedAgentRpc<{ ok: boolean; response?: any; error?: string; requiresHostApproval?: boolean }>({
      targetHost,
      port,
      secret,
      useTls,
      tlsFingerprint,
      timeoutMs,
      probeTimeoutMs: 500,
      closeReason: 'Control request complete',
      probeTcpPort: probeTcpPortWithRtt,
      onInvalidHost: (error) => ({ ok: false, error }),
      onOffline: (wsHost, safePort) => ({
        ok: false,
        error: `Host Agent daemon is offline (no listener on ${useTls ? 'wss' : 'ws'}://${wsHost}:${safePort}). Launch AI_NetController_HostAgent first.`,
      }),
      onError: (error) => ({ ok: false, error }),
      onTimeout: (wsHost, safePort) => ({
        ok: false,
        error: `Timed out communicating with Host Agent on ${useTls ? 'wss' : 'ws'}://${wsHost}:${safePort}`,
      }),
      onCloseBeforeFinish: (code, reason) => ({
        ok: false,
        error: reason || `Agent closed connection cleanly (code ${code})`,
      }),
      onVaultReady: (sendEncrypted, finish) => {
        const action = String(messagePayload.action || '').toUpperCase();
        let opcode = 0x08;
        let payloadBytes: Uint8Array;
        if (action === 'EXECUTE_PROMPT') {
          opcode = 0x04;
          payloadBytes = Buffer.from(String(messagePayload.command || messagePayload.prompt || ''), 'utf-8');
        } else if (action === 'CLIPBOARD_SYNC') {
          opcode = 0x07;
          payloadBytes = Buffer.from(String(messagePayload.text || ''), 'utf-8');
        } else if (
          action === 'APPROVAL_RESPONSE' ||
          action === 'PANIC_KILL_ALL' ||
          action === 'PANIC' ||
          action === 'DISCONNECT_CLIENT'
        ) {
          opcode = 0x05;
          payloadBytes = Buffer.from(JSON.stringify(messagePayload), 'utf-8');
        } else {
          opcode = 0x08;
          payloadBytes = Buffer.from(JSON.stringify(messagePayload), 'utf-8');
        }
        if (!sendEncrypted(opcode, payloadBytes)) return;
        if (!awaitEvent) {
          dispatchTimer = setTimeout(() => {
            clearDispatchTimer();
            finish({ ok: true, response: { event: 'DISPATCHED_AEAD' } });
          }, 50);
        }
      },
      onDecryptedFrame: (effectiveOpcode, effectivePayload, finish) => {
        try {
          const text = Buffer.from(effectivePayload).toString('utf-8');
          const parsedBin = text.startsWith('{') ? JSON.parse(text) : { output: text };
          if (effectiveOpcode === 0xee) {
            clearDispatchTimer();
            finish({ ok: false, error: parsedBin.error || parsedBin.output || 'Agent returned OP_ERR' });
          } else if (
            effectiveOpcode === 0x04 &&
            (!awaitEvent || awaitEvent === 'EXECUTION_RESULT' || awaitEvent === 'SHELL_RESULT')
          ) {
            clearDispatchTimer();
            finish({ ok: true, response: { event: 'EXECUTION_RESULT', ...parsedBin } });
          } else if (effectiveOpcode === 0x05) {
            clearDispatchTimer();
            if (parsedBin.event === 'PANIC_ACK' && (!awaitEvent || awaitEvent === 'PANIC_ACK')) {
              finish({ ok: true, response: parsedBin });
            } else if (parsedBin.event === 'DISCONNECT_ACK' && (!awaitEvent || awaitEvent === 'DISCONNECT_ACK')) {
              finish({ ok: true, response: parsedBin });
            } else if (awaitEvent === 'HITL_REQUIRED') {
              finish({ ok: true, response: { event: 'HITL_REQUIRED', ...parsedBin } });
            } else {
              finish({
                ok: false,
                requiresHostApproval: true,
                response: { event: 'APPROVAL_REQUIRED', ...parsedBin },
                error: parsedBin.reason || 'Host Agent requires local desktop HITL approval for this command.',
              });
            }
          }
        } catch {
          // ignore malformed payload
        }
      },
    });
  } finally {
    clearDispatchTimer();
  }
}

let cachedManifestCheck: { hasAsInvoker: boolean; checkedAt: number } | null = null;

function hasAsInvokerManifestCached(): boolean {
  const now = Date.now();
  if (cachedManifestCheck && now - cachedManifestCheck.checkedAt < 60_000) {
    return cachedManifestCheck.hasAsInvoker;
  }
  const manifestFile = path.join(ROOT_DIR, 'agent', 'app_manifest.xml');
  let hasAsInvoker = false;
  try {
    hasAsInvoker =
      fs.existsSync(manifestFile) && fs.readFileSync(manifestFile, 'utf-8').includes('level="asInvoker"');
  } catch {
    hasAsInvoker = false;
  }
  cachedManifestCheck = { hasAsInvoker, checkedAt: now };
  return hasAsInvoker;
}

interface LiveAgentTelemetrySnapshot {
  reachable: boolean;
  version: string | null;
  protocolVersion: string | number | null;
  minProtocolVersion?: string | number | null;
  capabilities: string[];
  captureFps: number;
  connectedClientsCount: number;
  uptimeSec: number | null;
  updateState?: Record<string, any> | null;
  error?: string;
}

async function queryLiveAgentTelemetry(
  targetHost = '127.0.0.1',
  port?: number,
  timeoutMs = 2400
): Promise<LiveAgentTelemetrySnapshot> {
  const cfg = await loadDaemonConfig();
  const effectivePort = Number(port || cfg.port || process.env.CST_AGENT_PORT || 8765);
  const probe = await probeTcpPortWithRtt(targetHost, effectivePort, 300);
  if (!probe.open) {
    return {
      reachable: false,
      version: null,
      protocolVersion: null,
      capabilities: [],
      captureFps: 0,
      connectedClientsCount: 0,
      uptimeSec: null,
      error: 'Host Agent offline',
    };
  }

  const secret = await getControlSecret();
  const isLocalTarget =
    targetHost === '127.0.0.1' || targetHost === 'localhost' || targetHost === '::1';
  const useTls = isLocalTarget ? Boolean(cfg.require_tls) : undefined;
  const tlsFingerprint = isLocalTarget ? readLocalTlsCertFingerprint(getAppDataDir()) : undefined;

  let waitTimer: ReturnType<typeof setTimeout> | null = null;
  const clearWaitTimer = () => {
    if (waitTimer !== null) {
      clearTimeout(waitTimer);
      waitTimer = null;
    }
  };

  const snap: LiveAgentTelemetrySnapshot = {
    reachable: true,
    version: null,
    protocolVersion: null,
    capabilities: [],
    captureFps: 0,
    connectedClientsCount: 0,
    uptimeSec: null,
    updateState: null,
  };

  try {
    return await runEncryptedAgentRpc<LiveAgentTelemetrySnapshot>({
      targetHost,
      port: effectivePort,
      secret,
      useTls,
      tlsFingerprint,
      timeoutMs,
      probeTimeoutMs: 350,
      closeReason: 'Telemetry query complete',
      probeTcpPort: probeTcpPortWithRtt,
      onInvalidHost: (error) => ({ ...snap, reachable: false, error }),
      onOffline: () => ({ ...snap, reachable: false, error: 'Host Agent offline' }),
      onError: (error) => ({ ...snap, error }),
      onTimeout: () => snap,
      onCloseBeforeFinish: () => snap,
      onVaultReady: (sendEncrypted, finish) => {
        const reqId = `upd-stat-${Date.now()}`;
        sendEncrypted(
          0x10,
          Buffer.from(
            JSON.stringify({
              app_version: APP_VERSION,
              protocol_version: VERSION_META.protocolVersion,
              capabilities: ['op_hello', 'op_update_trigger', 'x25519_aead'],
            }),
            'utf-8'
          )
        );
        sendEncrypted(0x11, Buffer.from(JSON.stringify({ action: 'status', req_id: reqId }), 'utf-8'));
        sendEncrypted(
          0x0f,
          Buffer.from(JSON.stringify({ action: 'health_snapshot', include_update_status: true }), 'utf-8')
        );
        waitTimer = setTimeout(() => {
          clearWaitTimer();
          finish(snap);
        }, Math.max(400, timeoutMs - 250));
      },
      onDecryptedFrame: (opcode, payload, finish) => {
        try {
          const text = Buffer.from(payload).toString('utf-8');
          if (!text.startsWith('{')) return;
          const parsed = JSON.parse(text) as Record<string, any>;
          if (opcode === 0x10) {
            // OP_HELLO (0x10) immediate post-auth version negotiation
            const helloVer = parsed.app_version || parsed.version;
            if (helloVer) snap.version = String(helloVer);
            if (parsed.protocol_version !== undefined) snap.protocolVersion = parsed.protocol_version;
            if (parsed.min_protocol_version !== undefined) snap.minProtocolVersion = parsed.min_protocol_version;
            if (Array.isArray(parsed.capabilities)) {
              snap.capabilities = parsed.capabilities.map((c: unknown) => String(c));
            }
            if (snap.version && snap.updateState) {
              clearWaitTimer();
              finish(snap);
            }
          } else if (opcode === 0x11) {
            // OP_UPDATE_TRIGGER (0x11) UPDATE_STATUS
            if (parsed.app_version || parsed.current_version) {
              snap.version = String(parsed.app_version || parsed.current_version);
            }
            if (parsed.protocol_version !== undefined) snap.protocolVersion = parsed.protocol_version;
            snap.updateState = {
              state: parsed.state,
              currentVersion: parsed.current_version,
              pendingVersion: parsed.pending_version,
              previousVersion: parsed.previous_version,
              bootAttempts: parsed.boot_attempts,
            };
            if (snap.version) {
              clearWaitTimer();
              finish(snap);
            }
          } else if (opcode === 0x02) {
            snap.version = parsed.version ? String(parsed.version) : parsed.app_version ? String(parsed.app_version) : snap.version;
            snap.protocolVersion = parsed.protocol_version ?? parsed.protocol ?? snap.protocolVersion;
            snap.minProtocolVersion = parsed.min_protocol_version ?? snap.minProtocolVersion;
            if (Array.isArray(parsed.capabilities)) {
              snap.capabilities = parsed.capabilities.map((c: unknown) => String(c));
            }
            if (typeof parsed.capture_fps === 'number') snap.captureFps = parsed.capture_fps;
            if (typeof parsed.connected_clients_count === 'number') {
              snap.connectedClientsCount = parsed.connected_clients_count;
            }
            if (typeof parsed.uptime_sec === 'number') snap.uptimeSec = parsed.uptime_sec;
            if (parsed.update_state && typeof parsed.update_state === 'object') {
              snap.updateState = parsed.update_state;
            }
            if (snap.version) {
              clearWaitTimer();
              finish(snap);
            }
          } else if (opcode === 0x0f) {
            const health = (parsed.health && typeof parsed.health === 'object' ? parsed.health : parsed) as Record<string, any>;
            const foundVer = health.version || health.app_version || parsed.version || parsed.app_version;
            if (foundVer) snap.version = String(foundVer);
            if (health.protocol_version ?? parsed.protocol_version) {
              snap.protocolVersion = health.protocol_version ?? parsed.protocol_version;
            }
            if (health.update_state || parsed.update_state) {
              snap.updateState = (health.update_state || parsed.update_state) as Record<string, any>;
            }
            if (typeof health.capture_fps === 'number') snap.captureFps = health.capture_fps;
            if (typeof health.uptime_sec === 'number') snap.uptimeSec = health.uptime_sec;
            if (snap.version) {
              clearWaitTimer();
              finish(snap);
            }
          }
        } catch {
          // ignore malformed JSON
        }
      },
    });
  } finally {
    clearWaitTimer();
  }
}

async function getRealDaemonSnapshot() {
  const cfg = await loadDaemonConfig();
  const port = Number(cfg.port || process.env.CST_AGENT_PORT || 8765);
  const localIp = detectPrimaryLanIp();
  const probe = await probeTcpPortWithRtt('127.0.0.1', port, 300);
  const liveTelemetry = probe.open ? await queryLiveAgentTelemetry('127.0.0.1', port, 2300) : null;

  const totalMemBytes = os.totalmem();
  const freeMemBytes = os.freemem();
  const usedMemBytes = Math.max(0, totalMemBytes - freeMemBytes);
  const ramTotalGb = Number((totalMemBytes / 1024 ** 3).toFixed(1));
  const ramUsedGb = Number((usedMemBytes / 1024 ** 3).toFixed(1));
  const ramPercent = Number(((usedMemBytes / Math.max(1, totalMemBytes)) * 100).toFixed(1));
  const cpus = os.cpus();

  const serverElapsedSec = Math.max(0, Math.floor((Date.now() - daemonBootTime) / 1000));
  const elapsedSec = liveTelemetry?.uptimeSec ?? serverElapsedSec;
  const hrs = String(Math.floor(elapsedSec / 3600)).padStart(2, '0');
  const mins = String(Math.floor((elapsedSec % 3600) / 60)).padStart(2, '0');
  const secs = String(elapsedSec % 60).padStart(2, '0');

  const hasManifest = hasAsInvokerManifestCached();

  const blacklistedDevices = Array.isArray(cfg.blacklisted_devices) ? cfg.blacklisted_devices : [];
  const realAgentVersion = liveTelemetry?.version || null;

  return {
    version: realAgentVersion || (probe.open ? 'connected (unreported)' : 'offline'),
    agentVersion: realAgentVersion,
    controlServerVersion: APP_VERSION,
    protocol: liveTelemetry?.protocolVersion ? String(liveTelemetry.protocolVersion) : PROTOCOL_VERSION,
    minProtocolVersion: liveTelemetry?.minProtocolVersion ?? null,
    capabilities: liveTelemetry?.capabilities ?? [],
    hostname: os.hostname() || 'LOCALHOST',
    osName: `${os.type()} ${os.release()} (${os.arch()})`,
    localIp,
    port,
    allowLanWeb: ALLOW_LAN_WEB,
    isRunning: probe.open,
    isPaused: Boolean(cfg.paused) || !probe.open,
    agentReachable: probe.open,
    agentRttMs: probe.open ? probe.rttMs : null,
    mdnsEnabled: cfg.mdns_enabled !== false,
    viewOnlyMode: Boolean(cfg.view_only_mode),
    requireHitlApproval: cfg.require_hitl_approval !== false,
    clipboardSyncAllowed: cfg.clipboard_sync_allowed !== false,
    autoLockOnDisconnect: Boolean(cfg.auto_lock_on_disconnect),
    autoBanIntrusion: cfg.auto_ban_intrusion !== false,
    subnetGeofenceOnly: cfg.subnet_geofence_only !== false,
    autoStartOnBoot: Boolean(cfg.autostart_on_boot),
    startMinimized: Boolean(cfg.start_minimized),
    closeToTray: cfg.close_to_tray !== false,
    fileTransferEnabled: cfg.file_transfer_enabled !== false,
    audioControlEnabled: cfg.audio_control_enabled !== false,
    ollamaBridgeEnabled: cfg.ollama_bridge_enabled !== false,
    targetFps: Number(cfg.target_fps || 60),
    setupCompleted: cfg.setup_completed !== false,
    securityProfile: (cfg.security_profile as 'zero_trust' | 'balanced' | 'view_only') || 'balanced',
    pairingPin: cfg.pairing_pin && /^\d{6}$/.test(String(cfg.pairing_pin).trim()) ? String(cfg.pairing_pin).trim() : '',
    hasPairingToken: Boolean(cfg.pairing_token && String(cfg.pairing_token).trim().length >= 16),
    requireTls: Boolean(cfg.require_tls),
    tlsFingerprint: readLocalTlsCertFingerprint(getAppDataDir()) || null,
    wsUri: `${cfg.require_tls ? 'wss' : 'ws'}://${localIp}:${port}`,
    uptime: `${hrs}:${mins}:${secs}`,
    agentUptimeSec: liveTelemetry?.uptimeSec ?? null,
    updateState: liveTelemetry?.updateState ?? null,
    cpuPercent: sampleRealCpuPercent(),
    cpuCores: cpus ? cpus.length : 1,
    ramPercent,
    ramUsedGb,
    ramTotalGb,
    diskPercent: sampleRealDiskPercent(),
    captureFps: liveTelemetry?.captureFps ?? 0,
    connectedClientsCount: liveTelemetry?.connectedClientsCount ?? 0,
    connectedClients: Array.isArray(cfg.paired_clients) ? cfg.paired_clients : [],
    blacklistedDevices,
    activeAdapters: sampleActiveAdapters(),
    avIntegrity: {
      upxDisabled: true,
      visibleHwnd: probe.open,
      zeroHiddenShell: true,
      manifestAsInvoker: hasManifest,
      authenticodeReady: process.platform === 'win32',
      sandboxJobObject: process.platform === 'win32',
    },
    logs: [...serverEvents],
  };
}

// Public non-secret health check
app.get('/api/health', async (_req: Request, res: Response) => {
  try {
    const cfg = await loadDaemonConfig();
    const port = Number(cfg.port || 8765);
    const probe = await probeTcpPortWithRtt('127.0.0.1', port, 250);
    const providers = aiCompanion.getPublicProviders();
    const models = aiCompanion.getAllModels();
    return res.json({
      status: 'online',
      daemonOnline: probe.open,
      protocol: PROTOCOL_VERSION,
      version: APP_VERSION,
      timestamp: new Date().toISOString(),
      hasApiKey: providers.some((p) => p.hasApiKey),
      models: models.map(({ id, name, provider, description, contextWindow, isCustom }) => ({
        id,
        name,
        provider,
        description,
        contextWindow,
        isCustom,
      })),
    });
  } catch (err: unknown) {
    return res.status(500).json({ status: 'degraded', error: err instanceof Error ? err.message : 'Health check failed' });
  }
});

// =====================================================================
// RELEASE MANIFESTS, REBUILD & CURATED SOURCE EXPORT
// =====================================================================
let cachedReleasesPayload: { data: any; timestamp: number } | null = null;
const RELEASES_CACHE_TTL_MS = 30_000;

function readFirstAvailableManifest(): any {
  return releaseManager.readLatestLocalRelease().manifest;
}

app.get('/api/releases', (_req: Request, res: Response) => {
  try {
    const now = Date.now();
    if (cachedReleasesPayload && now - cachedReleasesPayload.timestamp < RELEASES_CACHE_TTL_MS) {
      return res.json(cachedReleasesPayload.data);
    }
    const local = releaseManager.readLatestLocalRelease();
    const patchNotesPath = path.join(ROOT_DIR, 'PATCH_NOTES.md');
    const patchNotes = fs.existsSync(patchNotesPath) ? fs.readFileSync(patchNotesPath, 'utf-8') : '';

    const payload = {
      success: true,
      manifest: local.manifest,
      verification: local.verification,
      availableVersions: local.availableVersions,
      patchNotes,
    };
    cachedReleasesPayload = { data: payload, timestamp: now };
    return res.json(payload);
  } catch (err: unknown) {
    return res.status(500).json({ error: err instanceof Error ? err.message : 'Failed to read release manifest' });
  }
});

app.get('/api/releases/latest', async (req: Request, res: Response) => {
  try {
    const forceRefresh = req.query.refresh === '1' || req.query.force === 'true';
    const merged = await releaseManager.getMergedLatestRelease(forceRefresh);
    return res.json(merged);
  } catch (err: unknown) {
    return res.status(500).json({
      success: false,
      error: err instanceof Error ? err.message : 'Failed to resolve latest release manifest',
    });
  }
});

app.post('/api/releases/rebuild', requireControlAuth, (_req: Request, res: Response) => {
  const scriptPath = path.join(ROOT_DIR, 'scripts', 'build_release_binaries.py');
  if (!fs.existsSync(scriptPath)) {
    return res.status(404).json({ success: false, error: 'scripts/build_release_binaries.py not found' });
  }
  execFile(
    getPythonBin(),
    [scriptPath],
    { cwd: ROOT_DIR, timeout: 120_000, windowsHide: true, env: createSafeChildEnv() },
    (err, stdout, stderr) => {
      cachedReleasesPayload = null;
      if (err) {
        return res.status(500).json({ success: false, error: stderr || err.message });
      }
      return res.json({
        success: true,
        output: stdout.trim(),
        manifest: readFirstAvailableManifest(),
      });
    }
  );
});

const EXPORTABLE_SOURCE_MAP: Record<string, { label: string; lang: string; relPath: string }> = {
  'agent/agent.py': { label: 'Python Host Agent Core (agent.py)', lang: 'python', relPath: 'agent/agent.py' },
  'agent/ai_host_companion.py': {
    label: 'Host AI Companion Control Engine (ai_host_companion.py)',
    lang: 'python',
    relPath: 'agent/ai_host_companion.py',
  },
  'agent/command_ast_firewall.py': {
    label: 'Command AST Firewall (command_ast_firewall.py)',
    lang: 'python',
    relPath: 'agent/command_ast_firewall.py',
  },
  'agent/crypto_vault.py': { label: 'X25519 + ChaCha20 Vault (crypto_vault.py)', lang: 'python', relPath: 'agent/crypto_vault.py' },
  'agent/daemon_config.py': { label: 'DPAPI Daemon Config (daemon_config.py)', lang: 'python', relPath: 'agent/daemon_config.py' },
  'agent/packaging.py': {
    label: 'Pure-Python Build, Authenticode Sign & MSIX Packaging (agent/packaging.py)',
    lang: 'python',
    relPath: 'agent/packaging.py',
  },
  'apps/web/src/utils/binaryFramer.ts': {
    label: 'Web Binary Protocol Framer (binaryFramer.ts)',
    lang: 'typescript',
    relPath: 'apps/web/src/utils/binaryFramer.ts',
  },
  'apps/web/src/services/wolService.ts': {
    label: 'Wake-on-LAN Service (wolService.ts)',
    lang: 'typescript',
    relPath: 'apps/web/src/services/wolService.ts',
  },
  'apps/mobile/lib/protocol/binary_protocol.dart': {
    label: 'Mobile Binary Protocol (binary_protocol.dart)',
    lang: 'dart',
    relPath: 'apps/mobile/lib/protocol/binary_protocol.dart',
  },
  'docs/ARCHITECTURE.md': {
    label: 'System Architecture (docs/ARCHITECTURE.md)',
    lang: 'markdown',
    relPath: 'docs/ARCHITECTURE.md',
  },
  'docs/PROTOCOL.md': {
    label: 'Wire Protocol Specification (docs/PROTOCOL.md)',
    lang: 'markdown',
    relPath: 'docs/PROTOCOL.md',
  },
  'docs/SETUP_GUIDE.md': {
    label: 'Setup Guide (docs/SETUP_GUIDE.md)',
    lang: 'markdown',
    relPath: 'docs/SETUP_GUIDE.md',
  },
  'docs/COMPILATION_GUIDE.md': {
    label: 'Compilation & Release Packaging Guide (docs/COMPILATION_GUIDE.md)',
    lang: 'markdown',
    relPath: 'docs/COMPILATION_GUIDE.md',
  },
  'scripts/ainet.py': {
    label: 'Unified Cross-Platform CLI (scripts/ainet.py)',
    lang: 'python',
    relPath: 'scripts/ainet.py',
  },
  'scripts/build_android_app.py': {
    label: 'Instant Android APK Builder (scripts/build_android_app.py)',
    lang: 'python',
    relPath: 'scripts/build_android_app.py',
  },
  'scripts/build_release_binaries.py': {
    label: 'Instant Windows EXE & Release Builder (scripts/build_release_binaries.py)',
    lang: 'python',
    relPath: 'scripts/build_release_binaries.py',
  },
  'scripts/launch_and_test_daemon.py': {
    label: 'Daemon Launcher & Live E2E Test Orchestrator (scripts/launch_and_test_daemon.py)',
    lang: 'python',
    relPath: 'scripts/launch_and_test_daemon.py',
  },
};

app.get('/api/source-files', requireControlAuth, (req: Request, res: Response) => {
  const requested = String(req.query.path || '').trim();
  if (!requested) {
    return res.json({
      success: true,
      files: Object.entries(EXPORTABLE_SOURCE_MAP).map(([id, meta]) => ({
        id,
        label: meta.label,
        language: meta.lang,
        exists: fs.existsSync(path.resolve(ROOT_DIR, meta.relPath)),
      })),
    });
  }
  const meta = Object.prototype.hasOwnProperty.call(EXPORTABLE_SOURCE_MAP, requested)
    ? EXPORTABLE_SOURCE_MAP[requested]
    : undefined;
  if (!meta) {
    return res.status(404).json({ error: 'Requested source file is not in export whitelist' });
  }
  const fullPath = path.resolve(ROOT_DIR, meta.relPath);
  if (!fullPath.startsWith(ROOT_DIR + path.sep) || !fs.existsSync(fullPath)) {
    return res.status(404).json({ error: 'Source file not found on disk' });
  }
  return res.json({
    success: true,
    id: requested,
    label: meta.label,
    language: meta.lang,
    content: fs.readFileSync(fullPath, 'utf-8'),
  });
});

// =====================================================================
// AI MODELS & LIVE INFERENCE ENDPOINTS
// =====================================================================

app.get('/api/ai/models', requireControlAuth, (_req: Request, res: Response) => {
  const models = aiCompanion.getAllModels();
  const providers = aiCompanion.getPublicProviders();
  return res.json({
    success: true,
    models: models.map((m) => ({
      ...m,
      hasCustomApiKey: m.hasApiKey,
    })),
    providers,
    hasApiKey: providers.some((p) => p.hasApiKey),
    ollamaEndpoint: providers.find((p) => p.id === 'ollama')?.endpointUrl || DEFAULT_OLLAMA_BASE,
  });
});

app.post('/api/ai/models', requireControlAuth, async (req: Request, res: Response) => {
  try {
    const {
      id,
      name,
      provider = 'custom',
      description = '',
      contextWindow = '128k',
      supportsVision = false,
      endpointUrl,
      apiKey,
      relayHostIp,
      relayHostPort,
      relayBackend,
    } = req.body || {};
    if (!id || !name) {
      return res.status(400).json({ error: 'Model ID and Name are required' });
    }
    const cleanProvider = String(provider || 'custom').trim().toLowerCase() as AiProviderKind;
    const saved = await aiCompanion.addOrUpdateCustomModel({
      id: String(id),
      name: String(name),
      provider: cleanProvider,
      description: String(description || ''),
      contextWindow: String(contextWindow || '128k'),
      supportsVision: Boolean(supportsVision),
      endpointUrl: endpointUrl ? String(endpointUrl) : undefined,
      apiKey: typeof apiKey === 'string' ? apiKey : undefined,
      relayHostIp: relayHostIp ? String(relayHostIp) : undefined,
      relayHostPort: relayHostPort ? Number(relayHostPort) : undefined,
      relayBackend,
    });
    if (!saved.ok) {
      return res.status(400).json({ error: saved.error });
    }
    return res.json({
      success: true,
      model: { ...saved.model, isBuiltIn: false, hasCustomApiKey: Boolean(apiKey) },
      models: saved.models,
      message: `Model '${saved.model?.name}' saved successfully.`,
    });
  } catch (err: any) {
    console.error('[API /api/ai/models POST error]:', err);
    return res.status(500).json({ error: 'Failed to save model' });
  }
});

app.delete('/api/ai/models/:id', requireControlAuth, (req: Request, res: Response) => {
  const id = String(req.params.id || '');
  const out = aiCompanion.deleteCustomModel(id);
  if (!out.ok) {
    return res.status(400).json({ error: out.error });
  }
  return res.json({
    success: true,
    models: out.models,
    message: `Model '${id}' removed successfully.`,
  });
});

app.get('/api/settings', requireControlAuth, async (_req: Request, res: Response) => {
  try {
    const stored = readPersistedUiSettings();
    const cfg = await loadDaemonConfig();
    const settings: PersistedUiSettings = {
      ...stored,
      isAutoDiscovery:
        typeof cfg.mdns_enabled === 'boolean' ? cfg.mdns_enabled : stored.isAutoDiscovery,
      isHitlEnabled:
        typeof cfg.require_hitl_approval === 'boolean'
          ? cfg.require_hitl_approval
          : stored.isHitlEnabled,
    };
    return res.json({ success: true, settings });
  } catch (err) {
    console.error('[API /api/settings GET error]:', err);
    return res.status(500).json({ error: 'Failed to load settings' });
  }
});

app.post('/api/settings', requireControlAuth, async (req: Request, res: Response) => {
  try {
    const body = req.body || {};
    const current = readPersistedUiSettings();
    const next: PersistedUiSettings = {
      isAutoDiscovery:
        typeof body.isAutoDiscovery === 'boolean' ? body.isAutoDiscovery : current.isAutoDiscovery,
      isHitlEnabled:
        typeof body.isHitlEnabled === 'boolean' ? body.isHitlEnabled : current.isHitlEnabled,
      isBiometricEnabled:
        typeof body.isBiometricEnabled === 'boolean'
          ? body.isBiometricEnabled
          : current.isBiometricEnabled,
      isCommandConfirmations:
        typeof body.isCommandConfirmations === 'boolean'
          ? body.isCommandConfirmations
          : current.isCommandConfirmations,
      isSystemStateAlerts:
        typeof body.isSystemStateAlerts === 'boolean'
          ? body.isSystemStateAlerts
          : current.isSystemStateAlerts,
    };

    writePersistedUiSettings(next);

    const daemonPatch: Partial<DaemonConfigData> = {};
    if (typeof body.isAutoDiscovery === 'boolean') {
      daemonPatch.mdns_enabled = next.isAutoDiscovery;
    }
    if (typeof body.isHitlEnabled === 'boolean') {
      daemonPatch.require_hitl_approval = next.isHitlEnabled;
    }
    if (Object.keys(daemonPatch).length > 0) {
      await saveDaemonConfigPatch(daemonPatch);
    }

    return res.json({ success: true, settings: next });
  } catch (err) {
    console.error('[API /api/settings POST error]:', err);
    return res.status(500).json({ error: 'Failed to save settings' });
  }
});

const FORBIDDEN_HOST_ID_KEYS = new Set(['__proto__', 'constructor', 'prototype', 'tostring', 'valueof']);
function isValidMemoryHostId(hostId: string): boolean {
  return /^[A-Za-z0-9._:-]{1,64}$/.test(hostId) && !FORBIDDEN_HOST_ID_KEYS.has(hostId.toLowerCase());
}

app.get('/api/memory/:hostId', requireControlAuth, (req: Request, res: Response) => {
  const hostId = String(req.params.hostId || '').trim();
  if (!isValidMemoryHostId(hostId)) {
    return res.status(400).json({ error: 'Invalid hostId' });
  }
  const store = aiCompanion.readAllMemory();
  const hasSavedRecord = Object.prototype.hasOwnProperty.call(store, hostId);
  const record = hasSavedRecord ? store[hostId] : { persistent: [], session: [] };
  return res.json({
    success: true,
    hostId,
    exists: hasSavedRecord,
    persistent: Array.isArray(record.persistent) ? record.persistent : [],
    session: Array.isArray(record.session) ? record.session : [],
  });
});

app.post('/api/memory/:hostId', requireControlAuth, (req: Request, res: Response) => {
  try {
    const hostId = String(req.params.hostId || '').trim();
    if (!isValidMemoryHostId(hostId)) {
      return res.status(400).json({ error: 'Invalid hostId' });
    }
    const sanitizeRules = (raw: unknown): string[] =>
      Array.isArray(raw)
        ? raw
            .map((item) => String(item ?? '').trim())
            .filter((item) => item.length > 0 && item.length <= 500)
            .slice(0, 200)
        : [];

    const prev = aiCompanion.getHostMemory(hostId);
    const body = req.body || {};

    const nextRecord = {
      ...prev,
      defaults: prev.defaults && typeof prev.defaults === 'object' ? prev.defaults : {},
      aliases: prev.aliases && typeof prev.aliases === 'object' ? prev.aliases : {},
      persistent: Array.isArray(prev.persistent) ? prev.persistent : [],
      session: Array.isArray(prev.session) ? prev.session : [],
      updatedAt: Date.now(),
    };

    if (body.type === 'persistent' && Array.isArray(body.instructions)) {
      nextRecord.persistent = sanitizeRules(body.instructions);
    } else if (body.type === 'session' && Array.isArray(body.instructions)) {
      nextRecord.session = sanitizeRules(body.instructions);
    } else {
      if (Array.isArray(body.persistent)) {
        nextRecord.persistent = sanitizeRules(body.persistent);
      }
      if (Array.isArray(body.session)) {
        nextRecord.session = sanitizeRules(body.session);
      }
    }

    const saved = aiCompanion.saveHostMemoryLocal(hostId, nextRecord);
    return res.json({ success: true, hostId, ...saved });
  } catch (err) {
    console.error('[API /api/memory POST error]:', err);
    return res.status(500).json({ error: 'Failed to save host memory' });
  }
});

app.post('/api/ai/models/test', requireControlAuth, async (req: Request, res: Response) => {
  const { modelId } = req.body || {};
  const result = await aiCompanion.testModel(String(modelId || 'gemini-2.5-flash'));
  if (!result.ok) {
    return res.status(503).json({
      success: false,
      modelId,
      latencyMs: result.latencyMs,
      error: result.error || 'Model endpoint unreachable',
    });
  }
  return res.json({
    success: true,
    modelId,
    status: result.status || 'online',
    latencyMs: result.latencyMs,
    timestamp: new Date().toISOString(),
  });
});

// =====================================================================
// PC DAEMON STATE, ACTIONS & SETUP ENDPOINTS
// =====================================================================
app.get('/api/daemon/state', requireControlAuth, async (_req: Request, res: Response) => {
  try {
    return res.json({
      success: true,
      daemon: await getRealDaemonSnapshot(),
    });
  } catch (err: any) {
    return res.status(500).json({ error: err?.message || 'Failed to query daemon telemetry' });
  }
});

app.post('/api/daemon/action', requireControlAuth, async (req: Request, res: Response) => {
  try {
    const { action, port, clientId, ip, profile, fps } = req.body || {};
    const cfg = await loadDaemonConfig();
    const daemonPort = Number(cfg.port || 8765);

    switch (action) {
      case 'toggle_view_only': {
        let nextVal = false;
        await updateDaemonConfig((cur) => {
          nextVal = !Boolean(cur.view_only_mode);
          return { view_only_mode: nextVal };
        });
        addServerLog('SECURITY', `View-Only Mode ${nextVal ? 'ENABLED' : 'DISABLED'} in host config.`);
        break;
      }
      case 'toggle_hitl': {
        let nextVal = true;
        await updateDaemonConfig((cur) => {
          nextVal =
            typeof req.body?.enabled === 'boolean'
              ? req.body.enabled
              : !(cur.require_hitl_approval !== false);
          return { require_hitl_approval: nextVal };
        });
        const curUi = readPersistedUiSettings();
        writePersistedUiSettings({ ...curUi, isHitlEnabled: nextVal });
        addServerLog('SECURITY', `HITL approval gate ${nextVal ? 'ENABLED' : 'DISABLED'} in host config.`);
        break;
      }
      case 'toggle_mdns': {
        let nextVal = true;
        await updateDaemonConfig((cur) => {
          nextVal =
            typeof req.body?.enabled === 'boolean'
              ? req.body.enabled
              : !(cur.mdns_enabled !== false);
          return { mdns_enabled: nextVal };
        });
        const curUi = readPersistedUiSettings();
        writePersistedUiSettings({ ...curUi, isAutoDiscovery: nextVal });
        addServerLog('INFO', `mDNS advertisement ${nextVal ? 'ENABLED' : 'DISABLED'}.`);
        break;
      }
      case 'toggle_clipboard_sync': {
        let nextVal = true;
        await updateDaemonConfig((cur) => {
          nextVal = !(cur.clipboard_sync_allowed !== false);
          return { clipboard_sync_allowed: nextVal };
        });
        addServerLog('SECURITY', `Clipboard sync ${nextVal ? 'ENABLED' : 'LOCKED'}.`);
        break;
      }
      case 'toggle_auto_lock': {
        let nextVal = false;
        await updateDaemonConfig((cur) => {
          nextVal = !Boolean(cur.auto_lock_on_disconnect);
          return { auto_lock_on_disconnect: nextVal };
        });
        addServerLog('SECURITY', `Auto-Lock on disconnect ${nextVal ? 'ENABLED' : 'DISABLED'}.`);
        break;
      }
      case 'toggle_auto_ban': {
        let nextVal = true;
        await updateDaemonConfig((cur) => {
          nextVal = !(cur.auto_ban_intrusion !== false);
          return { auto_ban_intrusion: nextVal };
        });
        addServerLog('SECURITY', `Auto-Ban Intrusion Shield ${nextVal ? 'ENABLED' : 'DISABLED'}.`);
        break;
      }
      case 'toggle_subnet_geofence': {
        let nextVal = true;
        await updateDaemonConfig((cur) => {
          nextVal = !(cur.subnet_geofence_only !== false);
          return { subnet_geofence_only: nextVal };
        });
        addServerLog('SECURITY', `RFC1918 Subnet Geofence ${nextVal ? 'ENABLED' : 'RELAXED'}.`);
        break;
      }
      case 'toggle_autostart': {
        let nextVal = false;
        await updateDaemonConfig((cur) => {
          nextVal =
            typeof req.body?.enabled === 'boolean'
              ? req.body.enabled
              : !Boolean(cur.autostart_on_boot);
          return { autostart_on_boot: nextVal };
        });
        if (process.platform === 'win32') {
          await new Promise<void>((resolve) => {
            const pyScript =
              'import sys; sys.path.insert(0,"agent"); import windows_integration; windows_integration.set_windows_autostart(sys.argv[1]=="1")';
            execFile(
              getPythonBin(),
              ['-c', pyScript, nextVal ? '1' : '0'],
              { cwd: ROOT_DIR, timeout: 5000, windowsHide: true, env: createSafeChildEnv() },
              () => resolve()
            );
          });
        }
        addServerLog('INFO', `Run on Windows Startup ${nextVal ? 'ENABLED' : 'DISABLED'}.`);
        break;
      }
      case 'toggle_pause': {
        let nextPaused = false;
        await updateDaemonConfig((cur) => {
          nextPaused =
            typeof req.body?.paused === 'boolean' ? req.body.paused : !Boolean(cur.paused);
          return { paused: nextPaused };
        });
        addServerLog('WARN', `Daemon packet intake ${nextPaused ? 'PAUSED' : 'RESUMED'}.`);
        break;
      }
      case 'toggle_file_transfer': {
        let nextVal = true;
        await updateDaemonConfig((cur) => {
          nextVal = !(cur.file_transfer_enabled !== false);
          return { file_transfer_enabled: nextVal };
        });
        addServerLog('INFO', `Chunked File Transfer ${nextVal ? 'ENABLED' : 'DISABLED'}.`);
        break;
      }
      case 'toggle_audio_control': {
        let nextVal = true;
        await updateDaemonConfig((cur) => {
          nextVal = !(cur.audio_control_enabled !== false);
          return { audio_control_enabled: nextVal };
        });
        addServerLog('INFO', `Remote System Audio Control ${nextVal ? 'ENABLED' : 'DISABLED'}.`);
        break;
      }
      case 'toggle_ollama_bridge': {
        let nextVal = true;
        await updateDaemonConfig((cur) => {
          nextVal = !(cur.ollama_bridge_enabled !== false);
          return { ollama_bridge_enabled: nextVal };
        });
        addServerLog('INFO', `Local Ollama AI Bridge ${nextVal ? 'ENABLED' : 'DISABLED'}.`);
        break;
      }
      case 'toggle_start_minimized': {
        let nextVal = false;
        await updateDaemonConfig((cur) => {
          nextVal = !Boolean(cur.start_minimized);
          return { start_minimized: nextVal };
        });
        addServerLog('INFO', `Start minimized to system tray ${nextVal ? 'ENABLED' : 'DISABLED'}.`);
        break;
      }
      case 'toggle_close_to_tray': {
        let nextVal = true;
        await updateDaemonConfig((cur) => {
          nextVal = !(cur.close_to_tray !== false);
          return { close_to_tray: nextVal };
        });
        addServerLog('INFO', `Close window to system tray ${nextVal ? 'ENABLED' : 'DISABLED'}.`);
        break;
      }
      case 'toggle_client_trust': {
        const targetId = String(clientId || ip || '').trim();
        if (!targetId) {
          return res.status(400).json({ error: 'clientId is required to toggle trust' });
        }
        await updateDaemonConfig((cur) => {
          const currentClients = Array.isArray(cur.paired_clients) ? [...cur.paired_clients] : [];
          const idx = currentClients.findIndex((c: any) => c.id === targetId || c.ip === targetId);
          if (idx >= 0) {
            currentClients[idx] = { ...currentClients[idx], isTrusted: !Boolean(currentClients[idx].isTrusted) };
          } else {
            currentClients.push({ id: targetId, ip: String(ip || ''), device: targetId, isTrusted: true, inputAllowed: true });
          }
          return { paired_clients: currentClients };
        });
        addServerLog('SECURITY', `Updated trusted policy for client ${targetId}.`);
        break;
      }
      case 'toggle_client_input': {
        const targetId = String(clientId || ip || '').trim();
        if (!targetId) {
          return res.status(400).json({ error: 'clientId is required to toggle client input' });
        }
        await updateDaemonConfig((cur) => {
          const currentClients = Array.isArray(cur.paired_clients) ? [...cur.paired_clients] : [];
          const idx = currentClients.findIndex((c: any) => c.id === targetId || c.ip === targetId);
          if (idx >= 0) {
            const prevInput = currentClients[idx].inputAllowed !== false;
            currentClients[idx] = { ...currentClients[idx], inputAllowed: !prevInput };
          } else {
            currentClients.push({ id: targetId, ip: String(ip || ''), device: targetId, isTrusted: false, inputAllowed: false });
          }
          return { paired_clients: currentClients };
        });
        addServerLog('SECURITY', `Updated remote input lock for client ${targetId}.`);
        break;
      }
      case 'disconnect_client': {
        const targetId = String(clientId || ip || '').trim();
        if (!targetId) {
          return res.status(400).json({ error: 'clientId is required to disconnect client' });
        }
        await updateDaemonConfig((cur) => {
          const currentClients = Array.isArray(cur.paired_clients) ? cur.paired_clients : [];
          return {
            paired_clients: currentClients.filter((c: any) => c.id !== targetId && c.ip !== targetId),
          };
        });
        const disRes = await dispatchLiveAgentCommand('127.0.0.1', daemonPort, {
          action: 'DISCONNECT_CLIENT',
          clientId: targetId,
        });
        addServerLog(
          'SECURITY',
          disRes.ok
            ? `Disconnected peer session ${targetId}.`
            : `Removed peer ${targetId} from paired session roster.`
        );
        break;
      }
      case 'set_target_fps': {
        const nextFps = Number(fps);
        if (nextFps === 120 || nextFps === 60 || nextFps === 30 || nextFps === 15) {
          await saveDaemonConfigPatch({ target_fps: nextFps });
          addServerLog('INFO', `Target capture rate set to ${nextFps} FPS.`);
        }
        break;
      }
      case 'rotate_token': {
        const nextToken = `ainet_${crypto.randomBytes(24).toString('hex')}`;
        await saveDaemonConfigPatch({ pairing_token: nextToken });
        addServerLog('SECURITY', 'Pairing token rotated and persisted to host daemon config.');
        return res.json({
          success: true,
          rotatedToken: nextToken,
          daemon: await getRealDaemonSnapshot(),
        });
      }
      case 'rotate_pin': {
        const weakPins = new Set([
          '000000', '111111', '222222', '333333', '444444',
          '555555', '666666', '777777', '888888', '999999',
          '123456', '654321', '012345', '543210',
        ]);
        let nextPin = String(crypto.randomInt(100000, 1000000));
        while (weakPins.has(nextPin) || new Set(nextPin.split('')).size < 2) {
          nextPin = String(crypto.randomInt(100000, 1000000));
        }
        await saveDaemonConfigPatch({ pairing_pin: nextPin, pin_issued_at: Math.floor(Date.now() / 1000) });
        addServerLog('SECURITY', '6-digit pairing PIN rotated and persisted.');
        break;
      }
      case 'update_port': {
        const nextPort = Number(port);
        if (Number.isInteger(nextPort) && nextPort >= 1024 && nextPort <= 65535) {
          await saveDaemonConfigPatch({ port: nextPort });
          addServerLog('INFO', `Configured daemon listener port updated to ${nextPort} (restart Host Agent to apply).`);
        }
        break;
      }
      case 'blacklist_client': {
        const banIp = String(ip || clientId || '').trim();
        if (!banIp || !net.isIP(banIp)) {
          return res.status(400).json({ error: 'Valid IPv4/IPv6 address is required to blacklist a peer' });
        }
        const rawMac = String(req.body?.mac || '').trim();
        const cleanMac = /^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$/.test(rawMac) ? rawMac.toUpperCase() : '00:00:00:00:00:00';
        await updateDaemonConfig((cur) => {
          const currentBans = Array.isArray(cur.blacklisted_devices) ? [...cur.blacklisted_devices] : [];
          if (currentBans.some((b: any) => (typeof b === 'string' ? b === banIp : b.ip === banIp))) {
            return null;
          }
          currentBans.unshift({
            id: `BAN-${crypto.randomBytes(2).toString('hex').toUpperCase()}`,
            ip: banIp,
            mac: cleanMac,
            device: String(req.body?.device || `Blocked Peer (${banIp})`).slice(0, 96),
            reason: String(req.body?.reason || 'Blacklisted via Web Control Console').slice(0, 180),
            bannedAt: new Date().toLocaleTimeString('en-GB', { hour12: false }),
          });
          return { blacklisted_devices: currentBans };
        });
        void dispatchLiveAgentCommand('127.0.0.1', daemonPort, { action: 'DISCONNECT_CLIENT', ip: banIp }, 'DISCONNECT_ACK', 2500).catch(() => {});
        addServerLog('ALERT', `Blacklisted peer IP ${banIp} in host daemon firewall config.`);
        break;
      }
      case 'unban_device': {
        const banId = String(req.body?.banId || '');
        const banIp = String(ip || '');
        await updateDaemonConfig((cur) => {
          const currentBans = Array.isArray(cur.blacklisted_devices) ? cur.blacklisted_devices : [];
          return {
            blacklisted_devices: currentBans.filter((b: any) =>
              typeof b === 'string' ? b !== banIp && b !== banId : b.id !== banId && b.ip !== banIp
            ),
          };
        });
        addServerLog('SECURITY', `Removed firewall blacklist entry (${banId || banIp}).`);
        break;
      }
      case 'clear_blacklist':
        await saveDaemonConfigPatch({ blacklisted_devices: [] });
        addServerLog('SECURITY', 'Cleared persisted firewall blacklist.');
        break;
      case 'apply_security_profile': {
        if (profile === 'zero_trust') {
          await saveDaemonConfigPatch({
            security_profile: 'zero_trust',
            require_hitl_approval: true,
            auto_ban_intrusion: true,
            subnet_geofence_only: true,
            clipboard_sync_allowed: false,
            view_only_mode: false,
            require_hmac_auth: true,
            require_aead: true,
          });
        } else if (profile === 'view_only') {
          await saveDaemonConfigPatch({
            security_profile: 'view_only',
            view_only_mode: true,
            require_hitl_approval: true,
            clipboard_sync_allowed: false,
          });
        } else {
          await saveDaemonConfigPatch({
            security_profile: 'balanced',
            view_only_mode: false,
            require_hitl_approval: true,
            clipboard_sync_allowed: true,
            auto_ban_intrusion: true,
            require_hmac_auth: true,
            require_aead: true,
          });
        }
        addServerLog('SECURITY', `Applied security profile: ${String(profile || 'balanced').toUpperCase()}.`);
        break;
      }
      case 'complete_setup':
        await saveDaemonConfigPatch({ setup_completed: true });
        addServerLog('INFO', 'Setup state persisted.');
        break;
      case 'run_diagnostics': {
        const probe = await probeTcpPortWithRtt('127.0.0.1', daemonPort, 400);
        const adapters = sampleActiveAdapters();
        addServerLog(
          'DIAG',
          `Live Diagnostic: ${adapters.length} active IPv4 NIC(s), Host Agent ws://127.0.0.1:${daemonPort} is ${
            probe.open ? `ONLINE (${probe.rttMs}ms)` : 'OFFLINE'
          }.`
        );
        break;
      }
      case 'panic_disconnect': {
        const panicRes = await dispatchLiveAgentCommand('127.0.0.1', daemonPort, { action: 'PANIC_KILL_ALL' }, 'PANIC_ACK');
        if (!panicRes.ok) {
          return res.status(503).json({
            success: false,
            error: panicRes.error,
            daemon: await getRealDaemonSnapshot(),
          });
        }
        addServerLog('ALERT', 'PANIC DISCONNECT dispatched to live Host Agent daemon.');
        break;
      }
      case 'clear_logs':
        serverEvents.splice(0, serverEvents.length);
        addServerLog('INFO', 'Control console log cleared.');
        break;
      default:
        return res.status(400).json({ error: `Unsupported daemon action: ${String(action || '')}` });
    }

    return res.json({
      success: true,
      daemon: await getRealDaemonSnapshot(),
    });
  } catch (err: any) {
    return res.status(500).json({ error: err?.message || 'Daemon action failed' });
  }
});

app.get('/api/setup/info', requireControlAuth, async (_req: Request, res: Response) => {
  try {
    const snap = await getRealDaemonSnapshot();
    const primaryAdapter = snap.activeAdapters[0] || {
      name: 'Loopback',
      ipv4: snap.localIp,
      mac: '',
    };
    const lanWebReachable =
      ALLOW_LAN_WEB ||
      BIND_HOST === '0.0.0.0' ||
      BIND_HOST === '::' ||
      BIND_HOST === '[::]' ||
      BIND_HOST === snap.localIp;
    const webOrigin = lanWebReachable ? `http://${snap.localIp}:${PORT}` : `http://127.0.0.1:${PORT}`;
    const pairParams = new URLSearchParams({
      pair_ip: snap.localIp,
      pair_port: String(snap.port),
      pair_name: snap.hostname,
      pair_mac: primaryAdapter.mac,
      pair_os: snap.osName.toLowerCase().includes('win') ? 'windows' : 'linux',
      ...(snap.pairingPin ? { pair_pin: snap.pairingPin } : {}),
    });
    const proto = snap.requireTls ? 'wss' : 'ws';
    const ainetPairUri = `ainet://pair?proto=${proto}&host=${snap.localIp}&port=${snap.port}${snap.pairingPin ? `&pin=${snap.pairingPin}` : ''}`;
    const webPairUrl = lanWebReachable ? `${webOrigin}/#${pairParams.toString()}` : null;
    const latestLocal = releaseManager.readLatestLocalRelease();
    const manifestTag = latestLocal.manifest?.tag || `v${APP_VERSION}`;
    const findArtifactUrl = (kind: string, fallbackName: string, abi?: string) => {
      const match = latestLocal.manifest?.artifacts?.find(
        (a) => a.kind === kind && (!abi || a.abi === abi || a.filename.includes(abi))
      );
      return match?.downloadUrl || `/releases/${manifestTag}/${fallbackName}`;
    };

    return res.json({
      success: true,
      setup: {
        hostname: snap.hostname,
        osName: snap.osName,
        localIp: snap.localIp,
        daemonPort: snap.port,
        webPort: PORT,
        allowLanWeb: ALLOW_LAN_WEB,
        lanWebReachable,
        mac: primaryAdapter.mac,
        adapterName: primaryAdapter.name,
        wsUri: snap.wsUri,
        pairingPin: snap.pairingPin,
        daemonOnline: snap.isRunning,
        agentVersion: snap.agentVersion,
        controlServerVersion: snap.controlServerVersion,
        webOrigin,
        webPairUrl,
        mobilePairUrl: webPairUrl || ainetPairUri,
        ainetPairUri,
        exeDownloadUrl: findArtifactUrl('exe', `AI_NetController_HostAgent_${manifestTag}_win64.exe`),
        apkDownloadUrl: findArtifactUrl('apk', `AI_NetController_${manifestTag}_arm64-v8a.apk`, 'arm64-v8a'),
        portableZipUrl: findArtifactUrl('zip', `AI_NetController_HostAgent_${manifestTag}_win64_portable.zip`),
        launcherDownloadUrl: '/api/setup/windows-launcher',
      },
    });
  } catch (err: any) {
    console.error('[API /api/setup/info error]:', err);
    return res.status(500).json({ error: 'Failed to generate setup info' });
  }
});

app.get('/api/setup/windows-launcher', requireControlAuth, async (_req: Request, res: Response) => {
  try {
    const snap = await getRealDaemonSnapshot();
    const safePort = Number.isInteger(snap.port) ? snap.port : 8765;

    const batLines = [
      '@echo off',
      'title AI NetController - PC Host Agent Launcher',
      'color 0B',
      `echo AI NetController v${APP_VERSION} (${APP_VERSION_LABEL}) Host Agent Launcher`,
      'echo Note: Credentials are loaded securely from your user DPAPI config.json.',
      `set "CST_AGENT_PORT=${safePort}"`,
      'cd /d "%~dp0"',
      'where python >nul 2>nul',
      'if %ERRORLEVEL% EQU 0 (',
      '    if exist "agent\\requirements.txt" python -m pip install -r agent\\requirements.txt --quiet',
      ')',
      `netsh advfirewall firewall add rule name="AI NetController Daemon" dir=in action=allow protocol=TCP localport=${safePort} profile=private >nul 2>nul`,
      `if exist "AI_NetController_HostAgent_v${APP_VERSION}_win64.exe" (`,
      `    start "AI NetController Host Agent" "AI_NetController_HostAgent_v${APP_VERSION}_win64.exe"`,
      ') else if exist "agent\\agent.py" (',
      '    start "AI NetController Host Agent" python "agent\\agent.py"',
      ') else if exist "agent\\agent_daemon.py" (',
      '    start "AI NetController Host Agent" python "agent\\agent_daemon.py"',
      ') else (',
      '    echo [!] Place this script in the AI NetController folder or alongside the Host Agent .exe.',
      ')',
      'pause',
    ];

    res.setHeader('Content-Type', 'application/x-bat; charset=utf-8');
    res.setHeader('Content-Disposition', 'attachment; filename="AI_NetController_OneClick_Setup.bat"');
    return res.send(batLines.join('\r\n'));
  } catch (err: any) {
    console.error('[API /api/setup/windows-launcher error]:', err);
    return res.status(500).json({ error: 'Failed to generate launcher script' });
  }
});

// =====================================================================
// REAL UPDATE STATUS / CHECK / EXECUTION PIPELINE
// =====================================================================
let cachedPythonVersion: string | null = null;

function getValidatedOllamaBase(): string | null {
  const configured =
    aiCompanion.getPublicProviders().find((p) => p.id === 'ollama')?.endpointUrl || DEFAULT_OLLAMA_BASE;
  const check = isPrivateLanOrLoopbackUrl(configured);
  return check.valid && check.normalized ? check.normalized : null;
}

async function queryOllamaInstalledModels(): Promise<Array<{ name: string; size?: number; modified_at?: string }>> {
  const base = getValidatedOllamaBase();
  if (!base) return [];
  try {
    const resp = await fetch(`${base}/api/tags`, { redirect: 'manual', signal: AbortSignal.timeout(1500) });
    if (resp.status >= 300 && resp.status < 400) return [];
    if (!resp.ok) return [];
    const data: any = await resp.json();
    return Array.isArray(data?.models) ? data.models : [];
  } catch {
    return [];
  }
}

async function buildRealUpdateInventory(checkRemote = false) {
  if (!cachedPythonVersion) {
    cachedPythonVersion = await new Promise<string>((resolve) => {
      execFile(
        getPythonBin(),
        ['--version'],
        { timeout: 3000, windowsHide: true, env: createSafeChildEnv() },
        (err, stdout, stderr) => {
          resolve(err ? 'Python not detected' : (stdout || stderr).trim());
        }
      );
    });
  }

  const cfg = await loadDaemonConfig();
  const daemonPort = Number(cfg.port || process.env.CST_AGENT_PORT || 8765);

  const [ollamaModels, mergedRelease, agentTelemetry] = await Promise.all([
    queryOllamaInstalledModels(),
    releaseManager.getMergedLatestRelease(checkRemote),
    queryLiveAgentTelemetry('127.0.0.1', daemonPort, 2200),
  ]);

  const latestTag = mergedRelease.latestTag || `v${APP_VERSION}`;
  const latestManifest = mergedRelease.manifest;
  const verification = mergedRelease.verification;
  const mirrors = mergedRelease.mirrors || buildReleaseMirrors(latestTag);

  const connectedAgentVer = agentTelemetry.version ? (agentTelemetry.version.startsWith('v') ? agentTelemetry.version : `v${agentTelemetry.version}`) : null;
  const agentUpdateAvailable = Boolean(connectedAgentVer && compareSemver(latestTag, connectedAgentVer) > 0);
  const serverUpdateAvailable = compareSemver(latestTag, APP_VERSION) > 0;

  const winExeArtifact = latestManifest?.artifacts?.find((a) => a.kind === 'exe');
  const winZipArtifact = latestManifest?.artifacts?.find((a) => a.kind === 'zip');
  const apkArtifact = latestManifest?.artifacts?.find((a) => a.kind === 'apk');

  const components: Array<Record<string, any>> = [
    {
      id: 'cst-host-agent',
      name: 'Windows Host Agent (Live Connected Daemon)',
      category: 'core_system' as const,
      engineType: 'host_daemon' as const,
      currentVersion: connectedAgentVer || (agentTelemetry.reachable ? 'connected (unreported)' : 'offline'),
      latestVersion: latestTag,
      agentReachable: agentTelemetry.reachable,
      protocolVersion: agentTelemetry.protocolVersion,
      minCompatibleAgent: latestManifest?.minCompatibleAgent || mergedRelease.versionMeta.minCompatibleAgent,
      status: !agentTelemetry.reachable
        ? ('offline' as const)
        : !connectedAgentVer
        ? ('unknown' as const)
        : agentUpdateAvailable
        ? ('available' as const)
        : ('up_to_date' as const),
      size: winExeArtifact?.sizeFormatted || winZipArtifact?.sizeFormatted || 'Release Bundle',
      sha256: winExeArtifact?.sha256 || winZipArtifact?.sha256 || null,
      ed25519Status: verification.ed25519Status,
      ed25519Reason: verification.ed25519Reason,
      mirrors,
      artifacts: latestManifest?.artifacts || [],
      updateState: agentTelemetry.updateState || null,
      lastChecked: checkRemote ? 'Just now' : mergedRelease.fromCache ? 'Cached (ETag)' : 'Local manifest',
      changelog: mergedRelease.releaseNotes || `Latest release ${latestTag}`,
      downloadUrl: winExeArtifact?.mirrors?.github || mirrors.github,
    },
    {
      id: 'control-server',
      name: 'Control Server & Web Console',
      category: 'core_system' as const,
      engineType: 'host_daemon' as const,
      currentVersion: `v${APP_VERSION}`,
      latestVersion: latestTag,
      status: serverUpdateAvailable ? ('available' as const) : ('up_to_date' as const),
      size: 'Node + Vite SPA',
      sha256: apkArtifact?.sha256 || winZipArtifact?.sha256 || null,
      ed25519Status: verification.ed25519Status,
      ed25519Reason: verification.ed25519Reason,
      mirrors,
      lastChecked: checkRemote ? 'Just now' : mergedRelease.fromCache ? 'Cached (ETag)' : 'Local manifest',
      changelog: mergedRelease.releaseNotes || `Running Control Server v${APP_VERSION} (${APP_VERSION_LABEL})`,
      downloadUrl: mirrors.github,
    },
  ];

  for (const m of ollamaModels) {
    const sizeGb = m.size ? `${(m.size / 1024 ** 3).toFixed(1)} GB` : 'Local Ollama';
    components.push({
      id: m.name,
      name: `Ollama Local Model: ${m.name}`,
      category: 'ai_model' as const,
      engineType: 'ai_engine' as const,
      currentVersion: 'installed',
      latestVersion: 'installed',
      status: 'up_to_date' as const,
      size: sizeGb,
      lastChecked: 'Just now',
      changelog: 'Installed in local Ollama daemon (127.0.0.1:11434).',
      downloadUrl: undefined,
    });
  }

  return {
    components,
    ollamaCount: ollamaModels.length,
    remoteCheckError: mergedRelease.remoteCheckError,
    agentTelemetry,
    latestRelease: {
      tag: latestTag,
      source: mergedRelease.source,
      channel: mergedRelease.versionMeta.channel,
      verification,
      mirrors,
      manifest: latestManifest,
      releaseNotes: mergedRelease.releaseNotes,
    },
  };
}

app.get('/api/update/status', requireControlAuth, async (_req: Request, res: Response) => {
  try {
    const inv = await buildRealUpdateInventory(false);
    return res.json({
      success: true,
      timestamp: new Date().toISOString(),
      nodeVersion: process.version,
      pythonVersion: cachedPythonVersion,
      controlServerVersion: `v${APP_VERSION}`,
      aiModels: aiCompanion.getAllModels().map((m) => m.id),
      agentVersion: inv.agentTelemetry.version ? (inv.agentTelemetry.version.startsWith('v') ? inv.agentTelemetry.version : `v${inv.agentTelemetry.version}`) : null,
      agentReachable: inv.agentTelemetry.reachable,
      agentUpdateState: inv.agentTelemetry.updateState || null,
      latestRelease: inv.latestRelease,
      components: inv.components,
      updatesAvailableCount: inv.components.filter((c) => c.status === 'available').length,
      ollamaConnected: inv.ollamaCount > 0,
      status: 'ready',
    });
  } catch (err: unknown) {
    console.error('[API /api/update/status error]:', err);
    return res.status(500).json({ error: 'Failed to fetch update status' });
  }
});

app.post('/api/update/check', requireControlAuth, async (_req: Request, res: Response) => {
  try {
    const inv = await buildRealUpdateInventory(true);
    return res.json({
      success: true,
      timestamp: new Date().toISOString(),
      checkedComponents: inv.components,
      latestRelease: inv.latestRelease,
      agentReachable: inv.agentTelemetry.reachable,
      agentVersion: inv.agentTelemetry.version,
      remoteCheckError: inv.remoteCheckError,
      systemInfo: {
        nodeVersion: process.version,
        pythonVersion: cachedPythonVersion,
        platform: process.platform,
        arch: process.arch,
      },
    });
  } catch (err: unknown) {
    console.error('[API /api/update/check error]:', err);
    return res.status(500).json({ error: 'Check failed' });
  }
});

async function dispatchHostAgentSelfUpdate(
  targetHost: string,
  port: number,
  payload: Record<string, unknown>,
  timeoutMs = 20_000
): Promise<{ ok: boolean; status?: string; message?: string; updateState?: Record<string, any>; error?: string; unsupported?: boolean }> {
  const cfg = await loadDaemonConfig();
  const secret = await getControlSecret();
  const isLocalTarget = targetHost === '127.0.0.1' || targetHost === 'localhost' || targetHost === '::1';
  const useTls = isLocalTarget ? Boolean(cfg.require_tls) : undefined;
  const tlsFingerprint = isLocalTarget ? readLocalTlsCertFingerprint(getAppDataDir()) : undefined;
  const reqId = `upd-apply-${Date.now()}`;

  return runEncryptedAgentRpc<{
    ok: boolean;
    status?: string;
    message?: string;
    updateState?: Record<string, any>;
    error?: string;
    unsupported?: boolean;
  }>({
    targetHost,
    port,
    secret,
    useTls,
    tlsFingerprint,
    timeoutMs,
    probeTimeoutMs: 500,
    closeReason: 'Agent update dispatch complete',
    probeTcpPort: probeTcpPortWithRtt,
    onInvalidHost: (error) => ({ ok: false, error }),
    onOffline: (wsHost, safePort) => ({
      ok: false,
      error: `Host Agent is offline at ${wsHost}:${safePort}. Start AI_NetController_HostAgent first.`,
    }),
    onError: (error) => ({ ok: false, error }),
    onTimeout: () => ({ ok: false, error: 'Timed out waiting for Host Agent update acknowledgment.' }),
    onCloseBeforeFinish: (code, reason) => ({
      ok: false,
      error: reason || `Host Agent closed connection during update handshake (code ${code})`,
    }),
    onVaultReady: (sendEncrypted) => {
      // OP_UPDATE_TRIGGER (0x11): canonical { action: "apply", manifest_url, sig_url, manifest, signature_b64, req_id }
      sendEncrypted(0x11, Buffer.from(JSON.stringify({ ...payload, action: 'apply', req_id: reqId }), 'utf-8'));
    },
    onDecryptedFrame: (opcode, framePayload, finish) => {
      try {
        const text = Buffer.from(framePayload).toString('utf-8');
        if (opcode === 0xee) {
          const errMsg = text || 'Host Agent rejected update command';
          if (/unknown opcode/i.test(errMsg)) {
            finish({ ok: false, unsupported: true, error: errMsg });
          } else {
            finish({ ok: false, error: errMsg });
          }
          return;
        }
        if (opcode === 0x11 || opcode === 0x0f) {
          const parsed = JSON.parse(text) as Record<string, any>;
          if (parsed.req_id && parsed.req_id !== reqId) return;
          const ev = String(parsed.event || '').toUpperCase();
          if (ev === 'UPDATE_ERROR' || (!parsed.ok && parsed.error)) {
            finish({
              ok: false,
              error: String(parsed.error || 'Host Agent rejected update'),
              updateState: parsed.update_state || parsed.updateState,
            });
            return;
          }
          if (ev === 'UPDATE_APPLYING') {
            finish({
              ok: true,
              status: 'applying',
              message: `Host Agent applying ${parsed.version || ''} (relaunch exit code ${parsed.exit_code ?? 42})`,
              updateState: {
                state: 'PENDING_VERIFY',
                pendingVersion: parsed.version,
              },
            });
            return;
          }
          if (ev === 'UPDATE_UP_TO_DATE') {
            finish({
              ok: true,
              status: 'up_to_date',
              message: `Host Agent is already up to date (${parsed.current_version || ''})`,
            });
            return;
          }
          finish({
            ok: Boolean(parsed.ok),
            status: parsed.status ? String(parsed.status) : 'applying',
            message: parsed.message ? String(parsed.message) : undefined,
            updateState: parsed.update_state || parsed.updateState,
            error: parsed.error ? String(parsed.error) : undefined,
          });
        }
      } catch {
        finish({ ok: false, error: 'Malformed update response from Host Agent' });
      }
    },
  });
}

app.post('/api/update/execute', requireControlAuth, async (req: Request, res: Response) => {
  const start = Date.now();
  const { componentId, targetIp: rawTargetIp, hostPort, force } = req.body || {};
  const target = String(componentId || 'ALL').trim();
  const logs: string[] = [];

  try {
    if (target !== 'ALL' && target !== 'cst-host-agent' && target !== 'control-server') {
      if (!/^[a-zA-Z0-9._:/-]{1,128}$/.test(target) || target.includes('..')) {
        return res.status(400).json({ success: false, error: 'Invalid model/component identifier', logs });
      }
      const ollamaBase = getValidatedOllamaBase();
      if (!ollamaBase) {
        return res.status(400).json({
          success: false,
          error: 'Configured Ollama endpoint is not a permitted localhost or private LAN address.',
          logs,
        });
      }
      // Pull real Ollama model tag
      logs.push(`[OLLAMA] Requesting real model pull for "${target}" via ${ollamaBase}/api/pull...`);
      const resp = await fetch(`${ollamaBase}/api/pull`, {
        method: 'POST',
        redirect: 'manual',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ model: target, stream: false }),
        signal: AbortSignal.timeout(60_000),
      });
      if (resp.status >= 300 && resp.status < 400) {
        return res.status(400).json({
          success: false,
          error: 'Ollama redirect rejected (SSRF protection)',
          logs,
        });
      }
      if (!resp.ok) {
        return res.status(502).json({
          success: false,
          error: `Ollama pull failed with HTTP ${resp.status}`,
          logs,
        });
      }
      const pullJson: any = await resp.json();
      logs.push(`[OLLAMA] Status: ${pullJson?.status || 'success'}`);
      const inv = await buildRealUpdateInventory(false);
      return res.json({
        success: true,
        componentId: target,
        updateStatus: 'completed',
        logs,
        components: inv.components,
        durationMs: Date.now() - start,
        timestamp: new Date().toISOString(),
      });
    }

    const merged = await releaseManager.getMergedLatestRelease(true);
    const latestTag = merged.latestTag || `v${APP_VERSION}`;
    const verification = merged.verification;

    if (verification.ed25519Status === 'invalid') {
      logs.push(`[SECURITY] Ed25519 manifest signature INVALID for ${latestTag}: ${verification.ed25519Reason || 'verification failed'}`);
      return res.status(502).json({
        success: false,
        componentId: target,
        updateStatus: 'error',
        error: `Aborted update: Ed25519 manifest signature verification failed for ${latestTag}.`,
        verification,
        logs,
      });
    }

    if (target === 'control-server') {
      const serverBehind = compareSemver(latestTag, APP_VERSION) > 0;
      logs.push(
        serverBehind
          ? `[CONTROL SERVER] Control Server v${APP_VERSION} is behind ${latestTag}. Update via git pull / release archive (manual restart required).`
          : `[CONTROL SERVER] Running Control Server v${APP_VERSION} matches ${latestTag}.`
      );
      const inv = await buildRealUpdateInventory(false);
      return res.status(serverBehind ? 409 : 200).json({
        success: !serverBehind,
        componentId: target,
        updateStatus: serverBehind ? 'manual_required' : 'up_to_date',
        requiresManualUpdate: serverBehind,
        mirrors: merged.mirrors,
        verification,
        error: serverBehind
          ? `Control Server self-update requires pulling ${latestTag} and restarting Node.`
          : undefined,
        logs,
        components: inv.components,
        durationMs: Date.now() - start,
        timestamp: new Date().toISOString(),
      });
    }

    // Real Host Agent update dispatch
    const cfg = await loadDaemonConfig();
    const targetHost = String(rawTargetIp || '127.0.0.1').trim();
    if (!isAllowedAgentTargetIp(targetHost)) {
      return res.status(400).json({
        success: false,
        error: 'Disallowed target Host Agent IP (RFC1918 LAN / loopback only)',
        logs,
      });
    }
    const parsedPort = Number(hostPort);
    const targetPort = Number.isInteger(parsedPort) && parsedPort >= 1 && parsedPort <= 65535
      ? parsedPort
      : Number(cfg.port || 8765);

    const telemetry = await queryLiveAgentTelemetry(targetHost, targetPort, 2200);
    if (!telemetry.reachable) {
      logs.push(`[HOST AGENT] Offline at ${targetHost}:${targetPort} — cannot trigger remote self-update.`);
      const inv = await buildRealUpdateInventory(false);
      return res.status(503).json({
        success: false,
        componentId: target,
        updateStatus: 'offline',
        requiresManualUpdate: true,
        mirrors: merged.mirrors,
        verification,
        error: `Host Agent is offline at ${targetHost}:${targetPort}. Launch it or download ${latestTag} manually.`,
        logs,
        components: inv.components,
        durationMs: Date.now() - start,
        timestamp: new Date().toISOString(),
      });
    }

    const currentAgentVer = telemetry.version ? (telemetry.version.startsWith('v') ? telemetry.version : `v${telemetry.version}`) : null;
    if (!force && currentAgentVer && compareSemver(latestTag, currentAgentVer) <= 0) {
      logs.push(`[VERIFIED] Connected Host Agent (${currentAgentVer}) is already up to date with ${latestTag}.`);
      const inv = await buildRealUpdateInventory(false);
      return res.json({
        success: true,
        componentId: target,
        updateStatus: 'up_to_date',
        agentVersion: currentAgentVer,
        latestTag,
        verification,
        mirrors: merged.mirrors,
        logs,
        components: inv.components,
        durationMs: Date.now() - start,
        timestamp: new Date().toISOString(),
      });
    }

    logs.push(
      `[HOST AGENT] Triggering verified update ${currentAgentVer || 'unknown'} -> ${latestTag} on ${targetHost}:${targetPort} (Ed25519: ${verification.ed25519Status})...`
    );

    const manifestUrl =
      merged.manifest?.mirrors?.github
        ? `${merged.manifest.mirrors.github.replace('/releases/tag/', '/releases/download/')}/RELEASE_MANIFEST.json`
        : undefined;
    const sigUrl = manifestUrl ? `${manifestUrl}.sig` : undefined;

    const rpcRes = await dispatchHostAgentSelfUpdate(targetHost, targetPort, {
      action: 'apply',
      manifest_url: manifestUrl,
      sig_url: sigUrl,
      manifest: merged.manifest,
      signature_b64: merged.signatureRawText ? merged.signatureRawText.trim() : undefined,
    });

    if (!rpcRes.ok) {
      const reason = rpcRes.unsupported
        ? `Connected Host Agent (${currentAgentVer || 'legacy'}) does not support remote self-update RPC; install ${latestTag} manually.`
        : rpcRes.error || 'Host Agent update dispatch failed.';
      logs.push(`[HOST AGENT ERROR] ${reason}`);
      const inv = await buildRealUpdateInventory(false);
      return res.status(rpcRes.unsupported ? 501 : 502).json({
        success: false,
        componentId: target,
        updateStatus: 'error',
        requiresManualUpdate: Boolean(rpcRes.unsupported),
        mirrors: merged.mirrors,
        verification,
        error: reason,
        logs,
        components: inv.components,
        durationMs: Date.now() - start,
        timestamp: new Date().toISOString(),
      });
    }

    logs.push(`[HOST AGENT] ${rpcRes.message || `Update command accepted (status=${rpcRes.status || 'applying'})`}`);
    const inv = await buildRealUpdateInventory(false);
    return res.json({
      success: true,
      componentId: target,
      updateAll: target === 'ALL',
      updateStatus: rpcRes.status || 'applying',
      agentVersion: currentAgentVer,
      latestTag,
      updateState: rpcRes.updateState || null,
      verification,
      mirrors: merged.mirrors,
      logs,
      components: inv.components,
      durationMs: Date.now() - start,
      timestamp: new Date().toISOString(),
    });
  } catch (err: unknown) {
    return res.status(500).json({
      success: false,
      updateStatus: 'error',
      error: err instanceof Error ? err.message : 'Update execution failed',
      logs,
    });
  }
});

app.post('/api/update/ai-analyze', requireControlAuth, async (req: Request, res: Response) => {
  try {
    const { language = 'en', model } = req.body || {};
    const allModels = aiCompanion.getAllModels();
    const requestedModelId = typeof model === 'string' && model.trim() ? resolveSupportedModelId(model) : '';
    const chosenModel =
      (requestedModelId ? allModels.find((m) => m.id === requestedModelId) : undefined) ||
      allModels.find((m) => m.id === 'gemini-2.5-flash' && m.hasApiKey) ||
      allModels.find((m) => m.hasApiKey && !m.isSelfHosted) ||
      allModels.find((m) => m.hasApiKey);

    if (!chosenModel) {
      return res.status(503).json({
        success: false,
        error: 'No AI provider API key or local model is configured for release drift analysis.',
      });
    }

    const inv = await buildRealUpdateInventory(true);
    const prompt =
      language === 'bg'
        ? `Анализирай компонентите на AI NetController v${APP_VERSION} (Node ${process.version}, ${cachedPythonVersion}): ${JSON.stringify(inv.components)}. Дай кратък 3-точков инженерен доклад.`
        : `Analyze these AI NetController v${APP_VERSION} component states (Node ${process.version}, ${cachedPythonVersion}): ${JSON.stringify(inv.components)}. Provide a concise 3-point engineering summary.`;

    const llmRes = await aiCompanion.callLlm({
      modelId: chosenModel.id,
      systemInstruction: 'You are a concise release engineering and security auditor.',
      messages: [{ role: 'user', content: prompt }],
      temperature: 0.2,
    });

    const pendingCount = inv.components.filter((c) => c.status === 'available').length;
    return res.json({
      success: true,
      analysis: llmRes.text || 'No analysis generated.',
      pendingCount,
      securityScore: pendingCount === 0 ? 100 : Math.max(70, 100 - pendingCount * 10),
      modelUsed: llmRes.modelUsed,
      timestamp: new Date().toISOString(),
    });
  } catch (err: unknown) {
    return res.status(503).json({
      error: err instanceof Error ? err.message : 'AI update analysis failed',
    });
  }
});

// =====================================================================
// REAL WAKE-ON-LAN DISPATCH & PERSISTENT SERVER-SIDE SCHEDULER
// =====================================================================
function validateBroadcastIpv4(ipRaw: string): boolean {
  const clean = ipRaw.trim();
  const ipv4Regex = /^(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}$/;
  if (!ipv4Regex.test(clean)) return false;
  if (clean === '255.255.255.255') return true;
  const parts = clean.split('.').map(Number);
  if (parts[0] === 0 || parts[0] === 127 || (parts[0] >= 224 && parts[0] <= 239)) return false;
  if (process.env.ALLOW_WAN_WOL === 'true') return true;
  const [a, b] = parts;
  return a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168);
}

function sendRealWolPacket(mac: string, broadcastIp = '255.255.255.255', port = 9, secureOn = ''): Promise<void> {
  const cleanMac = String(mac).replace(/[^a-fA-F0-9]/g, '');
  if (cleanMac.length !== 12) {
    return Promise.reject(new Error('Invalid MAC address format (must be 12 hex characters)'));
  }
  const cleanSecureOn = secureOn ? String(secureOn).replace(/[^a-fA-F0-9]/g, '') : '';
  if (cleanSecureOn && cleanSecureOn.length !== 12) {
    return Promise.reject(new Error('Invalid SecureOn password format (must be 12 hex characters)'));
  }
  if (!validateBroadcastIpv4(broadcastIp)) {
    return Promise.reject(new Error('Invalid or restricted IPv4 broadcast address'));
  }

  const macBytes = Buffer.from(cleanMac, 'hex');
  const magicPacket = Buffer.alloc(cleanSecureOn ? 108 : 102);
  magicPacket.fill(0xff, 0, 6);
  for (let i = 0; i < 16; i++) {
    macBytes.copy(magicPacket, 6 + i * 6);
  }
  if (cleanSecureOn) {
    Buffer.from(cleanSecureOn, 'hex').copy(magicPacket, 102);
  }

  return new Promise((resolve, reject) => {
    const client = dgram.createSocket('udp4');
    let settled = false;
    const finish = (err?: Error) => {
      if (settled) return;
      settled = true;
      clearTimeout(timeout);
      try {
        client.close();
      } catch {}
      if (err) reject(err);
      else resolve();
    };

    const timeout = setTimeout(() => {
      finish(new Error('UDP Wake-on-LAN socket send timed out'));
    }, 3000);

    client.on('error', (err) => finish(err));
    client.bind(0, () => {
      try {
        client.setBroadcast(true);
        client.send(magicPacket, 0, magicPacket.length, port, broadcastIp, (err) => {
          finish(err || undefined);
        });
      } catch (err: any) {
        finish(err);
      }
    });
  });
}

app.post('/api/wol', requireControlAuth, async (req: Request, res: Response) => {
  try {
    const { mac, broadcastIp = '255.255.255.255', port = 9, secureOn = '' } = req.body || {};
    if (!mac) {
      return res.status(400).json({ error: 'MAC address is required' });
    }
    const targetPort = Number(port);
    if (!Number.isInteger(targetPort) || targetPort < 1 || targetPort > 65535) {
      return res.status(400).json({ error: 'Invalid UDP port (must be 1-65535)' });
    }

    await sendRealWolPacket(String(mac), String(broadcastIp).trim(), targetPort, String(secureOn || ''));
    addServerLog('INFO', `Dispatched UDP WoL Magic Packet to ${mac} via ${broadcastIp}:${targetPort}`);
    return res.json({
      success: true,
      mac,
      broadcastIp: String(broadcastIp).trim(),
      port: targetPort,
      timestamp: new Date().toISOString(),
    });
  } catch (err: any) {
    const msg = err?.message || 'Failed to dispatch Wake-on-LAN packet';
    const isClientErr = /Invalid|required/i.test(msg);
    return res.status(isClientErr ? 400 : 500).json({ error: msg });
  }
});

interface PersistedWolSchedule {
  id: string;
  name: string;
  time: string;
  days: string[];
  targetType: 'single' | 'all' | 'tag' | 'selected';
  targetHostId?: string;
  mac?: string;
  targetMacs?: string[];
  secureOn?: string;
  broadcastIp?: string;
  port?: number;
  enabled: boolean;
}

let cachedWolSchedules: { exists: boolean; mtimeMs: number; size: number; data: PersistedWolSchedule[] } | null = null;

function readPersistedWolSchedules(): PersistedWolSchedule[] {
  try {
    const p = getWolSchedulesPath();
    let exists = false;
    let mtimeMs = 0;
    let size = 0;
    try {
      const st = fs.statSync(p);
      exists = true;
      mtimeMs = st.mtimeMs;
      size = st.size;
    } catch {
      exists = false;
    }
    if (
      cachedWolSchedules &&
      cachedWolSchedules.exists === exists &&
      cachedWolSchedules.mtimeMs === mtimeMs &&
      cachedWolSchedules.size === size
    ) {
      return cachedWolSchedules.data;
    }
    if (!exists) {
      cachedWolSchedules = { exists: false, mtimeMs: 0, size: 0, data: [] };
      return [];
    }
    const parsed = JSON.parse(fs.readFileSync(p, 'utf-8'));
    const list = Array.isArray(parsed) ? parsed : [];
    cachedWolSchedules = { exists, mtimeMs, size, data: list };
    return list;
  } catch {
    return [];
  }
}

function writePersistedWolSchedules(list: PersistedWolSchedule[]): void {
  const p = getWolSchedulesPath();
  writeJsonFileAtomic(p, list);
  try {
    const st = fs.statSync(p);
    cachedWolSchedules = { exists: true, mtimeMs: st.mtimeMs, size: st.size, data: list };
  } catch {
    cachedWolSchedules = null;
  }
}

const firedScheduleMinuteKey = new Map<string, string>();
const WEEKDAY_KEYS = ['sun', 'mon', 'tue', 'wed', 'thu', 'fri', 'sat'];
let wolSchedulerRunning = false;

const wolSchedulerInterval = setInterval(async () => {
  if (wolSchedulerRunning) return;
  wolSchedulerRunning = true;
  try {
    const schedules = readPersistedWolSchedules();
    if (schedules.length === 0) return;
    const now = new Date();
    const hhmm = `${String(now.getHours()).padStart(2, '0')}:${String(now.getMinutes()).padStart(2, '0')}`;
    const dayKey = WEEKDAY_KEYS[now.getDay()];
    const minuteStamp = `${now.toDateString()} ${hhmm}`;

    if (firedScheduleMinuteKey.size > 200) {
      for (const [k, v] of firedScheduleMinuteKey.entries()) {
        if (v !== minuteStamp) firedScheduleMinuteKey.delete(k);
      }
    }

    for (const sched of schedules) {
      if (!sched.enabled || sched.time !== hhmm) continue;
      const normalizedDays = Array.isArray(sched.days)
        ? sched.days.map((d) => String(d).trim().toLowerCase().slice(0, 3))
        : [];
      if (normalizedDays.length > 0 && !normalizedDays.includes(dayKey)) continue;
      if (firedScheduleMinuteKey.get(sched.id) === minuteStamp) continue;

      const rawList: unknown[] = [
        ...(Array.isArray(sched.targetMacs) ? sched.targetMacs : []),
        ...(sched.mac ? [sched.mac] : []),
        ...((sched as any).targetMac ? [(sched as any).targetMac] : []),
      ];
      const macTargets = Array.from(
        new Set(
          rawList
            .map((m) => (typeof m === 'string' ? m.trim() : typeof m === 'object' && m !== null ? String((m as any).mac || '').trim() : ''))
            .filter((m) => m.replace(/[^a-fA-F0-9]/g, '').length === 12)
        )
      );
      if (macTargets.length === 0) continue;

      firedScheduleMinuteKey.set(sched.id, minuteStamp);
      const broadcastIp = sched.broadcastIp && validateBroadcastIpv4(sched.broadcastIp) ? sched.broadcastIp : '255.255.255.255';
      const rawPort = Number(sched.port || 9);
      const port = Number.isInteger(rawPort) && rawPort >= 1 && rawPort <= 65535 ? rawPort : 9;
      const secureOn = String(sched.secureOn || '');

      for (const targetMac of macTargets) {
        try {
          await sendRealWolPacket(targetMac, broadcastIp, port, secureOn);
          addServerLog('INFO', `[WoL Scheduler] Triggered scheduled wake "${sched.name}" (${targetMac}) at ${hhmm}`);
        } catch (err: any) {
          addServerLog('WARN', `[WoL Scheduler] Failed scheduled wake "${sched.name}" (${targetMac}): ${err?.message}`);
        }
      }
    }
  } catch (err: any) {
    addServerLog('WARN', `[WoL Scheduler] Tick error: ${err?.message || 'Unknown error'}`);
  } finally {
    wolSchedulerRunning = false;
  }
}, 20_000);
wolSchedulerInterval.unref();

app.get('/api/wol/schedules', requireControlAuth, (_req: Request, res: Response) => {
  return res.json({ success: true, schedules: readPersistedWolSchedules() });
});

app.post('/api/wol/schedules', requireControlAuth, (req: Request, res: Response) => {
  const list = Array.isArray(req.body?.schedules) ? req.body.schedules : null;
  if (!list) {
    return res.status(400).json({ error: 'schedules array is required' });
  }
  const sanitized = list.slice(0, 50).map((item: any) => {
    const rawPort = Number(item?.port ?? 9);
    const safePort = Number.isInteger(rawPort) && rawPort >= 1 && rawPort <= 65535 ? rawPort : 9;
    const safeBroadcast =
      typeof item?.broadcastIp === 'string' && validateBroadcastIpv4(item.broadcastIp)
        ? item.broadcastIp.trim()
        : '255.255.255.255';
    const cleanSchedule: Record<string, unknown> = {
      id: String(item?.id || `wol-${crypto.randomBytes(4).toString('hex')}`).slice(0, 64),
      name: String(item?.name || 'Wake Schedule').slice(0, 100),
      time: /^\d{2}:\d{2}$/.test(String(item?.time || '')) ? String(item.time) : '08:00',
      days: Array.isArray(item?.days) ? item.days.map((d: any) => String(d).slice(0, 12)).slice(0, 7) : [],
      targetType: typeof item?.targetType === 'string' ? item.targetType.slice(0, 32) : 'all_lab',
      port: safePort,
      broadcastIp: safeBroadcast,
      enabled: Boolean(item?.enabled),
    };
    if (typeof item?.targetDeviceId === 'string') cleanSchedule.targetDeviceId = item.targetDeviceId.slice(0, 64);
    if (typeof item?.targetHostId === 'string') cleanSchedule.targetHostId = item.targetHostId.slice(0, 64);
    if (typeof item?.targetMac === 'string') cleanSchedule.targetMac = item.targetMac.slice(0, 32);
    if (typeof item?.mac === 'string') cleanSchedule.mac = item.mac.slice(0, 32);
    if (Array.isArray(item?.targetMacs)) {
      cleanSchedule.targetMacs = item.targetMacs
        .filter((m: unknown) => typeof m === 'string')
        .map((m: string) => m.trim().slice(0, 32))
        .slice(0, 64);
    }
    if (typeof item?.targetName === 'string') cleanSchedule.targetName = item.targetName.slice(0, 120);
    if (typeof item?.secureOn === 'string') cleanSchedule.secureOn = item.secureOn.slice(0, 32);
    if (typeof item?.notes === 'string') cleanSchedule.notes = item.notes.slice(0, 300);
    if (typeof item?.lastTriggered === 'string') cleanSchedule.lastTriggered = item.lastTriggered.slice(0, 64);
    if (typeof item?.createdTimestamp === 'number' && Number.isFinite(item.createdTimestamp)) {
      cleanSchedule.createdTimestamp = item.createdTimestamp;
    }
    return cleanSchedule as unknown as PersistedWolSchedule;
  });
  writePersistedWolSchedules(sanitized);
  return res.json({ success: true, schedules: sanitized });
});

app.delete('/api/wol/schedules/:id', requireControlAuth, (req: Request, res: Response) => {
  const id = String(req.params.id || '');
  const next = readPersistedWolSchedules().filter((s) => s.id !== id);
  writePersistedWolSchedules(next);
  return res.json({ success: true, schedules: next });
});

// =====================================================================
// REAL LAN & ARP SUBNET SCANNER (No Fake Hosts, Coalesced Concurrency)
// =====================================================================
type DiscoveredLanHost = {
  id: string;
  name: string;
  ip: string;
  mac: string;
  os: string;
  isOnline: boolean;
  ping: number;
};

let activeLanScanPromise: Promise<DiscoveredLanHost[]> | null = null;

async function performLanHostScan(): Promise<DiscoveredLanHost[]> {
  const snap = await getRealDaemonSnapshot();
  const port = snap.port || 8765;
  const discovered: DiscoveredLanHost[] = [];

  const primaryAdapter = snap.activeAdapters[0] || {
    name: 'Loopback',
    ipv4: snap.localIp,
    mac: '00:00:00:00:00:00',
  };

  const loopbackProbe = await probeTcpPortWithRtt('127.0.0.1', port, 400);
  const lanSelfProbe =
    snap.localIp !== '127.0.0.1' ? await probeTcpPortWithRtt(snap.localIp, port, 400) : { open: false, rttMs: 0 };

  if (loopbackProbe.open || lanSelfProbe.open) {
    const realHostname = snap.hostname || os.hostname() || 'Host-PC';
    const safeId = realHostname.toUpperCase().replace(/[^A-Z0-9_-]/g, '-');
    discovered.push({
      id: safeId,
      name: realHostname,
      ip: snap.localIp !== '127.0.0.1' ? snap.localIp : '127.0.0.1',
      mac: primaryAdapter.mac || '00:00:00:00:00:00',
      os: process.platform === 'win32' ? 'windows' : process.platform === 'darwin' ? 'macos' : 'linux',
      isOnline: true,
      ping: lanSelfProbe.open ? lanSelfProbe.rttMs : loopbackProbe.rttMs,
    });
  }

  const arpStdout = await new Promise<string>((resolve) => {
    execFile(
      'arp',
      ['-a'],
      { timeout: 4000, windowsHide: true, env: createSafeChildEnv() },
      (err, stdout) => resolve(err ? '' : stdout || '')
    );
  });

  if (arpStdout) {
    const ipMacRegex =
      /([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})\s+([0-9a-fA-F]{2}[-:][0-9a-fA-F]{2}[-:][0-9a-fA-F]{2}[-:][0-9a-fA-F]{2}[-:][0-9a-fA-F]{2}[-:][0-9a-fA-F]{2})/i;
    const seenIps = new Set<string>(['127.0.0.1', snap.localIp]);
    const candidates: Array<{ ip: string; mac: string }> = [];

    for (const line of arpStdout.split('\n')) {
      const match = line.match(ipMacRegex);
      if (!match) continue;
      const ip = match[1];
      const mac = match[2].replace(/-/g, ':').toUpperCase();
      if (seenIps.has(ip) || ip.endsWith('.255') || !isAllowedAgentTargetIp(ip)) continue;
      if (mac === 'FF:FF:FF:FF:FF:FF') continue;
      seenIps.add(ip);
      candidates.push({ ip, mac });
    }

    const reverseDnsWithTimeout = (ip: string, ms: number): Promise<string[]> =>
      new Promise((resolve) => {
        let settled = false;
        const timer = setTimeout(() => {
          if (!settled) {
            settled = true;
            resolve([]);
          }
        }, ms);
        dns
          .reverse(ip)
          .then((names) => {
            if (!settled) {
              settled = true;
              clearTimeout(timer);
              resolve(names);
            }
          })
          .catch(() => {
            if (!settled) {
              settled = true;
              clearTimeout(timer);
              resolve([]);
            }
          });
      });

    const MAX_PROBE_CONCURRENCY = 16;
    let cursor = 0;
    const runProbeWorker = async () => {
      while (cursor < candidates.length) {
        const item = candidates[cursor++];
        if (!item) break;
        const { ip, mac } = item;
        const probe = await probeTcpPortWithRtt(ip, port, 350);
        if (!probe.open) continue;
        let resolvedName = `Peer (${ip})`;
        const names = await reverseDnsWithTimeout(ip, 500);
        if (names && names[0]) resolvedName = names[0];
        discovered.push({
          id: `PC-${ip.replace(/\./g, '-')}`,
          name: resolvedName,
          ip,
          mac,
          os: 'unknown',
          isOnline: true,
          ping: probe.rttMs,
        });
      }
    };

    const workerCount = Math.min(MAX_PROBE_CONCURRENCY, candidates.length);
    await Promise.allSettled(Array.from({ length: workerCount }, () => runProbeWorker()));
  }

  return discovered;
}

app.post('/api/hosts/scan', requireControlAuth, async (_req: Request, res: Response) => {
  try {
    if (!activeLanScanPromise) {
      activeLanScanPromise = performLanHostScan().finally(() => {
        activeLanScanPromise = null;
      });
    }
    const discovered = await activeLanScanPromise;

    return res.json({
      success: true,
      count: discovered.length,
      hosts: discovered,
      timestamp: new Date().toISOString(),
    });
  } catch (err: any) {
    return res.status(500).json({ error: err?.message || 'Failed to scan subnet' });
  }
});

// =====================================================================
// AST COMMAND FIREWALL & SINGLE-USE HITL CONFIRMATION TOKEN GATE
// =====================================================================
export interface CommandInspectionResult {
  allowed: boolean;
  blocked: boolean;
  requiresConfirmation: boolean;
  riskLevel: 'SAFE' | 'HIGH' | 'CRITICAL';
  sanitizedCmd: string;
  reason?: string;
}

export function inspectCommandSecurity(rawCmd: string): CommandInspectionResult {
  if (!rawCmd || typeof rawCmd !== 'string') {
    return {
      allowed: false,
      blocked: true,
      requiresConfirmation: false,
      riskLevel: 'CRITICAL',
      sanitizedCmd: '',
      reason: 'Command string is required and must be non-empty',
    };
  }

  const trimmed = rawCmd.trim();
  if (trimmed.length > 2048 || trimmed.includes('\0')) {
    return {
      allowed: false,
      blocked: true,
      requiresConfirmation: false,
      riskLevel: 'CRITICAL',
      sanitizedCmd: '',
      reason: 'Command rejected: invalid length (>2048 chars) or null byte detected',
    };
  }

  const deobfuscatedCmd = trimmed
    .normalize('NFKC')
    .replace(/[\u200B-\u200D\uFEFF]/g, '')
    .replace(/\^(.)/g, '$1')
    .replace(/`([a-zA-Z0-9])/g, '$1')
    .replace(/(?<=\w)["']+(?=\w)/g, '');

  // Strip POSIX backslash-letter evasion (e.g. `\r\m -rf /`, `r\m`) on non-Windows-path tokens
  const posixDeobfuscatedCmd = deobfuscatedCmd.replace(/(^|\s)([^\s]+)/g, (_m, sp: string, tok: string) => {
    if (/^[a-zA-Z]:\\/.test(tok) || /^\\\\/.test(tok) || /\\(?:windows|system32|syswow64|startup|program files|users)\\/i.test(tok)) {
      return `${sp}${tok}`;
    }
    return `${sp}${tok.replace(/\\([a-zA-Z])/g, '$1')}`;
  });

  const hasEvasionArtifacts = deobfuscatedCmd !== trimmed || posixDeobfuscatedCmd !== deobfuscatedCmd;

  const criticalBlockPatterns = [
    /:\(\)\s*\{\s*:\|:&\s*\}\s*;?\s*:/,
    /\bmkfs(?:\.[a-z0-9]+)?\b/i,
    /\bdd\s+if=/i,
    /\b(?:curl|wget)\b.*\|\s*(?:ba)?sh\b/i,
    /\b(?:nc|ncat|netcat)\b.*-e\b/i,
    /\b(?:powershell|pwsh)(?:\.exe)?\b.*\s-(?:e|en|enc|encodedcommand)\b/i,
    /\b(?:iex|invoke-expression)\b/i,
    /\brm\s+(?:-[rRfF]+|--recursive|--force)(?:\s+(?:-[rRfF]+|--recursive|--force|--no-preserve-root))*\s+(?:\/|\*|~|\$HOME\b)(?:[\s;&|]|$)/i,
    /%[a-zA-Z0-9_]+:~-?\d+,-?\d+%/,
    /\$env:[a-zA-Z0-9_]+/i,
    /![a-zA-Z0-9_]+!/,
    /\$\{IFS\}/i,
    /\b(?:0x[0-9a-f]{8}|0[0-7]{10,})\b/i,
    /\b(?:certutil\s+.*-urlcache|bitsadmin\s+.*\/transfer|mshta\s+https?:|regsvr32\s+.*\/i:https?:|rundll32\s+javascript:)/i,
    /(?:^|\s|\S)(?:\d?>>?|<)(?!=)[^\r\n]*(?:\\windows\\|system32|syswow64|\/etc\/|\/usr\/|\/bin\/|\/sbin\/|\.ssh|\\startup\\)/i,
  ];

  for (const pattern of criticalBlockPatterns) {
    if (pattern.test(deobfuscatedCmd) || pattern.test(posixDeobfuscatedCmd)) {
      return {
        allowed: false,
        blocked: true,
        requiresConfirmation: false,
        riskLevel: 'CRITICAL',
        sanitizedCmd: posixDeobfuscatedCmd,
        reason: 'Command permanently blocked by AI NetController AST Security Firewall',
      };
    }
  }

  const hasInlineExec =
    /\b(?:python|python3|py|node|perl|ruby|php|bash|sh|zsh|powershell|pwsh|cmd)(?:\.exe)?\b[^\r\n]*\s(?:-c|-e|-r|\/c|\/k|-command)\b/i.test(
      posixDeobfuscatedCmd
    );
  const hasPosixBackslashEscape = /(?:^|\s)\\[a-zA-Z]{2,}/.test(trimmed);

  const isHighRisk =
    hasEvasionArtifacts ||
    hasInlineExec ||
    hasPosixBackslashEscape ||
    /\b(?:rmdir|del|rm|format|diskpart|shutdown|reboot|Restart-Computer|Stop-Computer|reg\s+delete|bcdedit|vssadmin)\b/i.test(
      posixDeobfuscatedCmd
    ) ||
    /[;&|`$()<>\r\n]/.test(trimmed);

  if (isHighRisk) {
    return {
      allowed: true,
      blocked: false,
      requiresConfirmation: true,
      riskLevel: 'HIGH',
      sanitizedCmd: trimmed,
      reason: 'High-risk command requires Human-in-the-Loop confirmation token',
    };
  }

  return {
    allowed: true,
    blocked: false,
    requiresConfirmation: false,
    riskLevel: 'SAFE',
    sanitizedCmd: trimmed,
  };
}

const pendingCommandConfirmations = new Map<string, { command: string; targetIp: string; expiresAt: number }>();

function issueConfirmationToken(command: string, targetIp: string): string {
  const now = Date.now();
  if (pendingCommandConfirmations.size >= 500) {
    for (const [k, v] of pendingCommandConfirmations.entries()) {
      if (now >= v.expiresAt) pendingCommandConfirmations.delete(k);
    }
    if (pendingCommandConfirmations.size >= 500) {
      const oldest = pendingCommandConfirmations.keys().next().value;
      if (oldest) pendingCommandConfirmations.delete(oldest);
    }
  }
  const nextConfirmId = crypto.randomBytes(16).toString('hex');
  pendingCommandConfirmations.set(nextConfirmId, {
    command,
    targetIp,
    expiresAt: now + 120_000,
  });
  return nextConfirmId;
}

function consumeConfirmationToken(confirmationId: unknown, command: string, targetIp: string): boolean {
  if (!confirmationId) return false;
  const key = String(confirmationId);
  const pending = pendingCommandConfirmations.get(key);
  if (!pending) return false;
  if (Date.now() >= pending.expiresAt) {
    pendingCommandConfirmations.delete(key);
    return false;
  }
  if (pending.command !== command || pending.targetIp !== targetIp) {
    return false;
  }
  pendingCommandConfirmations.delete(key);
  return true;
}

app.post('/api/command/execute', requireControlAuth, async (req: Request, res: Response) => {
  try {
    const { command, hostId, hostIp, hostPort, confirmationId } = req.body || {};
    const inspection = inspectCommandSecurity(command);

    if (inspection.blocked) {
      return res.status(403).json({
        error: inspection.reason,
        blocked: true,
        riskLevel: inspection.riskLevel,
      });
    }

    const targetIp = String(hostIp || '127.0.0.1').trim();
    if (!isAllowedAgentTargetIp(targetIp)) {
      return res.status(400).json({ error: 'Invalid or disallowed target host IP (LAN/loopback only)' });
    }

    if (inspection.requiresConfirmation) {
      if (!consumeConfirmationToken(confirmationId, inspection.sanitizedCmd, targetIp)) {
        const nextConfirmId = issueConfirmationToken(inspection.sanitizedCmd, targetIp);
        return res.status(403).json({
          error: inspection.reason,
          requiresConfirmation: true,
          confirmationId: nextConfirmId,
          riskLevel: inspection.riskLevel,
        });
      }
    }

    const parsedPort = Number(hostPort);
    const hasExplicitPort = Number.isInteger(parsedPort) && parsedPort >= 1 && parsedPort <= 65535;
    const cfg = await loadDaemonConfig();
    const daemonPort = hasExplicitPort ? parsedPort : Number(cfg.port || 8765);

    // Route execution strictly through the live sandboxed Python Host Agent (never local Node exec)
    const agentExec = await dispatchLiveAgentCommand(
      targetIp,
      daemonPort,
      {
        action: 'EXECUTE_PROMPT',
        command: inspection.sanitizedCmd,
        command_id: `cmd-${Date.now()}`,
      },
      'EXECUTION_RESULT',
      15_000
    );

    if (agentExec.requiresHostApproval) {
      return res.status(403).json({
        success: false,
        requiresHostApproval: true,
        error: agentExec.error || 'Host Agent requires local desktop approval.',
        approval: agentExec.response,
      });
    }

    if (agentExec.ok && agentExec.response) {
      return res.json({
        success: agentExec.response.status === 'success',
        output: agentExec.response.output || '',
        durationMs: agentExec.response.execution_time_ms || 0,
        hostId,
        viaAgent: true,
        timestamp: new Date().toISOString(),
      });
    }

    return res.status(503).json({
      success: false,
      error: agentExec.error || 'Target Host Agent daemon is offline',
    });
  } catch (err: any) {
    console.error('[API /api/command/execute error]:', err);
    return res.status(500).json({ error: 'Command execution failed' });
  }
});

// =====================================================================
// REAL PC CONTROL EXECUTION (Routes directly to Python Host Agent)
// =====================================================================
export interface ParsedAiAction {
  id: string;
  type:
    | 'mouse_click'
    | 'mouse_move'
    | 'mouse_double_click'
    | 'mouse_scroll'
    | 'keyboard_type'
    | 'type_text'
    | 'keyboard_hotkey'
    | 'key_combo'
    | 'media_control'
    | 'lock_pc'
    | 'shell_exec'
    | 'terminal_command'
    | 'wol'
    | 'system_update'
    | 'daemon_control'
    | 'screen_capture'
    | 'rescan'
    | 'lab_mode';
  target?: string;
  hostIp?: string;
  x?: number;
  y?: number;
  dy?: number;
  button?: 'left' | 'right' | 'middle';
  text?: string;
  pressEnter?: boolean;
  keys?: string[];
  command?: string;
  componentId?: string;
  rawTag: string;
}

function parseActionDirectives(text: string): ParsedAiAction[] {
  const actions: ParsedAiAction[] = [];
  const tagRegex = /\[ACTION:([A-Z_]+)([^\]]*)\]/gi;
  let match: RegExpExecArray | null;
  let idx = 0;

  const parseAttr = (attrStr: string, key: string): string | undefined => {
    const quoted = new RegExp(`${key}="([^"]*)"`, 'i').exec(attrStr);
    if (quoted) return quoted[1];
    const singleQuoted = new RegExp(`${key}='([^']*)'`, 'i').exec(attrStr);
    if (singleQuoted) return singleQuoted[1];
    const unquoted = new RegExp(`${key}=([^\\s\\]]+)`, 'i').exec(attrStr);
    return unquoted ? unquoted[1] : undefined;
  };

  while ((match = tagRegex.exec(text)) !== null) {
    idx += 1;
    const rawKind = match[1].toUpperCase();
    const attrStr = match[2] || '';
    const target = parseAttr(attrStr, 'target') || 'LOCALHOST';
    const id = `ai-act-${Date.now()}-${idx}`;
    const rawTag = match[0];

    switch (rawKind) {
      case 'MOUSE_CLICK':
        actions.push({
          id,
          type: 'mouse_click',
          target,
          x: Number(parseAttr(attrStr, 'x') ?? 960),
          y: Number(parseAttr(attrStr, 'y') ?? 540),
          button: (parseAttr(attrStr, 'button') as 'left' | 'right' | 'middle') || 'left',
          rawTag,
        });
        break;
      case 'MOUSE_MOVE':
        actions.push({
          id,
          type: 'mouse_move',
          target,
          x: Number(parseAttr(attrStr, 'x') ?? 960),
          y: Number(parseAttr(attrStr, 'y') ?? 540),
          rawTag,
        });
        break;
      case 'MOUSE_DOUBLE_CLICK':
        actions.push({
          id,
          type: 'mouse_double_click',
          target,
          x: Number(parseAttr(attrStr, 'x') ?? 960),
          y: Number(parseAttr(attrStr, 'y') ?? 540),
          rawTag,
        });
        break;
      case 'MOUSE_SCROLL':
        actions.push({
          id,
          type: 'mouse_scroll',
          target,
          dy: Number(parseAttr(attrStr, 'dy') ?? -300),
          rawTag,
        });
        break;
      case 'KEYBOARD_TYPE':
        actions.push({
          id,
          type: 'keyboard_type',
          target,
          text: parseAttr(attrStr, 'text') || '',
          pressEnter: String(parseAttr(attrStr, 'press_enter') || 'true').toLowerCase() !== 'false',
          rawTag,
        });
        break;
      case 'KEYBOARD_HOTKEY': {
        const keysRaw = parseAttr(attrStr, 'keys') || 'ctrl,c';
        actions.push({
          id,
          type: 'keyboard_hotkey',
          target,
          keys: keysRaw.split(',').map((k) => k.trim()).filter(Boolean),
          rawTag,
        });
        break;
      }
      case 'MEDIA_CONTROL':
        actions.push({
          id,
          type: 'media_control',
          target,
          command: parseAttr(attrStr, 'command') || 'play_pause',
          rawTag,
        });
        break;
      case 'SHELL_EXEC':
        actions.push({
          id,
          type: 'shell_exec',
          target,
          command: parseAttr(attrStr, 'command') || 'whoami',
          rawTag,
        });
        break;
      case 'WOL':
        actions.push({ id, type: 'wol', target, rawTag });
        break;
      case 'SYSTEM_UPDATE':
        actions.push({
          id,
          type: 'system_update',
          componentId: parseAttr(attrStr, 'target') || parseAttr(attrStr, 'component') || 'ALL',
          rawTag,
        });
        break;
      case 'DAEMON_CONTROL':
        actions.push({
          id,
          type: 'daemon_control',
          command: parseAttr(attrStr, 'command') || 'diagnostics',
          rawTag,
        });
        break;
      case 'SCREEN_CAPTURE':
        actions.push({ id, type: 'screen_capture', target, rawTag });
        break;
      case 'RESCAN':
        actions.push({ id, type: 'rescan', rawTag });
        break;
      case 'LAB_MODE':
        actions.push({ id, type: 'lab_mode', rawTag });
        break;
    }
  }

  return actions;
}

async function executePcControlAction(
  action: Partial<ParsedAiAction> & {
    type: string;
    mac?: string;
    hostIp?: string;
    hostPort?: number;
    port?: number;
    confirmationId?: string;
  }
) {
  const startTime = Date.now();
  const cfg = await loadDaemonConfig();
  const rawActionPort = Number(action.hostPort ?? action.port);
  const daemonPort =
    Number.isInteger(rawActionPort) && rawActionPort >= 1 && rawActionPort <= 65535
      ? rawActionPort
      : Number(cfg.port || 8765);
  const target = action.target || os.hostname() || 'LOCALHOST';
  const targetIp = String(action.hostIp || '127.0.0.1').trim();
  if (!isAllowedAgentTargetIp(targetIp)) {
    return {
      success: false,
      statusCode: 400,
      actionType: action.type,
      target,
      summary: 'Blocked target IP: only loopback or RFC1918 LAN addresses are permitted.',
      durationMs: Date.now() - startTime,
      timestamp: new Date().toISOString(),
    };
  }

  const isInputAction = [
    'mouse_click',
    'mouse_move',
    'mouse_double_click',
    'mouse_scroll',
    'keyboard_type',
    'type_text',
    'keyboard_hotkey',
    'key_combo',
    'media_control',
    'lock_pc',
  ].includes(action.type);

  if (isInputAction && cfg.view_only_mode) {
    return {
      success: false,
      statusCode: 403,
      actionType: action.type,
      target,
      summary: 'Blocked by Host Daemon View-Only Mode.',
      blockedByViewOnly: true,
      durationMs: Date.now() - startTime,
      timestamp: new Date().toISOString(),
    };
  }

  if (action.type === 'daemon_control') {
    const cmd = String(action.command || 'diagnostics').trim().toLowerCase();
    if (cmd === 'diagnostics') {
      const probe = await probeTcpPortWithRtt('127.0.0.1', daemonPort, 400);
      return {
        success: true,
        statusCode: 200,
        actionType: 'daemon_control',
        target,
        summary: `Host Agent diagnostics: ${probe.open ? `ONLINE (${probe.rttMs}ms)` : 'OFFLINE'} on port ${daemonPort}`,
        output: `Active adapters: ${sampleActiveAdapters().length} | Port ${daemonPort}: ${probe.open ? 'OPEN' : 'CLOSED'}`,
        durationMs: Date.now() - startTime,
        timestamp: new Date().toISOString(),
      };
    }
    if (cmd === 'view_only' || cmd === 'balanced' || cmd === 'zero_trust') {
      await saveDaemonConfigPatch(
        cmd === 'zero_trust'
          ? { security_profile: 'zero_trust', require_hitl_approval: true, auto_ban_intrusion: true, subnet_geofence_only: true, clipboard_sync_allowed: false, view_only_mode: false, require_hmac_auth: true, require_aead: true }
          : cmd === 'view_only'
          ? { security_profile: 'view_only', view_only_mode: true, require_hitl_approval: true, clipboard_sync_allowed: false }
          : { security_profile: 'balanced', view_only_mode: false, require_hitl_approval: true, clipboard_sync_allowed: true, require_hmac_auth: true, require_aead: true }
      );
      return {
        success: true,
        statusCode: 200,
        actionType: 'daemon_control',
        target,
        summary: `Applied Host Daemon security profile: ${cmd.toUpperCase()}`,
        durationMs: Date.now() - startTime,
        timestamp: new Date().toISOString(),
      };
    }
    if (cmd === 'pause' || cmd === 'resume') {
      await saveDaemonConfigPatch({ paused: cmd === 'pause' });
      return {
        success: true,
        statusCode: 200,
        actionType: 'daemon_control',
        target,
        summary: `Host Daemon ${cmd === 'pause' ? 'PAUSED' : 'RESUMED'}`,
        durationMs: Date.now() - startTime,
        timestamp: new Date().toISOString(),
      };
    }
  }

  if (action.type === 'wol') {
    try {
      await sendRealWolPacket(String(action.mac || ''), '255.255.255.255', 9);
      return {
        success: true,
        statusCode: 200,
        actionType: 'wol',
        target,
        opcode: 'UDP:9 (MAGIC_PACKET)',
        summary: `Sent UDP Wake-on-LAN Magic Packet to ${target}`,
        output: `Magic packet broadcast on UDP port 9 for ${action.mac}`,
        durationMs: Date.now() - startTime,
        timestamp: new Date().toISOString(),
      };
    } catch (err: any) {
      return {
        success: false,
        statusCode: 400,
        actionType: 'wol',
        target,
        summary: err?.message || 'Wake-on-LAN failed',
        durationMs: Date.now() - startTime,
        timestamp: new Date().toISOString(),
      };
    }
  }

  if (action.type === 'terminal_command' || action.type === 'shell_exec') {
    const rawCmd = String(action.command || 'whoami').trim();
    const inspection = inspectCommandSecurity(rawCmd);
    if (inspection.blocked) {
      return {
        success: false,
        statusCode: 403,
        blocked: true,
        riskLevel: inspection.riskLevel,
        actionType: 'shell_exec',
        target,
        summary: `Blocked by AST Firewall: "${rawCmd}"`,
        output: inspection.reason,
        durationMs: Date.now() - startTime,
        timestamp: new Date().toISOString(),
      };
    }
    if (inspection.requiresConfirmation) {
      if (!consumeConfirmationToken(action.confirmationId, inspection.sanitizedCmd, targetIp)) {
        const nextConfirmId = issueConfirmationToken(inspection.sanitizedCmd, targetIp);
        return {
          success: false,
          statusCode: 403,
          requiresConfirmation: true,
          confirmationId: nextConfirmId,
          riskLevel: inspection.riskLevel,
          actionType: 'shell_exec',
          target,
          summary: inspection.reason || 'High-risk command requires explicit confirmation',
          output: inspection.reason,
          durationMs: Date.now() - startTime,
          timestamp: new Date().toISOString(),
        };
      }
    }
    const execRes = await dispatchLiveAgentCommand(
      targetIp,
      daemonPort,
      { action: 'EXECUTE_PROMPT', command: inspection.sanitizedCmd, command_id: `ai-${Date.now()}` },
      'EXECUTION_RESULT',
      15_000
    );
    if (execRes.requiresHostApproval) {
      return {
        success: false,
        statusCode: 403,
        requiresHostApproval: true,
        actionType: 'shell_exec',
        target,
        summary: execRes.error || 'Host Agent requires local desktop approval',
        output: execRes.error || '',
        durationMs: Date.now() - startTime,
        timestamp: new Date().toISOString(),
      };
    }
    if (!execRes.ok) {
      return {
        success: false,
        statusCode: 503,
        offline: true,
        actionType: 'shell_exec',
        target,
        summary: execRes.error || 'Host Agent daemon offline',
        durationMs: Date.now() - startTime,
        timestamp: new Date().toISOString(),
      };
    }
    return {
      success: execRes.response?.status === 'success',
      statusCode: 200,
      actionType: 'shell_exec',
      target,
      opcode: '0x04 (SHELL_EXEC)',
      summary: `Executed "${inspection.sanitizedCmd}" on ${target}`,
      output: execRes.response?.output || '',
      durationMs: Date.now() - startTime,
      timestamp: new Date().toISOString(),
    };
  }

  if (isInputAction) {
    let wsInputPayload: Record<string, unknown>;
    if (action.type === 'mouse_click' || action.type === 'mouse_double_click') {
      wsInputPayload = {
        action: 'INPUT_EVENT',
        kind: action.type === 'mouse_double_click' ? 'double_click' : 'click',
        x: Number.isFinite(action.x) ? Number(action.x) : 960,
        y: Number.isFinite(action.y) ? Number(action.y) : 540,
        button: action.button || 'left',
      };
    } else if (action.type === 'mouse_move') {
      wsInputPayload = {
        action: 'INPUT_EVENT',
        kind: 'move_to',
        x: Number.isFinite(action.x) ? Number(action.x) : 960,
        y: Number.isFinite(action.y) ? Number(action.y) : 540,
      };
    } else if (action.type === 'mouse_scroll') {
      wsInputPayload = {
        action: 'INPUT_EVENT',
        kind: 'scroll',
        dy: Number.isFinite(action.dy) ? Number(action.dy) : -300,
      };
    } else if (action.type === 'type_text' || action.type === 'keyboard_type') {
      wsInputPayload = {
        action: 'INPUT_EVENT',
        kind: 'type',
        text: String(action.text || ''),
        press_enter: action.pressEnter !== false,
      };
    } else if (action.type === 'key_combo' || action.type === 'keyboard_hotkey') {
      const rawKeys = (action as any).keys;
      const keys = Array.isArray(rawKeys)
        ? rawKeys
        : String(rawKeys || action.command || 'ctrl,c')
            .split(',')
            .map((k) => k.trim())
            .filter(Boolean);
      wsInputPayload = { action: 'INPUT_EVENT', kind: 'hotkey', keys };
    } else {
      const cmd = action.type === 'lock_pc' ? 'lock_pc' : String(action.command || 'play_pause').toLowerCase();
      wsInputPayload = { action: 'INPUT_EVENT', kind: 'media', command: cmd };
    }

    const sendRes = await dispatchLiveAgentCommand(targetIp, daemonPort, wsInputPayload);
    if (!sendRes.ok) {
      return {
        success: false,
        statusCode: 503,
        offline: true,
        actionType: action.type,
        target,
        summary: sendRes.error || 'Host Agent daemon offline',
        durationMs: Date.now() - startTime,
        timestamp: new Date().toISOString(),
      };
    }

    addServerLog('INFO', `Dispatched real ${action.type} event to Host Agent on ${targetIp}:${daemonPort}`);
    return {
      success: true,
      statusCode: 200,
      actionType: action.type,
      target,
      opcode: '0x08 (LIVE_INPUT)',
      summary: `Delivered ${action.type} event to ${target}`,
      output: `Dispatched to ws://${targetIp}:${daemonPort}`,
      durationMs: Date.now() - startTime,
      timestamp: new Date().toISOString(),
    };
  }

  return {
    success: false,
    statusCode: 400,
    actionType: action.type,
    target,
    summary: `Action "${action.type}" requires direct live channel execution on client`,
    durationMs: Date.now() - startTime,
    timestamp: new Date().toISOString(),
  };
}

app.post('/api/pc-control/execute', requireControlAuth, async (req: Request, res: Response) => {
  try {
    const actionPayload = req.body;
    if (!actionPayload || !actionPayload.type) {
      return res.status(400).json({ error: 'Action type is required' });
    }
    const result = await executePcControlAction(actionPayload);
    return res.status(result.statusCode || 200).json({
      ...result,
      daemon: await getRealDaemonSnapshot(),
    });
  } catch (err: any) {
    return res.status(500).json({ error: err?.message || 'Failed to execute PC control action' });
  }
});

// =====================================================================
// AI COMPANION MULTI-PROVIDER, MEMORY, ROUTINES & MULTI-PC ORCHESTRATOR
// =====================================================================
const aiCompanion = new AiCompanionService({
  rootDir: ROOT_DIR,
  appDataDir: getAppDataDir(),
  getPythonBin,
  getControlSecret,
  loadDaemonConfig,
  inspectCommandSecurity: (cmd: unknown) => inspectCommandSecurity(String(cmd ?? '')),
  sendRealWolPacket: (mac: string, broadcastIp?: string, port?: number) =>
    sendRealWolPacket(mac, broadcastIp, port),
  validateExternalHttpUrl,
  isAllowedAgentTargetIp,
  probeTcpPortWithRtt,
  dispatchLiveAgentCommand,
  addServerLog,
});

app.get('/api/ai/providers', requireControlAuth, (_req: Request, res: Response) => {
  return res.json({
    success: true,
    providers: aiCompanion.getPublicProviders(),
    models: aiCompanion.getAllModels(),
  });
});

app.post('/api/ai/providers/:id', requireControlAuth, async (req: Request, res: Response) => {
  const providerId = String(req.params.id || '').trim().toLowerCase() as AiProviderKind;
  const { apiKey, clearApiKey, endpointUrl, enabled } = req.body || {};
  const result = await aiCompanion.updateProviderConfig(providerId, {
    apiKey: typeof apiKey === 'string' ? apiKey : undefined,
    clearApiKey: Boolean(clearApiKey),
    endpointUrl: typeof endpointUrl === 'string' ? endpointUrl : undefined,
    enabled: typeof enabled === 'boolean' ? enabled : undefined,
  });
  if (!result.ok) {
    return res.status(400).json({ success: false, error: result.error });
  }
  return res.json({
    success: true,
    providers: result.providers,
    models: aiCompanion.getAllModels(),
  });
});

app.post('/api/ai/models/discover', requireControlAuth, async (req: Request, res: Response) => {
  try {
    const { ollamaUrl, lmstudioUrl, llamacppUrl, relayHosts } = req.body || {};
    const out = await aiCompanion.discoverLocalModels({ ollamaUrl, lmstudioUrl, llamacppUrl, relayHosts });
    return res.json({ success: true, ...out });
  } catch (err: any) {
    return res.status(500).json({ success: false, error: err?.message || 'Discovery failed' });
  }
});

app.get('/api/ai/memory', requireControlAuth, (_req: Request, res: Response) => {
  return res.json({
    success: true,
    memory: aiCompanion.readAllMemory(),
  });
});

app.post('/api/ai/memory/:hostId/sync', requireControlAuth, async (req: Request, res: Response) => {
  const hostId = String(req.params.hostId || '').trim();
  if (!isValidMemoryHostId(hostId)) {
    return res.status(400).json({ success: false, error: 'Invalid hostId' });
  }
  const { host, includeApps = true } = req.body || {};
  if (!host?.ip) {
    return res.json({ success: true, synced: false, memory: aiCompanion.getHostMemory(hostId) });
  }
  if (!isAllowedAgentTargetIp(String(host.ip))) {
    return res.status(400).json({ success: false, error: 'Invalid or disallowed target host IP (LAN/loopback only)' });
  }
  const out = await aiCompanion.syncHostMemoryFromAgent({ ...host, id: hostId }, Boolean(includeApps));
  return res.json({ success: true, synced: out.ok, memory: out.memory, apps: out.apps, error: out.error });
});

app.post('/api/ai/memory/:hostId/update', requireControlAuth, async (req: Request, res: Response) => {
  const hostId = String(req.params.hostId || '').trim();
  if (hostId !== '__global__' && !isValidMemoryHostId(hostId)) {
    return res.status(400).json({ success: false, error: 'Invalid hostId' });
  }
  const { host, ...patch } = req.body || {};
  const out = await aiCompanion.updateHostMemoryHybrid(hostId, patch, host);
  return res.json({ success: true, hostId, ...out });
});

app.get('/api/ai/groups', requireControlAuth, (_req: Request, res: Response) => {
  return res.json({ success: true, groups: aiCompanion.getGroups() });
});

app.post('/api/ai/groups', requireControlAuth, (req: Request, res: Response) => {
  const { id, name, hostIds, color } = req.body || {};
  if (!name || !String(name).trim()) {
    return res.status(400).json({ success: false, error: 'Group name is required' });
  }
  return res.json({ success: true, groups: aiCompanion.saveGroup({ id, name, hostIds: Array.isArray(hostIds) ? hostIds : [], color }) });
});

app.delete('/api/ai/groups/:id', requireControlAuth, (req: Request, res: Response) => {
  return res.json({ success: true, groups: aiCompanion.deleteGroup(String(req.params.id || '')) });
});

app.get('/api/ai/routines', requireControlAuth, (_req: Request, res: Response) => {
  return res.json({ success: true, routines: aiCompanion.getRoutines() });
});

app.post('/api/ai/routines', requireControlAuth, (req: Request, res: Response) => {
  const { id, name, description, prompt, defaultScope, targetHostIds, targetGroupId, icon } = req.body || {};
  if (!name || !prompt) {
    return res.status(400).json({ success: false, error: 'Routine name and prompt are required' });
  }
  return res.json({
    success: true,
    routines: aiCompanion.saveRoutine({ id, name, description, prompt, defaultScope, targetHostIds, targetGroupId, icon }),
  });
});

app.delete('/api/ai/routines/:id', requireControlAuth, (req: Request, res: Response) => {
  return res.json({ success: true, routines: aiCompanion.deleteRoutine(String(req.params.id || '')) });
});

app.post('/api/ai/discover-apps', requireControlAuth, async (req: Request, res: Response) => {
  const { host, category } = req.body || {};
  const hostId = String(host?.id || '').trim();
  if (!host?.ip || !isValidMemoryHostId(hostId)) {
    return res.status(400).json({ success: false, error: 'Target host with valid id and IP is required' });
  }
  if (!isAllowedAgentTargetIp(String(host.ip))) {
    return res.status(400).json({ success: false, error: 'Invalid or disallowed target host IP (LAN/loopback only)' });
  }
  const safeHost = { ...host, id: hostId };
  const out = await aiCompanion.executeToolOnTargets({
    tool: 'discover_apps',
    args: { category },
    targets: [safeHost],
    allHosts: [safeHost],
  });
  const mem = aiCompanion.getHostMemory(hostId);
  return res.json({ success: out.results[0]?.status === 'success', result: out.results[0], apps: mem.discoveredApps || [], defaults: mem.defaults });
});

app.post('/api/ai/capture-screen', requireControlAuth, async (req: Request, res: Response) => {
  const { hosts } = req.body || {};
  if (!Array.isArray(hosts) || hosts.length === 0) {
    return res.status(400).json({ success: false, error: 'At least one target host is required' });
  }
  const out = await aiCompanion.executeToolOnTargets({
    tool: 'capture_screen',
    args: {},
    targets: hosts.slice(0, 4),
    allHosts: hosts,
  });
  return res.json({ success: out.capturedImages.length > 0, images: out.capturedImages, results: out.results });
});

app.post('/api/ai/health-audit', requireControlAuth, async (req: Request, res: Response) => {
  const { hosts } = req.body || {};
  if (!Array.isArray(hosts) || hosts.length === 0) {
    return res.status(400).json({ success: false, error: 'At least one target host is required' });
  }
  const out = await aiCompanion.executeToolOnTargets({
    tool: 'host_health',
    args: {},
    targets: hosts,
    allHosts: hosts,
  });
  return res.json({ success: true, results: out.results });
});

app.post('/api/ai/clipboard-relay', requireControlAuth, async (req: Request, res: Response) => {
  const { sourceHost, targetHosts, text } = req.body || {};
  if (!Array.isArray(targetHosts) || targetHosts.length === 0) {
    return res.status(400).json({ success: false, error: 'Target host(s) required' });
  }
  let clipText = typeof text === 'string' ? text : '';
  if (!clipText && sourceHost?.ip) {
    const readOut = await aiCompanion.executeToolOnTargets({
      tool: 'clipboard_read',
      args: {},
      targets: [sourceHost],
      allHosts: [sourceHost],
    });
    if (readOut.results[0]?.status !== 'success') {
      return res.status(502).json({ success: false, error: readOut.results[0]?.summary || 'Failed to read source clipboard' });
    }
    clipText = readOut.results[0]?.output || '';
  }
  const writeOut = await aiCompanion.executeToolOnTargets({
    tool: 'clipboard_write',
    args: { text: clipText },
    targets: targetHosts,
    allHosts: targetHosts,
  });
  return res.json({ success: true, text: clipText, results: writeOut.results });
});

app.post('/api/ai/chat', requireControlAuth, async (req: Request, res: Response) => {
  try {
    const {
      messages,
      model,
      scope = 'single',
      selectedHostIds = [],
      groupId,
      autonomy = 'smart_auto',
      hosts = [],
      language = 'en',
      attachScreenFromTargets = false,
    } = req.body || {};
    if (!Array.isArray(messages) || messages.length === 0) {
      return res.status(400).json({ error: 'messages array is required' });
    }
    const result = await aiCompanion.runAgenticChat({
      messages,
      modelId: String(model || 'gemini-2.5-flash'),
      scope,
      selectedHostIds: Array.isArray(selectedHostIds) ? selectedHostIds : [],
      groupId,
      autonomy,
      hosts: Array.isArray(hosts) ? hosts : [],
      language,
      attachScreenFromTargets: Boolean(attachScreenFromTargets),
    });
    return res.json({ success: true, ...result, timestamp: new Date().toISOString() });
  } catch (err: unknown) {
    console.error('[API /api/ai/chat error]:', err);
    return res.status(503).json({
      success: false,
      error: err instanceof Error ? err.message : 'Failed to generate AI Companion response',
    });
  }
});

app.post('/api/ai/execute-plan', requireControlAuth, async (req: Request, res: Response) => {
  try {
    const { tool, args = {}, targets = [], allHosts = [] } = req.body || {};
    if (!tool || !Array.isArray(targets) || targets.length === 0) {
      return res.status(400).json({ success: false, error: 'tool and non-empty targets are required' });
    }
    const out = await aiCompanion.executeToolOnTargets({
      tool: String(tool),
      args,
      targets,
      allHosts: Array.isArray(allHosts) && allHosts.length > 0 ? allHosts : targets,
      confirmed: true,
    });
    return res.json({ success: true, ...out });
  } catch (err: unknown) {
    return res.status(500).json({ success: false, error: err instanceof Error ? err.message : 'Plan execution failed' });
  }
});

app.post('/api/ai/resolve-choice', requireControlAuth, async (req: Request, res: Response) => {
  try {
    const { host, category = 'browser', app, url, remember = true } = req.body || {};
    const hostId = String(host?.id || '').trim();
    const normalizedCategory = String(category || 'browser').trim().toLowerCase() || 'browser';
    if (!host?.ip || !app?.id || (remember && !isValidMemoryHostId(hostId))) {
      return res.status(400).json({ success: false, error: 'valid host and selected app are required' });
    }
    if (!isAllowedAgentTargetIp(String(host.ip))) {
      return res.status(400).json({ success: false, error: 'Invalid or disallowed target host IP (LAN/loopback only)' });
    }
    const safeHost = { ...host, id: hostId || host.id };
    const out = await aiCompanion.executeToolOnTargets({
      tool: 'launch_app',
      args: {
        category: normalizedCategory,
        app_id: app.id,
        app_name: app.name,
        url,
        remember: Boolean(remember),
      },
      targets: [safeHost],
      allHosts: [safeHost],
      confirmed: true,
    });
    const launched = out.results[0]?.status === 'success';
    let memoryEvent = null;
    if (launched && remember && isValidMemoryHostId(hostId)) {
      // Host Agent already persisted the default during launch_app(remember=true);
      // update local cache without firing a duplicate WebSocket RPC to the host.
      const existingDefault = aiCompanion.getHostMemory(hostId).defaults[normalizedCategory];
      if (existingDefault?.id !== app.id || existingDefault?.name !== app.name) {
        await aiCompanion.updateHostMemoryHybrid(hostId, {
          op: 'set_default',
          category: normalizedCategory,
          app,
        });
      }
      memoryEvent = {
        id: `mem-${Date.now()}`,
        hostId,
        hostName: host.name,
        kind: 'set_default',
        summary: `Remembered default ${normalizedCategory} on ${host.name}: ${app.name} (synced)`,
        undoPayload: { hostId, op: 'clear_default', category: normalizedCategory },
      };
    }
    return res.json({
      success: launched,
      result: out.results[0],
      memoryEvent,
    });
  } catch (err: unknown) {
    return res.status(500).json({ success: false, error: err instanceof Error ? err.message : 'Choice resolution failed' });
  }
});

app.post('/api/ai/wake-and-retry', requireControlAuth, async (req: Request, res: Response) => {
  try {
    const { hosts = [], retryTool, retryArgs = {}, waitOnline = true } = req.body || {};
    if (!Array.isArray(hosts) || hosts.length === 0) {
      return res.status(400).json({ success: false, error: 'hosts array required' });
    }
    const wakeOut = await aiCompanion.executeToolOnTargets({
      tool: 'wol_wake',
      args: { wait_online: Boolean(waitOnline) },
      targets: hosts,
      allHosts: hosts,
      confirmed: true,
    });
    const anyWoke = wakeOut.results.some((r) => r.status === 'success');
    let retryResults: any[] | undefined;
    if (anyWoke && retryTool) {
      const retryOut = await aiCompanion.executeToolOnTargets({
        tool: String(retryTool),
        args: retryArgs,
        targets: hosts,
        allHosts: hosts,
        confirmed: true,
      });
      retryResults = retryOut.results;
    }
    return res.json({
      success: anyWoke,
      wakeResults: wakeOut.results,
      retryResults,
      ...(!anyWoke ? { error: wakeOut.results[0]?.summary || 'Wake-on-LAN failed for all targets' } : {}),
    });
  } catch (err: unknown) {
    return res.status(500).json({ success: false, error: err instanceof Error ? err.message : 'Wake & retry failed' });
  }
});

// =====================================================================
// MULTI-PROVIDER AI CHAT ENDPOINT (Unified via AiCompanionService)
// =====================================================================
app.post('/api/chat', requireControlAuth, async (req: Request, res: Response) => {
  try {
    const { messages, model, role = 'commander', fleetContext, autoExecute = false } = req.body || {};
    if (!Array.isArray(messages) || messages.length === 0) {
      return res.status(400).json({ error: 'messages array is required and must not be empty' });
    }
    const safeMessages = messages.filter(
      (m): m is { role?: unknown; content?: unknown } => Boolean(m && typeof m === 'object')
    );
    if (safeMessages.length === 0) {
      return res.status(400).json({ error: 'messages array must contain valid message objects' });
    }

    const snap = await getRealDaemonSnapshot();
    const primaryHost =
      fleetContext?.selectedTarget ||
      (Array.isArray(fleetContext?.hosts) && fleetContext.hosts[0]?.id) ||
      snap.hostname;

    let systemInstruction = SYSTEM_INSTRUCTIONS[role] || SYSTEM_INSTRUCTIONS.commander;
    if (fleetContext) {
      systemInstruction += `\n\n[LIVE FLEET CONTEXT]:\n- Selected Host: ${primaryHost}\n- Hosts Online: ${fleetContext.hostsOnline || 0}/${fleetContext.hostsTotal || 0}\n- Daemon Status: ${snap.isRunning ? 'ONLINE' : 'OFFLINE'} (${snap.localIp}:${snap.port})`;
      if (isValidMemoryHostId(String(primaryHost))) {
        const memRec = aiCompanion.getHostMemory(String(primaryHost));
        const rules = [
          ...(Array.isArray(memRec.persistent) ? memRec.persistent : []),
          ...(Array.isArray(memRec.session) ? memRec.session : []),
        ].slice(0, 30);
        if (rules.length > 0) {
          systemInstruction += `\n\n[HOST OPERATOR MEMORY RULES FOR ${primaryHost}]:\n${rules.map((r) => `- ${r}`).join('\n')}`;
        }
      }
    }

    const startTime = Date.now();
    const targetModelId = resolveSupportedModelId(model);
    const llmRes = await aiCompanion.callLlm({
      modelId: targetModelId,
      systemInstruction,
      messages: safeMessages.slice(-20).map((m) => ({
        role: m.role === 'model' || m.role === 'assistant' ? 'assistant' : 'user',
        content: String(m.content ?? '').slice(0, 8000),
      })),
      temperature: role === 'diagnostics' ? 0.3 : 0.65,
      fleetHosts: Array.isArray(fleetContext?.hosts) ? fleetContext.hosts : [],
    });

    const reply = llmRes.text || '';
    const actualModelUsed = llmRes.modelUsed || targetModelId;
    const parsedActions = parseActionDirectives(reply);
    const executionResults: Record<string, any> = {};
    if (autoExecute && parsedActions.length > 0) {
      for (const act of parsedActions) {
        if (act.type !== 'rescan' && act.type !== 'lab_mode') {
          const hostObj = Array.isArray(fleetContext?.hosts)
            ? fleetContext.hosts.find((h: any) => h.id === act.target || h.name === act.target)
            : undefined;
          executionResults[act.id] = await executePcControlAction({
            ...act,
            mac: hostObj?.mac,
            hostIp: hostObj?.ip,
          });
        }
      }
    }

    return res.json({
      reply,
      modelUsed: actualModelUsed,
      requestedModel: model || actualModelUsed,
      role,
      actions: parsedActions,
      executionResults,
      durationMs: Date.now() - startTime,
      timestamp: new Date().toISOString(),
    });
  } catch (err: unknown) {
    console.error('[API /api/chat error]:', err);
    return res.status(503).json({
      error: err instanceof Error ? err.message : 'Failed to generate response from AI engine',
      modelUsed: req.body?.model || 'unknown',
    });
  }
});

// JSON 404 Catch-All & JSON error middleware for API routes BEFORE SPA HTML fallback
app.use('/api', (_req: Request, res: Response) => {
  res.status(404).json({ error: 'API endpoint not found' });
});

app.use((err: any, req: Request, res: Response, next: NextFunction) => {
  if (!req.path.startsWith('/api')) {
    return next(err);
  }
  if (res.headersSent) {
    return next(err);
  }
  const status =
    typeof err?.status === 'number' && err.status >= 400 && err.status < 600
      ? err.status
      : typeof err?.statusCode === 'number' && err.statusCode >= 400 && err.statusCode < 600
      ? err.statusCode
      : 500;
  const message =
    err?.type === 'entity.too.large'
      ? 'Request payload exceeds maximum allowed size'
      : err instanceof SyntaxError && status === 400
      ? 'Malformed JSON request payload'
      : err?.message || 'Internal server error';
  return res.status(status).json({ error: message });
});

async function startServer() {
  let viteServer: { close: () => Promise<void> } | null = null;

  if (process.env.NODE_ENV === 'production') {
    app.use(express.static(path.resolve(__dirname, 'dist')));
    app.get('/{*splat}', (_req: Request, res: Response) => {
      res.sendFile(path.resolve(__dirname, 'dist', 'index.html'));
    });
  } else {
    const { createServer: createViteServer } = await import('vite');
    const vite = await createViteServer({
      root: __dirname,
      configFile: path.resolve(__dirname, 'vite.config.ts'),
      server: {
        middlewareMode: true,
        hmr: process.env.DISABLE_HMR === 'true' ? false : undefined,
      },
      appType: 'spa',
    });
    viteServer = vite;
    app.use(vite.middlewares);
  }

  const httpServer = app.listen(PORT, BIND_HOST, () => {
    console.log(
      `[AI NetController Server v${APP_VERSION}] Listening on http://${BIND_HOST}:${PORT} (LAN=${ALLOW_LAN_WEB}, Node=${process.version})`
    );
  });

  httpServer.on('error', (err: NodeJS.ErrnoException) => {
    if (err.code === 'EADDRINUSE') {
      console.error(
        `[AI NetController Server] Port ${PORT} on ${BIND_HOST} is already in use. Set PORT=<port> or stop the existing process.`
      );
    } else {
      console.error('[AI NetController Server Error]:', err);
    }
    process.exit(1);
  });

  let shuttingDown = false;
  const shutdown = (signal: string) => {
    if (shuttingDown) return;
    shuttingDown = true;
    clearInterval(rateLimitCleanupInterval);
    clearInterval(sessionCleanupInterval);
    clearInterval(wolSchedulerInterval);
    const forceExitTimer = setTimeout(() => process.exit(0), 3000);
    forceExitTimer.unref();
    httpServer.close(async () => {
      try {
        await viteServer?.close();
      } catch {
        // ignore vite close errors during shutdown
      }
      clearTimeout(forceExitTimer);
      console.log(`[AI NetController Server] Clean shutdown complete (${signal}).`);
      process.exit(0);
    });
  };

  process.once('SIGINT', () => shutdown('SIGINT'));
  process.once('SIGTERM', () => shutdown('SIGTERM'));
}

const isMainModule = (() => {
  try {
    if (!process.argv[1]) return false;
    return path.resolve(process.argv[1]) === path.resolve(__filename);
  } catch {
    return false;
  }
})();

if (isMainModule) {
  startServer().catch((err) => {
    console.error('[Server Start Failure]:', err);
    process.exit(1);
  });
}
