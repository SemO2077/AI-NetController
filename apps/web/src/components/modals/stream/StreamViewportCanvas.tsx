import React from 'react';
import { CheckCircle2, Keyboard, MousePointerClick, Sparkles, X } from 'lucide-react';
import { computeContainedScreenRect, type ScreenAspectPreset } from '../../../utils/viewportScale';
import type { ClickRipple, ContextMenuState, ScalingMode } from './types';

export interface StreamViewportCanvasProps {
  screenStageRef: React.RefObject<HTMLDivElement | null>;
  canvasRef: React.RefObject<HTMLCanvasElement | null>;
  canvasEpoch: number;
  cursorMarkerRef: React.RefObject<HTMLDivElement | null>;
  cursorCoordsRef: React.RefObject<HTMLSpanElement | null>;
  aspectPreset: ScreenAspectPreset;
  scalingMode: ScalingMode;
  stageSize: { width: number; height: number };
  naturalSize: { width: number; height: number };
  zoomFactor: number;
  panOffset: { x: number; y: number };
  hasFrame: boolean;
  isWsReady: boolean;
  isPaused: boolean;
  localCapturing: boolean;
  viewOnly: boolean;
  isBg: boolean;
  handedness: 'left' | 'right';
  os: string;
  showGestureHint: boolean;
  lastActionFeedback: string | null;
  holdIndicator: { xPct: number; yPct: number } | null;
  ripples: ClickRipple[];
  contextMenu: ContextMenuState | null;
  onPointerDown: (e: React.PointerEvent<HTMLDivElement>) => void;
  onPointerMove: (e: React.PointerEvent<HTMLDivElement>) => void;
  onPointerUp: (e: React.PointerEvent<HTMLDivElement>) => void;
  onPointerCancel: (e: React.PointerEvent<HTMLDivElement>) => void;
  onDoubleClick: (e: React.MouseEvent<HTMLDivElement>) => void;
  onWheel: (e: React.WheelEvent<HTMLDivElement>) => void;
  onCloseContextMenu: () => void;
  onDispatchAction: (payload: Record<string, any>, feedback?: string) => void;
  onResume: () => void;
  onThumbRightClick: () => void;
  onThumbKeyboard: () => void;
  onThumbQuickActions: () => void;
  quickActionsOpen: boolean;
  children?: React.ReactNode;
}

