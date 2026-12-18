import { create } from 'zustand';
import {
  AgentExecutionResponse,
  ApprovalRequiredEvent,
  ClientCommandMessage,
  HeartbeatMetrics,
  HostDevice,
  RiskLevel,
} from '../types';
import { logStore } from './logStore';
import {
  clearScreenFrames,
  isScreenViewerActive,
  publishCodecCaps,
  publishFirstFrameReady,
  publishScreenBitmap,
  publishScreenBitmapTiles,
  publishScreenFrame,
  publishScreenTiles,
  publishStreamDimensions,
  publishStreamStats,
  useScreenStore,
} from './screenStore';
import { useUIStore } from './uiStore';
import { useFleetStore } from './fleetStore';
import {
  buildHostWsUri,
  commandRateLimiter,
  getQuarantinedHosts,
  getStoredAuthToken,
  hostCircuitBreaker,
  inspectCommandSecurity,
  setHostQuarantined,
} from '../services/securityService';

export interface DisplayMonitorInfo {
  id: number;
  index?: number;
  label?: string;
  name?: string;
  width: number;
  height: number;
  primary?: boolean;
}

function resolveInitialWsUrl(): string {
  if (typeof window !== 'undefined') {
    try {
      const saved = localStorage.getItem('cst_ws_url');
      if (saved) return saved;
    } catch {
      // ignore
    }
    const host = window.location.hostname;
    if (host && host !== 'localhost' && host !== '127.0.0.1') {
      return buildHostWsUri(host, 8765);
    }
  }
  return buildHostWsUri('localhost', 8765);
}

export interface WorkerState {
  isConnected: boolean;
  isConnecting: boolean;
  isReconnecting: boolean;
  reconnectAttempt: number;
  lastDisconnectMessage: string | null;
  canvasAttached: boolean;
  isVaultEncrypted: boolean;
  wsUrl: string;
  latency: number | null;
  heartbeatMetrics: HeartbeatMetrics | undefined;
  heartbeatStatus: HeartbeatMetrics['status'];
  isSendingCommand: boolean;
  lastExecutionResult: AgentExecutionResponse | null;
  activeHitlEvent: ApprovalRequiredEvent | null;
  isCapturingScreen: boolean;
  unreachableAlert: { message: string } | null;
  securityAlert: { title: string; reason: string } | null;
  circuitTrippedHosts: string[];
  quarantinedHosts: string[];
  availableDisplays: DisplayMonitorInfo[];
  activeDisplayIndex: number;
  lastHostClipboard: { text: string; updatedAt: number } | null;

  setWsUrl: (url: string) => void;
  connect: (url?: string) => void;
  reconnectNow: () => void;
  disconnect: () => void;
  sendCommand: (cmd: ClientCommandMessage) => void;
  sendInputOpcode: (opcode: number, data: Record<string, any> | string) => boolean;
  sendBinaryInput: (bytes: Uint8Array) => boolean;
  resolveHitl: (commandId: string, decision: 'APPROVED' | 'REJECTED') => void;
  requestScreenRefresh: (
    deviceId: string,
    dimensions?: { width: number; height: number },
    silent?: boolean
  ) => void;
  attachOffscreenCanvas: (canvas: OffscreenCanvas) => void;
  detachOffscreenCanvas: () => void;
  retryH264: () => void;
  sendFrameAckFromMain: (
    seq: number,
    decodeTimeUs: number,
    queueDepth: number,
    droppedDelta?: number
  ) => void;
  captureOffscreenSnapshot: (quality?: number) => Promise<ArrayBuffer | null>;
  panicKillAll: () => void;
  toggleQuarantine: (hostId: string) => void;
  resetHostCircuit: (hostId: string) => void;
  clearUnreachableAlert: () => void;
  clearSecurityAlert: () => void;
}

let activeWorker: Worker | null = null;
const snapshotResolvers = new Map<string, (buf: ArrayBuffer | null) => void>();
let lastThumbnailSyncAt = 0;
let pendingHitlCommand: {
  commandId: string;
  cmd: ClientCommandMessage;
  riskLevel: RiskLevel;
} | null = null;

