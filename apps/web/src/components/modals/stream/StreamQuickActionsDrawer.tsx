import React, { useState } from 'react';
import {
  Activity,
  AppWindow,
  ArrowDown,
  ArrowUp,
  ClipboardCopy,
  ClipboardPaste,
  Cpu,
  FolderOpen,
  Globe,
  Layers,
  Lock,
  Play,
  Volume2,
  VolumeX,
  X,
  XCircle,
} from 'lucide-react';

export interface StreamQuickActionsDrawerProps {
  isOpen: boolean;
  isBg: boolean;
  os: string;
  isWsReady: boolean;
  onDispatchAction: (payload: Record<string, any>, label?: string) => void;
  onPushClipboard: (text: string) => void;
  onPullClipboard: () => void;
  onClose: () => void;
}

export const StreamQuickActionsDrawer: React.FC<StreamQuickActionsDrawerProps> = ({
  isOpen,
  isBg,
  os,
  isWsReady,
  onDispatchAction,
  onPushClipboard,
  onPullClipboard,
  onClose,
}) => {
  const [manualClipText, setManualClipText] = useState('');
  const [showFallbackClip, setShowFallbackClip] = useState(false);

  if (!isOpen) return null;

  const actions = [
    {
      id: 'taskmgr',
      label: isBg ? 'Диспечер на задачи' : 'Task Manager',
      shortcut: os === 'linux' ? 'SysMon' : 'taskmgr',
      icon: Activity,
      cls: 'text-emerald-300 border-emerald-500/35 bg-emerald-500/12 hover:bg-emerald-500/22',
      run: () =>
        onDispatchAction(
          {
            type: 'terminal_command',
            command:
              os === 'linux'
                ? 'gnome-system-monitor || xfce4-taskmanager || ksysguard'
                : 'start taskmgr',
          },
          isBg ? 'Стартиран Диспечер на задачите' : 'Launched Task Manager'
        ),
    },
    {
      id: 'desktop',
      label: isBg ? 'Работен плот' : 'Show Desktop',
      shortcut: 'Win+D',
      icon: Layers,
      cls: 'text-sky-300 border-sky-500/35 bg-sky-500/12 hover:bg-sky-500/22',
      run: () =>
        onDispatchAction(
          { type: 'key_combo', keys: 'win,d' },
          isBg ? 'Работен плот (Win+D)' : 'Show Desktop (Win+D)'
        ),
    },
    {
      id: 'switch_app',
      label: isBg ? 'Смени прозорец' : 'Switch Window',
      shortcut: 'Alt+Tab',
      icon: AppWindow,
      cls: 'text-indigo-300 border-indigo-500/35 bg-indigo-500/12 hover:bg-indigo-500/22',
      run: () =>
        onDispatchAction(
          { type: 'key_combo', keys: 'alt,tab' },
          isBg ? 'Сменен прозорец (Alt+Tab)' : 'Switched Window (Alt+Tab)'
        ),
    },
    {
      id: 'explorer',
      label: isBg ? 'Файлов мениджър' : 'File Explorer',
      shortcut: 'Win+E',
      icon: FolderOpen,
      cls: 'text-amber-300 border-amber-500/35 bg-amber-500/12 hover:bg-amber-500/22',
      run: () =>
        onDispatchAction(
          { type: 'key_combo', keys: 'win,e' },
          isBg ? 'Отворен Файлов мениджър' : 'Opened File Explorer'
        ),
    },
    {
      id: 'browser',
      label: isBg ? 'Уеб браузър' : 'Web Browser',
      shortcut: 'HTTPS',
      icon: Globe,
      cls: 'text-cyan-300 border-cyan-500/35 bg-cyan-500/12 hover:bg-cyan-500/22',
      run: () =>
        onDispatchAction(
          {
            type: 'terminal_command',
            command: os === 'linux' ? 'xdg-open https://google.com' : 'start https://google.com',
          },
          isBg ? 'Стартиран уеб браузър' : 'Launched Web Browser'
        ),
    },
    {
      id: 'close_win',
      label: isBg ? 'Затвори прозорец' : 'Close Window',
      shortcut: 'Alt+F4',
      icon: XCircle,
      cls: 'text-rose-300 border-rose-500/35 bg-rose-500/12 hover:bg-rose-500/22',
      run: () =>
        onDispatchAction(
          { type: 'key_combo', keys: 'alt,f4' },
          isBg ? 'Затворен прозорец (Alt+F4)' : 'Closed Window (Alt+F4)'
        ),
    },
    {
      id: 'scroll_up',
      label: isBg ? 'Скрол нагоре' : 'Scroll Up',
      shortcut: '+300',
      icon: ArrowUp,
      cls: 'text-slate-200 border-white/15 bg-white/8 hover:bg-white/15',
      run: () => onDispatchAction({ type: 'mouse_scroll', dy: 300 }, isBg ? 'Скрол нагоре' : 'Scroll Up'),
    },
    {
      id: 'scroll_down',
      label: isBg ? 'Скрол надолу' : 'Scroll Down',
      shortcut: '-300',
      icon: ArrowDown,
      cls: 'text-slate-200 border-white/15 bg-white/8 hover:bg-white/15',
      run: () => onDispatchAction({ type: 'mouse_scroll', dy: -300 }, isBg ? 'Скрол надолу' : 'Scroll Down'),
    },
    {
      id: 'play_pause',
      label: isBg ? 'Медия' : 'Play / Pause',
      shortcut: 'Media',
      icon: Play,
      cls: 'text-violet-300 border-violet-500/35 bg-violet-500/12 hover:bg-violet-500/22',
      run: () =>
        onDispatchAction({ type: 'media_control', command: 'play_pause' }, isBg ? 'Медия: Пусни/Пауза' : 'Media: Play/Pause'),
    },
    {
      id: 'mute',
      label: isBg ? 'Заглуши' : 'Mute Audio',
      shortcut: 'Mute',
      icon: VolumeX,
      cls: 'text-slate-200 border-white/15 bg-white/8 hover:bg-white/15',
      run: () => onDispatchAction({ type: 'media_control', command: 'mute' }, isBg ? 'Звук заглушен' : 'Mute Toggled'),
    },
    {
      id: 'vol_up',
      label: isBg ? 'Звук +' : 'Volume +',
      shortcut: 'Vol+',
      icon: Volume2,
      cls: 'text-slate-200 border-white/15 bg-white/8 hover:bg-white/15',
      run: () => onDispatchAction({ type: 'media_control', command: 'volume_up' }, isBg ? 'Звук +' : 'Volume +'),
    },
    {
      id: 'lock_pc',
      label: isBg ? 'Заключи PC' : 'Lock PC',
      shortcut: 'Win+L',
      icon: Lock,
      cls: 'text-amber-300 border-amber-500/35 bg-amber-500/12 hover:bg-amber-500/22',
      run: () => onDispatchAction({ type: 'lock_pc' }, isBg ? 'Компютърът е заключен' : 'Workstation Locked'),
    },
  ];

  const handleAutoPushClipboard = async () => {
    try {
      if (navigator.clipboard && typeof navigator.clipboard.readText === 'function') {
        const text = await navigator.clipboard.readText();
        if (text) {
          onPushClipboard(text);
          return;
        }
      }
    } catch {
      // Non-HTTPS or blocked clipboard read permission -> open fallback textarea
    }
    setShowFallbackClip(true);
  };

  return (
    <div
      data-quick-actions-drawer="true"
      onPointerDown={(e) => e.stopPropagation()}
      className="motion-fade-in absolute top-12 left-2 sm:left-3 z-40 w-[min(320px,calc(100vw-1rem))] max-h-[calc(100%-4rem)] overflow-y-auto rounded-2xl bg-[#070c18]/95 border border-cyan-500/30 shadow-[0_14px_45px_rgba(0,0,0,0.72)] p-3 space-y-3 text-[#f8fafc]"
    >
      <div className="flex items-center justify-between border-b border-white/10 pb-1.5">
        <span className="text-[11px] font-display font-bold flex items-center gap-1.5 text-cyan-300">
          <Cpu className="w-3.5 h-3.5" />
          {isBg ? 'Бързи действия & Клипборд' : 'Quick Actions & Clipboard'}
        </span>
        <button
          type="button"
          onClick={onClose}
          className="text-slate-400 hover:text-white cursor-pointer"
          aria-label={isBg ? 'Затвори' : 'Close drawer'}
        >
          <X className="w-3.5 h-3.5" />
        </button>
      </div>

      {/* Split Clipboard Sync: Push to PC / Pull from PC */}
      {isWsReady && (
        <div className="space-y-1.5">
          <div className="text-[9.5px] font-mono uppercase tracking-wider text-slate-400">
            {isBg ? 'Клипборд синхронизация' : 'Clipboard Sync'}
          </div>
          <div className="grid grid-cols-2 gap-1.5">
            <button
              type="button"
              onClick={handleAutoPushClipboard}
              className="h-8 rounded-xl bg-cyan-500/18 hover:bg-cyan-500/28 border border-cyan-400/40 text-cyan-100 text-[10.5px] font-mono font-bold flex items-center justify-center gap-1.5 cursor-pointer transition"
            >
              <ClipboardPaste className="w-3.5 h-3.5" />
              {isBg ? 'Прати към PC' : 'Push to PC'}
            </button>
            <button
              type="button"
              onClick={onPullClipboard}
              className="h-8 rounded-xl bg-violet-500/18 hover:bg-violet-500/28 border border-violet-400/40 text-violet-100 text-[10.5px] font-mono font-bold flex items-center justify-center gap-1.5 cursor-pointer transition"
            >
              <ClipboardCopy className="w-3.5 h-3.5" />
              {isBg ? 'Изтегли от PC' : 'Pull from PC'}
            </button>
          </div>
          <button
            type="button"
            onClick={() => setShowFallbackClip((v) => !v)}
            className="text-[10px] font-mono text-slate-400 hover:text-cyan-300 cursor-pointer"
          >
            {showFallbackClip
              ? isBg
                ? 'Скрий ръчен клипборд'
                : 'Hide manual clipboard box'
              : isBg
              ? 'Ръчно поставяне (non-HTTPS fallback)'
              : 'Manual paste box (non-HTTPS fallback)'}
          </button>
          {showFallbackClip && (
            <div className="space-y-1.5">
              <textarea
                rows={2}
                value={manualClipText}
                onChange={(e) => setManualClipText(e.target.value)}
                placeholder={isBg ? 'Поставете текст за изпращане към PC...' : 'Paste text to push to PC...'}
                className="w-full rounded-xl bg-black/50 border border-white/15 focus:border-cyan-400 px-2.5 py-1.5 text-[11px] font-mono text-white outline-none resize-none"
              />
              <button
                type="button"
                disabled={!manualClipText}
                onClick={() => {
                  onPushClipboard(manualClipText);
                  setManualClipText('');
                }}
                className="w-full py-1 rounded-lg bg-cyan-500 hover:bg-cyan-400 disabled:opacity-40 text-[#020617] text-[10.5px] font-mono font-bold cursor-pointer"
              >
                {isBg ? 'Изпрати текста' : 'Send Text to PC'}
              </button>
            </div>
          )}
        </div>
      )}

      {/* Key Macro Strip */}
      <div className="space-y-1.5">
        <div className="text-[9.5px] font-mono uppercase tracking-wider text-slate-400">
          {isBg ? 'Клавишни комбинации' : 'Key Macros'}
        </div>
        <div className="flex flex-wrap gap-1">
          {(
            [
              { keys: 'enter', label: 'Enter' },
              { keys: 'esc', label: 'Esc' },
              { keys: 'backspace', label: 'Bksp' },
              { keys: 'tab', label: 'Tab' },
              { keys: 'ctrl,c', label: 'Ctrl+C' },
              { keys: 'ctrl,v', label: 'Ctrl+V' },
              { keys: 'ctrl,shift,esc', label: 'TaskMgr' },
            ] as const
          ).map((macro) => (
            <button
              key={macro.keys}
              type="button"
              onClick={() =>
                onDispatchAction(
                  { type: 'key_combo', keys: macro.keys },
                  isBg ? `Клавиш ${macro.label}` : `Sent ${macro.label}`
                )
              }
              className="px-2 py-1 rounded-lg bg-white/8 hover:bg-white/16 border border-white/12 text-[10px] font-mono font-semibold text-white cursor-pointer"
            >
              {macro.label}
            </button>
          ))}
        </div>
      </div>

      {/* Action Buttons Grid */}
      <div className="grid grid-cols-2 gap-1.5">
        {actions.map((item) => {
          const IconComponent = item.icon;
          return (
            <button
              key={item.id}
              type="button"
              onClick={item.run}
              className={`px-2.5 py-2 rounded-xl border text-[10.5px] font-display font-semibold flex items-center gap-1.5 transition active:scale-95 cursor-pointer text-left ${item.cls}`}
            >
              <IconComponent className="w-3.5 h-3.5 shrink-0" />
              <span className="truncate flex-1">{item.label}</span>
            </button>
          );
        })}
      </div>
    </div>
  );
};
