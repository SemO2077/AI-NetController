import React, { useState, useEffect, useRef, useCallback } from 'react';
import { Shield, Terminal } from 'lucide-react';
import type {
  HostDevice,
  StreamFpsOption,
  StreamQualityMode,
} from '../../types';
import type { ScreenAspectPreset } from '../../utils/viewportScale';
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
  type ScreenTilesPayload,
} from '../../store/screenStore';
import { useUIStore } from '../../store/uiStore';
import { useFleetStore } from '../../store/fleetStore';
import { useWorkerStore } from '../../store/workerStore';
import { usePresence } from '../ui/Presence';
import {
  buildHostWsUri,
  getStoredAuthToken,
  isDeviceRemembered,
  pairHostWithPin,
  saveAuthToken,
  setRememberDevice,
} from '../../services/securityService';
import { copyToClipboard } from '../../utils/clipboard';
import { useTranslation } from '../../i18n/useTranslation';
import {
  computeAdvertisedCodecs,
  computeNegotiatedResolution,
  computeNormalizedPointerCoords,
  isDeviceReachableForStream,
  safeCloseDrawable,
  shouldSendStreamEnabled,
  shouldTriggerWatchdogSync,
  type CodecPreference,
} from '../../utils/streamStateMachine';
import {
  STREAM_QUALITY_PRESETS,
  StreamAiKeyboardDock,
  StreamDiagnosticsOverlay,
  StreamHeader,
  StreamOpticsPopover,
  StreamQuickActionsDrawer,
  StreamReconnectOverlay,
  StreamViewportCanvas,
  type ClickRipple,
  type ContextMenuState,
  type DisplayOption,
  type ExtendedQualityPreset,
  type ScalingMode,
} from './stream';

