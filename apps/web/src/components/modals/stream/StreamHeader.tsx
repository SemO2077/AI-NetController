import React, { useEffect, useState } from 'react';
import {
  Activity,
  Camera,
  Eye,
  Keyboard,
  Lock,
  Maximize2,
  Minimize2,
  Monitor,
  MousePointerClick,
  Pause,
  Play,
  RefreshCw,
  SlidersHorizontal,
  Sparkles,
  Tv,
  X,
} from 'lucide-react';
import type { HostDevice, StreamStats } from '../../../types';
import { getLatestStreamStats, subscribeStreamStats } from '../../../store/screenStore';
import { useWorkerStore } from '../../../store/workerStore';

export interface StreamHeaderProps {
  device: HostDevice;
  isBg: boolean;
  isDeviceOnline: boolean;
  isWsReady: boolean;
  isReconnecting: boolean;
  reconnectAttempt: number;
  isPaused: boolean;
  hasFrame: boolean;
  isCapturing: boolean;
  isFullscreen: boolean;
  isTheaterMode: boolean;
  hudVisible: boolean;
  viewOnly: boolean;
  directKeyboardCapture: boolean;
  diagnosticsOpen: boolean;
  opticsOpen: boolean;
  quickActionsOpen: boolean;
  dockOpen: boolean;
  streamResolution: { width: number; height: number } | null;
  opticsButtonLabel: string;
  onTogglePause: () => void;
  onRefreshFrame: () => void;
  onCapture: () => void;
  onToggleDiagnostics: () => void;
  onToggleOptics: () => void;
  onToggleQuickActions: () => void;
  onToggleDock: () => void;
  onToggleDirectKeyboard: () => void;
  onOpenQuickMenu: () => void;
  onToggleTheater: () => void;
  onToggleFullscreen: () => void;
  onClose: () => void;
}

const LiveTelemetryPill = React.memo(function LiveTelemetryPill({
  isBg,
  diagnosticsOpen,
  onClick,
}: {
  isBg: boolean;
  diagnosticsOpen: boolean;
  onClick: () => void;
}) {
  const [stats, setStats] = useState<StreamStats>(() => getLatestStreamStats());
  const liveLatency = useWorkerStore((s) => s.latency);

  useEffect(() => {
    setStats(getLatestStreamStats());
    return subscribeStreamStats(setStats);
  }, []);

  const codecLabel = stats.activeCodec !== 'none' ? stats.activeCodec.toUpperCase() : 'JPEG';
  const rtt = typeof liveLatency === 'number' && liveLatency > 0 ? liveLatency : null;

  return (
    <button
      type="button"
      onClick={onClick}
      className={`inline-flex items-center gap-1.5 px-2.5 py-0.5 rounded-full text-[10px] font-mono font-bold tabular-nums border transition cursor-pointer shrink-0 ${
        diagnosticsOpen
          ? 'bg-cyan-500/25 text-cyan-100 border-cyan-400/60 shadow-[0_0_12px_rgba(34,211,238,0.3)]'
          : 'bg-emerald-500/18 text-emerald-800 dark:text-emerald-200 border-emerald-500/40 hover:border-cyan-400/50'
      }`}
      title={isBg ? 'Отвори жива диагностика' : 'Open Live Diagnostics'}
      aria-expanded={diagnosticsOpen}
    >
      <span className="w-1.5 h-1.5 rounded-full bg-emerald-400 shrink-0" />
      <span>{stats.presentedFps} FPS</span>
      <span className="opacity-45">·</span>
      <span>{codecLabel}</span>
      {rtt !== null && (
        <>
          <span className="opacity-45">·</span>
          <span
            className={
              rtt < 40
                ? 'text-emerald-700 dark:text-emerald-300'
                : rtt < 120
                ? 'text-amber-700 dark:text-amber-300'
                : 'text-rose-700 dark:text-rose-300'
            }
          >
            {rtt}ms
          </span>
        </>
      )}
    </button>
  );
});