export const StreamViewportCanvas: React.FC<StreamViewportCanvasProps> = ({
  screenStageRef,
  canvasRef,
  canvasEpoch,
  cursorMarkerRef,
  cursorCoordsRef,
  aspectPreset,
  scalingMode,
  stageSize,
  naturalSize,
  zoomFactor,
  panOffset,
  hasFrame,
  isWsReady,
  isPaused,
  localCapturing,
  viewOnly,
  isBg,
  handedness,
  os,
  showGestureHint,
  lastActionFeedback,
  holdIndicator,
  ripples,
  contextMenu,
  onPointerDown,
  onPointerMove,
  onPointerUp,
  onPointerCancel,
  onDoubleClick,
  onWheel,
  onCloseContextMenu,
  onDispatchAction,
  onResume,
  onThumbRightClick,
  onThumbKeyboard,
  onThumbQuickActions,
  quickActionsOpen,
  children,
}) => {
  const sourceAspect =
    naturalSize.width > 0 && naturalSize.height > 0 ? naturalSize.width / naturalSize.height : undefined;
  const effectiveAspectPreset: ScreenAspectPreset =
    scalingMode === 'fill' ? 'fill' : aspectPreset;
  const fittedRect =
    scalingMode !== 'native' &&
    stageSize.width > 0 &&
    stageSize.height > 0 &&
    effectiveAspectPreset !== 'fit'
      ? computeContainedScreenRect(stageSize.width, stageSize.height, effectiveAspectPreset, 1, sourceAspect)
      : null;

  const isNativeScaling = scalingMode === 'native';
  const canvasStyle: React.CSSProperties = isNativeScaling
    ? {
        width: `${naturalSize.width || 1920}px`,
        height: `${naturalSize.height || 1080}px`,
        maxWidth: 'none',
        maxHeight: 'none',
      }
    : {
        width: fittedRect ? `${fittedRect.width}px` : undefined,
        height: fittedRect ? `${fittedRect.height}px` : undefined,
        aspectRatio:
          effectiveAspectPreset === '16:9'
            ? '16 / 9'
            : effectiveAspectPreset === '16:10'
            ? '16 / 10'
            : effectiveAspectPreset === '21:9'
            ? '21 / 9'
            : effectiveAspectPreset === '4:3'
            ? '4 / 3'
            : undefined,
      };

  const hasTransform = zoomFactor > 1.001 || panOffset.x !== 0 || panOffset.y !== 0;

  return (
    <div
      ref={screenStageRef}
      onPointerDown={onPointerDown}
      onPointerMove={onPointerMove}
      onPointerUp={onPointerUp}
      onPointerCancel={onPointerCancel}
      onDoubleClick={onDoubleClick}
      onWheel={onWheel}
      onContextMenu={(e) => e.preventDefault()}
      className={`dark-video-stage relative flex-1 min-h-0 bg-[#02050c] flex items-center justify-center overflow-hidden select-none touch-none ${
        isWsReady && hasFrame && !isPaused && !viewOnly ? 'cursor-crosshair' : 'cursor-default'
      }`}
    >
      {/* Smooth continuous GPU zoom + pan wrapper (no overflow-auto top/left clipping!) */}
      <div
        className="relative w-full h-full flex items-center justify-center will-change-transform"
        style={{
          transform: hasTransform
            ? `translate3d(${panOffset.x}px, ${panOffset.y}px, 0) scale(${zoomFactor})`
            : undefined,
          transformOrigin: 'center center',
        }}
      >
        <canvas
          key={canvasEpoch}
          ref={canvasRef}
          className={`pointer-events-none transition-opacity duration-150 ${
            isNativeScaling
              ? ''
              : effectiveAspectPreset === 'fill'
              ? 'w-full h-full object-fill'
              : fittedRect
              ? 'max-w-full max-h-full object-contain'
              : 'w-full h-full object-contain'
          } ${hasFrame ? (localCapturing ? 'opacity-75 scale-[0.99]' : 'opacity-100') : 'opacity-0'}`}
          style={canvasStyle}
        />

        {/* GPU-composited cursor marker (translate3d + will-change: transform — zero layout thrashing) */}
        <div
          ref={cursorMarkerRef}
          style={{
            left: 0,
            top: 0,
            transform: 'translate3d(-9999px, -9999px, 0)',
            willChange: 'transform',
            display: isWsReady && hasFrame && !isPaused && !viewOnly ? undefined : 'none',
          }}
          className="absolute w-5 h-5 -ml-2.5 -mt-2.5 pointer-events-none z-20"
        >
          <div className="w-full h-full rounded-full border-2 border-[#22d3ee] bg-[#22d3ee]/25 shadow-[0_0_12px_rgba(34,211,238,0.85)]" />
          <span
            ref={cursorCoordsRef}
            className="absolute left-6 top-0 px-1.5 py-0.5 rounded bg-[#090d1a]/92 border border-[#22d3ee]/40 text-[10px] font-mono font-semibold text-[#67e8f9] whitespace-nowrap"
          >
            0,0
          </span>
        </div>

        {/* Hold-to-Right-Click 500ms Progress Ring */}
        {holdIndicator && (
          <div
            style={{ left: `${holdIndicator.xPct}%`, top: `${holdIndicator.yPct}%` }}
            className="motion-fade-in absolute -translate-x-1/2 -translate-y-1/2 pointer-events-none z-30 flex flex-col items-center"
          >
            <svg className="w-14 h-14 -rotate-90">
              <circle cx="28" cy="28" r="22" stroke="rgba(168, 85, 247, 0.25)" strokeWidth="4" fill="rgba(15, 23, 42, 0.45)" />
              <circle
                cx="28"
                cy="28"
                r="22"
                stroke="#a855f7"
                strokeWidth="4"
                strokeLinecap="round"
                fill="transparent"
                strokeDasharray={139}
                strokeDashoffset={139}
                className="screen-hold-ring"
              />
            </svg>
          </div>
        )}

        {/* Click Ripples */}
        {ripples.map((r) => (
          <div
            key={r.id}
            style={{ left: `${r.xPct}%`, top: `${r.yPct}%` }}
            className="absolute -translate-x-1/2 -translate-y-1/2 pointer-events-none z-20"
          >
            <div
              className={`screen-ripple w-10 h-10 rounded-full border-2 ${
                r.button === 'right'
                  ? 'border-[#c084fc] bg-[#a855f7]/25'
                  : 'border-[#22d3ee] bg-[#06b6d4]/25'
              }`}
            />
          </div>
        ))}
      </div>

      {/* Overlays (ZERO backdrop-blur-* over live 60/120fps canvas!) */}
      {showGestureHint && isWsReady && hasFrame && !isPaused && !viewOnly && (
        <div className="absolute top-3 left-3 pointer-events-none z-20 px-2.5 py-1 rounded-lg bg-[#090d1a]/88 border border-white/15 text-[10.5px] text-[#e2e8f0] flex items-center gap-2 shadow-lg">
          <span className="inline-flex items-center gap-1 text-[#67e8f9] font-semibold">
            {isBg ? 'Докосване = Ляв' : 'Tap = Left'}
          </span>
          <span className="text-[#64748b]">|</span>
          <span className="inline-flex items-center gap-1 text-[#c084fc] font-semibold">
            {isBg ? 'Задръж 0.5s = Десен' : 'Hold 0.5s = Right'}
          </span>
          <span className="hidden sm:inline text-[#64748b]">|</span>
          <span className="hidden sm:inline text-[#94a3b8]">
            {isBg ? 'Shift+Десен = Меню' : 'Shift+RClick = Menu'}
          </span>
        </div>
      )}

      {lastActionFeedback && (
        <div className="motion-toast-in absolute top-3 right-3 px-3 py-1 rounded-xl bg-[#090d1a]/92 border border-cyan-400/45 text-cyan-200 text-[11px] font-mono shadow-xl pointer-events-none z-30 flex items-center gap-1.5 max-w-[75%]">
          <CheckCircle2 className="w-3.5 h-3.5 text-emerald-400 shrink-0" />
          <span className="truncate">{lastActionFeedback}</span>
        </div>
      )}

      {/* Local Quick Menu (opened via toolbar or Shift+RightClick, never blocks physical right-click) */}
      {contextMenu && (
        <div
          data-context-menu="true"
          onPointerDown={(e) => e.stopPropagation()}
          style={{
            left: `${Math.min(72, Math.max(6, contextMenu.xPct))}%`,
            top: `${Math.min(62, Math.max(8, contextMenu.yPct))}%`,
          }}
          className="motion-popover-in absolute z-40 w-52 rounded-xl bg-[#0b1120]/96 border border-violet-400/45 shadow-2xl p-1.5 text-xs text-[#f1f5f9]"
        >
          <div className="px-2 py-1 border-b border-white/10 flex items-center justify-between text-[10px] font-mono text-violet-300">
            <span>
              {isBg ? 'БЪРЗО МЕНЮ' : 'QUICK MENU'} ({contextMenu.pxX},{contextMenu.pxY})
            </span>
            <button
              type="button"
              onClick={onCloseContextMenu}
              className="text-slate-400 hover:text-white cursor-pointer"
              aria-label="Close menu"
            >
              <X className="w-3.5 h-3.5" />
            </button>
          </div>
          <div className="py-1 space-y-0.5">
            <button
              type="button"
              onClick={() => {
                onCloseContextMenu();
                onDispatchAction(
                  { type: 'mouse_click', button: 'double', nx: contextMenu.nx, ny: contextMenu.ny, x: contextMenu.pxX, y: contextMenu.pxY },
                  isBg ? 'Двоен клик' : 'Double Click'
                );
              }}
              className="w-full px-2 py-1.5 rounded-lg hover:bg-white/10 flex items-center justify-between cursor-pointer"
            >
              <span>{isBg ? 'Двоен клик тук' : 'Double-Click Here'}</span>
              <span className="text-[10px] text-slate-400 font-mono">2x</span>
            </button>
            <button
              type="button"
              onClick={() => {
                onCloseContextMenu();
                onDispatchAction(
                  { type: 'mouse_click', button: 'right', nx: contextMenu.nx, ny: contextMenu.ny, x: contextMenu.pxX, y: contextMenu.pxY },
                  isBg ? 'Десен клик' : 'Right Click'
                );
              }}
              className="w-full px-2 py-1.5 rounded-lg hover:bg-white/10 flex items-center justify-between cursor-pointer"
            >
              <span>{isBg ? 'Десен клик тук' : 'Right-Click Here'}</span>
              <span className="text-[10px] text-slate-400 font-mono">R-Click</span>
            </button>
            <button
              type="button"
              onClick={() => {
                onCloseContextMenu();
                onDispatchAction(
                  {
                    type: 'terminal_command',
                    command:
                      os === 'linux'
                        ? 'gnome-system-monitor || xfce4-taskmanager || ksysguard'
                        : 'start taskmgr',
                  },
                  isBg ? 'Task Manager' : 'Task Manager'
                );
              }}
              className="w-full px-2 py-1.5 rounded-lg hover:bg-white/10 flex items-center justify-between text-emerald-300 cursor-pointer"
            >
              <span>{isBg ? 'Диспечер задачи' : 'Task Manager'}</span>
              <span className="text-[10px] text-slate-400 font-mono">taskmgr</span>
            </button>
            <button
              type="button"
              onClick={() => {
                onCloseContextMenu();
                onDispatchAction({ type: 'key_combo', keys: 'win,d' }, 'Win+D');
              }}
              className="w-full px-2 py-1.5 rounded-lg hover:bg-white/10 flex items-center justify-between cursor-pointer"
            >
              <span>{isBg ? 'Работен плот' : 'Show Desktop'}</span>
              <span className="text-[10px] text-slate-400 font-mono">Win+D</span>
            </button>
            <button
              type="button"
              onClick={() => {
                onCloseContextMenu();
                onDispatchAction({ type: 'key_combo', keys: 'f5' }, 'F5');
              }}
              className="w-full px-2 py-1.5 rounded-lg hover:bg-white/10 flex items-center justify-between cursor-pointer"
            >
              <span>{isBg ? 'Опресни' : 'Refresh'}</span>
              <span className="text-[10px] text-slate-400 font-mono">F5</span>
            </button>
          </div>
        </div>
      )}

      {/* Paused Overlay (no backdrop-blur over live canvas) */}
      {isPaused && (
        <div
          onPointerDown={(e) => e.stopPropagation()}
          className="absolute inset-0 bg-[#020617]/75 flex items-center justify-center z-30"
        >
          <div className="bg-[#0b1120] border border-white/15 px-6 py-4 rounded-2xl flex flex-col items-center gap-2 shadow-2xl">
            <span className="text-amber-300 font-bold tracking-widest uppercase text-xs">
              {isBg ? 'Потокът е на пауза' : 'Stream Paused'}
            </span>
            <button
              type="button"
              onClick={onResume}
              className="mt-1 px-4 py-1.5 bg-cyan-400 text-[#020617] font-semibold text-xs rounded-full hover:bg-cyan-300 transition cursor-pointer"
            >
              {isBg ? 'Продължи (P)' : 'Resume (P)'}
            </button>
          </div>
        </div>
      )}

      {/* Floating Thumb-Zone Quick Pill (mobile-friendly, NO backdrop-blur) */}
      {isWsReady && hasFrame && !isPaused && (
        <div
          data-thumb-controls="true"
          onPointerDown={(e) => e.stopPropagation()}
          className={`absolute bottom-3 ${
            handedness === 'left' ? 'left-3' : 'right-3'
          } z-20 px-1.5 py-1 rounded-full bg-[#090d1e]/88 border border-white/20 shadow-xl flex items-center gap-1 sm:hidden`}
        >
          <button
            type="button"
            onClick={onThumbRightClick}
            className="h-7 px-2.5 rounded-full bg-white/10 hover:bg-white/20 text-[#f8fafc] text-[10.5px] font-mono font-bold flex items-center gap-1 cursor-pointer"
          >
            <MousePointerClick className="w-3 h-3 text-cyan-400" />
            <span>R-Click</span>
          </button>
          <button
            type="button"
            onClick={onThumbKeyboard}
            className="w-7 h-7 rounded-full bg-white/10 hover:bg-white/20 text-[#f8fafc] flex items-center justify-center cursor-pointer"
          >
            <Keyboard className="w-3.5 h-3.5 text-violet-300" />
          </button>
          <button
            type="button"
            onClick={onThumbQuickActions}
            className={`w-7 h-7 rounded-full flex items-center justify-center cursor-pointer ${
              quickActionsOpen ? 'bg-violet-600 text-white' : 'bg-white/10 text-[#f8fafc]'
            }`}
          >
            <Sparkles className="w-3.5 h-3.5" />
          </button>
        </div>
      )}

      {children}
    </div>
  );
};
