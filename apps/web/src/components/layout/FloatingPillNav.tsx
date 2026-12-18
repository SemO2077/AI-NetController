import React, { useCallback, useRef, useState } from 'react';
import { Cpu, TerminalSquare, WandSparkles, SlidersHorizontal, Radio } from 'lucide-react';
import { useTranslation } from '../../i18n/useTranslation';
import { useWorkerStore } from '../../store/workerStore';
import { useUIStore } from '../../store/uiStore';

export type NavTab = 'fleet' | 'terminal' | 'chat' | 'settings';

interface FloatingPillNavProps {
  activeTab: NavTab;
  onChangeTab: (tab: NavTab) => void;
  isConnected?: boolean;
  isReconnecting?: boolean;
  latency?: number | null;
  onOpenNetworkConfig?: () => void;
}

interface NavConnectionPillProps {
  isConnectedOverride?: boolean;
  isReconnectingOverride?: boolean;
  latencyOverride?: number | null;
  onOpenNetworkConfig: () => void;
}

const NavConnectionPill: React.FC<NavConnectionPillProps> = React.memo(
  ({ isConnectedOverride, isReconnectingOverride, latencyOverride, onOpenNetworkConfig }) => {
    const { t, language } = useTranslation();
    const isBg = language === 'bg';
    const storeConnected = useWorkerStore((s) => s.isConnected);
    const storeReconnecting = useWorkerStore((s) => s.isReconnecting);
    const storeLatency = useWorkerStore((s) => s.latency);

    const isConnected = isConnectedOverride ?? storeConnected;
    const isReconnecting = isReconnectingOverride ?? storeReconnecting;
    const latency = latencyOverride !== undefined ? latencyOverride : storeLatency;

    return (
      <button
        type="button"
        onClick={onOpenNetworkConfig}
        className={`motion-btn relative z-10 shrink-0 h-[46px] px-3 sm:px-3.5 rounded-full border flex items-center gap-1.5 text-[11px] font-mono tabular-nums transition cursor-pointer ${
          isConnected
            ? 'squircle-emerald preserve-white border-white/50'
            : isReconnecting
            ? 'squircle-amber preserve-white border-white/50'
            : 'liquid-control-pill'
        }`}
        title={
          isConnected
            ? isBg
              ? `Свързан (${latency !== null ? `${Math.round(latency)}ms` : 'на живо'})`
              : `Connected (${latency !== null ? `${Math.round(latency)}ms` : 'live'})`
            : isReconnecting
            ? isBg
              ? 'Повторно свързване...'
              : 'Reconnecting to Host Agent...'
            : isBg
            ? 'Настрой адрес на хоста'
            : 'Configure Host Endpoint'
        }
        aria-label={
          isConnected
            ? isBg
              ? 'Свързан с хост агента'
              : 'Connected to host agent'
            : isReconnecting
            ? isBg
              ? 'Повторно свързване'
              : 'Reconnecting'
            : isBg
            ? 'Настрой мрежовата връзка'
            : 'Configure host endpoint'
        }
      >
        <span className="relative flex h-2 w-2 shrink-0">
          {(isConnected || isReconnecting) && (
            <span className="animate-ping absolute inline-flex h-full w-full rounded-full bg-white opacity-80" />
          )}
          <span
            className={`relative inline-flex rounded-full h-2 w-2 ${
              isConnected || isReconnecting ? 'bg-white' : 'bg-cyan-400'
            }`}
          />
        </span>
        <span className="hidden xs:inline font-bold">
          {isConnected && latency !== null
            ? `${Math.round(latency)}ms`
            : isConnected
            ? t('nav_connected')
            : isReconnecting
            ? '...'
            : 'LAN'}
        </span>
        <Radio className="w-3.5 h-3.5 xs:hidden" />
      </button>
    );
  }
);

NavConnectionPill.displayName = 'NavConnectionPill';

