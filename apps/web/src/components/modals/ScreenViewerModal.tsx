import React, { useState, useEffect, useRef, useCallback, useMemo } from 'react';
import {
  X,
  Maximize2,
  Minimize2,
  Camera,
  RefreshCw,
  Monitor,
  Activity,
  Shield,
  Terminal,
  Cpu,
  Keyboard,
  Volume2,
  VolumeX,
  Lock,
  Send,
  CornerDownLeft,
  ArrowUp,
  ArrowDown,
  Sparkles,
  Layers,
  FolderOpen,
  Globe,
  AppWindow,
  Play,
  Pause,
  XCircle,
  CheckCircle2,
  Loader2,
  Hand,
  Clipboard,
  KeyRound,
  ChevronLeft,
  ChevronRight,
  EyeOff,
  SlidersHorizontal,
  ChevronDown,
  MousePointerClick,
} from 'lucide-react';
import {
  HostDevice,
  StreamFpsOption,
  StreamQualityMode,
  StreamQualityPreset,
  StreamStats,
} from '../../types';
import { ScreenAspectPreset, computeContainedScreenRect } from '../../utils/viewportScale';
import { packAbsMouseMove } from '../../utils/binaryFramer';
import {
  subscribeScreenFrames,
  subscribeScreenTiles,
  subscribeScreenBitmapTiles,
  subscribeScreenBitmaps,
  subscribeFirstFrameReady,
  subscribeStreamDimensions,
  subscribeStreamStats,
  subscribeCodecCaps,
  getLatestScreenFrame,
  getLatestStreamStats,
  getLatestCodecCaps,
  setScreenViewerActive,
  ScreenTilesPayload,
} from '../../store/screenStore';
import { useUIStore } from '../../store/uiStore';
import { useFleetStore } from '../../store/fleetStore';
import { usePresence } from '../ui/Presence';
import { buildHostWsUri, getStoredAuthToken, pairHostWithPin } from '../../services/securityService';
import { copyToClipboard } from '../../utils/clipboard';
import { useTranslation } from '../../i18n/useTranslation';

export interface ScreenViewerModalProps {
  isOpen?: boolean;
  device: HostDevice | null;
  onClose: () => void;
  isCapturing?: boolean;
  isConnected?: boolean;
  wsUrl?: string;
  availableDisplays?: Array<{ id?: number; index?: number; label?: string; name?: string; width: number; height: number; primary?: boolean }>;
  activeDisplayIndex?: number;
  lastHostClipboard?: { text: string; updatedAt: number } | null;
  isVaultEncrypted?: boolean;
  onConnectWs?: (url?: string) => void;
  onOpenConnection?: () => void;
  onRefreshFrame?: (dimensions?: { width: number; height: number }, silent?: boolean) => void;
  onSendInputOpcode?: (opcode: number, payload: Record<string, any> | string) => boolean;
  onSendBinaryInput?: (bytes: Uint8Array) => boolean;
  onAttachOffscreenCanvas?: (canvas: OffscreenCanvas) => void;
  onDetachOffscreenCanvas?: () => void;
  onSendFrameAck?: (seq: number, decodeTimeUs: number, queueDepth: number, droppedDelta?: number) => void;
  onCaptureOffscreenSnapshot?: (quality?: number) => Promise<ArrayBuffer | null>;
}

const transferredCanvases = new WeakSet<HTMLCanvasElement>();

const QUALITY_PRESETS: Record<StreamQualityPreset, { label: string; maxW: number; maxH: number; q: number }> = {
  '4k': { label: '4K', maxW: 3840, maxH: 2160, q: 90 },
  '1440p': { label: '1440p', maxW: 2560, maxH: 1440, q: 88 },
  '1080p': { label: '1080p', maxW: 1920, maxH: 1080, q: 85 },
  '720p': { label: '720p', maxW: 1280, maxH: 720, q: 72 },
  '480p': { label: '480p', maxW: 854, maxH: 480, q: 52 },
};

const StreamStatusHudPill = React.memo(function StreamStatusHudPill({
  isBg,
}: {
  isBg: boolean;
}) {
  const [stats, setStats] = useState<StreamStats>(() => getLatestStreamStats());
  useEffect(() => {
    setStats(getLatestStreamStats());
    return subscribeStreamStats(setStats);
  }, []);

  const codecLabel = stats.activeCodec !== 'none' ? stats.activeCodec.toUpperCase() : 'JPEG';
  return (
    <>
      <span className="px-2 py-0.5 rounded-full text-[10px] font-mono font-bold bg-emerald-500/20 text-emerald-800 dark:text-emerald-200 border border-emerald-500/40 tabular-nums">
        LIVE · {stats.presentedFps} FPS
      </span>
      <span
        className="hidden lg:inline-flex items-center gap-1.5 px-2 py-0.5 rounded-full text-[10px] font-mono font-semibold liquid-control-pill ink-secondary tabular-nums"
        title={
          isBg
            ? `Кодек ${codecLabel} · Битрейт ${stats.bitrateMbps} Mbps · Декодиране ${stats.decodeMs}ms · Крипто ${stats.decryptMs}ms · p95 Джитър ${stats.p95JitterMs}ms · Изпуснати ${stats.droppedFrames}`
            : `Codec ${codecLabel} · Bitrate ${stats.bitrateMbps} Mbps · Decode ${stats.decodeMs}ms · Decrypt ${stats.decryptMs}ms · p95 Jitter ${stats.p95JitterMs}ms · Dropped ${stats.droppedFrames}`
        }
      >
        <span>{codecLabel}</span>
        <span>·</span>
        <span>{stats.bitrateMbps.toFixed(1)} Mbps</span>
        <span>·</span>
        <span>{stats.decodeMs.toFixed(1)}ms</span>
        {stats.p95JitterMs > 0 && (
          <>
            <span>·</span>
            <span>p95 {stats.p95JitterMs.toFixed(1)}ms</span>
          </>
        )}
        {stats.droppedFrames > 0 && (
          <>
            <span>·</span>
            <span className="text-amber-600 dark:text-amber-300">{stats.droppedFrames} drop</span>
          </>
        )}
      </span>
    </>
  );
});

interface ClickRipple {
  id: number;
  xPct: number;
  yPct: number;
  button: 'left' | 'right' | 'double';
  label: string;
}

interface ContextMenuState {
  xPct: number;
  yPct: number;
  pxX: number;
  pxY: number;
}

