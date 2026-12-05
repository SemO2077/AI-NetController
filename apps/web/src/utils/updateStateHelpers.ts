import { compareSemver } from './semver';

export type ComponentCategory = 'ai_model' | 'core_system' | 'security_rule' | 'network_engine';
export type EngineType = 'ai_engine' | 'host_daemon';
export type ComponentStatus =
  | 'up_to_date'
  | 'available'
  | 'checking'
  | 'updating'
  | 'applying'
  | 'offline'
  | 'unknown'
  | 'completed'
  | 'error';
export type DriftSeverity = 'none' | 'minor' | 'moderate' | 'critical';

export interface UpdateVerificationInfo {
  ed25519Status: 'verified' | 'unverified_no_key' | 'unverified_no_sig' | 'invalid';
  ed25519Reason?: string;
  sha256ValidCount: number;
  sha256TotalCount: number;
  sigPresent: boolean;
}

export interface UpdateMirrorsInfo {
  github?: string;
  gitlab?: string;
  local?: string;
}

export interface HostAgentUpdateState {
  state?: string;
  pendingVersion?: string;
  currentVersion?: string;
  previousVersion?: string;
  bootAttempts?: number;
  rolledBack?: boolean;
  rollbackReason?: string;
  lastError?: string;
  progressPercent?: number;
}

export interface UpdatableComponent {
  id: string;
  name: string;
  category: ComponentCategory;
  engineType: EngineType;
  currentVersion: string;
  latestVersion: string;
  description: string;
  size: string;
  status: ComponentStatus;
  progress: number;
  driftSeverity: DriftSeverity;
  driftDescription: string;
  compatibilityRequirement: string;
  minRequiredDaemonVersion?: string;
  lastCheckedAt?: string;
  releaseNotes?: string;
  sha256?: string | null;
  ed25519Status?: UpdateVerificationInfo['ed25519Status'];
  ed25519Reason?: string;
  mirrors?: UpdateMirrorsInfo;
  downloadUrl?: string;
  agentReachable?: boolean;
  updateState?: HostAgentUpdateState | null;
}

function mapServerStatus(rawStatus: unknown, currentVer: string, latestVer: string): ComponentStatus {
  if (rawStatus === 'offline') return 'offline';
  if (rawStatus === 'unknown') return 'unknown';
  if (rawStatus === 'applying' || rawStatus === 'staged' || rawStatus === 'restarting') return 'applying';
  if (rawStatus === 'error') return 'error';
  if (rawStatus === 'up_to_date') return 'up_to_date';
  if (rawStatus === 'available') return 'available';
  if (currentVer && latestVer && compareSemver(latestVer, currentVer) > 0) {
    return 'available';
  }
  return 'up_to_date';
}

