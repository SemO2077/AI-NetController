import React from 'react';
import { Eye, Lock, Monitor, RefreshCw, ShieldAlert, Star, X } from 'lucide-react';
import type { StreamCodecCapabilities, StreamFpsOption, StreamQualityMode } from '../../../types';
import type { CodecPreference } from '../../../utils/streamStateMachine';
import type { ScreenAspectPreset } from '../../../utils/viewportScale';
import type { DisplayOption, ExtendedQualityPreset, ScalingMode } from './types';

export interface StreamOpticsPopoverProps {
  isOpen: boolean;
  isBg: boolean;
  quality: ExtendedQualityPreset;
  qualityMode: StreamQualityMode;
  targetFps: StreamFpsOption;
  codecPreference: CodecPreference;
  codecCaps: StreamCodecCapabilities;
  aspectPreset: ScreenAspectPreset;
  scalingMode: ScalingMode;
  zoomFactor: number;
  viewOnly: boolean;
  availableDisplays: DisplayOption[];
  activeDisplayIndex: number;
  isWsReady: boolean;
  onChangeQuality: (q: ExtendedQualityPreset) => void;
  onChangeQualityMode: (m: StreamQualityMode) => void;
  onChangeFps: (fps: StreamFpsOption) => void;
  onChangeCodec: (c: CodecPreference) => void;
  onRetryH264?: () => void;
  onChangeAspect: (a: ScreenAspectPreset) => void;
  onChangeScalingMode: (s: ScalingMode) => void;
  onChangeZoom: (z: number) => void;
  onToggleViewOnly: () => void;
  onSelectDisplay: (displayIndex: number) => void;
  onRefreshDisplays: () => void;
  onClose: () => void;
}

