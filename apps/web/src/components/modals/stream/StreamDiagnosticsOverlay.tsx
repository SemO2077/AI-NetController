import React, { useEffect, useState } from 'react';
import { Activity, Cpu, RefreshCw, Shield, Wifi, X } from 'lucide-react';
import type { StreamCodecCapabilities, StreamQualityMode, StreamStats } from '../../../types';
import { getLatestStreamStats, subscribeStreamStats } from '../../../store/screenStore';
import { useWorkerStore } from '../../../store/workerStore';

export interface StreamDiagnosticsOverlayProps {
  isOpen: boolean;
  isBg: boolean;
  codecCaps: StreamCodecCapabilities;
  qualityMode: StreamQualityMode;
  targetFps: number;
  isVaultEncrypted: boolean;
  onRetryH264?: () => void;
  onClose: () => void;
}

export const StreamDiagnosticsOverlay: React.FC<StreamDiagnosticsOverlayProps> = ({
  isOpen,
  isBg,
  codecCaps,
  qualityMode,
  targetFps,
  isVaultEncrypted,
  onRetryH264,
  onClose,
}) => {
  const [stats, setStats] = useState<StreamStats>(() => getLatestStreamStats());
  const [fpsHistory, setFpsHistory] = useState<number[]>(() => []);
  const latency = useWorkerStore((s) => s.latency);
  const jitterMs = useWorkerStore((s) => s.heartbeatMetrics?.jitterMs ?? 0);

  useEffect(() => {
    if (!isOpen) return;
    const initial = getLatestStreamStats();
    setStats(initial);
    setFpsHistory([initial.presentedFps]);
    return subscribeStreamStats((next) => {
      setStats(next);
      setFpsHistory((prev) => [...prev.slice(-29), next.presentedFps]);
    });
  }, [isOpen]);

  if (!isOpen) return null;

  const maxSpark = Math.max(targetFps, ...fpsHistory, 30);
  const w = 220;
  const h = 44;
  const points =
    fpsHistory.length > 1
      ? fpsHistory
          .map((v, i) => {
            const x = (i / (fpsHistory.length - 1)) * w;
            const y = h - Math.min(1, Math.max(0, v / maxSpark)) * (h - 6) - 3;
            return `${x.toFixed(1)},${y.toFixed(1)}`;
          })
          .join(' ')
      : `0,${h - 4} ${w},${h - 4}`;

  const codecLabel = stats.activeCodec !== 'none' ? stats.activeCodec.toUpperCase() : 'JPEG';
  const rttMs = typeof latency === 'number' && latency > 0 ? latency : 0;
  const estTotalMs = Math.round((rttMs + stats.decryptMs + stats.decodeMs) * 10) / 10;

  return (
    <div
      data-diagnostics-overlay="true"
      onPointerDown={(e) => e.stopPropagation()}
      className="absolute top-12 right-2 sm:right-3 z-50 w-[min(300px,calc(100vw-1rem))] rounded-2xl bg-[#070b16]/94 border border-cyan-500/35 shadow-[0_12px_40px_rgba(0,0,0,0.65)] p-3 text-[#f1f5f9] font-mono text-[10.5px] space-y-2.5"
    >
      <div className="flex items-center justify-between border-b border-white/10 pb-1.5">
        <span className="flex items-center gap-1.5 text-cyan-300 font-bold tracking-wider uppercase text-[10px]">
          <Activity className="w-3.5 h-3.5" />
          {isBg ? 'Жива Диагностика' : 'Live Stream Diagnostics'}
        </span>
        <button
          type="button"
          onClick={onClose}
          className="text-slate-400 hover:text-white cursor-pointer"
          aria-label={isBg ? 'Затвори' : 'Close diagnostics'}
        >
          <X className="w-3.5 h-3.5" />
        </button>
      </div>

      {/* FPS Sparkline */}
      <div className="rounded-xl bg-black/45 border border-white/10 p-2">
        <div className="flex items-center justify-between mb-1">
          <span className="text-slate-400">{isBg ? 'Честота (FPS)' : 'Frame Rate'}</span>
          <span className="text-emerald-300 font-bold tabular-nums">
            {stats.presentedFps} / {targetFps} FPS
          </span>
        </div>
        <svg viewBox={`0 0 ${w} ${h}`} className="w-full h-11 overflow-visible">
          <polyline
            fill="none"
            stroke="#22d3ee"
            strokeWidth="2"
            strokeLinejoin="round"
            strokeLinecap="round"
            points={points}
          />
        </svg>
      </div>

      {/* Latency Breakdown */}
      <div className="grid grid-cols-2 gap-1.5">
        <div className="rounded-lg bg-white/5 border border-white/10 px-2 py-1.5">
          <div className="text-[9px] text-slate-400 uppercase">{isBg ? 'Общо' : 'Total Est.'}</div>
          <div className="text-xs font-bold text-cyan-300 tabular-nums">{estTotalMs.toFixed(1)} ms</div>
        </div>
        <div className="rounded-lg bg-white/5 border border-white/10 px-2 py-1.5">
          <div className="text-[9px] text-slate-400 uppercase">RTT / {isBg ? 'Джитър' : 'Jitter'}</div>
          <div className="text-xs font-bold text-emerald-300 tabular-nums">
            {rttMs}ms <span className="text-[9px] text-slate-400">±{jitterMs.toFixed(1)}</span>
          </div>
        </div>
        <div className="rounded-lg bg-white/5 border border-white/10 px-2 py-1.5">
          <div className="text-[9px] text-slate-400 uppercase">AEAD Decrypt</div>
          <div className="text-xs font-bold text-violet-300 tabular-nums">{stats.decryptMs.toFixed(2)} ms</div>
        </div>
        <div className="rounded-lg bg-white/5 border border-white/10 px-2 py-1.5">
          <div className="text-[9px] text-slate-400 uppercase">{isBg ? 'Декодиране' : 'Decode'}</div>
          <div className="text-xs font-bold text-sky-300 tabular-nums">{stats.decodeMs.toFixed(1)} ms</div>
        </div>
      </div>

      {/* Stream Stats */}
      <div className="space-y-1 text-[10px] border-t border-white/10 pt-2">
        <div className="flex items-center justify-between">
          <span className="text-slate-400 flex items-center gap-1">
            <Cpu className="w-3 h-3 text-cyan-400" />
            {isBg ? 'Кодек' : 'Codec'}
          </span>
          <span className="text-white font-bold">{codecLabel}</span>
        </div>
        <div className="flex items-center justify-between">
          <span className="text-slate-400">{isBg ? 'Резолюция' : 'Resolution'}</span>
          <span className="tabular-nums">{stats.width}×{stats.height}</span>
        </div>
        <div className="flex items-center justify-between">
          <span className="text-slate-400">{isBg ? 'Битрейт' : 'Bitrate'}</span>
          <span className="tabular-nums text-cyan-200">{stats.bitrateMbps.toFixed(2)} Mbps</span>
        </div>
        <div className="flex items-center justify-between">
          <span className="text-slate-400">{isBg ? 'Изпуснати' : 'Dropped'}</span>
          <span className={stats.droppedFrames > 0 ? 'text-amber-300 font-bold tabular-nums' : 'text-emerald-300 tabular-nums'}>
            {stats.droppedFrames}
          </span>
        </div>
        <div className="flex items-center justify-between">
          <span className="text-slate-400">ABR / {isBg ? 'Режим' : 'Mode'}</span>
          <span className="uppercase">{qualityMode}</span>
        </div>
        <div className="flex items-center justify-between">
          <span className="text-slate-400 flex items-center gap-1">
            <Wifi className="w-3 h-3 text-emerald-400" />
            WebCodecs
          </span>
          <span className={codecCaps.h264Supported ? 'text-emerald-300' : 'text-amber-300'}>
            {codecCaps.h264Supported
              ? 'H.264 HW'
              : !codecCaps.secureContext
              ? isBg
                ? 'Изисква HTTPS'
                : 'Needs HTTPS'
              : codecCaps.h264Disabled
              ? isBg
                ? 'Изключен (fallback)'
                : 'Disabled (fallback)'
              : 'JPEG Fallback'}
          </span>
        </div>
        <div className="flex items-center justify-between">
          <span className="text-slate-400 flex items-center gap-1">
            <Shield className="w-3 h-3 text-emerald-400" />
            {isBg ? 'Защита' : 'Crypto'}
          </span>
          <span className={isVaultEncrypted ? 'text-emerald-300' : 'text-amber-300'}>
            {isVaultEncrypted ? 'ChaCha20-Poly1305' : 'HMAC-LAN'}
          </span>
        </div>
      </div>

      {codecCaps.secureContext && !codecCaps.h264Supported && onRetryH264 && (
        <button
          type="button"
          onClick={onRetryH264}
          className="w-full py-1.5 rounded-xl bg-cyan-500/20 hover:bg-cyan-500/30 border border-cyan-400/45 text-cyan-200 font-bold flex items-center justify-center gap-1.5 cursor-pointer transition"
        >
          <RefreshCw className="w-3 h-3" />
          {isBg ? 'Опитай H.264 отново' : 'Retry Hardware H.264'}
        </button>
      )}
    </div>
  );
};