export const useWorkerStore = create<WorkerState>((set, get) => ({
  isConnected: false,
  isConnecting: false,
  isReconnecting: false,
  reconnectAttempt: 0,
  lastDisconnectMessage: null,
  canvasAttached: false,
  isVaultEncrypted: false,
  wsUrl: resolveInitialWsUrl(),
  latency: null,
  heartbeatMetrics: undefined,
  heartbeatStatus: 'idle',
  isSendingCommand: false,
  lastExecutionResult: null,
  activeHitlEvent: null,
  isCapturingScreen: false,
  unreachableAlert: null,
  securityAlert: null,
  circuitTrippedHosts: [],
  quarantinedHosts: getQuarantinedHosts(),
  availableDisplays: [],
  activeDisplayIndex: 1,
  lastHostClipboard: null,

  setWsUrl: (url) => set((state) => (state.wsUrl === url ? state : { wsUrl: url })),

  connect: (url) => {
    const state = get();
    const targetUrl = url || state.wsUrl;
    if (state.wsUrl !== targetUrl) {
      clearScreenFrames();
      lastThumbnailSyncAt = 0;
    }
    set({ wsUrl: targetUrl, isConnecting: true });
    try {
      localStorage.setItem('cst_ws_url', targetUrl);
    } catch {
      // ignore
    }
    const token = getStoredAuthToken(targetUrl);
    activeWorker?.postMessage({
      type: 'CONNECT',
      payload: { url: targetUrl, token },
    });
  },

  reconnectNow: () => {
    set({ isConnecting: true });
    activeWorker?.postMessage({ type: 'RETRY_NOW' });
  },

  disconnect: () => {
    activeWorker?.postMessage({ type: 'DISCONNECT' });
    clearScreenFrames();
    lastThumbnailSyncAt = 0;
    pendingHitlCommand = null;
    set({
      isConnected: false,
      isConnecting: false,
      isReconnecting: false,
      isSendingCommand: false,
      isCapturingScreen: false,
      isVaultEncrypted: false,
      heartbeatStatus: 'idle',
      activeHitlEvent: null,
      latency: null,
    });
  },

  toggleQuarantine: (hostId) => {
    const isQuarantined = get().quarantinedHosts.includes(hostId);
    const updated = setHostQuarantined(hostId, !isQuarantined);
    set({ quarantinedHosts: updated });
    logStore.addLog(
      'MOBILE_CLIENT',
      hostId,
      !isQuarantined ? 'warn' : 'info',
      !isQuarantined
        ? `Хост ${hostId} е поставен под КАРАНТИНА (мрежова изолация)`
        : `Хост ${hostId} е освободен от карантина`
    );
  },

  resetHostCircuit: (hostId) => {
    hostCircuitBreaker.reset(hostId);
    set((state) =>
      state.circuitTrippedHosts.includes(hostId)
        ? { circuitTrippedHosts: state.circuitTrippedHosts.filter((id) => id !== hostId) }
        : state
    );
    logStore.addLog('MOBILE_CLIENT', hostId, 'info', `Прекъсвачът за ${hostId} бе ръчно нулиран.`);
  },

  panicKillAll: () => {
    set({ isSendingCommand: false, activeHitlEvent: null });
    logStore.addLog(
      'MOBILE_CLIENT',
      'ALL',
      'error',
      '🚨 АВАРИЕН СТОП: Изпратен е Panic Kill сигнал към всички активни агенти!'
    );

    if (get().isConnected) {
      activeWorker?.postMessage({
        type: 'SEND_JSON',
        payload: { action: 'panic_kill_all', timestamp: Date.now() },
      });
    }
  },

  sendCommand: (cmd) => {
    const isBg = useUIStore.getState().language === 'bg';
    const state = get();
    const connectedNow = state.isConnected;

    if (state.quarantinedHosts.includes(cmd.target_id)) {
      set({
        securityAlert: {
          title: isBg ? 'Хост под Карантина' : 'Host Under Quarantine',
          reason: isBg
            ? `Хост ${cmd.target_id} е изолиран от сигурността. Команди са забранени до отмяна на карантината.`
            : `Host ${cmd.target_id} is isolated by security policy. Commands are blocked until quarantine is lifted.`,
        },
      });
      logStore.addLog(
        'MOBILE_CLIENT',
        cmd.target_id,
        'warn',
        isBg ? 'Командата е отказана: Хостът е под активна карантина.' : 'Command denied: Host is under active quarantine.'
      );
      return;
    }

    if (hostCircuitBreaker.isTripped(cmd.target_id)) {
      set({
        securityAlert: {
          title: isBg ? 'Прекъсвачът е Активиран' : 'Circuit Breaker Tripped',
          reason: isBg
            ? `Хост ${cmd.target_id} натрупа поредица от грешки. Нулирайте прекъсвача, преди да изпращате нови команди.`
            : `Host ${cmd.target_id} accumulated consecutive faults. Reset the circuit breaker before sending new commands.`,
        },
      });
      logStore.addLog(
        'MOBILE_CLIENT',
        cmd.target_id,
        'warn',
        isBg ? 'Командата е блокирана от прекъсвача за безопасност.' : 'Command blocked by safety circuit breaker.'
      );
      return;
    }

    const rateCheck = commandRateLimiter.checkLimit(cmd.target_id);
    if (!rateCheck.allowed) {
      const waitSec = Math.ceil(rateCheck.resetMs / 1000);
      set({
        securityAlert: {
          title: isBg ? 'Ограничение на Честотата' : 'Rate Limit Exceeded',
          reason: isBg
            ? `Изчакайте ${waitSec}s преди следваща команда към този хост.`
            : `Please wait ${waitSec}s before sending another command to this host.`,
        },
      });
      logStore.addLog(
        'MOBILE_CLIENT',
        cmd.target_id,
        'warn',
        isBg ? 'Ограничение на честотата: твърде много команди за кратък период.' : 'Rate limit exceeded: too many commands in a short window.'
      );
      return;
    }

    const verdict = inspectCommandSecurity(cmd.prompt);
    if (!verdict.isAllowed) {
      set({
        securityAlert: {
          title: isBg ? 'Командата е Блокирана от Защитата' : 'Command Blocked by Security Gate',
          reason:
            verdict.reason ||
            (isBg ? 'Засечена е забранена злонамерена сигнатура.' : 'Detected prohibited malicious signature.'),
        },
      });
      logStore.addLog(
        'MOBILE_CLIENT',
        cmd.target_id,
        'error',
        isBg
          ? `Блокирана потенциално опасна команда: "${cmd.prompt}" (${verdict.reason})`
          : `Blocked potentially dangerous command: "${cmd.prompt}" (${verdict.reason})`
      );
      return;
    }

    set({ isSendingCommand: true });
    logStore.addLog(
      'MOBILE_CLIENT',
      cmd.target_id,
      'info',
      isBg ? `Команда: "${cmd.prompt}" [Риск: ${verdict.riskLevel}]` : `Command: "${cmd.prompt}" [Risk: ${verdict.riskLevel}]`
    );

    const requiresLocalPreHitlGate =
      !connectedNow &&
      (verdict.requiresHoldConfirmation ||
        verdict.category === 'CRITICAL_DESTRUCTIVE' ||
        (verdict.category === 'HIGH_RISK' && useUIStore.getState().isHitlEnabled));

    if (requiresLocalPreHitlGate) {
      const hitlCmdId = cmd.command_id || `cmd_sec_${Date.now()}`;
      pendingHitlCommand = {
        commandId: hitlCmdId,
        cmd,
        riskLevel: verdict.riskLevel,
      };
      set({
        isSendingCommand: false,
        activeHitlEvent: {
          event: 'APPROVAL_REQUIRED',
          command_id: hitlCmdId,
          risk_level: verdict.riskLevel,
          proposed_command: cmd.prompt,
          explanation: isBg ? `Изисква потвърждение: ${verdict.reason}` : `Confirmation required: ${verdict.reason}`,
          target_id: cmd.target_id,
          timestamp: new Date().toLocaleTimeString(isBg ? 'bg-BG' : 'en-GB', { hour12: false }),
        },
      });
      return;
    }

    if (connectedNow) {
      activeWorker?.postMessage({
        type: 'SEND_JSON',
        payload: {
          action: 'EXECUTE_PROMPT',
          target_id: cmd.target_id,
          command_type: cmd.command_type,
          command_id: cmd.command_id || `cmd_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`,
          prompt: cmd.prompt,
          session_rules: cmd.session_instruction || '',
          request_screenshot: cmd.request_screenshot ?? true,
          risk_verdict: verdict.riskLevel,
        },
      });
    } else {
      set({
        isSendingCommand: false,
        lastExecutionResult: {
          event: 'EXECUTION_RESULT',
          command_id: `cmd_${Date.now()}`,
          target_id: cmd.target_id,
          status: 'failed',
          output: isBg
            ? `Грешка: Няма активна WebSocket връзка с хост агента (${cmd.target_id}). Свържете се първо.`
            : `Error: No active WebSocket connection to host agent (${cmd.target_id}). Connect to the host agent first.`,
          exit_code: -1,
          execution_time_ms: 0,
          timestamp: new Date().toLocaleTimeString(isBg ? 'bg-BG' : 'en-GB', { hour12: false }),
        },
      });
    }
  },

  sendInputOpcode: (opcode, data) => {
    if (!get().isConnected || !activeWorker) {
      return false;
    }
    activeWorker.postMessage({
      type: 'SEND_OPCODE',
      payload: {
        opcode,
        data: typeof data === 'string' ? data : JSON.stringify(data),
      },
    });
    return true;
  },

  sendBinaryInput: (bytes) => {
    if (!get().isConnected || !activeWorker) {
      return false;
    }
    const copy = bytes.slice().buffer;
    activeWorker.postMessage(
      { type: 'SEND_OPCODE_BYTES', payload: { opcode: 0x08, buffer: copy } },
      [copy]
    );
    return true;
  },

  resolveHitl: (commandId, decision) => {
    const prevHitl = get().activeHitlEvent;
    const connectedNow = get().isConnected;
    const pendingLocal = pendingHitlCommand;
    pendingHitlCommand = null;
    set({ activeHitlEvent: null });

    if (pendingLocal && pendingLocal.commandId === commandId) {
      if (decision === 'APPROVED' && connectedNow) {
        set({ isSendingCommand: true });
        activeWorker?.postMessage({
          type: 'SEND_JSON',
          payload: {
            action: 'EXECUTE_PROMPT',
            target_id: pendingLocal.cmd.target_id,
            command_type: pendingLocal.cmd.command_type,
            command_id: commandId,
            prompt: pendingLocal.cmd.prompt,
            session_rules: pendingLocal.cmd.session_instruction || '',
            request_screenshot: pendingLocal.cmd.request_screenshot ?? true,
            risk_verdict: pendingLocal.riskLevel,
            hitl_confirmed: true,
          },
        });
        return;
      }
      set({
        lastExecutionResult: {
          event: 'EXECUTION_RESULT',
          command_id: commandId,
          target_id: pendingLocal.cmd.target_id,
          status: decision === 'APPROVED' ? 'failed' : 'rejected',
          output:
            decision === 'APPROVED'
              ? 'Cannot execute approved command: Host WebSocket is disconnected.'
              : 'Execution denied by operator (HITL Safety Gate).',
          exit_code: -1,
          execution_time_ms: 1,
          timestamp: new Date().toLocaleTimeString('en-GB', { hour12: false }),
        },
      });
      return;
    }

    if (connectedNow) {
      if (decision === 'APPROVED') {
        set({ isSendingCommand: true });
      }
      activeWorker?.postMessage({
        type: 'SEND_JSON',
        payload: {
          action: 'APPROVAL_RESPONSE',
          command_id: commandId,
          approval_id: prevHitl?.approval_id || commandId,
          challenge_nonce: prevHitl?.challenge_nonce,
          command: prevHitl?.proposed_command || '',
          signature: prevHitl?.signature,
          approved: decision === 'APPROVED',
        },
      });
    } else {
      set({
        lastExecutionResult: {
          event: 'EXECUTION_RESULT',
          command_id: commandId,
          target_id: prevHitl?.target_id || useFleetStore.getState().selectedTarget,
          status: decision === 'APPROVED' ? 'failed' : 'rejected',
          output:
            decision === 'APPROVED'
              ? 'Cannot execute approved command: Host WebSocket is disconnected.'
              : 'Execution denied by operator (HITL Safety Gate).',
          exit_code: -1,
          execution_time_ms: 1,
          timestamp: new Date().toLocaleTimeString('en-GB', { hour12: false }),
        },
      });
    }
  },

  requestScreenRefresh: (_deviceId, dimensions, silent = false) => {
    if (get().isConnected) {
      if (!silent && !useScreenStore.getState().screenBase64) {
        set({ isCapturingScreen: true });
      }
      if (dimensions && dimensions.width > 0 && dimensions.height > 0) {
        activeWorker?.postMessage({
          type: 'SEND_OPCODE',
          payload: {
            opcode: 0x0a,
            data: JSON.stringify({
              width: Math.round(dimensions.width),
              height: Math.round(dimensions.height),
            }),
          },
        });
      }
      activeWorker?.postMessage({
        type: 'SEND_OPCODE',
        payload: { opcode: 0xed, data: '{}' },
      });
    } else {
      set({ isCapturingScreen: false });
    }
  },

  attachOffscreenCanvas: (canvas) => {
    set({ canvasAttached: false });
    activeWorker?.postMessage({ type: 'ATTACH_CANVAS', payload: { canvas } }, [canvas]);
  },

  detachOffscreenCanvas: () => {
    set({ canvasAttached: false });
    activeWorker?.postMessage({ type: 'DETACH_CANVAS' });
  },

  retryH264: () => {
    activeWorker?.postMessage({ type: 'RETRY_H264' });
  },

  sendFrameAckFromMain: (seq, decodeTimeUs, queueDepth, droppedDelta = 0) => {
    activeWorker?.postMessage({
      type: 'FRAME_ACK_MAIN',
      payload: { seq, decodeTimeUs, queueDepth, droppedDelta },
    });
  },

  captureOffscreenSnapshot: (quality = 0.92) => {
    const worker = activeWorker;
    if (!worker) return Promise.resolve(null);
    const reqId = `snap_${Date.now()}_${Math.random().toString(36).slice(2, 7)}`;
    return new Promise<ArrayBuffer | null>((resolve) => {
      const timer = setTimeout(() => {
        if (snapshotResolvers.has(reqId)) {
          snapshotResolvers.delete(reqId);
          resolve(null);
        }
      }, 2000);
      snapshotResolvers.set(reqId, (buf) => {
        clearTimeout(timer);
        resolve(buf);
      });
      worker.postMessage({ type: 'CAPTURE_SNAPSHOT', payload: { reqId, quality } });
    });
  },

  clearUnreachableAlert: () => set({ unreachableAlert: null }),
  clearSecurityAlert: () => set({ securityAlert: null }),
}));

