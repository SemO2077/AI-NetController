import React, { useState, useRef, useEffect, useCallback } from 'react';
import { createPortal } from 'react-dom';
import {
  Sun,
  Moon,
  Sparkles,
  Check,
  Dices,
  SlidersHorizontal,
  Contrast,
} from 'lucide-react';
import {
  useUIStore,
  AccentColorPreset,
  ATMOSPHERE_THEMES,
  AmbientModePreset,
  ThemeMode,
} from '../../store/uiStore';
import { Presence } from './Presence';

interface ThemeQuickControlsProps {
  showAccentDots?: boolean;
  compact?: boolean;
  className?: string;
}

const ACCENT_DOTS: Array<{
  id: AccentColorPreset;
  label: string;
  labelBg: string;
  gradient: string;
}> = [
  {
    id: 'violet',
    label: 'Iridescent Violet',
    labelBg: 'Иридесцентно Виолетово',
    gradient: 'from-[#8b5cf6] via-[#a855f7] to-[#ec4899]',
  },
  {
    id: 'cobalt',
    label: 'Electric Azure',
    labelBg: 'Електриково Синьо',
    gradient: 'from-[#3b82f6] via-[#0ea5e9] to-[#6366f1]',
  },
  {
    id: 'cyan',
    label: 'Aqua Cyan',
    labelBg: 'Аква Циан',
    gradient: 'from-[#06b6d4] via-[#22d3ee] to-[#38bdf8]',
  },
  {
    id: 'emerald',
    label: 'Bio Mint',
    labelBg: 'Био Мента',
    gradient: 'from-[#10b981] via-[#34d399] to-[#2dd4bf]',
  },
  {
    id: 'rose',
    label: 'Coral Rose',
    labelBg: 'Коралова Роза',
    gradient: 'from-[#f43f5e] via-[#fb7185] to-[#fb923c]',
  },
  {
    id: 'amber',
    label: 'Solar Amber',
    labelBg: 'Соларен Кехлибар',
    gradient: 'from-[#f59e0b] via-[#fbbf24] to-[#f97316]',
  },
  {
    id: 'acid',
    label: 'Acid Lime',
    labelBg: 'Киселинен Лайм',
    gradient: 'from-[#84cc16] via-[#a3ff12] to-[#a855f7]',
  },
  {
    id: 'crimson',
    label: 'Crimson Magma',
    labelBg: 'Пурпурна Магма',
    gradient: 'from-[#e11d48] via-[#ff2e63] to-[#ff7a00]',
  },
  {
    id: 'chrome',
    label: 'Liquid Chrome',
    labelBg: 'Течен Хром',
    gradient: 'from-[#94a3b8] via-[#e2e8f0] to-[#38bdf8]',
  },
  {
    id: 'ultraviolet',
    label: 'Synthwave UV',
    labelBg: 'Синтуейв UV',
    gradient: 'from-[#ff2e93] via-[#a855f7] to-[#00f0ff]',
  },
];

const QUICK_BACKDROPS: Array<{
  id: AmbientModePreset;
  label: string;
  labelBg: string;
}> = [
  { id: 'caustics', label: 'Caustics', labelBg: 'Каустика' },
  { id: 'aurora', label: 'Aurora', labelBg: 'Аврора' },
  { id: 'fluid', label: 'Plasma', labelBg: 'Плазма' },
  { id: 'cyber', label: 'Horizon', labelBg: 'Хоризонт' },
  { id: 'starfield', label: 'Stars', labelBg: 'Звезди' },
  { id: 'bokeh', label: 'Bokeh', labelBg: 'Боке' },
  { id: 'waves', label: 'Waves', labelBg: 'Вълни' },
  { id: 'minimal', label: 'Static', labelBg: 'Статичен' },
];