export const ScreenViewerModal: React.FC<ScreenViewerModalProps> = ({
  isOpen = true,
  device,
  onClose,
  isCapturing: externalCapturing = false,
  isConnected,
  wsUrl,
  availableDisplays = [],
  activeDisplayIndex = 1,
  lastHostClipboard = null,
  isVaultEncrypted = false,
  onConnectWs,
  onOpenConnection,
  onRefreshFrame,
  onSendInputOpcode,
  onSendBinaryInput,
  onAttachOffscreenCanvas,
  onDetachOffscreenCanvas,
  onSendFrameAck,
  onCaptureOffscreenSnapshot,
}) => {
  const { language } = useTranslation();
  const isBg = language === 'bg';
  const selectedModel = useUIStore((s) => s.selectedModel);
  const handedness = useUIStore((s) => s.handedness);
  const [opticsOpen, setOpticsOpen] = useState(false);

  const [quality, setQuality] = useState<StreamQualityPreset>('1080p');
  const [qualityMode, setQualityMode] = useState<StreamQualityMode>('balanced');
  const [targetFps, setTargetFps] = useState<StreamFpsOption>(60);
  const [aspectPreset, setAspectPreset] = useState<ScreenAspectPreset>('fit');
  const [zoomFactor, setZoomFactor] = useState<number>(1);
  const [isFullscreen, setIsFullscreen] = useState(false);
  const [localCapturing, setLocalCapturing] = useState(false);
  const [isPaused, setIsPaused] = useState(false);
  const [isTabHidden, setIsTabHidden] = useState(
    () => typeof document !== 'undefined' && document.visibilityState === 'hidden'
  );
  const [codecCaps, setCodecCaps] = useState(() => getLatestCodecCaps());
  const [canvasEpoch, setCanvasEpoch] = useState(0);
  const [stageSize, setStageSize] = useState<{ width: number; height: number }>({ width: 0, height: 0 });
  const [streamResolution, setStreamResolution] = useState<{ width: number; height: number } | null>(null);
  const [streamTimedOut, setStreamTimedOut] = useState(false);
  const [hasFrame, setHasFrame] = useState(false);
  const [inlinePin, setInlinePin] = useState('');
  const [isPairingInline, setIsPairingInline] = useState(false);
  const [inlinePairError, setInlinePairError] = useState<string | null>(null);
  const [pendingAiActions, setPendingAiActions] = useState<Array<Record<string, any>>>([]);
  const [showGestureHint, setShowGestureHint] = useState(true);
  const [pressEnterOnType, setPressEnterOnType] = useState(true);

  const isCapturing = localCapturing || externalCapturing;
  const isWsReady = isConnected !== false;
  const isDeviceOnline = Boolean(
    device &&
      (device.isOnline ||
        (device as any).status === 'Online' ||
        (isWsReady && hasFrame))
  );

  // Zero-re-render Remote Cursor DOM Refs
  const cursorPosRef = useRef<{ x: number; y: number }>({ x: 50, y: 50 });
  const cursorMarkerRef = useRef<HTMLDivElement>(null);
  const cursorCoordsRef = useRef<HTMLSpanElement>(null);
  const footerCursorRef = useRef<HTMLSpanElement>(null);
  const quickActionsScrollRef = useRef<HTMLDivElement>(null);
  const aiAbortRef = useRef<AbortController | null>(null);

  // AI & Keyboard Bar State
  const [inputMode, setInputMode] = useState<'ai' | 'keyboard'>('ai');
  const [aiPrompt, setAiPrompt] = useState('');
  const [isAiBusy, setIsAiBusy] = useState(false);
  const [aiStatusReply, setAiStatusReply] = useState<string | null>(null);
  const [keyboardText, setKeyboardText] = useState('');
  const [lastActionFeedback, setLastActionFeedback] = useState<string | null>(null);
  const [showQuickActions, setShowQuickActions] = useState(true);

  // One-Tap Left Click & Long-Press (1s Hold) Right Click State
  const [ripples, setRipples] = useState<ClickRipple[]>([]);
  const [holdIndicator, setHoldIndicator] = useState<{ xPct: number; yPct: number } | null>(null);
  const [contextMenu, setContextMenu] = useState<ContextMenuState | null>(null);

  const screenStageRef = useRef<HTMLDivElement>(null);
  const canvasRef = useRef<HTMLCanvasElement>(null);
  const canvasCtxRef = useRef<CanvasRenderingContext2D | null>(null);
  const canvasElForCtxRef = useRef<HTMLCanvasElement | null>(null);
  const canvasNatSizeRef = useRef<{ width: number; height: number }>({ width: 1920, height: 1080 });
  const hasFrameRef = useRef(false);
  const isPausedRef = useRef(isPaused);
  const isTabHiddenRef = useRef(isTabHidden);
  const usingOffscreenRef = useRef(false);
  const pendingFrameRef = useRef<{
    buffer: ArrayBuffer | Uint8Array<ArrayBuffer>;
    seq: number;
    mime: 'image/jpeg' | 'image/webp';
  } | null>(null);
  const pendingTilesQueueRef = useRef<ScreenTilesPayload[]>([]);
  const decodingRef = useRef(false);
  const readyBitmapRef = useRef<ImageBitmap | null>(null);
  const rafIdRef = useRef<number | null>(null);
  const onRefreshFrameRef = useRef(onRefreshFrame);
  const onSendInputOpcodeRef = useRef(onSendInputOpcode);
  const onSendBinaryInputRef = useRef(onSendBinaryInput);
  const onAttachOffscreenCanvasRef = useRef(onAttachOffscreenCanvas);
  const onDetachOffscreenCanvasRef = useRef(onDetachOffscreenCanvas);
  const onSendFrameAckRef = useRef(onSendFrameAck);
  const onCaptureOffscreenSnapshotRef = useRef(onCaptureOffscreenSnapshot);
  onRefreshFrameRef.current = onRefreshFrame;
  onSendInputOpcodeRef.current = onSendInputOpcode;
  onSendBinaryInputRef.current = onSendBinaryInput;
  onAttachOffscreenCanvasRef.current = onAttachOffscreenCanvas;
  onDetachOffscreenCanvasRef.current = onDetachOffscreenCanvas;
  onSendFrameAckRef.current = onSendFrameAck;
  onCaptureOffscreenSnapshotRef.current = onCaptureOffscreenSnapshot;
  isPausedRef.current = isPaused;
  isTabHiddenRef.current = isTabHidden;
  const aiInputRef = useRef<HTMLInputElement>(null);
  const keyboardInputRef = useRef<HTMLInputElement>(null);
  const lastMouseMoveSentRef = useRef<number>(0);

  const holdTimerRef = useRef<number | null>(null);
  const holdIndicatorTimerRef = useRef<number | null>(null);
  const timersRef = useRef<Set<number>>(new Set());
  const lastClipboardSeenRef = useRef<number>(0);
  const activeTouchesRef = useRef<Map<number, { x: number; y: number }>>(new Map());
  const twoTouchRef = useRef<{
    startDist: number;
    startZoom: number;
    prevMidY: number;
    mode: 'undecided' | 'pinch' | 'scroll';
  } | null>(null);
  const threeTouchRef = useRef<{
    startMidX: number;
    startMidY: number;
    fired: boolean;
  } | null>(null);
  const pointerDownInfoRef = useRef<{
    startX: number;
    startY: number;
    xPct: number;
    yPct: number;
    holdTriggered: boolean;
    pointerId: number;
  } | null>(null);

  const updateCursorDom = useCallback((xPct: number, yPct: number) => {
    cursorPosRef.current = { x: xPct, y: yPct };
    const natW = canvasNatSizeRef.current.width || 1920;
    const natH = canvasNatSizeRef.current.height || 1080;
    const pxX = Math.round((xPct / 100) * natW);
    const pxY = Math.round((yPct / 100) * natH);
    if (cursorMarkerRef.current) {
      cursorMarkerRef.current.style.left = `${xPct}%`;
      cursorMarkerRef.current.style.top = `${yPct}%`;
    }
    if (cursorCoordsRef.current) {
      cursorCoordsRef.current.textContent = `${pxX},${pxY}`;
    }
    if (footerCursorRef.current) {
      footerCursorRef.current.textContent = `${pxX}×${pxY}`;
    }
  }, []);

  const scheduleTimer = useCallback((fn: () => void, ms: number) => {
    const id = window.setTimeout(() => {
      timersRef.current.delete(id);
      fn();
    }, ms);
    timersRef.current.add(id);
    return id;
  }, []);

  useEffect(() => {
    const timers = timersRef.current;
    return () => {
      timers.forEach((id) => window.clearTimeout(id));
      timers.clear();
      aiAbortRef.current?.abort();
    };
  }, []);

  const showFeedback = useCallback((msg: string) => {
    setLastActionFeedback(msg);
  }, []);

  useEffect(() => {
    if (!lastActionFeedback) return;
    const timer = window.setTimeout(() => setLastActionFeedback(null), 2600);
    return () => window.clearTimeout(timer);
  }, [lastActionFeedback]);

  const addRipple = useCallback(
    (xPct: number, yPct: number, button: 'left' | 'right' | 'double', label: string) => {
      const id = Date.now() + Math.random();
      setRipples((prev) => [...prev.slice(-4), { id, xPct, yPct, button, label }]);
      scheduleTimer(() => {
        setRipples((prev) => prev.filter((r) => r.id !== id));
      }, 900);
    },
    [scheduleTimer]
  );

  useEffect(() => {
    if (!isOpen || !lastHostClipboard || lastHostClipboard.updatedAt === lastClipboardSeenRef.current) {
      return;
    }
    lastClipboardSeenRef.current = lastHostClipboard.updatedAt;
    if (lastHostClipboard.text) {
      copyToClipboard(lastHostClipboard.text);
      showFeedback(
        isBg
          ? `Клипбордът от PC е копиран (${lastHostClipboard.text.length} знака)`
          : `Copied PC clipboard (${lastHostClipboard.text.length} chars)`
      );
    } else {
      showFeedback(isBg ? 'Клипбордът на PC е празен' : 'Remote PC clipboard is empty');
    }
  }, [isOpen, lastHostClipboard, isBg, showFeedback]);

  // Execute a real PC control action via authenticated binary WebSocket (no dual WS+HTTP dispatch)
  const dispatchPcAction = useCallback(
    async (payload: Record<string, any>, feedbackLabel?: string) => {
      if (!device || !isDeviceOnline) return;

      const isShellAction = payload.type === 'terminal_command' || payload.type === 'shell_exec';
      if (!isShellAction && !isWsReady) {
        showFeedback(
          isBg
            ? 'Няма активна WebSocket връзка с хост агента'
            : 'Host agent WebSocket disconnected — connect first'
        );
        return;
      }

      if (onSendInputOpcode && isWsReady && !isShellAction) {
        const isAudioOrLock = payload.type === 'media_control' || payload.type === 'lock_pc';
        const sentViaWs = onSendInputOpcode(isAudioOrLock ? 0x09 : 0x08, payload);
        if (sentViaWs) {
          if (feedbackLabel) showFeedback(feedbackLabel);
          return;
        }
      }

      try {
        const res = await fetch('/api/pc-control/execute', {
          method: 'POST',
          credentials: 'include',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            target: device.id,
            hostIp: device.ip,
            ...payload
          })
        });
        const data = await res.json().catch(() => ({}));
        if (!res.ok) {
          showFeedback(
            data?.error ||
              (isBg ? `Грешка при команда (HTTP ${res.status})` : `Host control error (HTTP ${res.status})`)
          );
          return;
        }
        if (feedbackLabel) {
          showFeedback(feedbackLabel);
        } else if (data.summary) {
          showFeedback(data.summary);
        }
      } catch {
        showFeedback(isBg ? 'Няма връзка с Control Server' : 'Control server unreachable');
      }
    },
    [device, isBg, isDeviceOnline, isWsReady, onSendInputOpcode, showFeedback]
  );

  const handleInlinePairOrConnect = async (e?: React.FormEvent) => {
    if (e) e.preventDefault();
    if (!device || isPairingInline) return;
    const targetWs = buildHostWsUri(device.ip, device.port || 8765);
    setInlinePairError(null);
    const cleanPin = inlinePin.trim();
    if (!cleanPin) {
      if (getStoredAuthToken(targetWs)) {
        onConnectWs?.(targetWs);
        showFeedback(isBg ? 'Свързване с хоста...' : 'Connecting to host...');
        return;
      }
      setInlinePairError(
        isBg ? 'Въведете 6-цифрения PIN от PC агента.' : 'Enter the 6-digit PIN shown in the PC Agent.'
      );
      return;
    }
    if (!/^\d{6}$/.test(cleanPin)) {
      setInlinePairError(isBg ? 'PIN кодът трябва да е 6 цифри.' : 'PIN must be 6 digits.');
      return;
    }
    setIsPairingInline(true);
    try {
      const tok = await pairHostWithPin(targetWs, cleanPin);
      if (tok) {
        setInlinePin('');
        onConnectWs?.(targetWs);
        showFeedback(isBg ? '✓ Успешно сдвоен! Свързване...' : '✓ Paired! Connecting stream...');
      } else {
        setInlinePairError(
          isBg
            ? 'Невалиден PIN или агентът не отговаря.'
            : 'Invalid PIN or host agent is unreachable.'
        );
      }
    } catch {
      setInlinePairError(
        isBg
          ? 'Грешка при връзка с хост агента.'
          : 'Error communicating with host agent.'
      );
    } finally {
      setIsPairingInline(false);
    }
  };

  // Apply visual updates when AI returns actions
  const showRemoteActionRipple = useCallback(
    (act: Record<string, any>) => {
      const type = String(act.type || '').toLowerCase();
      if (type !== 'mouse_click' && type !== 'mouse_double_click' && type !== 'mouse_move') {
        return;
      }
      const natW = canvasNatSizeRef.current.width || 1920;
      const natH = canvasNatSizeRef.current.height || 1080;
      const rawX = typeof act.x === 'number' ? act.x : natW / 2;
      const rawY = typeof act.y === 'number' ? act.y : natH / 2;
      const xPct = Math.max(1, Math.min(99, (rawX / natW) * 100));
      const yPct = Math.max(1, Math.min(99, (rawY / natH) * 100));
      updateCursorDom(xPct, yPct);
      if (type === 'mouse_click' || type === 'mouse_double_click') {
        const btn =
          type === 'mouse_double_click'
            ? 'double'
            : act.button === 'right'
              ? 'right'
              : act.button === 'double'
                ? 'double'
                : 'left';
        addRipple(
          xPct,
          yPct,
          btn,
          btn === 'right'
            ? isBg
              ? 'Десен клик'
              : 'Right Click'
            : isBg
              ? 'Ляв клик'
              : 'Left Click'
        );
      }
    },
    [addRipple, isBg, updateCursorDom]
  );

  // Send natural language prompt to the AI PC Copilot
  const handleSendAiCommand = async (customPrompt?: string) => {
    const promptText = (customPrompt ?? aiPrompt).trim();
    if (!promptText || !device || isAiBusy) return;

    if (!customPrompt) setAiPrompt('');
    setIsAiBusy(true);
    setContextMenu(null);

    aiAbortRef.current?.abort();
    const controller = new AbortController();
    aiAbortRef.current = controller;

    try {
      const response = await fetch('/api/chat', {
        method: 'POST',
        credentials: 'include',
        signal: controller.signal,
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          messages: [{ role: 'user', content: promptText }],
          model: selectedModel || 'gemini-2.5-flash',
          role: 'commander',
          autoExecute: false,
          fleetContext: {
            selectedTarget: device.id,
            hosts: [
              {
                id: device.id,
                name: device.name,
                status: isDeviceOnline ? 'Online' : 'Offline',
                ip: device.ip,
                os: device.os,
                cpu: useFleetStore.getState().hostsById[device.id]?.cpuUsage ?? device.cpuUsage ?? device.cpu ?? 0,
                ram: useFleetStore.getState().hostsById[device.id]?.ramUsage ?? device.ramUsage ?? device.ram ?? 0,
                gpu: 0
              }
            ]
          }
        })
      });

      const data = await response.json().catch(() => ({}));
      if (!response.ok) {
        throw new Error(data?.error || data?.message || `HTTP ${response.status}`);
      }

      const actions: Array<Record<string, any>> = Array.isArray(data.actions) ? data.actions : [];
      setPendingAiActions(actions);

      const cleanReply = String(data.reply || '')
        .replace(/```pc_action[\s\S]*?```/gi, '')
        .replace(/\[ACTION:[^\]]*\]/gi, '')
        .replace(/\*\*/g, '')
        .trim();

      setAiStatusReply(
        cleanReply ||
          (isBg ? `ИИ предложи ${actions.length} действие(я) за "${promptText}"` : `AI proposed ${actions.length} action(s) for "${promptText}"`)
      );
      showFeedback(
        actions.length > 0
          ? isBg
            ? `ИИ предложи ${actions.length} действие(я) — потвърдете за изпълнение`
            : `AI proposed ${actions.length} action(s) — tap Approve to run`
          : isBg
            ? 'ИИ обработи заявката'
            : 'AI processed instruction'
      );
    } catch (err: any) {
      if (err?.name === 'AbortError') return;
      const msg = err instanceof Error ? err.message : 'Request failed';
      setAiStatusReply(
        isBg
          ? `Неуспешно изпращане: ${msg}`
          : `Failed to reach AI Control Server: ${msg}`
      );
      showFeedback(isBg ? 'Грешка при връзка със сървъра' : 'Control server request failed');
    } finally {
      if (aiAbortRef.current === controller) {
        aiAbortRef.current = null;
        setIsAiBusy(false);
      }
    }
  };

  // Send direct keyboard text
  const handleSendKeyboardText = (e?: React.FormEvent) => {
    if (e) e.preventDefault();
    if (!keyboardText.trim() || !device) return;
    const textToSend = keyboardText;
    setKeyboardText('');
    dispatchPcAction(
      {
        type: 'type_text',
        text: textToSend,
        pressEnter: pressEnterOnType
      },
      isBg
        ? `Въведен текст: "${textToSend}"${pressEnterOnType ? ' + Enter' : ''}`
        : `Typed: "${textToSend}"${pressEnterOnType ? ' + Enter' : ''}`
    );
  };

  // Pointer Gesture Engine:
  // - Single Click / Tap (< 1000ms) => Left Click at (x, y)
  // - Press & Hold (>= 1000ms) => Right Click at (x, y) + Context Menu
  const clearHoldTimer = useCallback(() => {
    if (holdTimerRef.current !== null) {
      window.clearTimeout(holdTimerRef.current);
      holdTimerRef.current = null;
    }
    if (holdIndicatorTimerRef.current !== null) {
      window.clearTimeout(holdIndicatorTimerRef.current);
      holdIndicatorTimerRef.current = null;
    }
    setHoldIndicator(null);
  }, []);

  const getNativeScreenDimensions = useCallback(() => {
    const nat = canvasNatSizeRef.current;
    return {
      width: nat.width > 0 ? nat.width : 1920,
      height: nat.height > 0 ? nat.height : 1080,
    };
  }, []);

  const getRenderedScreenRect = useCallback(() => {
    const canvas = canvasRef.current;
    if (!canvas) {
      return screenStageRef.current?.getBoundingClientRect() ?? null;
    }
    const rect = canvas.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0 || aspectPreset === 'fill') {
      return rect;
    }
    const natW = canvasNatSizeRef.current.width > 0 ? canvasNatSizeRef.current.width : 1920;
    const natH = canvasNatSizeRef.current.height > 0 ? canvasNatSizeRef.current.height : 1080;
    const scale = Math.min(rect.width / natW, rect.height / natH);
    const renderedW = natW * scale;
    const renderedH = natH * scale;
    return {
      left: rect.left + (rect.width - renderedW) / 2,
      top: rect.top + (rect.height - renderedH) / 2,
      width: renderedW,
      height: renderedH,
    };
  }, [aspectPreset]);

  const computePointerPercentages = useCallback(
    (clientX: number, clientY: number) => {
      const rect = getRenderedScreenRect();
      if (!rect || rect.width <= 0 || rect.height <= 0) {
        return { xPct: 50, yPct: 50 };
      }
      const xPct = Math.max(0, Math.min(100, ((clientX - rect.left) / rect.width) * 100));
      const yPct = Math.max(0, Math.min(100, ((clientY - rect.top) / rect.height) * 100));
      return { xPct, yPct };
    },
    [getRenderedScreenRect]
  );

  const triggerLeftClickAt = useCallback(
    (xPct: number, yPct: number) => {
      const { width: natW, height: natH } = getNativeScreenDimensions();
      const pxX = Math.round((xPct / 100) * natW);
      const pxY = Math.round((yPct / 100) * natH);
      updateCursorDom(xPct, yPct);
      setContextMenu(null);
      addRipple(
        xPct,
        yPct,
        'left',
        isBg ? `Ляв клик (${pxX}, ${pxY})` : `Left Click (${pxX}, ${pxY})`
      );
      dispatchPcAction(
        {
          type: 'mouse_click',
          button: 'left',
          x: pxX,
          y: pxY
        },
        isBg ? `Ляв клик @ ${pxX}, ${pxY}` : `Left Click @ ${pxX}, ${pxY}`
      );
    },
    [addRipple, dispatchPcAction, getNativeScreenDimensions, isBg, updateCursorDom]
  );

  const triggerRightClickAt = useCallback(
    (xPct: number, yPct: number) => {
      const { width: natW, height: natH } = getNativeScreenDimensions();
      const pxX = Math.round((xPct / 100) * natW);
      const pxY = Math.round((yPct / 100) * natH);
      updateCursorDom(xPct, yPct);
      addRipple(
        xPct,
        yPct,
        'right',
        isBg ? `Десен клик (${pxX}, ${pxY})` : `Right Click (${pxX}, ${pxY})`
      );
      setContextMenu({ xPct, yPct, pxX, pxY });
      dispatchPcAction(
        {
          type: 'mouse_click',
          button: 'right',
          x: pxX,
          y: pxY
        },
        isBg ? `Десен клик (задържане) @ ${pxX}, ${pxY}` : `Right Click (Hold) @ ${pxX}, ${pxY}`
      );
    },
    [addRipple, dispatchPcAction, getNativeScreenDimensions, isBg, updateCursorDom]
  );

  const handlePointerDown = (e: React.PointerEvent<HTMLDivElement>) => {
    if (!device || !isDeviceOnline || !isWsReady || isPaused) return;
    // Ignore clicks inside the floating context menu or thumb quick controls
    if (
      (e.target as HTMLElement).closest('[data-context-menu="true"]') ||
      (e.target as HTMLElement).closest('[data-thumb-controls="true"]')
    ) {
      return;
    }

    if (e.pointerType === 'touch') {
      activeTouchesRef.current.set(e.pointerId, { x: e.clientX, y: e.clientY });
      const count = activeTouchesRef.current.size;
      if (count === 2) {
        clearHoldTimer();
        setHoldIndicator(null);
        pointerDownInfoRef.current = null;
        const pts = Array.from(activeTouchesRef.current.values());
        const dist = Math.hypot(pts[0].x - pts[1].x, pts[0].y - pts[1].y);
        twoTouchRef.current = {
          startDist: dist,
          startZoom: zoomFactor,
          prevMidY: (pts[0].y + pts[1].y) * 0.5,
          mode: 'undecided',
        };
        return;
      }
      if (count >= 3) {
        clearHoldTimer();
        setHoldIndicator(null);
        pointerDownInfoRef.current = null;
        twoTouchRef.current = null;
        if (count === 3) {
          const pts = Array.from(activeTouchesRef.current.values());
          const midX = (pts[0].x + pts[1].x + pts[2].x) / 3;
          const midY = (pts[0].y + pts[1].y + pts[2].y) / 3;
          threeTouchRef.current = { startMidX: midX, startMidY: midY, fired: false };
        }
        return;
      }
    }

    const { xPct, yPct } = computePointerPercentages(e.clientX, e.clientY);

    // Desktop physical right mouse button triggers right click immediately
    if (e.button === 2) {
      e.preventDefault();
      triggerRightClickAt(xPct, yPct);
      return;
    }

    updateCursorDom(xPct, yPct);

    try {
      e.currentTarget.setPointerCapture(e.pointerId);
    } catch {
      // Ignore synthetic events without active pointer capture support
    }

    pointerDownInfoRef.current = {
      startX: e.clientX,
      startY: e.clientY,
      xPct,
      yPct,
      holdTriggered: false,
      pointerId: e.pointerId
    };

    clearHoldTimer();
    // Delay hold indicator by 200ms so normal taps/clicks never flash purple
    holdIndicatorTimerRef.current = window.setTimeout(() => {
      if (pointerDownInfoRef.current && !pointerDownInfoRef.current.holdTriggered) {
        setHoldIndicator({
          xPct: pointerDownInfoRef.current.xPct,
          yPct: pointerDownInfoRef.current.yPct,
        });
      }
    }, 200);

    // Hold for 1.0 second (1000ms) -> Right Click
    holdTimerRef.current = window.setTimeout(() => {
      if (pointerDownInfoRef.current) {
        pointerDownInfoRef.current.holdTriggered = true;
        setHoldIndicator(null);
        triggerRightClickAt(pointerDownInfoRef.current.xPct, pointerDownInfoRef.current.yPct);
      }
    }, 1000);
  };

  const handleViewportDoubleClick = (e: React.MouseEvent<HTMLDivElement>) => {
    if (!device || !isDeviceOnline || !isWsReady || isPaused) return;
    if ((e.target as HTMLElement).closest('[data-context-menu="true"]')) return;
    const { xPct, yPct } = computePointerPercentages(e.clientX, e.clientY);
    const { width: natW, height: natH } = getNativeScreenDimensions();
    const pxX = Math.round((xPct / 100) * natW);
    const pxY = Math.round((yPct / 100) * natH);
    updateCursorDom(xPct, yPct);
    addRipple(xPct, yPct, 'double', isBg ? `Двоен клик (${pxX}, ${pxY})` : `Double Click (${pxX}, ${pxY})`);
    dispatchPcAction(
      { type: 'mouse_click', button: 'double', x: pxX, y: pxY },
      isBg ? `Двоен клик @ ${pxX}, ${pxY}` : `Double Click @ ${pxX}, ${pxY}`
    );
  };

  const handlePointerMove = (e: React.PointerEvent<HTMLDivElement>) => {
    if (!device || !isDeviceOnline || !isWsReady || isPaused) return;

    if (e.pointerType === 'touch' && activeTouchesRef.current.has(e.pointerId)) {
      activeTouchesRef.current.set(e.pointerId, { x: e.clientX, y: e.clientY });
      const touchCount = activeTouchesRef.current.size;
      if (touchCount === 3 && threeTouchRef.current && !threeTouchRef.current.fired) {
        const pts = Array.from(activeTouchesRef.current.values());
        const midX = (pts[0].x + pts[1].x + pts[2].x) / 3;
        const midY = (pts[0].y + pts[1].y + pts[2].y) / 3;
        const dx = midX - threeTouchRef.current.startMidX;
        const dy = midY - threeTouchRef.current.startMidY;
        if (dy < -42 && Math.abs(dy) > Math.abs(dx) * 1.2) {
          threeTouchRef.current.fired = true;
          dispatchPcAction(
            { type: 'key_combo', keys: 'win,tab' },
            isBg ? 'Преглед на задачите (Win+Tab)' : 'Task View (Win+Tab)'
          );
        } else if (dy > 42 && Math.abs(dy) > Math.abs(dx) * 1.2) {
          threeTouchRef.current.fired = true;
          dispatchPcAction(
            { type: 'key_combo', keys: 'win,d' },
            isBg ? 'Покажи десктопа (Win+D)' : 'Show Desktop (Win+D)'
          );
        } else if (Math.abs(dx) > 54 && Math.abs(dx) > Math.abs(dy) * 1.2) {
          threeTouchRef.current.fired = true;
          dispatchPcAction(
            { type: 'key_combo', keys: 'alt,tab' },
            isBg ? 'Смени прозорец (Alt+Tab)' : 'Switch Window (Alt+Tab)'
          );
        }
        return;
      }
      if (touchCount === 2 && twoTouchRef.current) {
        const pts = Array.from(activeTouchesRef.current.values());
        const dist = Math.hypot(pts[0].x - pts[1].x, pts[0].y - pts[1].y);
        const midY = (pts[0].y + pts[1].y) * 0.5;
        const info = twoTouchRef.current;
        if (info.startDist < 12 && dist >= 12) info.startDist = dist;
        const ratio = info.startDist >= 12 ? dist / info.startDist : 1;
        if (info.mode === 'undecided') {
          if (Math.abs(ratio - 1) > 0.12) {
            info.mode = 'pinch';
          } else if (Math.abs(midY - info.prevMidY) > 8) {
            info.mode = 'scroll';
          }
        }
        if (info.mode === 'pinch') {
          const nextZoom = Math.round(Math.min(3, Math.max(1, info.startZoom * ratio)) * 2) / 2;
          if (nextZoom !== zoomFactor) setZoomFactor(nextZoom);
        } else if (info.mode === 'scroll') {
          const dy = Math.round(midY - info.prevMidY);
          if (Math.abs(dy) >= 4) {
            onSendInputOpcodeRef.current?.(0x08, { type: 'mouse_scroll', dx: 0, dy });
            info.prevMidY = midY;
          }
        }
        return;
      }
      if (touchCount > 1) return;
    }

    const { xPct, yPct } = computePointerPercentages(e.clientX, e.clientY);

    const dispatchAbsMove = () => {
      if (onSendBinaryInputRef.current?.(packAbsMouseMove(xPct / 100, yPct / 100))) {
        return;
      }
      const { width: natW, height: natH } = getNativeScreenDimensions();
      onSendInputOpcodeRef.current?.(0x08, {
        type: 'mouse_move',
        x: Math.round((xPct / 100) * natW),
        y: Math.round((yPct / 100) * natH),
      });
    };

    if (pointerDownInfoRef.current) {
      const dx = Math.abs(e.clientX - pointerDownInfoRef.current.startX);
      const dy = Math.abs(e.clientY - pointerDownInfoRef.current.startY);

      // If user drags finger more than 14px, cancel long-press right click and move cursor smoothly at 60 Hz
      if (dx > 14 || dy > 14) {
        clearHoldTimer();
        updateCursorDom(xPct, yPct);
        const now = performance.now();
        if (now - lastMouseMoveSentRef.current >= 16) {
          lastMouseMoveSentRef.current = now;
          dispatchAbsMove();
        }
      }
      return;
    }

    if (e.pointerType === 'mouse' && hasFrame) {
      updateCursorDom(xPct, yPct);
      const now = performance.now();
      if (now - lastMouseMoveSentRef.current >= 16) {
        lastMouseMoveSentRef.current = now;
        dispatchAbsMove();
      }
    }
  };

  const handlePointerUp = (e: React.PointerEvent<HTMLDivElement>) => {
    if (e.pointerType === 'touch') {
      activeTouchesRef.current.delete(e.pointerId);
      if (activeTouchesRef.current.size < 2) twoTouchRef.current = null;
      if (activeTouchesRef.current.size < 3) threeTouchRef.current = null;
    }
    if (!pointerDownInfoRef.current) return;
    const info = pointerDownInfoRef.current;
    pointerDownInfoRef.current = null;
    clearHoldTimer();

    try {
      if (e.currentTarget.hasPointerCapture(info.pointerId)) {
        e.currentTarget.releasePointerCapture(info.pointerId);
      }
    } catch {
      // Ignore pointer capture release errors
    }

    if (e.button === 2) return;

    const dx = Math.abs(e.clientX - info.startX);
    const dy = Math.abs(e.clientY - info.startY);

    // If hold wasn't triggered and pointer didn't drag far -> One-Click Left Click!
    if (!info.holdTriggered && dx <= 16 && dy <= 16) {
      triggerLeftClickAt(info.xPct, info.yPct);
    }
  };

  const handlePointerCancel = (e?: React.PointerEvent<HTMLDivElement>) => {
    if (e && e.pointerType === 'touch') {
      activeTouchesRef.current.delete(e.pointerId);
      if (activeTouchesRef.current.size < 2) twoTouchRef.current = null;
      if (activeTouchesRef.current.size < 3) threeTouchRef.current = null;
    }
    const info = pointerDownInfoRef.current;
    pointerDownInfoRef.current = null;
    clearHoldTimer();
    if (e && info) {
      try {
        if (e.currentTarget.hasPointerCapture(info.pointerId)) {
          e.currentTarget.releasePointerCapture(info.pointerId);
        }
      } catch {
        // Ignore
      }
    }
  };

  // Track remote viewport stage size cleanly via rAF-throttled ResizeObserver
  useEffect(() => {
    if (!isOpen) return;
    const el = screenStageRef.current;
    if (!el || typeof ResizeObserver === 'undefined') return;
    let resizeRaf: number | null = null;
    const measure = () => {
      resizeRaf = null;
      const rect = el.getBoundingClientRect();
      const width = Math.round(rect.width);
      const height = Math.round(rect.height);
      if (width > 0 && height > 0) {
        setStageSize((prev) =>
          prev.width === width && prev.height === height ? prev : { width, height }
        );
      }
    };
    const scheduleMeasure = () => {
      if (resizeRaf !== null) return;
      resizeRaf = window.requestAnimationFrame(measure);
    };
    measure();
    const observer = new ResizeObserver(scheduleMeasure);
    observer.observe(el);
    return () => {
      observer.disconnect();
      if (resizeRaf !== null) {
        window.cancelAnimationFrame(resizeRaf);
      }
    };
  }, [isOpen, isFullscreen]);

  // Track tab visibility and worker codec capabilities cleanly
  useEffect(() => {
    if (typeof document === 'undefined') return;
    const onVisibilityChange = () => {
      setIsTabHidden(document.visibilityState === 'hidden');
    };
    onVisibilityChange();
    document.addEventListener('visibilitychange', onVisibilityChange);
    const unsubCaps = subscribeCodecCaps(setCodecCaps);
    setCodecCaps(getLatestCodecCaps());
    return () => {
      document.removeEventListener('visibilitychange', onVisibilityChange);
      unsubCaps();
    };
  }, []);

  // OffscreenCanvas worker rendering (preferred) + decoupled main-thread ImageBitmap double-buffer fallback
  useEffect(() => {
    if (!isOpen || !device || !isDeviceOnline || !isWsReady) {
      setScreenViewerActive(false);
      hasFrameRef.current = false;
      usingOffscreenRef.current = false;
      setHasFrame(false);
      setStreamResolution(null);
      setStreamTimedOut(false);
      return;
    }

    setScreenViewerActive(true);
    let cancelled = false;
    hasFrameRef.current = false;
    setHasFrame(false);
    setStreamTimedOut(false);
    pendingFrameRef.current = null;
    pendingTilesQueueRef.current.length = 0;
    decodingRef.current = false;

    const canvasEl = canvasRef.current;
    const canOffscreen =
      Boolean(canvasEl) &&
      typeof HTMLCanvasElement !== 'undefined' &&
      typeof HTMLCanvasElement.prototype.transferControlToOffscreen === 'function' &&
      Boolean(onAttachOffscreenCanvasRef.current);

    if (canOffscreen && canvasEl && onAttachOffscreenCanvasRef.current) {
      if (transferredCanvases.has(canvasEl)) {
        setCanvasEpoch((c) => c + 1);
        return;
      }
      try {
        const offscreen = canvasEl.transferControlToOffscreen();
        transferredCanvases.add(canvasEl);
        usingOffscreenRef.current = true;
        onAttachOffscreenCanvasRef.current(offscreen);

        const unsubFirst = subscribeFirstFrameReady(({ width, height }) => {
          if (cancelled) return;
          if (width > 0 && height > 0) {
            canvasNatSizeRef.current = { width, height };
            setStreamResolution((prev) =>
              prev && prev.width === width && prev.height === height ? prev : { width, height }
            );
          }
          if (!hasFrameRef.current) {
            hasFrameRef.current = true;
            setHasFrame(true);
            setStreamTimedOut(false);
          }
        });

        const unsubDims = subscribeStreamDimensions(({ width, height }) => {
          if (cancelled || width <= 0 || height <= 0) return;
          canvasNatSizeRef.current = { width, height };
          setStreamResolution((prev) =>
            prev && prev.width === width && prev.height === height ? prev : { width, height }
          );
          if (!hasFrameRef.current) {
            hasFrameRef.current = true;
            setHasFrame(true);
            setStreamTimedOut(false);
          }
        });

        const unsubStats = subscribeStreamStats((stats) => {
          if (cancelled) return;
          if (!hasFrameRef.current && stats.presentedFps > 0 && stats.width > 0) {
            hasFrameRef.current = true;
            setHasFrame(true);
            setStreamTimedOut(false);
          }
        });

        return () => {
          cancelled = true;
          usingOffscreenRef.current = false;
          setScreenViewerActive(false);
          unsubFirst();
          unsubDims();
          unsubStats();
          onDetachOffscreenCanvasRef.current?.();
        };
      } catch {
        usingOffscreenRef.current = false;
        if (transferredCanvases.has(canvasEl)) {
          setCanvasEpoch((c) => c + 1);
          return;
        }
      }
    }

    // Fallback: Main-thread decoupled ImageBitmap double-buffered rAF canvas render
    usingOffscreenRef.current = false;
    let fallbackBaseReady = false;
    let fallbackDroppedDelta = 0;

    const ensureFallbackCtx = (w: number, h: number): CanvasRenderingContext2D | null => {
      const canvas = canvasRef.current;
      if (!canvas) return null;
      if (canvasElForCtxRef.current !== canvas) {
        canvasElForCtxRef.current = canvas;
        canvasCtxRef.current = canvas.getContext('2d', { alpha: false, desynchronized: true } as any) as CanvasRenderingContext2D | null;
      }
      if (w > 0 && h > 0 && (canvas.width !== w || canvas.height !== h)) {
        canvas.width = w;
        canvas.height = h;
        canvasNatSizeRef.current = { width: w, height: h };
        setStreamResolution((prev) =>
          prev && prev.width === w && prev.height === h ? prev : { width: w, height: h }
        );
        if (canvasCtxRef.current) {
          canvasCtxRef.current.imageSmoothingEnabled = true;
          canvasCtxRef.current.imageSmoothingQuality = 'high';
        }
      }
      return canvasCtxRef.current;
    };

    const scheduleBitmapPaint = (bitmap: ImageBitmap) => {
      if (readyBitmapRef.current) {
        try {
          readyBitmapRef.current.close();
        } catch {
          // ignore
        }
        fallbackDroppedDelta++;
      }
      readyBitmapRef.current = bitmap;
      if (rafIdRef.current !== null) return;
      rafIdRef.current = window.requestAnimationFrame(() => {
        rafIdRef.current = null;
        const bmp = readyBitmapRef.current;
        readyBitmapRef.current = null;
        if (!bmp) return;
        try {
          if (cancelled || isPausedRef.current || isTabHiddenRef.current) return;
          const ctx = ensureFallbackCtx(bmp.width, bmp.height);
          if (ctx) {
            ctx.drawImage(bmp, 0, 0);
            fallbackBaseReady = true;
          }
          if (!hasFrameRef.current) {
            hasFrameRef.current = true;
            setHasFrame(true);
            setStreamTimedOut(false);
          }
        } finally {
          try {
            bmp.close();
          } catch {
            // ignore
          }
        }
      });
    };

    const pumpFallbackDecode = async () => {
      if (cancelled || decodingRef.current || isPausedRef.current || isTabHiddenRef.current) return;

      if (pendingTilesQueueRef.current.length > 0) {
        const tileJob = pendingTilesQueueRef.current.shift()!;
        const nat = canvasNatSizeRef.current;
        if (!fallbackBaseReady || tileJob.width !== nat.width || tileJob.height !== nat.height) {
          onSendFrameAckRef.current?.(tileJob.seq, 0, pendingTilesQueueRef.current.length, 1);
          onSendInputOpcodeRef.current?.(0xed, {});
          if (pendingTilesQueueRef.current.length > 0 || pendingFrameRef.current) {
            void pumpFallbackDecode();
          }
          return;
        }
        decodingRef.current = true;
        const t0 = performance.now();
        try {
          const bitmaps = await Promise.all(
            tileJob.tiles.map((t) => createImageBitmap(new Blob([t.buffer], { type: tileJob.mime })))
          );
          const decodeUs = Math.round((performance.now() - t0) * 1000);
          onSendFrameAckRef.current?.(tileJob.seq, decodeUs, pendingTilesQueueRef.current.length, fallbackDroppedDelta);
          fallbackDroppedDelta = 0;

          if (!cancelled && !isPausedRef.current && !isTabHiddenRef.current) {
            const ctx = ensureFallbackCtx(tileJob.width, tileJob.height);
            if (ctx) {
              for (let i = 0; i < bitmaps.length; i++) {
                const tile = tileJob.tiles[i];
                ctx.drawImage(bitmaps[i], tile.x, tile.y, tile.width, tile.height);
              }
            }
          }
          for (const b of bitmaps) {
            try {
              b.close();
            } catch {
              // ignore
            }
          }
        } catch {
          onSendInputOpcodeRef.current?.(0xed, {});
        } finally {
          decodingRef.current = false;
          if (!cancelled && !isPausedRef.current && !isTabHiddenRef.current) {
            if (pendingFrameRef.current || pendingTilesQueueRef.current.length > 0) {
              void pumpFallbackDecode();
            }
          }
        }
        return;
      }

      const item = pendingFrameRef.current;
      if (!item) return;
      pendingFrameRef.current = null;
      decodingRef.current = true;
      const t0 = performance.now();

      try {
        const blob = new Blob([item.buffer], { type: item.mime });
        if (typeof createImageBitmap === 'function') {
          const bitmap = await createImageBitmap(blob);
          const decodeUs = Math.round((performance.now() - t0) * 1000);
          const qDepth = pendingFrameRef.current ? 1 : 0;
          if (item.seq > 0) {
            onSendFrameAckRef.current?.(item.seq, decodeUs, qDepth, fallbackDroppedDelta);
            fallbackDroppedDelta = 0;
          }
          decodingRef.current = false;
          if (cancelled || isPausedRef.current || isTabHiddenRef.current) {
            try {
              bitmap.close();
            } catch {
              // ignore
            }
            return;
          }
          scheduleBitmapPaint(bitmap);
          if (pendingFrameRef.current || pendingTilesQueueRef.current.length > 0) {
            void pumpFallbackDecode();
          }
          return;
        }

        // Legacy Image element fallback
        const url = URL.createObjectURL(blob);
        const img = new Image();
        img.onload = () => {
          URL.revokeObjectURL(url);
          const decodeUs = Math.round((performance.now() - t0) * 1000);
          if (item.seq > 0) {
            onSendFrameAckRef.current?.(item.seq, decodeUs, pendingFrameRef.current ? 1 : 0, fallbackDroppedDelta);
            fallbackDroppedDelta = 0;
          }
          decodingRef.current = false;
          if (!cancelled && !isPausedRef.current && !isTabHiddenRef.current) {
            const nw = img.naturalWidth || 1920;
            const nh = img.naturalHeight || 1080;
            const ctx = ensureFallbackCtx(nw, nh);
            if (ctx) {
              ctx.drawImage(img, 0, 0);
              fallbackBaseReady = true;
            }
            if (!hasFrameRef.current) {
              hasFrameRef.current = true;
              setHasFrame(true);
              setStreamTimedOut(false);
            }
            if (pendingFrameRef.current || pendingTilesQueueRef.current.length > 0) {
              void pumpFallbackDecode();
            }
          }
        };
        img.onerror = () => {
          URL.revokeObjectURL(url);
          decodingRef.current = false;
          if (!cancelled && !isPausedRef.current && pendingFrameRef.current) {
            void pumpFallbackDecode();
          }
        };
        img.src = url;
      } catch {
        decodingRef.current = false;
        if (!cancelled && !isPausedRef.current && pendingFrameRef.current) {
          void pumpFallbackDecode();
        }
      }
    };

    const unsubFrames = subscribeScreenFrames((bytes, meta) => {
      if (cancelled || isPausedRef.current || isTabHiddenRef.current) return;
      if (pendingFrameRef.current) {
        fallbackDroppedDelta++;
      }
      pendingTilesQueueRef.current.length = 0;
      pendingFrameRef.current = {
        buffer: bytes,
        seq: meta?.seq ?? 0,
        mime: meta?.mime ?? 'image/jpeg',
      };
      void pumpFallbackDecode();
    });

    const unsubTiles = subscribeScreenTiles((tilePayload) => {
      if (cancelled || isPausedRef.current || isTabHiddenRef.current) return;
      if (pendingTilesQueueRef.current.length >= 3) {
        fallbackDroppedDelta += pendingTilesQueueRef.current.length + 1;
        pendingTilesQueueRef.current.length = 0;
        onSendInputOpcodeRef.current?.(0xed, {});
        return;
      }
      pendingTilesQueueRef.current.push(tilePayload);
      void pumpFallbackDecode();
    });

    const unsubBitmapTiles = subscribeScreenBitmapTiles((tilePayload) => {
      if (cancelled || isPausedRef.current || isTabHiddenRef.current) {
        for (const t of tilePayload.tiles) {
          try { t.bitmap.close(); } catch { /* ignore */ }
        }
        return;
      }
      const nat = canvasNatSizeRef.current;
      if (!fallbackBaseReady || tilePayload.width !== nat.width || tilePayload.height !== nat.height) {
        for (const t of tilePayload.tiles) {
          try { t.bitmap.close(); } catch { /* ignore */ }
        }
        onSendInputOpcodeRef.current?.(0xed, {});
        return;
      }
      const ctx = ensureFallbackCtx(tilePayload.width, tilePayload.height);
      if (ctx) {
        for (const t of tilePayload.tiles) {
          ctx.drawImage(t.bitmap, t.x, t.y, t.width, t.height);
        }
      }
      for (const t of tilePayload.tiles) {
        try { t.bitmap.close(); } catch { /* ignore */ }
      }
      if (!hasFrameRef.current) {
        hasFrameRef.current = true;
        setHasFrame(true);
        setStreamTimedOut(false);
      }
    });

    const unsubBitmaps = subscribeScreenBitmaps(({ bitmap }) => {
      if (cancelled || isPausedRef.current || isTabHiddenRef.current) {
        try {
          bitmap.close();
        } catch {
          // ignore
        }
        return;
      }
      scheduleBitmapPaint(bitmap);
    });

    const initialBuf = getLatestScreenFrame();
    if (initialBuf && !isPausedRef.current && !isTabHiddenRef.current) {
      pendingFrameRef.current = { buffer: initialBuf, seq: 0, mime: 'image/jpeg' };
      void pumpFallbackDecode();
    }

    return () => {
      cancelled = true;
      setScreenViewerActive(false);
      unsubFrames();
      unsubTiles();
      unsubBitmapTiles();
      unsubBitmaps();
      if (rafIdRef.current !== null) {
        window.cancelAnimationFrame(rafIdRef.current);
        rafIdRef.current = null;
      }
      if (readyBitmapRef.current) {
        try {
          readyBitmapRef.current.close();
        } catch {
          // ignore
        }
        readyBitmapRef.current = null;
      }
      pendingFrameRef.current = null;
      pendingTilesQueueRef.current.length = 0;
      decodingRef.current = false;
    };
  }, [isOpen, device?.id, isDeviceOnline, isWsReady, canvasEpoch]);

  // Reset transient AI proposals, in-flight requests & context menu when switching target host or closing
  useEffect(() => {
    aiAbortRef.current?.abort();
    aiAbortRef.current = null;
    setIsAiBusy(false);
    setPendingAiActions([]);
    setAiStatusReply(null);
    setContextMenu(null);
    setInlinePairError(null);
    setStreamResolution(null);
    pointerDownInfoRef.current = null;
    clearHoldTimer();
  }, [device?.id, isOpen, clearHoldTimer]);

  const buildViewportNegotiationPayload = useCallback(() => {
    const preset = QUALITY_PRESETS[quality];
    const activeDisp =
      availableDisplays.find((d) => (d.index ?? d.id) === activeDisplayIndex) || availableDisplays[0];
    const srcW = activeDisp?.width || canvasNatSizeRef.current.width || 1920;
    const srcH = activeDisp?.height || canvasNatSizeRef.current.height || 1080;
    const srcAspect = srcW > 0 && srcH > 0 ? srcW / srcH : 16 / 9;

    // Preserve host monitor aspect ratio within the selected preset ceiling,
    // and boost resolution on HiDPI (dpr <= 3) + zoom instead of clamping to non-fullscreen modal CSS box.
    const dpr = Math.min(typeof window !== 'undefined' ? window.devicePixelRatio || 1 : 1, 3);
    const stageBoostW = stageSize.width > 0 ? Math.round(stageSize.width * dpr * zoomFactor) : 0;
    const zoomTargetW = Math.round(preset.maxW * (zoomFactor > 1 ? Math.min(zoomFactor, 2) : 1));
    const maxAllowedW = Math.min(3840, Math.max(preset.maxW, zoomTargetW, Math.min(stageBoostW, 3840)));
    const maxAllowedH = Math.min(2160, Math.round(maxAllowedW / Math.max(0.25, srcAspect)));

    let targetW = maxAllowedW;
    let targetH = Math.round(targetW / srcAspect);
    if (targetH > maxAllowedH) {
      targetH = maxAllowedH;
      targetW = Math.round(targetH * srcAspect);
    }
    targetW = Math.max(320, Math.min(3840, targetW & ~1));
    targetH = Math.max(180, Math.min(2160, targetH & ~1));

    const effectiveQuality =
      qualityMode === 'sharp'
        ? Math.min(95, preset.q + 4)
        : qualityMode === 'smooth'
        ? Math.max(45, preset.q - 6)
        : preset.q;

    const codecs = codecCaps.h264Supported ? ['h264', 'webp', 'jpeg'] : ['webp', 'jpeg'];
    const chroma = qualityMode === 'sharp' ? '444' : qualityMode === 'smooth' ? '420' : 'auto';

    return {
      stream_enabled: true,
      width: targetW,
      height: targetH,
      quality: effectiveQuality,
      fps: targetFps,
      frame_ack: true,
      cap_v: 2,
      frame_envelope: true,
      dirty_rects: true,
      codecs,
      chroma,
      quality_mode: qualityMode,
    };
  }, [quality, qualityMode, targetFps, zoomFactor, stageSize.width, availableDisplays, activeDisplayIndex, codecCaps.h264Supported]);

  const streamWasActiveRef = useRef(false);
  const buildViewportPayloadRef = useRef(buildViewportNegotiationPayload);
  buildViewportPayloadRef.current = buildViewportNegotiationPayload;

  // Unified stream lifecycle: merged initial 0x0A (stream_enabled + v2 caps + dims) & clean pause on hidden/unmount
  useEffect(() => {
    const canStream = Boolean(isOpen && device && isDeviceOnline && isWsReady && !isPaused && !isTabHidden);
    if (!canStream) {
      if (streamWasActiveRef.current) {
        streamWasActiveRef.current = false;
        onSendInputOpcodeRef.current?.(0x0a, { stream_enabled: false });
      }
      return;
    }

    const wasActive = streamWasActiveRef.current;
    streamWasActiveRef.current = true;

    if (!wasActive) {
      // Immediate merged negotiation on open/resume (eliminates 180ms low-res startup flash)
      onSendInputOpcodeRef.current?.(0x0a, buildViewportPayloadRef.current());
      onSendInputOpcodeRef.current?.(0x0d, {});
      onRefreshFrameRef.current?.(undefined, true);
    }

    const recoveryTimer = window.setTimeout(() => {
      if (!hasFrameRef.current && !isPausedRef.current && !isTabHiddenRef.current) {
        onRefreshFrameRef.current?.(undefined, true);
      }
    }, 2500);

    return () => {
      window.clearTimeout(recoveryTimer);
    };
  }, [isOpen, device?.id, isDeviceOnline, isWsReady, isPaused, isTabHidden]);

  // Stop the remote host's stream immediately on modal close, host switch, or unmount
  useEffect(() => {
    if (!isOpen || !device || !isDeviceOnline || !isWsReady) return;
    return () => {
      streamWasActiveRef.current = false;
      onSendInputOpcodeRef.current?.(0x0a, { stream_enabled: false });
    };
  }, [isOpen, device?.id, isDeviceOnline, isWsReady]);

  // Immediate renegotiation when H.264 runtime fallback disables H.264 during an active stream
  const prevH264SupportedRef = useRef<boolean>(codecCaps.h264Supported);
  useEffect(() => {
    const wasSupported = prevH264SupportedRef.current;
    prevH264SupportedRef.current = codecCaps.h264Supported;
    if (
      wasSupported &&
      !codecCaps.h264Supported &&
      isOpen &&
      device &&
      isDeviceOnline &&
      isWsReady &&
      !isPaused &&
      !isTabHidden &&
      streamWasActiveRef.current
    ) {
      onSendInputOpcodeRef.current?.(0x0a, buildViewportPayloadRef.current());
      onRefreshFrameRef.current?.(undefined, true);
    }
  }, [codecCaps.h264Supported, isOpen, device, isDeviceOnline, isWsReady, isPaused, isTabHidden]);

  // Debounced renegotiation when user changes quality preset, quality mode, FPS, zoom, or display while streaming
  useEffect(() => {
    if (!isOpen || !device || !isDeviceOnline || !isWsReady || isPaused || isTabHidden) return;
    if (!streamWasActiveRef.current) return;

    const timer = window.setTimeout(() => {
      onSendInputOpcodeRef.current?.(0x0a, buildViewportNegotiationPayload());
    }, 150);

    return () => window.clearTimeout(timer);
  }, [isOpen, device?.id, isDeviceOnline, isWsReady, isPaused, isTabHidden, buildViewportNegotiationPayload]);

  // Mid-stream 1.5s stall watchdog -> triggers OP_FRAME_SYNC recovery cleanly (5s cooldown until next frame)
  useEffect(() => {
    if (!isOpen || !device || !isDeviceOnline || !isWsReady || isPaused || isTabHidden) return;
    let lastAutoSyncAt = 0;
    const watchdog = window.setInterval(() => {
      if (!hasFrameRef.current || isPausedRef.current || isTabHiddenRef.current) return;
      const stats = getLatestStreamStats();
      if (stats.lastFrameAtMs <= 0) return;
      const now = Date.now();
      if (now - stats.lastFrameAtMs >= 1500 && now - lastAutoSyncAt >= 5000) {
        lastAutoSyncAt = now;
        onRefreshFrameRef.current?.(undefined, true);
      }
    }, 500);
    return () => window.clearInterval(watchdog);
  }, [isOpen, device?.id, isDeviceOnline, isWsReady, isPaused, isTabHidden]);

  // Avoid infinite spinner if WebSocket is connected but no JPEG frame arrives within 10s
  useEffect(() => {
    if (!isOpen || !device || !isDeviceOnline || !isWsReady || hasFrame) {
      setStreamTimedOut(false);
      return;
    }
    const timeoutId = window.setTimeout(() => setStreamTimedOut(true), 10000);
    return () => window.clearTimeout(timeoutId);
  }, [isOpen, device?.id, isDeviceOnline, isWsReady, hasFrame]);

  // Clean up pointer hold state on blur or unmount
  useEffect(() => {
    const handleWindowBlur = () => {
      pointerDownInfoRef.current = null;
      clearHoldTimer();
    };
    window.addEventListener('blur', handleWindowBlur);
    return () => {
      window.removeEventListener('blur', handleWindowBlur);
      clearHoldTimer();
    };
  }, [clearHoldTimer]);

  // Keyboard shortcuts: Escape (context menu / fullscreen / close), F (fullscreen), P (pause), Q (quick actions), +/-/0 (zoom), I / Shift+I (input)
  useEffect(() => {
    if (!isOpen) return;
    const handleKeyDown = (e: KeyboardEvent) => {
      const target = e.target as HTMLElement | null;
      const isEditable = Boolean(
        target &&
          (target.tagName === 'INPUT' ||
            target.tagName === 'TEXTAREA' ||
            target.tagName === 'SELECT' ||
            target.isContentEditable)
      );

      if (e.key === 'Escape') {
        e.preventDefault();
        if (contextMenu) {
          setContextMenu(null);
        } else if (isFullscreen) {
          setIsFullscreen(false);
        } else {
          onClose();
        }
        return;
      }

      if (isEditable || e.ctrlKey || e.metaKey || e.altKey) return;

      if (e.key === 'f' || e.key === 'F') {
        e.preventDefault();
        setIsFullscreen((prev) => !prev);
      } else if (e.key === 'p' || e.key === 'P') {
        e.preventDefault();
        setIsPaused((prev) => {
          const next = !prev;
          if (!next) onRefreshFrameRef.current?.(undefined, true);
          showFeedback(
            next
              ? isBg
                ? 'Потокът е на пауза'
                : 'Stream paused'
              : isBg
              ? 'Потокът е възобновен'
              : 'Stream resumed'
          );
          return next;
        });
      } else if (e.key === 'q' || e.key === 'Q') {
        e.preventDefault();
        setShowQuickActions((prev) => !prev);
      } else if (e.key === '+' || e.key === '=') {
        e.preventDefault();
        setZoomFactor((prev) => (prev < 1.5 ? 1.5 : 2));
      } else if (e.key === '-') {
        e.preventDefault();
        setZoomFactor((prev) => (prev > 1.5 ? 1.5 : 1));
      } else if (e.key === '0') {
        e.preventDefault();
        setZoomFactor(1);
      } else if (e.key === 'i' || e.key === 'I') {
        e.preventDefault();
        if (e.shiftKey) {
          setInputMode((prev) => (prev === 'ai' ? 'keyboard' : 'ai'));
        } else if (inputMode === 'keyboard') {
          keyboardInputRef.current?.focus();
        } else {
          aiInputRef.current?.focus();
        }
      }
    };
    window.addEventListener('keydown', handleKeyDown);
    return () => window.removeEventListener('keydown', handleKeyDown);
  }, [isOpen, isFullscreen, contextMenu, inputMode, isBg, onClose, showFeedback]);

  const handleCapture = async () => {
    const canvas = canvasRef.current;
    if (!device || !hasFrame || !canvas || canvas.width <= 0 || canvas.height <= 0) return;
    const safeName = (device.name || device.id || 'host').replace(/\s+/g, '_');
    const filename = `capture_${safeName}_${Date.now()}.jpg`;
    setLocalCapturing(true);

    try {
      let snapshotHref = '';
      let revokeAfter = false;
      if (usingOffscreenRef.current && onCaptureOffscreenSnapshotRef.current) {
        const snapBuf = await onCaptureOffscreenSnapshotRef.current(0.92);
        if (snapBuf && snapBuf.byteLength > 0) {
          snapshotHref = URL.createObjectURL(new Blob([snapBuf], { type: 'image/jpeg' }));
          revokeAfter = true;
        }
      } else {
        snapshotHref = canvas.toDataURL('image/jpeg', 0.92);
      }

      if (!snapshotHref) {
        throw new Error('Empty snapshot');
      }

      const a = document.createElement('a');
      a.href = snapshotHref;
      a.download = filename;
      document.body.appendChild(a);
      a.click();
      a.remove();
      if (revokeAfter) {
        window.setTimeout(() => URL.revokeObjectURL(snapshotHref), 1000);
      }
      showFeedback(isBg ? `Снимката е запазена (${filename})` : `Screenshot saved (${filename})`);
    } catch {
      showFeedback(isBg ? 'Грешка при запазване на снимката' : 'Failed to export screenshot');
    }

    scheduleTimer(() => {
      setLocalCapturing(false);
    }, 220);
  };

  const toggleFullscreen = () => {
    setIsFullscreen(!isFullscreen);
  };

  // Common PC Quick Actions
  const commonQuickActions = useMemo(
    () => [
    {
      id: 'taskmgr',
      label: isBg ? 'Диспечер на задачи' : 'Task Manager',
      shortcut: device?.os === 'linux' ? 'SysMon' : 'taskmgr',
      icon: Activity,
      color: 'text-emerald-700 dark:text-emerald-300 border-emerald-500/30 bg-emerald-500/12 hover:bg-emerald-500/20',
      onClick: () => {
        setContextMenu(null);
        dispatchPcAction(
          {
            type: 'terminal_command',
            command:
              device?.os === 'linux'
                ? 'gnome-system-monitor || xfce4-taskmanager || ksysguard'
                : 'start taskmgr',
          },
          isBg ? 'Стартиран Диспечер на задачите' : 'Launched Task Manager'
        );
      }
    },
    {
      id: 'desktop',
      label: isBg ? 'Покажи работния плот' : 'Show Desktop',
      shortcut: 'Win+D',
      icon: Layers,
      color: 'text-sky-700 dark:text-sky-300 border-sky-500/30 bg-sky-500/12 hover:bg-sky-500/20',
      onClick: () => {
        setContextMenu(null);
        dispatchPcAction(
          { type: 'key_combo', keys: 'win,d' },
          isBg ? 'Превключен работен плот (Win+D)' : 'Toggled Show Desktop (Win+D)'
        );
      }
    },
    {
      id: 'switch_app',
      label: isBg ? 'Смени прозорец' : 'Switch Window',
      shortcut: 'Alt+Tab',
      icon: AppWindow,
      color: 'text-indigo-700 dark:text-indigo-300 border-indigo-500/30 bg-indigo-500/12 hover:bg-indigo-500/20',
      onClick: () => {
        setContextMenu(null);
        dispatchPcAction(
          { type: 'key_combo', keys: 'alt,tab' },
          isBg ? 'Превключен активен прозорец (Alt+Tab)' : 'Switched active window (Alt+Tab)'
        );
      }
    },
    {
      id: 'explorer',
      label: isBg ? 'Файлов мениджър' : 'File Explorer',
      shortcut: 'Win+E',
      icon: FolderOpen,
      color: 'text-amber-700 dark:text-amber-300 border-amber-500/30 bg-amber-500/12 hover:bg-amber-500/20',
      onClick: () => {
        setContextMenu(null);
        dispatchPcAction(
          { type: 'key_combo', keys: 'win,e' },
          isBg ? 'Отворен Файлов мениджър (Win+E)' : 'Opened File Explorer (Win+E)'
        );
      }
    },
    {
      id: 'browser',
      label: isBg ? 'Уеб браузър' : 'Web Browser',
      shortcut: 'HTTPS',
      icon: Globe,
      color: 'text-sky-700 dark:text-sky-300 border-sky-500/30 bg-sky-500/12 hover:bg-sky-500/20',
      onClick: () => {
        setContextMenu(null);
        dispatchPcAction(
          {
            type: 'terminal_command',
            command:
              device?.os === 'linux'
                ? 'xdg-open https://google.com'
                : 'start https://google.com',
          },
          isBg ? 'Стартиран уеб браузър' : 'Launched Web Browser'
        );
      }
    },
    {
      id: 'close_win',
      label: isBg ? 'Затвори приложение' : 'Close Window',
      shortcut: 'Alt+F4',
      icon: XCircle,
      color: 'text-rose-700 dark:text-rose-300 border-rose-500/30 bg-rose-500/12 hover:bg-rose-500/20',
      onClick: () => {
        setContextMenu(null);
        dispatchPcAction(
          { type: 'key_combo', keys: 'alt,f4' },
          isBg ? 'Затворен активен прозорец (Alt+F4)' : 'Closed active window (Alt+F4)'
        );
      }
    },
    {
      id: 'scroll_up',
      label: isBg ? 'Скрол нагоре' : 'Scroll Up',
      shortcut: '+300',
      icon: ArrowUp,
      color: 'liquid-control-pill ink-primary',
      onClick: () => {
        dispatchPcAction(
          { type: 'mouse_scroll', dy: 300 },
          isBg ? 'Скрол нагоре' : 'Scrolled Up'
        );
      }
    },
    {
      id: 'scroll_down',
      label: isBg ? 'Скрол надолу' : 'Scroll Down',
      shortcut: '-300',
      icon: ArrowDown,
      color: 'liquid-control-pill ink-primary',
      onClick: () => {
        dispatchPcAction(
          { type: 'mouse_scroll', dy: -300 },
          isBg ? 'Скрол надолу' : 'Scrolled Down'
        );
      }
    },
    {
      id: 'play_pause',
      label: isBg ? 'Медия Пауза/Пусни' : 'Play / Pause',
      shortcut: 'Media',
      icon: Play,
      color: 'text-violet-700 dark:text-violet-300 border-violet-500/30 bg-violet-500/12 hover:bg-violet-500/20',
      onClick: () => {
        dispatchPcAction(
          { type: 'media_control', command: 'play_pause' },
          isBg ? 'Медия: Пусни / Пауза' : 'Media: Play / Pause'
        );
      }
    },
    {
      id: 'mute',
      label: isBg ? 'Заглуши звука' : 'Mute Audio',
      shortcut: 'Mute',
      icon: VolumeX,
      color: 'liquid-control-pill ink-primary',
      onClick: () => {
        dispatchPcAction(
          { type: 'media_control', command: 'mute' },
          isBg ? 'Звукът е превключен (Mute)' : 'Toggled System Mute'
        );
      }
    },
    {
      id: 'vol_up',
      label: isBg ? 'Увеличи звука' : 'Volume +',
      shortcut: 'Vol+',
      icon: Volume2,
      color: 'liquid-control-pill ink-primary',
      onClick: () => {
        dispatchPcAction(
          { type: 'media_control', command: 'volume_up' },
          isBg ? 'Звукът е увеличен' : 'Volume Increased'
        );
      }
    },
    {
      id: 'lock_pc',
      label: isBg ? 'Заключи компютъра' : 'Lock PC',
      shortcut: 'Win+L',
      icon: Lock,
      color: 'text-amber-700 dark:text-amber-300 border-amber-500/30 bg-amber-500/12 hover:bg-amber-500/20',
      onClick: () => {
        dispatchPcAction(
          { type: 'lock_pc' },
          isBg ? 'Работната станция е заключена' : 'Workstation Locked'
        );
      }
    }
  ], [device?.os, dispatchPcAction, isBg]);

  const aiSuggestions = isBg
    ? [
        'Отвори Task Manager',
        'Отвори браузър с youtube.com',
        'Покажи работния плот',
        'Отвори файловия мениджър',
        'Напиши Hello World',
        'Десен клик в центъра'
      ]
    : [
        'Open Task Manager',
        'Open browser to youtube.com',
        'Show desktop',
        'Open File Explorer',
        'Type Hello World',
        'Right click center'
      ];

  const { mounted, isExiting } = usePresence(Boolean(isOpen && device));
  if (!mounted || !device) return null;

  return (
        <div
          style={{ backgroundColor: 'var(--backdrop-scrim)' }}
          onClick={(e) => {
            if (e.target === e.currentTarget && !isFullscreen) {
              onClose();
            }
          }}
          className={`fixed inset-0 z-50 flex items-center justify-center p-2 sm:p-4 modal-backdrop-scrim ${
            isFullscreen ? '' : 'backdrop-blur-md'
          } ${isExiting ? 'motion-fade-out' : 'motion-fade-in'}`}
        >
        <div
          role="dialog"
          aria-modal="true"
          aria-label={isBg ? `Дистанционен екран: ${device.name}` : `Remote Screen: ${device.name}`}
          className={`glass-liquid-modal overflow-hidden flex flex-col shadow-2xl transition-all duration-300 ${
            isFullscreen ? 'w-full h-full rounded-none' : 'w-full max-w-6xl max-h-[96dvh] rounded-[28px]'
          } ${isExiting ? 'motion-modal-out' : 'motion-modal-in'}`}
        >
          {/* Row 1: Primary Header (Identity, Live Telemetry Badges & Core Controls) */}
          <div className="flex items-center justify-between gap-2 px-3.5 sm:px-4 py-2.5 glass-liquid-subtle border-b border-[var(--surface-border-subtle)] shrink-0">
            <div className="flex items-center gap-2.5 sm:gap-3 min-w-0 flex-1">
              <div className="relative w-9 h-9 squircle-badge squircle-sky shrink-0">
                <Monitor className="w-4.5 h-4.5" />
                {isDeviceOnline && (
                  <span className="absolute -top-0.5 -right-0.5 w-2.5 h-2.5 bg-emerald-500 rounded-full ring-2 ring-white/80 dark:ring-slate-900" />
                )}
              </div>
              <div className="min-w-0 flex-1">
                <div className="flex items-center gap-2 min-w-0">
                  <h3 className="ink-primary font-display font-extrabold text-sm truncate">
                    {device.name}
                  </h3>
                  <span className="text-[11px] font-mono ink-secondary liquid-control-pill px-2 py-0.5 rounded-full hidden sm:inline shrink-0">
                    {device.ip}
                  </span>
                </div>
                <div className="flex items-center gap-1.5 mt-0.5 flex-wrap">
                  {isPaused ? (
                    <span className="px-2 py-0.5 rounded-full text-[10px] font-mono font-bold bg-amber-500/20 text-amber-800 dark:text-amber-200 border border-amber-500/45">
                      {isBg ? 'ПАУЗА' : 'PAUSED'}
                    </span>
                  ) : hasFrame ? (
                    <StreamStatusHudPill isBg={isBg} />
                  ) : !isWsReady ? (
                    <span className="px-2 py-0.5 rounded-full text-[10px] font-mono font-bold bg-amber-500/20 text-amber-800 dark:text-amber-200 border border-amber-500/45">
                      {isBg ? 'НЕ Е СВЪРЗАН' : 'WS DISCONNECTED'}
                    </span>
                  ) : (
                    <span className="px-2 py-0.5 rounded-full text-[10px] font-mono font-bold bg-amber-500/20 text-amber-800 dark:text-amber-200 border border-amber-500/45">
                      {isBg ? 'ИЗЧАКВАНЕ НА ПОТОК' : 'AWAITING STREAM'}
                    </span>
                  )}

                  {streamResolution && hasFrame && (
                    <span className="hidden md:inline-flex items-center px-2 py-0.5 rounded-full text-[10px] font-mono font-semibold liquid-control-pill ink-secondary tabular-nums">
                      {streamResolution.width}×{streamResolution.height}
                    </span>
                  )}

                  {typeof device.ping === 'number' && device.ping > 0 && (
                    <span
                      className={`inline-flex items-center gap-1 px-2 py-0.5 rounded-full text-[10px] font-mono font-bold tabular-nums border ${
                        device.ping < 40
                          ? 'bg-emerald-500/16 text-emerald-700 dark:text-emerald-300 border-emerald-500/35'
                          : device.ping < 120
                          ? 'bg-amber-500/18 text-amber-800 dark:text-amber-200 border-amber-500/40'
                          : 'bg-rose-500/18 text-rose-700 dark:text-rose-300 border-rose-500/40'
                      }`}
                    >
                      <Activity className="w-2.5 h-2.5" />
                      {device.ping}ms
                    </span>
                  )}
                </div>
              </div>
            </div>

            <div className="flex items-center gap-1.5 shrink-0">
              <button
                type="button"
                onClick={() => {
                  const nextPaused = !isPaused;
                  setIsPaused(nextPaused);
                  if (!nextPaused) {
                    onRefreshFrame?.(undefined, true);
                  }
                  showFeedback(
                    nextPaused
                      ? isBg
                        ? 'Потокът е на пауза'
                        : 'Stream paused'
                      : isBg
                      ? 'Потокът е възобновен'
                      : 'Stream resumed'
                  );
                }}
                disabled={!isDeviceOnline || !isWsReady}
                className={`p-2 rounded-full border transition-colors disabled:opacity-45 cursor-pointer ${
                  isPaused
                    ? 'bg-amber-500/20 text-amber-800 dark:text-amber-200 border-amber-500/45'
                    : 'liquid-control-pill ink-primary'
                }`}
                title={
                  isPaused
                    ? isBg
                      ? 'Продължи потока (P)'
                      : 'Resume Stream (P)'
                    : isBg
                    ? 'Пауза на потока (P)'
                    : 'Pause Stream (P)'
                }
                aria-label={isPaused ? 'Resume stream' : 'Pause stream'}
              >
                {isPaused ? <Play className="w-4 h-4" /> : <Pause className="w-4 h-4" />}
              </button>

              <button
                type="button"
                onClick={() => {
                  setStreamTimedOut(false);
                  onRefreshFrame?.(undefined, true);
                  showFeedback(isBg ? 'Заявен нов видео кадър' : 'Requested fresh keyframe');
                }}
                disabled={!isDeviceOnline || !isWsReady || isPaused}
                className="p-2 rounded-full liquid-control-pill ink-primary transition-colors disabled:opacity-45 cursor-pointer"
                title={isBg ? 'Опресни кадъра' : 'Refresh Keyframe'}
                aria-label={isBg ? 'Опресни кадъра' : 'Refresh Keyframe'}
              >
                <RefreshCw className="w-4 h-4" />
              </button>

              <button
                type="button"
                onClick={handleCapture}
                disabled={isCapturing || !isDeviceOnline || !hasFrame}
                className="p-2 rounded-full liquid-control-pill ink-primary transition-colors disabled:opacity-45 cursor-pointer"
                title={isBg ? 'Снимка на екрана' : 'Take Screenshot'}
                aria-label={isBg ? 'Снимка на екрана' : 'Take Screenshot'}
              >
                <Camera className="w-4 h-4" />
              </button>

              <button
                type="button"
                onClick={toggleFullscreen}
                className="p-2 rounded-full liquid-control-pill ink-primary transition-colors cursor-pointer"
                title={isBg ? 'Цял екран (F)' : 'Toggle Fullscreen (F)'}
                aria-label={isBg ? 'Цял екран' : 'Toggle Fullscreen'}
              >
                {isFullscreen ? <Minimize2 className="w-4 h-4" /> : <Maximize2 className="w-4 h-4" />}
              </button>

              <button
                type="button"
                onClick={onClose}
                className="p-2 rounded-full bg-rose-500/14 text-rose-600 dark:text-rose-300 border border-rose-500/30 hover:bg-rose-500/24 transition-colors cursor-pointer"
                title={isBg ? 'Затвори (Esc)' : 'Close (Esc)'}
                aria-label={isBg ? 'Затвори' : 'Close'}
              >
                <X className="w-4 h-4" />
              </button>
            </div>
          </div>

          {/* Row 2: Streamlined Stream Optics Capsule + Multi-Monitor & Essential Pills */}
          <div className="flex items-center gap-1.5 sm:gap-2 px-3.5 sm:px-4 py-1.5 glass-liquid-subtle border-b border-[var(--surface-border-subtle)] shrink-0 relative">
            {/* Stream Optics Popover Trigger */}
            <div className="relative shrink-0">
              <button
                type="button"
                onClick={() => setOpticsOpen((prev) => !prev)}
                aria-expanded={opticsOpen}
                className={`h-8 px-3 rounded-full text-[11px] font-mono font-bold flex items-center gap-1.5 cursor-pointer transition ${
                  opticsOpen
                    ? 'liquid-hero-btn preserve-white'
                    : 'liquid-control-pill ink-primary'
                }`}
                title={isBg ? 'Настройки на потока (Резолюция, FPS, Мащаб)' : 'Stream Optics (Resolution, FPS, Mode, Aspect, Zoom)'}
              >
                <SlidersHorizontal className="w-3.5 h-3.5 text-cyan-400 shrink-0" />
                <span>{QUALITY_PRESETS[quality].label}</span>
                <span className="opacity-50">·</span>
                <span>{targetFps}fps</span>
                <span className="hidden sm:inline opacity-50">·</span>
                <span className="hidden sm:inline">
                  {qualityMode === 'sharp'
                    ? isBg
                      ? 'Остър'
                      : 'Sharp'
                    : qualityMode === 'smooth'
                    ? isBg
                      ? 'Плавен'
                      : 'Smooth'
                    : isBg
                    ? 'Баланс'
                    : 'Balanced'}
                </span>
                {zoomFactor > 1 && <span className="text-cyan-300">· {zoomFactor}x</span>}
                <ChevronDown
                  className={`w-3.5 h-3.5 transition-transform duration-200 ${
                    opticsOpen ? 'rotate-180' : ''
                  }`}
                />
              </button>

              {opticsOpen && (
                <>
                  <div className="fixed inset-0 z-40" onClick={() => setOpticsOpen(false)} />
                  <div className="absolute left-0 top-10 z-50 w-[min(340px,calc(100vw-2rem))] rounded-[24px] dropdown-menu-surface p-3.5 space-y-3 motion-popover-in">
                    <div className="space-y-1.5">
                      <span className="text-[10px] font-mono uppercase tracking-wider ink-muted">
                        {isBg ? 'Резолюция' : 'Resolution'}
                      </span>
                      <div className="grid grid-cols-5 gap-1">
                        {(
                          [
                            { id: '4k', label: '4K' },
                            { id: '1440p', label: '1440p' },
                            { id: '1080p', label: '1080p' },
                            { id: '720p', label: '720p' },
                            { id: '480p', label: '480p' },
                          ] as const
                        ).map((q) => (
                          <button
                            key={q.id}
                            type="button"
                            onClick={() => {
                              setQuality(q.id);
                              if (isDeviceOnline) {
                                showFeedback(
                                  isBg ? `Качество: ${q.label}` : `Stream quality: ${q.label}`
                                );
                              }
                            }}
                            className={`h-7 rounded-full text-[10.5px] font-mono font-bold transition cursor-pointer ${
                              quality === q.id
                                ? 'liquid-hero-btn preserve-white'
                                : 'liquid-control-pill ink-secondary hover:ink-primary'
                            }`}
                          >
                            {q.label}
                          </button>
                        ))}
                      </div>
                    </div>

                    <div className="grid grid-cols-2 gap-2.5">
                      <div className="space-y-1.5">
                        <span className="text-[10px] font-mono uppercase tracking-wider ink-muted">
                          {isBg ? 'Картина' : 'Picture'}
                        </span>
                        <div className="flex flex-col gap-1">
                          {(
                            [
                              { id: 'sharp', label: isBg ? 'Остър 4:4:4' : 'Sharp Text' },
                              { id: 'balanced', label: isBg ? 'Баланс' : 'Balanced' },
                              { id: 'smooth', label: isBg ? 'Плавен' : 'Smooth' },
                            ] as const
                          ).map((m) => (
                            <button
                              key={m.id}
                              type="button"
                              onClick={() => {
                                setQualityMode(m.id);
                                if (isDeviceOnline) {
                                  showFeedback(
                                    isBg ? `Режим: ${m.label}` : `Picture mode: ${m.label}`
                                  );
                                }
                              }}
                              className={`h-7 px-2.5 rounded-full text-[10.5px] font-mono font-bold transition cursor-pointer ${
                                qualityMode === m.id
                                  ? 'liquid-hero-btn preserve-white'
                                  : 'liquid-control-pill ink-secondary hover:ink-primary'
                              }`}
                            >
                              {m.label}
                            </button>
                          ))}
                        </div>
                      </div>

                      <div className="space-y-1.5">
                        <span className="text-[10px] font-mono uppercase tracking-wider ink-muted">
                          {isBg ? 'Честота (FPS)' : 'Frame Rate'}
                        </span>
                        <div className="grid grid-cols-2 gap-1">
                          {([120, 60, 30, 15] as const).map((fpsOpt) => (
                            <button
                              key={fpsOpt}
                              type="button"
                              onClick={() => {
                                setTargetFps(fpsOpt);
                                if (isDeviceOnline) {
                                  showFeedback(
                                    isBg
                                      ? `Целева честота: ${fpsOpt} FPS`
                                      : `Target frame rate: ${fpsOpt} FPS`
                                  );
                                }
                              }}
                              className={`h-7 rounded-full text-[10.5px] font-mono font-bold transition cursor-pointer ${
                                targetFps === fpsOpt
                                  ? 'liquid-hero-btn preserve-white'
                                  : 'liquid-control-pill ink-secondary hover:ink-primary'
                              }`}
                            >
                              {fpsOpt}
                            </button>
                          ))}
                        </div>
                      </div>
                    </div>

                    <div className="grid grid-cols-2 gap-2.5">
                      <div className="space-y-1">
                        <span className="text-[10px] font-mono uppercase tracking-wider ink-muted">
                          {isBg ? 'Съотношение' : 'Aspect'}
                        </span>
                        <select
                          value={aspectPreset}
                          onChange={(e) => setAspectPreset(e.target.value as ScreenAspectPreset)}
                          aria-label={isBg ? 'Съотношение на екрана' : 'Aspect Ratio Preset'}
                          className="w-full h-7 liquid-control-pill ink-primary text-[11px] font-medium rounded-full px-2.5 outline-none cursor-pointer"
                        >
                          <option value="fit">{isBg ? 'Адаптивно (Fit)' : 'Auto Fit'}</option>
                          <option value="16:9">16:9</option>
                          <option value="16:10">16:10</option>
                          <option value="21:9">21:9</option>
                          <option value="4:3">4:3</option>
                          <option value="fill">{isBg ? 'Запълване (Fill)' : 'Stretch Fill'}</option>
                        </select>
                      </div>

                      <div className="space-y-1">
                        <span className="text-[10px] font-mono uppercase tracking-wider ink-muted">
                          {isBg ? 'Мащаб' : 'Zoom'}
                        </span>
                        <div className="grid grid-cols-3 gap-1">
                          {[1, 1.5, 2].map((z) => (
                            <button
                              key={z}
                              type="button"
                              onClick={() => setZoomFactor(z)}
                              className={`h-7 rounded-full text-[10.5px] font-mono font-bold transition cursor-pointer ${
                                zoomFactor === z
                                  ? 'liquid-hero-btn preserve-white'
                                  : 'liquid-control-pill ink-secondary hover:ink-primary'
                              }`}
                            >
                              {z}x
                            </button>
                          ))}
                        </div>
                      </div>
                    </div>
                  </div>
                </>
              )}
            </div>

            {availableDisplays.length > 1 && onSendInputOpcode && isWsReady && (
              <div className="flex items-center gap-0.5 liquid-terminal-entry border border-[var(--surface-border-subtle)] rounded-full p-0.5 shrink-0">
                {availableDisplays.map((disp, idx) => {
                  const dispIdx = disp.index ?? disp.id ?? idx + 1;
                  const active = activeDisplayIndex === dispIdx;
                  return (
                    <button
                      key={dispIdx}
                      type="button"
                      onClick={() => {
                        onSendInputOpcode(0x0d, { monitor: dispIdx });
                        showFeedback(
                          isBg ? `Монитор ${dispIdx}` : `Switched to Display ${dispIdx}`
                        );
                      }}
                      className={`px-2 py-0.5 rounded-full text-[10.5px] font-mono font-bold transition cursor-pointer ${
                        active
                          ? 'liquid-hero-btn preserve-white'
                          : 'ink-secondary hover:ink-primary'
                      }`}
                      title={disp.label || disp.name || `Display ${dispIdx}`}
                    >
                      M{dispIdx}
                    </button>
                  );
                })}
              </div>
            )}

            <div className="flex items-center gap-1.5 ml-auto shrink-0">
              {onSendInputOpcode && isWsReady && (
                <button
                  type="button"
                  onClick={async () => {
                    let textToPush = '';
                    try {
                      if (navigator.clipboard && typeof navigator.clipboard.readText === 'function') {
                        textToPush = await navigator.clipboard.readText();
                      }
                    } catch {
                      // Pull-only if browser blocks clipboard read
                    }
                    onSendInputOpcode(0x07, textToPush);
                    showFeedback(
                      textToPush
                        ? isBg
                          ? 'Клипбордът е синхронизиран с PC'
                          : 'Synced clipboard with PC'
                        : isBg
                        ? 'Извличане на клипборда от PC...'
                        : 'Pulling PC clipboard...'
                    );
                  }}
                  className="px-2.5 py-1 rounded-full liquid-control-pill ink-primary text-[11px] font-display font-semibold flex items-center gap-1.5 transition-colors cursor-pointer"
                  title={isBg ? 'Синхронизирай клипборд (Pull/Push)' : 'Sync Clipboard (Pull/Push)'}
                >
                  <Clipboard className="w-3.5 h-3.5 text-[var(--theme-accent)] shrink-0" />
                  <span className="hidden md:inline">{isBg ? 'Клипборд' : 'Clipboard'}</span>
                </button>
              )}

              <button
                type="button"
                onClick={() => setShowQuickActions((prev) => !prev)}
                className={`px-2.5 py-1 rounded-full border text-[11px] font-display font-bold flex items-center gap-1.5 transition-colors cursor-pointer ${
                  showQuickActions
                    ? 'bg-[var(--theme-accent)]/16 text-[var(--theme-accent)] border-[var(--theme-accent)]/40'
                    : 'liquid-control-pill ink-secondary hover:ink-primary'
                }`}
                title={isBg ? 'Бързи контроли за ПК (Q)' : 'PC Quick Actions (Q)'}
              >
                <Sparkles className="w-3.5 h-3.5 shrink-0" />
                <span>{isBg ? 'Бързи действия' : 'Quick Actions'}</span>
              </button>

              {isWsReady && hasFrame && (
                <button
                  type="button"
                  onClick={() => setShowGestureHint((prev) => !prev)}
                  className="p-1.5 rounded-full liquid-control-pill ink-secondary hover:ink-primary transition-colors cursor-pointer"
                  title={
                    showGestureHint
                      ? isBg
                        ? 'Скрий подсказката за жестове'
                        : 'Hide gesture hint overlay'
                      : isBg
                      ? 'Покажи подсказката за жестове'
                      : 'Show gesture hint overlay'
                  }
                  aria-label={showGestureHint ? 'Hide gesture hint' : 'Show gesture hint'}
                >
                  {showGestureHint ? <EyeOff className="w-3.5 h-3.5" /> : <Hand className="w-3.5 h-3.5" />}
                </button>
              )}
            </div>
          </div>

          {/* Interactive Remote Screen Viewport (Explicit hex tokens immune to Daylight remap) */}
          <div
            ref={screenStageRef}
            onPointerDown={handlePointerDown}
            onPointerMove={handlePointerMove}
            onPointerUp={handlePointerUp}
            onPointerCancel={handlePointerCancel}
            onDoubleClick={handleViewportDoubleClick}
            onContextMenu={(e) => {
              // Prevent mobile browser native long-press menu
              e.preventDefault();
            }}
            className={`dark-video-stage relative flex-1 min-h-[250px] sm:min-h-[380px] bg-black flex items-center justify-center overflow-hidden select-none touch-none ${
              isWsReady && hasFrame && !isPaused ? 'cursor-crosshair' : 'cursor-default'
            }`}
          >
            {isDeviceOnline ? (
              <>
                {!isWsReady ? (
                  <div
                    onPointerDown={(e) => e.stopPropagation()}
                    className="flex flex-col items-center gap-3 px-5 py-6 mx-4 text-center max-w-md z-10 rounded-3xl bg-[#0b1120]/90 border border-[#ffffff]/15 shadow-2xl"
                  >
                    <div className="w-12 h-12 rounded-2xl bg-[#f59e0b]/15 border border-[#fbbf24]/40 flex items-center justify-center text-[#fcd34d]">
                      <KeyRound className="w-6 h-6" />
                    </div>
                    <p className="text-sm font-semibold text-[#f8fafc]">
                      {isBg
                        ? 'Свържете се с PC агента за жива картина'
                        : 'Connect to PC Agent for Live Screen'}
                    </p>
                    <p className="text-xs text-[#cbd5e1] leading-relaxed">
                      {isBg
                        ? `Въведете 6-цифрения PIN от ${device.name} (${device.ip}) или натиснете Свържи, ако вече сте сдвоени.`
                        : `Enter the 6-digit PIN shown on ${device.name} (${device.ip}), or click Connect if already paired.`}
                    </p>
                    <form
                      onSubmit={handleInlinePairOrConnect}
                      onPointerDown={(e) => e.stopPropagation()}
                      className="w-full flex items-center gap-2 pt-1"
                    >
                      <input
                        type="text"
                        inputMode="numeric"
                        maxLength={6}
                        value={inlinePin}
                        onChange={(e) => {
                          setInlinePin(e.target.value.replace(/\D/g, '').slice(0, 6));
                          if (inlinePairError) setInlinePairError(null);
                        }}
                        placeholder={isBg ? '6-цифрен PIN (по избор)' : '6-digit PIN (optional)'}
                        className="flex-1 min-h-[40px] px-3 py-2 rounded-xl bg-[#090d1a] border border-[#ffffff]/20 focus:border-[#22d3ee] text-xs font-mono text-[#fcd34d] placeholder:text-[#94a3b8] tracking-widest outline-none"
                      />
                      <button
                        type="submit"
                        disabled={isPairingInline}
                        className="min-h-[40px] px-4 py-2 rounded-xl bg-[#22d3ee] hover:bg-[#67e8f9] disabled:opacity-50 text-[#020617] text-xs font-mono font-bold transition cursor-pointer shrink-0"
                      >
                        {isPairingInline
                          ? isBg
                            ? 'Сдвояване...'
                            : 'Pairing...'
                          : inlinePin.trim()
                          ? isBg
                            ? 'Сдвои & Свържи'
                            : 'Pair & Connect'
                          : isBg
                          ? 'Свържи'
                          : 'Connect'}
                      </button>
                    </form>
                    {inlinePairError && (
                      <p className="text-[11px] text-[#fda4af] font-mono">{inlinePairError}</p>
                    )}
                    {onOpenConnection && (
                      <button
                        type="button"
                        onPointerDown={(e) => e.stopPropagation()}
                        onClick={onOpenConnection}
                        className="text-[11px] text-[#67e8f9] hover:text-[#a5f3fc] underline cursor-pointer"
                      >
                        {isBg ? 'Разширени WebSocket настройки' : 'Advanced WebSocket Settings'}
                      </button>
                    )}
                  </div>
                ) : (
                  (() => {
                    const sourceAspect =
                      canvasNatSizeRef.current.width > 0 && canvasNatSizeRef.current.height > 0
                        ? canvasNatSizeRef.current.width / canvasNatSizeRef.current.height
                        : undefined;
                    const fittedRect =
                      stageSize.width > 0 && stageSize.height > 0 && aspectPreset !== 'fit'
                        ? computeContainedScreenRect(stageSize.width, stageSize.height, aspectPreset, 1, sourceAspect)
                        : null;
                    return (
                      <div
                        className={`relative w-full h-full flex items-center justify-center ${
                          zoomFactor > 1 ? 'overflow-auto' : 'overflow-hidden'
                        }`}
                      >
                        <div
                          className="relative w-full h-full flex items-center justify-center overflow-hidden"
                          style={{
                            transform: zoomFactor > 1 ? `scale(${zoomFactor})` : undefined,
                            transformOrigin: '50% 50%',
                            transition: 'transform 0.15s ease-out',
                          }}
                        >
                          <canvas
                            key={canvasEpoch}
                            ref={canvasRef}
                            className={`pointer-events-none transition-opacity duration-150 ${
                              aspectPreset === 'fill'
                                ? 'w-full h-full object-fill'
                                : fittedRect
                                ? 'max-w-full max-h-full object-contain'
                                : 'w-full h-full object-contain'
                            } ${hasFrame ? (localCapturing ? 'opacity-75 scale-[0.99]' : 'opacity-100') : 'opacity-0'}`}
                            style={{
                              width: fittedRect ? `${fittedRect.width}px` : undefined,
                              height: fittedRect ? `${fittedRect.height}px` : undefined,
                              aspectRatio:
                                aspectPreset === '16:9'
                                  ? '16 / 9'
                                  : aspectPreset === '16:10'
                                  ? '16 / 10'
                                  : aspectPreset === '21:9'
                                  ? '21 / 9'
                                  : aspectPreset === '4:3'
                                  ? '4 / 3'
                                  : undefined,
                            }}
                          />
                        </div>

                        {!hasFrame && (
                          <div
                            onPointerDown={(e) => e.stopPropagation()}
                            className="absolute inset-0 flex flex-col items-center justify-center gap-3 text-[#cbd5e1] px-6 text-center pointer-events-auto"
                          >
                            {streamTimedOut ? (
                              <>
                                <XCircle className="w-8 h-8 text-[#fbbf24]" />
                                <p className="text-sm font-mono text-[#fcd34d] max-w-md">
                                  {isBg
                                    ? 'Няма получен видео кадър от хост агента.'
                                    : 'No video frame received yet from host agent.'}
                                </p>
                                {onRefreshFrame && (
                                  <button
                                    type="button"
                                    onClick={() => {
                                      setStreamTimedOut(false);
                                      onRefreshFrame(undefined, true);
                                    }}
                                    className="px-3.5 py-1.5 rounded-xl bg-[#06b6d4]/25 hover:bg-[#06b6d4]/35 border border-[#22d3ee]/50 text-[#a5f3fc] text-xs font-mono font-bold transition cursor-pointer"
                                  >
                                    {isBg ? 'Поискай кадър отново' : 'Request Screen Frame'}
                                  </button>
                                )}
                              </>
                            ) : (
                              <>
                                <RefreshCw className="w-8 h-8 animate-spin text-[#22d3ee]" />
                                <p className="text-sm font-mono text-[#e2e8f0]">
                                  {isBg
                                    ? 'Установяване на автентикиран видео поток...'
                                    : 'Establishing authenticated screen stream...'}
                                </p>
                              </>
                            )}
                          </div>
                        )}
                      </div>
                    );
                  })()
                )}

                {/* Touch Gesture Helper Pill (Only when Live Stream is Active & Hint Enabled) */}
                {showGestureHint && isWsReady && hasFrame && !isPaused && (
                  <div className="absolute top-3 left-3 pointer-events-none flex flex-wrap items-center gap-2 z-20">
                    <div className="px-2.5 py-1 rounded-lg bg-[#090d1a]/85 backdrop-blur-md border border-[#ffffff]/15 text-[11px] text-[#e2e8f0] flex items-center gap-2 shadow-lg">
                      <span className="inline-flex items-center gap-1 text-[#67e8f9] font-semibold">
                        <span className="w-2 h-2 rounded-full bg-[#22d3ee]" />
                        {isBg ? '1 Докосване = Ляв клик' : '1 Tap = Left Click'}
                      </span>
                      <span className="text-[#64748b]">|</span>
                      <span className="inline-flex items-center gap-1 text-[#c084fc] font-semibold">
                        <span className="w-2 h-2 rounded-full bg-[#a855f7]" />
                        {isBg ? 'Задръж 1 сек = Десен клик' : 'Hold 1s = Right Click'}
                      </span>
                    </div>
                  </div>
                )}

                {/* Live Action Feedback Toast */}
                {lastActionFeedback && (
                  <div className="motion-toast-in absolute top-3 right-3 px-3 py-1.5 rounded-xl bg-[#090d1a]/90 border border-[#22d3ee]/45 text-[#a5f3fc] text-xs font-mono shadow-xl pointer-events-none z-30 flex items-center gap-2 max-w-[80%]">
                    <CheckCircle2 className="w-3.5 h-3.5 text-[#34d399] shrink-0" />
                    <span className="truncate">{lastActionFeedback}</span>
                  </div>
                )}

                {/* Hold-to-Right-Click 1s Progress Ring */}
                {holdIndicator && (
                  <div
                    style={{
                      left: `${holdIndicator.xPct}%`,
                      top: `${holdIndicator.yPct}%`
                    }}
                    className="motion-fade-in absolute -translate-x-1/2 -translate-y-1/2 pointer-events-none z-30 flex flex-col items-center"
                  >
                    <svg className="w-16 h-16 -rotate-90">
                      <circle
                        cx="32"
                        cy="32"
                        r="26"
                        stroke="rgba(168, 85, 247, 0.25)"
                        strokeWidth="4"
                        fill="rgba(15, 23, 42, 0.45)"
                      />
                      <circle
                        cx="32"
                        cy="32"
                        r="26"
                        stroke="#a855f7"
                        strokeWidth="4"
                        strokeLinecap="round"
                        fill="transparent"
                        strokeDasharray={164}
                        strokeDashoffset={164}
                        className="screen-hold-ring"
                      />
                    </svg>
                    <span className="mt-1 px-2 py-0.5 rounded bg-[#3b0764]/95 border border-[#a855f7]/50 text-[10px] font-bold text-[#f3e8ff] whitespace-nowrap shadow">
                      {isBg ? 'Задръж за Десен клик...' : 'Hold for Right Click...'}
                    </span>
                  </div>
                )}

                {/* Visual Click Ripples (Left Click = Cyan, Right Click = Purple) */}
                {ripples.map((r) => (
                  <div
                    key={r.id}
                    style={{ left: `${r.xPct}%`, top: `${r.yPct}%` }}
                    className="absolute -translate-x-1/2 -translate-y-1/2 pointer-events-none z-20"
                  >
                    <div
                      className={`screen-ripple w-12 h-12 rounded-full border-2 ${
                        r.button === 'right'
                          ? 'border-[#c084fc] bg-[#a855f7]/25 shadow-[0_0_25px_rgba(168,85,247,0.7)]'
                          : 'border-[#22d3ee] bg-[#06b6d4]/25 shadow-[0_0_25px_rgba(34,211,238,0.7)]'
                      }`}
                    />
                  </div>
                ))}

                {/* Zero-Re-Render Remote Cursor Indicator (Hidden until Live Frame is Active) */}
                <div
                  ref={cursorMarkerRef}
                  style={{
                    left: `${cursorPosRef.current.x}%`,
                    top: `${cursorPosRef.current.y}%`,
                    display: isWsReady && hasFrame && !isPaused ? undefined : 'none',
                  }}
                  className="absolute w-5 h-5 -ml-2.5 -mt-2.5 pointer-events-none transition-[left,top] duration-75 z-20"
                >
                  <div className="w-full h-full rounded-full border-2 border-[#22d3ee] bg-[#22d3ee]/30 shadow-[0_0_12px_rgba(34,211,238,0.9)]" />
                  <span
                    ref={cursorCoordsRef}
                    className="absolute left-6 top-0 px-2 py-0.5 rounded bg-[#090d1a]/90 border border-[#22d3ee]/40 text-[10.5px] font-mono font-semibold text-[#67e8f9] whitespace-nowrap shadow-[0_2px_8px_rgba(0,0,0,0.6)]"
                  >
                    {Math.round((cursorPosRef.current.x / 100) * (canvasNatSizeRef.current.width || 1920))},
                    {Math.round((cursorPosRef.current.y / 100) * (canvasNatSizeRef.current.height || 1080))}
                  </span>
                </div>

                {/* Interactive Remote Right-Click Context Menu */}
                {contextMenu && (
                  <div
                    data-context-menu="true"
                    onPointerDown={(e) => e.stopPropagation()}
                    style={{
                      left: `${Math.min(72, Math.max(6, contextMenu.xPct))}%`,
                      top: `${Math.min(62, Math.max(8, contextMenu.yPct))}%`
                    }}
                    className="motion-popover-in absolute z-40 w-56 rounded-xl bg-[#111827]/95 backdrop-blur-xl border border-[#a855f7]/45 shadow-2xl p-1.5 text-xs text-[#f1f5f9]"
                  >
                      <div className="px-2.5 py-1.5 border-b border-[#ffffff]/10 flex items-center justify-between text-[10px] font-mono text-[#d8b4fe]">
                        <span>
                          {isBg ? 'ДЕСЕН КЛИК МЕНЮ' : 'RIGHT-CLICK MENU'} ({contextMenu.pxX}, {contextMenu.pxY})
                        </span>
                        <button
                          type="button"
                          onClick={() => setContextMenu(null)}
                          className="text-[#94a3b8] hover:text-[#ffffff] cursor-pointer"
                          aria-label={isBg ? 'Затвори менюто' : 'Close menu'}
                        >
                          <X className="w-3.5 h-3.5" />
                        </button>
                      </div>
                      <div className="py-1 space-y-0.5">
                        <button
                          type="button"
                          onClick={() => {
                            setContextMenu(null);
                            dispatchPcAction(
                              {
                                type: 'mouse_click',
                                button: 'double',
                                x: contextMenu.pxX,
                                y: contextMenu.pxY
                              },
                              isBg ? 'Двоен клик изпълнен' : 'Double Click executed'
                            );
                          }}
                          className="w-full px-2.5 py-1.5 rounded-lg hover:bg-[#ffffff]/10 flex items-center justify-between text-left transition-colors cursor-pointer"
                        >
                          <span>{isBg ? 'Отвори / Двоен клик тук' : 'Open / Double-Click Here'}</span>
                          <span className="text-[10px] text-[#94a3b8] font-mono">2x Click</span>
                        </button>
                        <button
                          type="button"
                          onClick={() => {
                            setContextMenu(null);
                            dispatchPcAction(
                              {
                                type: 'terminal_command',
                                command:
                                  device?.os === 'linux'
                                    ? 'gnome-system-monitor || xfce4-taskmanager || ksysguard'
                                    : 'start taskmgr',
                              },
                              isBg ? 'Стартиран Диспечер на задачите' : 'Launched Task Manager'
                            );
                          }}
                          className="w-full px-2.5 py-1.5 rounded-lg hover:bg-[#ffffff]/10 flex items-center justify-between text-left transition-colors text-[#6ee7b7] cursor-pointer"
                        >
                          <span>{isBg ? 'Диспечер на задачите' : 'Open Task Manager'}</span>
                          <span className="text-[10px] text-[#94a3b8] font-mono">
                            {device?.os === 'linux' ? 'SysMon' : 'taskmgr'}
                          </span>
                        </button>
                        <button
                          type="button"
                          onClick={() => {
                            setContextMenu(null);
                            dispatchPcAction(
                              { type: 'key_combo', keys: 'win,e' },
                              isBg ? 'Отворен Файлов мениджър' : 'Opened File Explorer'
                            );
                          }}
                          className="w-full px-2.5 py-1.5 rounded-lg hover:bg-[#ffffff]/10 flex items-center justify-between text-left transition-colors cursor-pointer"
                        >
                          <span>{isBg ? 'Файлов мениджър' : 'Open File Explorer'}</span>
                          <span className="text-[10px] text-[#94a3b8] font-mono">Win+E</span>
                        </button>
                        <button
                          type="button"
                          onClick={() => {
                            setContextMenu(null);
                            dispatchPcAction(
                              { type: 'key_combo', keys: 'win,d' },
                              isBg ? 'Покажи работния плот' : 'Show Desktop'
                            );
                          }}
                          className="w-full px-2.5 py-1.5 rounded-lg hover:bg-[#ffffff]/10 flex items-center justify-between text-left transition-colors cursor-pointer"
                        >
                          <span>{isBg ? 'Покажи работния плот' : 'Show Desktop'}</span>
                          <span className="text-[10px] text-[#94a3b8] font-mono">Win+D</span>
                        </button>
                        <button
                          type="button"
                          onClick={() => {
                            setContextMenu(null);
                            dispatchPcAction(
                              { type: 'key_combo', keys: 'f5' },
                              isBg ? 'Опресняване (F5)' : 'Refreshed Desktop (F5)'
                            );
                          }}
                          className="w-full px-2.5 py-1.5 rounded-lg hover:bg-[#ffffff]/10 flex items-center justify-between text-left transition-colors cursor-pointer"
                        >
                          <span>{isBg ? 'Опресни екрана' : 'Refresh Screen'}</span>
                          <span className="text-[10px] text-[#94a3b8] font-mono">F5</span>
                        </button>
                      </div>
                  </div>
                )}

                {isPaused && (
                  <div
                    onPointerDown={(e) => e.stopPropagation()}
                    className="absolute inset-0 bg-[#020617]/70 backdrop-blur-sm flex items-center justify-center z-30"
                  >
                    <div className="bg-[#0f172a] border border-[#ffffff]/15 px-6 py-4 rounded-2xl flex flex-col items-center gap-2 shadow-2xl">
                      <span className="text-[#fcd34d] font-bold tracking-widest uppercase text-xs">
                        {isBg ? 'Потокът е на пауза' : 'Stream Paused'}
                      </span>
                      <button
                        type="button"
                        onClick={() => {
                          setIsPaused(false);
                          onRefreshFrame?.(undefined, true);
                        }}
                        className="mt-2 px-4 py-1.5 bg-[#22d3ee] text-[#020617] font-semibold text-xs rounded-lg hover:bg-[#67e8f9] transition-colors cursor-pointer"
                      >
                        {isBg ? 'Продължи (P)' : 'Resume (P)'}
                      </button>
                    </div>
                  </div>
                )}

                {/* Floating Thumb-Zone Liquid Glass Quick Pill */}
                {isWsReady && hasFrame && !isPaused && (
                  <div
                    data-thumb-controls="true"
                    onPointerDown={(e) => e.stopPropagation()}
                    className={`absolute bottom-3 ${
                      handedness === 'left' ? 'left-3' : 'right-3'
                    } z-20 px-1.5 py-1 rounded-full bg-[#090d1e]/75 backdrop-blur-md border border-white/20 shadow-xl flex items-center gap-1`}
                  >
                    <button
                      type="button"
                      onClick={() => triggerRightClickAt(cursorPosRef.current.x, cursorPosRef.current.y)}
                      className="h-7 px-2.5 rounded-full bg-white/10 hover:bg-white/20 text-[#f8fafc] text-[10.5px] font-mono font-bold flex items-center gap-1 cursor-pointer"
                      title={isBg ? 'Десен клик при курсора' : 'Right-Click at cursor'}
                    >
                      <MousePointerClick className="w-3 h-3 text-[#22d3ee]" />
                      <span>R-Click</span>
                    </button>
                    <button
                      type="button"
                      onClick={() => {
                        setInputMode('keyboard');
                        window.setTimeout(() => keyboardInputRef.current?.focus(), 40);
                      }}
                      className="w-7 h-7 rounded-full bg-white/10 hover:bg-white/20 text-[#f8fafc] flex items-center justify-center cursor-pointer"
                      title={isBg ? 'Клавиатура' : 'Keyboard input'}
                    >
                      <Keyboard className="w-3.5 h-3.5 text-[#a78bfa]" />
                    </button>
                    <button
                      type="button"
                      onClick={() => setShowQuickActions((prev) => !prev)}
                      className={`w-7 h-7 rounded-full flex items-center justify-center cursor-pointer ${
                        showQuickActions
                          ? 'bg-[#8b5cf6] text-white'
                          : 'bg-white/10 hover:bg-white/20 text-[#f8fafc]'
                      }`}
                      title={isBg ? 'Бързи действия' : 'Quick Actions'}
                    >
                      <Sparkles className="w-3.5 h-3.5" />
                    </button>
                  </div>
                )}
              </>
            ) : (
              <div className="flex flex-col items-center gap-3 text-[#94a3b8] p-6 text-center">
                <Monitor className="w-12 h-12 text-[#475569]" />
                <p className="text-sm text-[#cbd5e1] max-w-sm">
                  {isBg
                    ? 'Устройството е офлайн. Стартирайте компютъра, за да гледате и управлявате екрана.'
                    : 'Device is offline. Wake the PC to view and control its screen.'}
                </p>
              </div>
            )}
          </div>

          {/* Common PC Quick Actions Strip (With Scroll Arrows & Quick Macro Keys) */}
          {showQuickActions && isDeviceOnline && (
            <div className="motion-fade-in glass-liquid-subtle border-t border-[var(--surface-border-subtle)] px-3.5 py-2.5 shrink-0 overflow-hidden">
                <div className="flex items-center justify-between gap-2 mb-1.5 flex-wrap">
                  <span className="text-[11px] font-display font-bold ink-secondary flex items-center gap-1.5">
                    <Cpu className="w-3.5 h-3.5 text-[var(--theme-accent)]" />
                    {isBg ? 'Бързи действия (1 докосване)' : 'PC Quick Actions (1-Tap)'}
                  </span>
                  <div className="flex items-center gap-1 flex-wrap">
                    {(
                      [
                        { keys: 'enter', label: 'Enter' },
                        { keys: 'esc', label: 'Esc' },
                        { keys: 'backspace', label: 'Backspace' },
                        { keys: 'tab', label: 'Tab' },
                        { keys: 'ctrl,c', label: 'Ctrl+C' },
                        { keys: 'ctrl,v', label: 'Ctrl+V' },
                      ] as const
                    ).map((macro) => (
                      <button
                        key={macro.keys}
                        type="button"
                        onClick={() =>
                          dispatchPcAction(
                            { type: 'key_combo', keys: macro.keys },
                            isBg ? `Клавиш ${macro.label}` : `Sent ${macro.label}`
                          )
                        }
                        className="px-2 py-0.5 rounded-full liquid-control-pill text-[10px] font-mono ink-primary cursor-pointer"
                      >
                        {macro.label}
                      </button>
                    ))}
                  </div>
                </div>

                <div className="relative flex items-center gap-1">
                  <button
                    type="button"
                    onClick={() =>
                      quickActionsScrollRef.current?.scrollBy({ left: -220, behavior: 'smooth' })
                    }
                    aria-label={isBg ? 'Превърти наляво' : 'Scroll quick actions left'}
                    className="hidden sm:flex w-7 h-7 rounded-full liquid-control-pill items-center justify-center ink-secondary hover:ink-primary shrink-0 cursor-pointer"
                  >
                    <ChevronLeft className="w-3.5 h-3.5" />
                  </button>
                  <div
                    ref={quickActionsScrollRef}
                    className="flex-1 flex items-center gap-2 overflow-x-auto no-scrollbar pb-0.5 scroll-smooth"
                  >
                    {commonQuickActions.map((item) => {
                      const IconComponent = item.icon;
                      return (
                        <button
                          key={item.id}
                          type="button"
                          onClick={item.onClick}
                          className={`shrink-0 px-3 py-1.5 rounded-full border text-xs font-display font-semibold flex items-center gap-1.5 transition-all active:scale-95 cursor-pointer ${item.color}`}
                        >
                          <IconComponent className="w-3.5 h-3.5 shrink-0" />
                          <span className="whitespace-nowrap">{item.label}</span>
                          <span className="text-[10px] opacity-65 font-mono hidden sm:inline">
                            {item.shortcut}
                          </span>
                        </button>
                      );
                    })}
                  </div>
                  <button
                    type="button"
                    onClick={() =>
                      quickActionsScrollRef.current?.scrollBy({ left: 220, behavior: 'smooth' })
                    }
                    aria-label={isBg ? 'Превърти надясно' : 'Scroll quick actions right'}
                    className="hidden sm:flex w-7 h-7 rounded-full liquid-control-pill items-center justify-center ink-secondary hover:ink-primary shrink-0 cursor-pointer"
                  >
                    <ChevronRight className="w-3.5 h-3.5" />
                  </button>
                </div>
            </div>
          )}

          {/* Built-in AI PC Command Text Box & Direct Keyboard Bar */}
          {isDeviceOnline && (
            <div className="glass-liquid-subtle border-t border-[var(--surface-border-subtle)] px-3 sm:px-4 py-3 shrink-0 space-y-2">
              {/* AI Status Reply Banner + Explicit 1-Tap Approval for Proposed Actions */}
              {(aiStatusReply || pendingAiActions.length > 0) && (
                <div className="motion-fade-in flex flex-wrap items-center justify-between gap-2 px-3.5 py-1.5 rounded-2xl bg-[var(--theme-accent)]/12 border border-[var(--theme-accent)]/30 text-xs ink-primary">
                    <div className="flex items-center gap-2 min-w-0 flex-1">
                      <Sparkles className="w-3.5 h-3.5 text-[var(--theme-accent)] shrink-0" />
                      <span className="truncate">{aiStatusReply}</span>
                    </div>
                    <div className="flex items-center gap-1.5 shrink-0">
                      {pendingAiActions.length > 0 && (
                        <button
                          type="button"
                          onClick={async () => {
                            const toRun = pendingAiActions;
                            setPendingAiActions([]);
                            for (const act of toRun) {
                              showRemoteActionRipple(act);
                              await dispatchPcAction(
                                act,
                                isBg
                                  ? `Изпълнено ИИ действие: ${act.type || 'action'}`
                                  : `Executed AI action: ${act.type || 'action'}`
                              );
                            }
                          }}
                          className="px-3 py-1 rounded-full bg-emerald-500/20 hover:bg-emerald-500/30 border border-emerald-500/35 text-emerald-700 dark:text-emerald-300 text-[11px] font-display font-bold cursor-pointer"
                        >
                          {isBg
                            ? `Потвърди (${pendingAiActions.length})`
                            : `Approve & Run (${pendingAiActions.length})`}
                        </button>
                      )}
                      <button
                        type="button"
                        onClick={() => {
                          setAiStatusReply(null);
                          setPendingAiActions([]);
                        }}
                        className="ink-secondary hover:ink-primary shrink-0 p-1 cursor-pointer"
                        aria-label={isBg ? 'Затвори' : 'Dismiss'}
                      >
                        <X className="w-3.5 h-3.5" />
                      </button>
                    </div>
                </div>
              )}

              {/* Mode Switcher + Input Form */}
              <div className="flex flex-col sm:flex-row items-stretch sm:items-center gap-2">
                <div className="flex items-center liquid-terminal-entry p-1 rounded-full border border-[var(--surface-border-subtle)] shrink-0">
                  <button
                    type="button"
                    onClick={() => setInputMode('ai')}
                    className={`flex-1 sm:flex-initial px-3 py-1.5 rounded-full text-xs font-display font-bold flex items-center justify-center gap-1.5 transition-all cursor-pointer ${
                      inputMode === 'ai'
                        ? 'liquid-hero-btn preserve-white'
                        : 'ink-secondary hover:ink-primary'
                    }`}
                  >
                    <Sparkles className="w-3.5 h-3.5" />
                    <span>{isBg ? 'ИИ Управление' : 'AI PC Control'}</span>
                  </button>
                  <button
                    type="button"
                    onClick={() => setInputMode('keyboard')}
                    className={`flex-1 sm:flex-initial px-3 py-1.5 rounded-full text-xs font-display font-bold flex items-center justify-center gap-1.5 transition-all cursor-pointer ${
                      inputMode === 'keyboard'
                        ? 'liquid-hero-btn preserve-white'
                        : 'ink-secondary hover:ink-primary'
                    }`}
                  >
                    <Keyboard className="w-3.5 h-3.5" />
                    <span>{isBg ? 'Клавиатура' : 'Direct Type'}</span>
                  </button>
                </div>

                {inputMode === 'ai' ? (
                  <form
                    onSubmit={(e) => {
                      e.preventDefault();
                      handleSendAiCommand();
                    }}
                    className="flex-1 flex items-center gap-2"
                  >
                    <div className="relative flex-1">
                      <Sparkles className="w-4 h-4 text-[var(--theme-accent)] absolute left-3.5 top-1/2 -translate-y-1/2 pointer-events-none z-10" />
                      <input
                        ref={aiInputRef}
                        type="text"
                        value={aiPrompt}
                        onChange={(e) => setAiPrompt(e.target.value)}
                        placeholder={
                          isBg
                            ? 'Кажете на ИИ какво да направи на ПК (напр. "Отвори Task Manager")...'
                            : 'Tell AI what to do on your PC (e.g. "Open Task Manager", "Show desktop")...'
                        }
                        className="w-full liquid-terminal-entry border border-[var(--surface-border-subtle)] rounded-full pl-10 pr-3.5 py-2 text-xs sm:text-sm ink-primary placeholder:opacity-55 focus:outline-none focus:border-[var(--theme-accent)]"
                      />
                    </div>
                    <button
                      type="submit"
                      disabled={isAiBusy || !aiPrompt.trim()}
                      className="px-4 py-2 rounded-full liquid-hero-btn preserve-white text-xs sm:text-sm font-display font-bold flex items-center gap-1.5 disabled:opacity-45 transition-all shrink-0 cursor-pointer"
                    >
                      {isAiBusy ? (
                        <Loader2 className="w-4 h-4 animate-spin" />
                      ) : (
                        <Send className="w-3.5 h-3.5" />
                      )}
                      <span>{isBg ? 'Изпълни' : 'Run AI'}</span>
                    </button>
                    <button
                      type="button"
                      onClick={async () => {
                        let rawFrame = getLatestScreenFrame();
                        if ((!rawFrame || rawFrame.byteLength === 0) && usingOffscreenRef.current && onCaptureOffscreenSnapshotRef.current) {
                          rawFrame = await onCaptureOffscreenSnapshotRef.current(0.85);
                        }
                        let base64 = '';
                        if (rawFrame && rawFrame.byteLength > 0) {
                          const bytes = new Uint8Array(rawFrame);
                          let bin = '';
                          const chunk = 0x8000;
                          for (let i = 0; i < bytes.length; i += chunk) {
                            bin += String.fromCharCode(...bytes.subarray(i, i + chunk));
                          }
                          base64 = btoa(bin);
                        }
                        useUIStore.getState().openAiCompanionWith({
                          scope: 'single',
                          targetHostIds: [device.id],
                          attachScreen: !base64,
                          attachedImage: base64
                            ? { hostId: device.id, hostName: device.name, mime: 'image/jpeg', base64 }
                            : undefined,
                          prompt:
                            aiPrompt.trim() ||
                            (isBg
                              ? `Анализирай какво се вижда в момента на екрана на ${device.name} и помогни при нужда.`
                              : `Analyze what is currently visible on ${device.name}'s screen and help with any issues.`),
                          autoSend: false,
                        });
                        onClose();
                      }}
                      className="px-3 py-2 rounded-full liquid-control-pill border border-violet-400/40 text-violet-300 text-xs font-display font-bold flex items-center gap-1.5 shrink-0 cursor-pointer"
                      title={isBg ? 'Отвори екрана в AI Companion (Vision)' : 'Send live screen to AI Companion (Vision)'}
                    >
                      <Sparkles className="w-3.5 h-3.5" />
                      <span className="hidden md:inline">{isBg ? 'Към AI Tab' : 'In AI Tab'}</span>
                    </button>
                  </form>
                ) : (
                  <form onSubmit={handleSendKeyboardText} className="flex-1 flex items-center gap-2">
                    <div className="relative flex-1">
                      <Keyboard className="w-4 h-4 ink-muted absolute left-3.5 top-1/2 -translate-y-1/2 pointer-events-none z-10" />
                      <input
                        ref={keyboardInputRef}
                        type="text"
                        value={keyboardText}
                        onChange={(e) => setKeyboardText(e.target.value)}
                        placeholder={
                          isBg
                            ? 'Въведете текст директно към активния прозорец на компютъра...'
                            : 'Type text directly into the active window on the PC...'
                        }
                        className="w-full liquid-terminal-entry border border-[var(--surface-border-subtle)] rounded-full pl-10 pr-3.5 py-2 text-xs sm:text-sm ink-primary placeholder:opacity-55 focus:outline-none focus:border-[var(--theme-accent)]"
                      />
                    </div>
                    <button
                      type="button"
                      onClick={() => setPressEnterOnType((prev) => !prev)}
                      className={`px-2.5 py-2 rounded-full border text-[11px] font-mono font-bold transition shrink-0 cursor-pointer ${
                        pressEnterOnType
                          ? 'bg-[var(--theme-accent)]/16 text-[var(--theme-accent)] border-[var(--theme-accent)]/40'
                          : 'liquid-control-pill ink-muted'
                      }`}
                      title={
                        pressEnterOnType
                          ? isBg
                            ? 'Натисни Enter след текста (Вкл.)'
                            : 'Press Enter after typing (On)'
                          : isBg
                          ? 'Без Enter след текста (Изкл.)'
                          : 'Do not press Enter after typing (Off)'
                      }
                    >
                      +↵
                    </button>
                    <button
                      type="submit"
                      disabled={!keyboardText.trim()}
                      className="px-4 py-2 rounded-full liquid-hero-btn preserve-white text-xs sm:text-sm font-display font-bold flex items-center gap-1.5 disabled:opacity-45 transition-colors shrink-0 cursor-pointer"
                    >
                      <CornerDownLeft className="w-3.5 h-3.5" />
                      <span>{isBg ? 'Напиши' : 'Type'}</span>
                    </button>
                  </form>
                )}
              </div>

              {/* Quick AI Prompt Chips */}
              {inputMode === 'ai' && (
                <div className="flex items-center gap-1.5 overflow-x-auto no-scrollbar pt-0.5">
                  <span className="text-[10.5px] font-display font-semibold ink-muted shrink-0 mr-1">
                    {isBg ? 'Опитайте:' : 'Try AI:'}
                  </span>
                  {aiSuggestions.map((suggestion) => (
                    <button
                      key={suggestion}
                      type="button"
                      disabled={isAiBusy}
                      onClick={() => handleSendAiCommand(suggestion)}
                      className="shrink-0 px-2.5 py-1 rounded-full liquid-control-pill text-[11px] ink-secondary hover:ink-primary transition-colors cursor-pointer"
                    >
                      {suggestion}
                    </button>
                  ))}
                </div>
              )}
            </div>
          )}

          {/* Footer Status */}
          <div className="px-4 py-2 glass-liquid-subtle border-t border-[var(--surface-border-subtle)] flex flex-wrap items-center justify-between gap-2 text-[11px] ink-muted shrink-0">
            <div className="flex items-center gap-3.5">
              {(() => {
                const isEncryptedWs = wsUrl
                  ? wsUrl.startsWith('wss://')
                  : typeof window !== 'undefined' && window.location.protocol === 'https:';
                const secureShield = isVaultEncrypted || isEncryptedWs;
                const badgeText = isVaultEncrypted
                  ? isEncryptedWs
                    ? 'WSS + ChaCha20-Poly1305 AEAD'
                    : isBg
                    ? 'E2E ChaCha20-Poly1305 AEAD'
                    : 'ChaCha20-Poly1305 AEAD'
                  : isEncryptedWs
                  ? isBg
                    ? 'Криптиран WSS (TLS) Поток'
                    : 'Encrypted WSS (TLS) Stream'
                  : isBg
                  ? 'HMAC-SHA256 Локален Поток (LAN)'
                  : 'HMAC-Authenticated LAN Stream';
                return (
                  <span className={`flex items-center gap-1.5 ${isVaultEncrypted ? 'text-emerald-600 dark:text-emerald-300 font-semibold' : ''}`}>
                    <Shield className={`w-3.5 h-3.5 ${secureShield ? 'text-emerald-500' : 'text-[var(--theme-accent)]'}`} />
                    {badgeText}
                  </span>
                );
              })()}
              <span className="hidden sm:flex items-center gap-1.5">
                <Terminal className="w-3.5 h-3.5 text-[var(--theme-accent)]" />
                {isBg ? 'Протокол: AI-NET/3.0' : 'Protocol: AI-NET/3.0'}
              </span>
              <span className="hidden lg:inline font-mono text-[10px] opacity-75">
                F · P · Q · +/- · Esc
              </span>
            </div>
            <div className="flex items-center gap-3 font-mono">
              <span className="text-[var(--theme-accent)] font-semibold tabular-nums">
                {isBg ? 'Курсор' : 'Cursor'}:{' '}
                <span ref={footerCursorRef}>
                  {Math.round((cursorPosRef.current.x / 100) * (canvasNatSizeRef.current.width || 1920))}×
                  {Math.round((cursorPosRef.current.y / 100) * (canvasNatSizeRef.current.height || 1080))}
                </span>
              </span>
              <span>{device.ip}:{device.port || 8765}</span>
            </div>
          </div>
        </div>
      </div>
  );
};