export function syncAgentWithHost(hostIdOrDev: string | HostDevice | null | undefined): void {
  if (!hostIdOrDev) return;
  const fleet = useFleetStore.getState();
  const worker = useWorkerStore.getState();
  const targetHost =
    typeof hostIdOrDev === 'string' ? fleet.hostsById[hostIdOrDev] : hostIdOrDev;
  if (targetHost && targetHost.ip && targetHost.ip !== '0.0.0.0') {
    const expectedWs = buildHostWsUri(targetHost.ip, targetHost.port || 8765);
    if (worker.wsUrl !== expectedWs) {
      worker.setWsUrl(expectedWs);
      if (worker.isConnected || worker.isReconnecting) {
        worker.connect(expectedWs);
      }
    }
  }
}

export function selectHostAndSync(hostId: string): void {
  useFleetStore.getState().setSelectedTarget(hostId);
  syncAgentWithHost(hostId);
}

export function selectHostForTerminalAndSync(hostId: string): void {
  useFleetStore.getState().setSelectedTarget(hostId);
  syncAgentWithHost(hostId);
  useUIStore.getState().setActiveTab('terminal');
}

export function viewHostScreenAndConnect(dev: HostDevice): void {
  syncAgentWithHost(dev);
  const worker = useWorkerStore.getState();
  if (dev?.ip && dev.ip !== '0.0.0.0') {
    const expectedWs = buildHostWsUri(dev.ip, dev.port || 8765);
    if (!worker.isConnected && !worker.isConnecting && getStoredAuthToken(expectedWs)) {
      worker.connect(expectedWs);
    }
  }
  useUIStore.getState().openModal('screen', dev);
}