const FloatingPillNavComponent: React.FC<FloatingPillNavProps> = ({
  activeTab,
  onChangeTab,
  isConnected,
  isReconnecting,
  latency,
  onOpenNetworkConfig,
}) => {
  const { t, language } = useTranslation();
  const isBg = language === 'bg';
  const handedness = useUIStore((s) => s.handedness);

  const tabs = [
    {
      id: 'fleet' as NavTab,
      label: t('nav_devices'),
      icon: Cpu,
      shortcut: '1',
    },
    {
      id: 'terminal' as NavTab,
      label: t('nav_console'),
      icon: TerminalSquare,
      shortcut: '2',
    },
    {
      id: 'chat' as NavTab,
      label: t('nav_gemini_ai'),
      icon: WandSparkles,
      shortcut: '3',
    },
    {
      id: 'settings' as NavTab,
      label: t('nav_settings'),
      icon: SlidersHorizontal,
      shortcut: '4',
    },
  ];

  const activeIndex = Math.max(
    0,
    tabs.findIndex((tb) => tb.id === activeTab)
  );

  const trackRef = useRef<HTMLDivElement | null>(null);
  const scrubRef = useRef<{ active: boolean; startX: number; moved: boolean }>({
    active: false,
    startX: 0,
    moved: false,
  });
  const suppressClickRef = useRef(false);
  const [scrubFraction, setScrubFraction] = useState<number | null>(null);

  const resolveFractionAndTab = useCallback(
    (clientX: number) => {
      const el = trackRef.current;
      if (!el) return { frac: activeIndex, idx: activeIndex };
      const rect = el.getBoundingClientRect();
      if (rect.width <= 0) return { frac: activeIndex, idx: activeIndex };
      const rel = Math.max(0, Math.min(1, (clientX - rect.left) / rect.width));
      const idx = Math.min(tabs.length - 1, Math.max(0, Math.floor(rel * tabs.length)));
      const continuous = Math.max(0, Math.min(tabs.length - 1, rel * tabs.length - 0.5));
      return { frac: continuous, idx };
    },
    [activeIndex, tabs.length]
  );

  const handleTrackPointerDown = useCallback((e: React.PointerEvent<HTMLDivElement>) => {
    if (e.button !== 0 && e.pointerType === 'mouse') return;
    scrubRef.current = { active: true, startX: e.clientX, moved: false };
  }, []);

  const handleTrackPointerMove = useCallback(
    (e: React.PointerEvent<HTMLDivElement>) => {
      const st = scrubRef.current;
      if (!st.active) return;
      if (!st.moved && Math.abs(e.clientX - st.startX) > 10) {
        st.moved = true;
        try {
          (e.currentTarget as HTMLElement).setPointerCapture?.(e.pointerId);
        } catch {
          // Ignore browsers rejecting capture on synthetic events
        }
      }
      if (!st.moved) return;
      const { frac, idx } = resolveFractionAndTab(e.clientX);
      setScrubFraction(frac);
      const targetTab = tabs[idx]?.id;
      if (targetTab && targetTab !== activeTab) {
        onChangeTab(targetTab);
      }
    },
    [activeTab, onChangeTab, resolveFractionAndTab, tabs]
  );

  const handleTrackPointerEnd = useCallback(
    (e: React.PointerEvent<HTMLDivElement>) => {
      const st = scrubRef.current;
      if (!st.active) return;
      if (st.moved) {
        try {
          (e.currentTarget as HTMLElement).releasePointerCapture?.(e.pointerId);
        } catch {
          // Ignore release failures
        }
        const { idx } = resolveFractionAndTab(e.clientX);
        const targetTab = tabs[idx]?.id;
        if (targetTab && targetTab !== activeTab) {
          onChangeTab(targetTab);
        }
        suppressClickRef.current = true;
        window.setTimeout(() => {
          suppressClickRef.current = false;
        }, 60);
      }
      scrubRef.current.active = false;
      setScrubFraction(null);
    },
    [activeTab, onChangeTab, resolveFractionAndTab, tabs]
  );

  const handleNavWheel = useCallback(
    (e: React.WheelEvent<HTMLElement>) => {
      const delta = Math.abs(e.deltaX) > Math.abs(e.deltaY) ? e.deltaX : e.deltaY;
      if (Math.abs(delta) < 18) return;
      const nextIdx =
        delta > 0
          ? (activeIndex + 1) % tabs.length
          : (activeIndex - 1 + tabs.length) % tabs.length;
      onChangeTab(tabs[nextIdx].id);
    },
    [activeIndex, onChangeTab, tabs]
  );

  const lensPos = scrubFraction !== null ? scrubFraction : activeIndex;
  const isScrubbing = scrubFraction !== null;

  const connPill = onOpenNetworkConfig ? (
    <NavConnectionPill
      isConnectedOverride={isConnected}
      isReconnectingOverride={isReconnecting}
      latencyOverride={latency}
      onOpenNetworkConfig={onOpenNetworkConfig}
    />
  ) : null;

  return (
    <div className="fixed bottom-0 inset-x-0 z-40 px-3 sm:px-5 pb-[calc(env(safe-area-inset-bottom,8px)+0.55rem)] pt-1.5 select-none pointer-events-none">
      <nav
        aria-label={isBg ? 'Основна навигация' : 'Primary Navigation'}
        onWheel={handleNavWheel}
        className="landscape-compact-nav pointer-events-auto mx-auto max-w-xl glass-liquid-elevated liquid-capsule-refract rounded-full h-[64px] sm:h-[68px] px-2 py-1.5 flex items-center gap-1.5 relative overflow-hidden"
      >
        {/* Curved Top Optical Reflection Arc */}
        <div className="absolute inset-x-10 top-0 h-[1.5px] bg-gradient-to-r from-transparent via-white/90 to-transparent pointer-events-none z-20 opacity-90" />

        {handedness === 'left' && connPill}

        {/* 4 Equal-Width Scrubbable Apple Liquid Glass Destinations + Sliding Droplet Lens */}
        <div
          ref={trackRef}
          onPointerDown={handleTrackPointerDown}
          onPointerMove={handleTrackPointerMove}
          onPointerUp={handleTrackPointerEnd}
          onPointerCancel={handleTrackPointerEnd}
          style={{ touchAction: 'none' }}
          className="grid grid-cols-4 flex-1 h-full gap-1 min-w-0 relative z-10 cursor-grab active:cursor-grabbing"
        >
          {/* Continuous Morphing Liquid Glass Droplet Lens */}
          <div
            aria-hidden="true"
            className="absolute inset-y-0.5 left-0 w-1/4 px-0.5 pointer-events-none z-0"
            style={{
              transform: `translate3d(${lensPos * 100}%, 0, 0) scale(${
                isScrubbing ? 1.06 : 1
              }, ${isScrubbing ? 0.94 : 1})`,
              transition: isScrubbing
                ? 'transform 45ms linear'
                : 'transform 320ms var(--ease-bubbly)',
            }}
          >
            <div className="w-full h-full rounded-full liquid-hero-btn relative overflow-hidden">
              <div className="absolute inset-x-3 top-0 h-[1.5px] bg-gradient-to-r from-transparent via-white/90 to-transparent opacity-90" />
            </div>
          </div>

          {tabs.map((tab) => {
            const Icon = tab.icon;
            const isActive = activeTab === tab.id;

            return (
              <button
                key={tab.id}
                type="button"
                onClick={() => {
                  if (suppressClickRef.current) return;
                  if (activeTab !== tab.id) {
                    onChangeTab(tab.id);
                  }
                }}
                className="motion-btn-sm relative flex flex-col items-center justify-center h-full rounded-full cursor-pointer min-w-0 px-1.5 group z-10"
                title={`${tab.label} (${tab.shortcut})`}
                aria-label={tab.label}
                aria-current={isActive ? 'page' : undefined}
              >
                <div
                  className={`relative z-10 flex flex-col items-center justify-center gap-0.5 min-w-0 w-full transition-transform duration-200 ${
                    isActive ? 'preserve-white -translate-y-0.5 scale-[1.08]' : ''
                  }`}
                >
                  <Icon
                    className={`w-[19px] h-[19px] transition-colors duration-150 shrink-0 ${
                      isActive
                        ? 'text-white stroke-[2.4] drop-shadow-[0_2px_8px_rgba(0,0,0,0.22)]'
                        : 'ink-secondary group-hover:ink-primary stroke-[1.95]'
                    }`}
                  />
                  <span
                    className={`font-display text-[10px] xs:text-[10.5px] sm:text-[11px] font-bold tracking-tight truncate max-w-full leading-tight transition-colors duration-150 ${
                      isActive ? 'text-white' : 'ink-secondary group-hover:ink-primary'
                    }`}
                  >
                    {tab.label}
                  </span>
                </div>
              </button>
            );
          })}
        </div>

        {handedness !== 'left' && connPill}
      </nav>
    </div>
  );
};

export const FloatingPillNav = React.memo(FloatingPillNavComponent);