const ThemeQuickControlsComponent: React.FC<ThemeQuickControlsProps> = ({
  showAccentDots = true,
  compact = false,
  className = '',
}) => {
  const themeMode = useUIStore((s) => s.themeMode);
  const setThemeMode = useUIStore((s) => s.setThemeMode);
  const cycleThemeMode = useUIStore((s) => s.cycleThemeMode);
  const accentColor = useUIStore((s) => s.accentColor);
  const setAccentColor = useUIStore((s) => s.setAccentColor);
  const ambientMode = useUIStore((s) => s.ambientMode);
  const setAmbientMode = useUIStore((s) => s.setAmbientMode);
  const activeAtmosphereId = useUIStore((s) => s.activeAtmosphereId);
  const applyAtmosphereTheme = useUIStore((s) => s.applyAtmosphereTheme);
  const randomizeAppearance = useUIStore((s) => s.randomizeAppearance);
  const openSettingsTab = useUIStore((s) => s.openSettingsTab);
  const language = useUIStore((s) => s.language);

  const [studioOpen, setStudioOpen] = useState(false);
  const [menuPos, setMenuPos] = useState<{ top: number; right: number }>({ top: 64, right: 16 });
  const triggerRef = useRef<HTMLButtonElement | null>(null);

  const updateMenuPosition = useCallback(() => {
    const el = triggerRef.current;
    if (!el) return;
    const rect = el.getBoundingClientRect();
    const menuWidth = Math.min(340, window.innerWidth - 24);
    const top = Math.min(window.innerHeight - 360, Math.max(12, Math.round(rect.bottom + 8)));
    const maxRight = Math.max(12, window.innerWidth - menuWidth - 12);
    const right = Math.min(maxRight, Math.max(12, Math.round(window.innerWidth - rect.right)));
    setMenuPos({ top, right });
  }, []);

  useEffect(() => {
    if (!studioOpen) return;
    updateMenuPosition();
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') setStudioOpen(false);
    };
    const onResizeOrScroll = () => updateMenuPosition();
    window.addEventListener('keydown', onKeyDown);
    window.addEventListener('resize', onResizeOrScroll);
    window.addEventListener('scroll', onResizeOrScroll, true);
    return () => {
      window.removeEventListener('keydown', onKeyDown);
      window.removeEventListener('resize', onResizeOrScroll);
      window.removeEventListener('scroll', onResizeOrScroll, true);
    };
  }, [studioOpen, updateMenuPosition]);

  const isLight = themeMode === 'light';
  const isOled = themeMode === 'amoled';
  const isBg = language === 'bg';
  const activeDot = ACCENT_DOTS.find((d) => d.id === accentColor) || ACCENT_DOTS[0];

  const polarityLabel = isLight
    ? isBg
      ? 'Светъл'
      : 'Daylight'
    : isOled
    ? 'OLED'
    : isBg
    ? 'Тъмен'
    : 'Dark';

  return (
    <div className={`flex items-center gap-1.5 relative ${className}`}>
      {/* 1-Tap Cycle Polarity Pill (Dark -> OLED -> Daylight) */}
      <button
        type="button"
        onClick={() => cycleThemeMode()}
        className={`motion-btn h-9 ${
          compact ? 'w-9 px-0 justify-center' : 'px-3 gap-1.5'
        } rounded-full liquid-control-pill flex items-center text-xs font-semibold cursor-pointer shrink-0`}
        title={
          isBg
            ? `Режим: ${polarityLabel} (Кликни за смяна Тъмен → OLED → Светъл · клавиш T)`
            : `Polarity: ${polarityLabel} (Click or press T to cycle Dark → OLED → Daylight)`
        }
        aria-label="Cycle theme polarity"
      >
        <span
          key={themeMode}
          className={`motion-spin-pop flex items-center justify-center ${
            isLight ? 'text-amber-600' : isOled ? 'text-cyan-300' : 'text-violet-200'
          }`}
        >
          {isLight ? (
            <Sun className="w-4 h-4 fill-amber-400/50 stroke-[2.4]" />
          ) : isOled ? (
            <Contrast className="w-4 h-4 stroke-[2.3]" />
          ) : (
            <Moon className="w-4 h-4 fill-violet-300/35 stroke-[2.3]" />
          )}
        </span>
        {!compact && <span className="hidden md:inline font-display tracking-tight">{polarityLabel}</span>}
      </button>

      {/* Quick Liquid Glass Studio Popover */}
      {showAccentDots && (
        <div className="relative">
          <button
            ref={triggerRef}
            type="button"
            onClick={() => {
              if (!studioOpen) updateMenuPosition();
              setStudioOpen((v) => !v);
            }}
            className="motion-btn h-9 w-9 rounded-full liquid-control-pill flex items-center justify-center cursor-pointer shrink-0"
            title={isBg ? 'Бързо Студио за Облик (Shift+T)' : 'Quick Style Studio (Shift+T)'}
            aria-label={isBg ? 'Бързо Студио за Облик' : 'Quick Style Studio'}
            aria-expanded={studioOpen}
          >
            <span
              className={`w-4 h-4 rounded-full bg-gradient-to-br ${activeDot.gradient} ring-2 ring-white/80 shadow-sm`}
            />
          </button>

          {typeof document !== 'undefined' &&
            createPortal(
              <Presence show={studioOpen} exitMs={120}>
                {(isExiting) => (
                  <div key="accent-menu-portal">
                    <div
                      className="fixed inset-0"
                      style={{ zIndex: 998 }}
                      onClick={() => setStudioOpen(false)}
                    />
                    <div
                      style={{
                        top: menuPos.top,
                        right: menuPos.right,
                        width: 'min(340px, calc(100vw - 24px))',
                        zIndex: 999,
                      }}
                      className={`fixed p-3.5 rounded-[26px] dropdown-menu-surface space-y-3 ${
                        isExiting ? 'motion-popover-out' : 'motion-popover-in'
                      }`}
                    >
                      <div className="flex items-center justify-between gap-2 pb-2 border-b border-current/10">
                        <div className="flex items-center gap-1.5 text-[11px] font-display font-extrabold uppercase tracking-wider ink-primary">
                          <Sparkles className="w-3.5 h-3.5 text-cyan-400" />
                          <span>{isBg ? 'Бързо Glass Студио' : 'Quick Style Studio'}</span>
                        </div>
                        <button
                          type="button"
                          onClick={() => randomizeAppearance()}
                          className="px-2.5 py-1 rounded-full liquid-hero-btn text-[10px] font-bold flex items-center gap-1 cursor-pointer"
                          title={isBg ? 'Случаен стил' : 'Surprise Me'}
                        >
                          <Dices className="w-3 h-3" />
                          <span>{isBg ? 'Изненада' : 'Surprise'}</span>
                        </button>
                      </div>

                      {/* 3-Way Polarity */}
                      <div className="grid grid-cols-3 gap-1.5">
                        {(
                          [
                            { id: 'dark' as ThemeMode, label: isBg ? 'Тъмен' : 'Dark' },
                            { id: 'amoled' as ThemeMode, label: 'OLED' },
                            { id: 'light' as ThemeMode, label: isBg ? 'Светъл' : 'Daylight' },
                          ] as const
                        ).map((mode) => (
                          <button
                            key={mode.id}
                            type="button"
                            onClick={() => setThemeMode(mode.id)}
                            className={`h-8 rounded-full text-[11px] font-bold transition cursor-pointer ${
                              themeMode === mode.id
                                ? 'liquid-hero-btn preserve-white'
                                : 'liquid-control-pill ink-secondary hover:ink-primary'
                            }`}
                          >
                            {mode.label}
                          </button>
                        ))}
                      </div>

                      {/* Featured Atmosphere Themes */}
                      <div className="space-y-1.5">
                        <div className="text-[10px] font-mono uppercase tracking-wider ink-muted px-0.5">
                          {isBg ? 'Атмосфери' : 'Atmospheres'}
                        </div>
                        <div className="grid grid-cols-2 gap-1.5">
                          {ATMOSPHERE_THEMES.slice(0, 4).map((atmo) => {
                            const active = activeAtmosphereId === atmo.id;
                            return (
                              <button
                                key={atmo.id}
                                type="button"
                                onClick={() => applyAtmosphereTheme(atmo.id)}
                                className={`p-2 rounded-2xl border flex items-center gap-2 text-left transition cursor-pointer ${
                                  active
                                    ? 'glass-liquid-elevated iridescent-active-rim'
                                    : 'glass-liquid-subtle hover:border-cyan-400/40'
                                }`}
                              >
                                <span
                                  className={`w-4 h-4 rounded-full bg-gradient-to-br ${atmo.previewGradient} ring-1 ring-white/60 shrink-0`}
                                />
                                <span className="text-[11px] font-bold ink-primary truncate">
                                  {isBg ? atmo.nameBg : atmo.name}
                                </span>
                              </button>
                            );
                          })}
                        </div>
                      </div>

                      {/* 10 Bold Accents */}
                      <div className="grid grid-cols-5 gap-2 px-1 py-0.5">
                        {ACCENT_DOTS.map((dot) => {
                          const active = dot.id === accentColor;
                          return (
                            <button
                              key={dot.id}
                              type="button"
                              onClick={() => setAccentColor(dot.id)}
                              title={isBg ? dot.labelBg : dot.label}
                              aria-label={isBg ? dot.labelBg : dot.label}
                              className={`motion-btn-lg w-8 h-8 mx-auto rounded-full bg-gradient-to-br ${dot.gradient} flex items-center justify-center cursor-pointer shadow-md transition ${
                                active
                                  ? 'ring-2 ring-offset-2 ring-offset-transparent ring-white scale-110'
                                  : 'opacity-85 hover:opacity-100'
                              }`}
                            >
                              {active && (
                                <Check
                                  className={`w-3.5 h-3.5 stroke-[3] drop-shadow ${
                                    dot.id === 'chrome' || dot.id === 'acid'
                                      ? 'text-slate-900'
                                      : 'text-white'
                                  }`}
                                />
                              )}
                            </button>
                          );
                        })}
                      </div>

                      {/* Backdrop Engine Quick Switch */}
                      <div className="space-y-1.5">
                        <div className="text-[10px] font-mono uppercase tracking-wider ink-muted px-0.5">
                          {isBg ? 'Жив Фон' : 'Live Backdrop'}
                        </div>
                        <div className="grid grid-cols-4 gap-1">
                          {QUICK_BACKDROPS.map((bg) => (
                            <button
                              key={bg.id}
                              type="button"
                              onClick={() => setAmbientMode(bg.id)}
                              className={`h-7 px-1.5 rounded-full text-[10px] font-semibold truncate transition cursor-pointer ${
                                ambientMode === bg.id
                                  ? 'liquid-hero-btn preserve-white'
                                  : 'liquid-control-pill ink-secondary hover:ink-primary'
                              }`}
                            >
                              {isBg ? bg.labelBg : bg.label}
                            </button>
                          ))}
                        </div>
                      </div>

                      <button
                        type="button"
                        onClick={() => {
                          setStudioOpen(false);
                          openSettingsTab('appearance');
                        }}
                        className="w-full h-9 rounded-full liquid-control-pill text-xs font-bold ink-primary flex items-center justify-center gap-1.5 cursor-pointer"
                      >
                        <SlidersHorizontal className="w-3.5 h-3.5 text-cyan-400" />
                        <span>{isBg ? 'Отвори пълното студио →' : 'Open Full Studio →'}</span>
                      </button>
                    </div>
                  </div>
                )}
              </Presence>,
              document.body
            )}
        </div>
      )}
    </div>
  );
};

export const ThemeQuickControls = React.memo(ThemeQuickControlsComponent);