export interface ScreenViewerModalProps {
  isOpen?: boolean;
  device: HostDevice | null;
  onClose: () => void;
  isCapturing?: boolean;
  isConnected?: boolean;
  isConnecting?: boolean;
  isReconnecting?: boolean;
  reconnectAttempt?: number;
  lastDisconnectMessage?: string | null;
  wsUrl?: string;
  availableDisplays?: DisplayOption[];
  activeDisplayIndex?: number;
  lastHostClipboard?: { text: string; updatedAt: number } | null;
  isVaultEncrypted?: boolean;
  onConnectWs?: (url?: string) => void;
  onReconnectNow?: () => void;
  onRetryH264?: () => void;
  onSendWol?: (device: HostDevice) => void;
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

export const ScreenViewerModal: React.FC<ScreenViewerModalProps> = ({
  isOpen = true,
  device,
  onClose,
  isCapturing: externalCapturing = false,
  isConnected,
  isConnecting = false,
  isReconnecting = false,
  reconnectAttempt = 0,
  lastDisconnectMessage = null,
  wsUrl,
  availableDisplays = [],
  activeDisplayIndex = 1,
  lastHostClipboard = null,
  isVaultEncrypted = false,
  onConnectWs,
  onReconnectNow,
  onRetryH264,
  onSendWol,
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
  const workerCanvasAttached = useWorkerStore((s) => s.canvasAttached);

  // Stream Optics & Mode State
  const [opticsOpen, setOpticsOpen] = useState(false);
  const [diagnosticsOpen, setDiagnosticsOpen] = useState(false);
  const [quickActionsOpen, setQuickActionsOpen] = useState(false);
  const [dockOpen, setDockOpen] = useState(false);
  const [viewOnly, setViewOnly] = useState(false);
  const [directKeyboardCapture, setDirectKeyboardCapture] = useState(false);

  const [quality, setQuality] = useState<ExtendedQualityPreset>('1080p');
  const [qualityMode, setQualityMode] = useState<StreamQualityMode>('balanced');
  const [codecPreference, setCodecPreference] = useState<CodecPreference>('auto');
  const [targetFps, setTargetFps] = useState<StreamFpsOption>(60);
  const [aspectPreset, setAspectPreset] = useState<ScreenAspectPreset>('fit');
  const [scalingMode, setScalingMode] = useState<ScalingMode>('fit');
  const [zoomFactor, setZoomFactor] = useState<number>(1);
  const [panOffset, setPanOffset] = useState<{ x: number; y: number }>({ x: 0, y: 0 });
  const [isFullscreen, setIsFullscreen] = useState(false);
  const [isTheaterMode, setIsTheaterMode] = useState(false);
  const [hudVisible, setHudVisible] = useState(true);

  const [localCapturing, setLocalCapturing] = useState(false);
  const [isPaused, setIsPaused] = useState(false);
  const [isTabHidden, setIsTabHidden] = useState(
    () => typeof document !== 'undefined' && document.visibilityState === 'hidden'
  );
  const [codecCaps, setCodecCaps] = useState(() => getLatestCodecCaps());
  const [canvasEpoch, setCanvasEpoch] = useState(0);
  const [fallbackCanvasReady, setFallbackCanvasReady] = useState(false);
  const [stageSize, setStageSize] = useState<{ width: number; height: number }>({ width: 0, height: 0 });
  const [streamResolution, setStreamResolution] = useState<{ width: number; height: number } | null>(null);
  const [streamTimedOut, setStreamTimedOut] = useState(false);
  const [hasFrame, setHasFrame] = useState(false);

  // Pairing / Auth State
  const targetWsUri = device ? buildHostWsUri(device.ip, device.port || 8765) : '';
  const [inlinePin, setInlinePin] = useState('');
  const [rememberDevice, setRememberDeviceState] = useState<boolean>(() =>
    targetWsUri ? isDeviceRemembered(targetWsUri) : false
  );
  const [isPairingInline, setIsPairingInline] = useState(false);
  const [inlinePairError, setInlinePairError] = useState<string | null>(null);

  // AI & Keyboard Dock State
  const [inputMode, setInputMode] = useState<'ai' | 'keyboard'>('ai');
  const [aiPrompt, setAiPrompt] = useState('');
  const [isAiBusy, setIsAiBusy] = useState(false);
  const [aiStatusReply, setAiStatusReply] = useState<string | null>(null);
  const [pendingAiActions, setPendingAiActions] = useState<Array<Record<string, any>>>([]);
  const [keyboardText, setKeyboardText] = useState('');
  const [pressEnterOnType, setPressEnterOnType] = useState(true);
  const [showGestureHint, setShowGestureHint] = useState(true);
  const [lastActionFeedback, setLastActionFeedback] = useState<string | null>(null);

  // Interaction State
  const [ripples, setRipples] = useState<ClickRipple[]>([]);
  const [holdIndicator, setHoldIndicator] = useState<{ xPct: number; yPct: number } | null>(null);
  const [contextMenu, setContextMenu] = useState<ContextMenuState | null>(null);

  const isCapturing = localCapturing || externalCapturing;
  const isWsReady = isConnected !== false;
  // P0-3 Fix: active authenticated WS immediately marks device reachable/online
  const isDeviceOnline = isDeviceReachableForStream(
    device as { isOnline?: boolean; status?: string } | null,
    isWsReady
  );

  // Refs
  const modalRootRef = useRef<HTMLDivElement>(null);
  const screenStageRef = useRef<HTMLDivElement>(null);
  const canvasRef = useRef<HTMLCanvasElement>(null);
  const canvasCtxRef = useRef<CanvasRenderingContext2D | null>(null);
  const canvasElForCtxRef = useRef<HTMLCanvasElement | null>(null);
  const canvasNatSizeRef = useRef<{ width: number; height: number }>({ width: 1920, height: 1080 });
  const cursorPosRef = useRef<{ x: number; y: number }>({ x: 50, y: 50 });
  const cursorMarkerRef = useRef<HTMLDivElement>(null);
  const cursorCoordsRef = useRef<HTMLSpanElement>(null);
  const footerCursorRef = useRef<HTMLSpanElement>(null);
  const aiInputRef = useRef<HTMLInputElement>(null);
  const keyboardInputRef = useRef<HTMLInputElement>(null);
  const aiAbortRef = useRef<AbortController | null>(null);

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
  const lastMouseMoveSentRef = useRef<number>(0);
  const mouseLeftDownRef = useRef(false);
  const holdTimerRef = useRef<number | null>(null);
  const holdIndicatorTimerRef = useRef<number | null>(null);
  const theaterHideTimerRef = useRef<number | null>(null);
  const timersRef = useRef<Set<number>>(new Set());
  const lastClipboardSeenRef = useRef<number>(0);
  const lastImmediateRenegotiateAtRef = useRef<number>(0);
  const streamWasActiveRef = useRef(false);

  const activeTouchesRef = useRef<Map<number, { x: number; y: number }>>(new Map());
  const twoTouchRef = useRef<{
    startDist: number;
    startZoom: number;
    prevMidX: number;
    prevMidY: number;
    startPanX: number;
    startPanY: number;
    mode: 'undecided' | 'pinch-pan' | 'scroll';
  } | null>(null);
  const touchDownInfoRef = useRef<{
    startX: number;
    startY: number;
    xPct: number;
    yPct: number;
    nx: number;
    ny: number;
    holdTriggered: boolean;
    pointerId: number;
  } | null>(null);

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

  useEffect(() => {
    if (targetWsUri) {
      setRememberDeviceState(isDeviceRemembered(targetWsUri));
    }
  }, [targetWsUri]);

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
      if (theaterHideTimerRef.current !== null) {
        window.clearTimeout(theaterHideTimerRef.current);
      }
    };
  }, []);

  const showFeedback = useCallback((msg: string) => {
    setLastActionFeedback(msg);
  }, []);

  useEffect(() => {
    if (!lastActionFeedback) return;
    const timer = window.setTimeout(() => setLastActionFeedback(null), 2400);
    return () => window.clearTimeout(timer);
  }, [lastActionFeedback]);

  // GPU-composited cursor DOM update (translate3d — zero layout/paint thrash!)
  const getRenderedScreenRect = useCallback(() => {
    const canvas = canvasRef.current;
    if (!canvas) {
      return screenStageRef.current?.getBoundingClientRect() ?? null;
    }
    const rect = canvas.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0 || scalingMode === 'fill' || aspectPreset === 'fill') {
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
  }, [aspectPreset, scalingMode]);

  const updateCursorDom = useCallback(
    (xPct: number, yPct: number) => {
      cursorPosRef.current = { x: xPct, y: yPct };
      const natW = canvasNatSizeRef.current.width || 1920;
      const natH = canvasNatSizeRef.current.height || 1080;
      const pxX = Math.round((xPct / 100) * natW);
      const pxY = Math.round((yPct / 100) * natH);
      const stage = screenStageRef.current;
      if (cursorMarkerRef.current && stage) {
        const xPx = (xPct / 100) * stage.clientWidth;
        const yPx = (yPct / 100) * stage.clientHeight;
        cursorMarkerRef.current.style.transform = `translate3d(${xPx.toFixed(1)}px, ${yPx.toFixed(1)}px, 0)`;
      }
      if (cursorCoordsRef.current) {
        cursorCoordsRef.current.textContent = `${pxX},${pxY}`;
      }
      if (footerCursorRef.current) {
        footerCursorRef.current.textContent = `${pxX}×${pxY}`;
      }
    },
    []
  );

  const addRipple = useCallback(
    (xPct: number, yPct: number, button: 'left' | 'right' | 'double', label: string) => {
      const id = Date.now() + Math.random();
      setRipples((prev) => [...prev.slice(-3), { id, xPct, yPct, button, label }]);
      scheduleTimer(() => {
        setRipples((prev) => prev.filter((r) => r.id !== id));
      }, 650);
    },
    [scheduleTimer]
  );

  const clampPan = useCallback(
    (x: number, y: number, zoom: number) => {
      if (zoom <= 1.001) return { x: 0, y: 0 };
      const stage = screenStageRef.current;
      const maxX = stage ? (stage.clientWidth * (zoom - 1)) / 2 : 600;
      const maxY = stage ? (stage.clientHeight * (zoom - 1)) / 2 : 400;
      return {
        x: Math.max(-maxX, Math.min(maxX, x)),
        y: Math.max(-maxY, Math.min(maxY, y)),
      };
    },
    []
  );

  const applyZoom = useCallback(
    (nextZoom: number) => {
      const clamped = Math.max(1, Math.min(4, nextZoom));
      setZoomFactor(clamped);
      setPanOffset((prev) => clampPan(prev.x, prev.y, clamped));
    },
    [clampPan]
  );

  // Sync clipboard received from host
  useEffect(() => {
    if (!isOpen || !lastHostClipboard || lastHostClipboard.updatedAt === lastClipboardSeenRef.current) {
      return;
    }
    lastClipboardSeenRef.current = lastHostClipboard.updatedAt;
    if (lastHostClipboard.text) {
      copyToClipboard(lastHostClipboard.text);
      const preview = lastHostClipboard.text.slice(0, 32).replace(/\s+/g, ' ');
      showFeedback(
        isBg
          ? `Клипборд (${lastHostClipboard.text.length}): "${preview}"`
          : `Pulled (${lastHostClipboard.text.length} chars): "${preview}"`
      );
    } else {
      showFeedback(isBg ? 'Клипбордът на PC е празен' : 'Remote PC clipboard is empty');
    }
  }, [isOpen, lastHostClipboard, isBg, showFeedback]);

  // Execute PC control actions strictly over authenticated WebSocket (no hardcoded /api/pc-control/execute!)
  const dispatchPcAction = useCallback(
    (payload: Record<string, any>, feedbackLabel?: string) => {
      if (!device || !isDeviceOnline) return;
      if (!isWsReady) {
        showFeedback(
          isBg ? 'Няма активна WebSocket връзка' : 'Host WebSocket disconnected — connect first'
        );
        return;
      }

      const isShellAction = payload.type === 'terminal_command' || payload.type === 'shell_exec';
      if (isShellAction) {
        const cmdText = String(payload.command || payload.prompt || '').trim();
        if (!cmdText) return;
        const sent = onSendInputOpcodeRef.current?.(0x03, cmdText);
        if (sent) {
          if (feedbackLabel) showFeedback(feedbackLabel);
        } else {
          showFeedback(isBg ? 'Неуспешно изпращане по WS' : 'Failed to send command over WS');
        }
        return;
      }

      const isAudioOrLock = payload.type === 'media_control' || payload.type === 'lock_pc';
      const sent = onSendInputOpcodeRef.current?.(isAudioOrLock ? 0x09 : 0x08, payload);
      if (sent && feedbackLabel) {
        showFeedback(feedbackLabel);
      } else if (!sent) {
        showFeedback(isBg ? 'Неуспешно изпращане по WS' : 'Failed to dispatch action over WS');
      }
    },
    [device, isBg, isDeviceOnline, isWsReady, showFeedback]
  );

  // Pair & Connect handler with opt-in Remember Device toggle
  const handleInlinePairOrConnect = async (e?: React.FormEvent) => {
    if (e) e.preventDefault();
    if (!device || isPairingInline) return;
    const targetWs = buildHostWsUri(device.ip, device.port || 8765);
    setInlinePairError(null);
    setRememberDevice(targetWs, rememberDevice);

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
        saveAuthToken(tok, targetWs, rememberDevice);
        setInlinePin('');
        onConnectWs?.(targetWs);
        showFeedback(isBg ? '✓ Успешно сдвоен! Свързване...' : '✓ Paired! Connecting...');
      } else {
        setInlinePairError(
          isBg ? 'Невалиден PIN или агентът не отговаря.' : 'Invalid PIN or host agent unreachable.'
        );
      }
    } catch {
      setInlinePairError(
        isBg ? 'Грешка при връзка с хост агента.' : 'Error communicating with host agent.'
      );
    } finally {
      setIsPairingInline(false);
    }
  };

  // Pointer helpers (normalized [0,1] coords for multi-monitor/scaled parity)
  const computePointer = useCallback(
    (clientX: number, clientY: number) => {
      const rect = getRenderedScreenRect();
      const { xPct, yPct, nx, ny } = computeNormalizedPointerCoords(clientX, clientY, rect);
      const natW = canvasNatSizeRef.current.width > 0 ? canvasNatSizeRef.current.width : 1920;
      const natH = canvasNatSizeRef.current.height > 0 ? canvasNatSizeRef.current.height : 1080;
      return {
        xPct,
        yPct,
        nx,
        ny,
        pxX: Math.round(nx * natW),
        pxY: Math.round(ny * natH),
      };
    },
    [getRenderedScreenRect]
  );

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

  const dispatchAbsMove = useCallback(
    (nx: number, ny: number, pxX: number, pxY: number) => {
      if (onSendBinaryInputRef.current?.(packAbsMouseMove(nx, ny))) {
        return;
      }
      onSendInputOpcodeRef.current?.(0x08, {
        type: 'mouse_move',
        nx,
        ny,
        x: pxX,
        y: pxY,
      });
    },
    []
  );

  const triggerClickAt = useCallback(
    (button: 'left' | 'right' | 'double', nx: number, ny: number, pxX: number, pxY: number, xPct: number, yPct: number) => {
      updateCursorDom(xPct, yPct);
      addRipple(
        xPct,
        yPct,
        button,
        button === 'right'
          ? isBg ? 'Десен' : 'Right'
          : button === 'double'
          ? isBg ? 'Двоен' : 'Double'
          : isBg ? 'Ляв' : 'Left'
      );
      dispatchPcAction({
        type: 'mouse_click',
        button,
        nx,
        ny,
        x: pxX,
        y: pxY,
      });
    },
    [addRipple, dispatchPcAction, isBg, updateCursorDom]
  );

  const openQuickMenuAt = useCallback(
    (xPct: number, yPct: number, nx: number, ny: number) => {
      const natW = canvasNatSizeRef.current.width || 1920;
      const natH = canvasNatSizeRef.current.height || 1080;
      setContextMenu({
        xPct,
        yPct,
        nx,
        ny,
        pxX: Math.round(nx * natW),
        pxY: Math.round(ny * natH),
      });
    },
    []
  );

  // Desktop + Touch Input Handlers (P0-5 + drag/scroll/single-fire double-click/Shift+RClick)
  const handlePointerDown = (e: React.PointerEvent<HTMLDivElement>) => {
    if (!device || !isDeviceOnline || !isWsReady || isPaused || viewOnly) return;
    if (
      (e.target as HTMLElement).closest(
        '[data-context-menu="true"],[data-thumb-controls="true"],[data-diagnostics-overlay="true"],[data-optics-popover="true"],[data-quick-actions-drawer="true"],[data-ai-dock="true"]'
      )
    ) {
      return;
    }
    setContextMenu(null);

    if (e.pointerType === 'touch') {
      activeTouchesRef.current.set(e.pointerId, { x: e.clientX, y: e.clientY });
      const count = activeTouchesRef.current.size;
      if (count === 2) {
        clearHoldTimer();
        touchDownInfoRef.current = null;
        const pts = Array.from(activeTouchesRef.current.values());
        twoTouchRef.current = {
          startDist: Math.hypot(pts[0].x - pts[1].x, pts[0].y - pts[1].y),
          startZoom: zoomFactor,
          prevMidX: (pts[0].x + pts[1].x) * 0.5,
          prevMidY: (pts[0].y + pts[1].y) * 0.5,
          startPanX: panOffset.x,
          startPanY: panOffset.y,
          mode: 'undecided',
        };
        return;
      }
      if (count > 2) {
        clearHoldTimer();
        touchDownInfoRef.current = null;
        twoTouchRef.current = null;
        return;
      }

      const pt = computePointer(e.clientX, e.clientY);
      updateCursorDom(pt.xPct, pt.yPct);
      try {
        e.currentTarget.setPointerCapture(e.pointerId);
      } catch { /* ignore */ }
      touchDownInfoRef.current = {
        startX: e.clientX,
        startY: e.clientY,
        xPct: pt.xPct,
        yPct: pt.yPct,
        nx: pt.nx,
        ny: pt.ny,
        holdTriggered: false,
        pointerId: e.pointerId,
      };
      clearHoldTimer();
      holdIndicatorTimerRef.current = window.setTimeout(() => {
        if (touchDownInfoRef.current && !touchDownInfoRef.current.holdTriggered) {
          setHoldIndicator({ xPct: touchDownInfoRef.current.xPct, yPct: touchDownInfoRef.current.yPct });
        }
      }, 150);
      // Fast 500ms hold-to-right-click with haptic feedback for touch
      holdTimerRef.current = window.setTimeout(() => {
        if (touchDownInfoRef.current) {
          touchDownInfoRef.current.holdTriggered = true;
          setHoldIndicator(null);
          try { navigator.vibrate?.(15); } catch { /* ignore */ }
          triggerClickAt('right', pt.nx, pt.ny, pt.pxX, pt.pxY, pt.xPct, pt.yPct);
        }
      }, 500);
      return;
    }

    // Physical mouse mode
    const pt = computePointer(e.clientX, e.clientY);
    updateCursorDom(pt.xPct, pt.yPct);

    if (e.button === 2) {
      e.preventDefault();
      // Shift+RightClick opens local quick menu; normal right-click passes directly to host!
      if (e.shiftKey) {
        openQuickMenuAt(pt.xPct, pt.yPct, pt.nx, pt.ny);
      } else {
        triggerClickAt('right', pt.nx, pt.ny, pt.pxX, pt.pxY, pt.xPct, pt.yPct);
      }
      return;
    }

    if (e.button === 0) {
      try {
        e.currentTarget.setPointerCapture(e.pointerId);
      } catch { /* ignore */ }
      // Avoid emitting an extra left click when browser fires the 2nd press of a double-click
      if (e.detail >= 2) {
        mouseLeftDownRef.current = false;
        return;
      }
      mouseLeftDownRef.current = true;
      dispatchAbsMove(pt.nx, pt.ny, pt.pxX, pt.pxY);
      dispatchPcAction({
        type: 'mouse_down',
        button: 'left',
        nx: pt.nx,
        ny: pt.ny,
        x: pt.pxX,
        y: pt.pxY,
      });
    }
  };

  const handlePointerMove = (e: React.PointerEvent<HTMLDivElement>) => {
    // Auto-reveal HUD in Theater mode when pointer nears top edge
    if (isTheaterMode && e.clientY <= 44 && !hudVisible) {
      setHudVisible(true);
    }

    if (!device || !isDeviceOnline || !isWsReady || isPaused || viewOnly) return;

    if (e.pointerType === 'touch' && activeTouchesRef.current.has(e.pointerId)) {
      activeTouchesRef.current.set(e.pointerId, { x: e.clientX, y: e.clientY });
      if (activeTouchesRef.current.size === 2 && twoTouchRef.current) {
        const pts = Array.from(activeTouchesRef.current.values());
        const dist = Math.hypot(pts[0].x - pts[1].x, pts[0].y - pts[1].y);
        const midX = (pts[0].x + pts[1].x) * 0.5;
        const midY = (pts[0].y + pts[1].y) * 0.5;
        const info = twoTouchRef.current;
        if (info.startDist < 12 && dist >= 12) info.startDist = dist;
        const ratio = info.startDist >= 12 ? dist / info.startDist : 1;
        if (info.mode === 'undecided') {
          if (Math.abs(ratio - 1) > 0.08 || zoomFactor > 1.05) {
            info.mode = 'pinch-pan';
          } else if (Math.abs(midY - info.prevMidY) > 6) {
            info.mode = 'scroll';
          }
        }
        if (info.mode === 'pinch-pan') {
          const nextZoom = Math.max(1, Math.min(4, info.startZoom * ratio));
          const dx = midX - info.prevMidX;
          const dy = midY - info.prevMidY;
          info.prevMidX = midX;
          info.prevMidY = midY;
          setZoomFactor(nextZoom);
          setPanOffset((prev) => clampPan(prev.x + dx, prev.y + dy, nextZoom));
        } else if (info.mode === 'scroll') {
          const dy = Math.round(midY - info.prevMidY);
          if (Math.abs(dy) >= 4) {
            const pt = computePointer(midX, midY);
            onSendInputOpcodeRef.current?.(0x08, {
              type: 'mouse_scroll',
              dx: 0,
              dy,
              nx: pt.nx,
              ny: pt.ny,
            });
            info.prevMidY = midY;
          }
        }
        return;
      }

      if (touchDownInfoRef.current && activeTouchesRef.current.size === 1) {
        const dx = Math.abs(e.clientX - touchDownInfoRef.current.startX);
        const dy = Math.abs(e.clientY - touchDownInfoRef.current.startY);
        if (dx > 12 || dy > 12) {
          clearHoldTimer();
          const pt = computePointer(e.clientX, e.clientY);
          updateCursorDom(pt.xPct, pt.yPct);
          const now = performance.now();
          if (now - lastMouseMoveSentRef.current >= 16) {
            lastMouseMoveSentRef.current = now;
            dispatchAbsMove(pt.nx, pt.ny, pt.pxX, pt.pxY);
          }
        }
      }
      return;
    }

    // Physical mouse move (supports hover AND true drag-and-drop while left button is held!)
    if (hasFrame) {
      const pt = computePointer(e.clientX, e.clientY);
      updateCursorDom(pt.xPct, pt.yPct);
      const now = performance.now();
      if (now - lastMouseMoveSentRef.current >= 16) {
        lastMouseMoveSentRef.current = now;
        dispatchAbsMove(pt.nx, pt.ny, pt.pxX, pt.pxY);
      }
    }
  };

  const handlePointerUp = (e: React.PointerEvent<HTMLDivElement>) => {
    if (e.pointerType === 'touch') {
      activeTouchesRef.current.delete(e.pointerId);
      if (activeTouchesRef.current.size < 2) twoTouchRef.current = null;
      const info = touchDownInfoRef.current;
      if (!info) return;
      touchDownInfoRef.current = null;
      clearHoldTimer();
      try {
        if (e.currentTarget.hasPointerCapture(info.pointerId)) {
          e.currentTarget.releasePointerCapture(info.pointerId);
        }
      } catch { /* ignore */ }
      const dx = Math.abs(e.clientX - info.startX);
      const dy = Math.abs(e.clientY - info.startY);
      if (!info.holdTriggered && dx <= 14 && dy <= 14) {
        const natW = canvasNatSizeRef.current.width || 1920;
        const natH = canvasNatSizeRef.current.height || 1080;
        triggerClickAt(
          'left',
          info.nx,
          info.ny,
          Math.round(info.nx * natW),
          Math.round(info.ny * natH),
          info.xPct,
          info.yPct
        );
      }
      return;
    }

    try {
      if (e.currentTarget.hasPointerCapture(e.pointerId)) {
        e.currentTarget.releasePointerCapture(e.pointerId);
      }
    } catch { /* ignore */ }

    if (e.button === 0 && mouseLeftDownRef.current) {
      mouseLeftDownRef.current = false;
      const pt = computePointer(e.clientX, e.clientY);
      dispatchPcAction({
        type: 'mouse_up',
        button: 'left',
        nx: pt.nx,
        ny: pt.ny,
        x: pt.pxX,
        y: pt.pxY,
      });
    }
  };

  const handlePointerCancel = (e?: React.PointerEvent<HTMLDivElement>) => {
    if (e && e.pointerType === 'touch') {
      activeTouchesRef.current.delete(e.pointerId);
      if (activeTouchesRef.current.size < 2) twoTouchRef.current = null;
    }
    if (mouseLeftDownRef.current) {
      mouseLeftDownRef.current = false;
      onSendInputOpcodeRef.current?.(0x08, { type: 'mouse_up', button: 'left' });
    }
    touchDownInfoRef.current = null;
    clearHoldTimer();
  };

  const handleViewportDoubleClick = (e: React.MouseEvent<HTMLDivElement>) => {
    if (!device || !isDeviceOnline || !isWsReady || isPaused || viewOnly) return;
    if ((e.target as HTMLElement).closest('[data-context-menu="true"],[data-optics-popover="true"],[data-diagnostics-overlay="true"],[data-quick-actions-drawer="true"],[data-ai-dock="true"]')) {
      return;
    }
    const pt = computePointer(e.clientX, e.clientY);
    triggerClickAt('double', pt.nx, pt.ny, pt.pxX, pt.pxY, pt.xPct, pt.yPct);
  };

  const handleWheel = (e: React.WheelEvent<HTMLDivElement>) => {
    if (!device || !isDeviceOnline || !isWsReady || isPaused || viewOnly || !hasFrame) return;
    if (e.ctrlKey) {
      // Smooth Ctrl+Wheel zoom on desktop
      e.preventDefault();
      applyZoom(zoomFactor + (e.deltaY < 0 ? 0.2 : -0.2));
      return;
    }
    const pt = computePointer(e.clientX, e.clientY);
    onSendInputOpcodeRef.current?.(0x08, {
      type: 'mouse_scroll',
      dx: Math.round(-e.deltaX),
      dy: Math.round(-e.deltaY),
      nx: pt.nx,
      ny: pt.ny,
    });
  };

  // Native Browser Fullscreen API synchronization
  useEffect(() => {
    const onFsChange = () => {
      const fsActive = Boolean(document.fullscreenElement);
      setIsFullscreen(fsActive);
      if (!fsActive) setIsTheaterMode(false);
    };
    document.addEventListener('fullscreenchange', onFsChange);
    return () => document.removeEventListener('fullscreenchange', onFsChange);
  }, []);

  const toggleFullscreen = useCallback(async () => {
    const el = modalRootRef.current;
    if (!el) return;
    try {
      if (!document.fullscreenElement && typeof el.requestFullscreen === 'function') {
        await el.requestFullscreen();
      } else if (document.fullscreenElement && typeof document.exitFullscreen === 'function') {
        await document.exitFullscreen();
      } else {
        setIsFullscreen((prev) => !prev);
      }
    } catch {
      setIsFullscreen((prev) => !prev);
    }
  }, []);

  // Auto-hide HUD timer when Theater mode is active
  useEffect(() => {
    if (!isTheaterMode) {
      setHudVisible(true);
      return;
    }
    if (!hudVisible) return;
    if (opticsOpen || diagnosticsOpen || quickActionsOpen) return;
    if (theaterHideTimerRef.current !== null) window.clearTimeout(theaterHideTimerRef.current);
    theaterHideTimerRef.current = window.setTimeout(() => {
      setHudVisible(false);
    }, 3000);
    return () => {
      if (theaterHideTimerRef.current !== null) window.clearTimeout(theaterHideTimerRef.current);
    };
  }, [isTheaterMode, hudVisible, opticsOpen, diagnosticsOpen, quickActionsOpen]);

  // Measure viewport stage size via rAF-throttled ResizeObserver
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
        setStageSize((prev) => (prev.width === width && prev.height === height ? prev : { width, height }));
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
      if (resizeRaf !== null) window.cancelAnimationFrame(resizeRaf);
    };
  }, [isOpen, isFullscreen]);

  // Track visibility & codec capabilities
  useEffect(() => {
    if (typeof document === 'undefined') return;
    const onVisibilityChange = () => setIsTabHidden(document.visibilityState === 'hidden');
    onVisibilityChange();
    document.addEventListener('visibilitychange', onVisibilityChange);
    const unsubCaps = subscribeCodecCaps(setCodecCaps);
    setCodecCaps(getLatestCodecCaps());
    return () => {
      document.removeEventListener('visibilitychange', onVisibilityChange);
      unsubCaps();
    };
  }, []);

  // OffscreenCanvas worker rendering + decoupled main-thread ImageBitmap fallback (P0-4 safe!)
  useEffect(() => {
    if (!isOpen || !device || !isDeviceOnline || !isWsReady) {
      setScreenViewerActive(false);
      setFallbackCanvasReady(false);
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
        setFallbackCanvasReady(false);
        setCanvasEpoch((c) => c + 1);
        return;
      }
      try {
        const offscreen = canvasEl.transferControlToOffscreen();
        transferredCanvases.add(canvasEl);
        usingOffscreenRef.current = true;
        setFallbackCanvasReady(false);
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

    // Fallback: Main-thread ImageBitmap double-buffered rAF canvas render
    usingOffscreenRef.current = false;
    setFallbackCanvasReady(true);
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
        setStreamResolution((prev) => (prev && prev.width === w && prev.height === h ? prev : { width: w, height: h }));
        if (canvasCtxRef.current) {
          canvasCtxRef.current.imageSmoothingEnabled = true;
          canvasCtxRef.current.imageSmoothingQuality = 'high';
        }
      }
      return canvasCtxRef.current;
    };

    const scheduleBitmapPaint = (bitmap: ImageBitmap) => {
      if (readyBitmapRef.current) {
        safeCloseDrawable(readyBitmapRef.current);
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
          safeCloseDrawable(bmp);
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
          for (const b of bitmaps) safeCloseDrawable(b);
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
        const bitmap = await createImageBitmap(blob);
        const decodeUs = Math.round((performance.now() - t0) * 1000);
        if (item.seq > 0) {
          onSendFrameAckRef.current?.(item.seq, decodeUs, pendingFrameRef.current ? 1 : 0, fallbackDroppedDelta);
          fallbackDroppedDelta = 0;
        }
        decodingRef.current = false;
        if (cancelled || isPausedRef.current || isTabHiddenRef.current) {
          safeCloseDrawable(bitmap);
          return;
        }
        scheduleBitmapPaint(bitmap);
        if (pendingFrameRef.current || pendingTilesQueueRef.current.length > 0) {
          void pumpFallbackDecode();
        }
      } catch {
        decodingRef.current = false;
      }
    };

    const unsubFrames = subscribeScreenFrames((bytes, meta) => {
      if (cancelled || isPausedRef.current || isTabHiddenRef.current) return;
      if (pendingFrameRef.current) fallbackDroppedDelta++;
      pendingTilesQueueRef.current.length = 0;
      pendingFrameRef.current = { buffer: bytes, seq: meta?.seq ?? 0, mime: meta?.mime ?? 'image/jpeg' };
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
        for (const t of tilePayload.tiles) safeCloseDrawable(t.bitmap);
        return;
      }
      const nat = canvasNatSizeRef.current;
      if (!fallbackBaseReady || tilePayload.width !== nat.width || tilePayload.height !== nat.height) {
        for (const t of tilePayload.tiles) safeCloseDrawable(t.bitmap);
        onSendInputOpcodeRef.current?.(0xed, {});
        return;
      }
      const ctx = ensureFallbackCtx(tilePayload.width, tilePayload.height);
      if (ctx) {
        for (const t of tilePayload.tiles) ctx.drawImage(t.bitmap, t.x, t.y, t.width, t.height);
      }
      for (const t of tilePayload.tiles) safeCloseDrawable(t.bitmap);
      if (!hasFrameRef.current) {
        hasFrameRef.current = true;
        setHasFrame(true);
        setStreamTimedOut(false);
      }
    });

    const unsubBitmaps = subscribeScreenBitmaps(({ bitmap }) => {
      if (cancelled || isPausedRef.current || isTabHiddenRef.current) {
        safeCloseDrawable(bitmap);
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
      setFallbackCanvasReady(false);
      unsubFrames();
      unsubTiles();
      unsubBitmapTiles();
      unsubBitmaps();
      if (rafIdRef.current !== null) {
        window.cancelAnimationFrame(rafIdRef.current);
        rafIdRef.current = null;
      }
      safeCloseDrawable(readyBitmapRef.current);
      readyBitmapRef.current = null;
      pendingFrameRef.current = null;
      pendingTilesQueueRef.current.length = 0;
      decodingRef.current = false;
    };
  }, [isOpen, device?.id, isDeviceOnline, isWsReady, canvasEpoch]);

  // Build viewport negotiation honoring explicit preset cap (fixes HiDPI override!) and codec selector
  const buildViewportNegotiationPayload = useCallback(() => {
    const preset = STREAM_QUALITY_PRESETS[quality];
    const activeDisp =
      availableDisplays.find((d) => (d.index ?? d.id) === activeDisplayIndex) || availableDisplays[0];
    const srcW = activeDisp?.width || canvasNatSizeRef.current.width || 1920;
    const srcH = activeDisp?.height || canvasNatSizeRef.current.height || 1080;
    const dpr = Math.min(typeof window !== 'undefined' ? window.devicePixelRatio || 1 : 1, 3);

    const { width: targetW, height: targetH } = computeNegotiatedResolution({
      presetMaxW: preset.maxW,
      isNative: preset.isNative,
      srcWidth: srcW,
      srcHeight: srcH,
      zoomFactor,
      stageWidth: stageSize.width,
      dpr,
    });

    const effectiveQualityMode: StreamQualityMode = codecPreference === 'sharp' ? 'sharp' : qualityMode;
    const effectiveQuality =
      effectiveQualityMode === 'sharp'
        ? Math.min(95, preset.q + 4)
        : effectiveQualityMode === 'smooth'
        ? Math.max(45, preset.q - 6)
        : preset.q;

    const codecs = computeAdvertisedCodecs({
      secureContext: codecCaps.secureContext,
      hasVideoDecoder: codecCaps.h264Supported,
      h264Disabled: Boolean(codecCaps.h264Disabled),
      preference: codecPreference,
    });
    const chroma = effectiveQualityMode === 'sharp' ? '444' : effectiveQualityMode === 'smooth' ? '420' : 'auto';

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
      quality_mode: effectiveQualityMode,
    };
  }, [quality, qualityMode, codecPreference, targetFps, zoomFactor, stageSize.width, availableDisplays, activeDisplayIndex, codecCaps]);

  const buildViewportPayloadRef = useRef(buildViewportNegotiationPayload);
  buildViewportPayloadRef.current = buildViewportNegotiationPayload;

  // P0-4 Fix: Gate stream_enabled: true until canvas attachment settles!
  const canvasSettled = usingOffscreenRef.current ? workerCanvasAttached : fallbackCanvasReady;
  const canStreamNow = shouldSendStreamEnabled({
    isOpen: Boolean(isOpen),
    hasDevice: Boolean(device),
    isDeviceOnline,
    isWsReady,
    isPaused,
    isTabHidden,
    canvasSettled,
  });

  useEffect(() => {
    if (!canStreamNow) {
      if (streamWasActiveRef.current) {
        streamWasActiveRef.current = false;
        onSendInputOpcodeRef.current?.(0x0a, { stream_enabled: false });
      }
      return;
    }

    const wasActive = streamWasActiveRef.current;
    streamWasActiveRef.current = true;
    if (!wasActive) {
      lastImmediateRenegotiateAtRef.current = Date.now();
      onSendInputOpcodeRef.current?.(0x0a, buildViewportPayloadRef.current());
      onSendInputOpcodeRef.current?.(0x0d, {});
      onRefreshFrameRef.current?.(undefined, true);
    }

    const recoveryTimer = window.setTimeout(() => {
      if (!hasFrameRef.current && !isPausedRef.current && !isTabHiddenRef.current) {
        onRefreshFrameRef.current?.(undefined, true);
      }
    }, 2500);
    return () => window.clearTimeout(recoveryTimer);
  }, [canStreamNow]);

  // Always send stream_enabled: false on modal close, host switch, or unmount
  useEffect(() => {
    if (!isOpen || !device || !isWsReady) return;
    return () => {
      streamWasActiveRef.current = false;
      onSendInputOpcodeRef.current?.(0x0a, { stream_enabled: false });
    };
  }, [isOpen, device?.id, isWsReady]);

  // Single renegotiation path when H.264 runtime fallback disables H.264
  const prevH264SupportedRef = useRef<boolean>(codecCaps.h264Supported);
  useEffect(() => {
    const wasSupported = prevH264SupportedRef.current;
    prevH264SupportedRef.current = codecCaps.h264Supported;
    if (wasSupported && !codecCaps.h264Supported && canStreamNow && streamWasActiveRef.current) {
      lastImmediateRenegotiateAtRef.current = Date.now();
      onSendInputOpcodeRef.current?.(0x0a, buildViewportPayloadRef.current());
      onRefreshFrameRef.current?.(undefined, true);
    }
  }, [codecCaps.h264Supported, canStreamNow]);

  // Debounced renegotiation when user changes quality/codec/fps/zoom/display
  useEffect(() => {
    if (!canStreamNow || !streamWasActiveRef.current) return;
    const timer = window.setTimeout(() => {
      if (Date.now() - lastImmediateRenegotiateAtRef.current < 180) return;
      onSendInputOpcodeRef.current?.(0x0a, buildViewportNegotiationPayload());
    }, 150);
    return () => window.clearTimeout(timer);
  }, [canStreamNow, buildViewportNegotiationPayload]);

  // Fixed stall watchdog: silent on healthy static desktops!
  useEffect(() => {
    if (!canStreamNow) return;
    let lastAutoSyncAt = 0;
    const watchdog = window.setInterval(() => {
      const stats = getLatestStreamStats();
      const hbHealthy = useWorkerStore.getState().heartbeatStatus === 'healthy';
      const now = Date.now();
      if (
        shouldTriggerWatchdogSync({
          hasFrame: hasFrameRef.current,
          isPaused: isPausedRef.current,
          isTabHidden: isTabHiddenRef.current,
          wsConnected: isWsReady,
          heartbeatHealthy: hbHealthy,
          activeDecodeErrors: stats.activeDecodeErrors ?? 0,
          lastFrameAtMs: stats.lastFrameAtMs,
          lastSyncAtMs: lastAutoSyncAt,
          nowMs: now,
        })
      ) {
        lastAutoSyncAt = now;
        onRefreshFrameRef.current?.(undefined, true);
      }
    }, 1000);
    return () => window.clearInterval(watchdog);
  }, [canStreamNow, isWsReady]);

  // 10s initial frame timeout
  useEffect(() => {
    if (!isOpen || !device || !isDeviceOnline || !isWsReady || hasFrame) {
      setStreamTimedOut(false);
      return;
    }
    const timeoutId = window.setTimeout(() => setStreamTimedOut(true), 10000);
    return () => window.clearTimeout(timeoutId);
  }, [isOpen, device?.id, isDeviceOnline, isWsReady, hasFrame]);

  // Reset transient state on host switch / close
  useEffect(() => {
    aiAbortRef.current?.abort();
    aiAbortRef.current = null;
    setIsAiBusy(false);
    setPendingAiActions([]);
    setAiStatusReply(null);
    setContextMenu(null);
    setInlinePairError(null);
    setStreamResolution(null);
    setPanOffset({ x: 0, y: 0 });
    setZoomFactor(1);
    touchDownInfoRef.current = null;
    mouseLeftDownRef.current = false;
    clearHoldTimer();
  }, [device?.id, isOpen, clearHoldTimer]);

  // Keyboard shortcuts + toggleable Direct Keyboard Capture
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

      // Direct Keyboard Capture forwards keys directly to remote host
      if (directKeyboardCapture && !isEditable && !viewOnly && isWsReady && hasFrameRef.current && !isPausedRef.current) {
        if (e.key === 'Escape' && e.shiftKey) {
          e.preventDefault();
          setDirectKeyboardCapture(false);
          showFeedback(isBg ? 'Клавиатура освободена' : 'Released keyboard capture');
          return;
        }
        e.preventDefault();
        const mods: string[] = [];
        if (e.ctrlKey) mods.push('ctrl');
        if (e.altKey) mods.push('alt');
        if (e.shiftKey) mods.push('shift');
        if (e.metaKey) mods.push('win');
        const keyName = e.key.toLowerCase();
        const isModifierOnly = ['control', 'alt', 'shift', 'meta'].includes(keyName);
        if (!isModifierOnly) {
          if (mods.length > 0 || e.key.length > 1) {
            const combo = [...mods, keyName === ' ' ? 'space' : keyName].join(',');
            onSendInputOpcodeRef.current?.(0x08, { type: 'key_combo', keys: combo });
          } else {
            onSendInputOpcodeRef.current?.(0x08, { type: 'type_text', text: e.key, pressEnter: false });
          }
        }
        return;
      }

      if (e.key === 'Escape') {
        e.preventDefault();
        if (opticsOpen) {
          setOpticsOpen(false);
        } else if (diagnosticsOpen) {
          setDiagnosticsOpen(false);
        } else if (contextMenu) {
          setContextMenu(null);
        } else if (isFullscreen) {
          void toggleFullscreen();
        } else {
          onClose();
        }
        return;
      }

      if (isEditable || e.ctrlKey || e.metaKey || e.altKey) return;

      if (e.key === 'f' || e.key === 'F') {
        e.preventDefault();
        void toggleFullscreen();
      } else if (e.key === 'p' || e.key === 'P') {
        e.preventDefault();
        setIsPaused((prev) => {
          const next = !prev;
          if (!next) onRefreshFrameRef.current?.(undefined, true);
          return next;
        });
      } else if (e.key === 'q' || e.key === 'Q') {
        e.preventDefault();
        setQuickActionsOpen((prev) => !prev);
      } else if (e.key === '+' || e.key === '=') {
        e.preventDefault();
        applyZoom(zoomFactor + 0.25);
      } else if (e.key === '-') {
        e.preventDefault();
        applyZoom(zoomFactor - 0.25);
      } else if (e.key === '0') {
        e.preventDefault();
        applyZoom(1);
      } else if (e.key === 'i' || e.key === 'I') {
        e.preventDefault();
        setDockOpen(true);
        if (e.shiftKey) {
          setInputMode((prev) => (prev === 'ai' ? 'keyboard' : 'ai'));
        }
      }
    };
    window.addEventListener('keydown', handleKeyDown);
    return () => window.removeEventListener('keydown', handleKeyDown);
  }, [
    isOpen,
    directKeyboardCapture,
    viewOnly,
    isWsReady,
    opticsOpen,
    diagnosticsOpen,
    contextMenu,
    isFullscreen,
    zoomFactor,
    isBg,
    applyZoom,
    toggleFullscreen,
    onClose,
    showFeedback,
  ]);

  // AI Command Handler
  const handleSendAiCommand = async (customPrompt?: string) => {
    const promptText = (customPrompt ?? aiPrompt).trim();
    if (!promptText || !device || isAiBusy) return;
    if (!customPrompt) setAiPrompt('');
    setIsAiBusy(true);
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
                cpu: useFleetStore.getState().hostsById[device.id]?.cpuUsage ?? device.cpuUsage ?? 0,
                ram: useFleetStore.getState().hostsById[device.id]?.ramUsage ?? device.ramUsage ?? 0,
                gpu: 0,
              },
            ],
          },
        }),
      });
      const data = await response.json().catch(() => ({}));
      if (!response.ok) throw new Error(data?.error || data?.message || `HTTP ${response.status}`);
      const actions: Array<Record<string, any>> = Array.isArray(data.actions) ? data.actions : [];
      setPendingAiActions(actions);
      const cleanReply = String(data.reply || '')
        .replace(/```pc_action[\s\S]*?```/gi, '')
        .replace(/\[ACTION:[^\]]*\]/gi, '')
        .replace(/\*\*/g, '')
        .trim();
      setAiStatusReply(cleanReply || (isBg ? `Предложени ${actions.length} действия` : `AI proposed ${actions.length} action(s)`));
    } catch (err: any) {
      if (err?.name === 'AbortError') return;
      setAiStatusReply(err instanceof Error ? err.message : 'AI request failed');
    } finally {
      if (aiAbortRef.current === controller) {
        aiAbortRef.current = null;
        setIsAiBusy(false);
      }
    }
  };

  const handleOpenAiTab = async () => {
    if (!device) return;
    let rawFrame = getLatestScreenFrame();
    if ((!rawFrame || rawFrame.byteLength === 0) && onCaptureOffscreenSnapshotRef.current) {
      rawFrame = await onCaptureOffscreenSnapshotRef.current(0.85);
    }
    let base64 = '';
    if (rawFrame && rawFrame.byteLength > 0) {
      const bytes = new Uint8Array(rawFrame);
      let bin = '';
      for (let i = 0; i < bytes.length; i += 0x8000) {
        bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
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
      prompt: aiPrompt.trim() || (isBg ? `Анализирай екрана на ${device.name}.` : `Analyze ${device.name}'s screen.`),
      autoSend: false,
    });
    onClose();
  };

  const handleCapture = async () => {
    const canvas = canvasRef.current;
    if (!device || !hasFrame || !canvas) return;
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
      } else if (canvas.width > 0 && canvas.height > 0) {
        snapshotHref = canvas.toDataURL('image/jpeg', 0.92);
      }
      if (!snapshotHref) throw new Error('Empty snapshot');
      const a = document.createElement('a');
      a.href = snapshotHref;
      a.download = filename;
      document.body.appendChild(a);
      a.click();
      a.remove();
      if (revokeAfter) window.setTimeout(() => URL.revokeObjectURL(snapshotHref), 1000);
      showFeedback(isBg ? `Запазено: ${filename}` : `Saved ${filename}`);
    } catch {
      showFeedback(isBg ? 'Грешка при снимка' : 'Failed to capture snapshot');
    }
    scheduleTimer(() => setLocalCapturing(false), 200);
  };

  const { mounted, isExiting } = usePresence(Boolean(isOpen && device));
  if (!mounted || !device) return null;

  const isEncryptedWs = wsUrl
    ? wsUrl.startsWith('wss://')
    : typeof window !== 'undefined' && window.location.protocol === 'https:';
  const cryptoLabel = isVaultEncrypted
    ? isEncryptedWs ? 'WSS + ChaCha20-Poly1305 AEAD' : 'ChaCha20-Poly1305 AEAD'
    : isEncryptedWs ? 'WSS (TLS)' : 'HMAC-LAN';

  const opticsButtonLabel = `${STREAM_QUALITY_PRESETS[quality].label} · ${targetFps}${zoomFactor > 1.05 ? ` · ${zoomFactor.toFixed(1)}x` : ''}`;

  return (
    <div
      style={{ backgroundColor: 'var(--backdrop-scrim)' }}
      onClick={(e) => {
        if (e.target === e.currentTarget && !isFullscreen) onClose();
      }}
      className={`fixed inset-0 z-50 flex items-center justify-center ${
        isFullscreen ? 'p-0' : 'p-1.5 sm:p-3'
      } modal-backdrop-scrim ${isExiting ? 'motion-fade-out' : 'motion-fade-in'}`}
    >
      <div
        ref={modalRootRef}
        role="dialog"
        aria-modal="true"
        aria-label={isBg ? `Дистанционен екран: ${device.name}` : `Remote Screen: ${device.name}`}
        className={`relative glass-liquid-modal overflow-hidden flex flex-col shadow-2xl ${
          isFullscreen
            ? 'w-screen h-[100dvh] rounded-none'
            : 'w-full max-w-[1440px] h-[94dvh] sm:h-[92dvh] rounded-[22px] sm:rounded-[26px]'
        } ${isExiting ? 'motion-modal-out' : 'motion-modal-in'}`}
      >
        <StreamHeader
          device={device}
          isBg={isBg}
          isDeviceOnline={isDeviceOnline}
          isWsReady={isWsReady}
          isReconnecting={isReconnecting}
          reconnectAttempt={reconnectAttempt}
          isPaused={isPaused}
          hasFrame={hasFrame}
          isCapturing={isCapturing}
          isFullscreen={isFullscreen}
          isTheaterMode={isTheaterMode}
          hudVisible={hudVisible}
          viewOnly={viewOnly}
          directKeyboardCapture={directKeyboardCapture}
          diagnosticsOpen={diagnosticsOpen}
          opticsOpen={opticsOpen}
          quickActionsOpen={quickActionsOpen}
          dockOpen={dockOpen}
          streamResolution={streamResolution}
          opticsButtonLabel={opticsButtonLabel}
          onTogglePause={() => {
            const next = !isPaused;
            setIsPaused(next);
            if (!next) onRefreshFrame?.(undefined, true);
          }}
          onRefreshFrame={() => {
            setStreamTimedOut(false);
            onRefreshFrame?.(undefined, true);
            showFeedback(isBg ? 'Заявен ключов кадър' : 'Keyframe requested');
          }}
          onCapture={() => void handleCapture()}
          onToggleDiagnostics={() => {
            setDiagnosticsOpen((v) => !v);
            setOpticsOpen(false);
          }}
          onToggleOptics={() => {
            setOpticsOpen((v) => !v);
            setDiagnosticsOpen(false);
          }}
          onToggleQuickActions={() => setQuickActionsOpen((v) => !v)}
          onToggleDock={() => setDockOpen((v) => !v)}
          onToggleDirectKeyboard={() => {
            setDirectKeyboardCapture((prev) => {
              const next = !prev;
              showFeedback(
                next
                  ? isBg
                    ? 'Клавиатурата е прихваната (Shift+Esc за изход)'
                    : 'Direct keyboard capture ON (Shift+Esc to release)'
                  : isBg
                  ? 'Клавиатурата е освободена'
                  : 'Direct keyboard capture OFF'
              );
              return next;
            });
          }}
          onOpenQuickMenu={() => openQuickMenuAt(50, 40, 0.5, 0.4)}
          onToggleTheater={() => {
            setIsTheaterMode((prev) => {
              const next = !prev;
              setHudVisible(true);
              return next;
            });
          }}
          onToggleFullscreen={() => void toggleFullscreen()}
          onClose={onClose}
        />

        {/* Theater Reveal Trigger Pill */}
        {isTheaterMode && !hudVisible && (
          <button
            type="button"
            onClick={() => setHudVisible(true)}
            className="absolute top-2 left-1/2 -translate-x-1/2 z-40 px-3 py-1 rounded-full bg-[#090d1a]/82 border border-cyan-500/35 text-[10px] font-mono font-bold text-cyan-200 hover:bg-[#090d1a] cursor-pointer"
          >
            {isBg ? 'Покажи контролите' : 'Show HUD'}
          </button>
        )}

        {/* Canvas-first Viewport (85–95% vertical height) */}
        <StreamViewportCanvas
          screenStageRef={screenStageRef}
          canvasRef={canvasRef}
          canvasEpoch={canvasEpoch}
          cursorMarkerRef={cursorMarkerRef}
          cursorCoordsRef={cursorCoordsRef}
          aspectPreset={aspectPreset}
          scalingMode={scalingMode}
          stageSize={stageSize}
          naturalSize={streamResolution ?? canvasNatSizeRef.current}
          zoomFactor={zoomFactor}
          panOffset={panOffset}
          hasFrame={hasFrame}
          isWsReady={isWsReady}
          isPaused={isPaused}
          localCapturing={localCapturing}
          viewOnly={viewOnly}
          isBg={isBg}
          handedness={handedness}
          os={device.os}
          showGestureHint={showGestureHint}
          lastActionFeedback={lastActionFeedback}
          holdIndicator={holdIndicator}
          ripples={ripples}
          contextMenu={contextMenu}
          onPointerDown={handlePointerDown}
          onPointerMove={handlePointerMove}
          onPointerUp={handlePointerUp}
          onPointerCancel={handlePointerCancel}
          onDoubleClick={handleViewportDoubleClick}
          onWheel={handleWheel}
          onCloseContextMenu={() => setContextMenu(null)}
          onDispatchAction={dispatchPcAction}
          onResume={() => {
            setIsPaused(false);
            onRefreshFrame?.(undefined, true);
          }}
          onThumbRightClick={() => {
            const natW = canvasNatSizeRef.current.width || 1920;
            const natH = canvasNatSizeRef.current.height || 1080;
            const nx = cursorPosRef.current.x / 100;
            const ny = cursorPosRef.current.y / 100;
            triggerClickAt('right', nx, ny, Math.round(nx * natW), Math.round(ny * natH), cursorPosRef.current.x, cursorPosRef.current.y);
          }}
          onThumbKeyboard={() => {
            setDockOpen(true);
            setInputMode('keyboard');
            window.setTimeout(() => keyboardInputRef.current?.focus(), 40);
          }}
          onThumbQuickActions={() => setQuickActionsOpen((v) => !v)}
          quickActionsOpen={quickActionsOpen}
        >
          <StreamReconnectOverlay
            device={device}
            isBg={isBg}
            isDeviceOnline={isDeviceOnline}
            isWsReady={isWsReady}
            isConnecting={isConnecting}
            isReconnecting={isReconnecting}
            reconnectAttempt={reconnectAttempt}
            lastDisconnectMessage={lastDisconnectMessage}
            hasFrame={hasFrame}
            streamTimedOut={streamTimedOut}
            wsUrl={wsUrl}
            inlinePin={inlinePin}
            rememberDevice={rememberDevice}
            isPairingInline={isPairingInline}
            inlinePairError={inlinePairError}
            onInlinePinChange={(val) => {
              setInlinePin(val);
              if (inlinePairError) setInlinePairError(null);
            }}
            onRememberDeviceChange={(val) => {
              setRememberDeviceState(val);
              if (targetWsUri) setRememberDevice(targetWsUri, val);
            }}
            onSubmitPairOrConnect={(e) => void handleInlinePairOrConnect(e)}
            onReconnectNow={onReconnectNow}
            onRefreshFrame={() => {
              setStreamTimedOut(false);
              onRefreshFrame?.(undefined, true);
            }}
            onSendWol={onSendWol}
            onOpenConnection={onOpenConnection}
          />

          <StreamQuickActionsDrawer
            isOpen={quickActionsOpen}
            isBg={isBg}
            os={device.os}
            isWsReady={isWsReady}
            onDispatchAction={(p, lbl) => {
              dispatchPcAction(p, lbl);
            }}
            onPushClipboard={(text) => {
              onSendInputOpcodeRef.current?.(0x07, text);
              showFeedback(isBg ? `Изпратени ${text.length} знака към PC` : `Pushed ${text.length} chars to PC`);
            }}
            onPullClipboard={() => {
              onSendInputOpcodeRef.current?.(0x07, '');
              showFeedback(isBg ? 'Извличане на клипборда...' : 'Pulling PC clipboard...');
            }}
            onClose={() => setQuickActionsOpen(false)}
          />

          <StreamDiagnosticsOverlay
            isOpen={diagnosticsOpen}
            isBg={isBg}
            codecCaps={codecCaps}
            qualityMode={qualityMode}
            targetFps={targetFps}
            isVaultEncrypted={isVaultEncrypted}
            onRetryH264={onRetryH264}
            onClose={() => setDiagnosticsOpen(false)}
          />
        </StreamViewportCanvas>

        {/* Overflow-safe Optics Popover */}
        <StreamOpticsPopover
          isOpen={opticsOpen}
          isBg={isBg}
          quality={quality}
          qualityMode={qualityMode}
          targetFps={targetFps}
          codecPreference={codecPreference}
          codecCaps={codecCaps}
          aspectPreset={aspectPreset}
          scalingMode={scalingMode}
          zoomFactor={zoomFactor}
          viewOnly={viewOnly}
          availableDisplays={availableDisplays}
          activeDisplayIndex={activeDisplayIndex}
          isWsReady={isWsReady}
          onChangeQuality={setQuality}
          onChangeQualityMode={setQualityMode}
          onChangeFps={setTargetFps}
          onChangeCodec={(c) => {
            setCodecPreference(c);
            if (c === 'auto' && codecCaps.secureContext && !codecCaps.h264Supported) {
              onRetryH264?.();
            }
          }}
          onRetryH264={onRetryH264}
          onChangeAspect={setAspectPreset}
          onChangeScalingMode={(s) => {
            setScalingMode(s);
            if (s === 'fit') {
              setZoomFactor(1);
              setPanOffset({ x: 0, y: 0 });
            }
          }}
          onChangeZoom={applyZoom}
          onToggleViewOnly={() => setViewOnly((v) => !v)}
          onSelectDisplay={(idx) => {
            onSendInputOpcodeRef.current?.(0x0d, { monitor: idx });
            showFeedback(isBg ? `Монитор ${idx}` : `Switched to Display ${idx}`);
          }}
          onRefreshDisplays={() => {
            onSendInputOpcodeRef.current?.(0x0d, {});
            showFeedback(isBg ? 'Мониторите са обновени' : 'Display list refreshed');
          }}
          onClose={() => setOpticsOpen(false)}
        />

        {/* Collapsible AI & Direct Keyboard Dock */}
        <StreamAiKeyboardDock
          isOpen={dockOpen}
          isBg={isBg}
          inputMode={inputMode}
          aiPrompt={aiPrompt}
          isAiBusy={isAiBusy}
          aiStatusReply={aiStatusReply}
          pendingAiActions={pendingAiActions}
          keyboardText={keyboardText}
          pressEnterOnType={pressEnterOnType}
          aiInputRef={aiInputRef}
          keyboardInputRef={keyboardInputRef}
          onChangeInputMode={setInputMode}
          onChangeAiPrompt={setAiPrompt}
          onSubmitAi={(p) => void handleSendAiCommand(p)}
          onApproveAiActions={() => {
            const toRun = pendingAiActions;
            setPendingAiActions([]);
            for (const act of toRun) dispatchPcAction(act);
          }}
          onDismissAiBanner={() => {
            setAiStatusReply(null);
            setPendingAiActions([]);
          }}
          onOpenAiTab={() => void handleOpenAiTab()}
          onChangeKeyboardText={setKeyboardText}
          onTogglePressEnter={() => setPressEnterOnType((v) => !v)}
          onSubmitKeyboardText={(e) => {
            if (e) e.preventDefault();
            if (!keyboardText.trim()) return;
            const txt = keyboardText;
            setKeyboardText('');
            dispatchPcAction({ type: 'type_text', text: txt, pressEnter: pressEnterOnType });
          }}
          onClose={() => setDockOpen(false)}
        />

        {/* Ultra-slim Status Footer (auto-hidden in Theater Mode) */}
        {!isTheaterMode && (
          <footer className="px-3.5 py-1 glass-liquid-subtle border-t border-[var(--surface-border-subtle)] flex items-center justify-between gap-2 text-[10px] ink-muted shrink-0">
            <div className="flex items-center gap-3 min-w-0">
              <span className={`flex items-center gap-1 truncate ${isVaultEncrypted ? 'text-emerald-600 dark:text-emerald-300 font-semibold' : ''}`}>
                <Shield className="w-3 h-3 shrink-0" />
                {cryptoLabel}
              </span>
              <span className="hidden sm:flex items-center gap-1 shrink-0">
                <Terminal className="w-3 h-3" />
                AI-NET/3.0
              </span>
              <button
                type="button"
                onClick={() => setShowGestureHint((v) => !v)}
                className="hidden md:inline font-mono hover:ink-primary cursor-pointer"
              >
                {showGestureHint ? (isBg ? 'Скрий подсказки' : 'Hide hints') : (isBg ? 'Подсказки' : 'Hints')}
              </button>
            </div>
            <div className="flex items-center gap-3 font-mono tabular-nums shrink-0">
              <span ref={footerCursorRef} className="text-[var(--theme-accent)] font-semibold">
                0×0
              </span>
              <span className="hidden sm:inline">
                {device.ip}:{device.port || 8765}
              </span>
            </div>
          </footer>
        )}
      </div>
    </div>
  );
};