export function addHostAndSync(newHost: HostDevice): void {
  useFleetStore.getState().addCustomHost(newHost);
  syncAgentWithHost(newHost);
}

export function sendQuickSystemCommand(cmd: string, targetOverride?: string): void {
  useWorkerStore.getState().sendCommand({
    target_id: targetOverride || useFleetStore.getState().selectedTarget,
    command_type: 'system_command',
    prompt: cmd,
  });
}

/**
 * Starts the off-main-thread Web Worker and routes incoming messages directly into
 * Zustand leaf stores without triggering root App.tsx re-renders.
 */
export function initWorkerLifecycle(): () => void {
  if (typeof Worker === 'undefined') return () => {};

  const worker = new Worker(new URL('../workers/networkWorker.ts', import.meta.url), {
    type: 'module',
  });
  activeWorker = worker;

  worker.onmessage = (e: MessageEvent) => {
    const { type, data, status, latency: rtt, jitter, history, buffer, attempt, message, encrypted } =
      e.data;
    const targetId = useFleetStore.getState().selectedTarget;

    switch (type) {
      case 'STATUS': {
        if (status === 'connected') {
          useWorkerStore.setState({
            isConnected: true,
            isConnecting: false,
            isReconnecting: false,
            reconnectAttempt: 0,
            lastDisconnectMessage: null,
            isSendingCommand: false,
            isVaultEncrypted: Boolean(encrypted),
            heartbeatStatus: 'healthy',
            unreachableAlert: null,
          });
          logStore.addLog(
            'SYSTEM_MDNS',
            targetId,
            'success',
            'WebSocket връзката е активна и криптографски защитена (AI-NET/3.0-SECURE)'
          );
        } else if (status === 'connecting') {
          useWorkerStore.setState({
            isConnecting: true,
            isReconnecting: false,
            lastDisconnectMessage: null,
            isVaultEncrypted: false,
          });
        } else if (status === 'reconnecting') {
          useWorkerStore.setState({
            isConnected: false,
            isConnecting: false,
            isReconnecting: true,
            reconnectAttempt: Number(attempt || 1),
            isVaultEncrypted: false,
            heartbeatStatus: 'warning',
          });
          logStore.addLog('SYSTEM_MDNS', targetId, 'warn', `Повторно свързване (опит #${attempt || 1})...`);
        } else if (status === 'circuit_open') {
          useWorkerStore.setState({
            isConnected: false,
            isConnecting: false,
            isReconnecting: false,
            isVaultEncrypted: false,
            heartbeatStatus: 'idle',
          });
          logStore.addLog(
            'SYSTEM_MDNS',
            'GATEWAY',
            'info',
            message || 'WebSocket сървърът е в режим на готовност (Lab mode).'
          );
        } else if (status === 'auth_required') {
          const authMsg = message || 'PSK authentication token required before connecting.';
          useWorkerStore.setState({
            isConnected: false,
            isConnecting: false,
            isReconnecting: false,
            isSendingCommand: false,
            isVaultEncrypted: false,
            heartbeatStatus: 'idle',
            securityAlert: {
              title: useUIStore.getState().language === 'bg' ? 'Необходима е автентикация' : 'Authentication Required',
              reason: authMsg,
            },
          });
          logStore.addLog('SYSTEM_MDNS', targetId || 'GATEWAY', 'warn', authMsg);
        } else if (status === 'degraded') {
          useWorkerStore.setState({ heartbeatStatus: 'warning' });
          logStore.addLog('SYSTEM_MDNS', targetId, 'warn', 'Heartbeat забавяне: хостът забави PONG отговора.');
        } else if (status === 'unresponsive' || status === 'timeout') {
          const alertMsg = message || 'WebSocket хостът не отговори в рамките на 8s.';
          useWorkerStore.setState({
            isConnected: false,
            isConnecting: false,
            isReconnecting: false,
            isSendingCommand: false,
            isCapturingScreen: false,
            isVaultEncrypted: false,
            heartbeatStatus: 'idle',
            lastDisconnectMessage: alertMsg,
            unreachableAlert: { message: alertMsg },
          });
          if (targetId) {
            useFleetStore.getState().markHostUnreachable(targetId, alertMsg);
          }
          logStore.addLog('SYSTEM_MDNS', targetId || 'GATEWAY', 'warn', alertMsg);
        } else if (status === 'disconnected') {
          useWorkerStore.setState({
            isConnected: false,
            isConnecting: false,
            isReconnecting: false,
            isSendingCommand: false,
            isCapturingScreen: false,
            isVaultEncrypted: false,
            heartbeatStatus: 'idle',
            lastDisconnectMessage: message || null,
            latency: null,
          });
        } else if (status === 'error') {
          useWorkerStore.setState({
            isConnected: false,
            isConnecting: false,
            isReconnecting: false,
            isSendingCommand: false,
            isCapturingScreen: false,
            isVaultEncrypted: false,
            heartbeatStatus: 'idle',
          });
        }
        break;
      }

      case 'METRICS': {
        const validRtt = typeof rtt === 'number' && Number.isFinite(rtt) ? rtt : null;
        const validHistory = Array.isArray(history)
          ? history.filter((n: unknown): n is number => typeof n === 'number' && Number.isFinite(n))
          : [];
        const samples = validHistory.length ? validHistory : validRtt !== null ? [validRtt] : [0];
        const sum = samples.reduce((a: number, b: number) => a + b, 0);
        useWorkerStore.setState({
          latency: validRtt,
          heartbeatMetrics: {
            currentLatencyMs: validRtt ?? samples[samples.length - 1] ?? 0,
            history: validHistory,
            jitterMs: jitter ?? 0,
            minLatencyMs: Math.min(...samples),
            maxLatencyMs: Math.max(...samples),
            avgLatencyMs: Math.round(sum / samples.length),
            status: (validRtt ?? 0) > 180 ? 'warning' : 'healthy',
          },
        });
        break;
      }

      case 'TELEMETRY': {
        const rawData = data && typeof data === 'object' ? (data as Record<string, unknown>) : {};
        let wsHost: string | undefined;
        let wsPort: number | undefined;
        try {
          const parsedUrl = new URL(useWorkerStore.getState().wsUrl);
          wsHost = parsedUrl.hostname || undefined;
          wsPort = parsedUrl.port ? Number(parsedUrl.port) : undefined;
        } catch {
          // Ignore malformed wsUrl fallback
        }
        useFleetStore.getState().updateHostTelemetry({
          ...rawData,
          targetId: rawData.targetId ?? (targetId || undefined),
          ip: rawData.ip ?? wsHost ?? rawData.local_ip,
          port: rawData.port ?? wsPort,
          ping: rawData.ping ?? useWorkerStore.getState().latency ?? undefined,
        });
        break;
      }

      case 'SCREEN_FRAME': {
        if (buffer) {
          const { seq, width, height, codec, mime, byteOffset, byteLength } = e.data;
          const frameView =
            typeof byteOffset === 'number' && typeof byteLength === 'number'
              ? new Uint8Array(buffer as ArrayBuffer, byteOffset, byteLength)
              : (buffer as ArrayBuffer);
          publishScreenFrame(frameView, {
            seq: Number(seq || 0),
            width: Number(width || 0),
            height: Number(height || 0),
            codec: codec || 'jpeg',
            mime: mime || 'image/jpeg',
          });
          if (!isScreenViewerActive()) {
            const now = typeof performance !== 'undefined' ? performance.now() : Date.now();
            if (now - lastThumbnailSyncAt >= 1000 || !useScreenStore.getState().screenBase64) {
              lastThumbnailSyncAt = now;
              const blob = new Blob([frameView], { type: mime || 'image/jpeg' });
              const url = URL.createObjectURL(blob);
              useScreenStore.getState().setScreenBase64(url);
            }
            if (seq) {
              worker.postMessage({
                type: 'FRAME_ACK_MAIN',
                payload: { seq, decodeTimeUs: 0, queueDepth: 0, droppedDelta: 0, skipStatsCount: true },
              });
            }
          }
          if (useWorkerStore.getState().isCapturingScreen) {
            useWorkerStore.setState({ isCapturingScreen: false });
          }
        }
        break;
      }

      case 'SCREEN_FRAME_TILES': {
        publishScreenTiles(e.data);
        if (useWorkerStore.getState().isCapturingScreen) {
          useWorkerStore.setState({ isCapturingScreen: false });
        }
        break;
      }

      case 'SCREEN_BITMAP_TILES': {
        publishScreenBitmapTiles(e.data);
        if (useWorkerStore.getState().isCapturingScreen) {
          useWorkerStore.setState({ isCapturingScreen: false });
        }
        break;
      }

      case 'SCREEN_BITMAP': {
        if (e.data.bitmap) {
          publishScreenBitmap(e.data);
          if (useWorkerStore.getState().isCapturingScreen) {
            useWorkerStore.setState({ isCapturingScreen: false });
          }
        }
        break;
      }

      case 'STREAM_STATS': {
        if (e.data.stats) {
          publishStreamStats(e.data.stats);
        }
        break;
      }

      case 'STREAM_DIMENSIONS': {
        if (typeof e.data.width === 'number' && typeof e.data.height === 'number') {
          publishStreamDimensions(e.data.width, e.data.height);
        }
        break;
      }

      case 'FIRST_FRAME_READY': {
        publishFirstFrameReady(
          Number(e.data.width || 0),
          Number(e.data.height || 0),
          e.data.codec || 'jpeg'
        );
        if (useWorkerStore.getState().isCapturingScreen) {
          useWorkerStore.setState({ isCapturingScreen: false });
        }
        break;
      }

      case 'CODEC_CAPS': {
        publishCodecCaps({
          h264Supported: Boolean(e.data.h264Supported),
          h264Disabled: Boolean(e.data.h264Disabled),
          webpSupported: Boolean(e.data.webpSupported),
          secureContext: Boolean(e.data.secureContext),
        });
        break;
      }

      case 'CANVAS_ATTACHED': {
        useWorkerStore.setState({ canvasAttached: true });
        break;
      }

      case 'SNAPSHOT_RESULT': {
        const reqId = String(e.data.reqId || '');
        const resolver = snapshotResolvers.get(reqId);
        if (resolver) {
          snapshotResolvers.delete(reqId);
          resolver((e.data.buffer as ArrayBuffer | null) ?? null);
        }
        break;
      }

      case 'JSON_FRAME': {
        if (data.event === 'AUTHENTICATED') {
          useWorkerStore.setState((prev) => ({
            unreachableAlert: null,
            isConnected: true,
            isConnecting: false,
            isReconnecting: false,
            isVaultEncrypted:
              typeof data.encrypted === 'boolean' ? data.encrypted : prev.isVaultEncrypted,
            heartbeatStatus: 'healthy',
          }));
          if (!data.encrypted) {
            worker.postMessage({ type: 'SEND_OPCODE', payload: { opcode: 0x0d, data: '' } });
          }
        } else if (data.event === 'APPROVAL_REQUIRED' || data.event === 'HITL_REQUIRED') {
          useWorkerStore.setState({
            isSendingCommand: false,
            activeHitlEvent: {
              event: 'APPROVAL_REQUIRED',
              command_id: data.command_id || data.approval_id || `cmd_${Date.now()}`,
              approval_id: data.approval_id || data.command_id,
              challenge_nonce: data.challenge_nonce,
              signature: data.signature,
              risk_level: data.risk_level || 'HIGH',
              proposed_command: data.proposed_command || data.command || '',
              explanation: data.explanation || data.reason || 'Operator confirmation required.',
              target_id: data.target_id || targetId,
              timestamp:
                typeof data.timestamp === 'string'
                  ? data.timestamp
                  : new Date().toLocaleTimeString('en-GB', { hour12: false }),
            },
          });
        } else if (data.event === 'DISPLAY_ENUM' && Array.isArray(data.monitors)) {
          useWorkerStore.setState((prev) => ({
            availableDisplays: data.monitors.map((m: any, i: number) => ({
              id: Number(m.index ?? m.id ?? i + 1),
              index: Number(m.index ?? m.id ?? i + 1),
              label: m.label || m.name || `Display ${m.index ?? i + 1}`,
              name: m.label || m.name || `Display ${m.index ?? i + 1}`,
              width: Number(m.width || 1920),
              height: Number(m.height || 1080),
              primary: Boolean(m.primary ?? i === 0),
            })),
            activeDisplayIndex:
              typeof data.active === 'number' ? data.active : prev.activeDisplayIndex,
          }));
        } else if (data.event === 'CLIPBOARD_SYNC' && typeof data.text === 'string') {
          useWorkerStore.setState({
            lastHostClipboard: { text: data.text, updatedAt: Date.now() },
          });
          logStore.addLog(
            'HOST_AGENT',
            data.target_id || targetId,
            'info',
            'Clipboard synchronized from remote host.'
          );
        } else if (data.event === 'LLM_STREAM' && typeof data.chunk === 'string') {
          if (typeof window !== 'undefined') {
            window.dispatchEvent(
              new CustomEvent('ai-netcontroller-llm-chunk', {
                detail: { chunk: data.chunk, seq: data.seq },
              })
            );
          }
        } else if (data.event === 'ERROR') {
          const errMsg = data.error || data.message || 'Host agent rejected request.';
          logStore.addLog('HOST_AGENT', data.target_id || targetId, 'error', errMsg);
          useWorkerStore.setState({
            isSendingCommand: false,
            isCapturingScreen: false,
            lastExecutionResult: {
              event: 'EXECUTION_RESULT',
              command_id: data.command_id || `err_${Date.now()}`,
              target_id: data.target_id || targetId,
              status: 'failed',
              output: errMsg,
              exit_code: -1,
              execution_time_ms: 0,
              timestamp: new Date().toLocaleTimeString('en-GB', { hour12: false }),
            },
          });
        } else if (data.event === 'EXECUTION_RESULT' || data.event === 'SHELL_RESULT') {
          const resolvedTargetId = data.target_id || targetId;
          const normalizedStatus = data.status === 'error' ? 'failed' : data.status || 'success';
          useWorkerStore.setState((prev) => {
            let nextTripped = prev.circuitTrippedHosts;
            if (resolvedTargetId) {
              if (normalizedStatus === 'success') {
                hostCircuitBreaker.recordSuccess(resolvedTargetId);
                if (prev.circuitTrippedHosts.includes(resolvedTargetId)) {
                  nextTripped = prev.circuitTrippedHosts.filter((id) => id !== resolvedTargetId);
                }
              } else if (normalizedStatus === 'failed') {
                if (
                  hostCircuitBreaker.recordFailure(resolvedTargetId) &&
                  !prev.circuitTrippedHosts.includes(resolvedTargetId)
                ) {
                  nextTripped = [...prev.circuitTrippedHosts, resolvedTargetId];
                }
              }
            }
            return {
              isSendingCommand: false,
              circuitTrippedHosts: nextTripped,
              lastExecutionResult: {
                event: 'EXECUTION_RESULT',
                command_id: data.command_id || `cmd_${Date.now()}`,
                target_id: resolvedTargetId,
                status: normalizedStatus,
                output: data.output ?? '',
                exit_code: data.exit_code ?? (normalizedStatus === 'success' ? 0 : 1),
                execution_time_ms: data.execution_time_ms ?? 12,
                timestamp:
                  typeof data.timestamp === 'string'
                    ? data.timestamp
                    : new Date().toLocaleTimeString('en-GB', { hour12: false }),
              },
            };
          });
        }
        break;
      }
    }
  };

  worker.onerror = (err: ErrorEvent) => {
    useWorkerStore.setState({
      isConnected: false,
      isConnecting: false,
      isReconnecting: false,
      isSendingCommand: false,
      isCapturingScreen: false,
      isVaultEncrypted: false,
      heartbeatStatus: 'idle',
    });
    logStore.addLog(
      'SYSTEM_MDNS',
      useFleetStore.getState().selectedTarget || 'GATEWAY',
      'error',
      `Network worker error: ${err.message || 'unexpected failure'}`
    );
  };

  worker.onmessageerror = () => {
    logStore.addLog(
      'SYSTEM_MDNS',
      useFleetStore.getState().selectedTarget || 'GATEWAY',
      'warn',
      'Dropped malformed message from network worker.'
    );
  };

  const handleOnline = () => {
    worker.postMessage({ type: 'NETWORK_ONLINE' });
  };
  const handleVisibilityOrFocus = () => {
    if (typeof document === 'undefined' || !document.hidden) {
      worker.postMessage({ type: 'PAGE_VISIBLE' });
    }
  };

  if (typeof window !== 'undefined') {
    window.addEventListener('online', handleOnline);
    window.addEventListener('focus', handleVisibilityOrFocus);
  }
  if (typeof document !== 'undefined') {
    document.addEventListener('visibilitychange', handleVisibilityOrFocus);
  }

  return () => {
    if (typeof window !== 'undefined') {
      window.removeEventListener('online', handleOnline);
      window.removeEventListener('focus', handleVisibilityOrFocus);
    }
    if (typeof document !== 'undefined') {
      document.removeEventListener('visibilitychange', handleVisibilityOrFocus);
    }
    for (const resolver of snapshotResolvers.values()) {
      resolver(null);
    }
    snapshotResolvers.clear();
    worker.onmessage = null;
    worker.onerror = null;
    worker.onmessageerror = null;
    clearScreenFrames();
    if (activeWorker === worker) {
      activeWorker = null;
    }
    worker.terminate();
  };
}