export const StreamOpticsPopover: React.FC<StreamOpticsPopoverProps> = ({
  isOpen,
  isBg,
  quality,
  qualityMode,
  targetFps,
  codecPreference,
  codecCaps,
  aspectPreset,
  scalingMode,
  zoomFactor,
  viewOnly,
  availableDisplays,
  activeDisplayIndex,
  isWsReady,
  onChangeQuality,
  onChangeQualityMode,
  onChangeFps,
  onChangeCodec,
  onRetryH264,
  onChangeAspect,
  onChangeScalingMode,
  onChangeZoom,
  onToggleViewOnly,
  onSelectDisplay,
  onRefreshDisplays,
  onClose,
}) => {
  if (!isOpen) return null;

  return (
    <>
      <div className="fixed inset-0 z-40" onClick={onClose} />
      <div
        data-optics-popover="true"
        onPointerDown={(e) => e.stopPropagation()}
        className="fixed top-12 right-2 sm:right-4 z-50 w-[min(368px,calc(100vw-1rem))] max-h-[calc(100dvh-4.25rem)] overflow-y-auto rounded-[24px] bg-[#0a0f1e]/96 border border-cyan-500/35 shadow-[0_18px_50px_rgba(0,0,0,0.75)] p-3.5 space-y-3 text-[#f8fafc] motion-popover-in"
      >
        <div className="flex items-center justify-between border-b border-white/10 pb-2">
          <span className="text-[11px] font-mono font-bold uppercase tracking-wider text-cyan-300">
            {isBg ? 'Оптика & Монитори' : 'Stream Optics & Displays'}
          </span>
          <button
            type="button"
            onClick={onClose}
            className="text-slate-400 hover:text-white cursor-pointer"
            aria-label={isBg ? 'Затвори' : 'Close optics'}
          >
            <X className="w-4 h-4" />
          </button>
        </div>

        {/* Codec Selector */}
        <div className="space-y-1.5">
          <div className="flex items-center justify-between">
            <span className="text-[10px] font-mono uppercase tracking-wider text-slate-400">
              {isBg ? 'Кодек' : 'Codec'}
            </span>
            {codecCaps.h264Supported && (
              <span className="text-[9.5px] font-mono text-emerald-300">
                WebCodecs H.264 Ready
              </span>
            )}
          </div>
          <div className="grid grid-cols-3 gap-1">
            {(
              [
                { id: 'auto', label: 'Auto (H.264)' },
                { id: 'jpeg', label: 'JPEG' },
                { id: 'sharp', label: 'Sharp 4:4:4' },
              ] as const
            ).map((opt) => (
              <button
                key={opt.id}
                type="button"
                onClick={() => onChangeCodec(opt.id)}
                className={`h-7 rounded-full text-[10px] font-mono font-bold transition cursor-pointer border ${
                  codecPreference === opt.id
                    ? 'bg-cyan-500/25 text-cyan-100 border-cyan-400/60'
                    : 'bg-white/5 text-slate-300 border-white/10 hover:bg-white/10'
                }`}
              >
                {opt.label}
              </button>
            ))}
          </div>
          {!codecCaps.secureContext && (
            <div className="flex items-start gap-1.5 rounded-xl bg-amber-500/12 border border-amber-500/30 px-2.5 py-1.5 text-[10px] text-amber-200 leading-snug">
              <ShieldAlert className="w-3.5 h-3.5 shrink-0 mt-0.5 text-amber-400" />
              <span>
                {isBg
                  ? 'H.264 WebCodecs изисква защитен контекст (HTTPS или localhost). На обикновен HTTP LAN се използва JPEG.'
                  : 'Hardware H.264 requires a SecureContext (HTTPS or localhost). Plain HTTP LAN falls back to JPEG.'}
              </span>
            </div>
          )}
          {codecCaps.secureContext && !codecCaps.h264Supported && onRetryH264 && (
            <button
              type="button"
              onClick={onRetryH264}
              className="w-full h-7 rounded-xl bg-cyan-500/15 hover:bg-cyan-500/25 border border-cyan-400/35 text-cyan-200 text-[10px] font-mono font-bold flex items-center justify-center gap-1.5 cursor-pointer"
            >
              <RefreshCw className="w-3 h-3" />
              {isBg ? 'Опитай H.264 декодер отново' : 'Retry H.264 Decoder'}
            </button>
          )}
        </div>

        {/* Resolution Presets */}
        <div className="space-y-1.5">
          <span className="text-[10px] font-mono uppercase tracking-wider text-slate-400">
            {isBg ? 'Резолюция (строг лимит)' : 'Resolution Cap'}
          </span>
          <div className="grid grid-cols-3 gap-1">
            {(
              [
                { id: 'native', label: isBg ? 'Native (1:1)' : 'Native' },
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
                onClick={() => onChangeQuality(q.id)}
                className={`h-7 rounded-full text-[10.5px] font-mono font-bold transition cursor-pointer border ${
                  quality === q.id
                    ? 'bg-cyan-500/25 text-cyan-100 border-cyan-400/60'
                    : 'bg-white/5 text-slate-300 border-white/10 hover:bg-white/10'
                }`}
              >
                {q.label}
              </button>
            ))}
          </div>
        </div>

        {/* Picture Mode & FPS */}
        <div className="grid grid-cols-2 gap-2.5">
          <div className="space-y-1.5">
            <span className="text-[10px] font-mono uppercase tracking-wider text-slate-400">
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
                  onClick={() => onChangeQualityMode(m.id)}
                  className={`h-7 px-2.5 rounded-full text-[10.5px] font-mono font-bold transition cursor-pointer border ${
                    qualityMode === m.id
                      ? 'bg-violet-500/25 text-violet-100 border-violet-400/60'
                      : 'bg-white/5 text-slate-300 border-white/10 hover:bg-white/10'
                  }`}
                >
                  {m.label}
                </button>
              ))}
            </div>
          </div>

          <div className="space-y-1.5">
            <span className="text-[10px] font-mono uppercase tracking-wider text-slate-400">
              {isBg ? 'Честота (FPS)' : 'Frame Rate'}
            </span>
            <div className="grid grid-cols-2 gap-1">
              {([120, 60, 30, 15] as const).map((fpsOpt) => (
                <button
                  key={fpsOpt}
                  type="button"
                  onClick={() => onChangeFps(fpsOpt)}
                  className={`h-7 rounded-full text-[10.5px] font-mono font-bold transition cursor-pointer border ${
                    targetFps === fpsOpt
                      ? 'bg-cyan-500/25 text-cyan-100 border-cyan-400/60'
                      : 'bg-white/5 text-slate-300 border-white/10 hover:bg-white/10'
                  }`}
                >
                  {fpsOpt}
                </button>
              ))}
            </div>
          </div>
        </div>

        {/* Scaling Mode (Fit / Fill / 1:1 Native) & Aspect */}
        <div className="grid grid-cols-2 gap-2.5">
          <div className="space-y-1">
            <span className="text-[10px] font-mono uppercase tracking-wider text-slate-400">
              {isBg ? 'Мащабиране' : 'Scaling'}
            </span>
            <div className="grid grid-cols-3 gap-1">
              {(
                [
                  { id: 'fit', label: 'Fit' },
                  { id: 'fill', label: 'Fill' },
                  { id: 'native', label: '1:1' },
                ] as const
              ).map((s) => (
                <button
                  key={s.id}
                  type="button"
                  onClick={() => onChangeScalingMode(s.id)}
                  className={`h-7 rounded-full text-[10px] font-mono font-bold transition cursor-pointer border ${
                    scalingMode === s.id
                      ? 'bg-cyan-500/25 text-cyan-100 border-cyan-400/60'
                      : 'bg-white/5 text-slate-300 border-white/10 hover:bg-white/10'
                  }`}
                >
                  {s.label}
                </button>
              ))}
            </div>
          </div>

          <div className="space-y-1">
            <span className="text-[10px] font-mono uppercase tracking-wider text-slate-400">
              {isBg ? 'Съотношение' : 'Aspect'}
            </span>
            <select
              value={aspectPreset}
              onChange={(e) => onChangeAspect(e.target.value as ScreenAspectPreset)}
              aria-label={isBg ? 'Съотношение на екрана' : 'Aspect Ratio Preset'}
              className="w-full h-7 bg-[#111827] border border-white/15 text-[#f8fafc] text-[11px] font-mono rounded-full px-2.5 outline-none cursor-pointer"
            >
              <option value="fit">{isBg ? 'Адаптивно (Fit)' : 'Auto Fit'}</option>
              <option value="16:9">16:9</option>
              <option value="16:10">16:10</option>
              <option value="21:9">21:9</option>
              <option value="4:3">4:3</option>
              <option value="fill">{isBg ? 'Запълване (Fill)' : 'Stretch Fill'}</option>
            </select>
          </div>
        </div>

        {/* Zoom & View-Only Toggle */}
        <div className="grid grid-cols-2 gap-2.5 items-end">
          <div className="space-y-1">
            <span className="text-[10px] font-mono uppercase tracking-wider text-slate-400">
              {isBg ? 'Приближение' : 'Zoom'} ({zoomFactor.toFixed(1)}x)
            </span>
            <div className="grid grid-cols-3 gap-1">
              {[1, 1.5, 2].map((z) => (
                <button
                  key={z}
                  type="button"
                  onClick={() => onChangeZoom(z)}
                  className={`h-7 rounded-full text-[10.5px] font-mono font-bold transition cursor-pointer border ${
                    Math.abs(zoomFactor - z) < 0.05
                      ? 'bg-cyan-500/25 text-cyan-100 border-cyan-400/60'
                      : 'bg-white/5 text-slate-300 border-white/10 hover:bg-white/10'
                  }`}
                >
                  {z}x
                </button>
              ))}
            </div>
          </div>

          <button
            type="button"
            onClick={onToggleViewOnly}
            className={`h-7 px-2.5 rounded-full text-[10.5px] font-mono font-bold flex items-center justify-center gap-1.5 border transition cursor-pointer ${
              viewOnly
                ? 'bg-amber-500/25 text-amber-200 border-amber-400/55'
                : 'bg-white/5 text-slate-300 border-white/15 hover:bg-white/10'
            }`}
            aria-pressed={viewOnly}
          >
            {viewOnly ? <Lock className="w-3 h-3" /> : <Eye className="w-3 h-3" />}
            <span>{viewOnly ? (isBg ? 'Заключено' : 'View Only') : (isBg ? 'Контрол Вкл.' : 'Control On')}</span>
          </button>
        </div>

        {/* Rich Monitor Cards with 1-Click Refresh */}
        {isWsReady && (
          <div className="space-y-1.5 border-t border-white/10 pt-2.5">
            <div className="flex items-center justify-between">
              <span className="text-[10px] font-mono uppercase tracking-wider text-slate-400">
                {isBg ? 'Монитори' : 'Displays'} ({Math.max(1, availableDisplays.length)})
              </span>
              <button
                type="button"
                onClick={onRefreshDisplays}
                className="flex items-center gap-1 text-[10px] font-mono text-cyan-300 hover:text-cyan-200 cursor-pointer"
                title={isBg ? 'Обнови списъка с монитори' : 'Refresh Displays'}
              >
                <RefreshCw className="w-3 h-3" />
                {isBg ? 'Обнови' : 'Refresh'}
              </button>
            </div>
            <div className="grid grid-cols-1 sm:grid-cols-2 gap-1.5">
              {(availableDisplays.length > 0
                ? availableDisplays
                : [{ id: 1, index: 1, label: 'Display 1', width: 1920, height: 1080, primary: true }]
              ).map((disp, idx) => {
                const dispIdx = disp.index ?? disp.id ?? idx + 1;
                const active = activeDisplayIndex === dispIdx;
                return (
                  <button
                    key={dispIdx}
                    type="button"
                    onClick={() => onSelectDisplay(dispIdx)}
                    className={`p-2 rounded-xl border text-left transition cursor-pointer flex items-center gap-2 ${
                      active
                        ? 'bg-cyan-500/20 border-cyan-400/60 text-white'
                        : 'bg-white/5 border-white/10 text-slate-300 hover:bg-white/10'
                    }`}
                  >
                    <Monitor className={`w-4 h-4 shrink-0 ${active ? 'text-cyan-300' : 'text-slate-400'}`} />
                    <div className="min-w-0 flex-1">
                      <div className="flex items-center gap-1 text-[10.5px] font-mono font-bold truncate">
                        <span>M{dispIdx}</span>
                        {disp.primary && <Star className="w-2.5 h-2.5 text-amber-400 fill-amber-400 shrink-0" />}
                        <span className="truncate opacity-80 font-normal">
                          {disp.label || disp.name || `Display ${dispIdx}`}
                        </span>
                      </div>
                      <div className="text-[9.5px] font-mono text-slate-400 tabular-nums">
                        {disp.width}×{disp.height}
                      </div>
                    </div>
                  </button>
                );
              })}
            </div>
          </div>
        )}
      </div>
    </>
  );
};