export function reconcileUpdateComponentsFromServer(
  prev: UpdatableComponent[],
  serverComponents: any[],
  checkedAt?: string
): UpdatableComponent[] {
  if (!Array.isArray(serverComponents) || serverComponents.length === 0) {
    return prev;
  }

  return serverComponents.map((s: any) => {
    const existing = prev.find((p) => p.id === s.id);
    const currentVersion = String(s.currentVersion || existing?.currentVersion || 'unknown');
    const latestVersion = String(s.latestVersion || existing?.latestVersion || currentVersion);
    const status = mapServerStatus(s.status, currentVersion, latestVersion);
    const isUpToDate = status === 'up_to_date';

    let driftDescription = 'Synchronized';
    if (status === 'offline') driftDescription = 'Host Agent offline (start daemon to inspect live version)';
    else if (status === 'unknown') driftDescription = 'Connected Host Agent did not report a version yet';
    else if (status === 'available') driftDescription = `Update available (${currentVersion} -> ${latestVersion})`;
    else if (status === 'applying') driftDescription = `Staged / applying update to ${latestVersion}`;

    return {
      id: String(s.id),
      name: String(s.name || existing?.name || s.id),
      category: (s.category === 'agent' ? 'ai_model' : s.category || existing?.category || 'core_system') as ComponentCategory,
      engineType: ((s.category === 'ai_model' || s.engineType === 'ai_engine') ? 'ai_engine' : 'host_daemon') as EngineType,
      currentVersion,
      latestVersion,
      description: String(
        s.description ||
          existing?.description ||
          (s.id === 'cst-host-agent'
            ? 'Live connected Windows Host Agent daemon (Binary AEAD WebSocket + A/B Self-Updater)'
            : s.id === 'control-server'
            ? 'Local Node Control Server & Web Console SPA'
            : 'Runtime component verified by Control Server')
      ),
      size: String(s.size || existing?.size || '—'),
      status,
      progress: isUpToDate ? 100 : status === 'applying' ? Number(s.updateState?.progressPercent ?? 65) : 0,
      driftSeverity: status === 'available' ? 'moderate' : 'none',
      driftDescription,
      compatibilityRequirement: s.minCompatibleAgent
        ? `Min compatible Host Agent: v${String(s.minCompatibleAgent).replace(/^v/i, '')}`
        : existing?.compatibilityRequirement || 'Verified via RELEASE_MANIFEST.json',
      minRequiredDaemonVersion: s.minCompatibleAgent ? `v${String(s.minCompatibleAgent).replace(/^v/i, '')}` : undefined,
      lastCheckedAt: checkedAt || String(s.lastChecked || existing?.lastCheckedAt || 'Just now'),
      releaseNotes: typeof s.changelog === 'string' ? s.changelog : existing?.releaseNotes,
      sha256: s.sha256 ?? existing?.sha256 ?? null,
      ed25519Status: s.ed25519Status ?? existing?.ed25519Status,
      ed25519Reason: s.ed25519Reason ?? existing?.ed25519Reason,
      mirrors: s.mirrors ?? existing?.mirrors,
      downloadUrl: s.downloadUrl ?? existing?.downloadUrl,
      agentReachable: typeof s.agentReachable === 'boolean' ? s.agentReachable : existing?.agentReachable,
      updateState: s.updateState ?? existing?.updateState ?? null,
    };
  });
}

export function applyUpdateExecutionOutcome(
  components: UpdatableComponent[],
  targetId: string,
  outcome: {
    ok: boolean;
    updateStatus?: string;
    serverComponents?: any[];
    error?: string;
    updateState?: HostAgentUpdateState | null;
  }
): UpdatableComponent[] {
  const base =
    Array.isArray(outcome.serverComponents) && outcome.serverComponents.length > 0
      ? reconcileUpdateComponentsFromServer(components, outcome.serverComponents)
      : components;

  return base.map((c) => {
    if (c.id !== targetId) return c;
    if (!outcome.ok) {
      return {
        ...c,
        status: 'error',
        progress: 0,
        driftDescription: outcome.error || 'Update failed — see audit log',
        updateState: outcome.updateState ?? c.updateState,
      };
    }

    const st = outcome.updateStatus;
    if (st === 'applying' || st === 'staged' || st === 'restarting') {
      // Never mutate currentVersion to latestVersion until the Host Agent actually restarts and reports it!
      return {
        ...c,
        status: 'applying',
        progress: Number(outcome.updateState?.progressPercent ?? 70),
        driftDescription: `Host Agent is applying update to ${c.latestVersion} (awaiting health commit)`,
        updateState: outcome.updateState ?? c.updateState,
      };
    }

    if (st === 'up_to_date') {
      return {
        ...c,
        status: 'up_to_date',
        progress: 100,
        driftSeverity: 'none',
        driftDescription: 'Synchronized',
      };
    }

    if (st === 'completed' && c.category === 'ai_model') {
      // Only Ollama model pulls complete synchronously in-place
      return {
        ...c,
        currentVersion: c.latestVersion,
        status: 'completed',
        progress: 100,
        driftSeverity: 'none',
        driftDescription: 'Model pulled and verified',
      };
    }

    return c;
  });
}
