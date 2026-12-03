import { useState, useEffect, useRef, useCallback, useMemo } from 'react';
import {
  ApprovalRequiredEvent,
  AgentExecutionResponse,
  ClientCommandMessage,
  HeartbeatMetrics,
  RiskLevel,
} from '../types';
import { logStore } from '../store/logStore';
import {
  publishScreenFrame,
  publishScreenTiles,
  publishScreenBitmap,
  publishStreamStats,
  publishStreamDimensions,
  publishFirstFrameReady,
  publishCodecCaps,
  isScreenViewerActive,
  clearScreenFrames,
  useScreenStore,
} from '../store/screenStore';
import { useUIStore } from '../store/uiStore';
import { triggerHapticFeedback } from '../services/hapticService';
import {
  buildHostWsUri,
  inspectCommandSecurity,
  commandRateLimiter,
  hostCircuitBreaker,
  getStoredAuthToken,
  getQuarantinedHosts,
  setHostQuarantined,
} from '../services/securityService';

interface UseWorkerEngineProps {
  targetId: string;
  onTelemetry: (data: unknown) => void;
  onHostUnreachable: (targetId: string, reason: string) => void;
}

export function useWorkerEngine({
  targetId,
  onTelemetry,
  onHostUnreachable,
}: UseWorkerEngineProps) {
  const [isConnected, setIsConnected] = useState(false);
  const [isConnecting, setIsConnecting] = useState(false);
  const [isReconnecting, setIsReconnecting] = useState(false);
  const [wsUrl, setWsUrl] = useState(() => {
    if (typeof window !== 'undefined') {
      const saved = localStorage.getItem('cst_ws_url');
      if (saved) return saved;
      const host = window.location.hostname;
      if (host && host !== 'localhost' && host !== '127.0.0.1') {
        return buildHostWsUri(host, 8765);
      }
    }
    return buildHostWsUri('localhost', 8765);
  });
  const [latency, setLatency] = useState<number | null>(null);
  const [heartbeatMetrics, setHeartbeatMetrics] = useState<HeartbeatMetrics | undefined>(undefined);
  const [heartbeatStatus, setHeartbeatStatus] = useState<HeartbeatMetrics['status']>('idle');
  const [isSendingCommand, setIsSendingCommand] = useState(false);
  const [lastExecutionResult, setLastExecutionResult] = useState<AgentExecutionResponse | null>(null);
  const [activeHitlEvent, setActiveHitlEvent] = useState<ApprovalRequiredEvent | null>(null);
  const [isCapturingScreen, setIsCapturingScreen] = useState(false);
  const [unreachableAlert, setUnreachableAlert] = useState<{ message: string } | null>(null);
  const [circuitTrippedHosts, setCircuitTrippedHosts] = useState<string[]>([]);
  const [quarantinedHosts, setQuarantinedHostsList] = useState<string[]>(getQuarantinedHosts);
  const [securityAlert, setSecurityAlert] = useState<{ title: string; reason: string } | null>(null);
  const [availableDisplays, setAvailableDisplays] = useState<Array<{ id: number; index?: number; label?: string; name?: string; width: number; height: number; primary?: boolean }>>([]);
  const [activeDisplayIndex, setActiveDisplayIndex] = useState<number>(1);
  const [lastHostClipboard, setLastHostClipboard] = useState<{ text: string; updatedAt: number } | null>(null);
  const [isVaultEncrypted, setIsVaultEncrypted] = useState(false);

  const workerRef = useRef<Worker | null>(null);
  const snapshotResolversRef = useRef<Map<string, (buf: ArrayBuffer | null) => void>>(new Map());
  const lastThumbnailSyncRef = useRef<number>(0);
  const targetIdRef = useRef(targetId);
  const wsUrlRef = useRef(wsUrl);
  const isConnectedRef = useRef(isConnected);
  const quarantinedHostsRef = useRef(quarantinedHosts);
  const activeHitlEventRef = useRef(activeHitlEvent);
  const latencyRef = useRef<number | null>(null);
  const onTelemetryRef = useRef(onTelemetry);
  const onHostUnreachableRef = useRef(onHostUnreachable);
  const pendingHitlCommandRef = useRef<{ commandId: string; cmd: ClientCommandMessage; riskLevel: RiskLevel } | null>(null);

  isConnectedRef.current = isConnected;
  quarantinedHostsRef.current = quarantinedHosts;
  activeHitlEventRef.current = activeHitlEvent;

  useEffect(() => {
    targetIdRef.current = targetId;
  }, [targetId]);

  useEffect(() => {
    wsUrlRef.current = wsUrl;
  }, [wsUrl]);

  useEffect(() => {
    onTelemetryRef.current = onTelemetry;
  }, [onTelemetry]);

  useEffect(() => {
    onHostUnreachableRef.current = onHostUnreachable;
  }, [onHostUnreachable]);

  useEffect(() => {
    // Instantiate off-main-thread Web Worker with optimal Transferable message handling
    const worker = new Worker(new URL('../workers/networkWorker.ts', import.meta.url), {
      type: 'module',
    });
    workerRef.current = worker;

    worker.onmessage = (e: MessageEvent) => {
      const { type, data, status, latency: rtt, jitter, history, buffer, attempt, message, encrypted } = e.data;

      switch (type) {
        case 'STATUS': {
          if (status === 'connected') {
            setIsConnected(true);
            setIsConnecting(false);
            setIsReconnecting(false);
            setIsSendingCommand(false);
            setIsVaultEncrypted(Boolean(encrypted));
            setHeartbeatStatus('healthy');
            setUnreachableAlert(null);
            triggerHapticFeedback('medium');
            logStore.addLog('SYSTEM_MDNS', targetIdRef.current, 'success', 'WebSocket връзката е активна и криптографски защитена (AI-NET/3.0-SECURE)');
          } else if (status === 'connecting') {
            setIsConnecting(true);
            setIsReconnecting(false);
            setIsVaultEncrypted(false);
          } else if (status === 'reconnecting') {
            setIsConnected(false);
            setIsConnecting(false);
            setIsReconnecting(true);
            setIsVaultEncrypted(false);
            setHeartbeatStatus('warning');
            logStore.addLog('SYSTEM_MDNS', targetIdRef.current, 'warn', `Повторно свързване (опит #${attempt || 1})...`);
          } else if (status === 'circuit_open') {
            setIsConnected(false);
            setIsConnecting(false);
            setIsReconnecting(false);
            setIsVaultEncrypted(false);
            setHeartbeatStatus('idle');
            logStore.addLog('SYSTEM_MDNS', 'GATEWAY', 'info', message || 'WebSocket сървърът е в режим на готовност (Lab mode).');
          } else if (status === 'auth_required') {
            setIsConnected(false);
            setIsConnecting(false);
            setIsReconnecting(false);
            setIsSendingCommand(false);
            setIsVaultEncrypted(false);
            setHeartbeatStatus('idle');
            const authMsg = message || 'PSK authentication token required before connecting.';
            setSecurityAlert({
              title: useUIStore.getState().language === 'bg' ? 'Необходима е автентикация' : 'Authentication Required',
              reason: authMsg,
            });
            logStore.addLog('SYSTEM_MDNS', targetIdRef.current || 'GATEWAY', 'warn', authMsg);
          } else if (status === 'degraded') {
            setHeartbeatStatus('warning');
            logStore.addLog('SYSTEM_MDNS', targetIdRef.current, 'warn', 'Heartbeat забавяне: хостът забави PONG отговора.');
          } else if (status === 'unresponsive' || status === 'timeout') {
            setIsConnected(false);
            setIsConnecting(false);
            setIsReconnecting(false);
            setIsSendingCommand(false);
            setIsCapturingScreen(false);
            setIsVaultEncrypted(false);
            setHeartbeatStatus('idle');
            const alertMsg = message || 'WebSocket хостът не отговори в рамките на 3.5s.';
            setUnreachableAlert({ message: alertMsg });
            if (targetIdRef.current) {
              onHostUnreachableRef.current(targetIdRef.current, alertMsg);
            }
            logStore.addLog('SYSTEM_MDNS', targetIdRef.current || 'GATEWAY', 'warn', alertMsg);
          } else if (status === 'disconnected') {
            setIsConnected(false);
            setIsConnecting(false);
            setIsReconnecting(false);
            setIsSendingCommand(false);
            setIsCapturingScreen(false);
            setIsVaultEncrypted(false);
            setHeartbeatStatus('idle');
            setLatency(null);
          } else if (status === 'error') {
            setIsConnected(false);
            setIsConnecting(false);
            setIsReconnecting(false);
            setIsSendingCommand(false);
            setIsCapturingScreen(false);
            setIsVaultEncrypted(false);
            setHeartbeatStatus('idle');
          }
          break;
        }

        case 'METRICS': {
          const validRtt = typeof rtt === 'number' && Number.isFinite(rtt) ? rtt : null;
          latencyRef.current = validRtt;
          setLatency(validRtt);
          const validHistory = Array.isArray(history)
            ? history.filter((n: unknown): n is number => typeof n === 'number' && Number.isFinite(n))
            : [];
          const samples = validHistory.length ? validHistory : (validRtt !== null ? [validRtt] : [0]);
          const sum = samples.reduce((a: number, b: number) => a + b, 0);
          setHeartbeatMetrics({
            currentLatencyMs: validRtt ?? samples[samples.length - 1] ?? 0,
            history: validHistory,
            jitterMs: jitter ?? 0,
            minLatencyMs: Math.min(...samples),
            maxLatencyMs: Math.max(...samples),
            avgLatencyMs: Math.round(sum / samples.length),
            status: (validRtt ?? 0) > 180 ? 'warning' : 'healthy',
          });
          break;
        }

        case 'TELEMETRY': {
          const rawData = data && typeof data === 'object' ? (data as Record<string, unknown>) : {};
          let wsHost: string | undefined;
          let wsPort: number | undefined;
          try {
            const parsedUrl = new URL(wsUrlRef.current);
            wsHost = parsedUrl.hostname || undefined;
            wsPort = parsedUrl.port ? Number(parsedUrl.port) : undefined;
          } catch {
            // Ignore malformed wsUrl fallback
          }
          onTelemetryRef.current({
            ...rawData,
            targetId: rawData.targetId ?? (targetIdRef.current || undefined),
            ip: rawData.ip ?? wsHost ?? rawData.local_ip,
            port: rawData.port ?? wsPort,
            ping: rawData.ping ?? latencyRef.current ?? undefined,
          });
          break;
        }

        case 'SCREEN_FRAME': {
          if (buffer) {
            const { seq, width, height, codec, mime } = e.data;
            // Deliver raw JPEG/WebP bytes directly to fallback canvas renderers
            publishScreenFrame(buffer, {
              seq: Number(seq || 0),
              width: Number(width || 0),
              height: Number(height || 0),
              codec: codec || 'jpeg',
              mime: mime || 'image/jpeg',
            });
            // Skip 1 Hz Blob + React thumbnail churn while ScreenViewerModal is open
            if (!isScreenViewerActive()) {
              const now = typeof performance !== 'undefined' ? performance.now() : Date.now();
              if (now - lastThumbnailSyncRef.current >= 1000 || !useScreenStore.getState().screenBase64) {
                lastThumbnailSyncRef.current = now;
                const blob = new Blob([buffer], { type: mime || 'image/jpeg' });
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
            setIsCapturingScreen((prev) => (prev ? false : prev));
          }
          break;
        }

        case 'SCREEN_FRAME_TILES': {
          publishScreenTiles(e.data);
          setIsCapturingScreen((prev) => (prev ? false : prev));
          break;
        }

        case 'SCREEN_BITMAP': {
          if (e.data.bitmap) {
            publishScreenBitmap(e.data);
            setIsCapturingScreen((prev) => (prev ? false : prev));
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
          setIsCapturingScreen((prev) => (prev ? false : prev));
          break;
        }

        case 'CODEC_CAPS': {
          publishCodecCaps({
            h264Supported: Boolean(e.data.h264Supported),
            webpSupported: e.data.webpSupported !== false,
            secureContext: Boolean(e.data.secureContext),
          });
          break;
        }

        case 'SNAPSHOT_RESULT': {
          const reqId = String(e.data.reqId || '');
          const resolver = snapshotResolversRef.current.get(reqId);
          if (resolver) {
            snapshotResolversRef.current.delete(reqId);
            resolver((e.data.buffer as ArrayBuffer | null) ?? null);
          }
          break;
        }

        case 'JSON_FRAME': {
          if (data.event === 'AUTHENTICATED') {
            setUnreachableAlert(null);
            setIsConnected(true);
            setIsConnecting(false);
            setIsReconnecting(false);
            if (typeof data.encrypted === 'boolean') {
              setIsVaultEncrypted(data.encrypted);
            }
            setHeartbeatStatus('healthy');
            // Auto-enumerate connected host displays for legacy non-AEAD sessions
            // (AEAD sessions already trigger OP_DISPLAY_ENUM inside networkWorker on OK_ECDH_VAULT)
            if (!data.encrypted) {
              worker.postMessage({ type: 'SEND_OPCODE', payload: { opcode: 0x0d, data: '' } });
            }
          } else if (data.event === 'APPROVAL_REQUIRED' || data.event === 'HITL_REQUIRED') {
            triggerHapticFeedback('warning');
            setActiveHitlEvent({
              event: 'APPROVAL_REQUIRED',
              command_id: data.command_id || data.approval_id || `cmd_${Date.now()}`,
              approval_id: data.approval_id || data.command_id,
              challenge_nonce: data.challenge_nonce,
              signature: data.signature,
              risk_level: data.risk_level || 'HIGH',
              proposed_command: data.proposed_command || data.command || '',
              explanation: data.explanation || data.reason || 'Operator confirmation required.',
              target_id: data.target_id || targetIdRef.current,
              timestamp:
                typeof data.timestamp === 'string'
                  ? data.timestamp
                  : new Date().toLocaleTimeString('en-GB', { hour12: false }),
            });
            setIsSendingCommand(false);
          } else if (data.event === 'DISPLAY_ENUM' && Array.isArray(data.monitors)) {
            setAvailableDisplays(
              data.monitors.map((m: any, i: number) => ({
                id: Number(m.index ?? m.id ?? i + 1),
                index: Number(m.index ?? m.id ?? i + 1),
                label: m.label || m.name || `Display ${m.index ?? i + 1}`,
                name: m.label || m.name || `Display ${m.index ?? i + 1}`,
                width: Number(m.width || 1920),
                height: Number(m.height || 1080),
                primary: Boolean(m.primary ?? i === 0),
              }))
            );
            if (typeof data.active === 'number') {
              setActiveDisplayIndex(data.active);
            }
          } else if (data.event === 'CLIPBOARD_SYNC' && typeof data.text === 'string') {
            setLastHostClipboard({ text: data.text, updatedAt: Date.now() });
            logStore.addLog('HOST_AGENT', data.target_id || targetIdRef.current, 'info', 'Clipboard synchronized from remote host.');
          } else if (data.event === 'LLM_STREAM' && typeof data.chunk === 'string') {
            if (typeof window !== 'undefined') {
              window.dispatchEvent(new CustomEvent('ai-netcontroller-llm-chunk', { detail: { chunk: data.chunk, seq: data.seq } }));
            }
          } else if (data.event === 'ERROR') {
            setIsSendingCommand(false);
            setIsCapturingScreen(false);
            const errMsg = data.error || data.message || 'Host agent rejected request.';
            logStore.addLog('HOST_AGENT', data.target_id || targetIdRef.current, 'error', errMsg);
            setLastExecutionResult({
              event: 'EXECUTION_RESULT',
              command_id: data.command_id || `err_${Date.now()}`,
              target_id: data.target_id || targetIdRef.current,
              status: 'failed',
              output: errMsg,
              exit_code: -1,
              execution_time_ms: 0,
              timestamp: new Date().toLocaleTimeString('en-GB', { hour12: false }),
            });
          } else if (data.event === 'EXECUTION_RESULT' || data.event === 'SHELL_RESULT') {
            setIsSendingCommand(false);
            const resolvedTargetId = data.target_id || targetIdRef.current;
            const normalizedStatus = data.status === 'error' ? 'failed' : (data.status || 'success');
            setLastExecutionResult({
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
            });
            if (resolvedTargetId) {
              if (normalizedStatus === 'success') {
                hostCircuitBreaker.recordSuccess(resolvedTargetId);
                setCircuitTrippedHosts((prev) =>
                  prev.includes(resolvedTargetId) ? prev.filter((id) => id !== resolvedTargetId) : prev
                );
              } else if (normalizedStatus === 'failed') {
                if (hostCircuitBreaker.recordFailure(resolvedTargetId)) {
                  setCircuitTrippedHosts((prev) =>
                    prev.includes(resolvedTargetId) ? prev : [...prev, resolvedTargetId]
                  );
                }
              }
            }
            triggerHapticFeedback('light');
          }
          break;
        }
      }
    };

    worker.onerror = (err: ErrorEvent) => {
      setIsConnected(false);
      setIsConnecting(false);
      setIsReconnecting(false);
      setIsSendingCommand(false);
      setIsCapturingScreen(false);
      setIsVaultEncrypted(false);
      setHeartbeatStatus('idle');
      logStore.addLog(
        'SYSTEM_MDNS',
        targetIdRef.current || 'GATEWAY',
        'error',
        `Network worker error: ${err.message || 'unexpected failure'}`
      );
    };

    worker.onmessageerror = () => {
      logStore.addLog(
        'SYSTEM_MDNS',
        targetIdRef.current || 'GATEWAY',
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
      for (const resolver of snapshotResolversRef.current.values()) {
        resolver(null);
      }
      snapshotResolversRef.current.clear();
      worker.onmessage = null;
      worker.onerror = null;
      worker.onmessageerror = null;
      clearScreenFrames();
      worker.terminate();
    };
  }, []);

  const connect = useCallback((url?: string) => {
    const targetUrl = url || wsUrlRef.current;
    if (wsUrlRef.current !== targetUrl) {
      clearScreenFrames();
      lastThumbnailSyncRef.current = 0;
    }
    wsUrlRef.current = targetUrl;
    setWsUrl(targetUrl);
    try {
      localStorage.setItem('cst_ws_url', targetUrl);
    } catch {
      // ignore
    }
    setIsConnecting(true);
    const token = getStoredAuthToken(targetUrl);
    workerRef.current?.postMessage({
      type: 'CONNECT',
      payload: { url: targetUrl, token },
    });
  }, []);

  const reconnectNow = useCallback(() => {
    setIsConnecting(true);
    workerRef.current?.postMessage({ type: 'RETRY_NOW' });
  }, []);

  const disconnect = useCallback(() => {
    workerRef.current?.postMessage({ type: 'DISCONNECT' });
    clearScreenFrames();
    lastThumbnailSyncRef.current = 0;
    setIsConnected(false);
    setIsConnecting(false);
    setIsReconnecting(false);
    setIsSendingCommand(false);
    setIsCapturingScreen(false);
    setIsVaultEncrypted(false);
    setHeartbeatStatus('idle');
    setActiveHitlEvent(null);
    pendingHitlCommandRef.current = null;
    setLatency(null);
  }, []);

  const toggleQuarantine = useCallback((hostId: string) => {
    const isQuarantined = quarantinedHostsRef.current.includes(hostId);
    const updated = setHostQuarantined(hostId, !isQuarantined);
    setQuarantinedHostsList(updated);
    triggerHapticFeedback('warning');
    logStore.addLog(
      'MOBILE_CLIENT',
      hostId,
      !isQuarantined ? 'warn' : 'info',
      !isQuarantined ? `Хост ${hostId} е поставен под КАРАНТИНА (мрежова изолация)` : `Хост ${hostId} е освободен от карантина`
    );
  }, []);

  const resetHostCircuit = useCallback((hostId: string) => {
    hostCircuitBreaker.reset(hostId);
    setCircuitTrippedHosts((prev) =>
      prev.includes(hostId) ? prev.filter((id) => id !== hostId) : prev
    );
    triggerHapticFeedback('light');
    logStore.addLog('MOBILE_CLIENT', hostId, 'info', `Прекъсвачът за ${hostId} бе ръчно нулиран.`);
  }, []);

  const panicKillAll = useCallback(() => {
    triggerHapticFeedback('heavy');
    setIsSendingCommand(false);
    setActiveHitlEvent(null);
    logStore.addLog('MOBILE_CLIENT', 'ALL', 'error', '🚨 АВАРИЕН СТОП: Изпратен е Panic Kill сигнал към всички активни агенти!');

    if (isConnectedRef.current) {
      workerRef.current?.postMessage({
        type: 'SEND_JSON',
        payload: { action: 'panic_kill_all', timestamp: Date.now() },
      });
    }
  }, []);

  const sendCommand = useCallback((cmd: ClientCommandMessage) => {
      const isBg = useUIStore.getState().language === 'bg';
      const connectedNow = isConnectedRef.current;

      // 1. Quarantined Host Gate (strict: never bypass via substring tricks)
      if (quarantinedHostsRef.current.includes(cmd.target_id)) {
        triggerHapticFeedback('warning');
        setSecurityAlert({
          title: isBg ? 'Хост под Карантина' : 'Host Under Quarantine',
          reason: isBg
            ? `Хост ${cmd.target_id} е изолиран от сигурността. Команди са забранени до отмяна на карантината.`
            : `Host ${cmd.target_id} is isolated by security policy. Commands are blocked until quarantine is lifted.`,
        });
        logStore.addLog(
          'MOBILE_CLIENT',
          cmd.target_id,
          'warn',
          isBg ? 'Командата е отказана: Хостът е под активна карантина.' : 'Command denied: Host is under active quarantine.'
        );
        return;
      }

      // 2. Circuit Breaker Gate
      if (hostCircuitBreaker.isTripped(cmd.target_id)) {
        triggerHapticFeedback('warning');
        setSecurityAlert({
          title: isBg ? 'Прекъсвачът е Активиран' : 'Circuit Breaker Tripped',
          reason: isBg
            ? `Хост ${cmd.target_id} натрупа поредица от грешки. Нулирайте прекъсвача, преди да изпращате нови команди.`
            : `Host ${cmd.target_id} accumulated consecutive faults. Reset the circuit breaker before sending new commands.`,
        });
        logStore.addLog(
          'MOBILE_CLIENT',
          cmd.target_id,
          'warn',
          isBg ? 'Командата е блокирана от прекъсвача за безопасност.' : 'Command blocked by safety circuit breaker.'
        );
        return;
      }

      // 3. Rate Limiter Gate
      const rateCheck = commandRateLimiter.checkLimit(cmd.target_id);
      if (!rateCheck.allowed) {
        triggerHapticFeedback('warning');
        const waitSec = Math.ceil(rateCheck.resetMs / 1000);
        setSecurityAlert({
          title: isBg ? 'Ограничение на Честотата' : 'Rate Limit Exceeded',
          reason: isBg
            ? `Изчакайте ${waitSec}s преди следваща команда към този хост.`
            : `Please wait ${waitSec}s before sending another command to this host.`,
        });
        logStore.addLog(
          'MOBILE_CLIENT',
          cmd.target_id,
          'warn',
          isBg ? 'Ограничение на честотата: твърде много команди за кратък период.' : 'Rate limit exceeded: too many commands in a short window.'
        );
        return;
      }

      // 4. Pre-Flight Zero-Trust Security Analysis
      const verdict = inspectCommandSecurity(cmd.prompt);
      if (!verdict.isAllowed) {
        triggerHapticFeedback('warning');
        setSecurityAlert({
          title: isBg ? 'Командата е Блокирана от Защитата' : 'Command Blocked by Security Gate',
          reason:
            verdict.reason ||
            (isBg ? 'Засечена е забранена злонамерена сигнатура.' : 'Detected prohibited malicious signature.'),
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

      setIsSendingCommand(true);
      triggerHapticFeedback('medium');
      logStore.addLog(
        'MOBILE_CLIENT',
        cmd.target_id,
        'info',
        isBg ? `Команда: "${cmd.prompt}" [Риск: ${verdict.riskLevel}]` : `Command: "${cmd.prompt}" [Risk: ${verdict.riskLevel}]`
      );

      // 5. When disconnected or for non-live pre-flight critical commands, prompt locally;
      // when connected to a live Host Agent, let the Host Agent's signed APPROVAL_REQUIRED
      // challenge act as the single authoritative HITL prompt (prevents duplicate HITL popups).
      const requiresLocalPreHitlGate =
        !connectedNow &&
        (verdict.requiresHoldConfirmation ||
          verdict.category === 'CRITICAL_DESTRUCTIVE' ||
          (verdict.category === 'HIGH_RISK' && useUIStore.getState().isHitlEnabled));

      if (requiresLocalPreHitlGate) {
        const hitlCmdId = cmd.command_id || `cmd_sec_${Date.now()}`;
        pendingHitlCommandRef.current = {
          commandId: hitlCmdId,
          cmd,
          riskLevel: verdict.riskLevel,
        };
        setIsSendingCommand(false);
        setActiveHitlEvent({
          event: 'APPROVAL_REQUIRED',
          command_id: hitlCmdId,
          risk_level: verdict.riskLevel,
          proposed_command: cmd.prompt,
          explanation: isBg ? `Изисква потвърждение: ${verdict.reason}` : `Confirmation required: ${verdict.reason}`,
          target_id: cmd.target_id,
          timestamp: new Date().toLocaleTimeString(isBg ? 'bg-BG' : 'en-GB', { hour12: false }),
        });
        return;
      }

      if (connectedNow) {
        workerRef.current?.postMessage({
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
        setIsSendingCommand(false);
        setLastExecutionResult({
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
        });
      }
  }, []);

  const sendInputOpcode = useCallback(
    (opcode: number, data: Record<string, any> | string): boolean => {
      if (!isConnectedRef.current || !workerRef.current) {
        return false;
      }
      workerRef.current.postMessage({
        type: 'SEND_OPCODE',
        payload: {
          opcode,
          data: typeof data === 'string' ? data : JSON.stringify(data),
        },
      });
      return true;
    },
    []
  );

  const resolveHitl = useCallback(
    (commandId: string, decision: 'APPROVED' | 'REJECTED') => {
      const prevHitl = activeHitlEventRef.current;
      const connectedNow = isConnectedRef.current;
      const pendingLocal = pendingHitlCommandRef.current;
      pendingHitlCommandRef.current = null;
      setActiveHitlEvent(null);

      if (pendingLocal && pendingLocal.commandId === commandId) {
        if (decision === 'APPROVED' && connectedNow) {
          setIsSendingCommand(true);
          workerRef.current?.postMessage({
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
        setLastExecutionResult({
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
        });
        return;
      }

      if (connectedNow) {
        if (decision === 'APPROVED') {
          setIsSendingCommand(true);
        }
        workerRef.current?.postMessage({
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
        setLastExecutionResult({
          event: 'EXECUTION_RESULT',
          command_id: commandId,
          target_id: prevHitl?.target_id || targetIdRef.current,
          status: decision === 'APPROVED' ? 'failed' : 'rejected',
          output:
            decision === 'APPROVED'
              ? 'Cannot execute approved command: Host WebSocket is disconnected.'
              : 'Execution denied by operator (HITL Safety Gate).',
          exit_code: -1,
          execution_time_ms: 1,
          timestamp: new Date().toLocaleTimeString('en-GB', { hour12: false }),
        });
      }
    },
    []
  );

  const requestScreenRefresh = useCallback(
    (_deviceId: string, dimensions?: { width: number; height: number }, silent = false) => {
      if (isConnectedRef.current) {
        if (!silent && !useScreenStore.getState().screenBase64) {
          setIsCapturingScreen(true);
        }
        if (dimensions && dimensions.width > 0 && dimensions.height > 0) {
          workerRef.current?.postMessage({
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
        workerRef.current?.postMessage({
          type: 'SEND_OPCODE',
          payload: { opcode: 0xed, data: '{}' },
        });
      } else {
        setIsCapturingScreen(false);
      }
    },
    []
  );

  const attachOffscreenCanvas = useCallback((canvas: OffscreenCanvas) => {
    workerRef.current?.postMessage({ type: 'ATTACH_CANVAS', payload: { canvas } }, [canvas]);
  }, []);

  const detachOffscreenCanvas = useCallback(() => {
    workerRef.current?.postMessage({ type: 'DETACH_CANVAS' });
  }, []);

  const sendFrameAckFromMain = useCallback(
    (seq: number, decodeTimeUs: number, queueDepth: number, droppedDelta = 0) => {
      workerRef.current?.postMessage({
        type: 'FRAME_ACK_MAIN',
        payload: { seq, decodeTimeUs, queueDepth, droppedDelta },
      });
    },
    []
  );

  const sendBinaryInput = useCallback((bytes: Uint8Array): boolean => {
    if (!isConnectedRef.current || !workerRef.current) {
      return false;
    }
    const copy = bytes.slice().buffer;
    workerRef.current.postMessage(
      { type: 'SEND_OPCODE_BYTES', payload: { opcode: 0x08, buffer: copy } },
      [copy]
    );
    return true;
  }, []);

  const captureOffscreenSnapshot = useCallback((quality = 0.92): Promise<ArrayBuffer | null> => {
    const worker = workerRef.current;
    if (!worker) return Promise.resolve(null);
    const reqId = `snap_${Date.now()}_${Math.random().toString(36).slice(2, 7)}`;
    return new Promise<ArrayBuffer | null>((resolve) => {
      const timer = setTimeout(() => {
        if (snapshotResolversRef.current.has(reqId)) {
          snapshotResolversRef.current.delete(reqId);
          resolve(null);
        }
      }, 2000);
      snapshotResolversRef.current.set(reqId, (buf) => {
        clearTimeout(timer);
        resolve(buf);
      });
      worker.postMessage({ type: 'CAPTURE_SNAPSHOT', payload: { reqId, quality } });
    });
  }, []);

  const clearUnreachableAlert = useCallback(() => setUnreachableAlert(null), []);
  const clearSecurityAlert = useCallback(() => setSecurityAlert(null), []);

  return useMemo(
    () => ({
      isConnected,
      isConnecting,
      isReconnecting,
      isVaultEncrypted,
      wsUrl,
      setWsUrl,
      latency,
      heartbeatMetrics,
      heartbeatStatus,
      isSendingCommand,
      lastExecutionResult,
      activeHitlEvent,
      isCapturingScreen,
      unreachableAlert,
      clearUnreachableAlert,
      circuitTrippedHosts,
      resetHostCircuit,
      quarantinedHosts,
      toggleQuarantine,
      panicKillAll,
      securityAlert,
      clearSecurityAlert,
      availableDisplays,
      activeDisplayIndex,
      lastHostClipboard,
      connect,
      reconnectNow,
      disconnect,
      sendCommand,
      sendInputOpcode,
      sendBinaryInput,
      resolveHitl,
      requestScreenRefresh,
      attachOffscreenCanvas,
      detachOffscreenCanvas,
      sendFrameAckFromMain,
      captureOffscreenSnapshot,
    }),
    [
      isConnected,
      isConnecting,
      isReconnecting,
      isVaultEncrypted,
      wsUrl,
      latency,
      heartbeatMetrics,
      heartbeatStatus,
      isSendingCommand,
      lastExecutionResult,
      activeHitlEvent,
      isCapturingScreen,
      unreachableAlert,
      clearUnreachableAlert,
      circuitTrippedHosts,
      resetHostCircuit,
      quarantinedHosts,
      toggleQuarantine,
      panicKillAll,
      securityAlert,
      clearSecurityAlert,
      availableDisplays,
      activeDisplayIndex,
      lastHostClipboard,
      connect,
      reconnectNow,
      disconnect,
      sendCommand,
      sendInputOpcode,
      sendBinaryInput,
      resolveHitl,
      requestScreenRefresh,
      attachOffscreenCanvas,
      detachOffscreenCanvas,
      sendFrameAckFromMain,
      captureOffscreenSnapshot,
    ]
  );
}