export const StreamHeader: React.FC<StreamHeaderProps> = ({
  device,
  isBg,
  isDeviceOnline,
  isWsReady,
  isReconnecting,
  reconnectAttempt,
  isPaused,
  hasFrame,
  isCapturing,
  isFullscreen,
  isTheaterMode,
  hudVisible,
  viewOnly,
  directKeyboardCapture,
  diagnosticsOpen,
  opticsOpen,
  quickActionsOpen,
  dockOpen,
  streamResolution,
  opticsButtonLabel,
  onTogglePause,
  onRefreshFrame,
  onCapture,
  onToggleDiagnostics,
  onToggleOptics,
  onToggleQuickActions,
  onToggleDock,
  onToggleDirectKeyboard,
  onOpenQuickMenu,
  onToggleTheater,
  onToggleFullscreen,
  onClose,
}) => {
  const hiddenByTheater = isTheaterMode && !hudVisible;

  return (
    <header
      className={`${
        isTheaterMode
          ? `absolute top-0 inset-x-0 z-40 transition-all duration-200 ${
              hiddenByTheater
                ? 'opacity-0 -translate-y-full pointer-events-none'
                : 'opacity-100 translate-y-0'
            } bg-[#060913]/92 border-b border-cyan-500/25 shadow-2xl`
          : 'relative z-30 glass-liquid-subtle border-b border-[var(--surface-border-subtle)] shrink-0'
      } flex items-center justify-between gap-2 px-3 sm:px-4 py-1.5 min-h-[46px]`}
    >
      {/* Left: Host Identity + Live Telemetry Pill (Clickable on ALL viewports!) */}
      <div className="flex items-center gap-2 min-w-0 flex-1">
        <div className="relative w-8 h-8 squircle-badge squircle-sky shrink-0 hidden sm:flex">
          <Monitor className="w-4 h-4" />
          {isDeviceOnline && (
            <span className="absolute -top-0.5 -right-0.5 w-2 h-2 bg-emerald-500 rounded-full ring-2 ring-slate-900" />
          )}
        </div>
        <div className="min-w-0 flex items-center gap-2 flex-wrap">
          <h3
            className={`font-display font-extrabold text-xs sm:text-sm truncate max-w-[140px] sm:max-w-[220px] ${
              isTheaterMode ? 'text-[#f8fafc]' : 'ink-primary'
            }`}
          >
            {device.name}
          </h3>

          {isPaused ? (
            <span className="px-2 py-0.5 rounded-full text-[10px] font-mono font-bold bg-amber-500/20 text-amber-800 dark:text-amber-200 border border-amber-500/45 shrink-0">
              {isBg ? 'ПАУЗА' : 'PAUSED'}
            </span>
          ) : hasFrame ? (
            <LiveTelemetryPill
              isBg={isBg}
              diagnosticsOpen={diagnosticsOpen}
              onClick={onToggleDiagnostics}
            />
          ) : isReconnecting ? (
            <span className="px-2 py-0.5 rounded-full text-[10px] font-mono font-bold bg-amber-500/20 text-amber-200 border border-amber-500/45 shrink-0">
              {isBg ? `СВЪРЗВАНЕ #${reconnectAttempt || 1}` : `RETRY #${reconnectAttempt || 1}`}
            </span>
          ) : !isWsReady ? (
            <span className="px-2 py-0.5 rounded-full text-[10px] font-mono font-bold bg-amber-500/20 text-amber-800 dark:text-amber-200 border border-amber-500/45 shrink-0">
              {isBg ? 'ОФЛАЙН WS' : 'WS OFF'}
            </span>
          ) : (
            <span className="px-2 py-0.5 rounded-full text-[10px] font-mono font-bold bg-cyan-500/18 text-cyan-700 dark:text-cyan-200 border border-cyan-500/40 shrink-0">
              {isBg ? 'СВЪРЗАН' : 'SYNCING'}
            </span>
          )}

          {streamResolution && hasFrame && (
            <span
              className={`hidden xl:inline-flex items-center px-2 py-0.5 rounded-full text-[10px] font-mono font-semibold tabular-nums shrink-0 ${
                isTheaterMode
                  ? 'bg-white/10 text-[#cbd5e1] border border-white/15'
                  : 'liquid-control-pill ink-secondary'
              }`}
            >
              {streamResolution.width}×{streamResolution.height}
            </span>
          )}

          {viewOnly && (
            <span className="inline-flex items-center gap-1 px-2 py-0.5 rounded-full text-[10px] font-mono font-bold bg-amber-500/20 text-amber-700 dark:text-amber-300 border border-amber-500/40 shrink-0">
              <Eye className="w-3 h-3" />
              <span className="hidden md:inline">{isBg ? 'САМО ПРЕГЛЕД' : 'VIEW ONLY'}</span>
            </span>
          )}
        </div>
      </div>

      {/* Right: Compact Action Controls */}
      <div className="flex items-center gap-1 shrink-0">
        {/* Optics Trigger */}
        <button
          type="button"
          onClick={onToggleOptics}
          aria-expanded={opticsOpen}
          className={`h-8 px-2.5 rounded-full text-[11px] font-mono font-bold flex items-center gap-1.5 cursor-pointer transition border ${
            opticsOpen
              ? 'liquid-hero-btn preserve-white border-cyan-400/60'
              : isTheaterMode
              ? 'bg-white/10 hover:bg-white/20 text-[#f8fafc] border-white/15'
              : 'liquid-control-pill ink-primary'
          }`}
          title={isBg ? 'Оптика и монитори' : 'Stream Optics & Displays'}
        >
          <SlidersHorizontal className="w-3.5 h-3.5 text-cyan-400 shrink-0" />
          <span className="hidden md:inline">{opticsButtonLabel}</span>
        </button>

        {/* Direct Keyboard Capture Toggle */}
        <button
          type="button"
          onClick={onToggleDirectKeyboard}
          disabled={!isWsReady || viewOnly}
          className={`h-8 px-2 rounded-full text-[10.5px] font-mono font-bold flex items-center gap-1 border transition cursor-pointer disabled:opacity-40 ${
            directKeyboardCapture && !viewOnly
              ? 'bg-cyan-500/25 text-cyan-200 border-cyan-400/60 shadow-[0_0_12px_rgba(34,211,238,0.25)]'
              : isTheaterMode
              ? 'bg-white/10 hover:bg-white/20 text-[#e2e8f0] border-white/15'
              : 'liquid-control-pill ink-secondary hover:ink-primary'
          }`}
          title={
            isBg
              ? 'Директно прихващане на клавиатура (изпраща клавиши директно към PC)'
              : 'Direct Keyboard Capture (forwards real keydowns & shortcuts to host)'
          }
          aria-pressed={directKeyboardCapture && !viewOnly}
        >
          <Keyboard className="w-3.5 h-3.5 shrink-0" />
          <span className="hidden lg:inline">{isBg ? 'Клавиши' : 'KB'}</span>
        </button>

        {/* Local Quick Menu Trigger (replaces hijacking physical right-click) */}
        <button
          type="button"
          onClick={onOpenQuickMenu}
          disabled={!isWsReady || !hasFrame || viewOnly}
          className={`hidden sm:flex w-8 h-8 rounded-full border items-center justify-center transition cursor-pointer disabled:opacity-40 ${
            isTheaterMode
              ? 'bg-white/10 hover:bg-white/20 text-[#e2e8f0] border-white/15'
              : 'liquid-control-pill ink-secondary hover:ink-primary'
          }`}
          title={isBg ? 'Локално бързо меню (Shift+Десен клик)' : 'Local Quick Menu (Shift+RightClick)'}
          aria-label={isBg ? 'Локално меню' : 'Local Quick Menu'}
        >
          <MousePointerClick className="w-3.5 h-3.5" />
        </button>

        {/* Quick Actions Drawer Toggle */}
        <button
          type="button"
          onClick={onToggleQuickActions}
          className={`w-8 h-8 rounded-full border flex items-center justify-center transition cursor-pointer ${
            quickActionsOpen
              ? 'bg-[var(--theme-accent)]/25 text-[var(--theme-accent)] border-[var(--theme-accent)]/50'
              : isTheaterMode
              ? 'bg-white/10 hover:bg-white/20 text-[#e2e8f0] border-white/15'
              : 'liquid-control-pill ink-secondary hover:ink-primary'
          }`}
          title={isBg ? 'Бързи действия и клипборд (Q)' : 'Quick Actions & Clipboard (Q)'}
          aria-expanded={quickActionsOpen}
        >
          <Sparkles className="w-3.5 h-3.5" />
        </button>

        {/* AI & Text Dock Toggle */}
        <button
          type="button"
          onClick={onToggleDock}
          className={`hidden sm:flex w-8 h-8 rounded-full border items-center justify-center transition cursor-pointer ${
            dockOpen
              ? 'bg-violet-500/25 text-violet-300 border-violet-400/50'
              : isTheaterMode
              ? 'bg-white/10 hover:bg-white/20 text-[#e2e8f0] border-white/15'
              : 'liquid-control-pill ink-secondary hover:ink-primary'
          }`}
          title={isBg ? 'AI и текстова лента (I)' : 'AI & Text Dock (I)'}
          aria-expanded={dockOpen}
        >
          {dockOpen ? <Lock className="w-3.5 h-3.5 hidden" /> : null}
          <Activity className="w-3.5 h-3.5" />
        </button>

        <span className="w-px h-4 bg-white/15 mx-0.5 hidden sm:block" />

        {/* Pause / Resume */}
        <button
          type="button"
          onClick={onTogglePause}
          disabled={!isDeviceOnline || !isWsReady}
          className={`w-8 h-8 rounded-full border flex items-center justify-center transition disabled:opacity-40 cursor-pointer ${
            isPaused
              ? 'bg-amber-500/25 text-amber-200 border-amber-500/50'
              : isTheaterMode
              ? 'bg-white/10 hover:bg-white/20 text-[#f8fafc] border-white/15'
              : 'liquid-control-pill ink-primary'
          }`}
          title={isPaused ? (isBg ? 'Продължи (P)' : 'Resume (P)') : (isBg ? 'Пауза (P)' : 'Pause (P)')}
          aria-label={isPaused ? 'Resume stream' : 'Pause stream'}
        >
          {isPaused ? <Play className="w-3.5 h-3.5" /> : <Pause className="w-3.5 h-3.5" />}
        </button>

        {/* Refresh Keyframe */}
        <button
          type="button"
          onClick={onRefreshFrame}
          disabled={!isDeviceOnline || !isWsReady || isPaused}
          className={`hidden sm:flex w-8 h-8 rounded-full border items-center justify-center transition disabled:opacity-40 cursor-pointer ${
            isTheaterMode
              ? 'bg-white/10 hover:bg-white/20 text-[#f8fafc] border-white/15'
              : 'liquid-control-pill ink-primary'
          }`}
          title={isBg ? 'Опресни кадъра' : 'Refresh Keyframe'}
          aria-label="Refresh Keyframe"
        >
          <RefreshCw className="w-3.5 h-3.5" />
        </button>

        {/* Capture Screenshot */}
        <button
          type="button"
          onClick={onCapture}
          disabled={isCapturing || !isDeviceOnline || !hasFrame}
          className={`hidden md:flex w-8 h-8 rounded-full border items-center justify-center transition disabled:opacity-40 cursor-pointer ${
            isTheaterMode
              ? 'bg-white/10 hover:bg-white/20 text-[#f8fafc] border-white/15'
              : 'liquid-control-pill ink-primary'
          }`}
          title={isBg ? 'Снимка на екрана' : 'Take Screenshot'}
          aria-label="Take Screenshot"
        >
          <Camera className="w-3.5 h-3.5" />
        </button>

        {/* Theater / Immersive Toggle */}
        <button
          type="button"
          onClick={onToggleTheater}
          className={`hidden sm:flex w-8 h-8 rounded-full border items-center justify-center transition cursor-pointer ${
            isTheaterMode
              ? 'bg-cyan-500/25 text-cyan-200 border-cyan-400/60'
              : 'liquid-control-pill ink-secondary hover:ink-primary'
          }`}
          title={isBg ? 'Театрален режим (авто-скриване)' : 'Theater / Immersive Mode'}
          aria-pressed={isTheaterMode}
        >
          <Tv className="w-3.5 h-3.5" />
        </button>

        {/* Real Browser Fullscreen API */}
        <button
          type="button"
          onClick={onToggleFullscreen}
          className={`w-8 h-8 rounded-full border flex items-center justify-center transition cursor-pointer ${
            isTheaterMode
              ? 'bg-white/10 hover:bg-white/20 text-[#f8fafc] border-white/15'
              : 'liquid-control-pill ink-primary'
          }`}
          title={isBg ? 'Цял екран (F)' : 'Fullscreen (F)'}
          aria-label="Toggle Fullscreen"
        >
          {isFullscreen ? <Minimize2 className="w-3.5 h-3.5" /> : <Maximize2 className="w-3.5 h-3.5" />}
        </button>

        {/* Close */}
        <button
          type="button"
          onClick={onClose}
          className="w-8 h-8 rounded-full bg-rose-500/18 text-rose-500 dark:text-rose-300 border border-rose-500/35 hover:bg-rose-500/28 flex items-center justify-center transition cursor-pointer"
          title={isBg ? 'Затвори (Esc)' : 'Close (Esc)'}
          aria-label={isBg ? 'Затвори' : 'Close'}
        >
          <X className="w-3.5 h-3.5" />
        </button>
      </div>
    </header>
  );
};
