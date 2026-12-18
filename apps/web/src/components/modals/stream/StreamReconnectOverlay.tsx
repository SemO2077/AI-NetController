import React from 'react';
import {
  AlertTriangle,
  KeyRound,
  Loader2,
  Monitor,
  Power,
  RefreshCw,
  WifiOff,
} from 'lucide-react';
import type { HostDevice } from '../../../types';

export interface StreamReconnectOverlayProps {
  device: HostDevice;
  isBg: boolean;
  isDeviceOnline: boolean;
  isWsReady: boolean;
  isConnecting: boolean;
  isReconnecting: boolean;
  reconnectAttempt: number;
  lastDisconnectMessage: string | null;
  hasFrame: boolean;
  streamTimedOut: boolean;
  wsUrl?: string;
  inlinePin: string;
  rememberDevice: boolean;
  isPairingInline: boolean;
  inlinePairError: string | null;
  onInlinePinChange: (val: string) => void;
  onRememberDeviceChange: (val: boolean) => void;
  onSubmitPairOrConnect: (e?: React.FormEvent) => void;
  onReconnectNow?: () => void;
  onRefreshFrame?: () => void;
  onSendWol?: (device: HostDevice) => void;
  onOpenConnection?: () => void;
}

export const StreamReconnectOverlay: React.FC<StreamReconnectOverlayProps> = ({
  device,
  isBg,
  isDeviceOnline,
  isWsReady,
  isConnecting,
  isReconnecting,
  reconnectAttempt,
  lastDisconnectMessage,
  hasFrame,
  streamTimedOut,
  wsUrl,
  inlinePin,
  rememberDevice,
  isPairingInline,
  inlinePairError,
  onInlinePinChange,
  onRememberDeviceChange,
  onSubmitPairOrConnect,
  onReconnectNow,
  onRefreshFrame,
  onSendWol,
  onOpenConnection,
}) => {
  const isHttps = typeof window !== 'undefined' && window.location.protocol === 'https:';
  const targetUrl = wsUrl || `ws://${device.ip}:${device.port || 8765}`;
  const isMixedContentError =
    (isHttps && targetUrl.toLowerCase().startsWith('ws://')) ||
    Boolean(lastDisconnectMessage && /mixed|ws:\/\/|https/i.test(lastDisconnectMessage));
  const isPortOrOriginError = Boolean(
    lastDisconnectMessage && /403|origin|port|unreachable|refused/i.test(lastDisconnectMessage)
  );

  // 1) Offline PC (not online and no active WS) -> 1-click Wake-on-LAN
  if (!isDeviceOnline && !isWsReady && !isConnecting && !isReconnecting) {
    return (
      <div
        onPointerDown={(e) => e.stopPropagation()}
        className="absolute inset-0 z-30 flex items-center justify-center bg-[#030611]/92 p-5"
      >
        <div className="flex flex-col items-center gap-3.5 text-center max-w-sm rounded-3xl bg-[#0b1120] border border-white/12 p-6 shadow-2xl">
          <div className="w-14 h-14 rounded-2xl bg-slate-800/80 border border-white/10 flex items-center justify-center text-slate-400">
            <Monitor className="w-7 h-7" />
          </div>
          <p className="text-sm font-display font-bold text-[#f8fafc]">
            {isBg ? `${device.name} е офлайн` : `${device.name} is Offline`}
          </p>
          <p className="text-xs text-[#94a3b8] leading-relaxed">
            {isBg
              ? 'Компютърът не отговаря. Събудете го чрез Wake-on-LAN, за да започнете поточно предаване.'
              : 'This host is currently unreachable. Send a Wake-on-LAN magic packet to boot it up.'}
          </p>
          <div className="flex items-center gap-2 pt-1 flex-wrap justify-center">
            {onSendWol && device.mac && (
              <button
                type="button"
                onClick={() => onSendWol(device)}
                className="px-4 py-2 rounded-full bg-emerald-500 hover:bg-emerald-400 text-[#020617] text-xs font-mono font-bold flex items-center gap-1.5 cursor-pointer transition shadow-[0_0_20px_rgba(16,185,129,0.35)]"
              >
                <Power className="w-3.5 h-3.5" />
                {isBg ? 'Събуди (WoL)' : 'Wake-on-LAN'}
              </button>
            )}
            {onReconnectNow && (
              <button
                type="button"
                onClick={onReconnectNow}
                className="px-4 py-2 rounded-full bg-white/10 hover:bg-white/18 border border-white/15 text-[#e2e8f0] text-xs font-mono font-bold flex items-center gap-1.5 cursor-pointer transition"
              >
                <RefreshCw className="w-3.5 h-3.5" />
                {isBg ? 'Опитай връзка' : 'Try Connect'}
              </button>
            )}
          </div>
        </div>
      </div>
    );
  }

  // 2) Transient drop / Reconnecting while preserving last rendered frame underneath (dimmed)
  if (isReconnecting && !isWsReady) {
    return (
      <div
        onPointerDown={(e) => e.stopPropagation()}
        className={`absolute inset-0 z-30 flex items-center justify-center p-4 ${
          hasFrame ? 'bg-[#020617]/65' : 'bg-[#030611]/92'
        }`}
      >
        <div className="flex items-center gap-3 px-4 py-3 rounded-2xl bg-[#0b1120]/96 border border-amber-400/45 shadow-2xl max-w-md flex-wrap justify-center">
          <Loader2 className="w-4 h-4 text-amber-400 animate-spin shrink-0" />
          <div className="text-left">
            <p className="text-xs font-mono font-bold text-amber-200">
              {isBg
                ? `Повторно свързване (опит #${reconnectAttempt || 1})...`
                : `Reconnecting (attempt #${reconnectAttempt || 1})...`}
            </p>
            <p className="text-[10.5px] font-mono text-slate-400">
              {hasFrame
                ? isBg
                  ? 'Последният кадър е замразен до възстановяване'
                  : 'Last frame frozen while re-establishing tunnel'
                : device.ip}
            </p>
          </div>
          {onReconnectNow && (
            <button
              type="button"
              onClick={onReconnectNow}
              className="px-3 py-1.5 rounded-full bg-cyan-500 hover:bg-cyan-400 text-[#020617] text-[11px] font-mono font-bold cursor-pointer transition shrink-0"
            >
              {isBg ? 'Свържи сега' : 'Reconnect Now'}
            </button>
          )}
        </div>
      </div>
    );
  }

  // 3) Connecting spinner
  if (isConnecting && !isWsReady) {
    return (
      <div
        onPointerDown={(e) => e.stopPropagation()}
        className="absolute inset-0 z-30 flex flex-col items-center justify-center gap-3 bg-[#030611]/88 text-[#cbd5e1]"
      >
        <RefreshCw className="w-8 h-8 animate-spin text-cyan-400" />
        <p className="text-xs sm:text-sm font-mono text-[#e2e8f0]">
          {isBg ? `Свързване към ${device.name}...` : `Connecting to ${device.name}...`}
        </p>
      </div>
    );
  }

  // 4) Not connected -> Mixed-Content/Port warning or Auth/PIN pairing card
  if (!isWsReady) {
    return (
      <div
        onPointerDown={(e) => e.stopPropagation()}
        className={`absolute inset-0 z-30 flex items-center justify-center p-4 ${
          hasFrame ? 'bg-[#020617]/72' : 'bg-[#030611]/92'
        }`}
      >
        <div className="flex flex-col items-center gap-3 px-5 py-6 text-center max-w-md rounded-3xl bg-[#0b1120] border border-white/15 shadow-2xl">
          <div
            className={`w-12 h-12 rounded-2xl flex items-center justify-center border ${
              isMixedContentError || isPortOrOriginError
                ? 'bg-rose-500/15 border-rose-400/45 text-rose-300'
                : 'bg-amber-500/15 border-amber-400/40 text-amber-300'
            }`}
          >
            {isMixedContentError || isPortOrOriginError ? (
              <AlertTriangle className="w-6 h-6" />
            ) : (
              <KeyRound className="w-6 h-6" />
            )}
          </div>

          <p className="text-sm font-display font-bold text-[#f8fafc]">
            {isMixedContentError
              ? isBg
                ? 'Блокирана Mixed-Content връзка (HTTPS → ws://)'
                : 'LAN Mixed-Content Blocked (HTTPS → ws://)'
              : isPortOrOriginError
              ? isBg
                ? 'Грешка при връзка / порт или Origin'
                : 'Connection / Port or Origin Error'
              : isBg
              ? 'Свържете се с PC агента за жива картина'
              : 'Connect to PC Agent for Live Screen'}
          </p>

          {isMixedContentError ? (
            <p className="text-xs text-rose-200/90 leading-relaxed">
              {isBg
                ? 'Браузърът блокира некриптиран ws:// поток от HTTPS страница. Отворете през локален HTTP, localhost или WSS шлюз.'
                : 'Browser blocks unencrypted ws:// from HTTPS pages. Use a wss:// gateway or open the web app over local HTTP / localhost.'}
            </p>
          ) : isPortOrOriginError && lastDisconnectMessage ? (
            <p className="text-xs text-amber-200/90 font-mono leading-relaxed">{lastDisconnectMessage}</p>
          ) : (
            <p className="text-xs text-[#cbd5e1] leading-relaxed">
              {isBg
                ? `Въведете 6-цифрения PIN от ${device.name} (${device.ip}) или натиснете Свържи, ако вече сте сдвоени.`
                : `Enter the 6-digit PIN shown on ${device.name} (${device.ip}), or click Connect if already paired.`}
            </p>
          )}

          <form onSubmit={onSubmitPairOrConnect} className="w-full space-y-2.5 pt-1">
            <div className="flex items-center gap-2">
              <input
                type="text"
                inputMode="numeric"
                maxLength={6}
                value={inlinePin}
                onChange={(e) => onInlinePinChange(e.target.value.replace(/\D/g, '').slice(0, 6))}
                placeholder={isBg ? '6-цифрен PIN (по избор)' : '6-digit PIN (optional)'}
                className="flex-1 min-h-[40px] px-3 py-2 rounded-xl bg-[#090d1a] border border-white/20 focus:border-cyan-400 text-xs font-mono text-amber-300 placeholder:text-slate-400 tracking-widest outline-none"
              />
              <button
                type="submit"
                disabled={isPairingInline}
                className="min-h-[40px] px-4 py-2 rounded-xl bg-cyan-400 hover:bg-cyan-300 disabled:opacity-50 text-[#020617] text-xs font-mono font-bold transition cursor-pointer shrink-0"
              >
                {isPairingInline
                  ? isBg
                    ? 'Сдвояване...'
                    : 'Pairing...'
                  : inlinePin.trim()
                  ? isBg
                    ? 'Сдвои'
                    : 'Pair & Go'
                  : isBg
                  ? 'Свържи'
                  : 'Connect'}
              </button>
            </div>

            <label className="flex items-center justify-center gap-2 text-[11px] text-slate-300 cursor-pointer select-none">
              <input
                type="checkbox"
                checked={rememberDevice}
                onChange={(e) => onRememberDeviceChange(e.target.checked)}
                className="accent-cyan-400 rounded cursor-pointer"
              />
              <span>
                {isBg
                  ? 'Запомни това устройство (запази PSK след презареждане)'
                  : 'Remember this device (persist pairing across reloads)'}
              </span>
            </label>
          </form>

          {inlinePairError && (
            <p className="text-[11px] text-rose-300 font-mono">{inlinePairError}</p>
          )}

          <div className="flex items-center gap-3 pt-1 flex-wrap justify-center">
            {onReconnectNow && (
              <button
                type="button"
                onClick={onReconnectNow}
                className="text-[11px] text-emerald-300 hover:text-emerald-200 flex items-center gap-1 cursor-pointer font-mono"
              >
                <RefreshCw className="w-3 h-3" />
                {isBg ? 'Опитай отново' : 'Reconnect Now'}
              </button>
            )}
            {onSendWol && device.mac && (
              <button
                type="button"
                onClick={() => onSendWol(device)}
                className="text-[11px] text-amber-300 hover:text-amber-200 flex items-center gap-1 cursor-pointer font-mono"
              >
                <Power className="w-3 h-3" />
                {isBg ? 'Събуди (WoL)' : 'Wake-on-LAN'}
              </button>
            )}
            {onOpenConnection && (
              <button
                type="button"
                onClick={onOpenConnection}
                className="text-[11px] text-cyan-300 hover:text-cyan-200 underline cursor-pointer"
              >
                {isBg ? 'WebSocket настройки' : 'WS Settings'}
              </button>
            )}
          </div>
        </div>
      </div>
    );
  }

  // 5) Connected via WS, awaiting first frame or timed out
  if (!hasFrame) {
    return (
      <div
        onPointerDown={(e) => e.stopPropagation()}
        className="absolute inset-0 z-20 flex flex-col items-center justify-center gap-3 text-[#cbd5e1] px-6 text-center pointer-events-auto"
      >
        {streamTimedOut ? (
          <>
            <WifiOff className="w-8 h-8 text-amber-400" />
            <p className="text-sm font-mono text-amber-200 max-w-md">
              {isBg
                ? 'Няма получен видео кадър от хост агента.'
                : 'No video frame received yet from host agent.'}
            </p>
            <div className="flex items-center gap-2">
              {onRefreshFrame && (
                <button
                  type="button"
                  onClick={onRefreshFrame}
                  className="px-4 py-1.5 rounded-full bg-cyan-500/25 hover:bg-cyan-500/35 border border-cyan-400/50 text-cyan-200 text-xs font-mono font-bold transition cursor-pointer"
                >
                  {isBg ? 'Поискай кадър отново' : 'Request Keyframe'}
                </button>
              )}
              {onReconnectNow && (
                <button
                  type="button"
                  onClick={onReconnectNow}
                  className="px-4 py-1.5 rounded-full bg-white/10 hover:bg-white/18 border border-white/15 text-slate-200 text-xs font-mono font-bold transition cursor-pointer"
                >
                  {isBg ? 'Свържи отново' : 'Reconnect'}
                </button>
              )}
            </div>
          </>
        ) : (
          <>
            <RefreshCw className="w-8 h-8 animate-spin text-cyan-400" />
            <p className="text-xs sm:text-sm font-mono text-[#e2e8f0]">
              {isBg
                ? 'Установяване на криптиран видео поток...'
                : 'Establishing authenticated screen stream...'}
            </p>
          </>
        )}
      </div>
    );
  }

  return null;
};
