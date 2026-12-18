import React from 'react';
import { CornerDownLeft, Keyboard, Loader2, Send, Sparkles, X } from 'lucide-react';

export interface StreamAiKeyboardDockProps {
  isOpen: boolean;
  isBg: boolean;
  inputMode: 'ai' | 'keyboard';
  aiPrompt: string;
  isAiBusy: boolean;
  aiStatusReply: string | null;
  pendingAiActions: Array<Record<string, any>>;
  keyboardText: string;
  pressEnterOnType: boolean;
  aiInputRef: React.RefObject<HTMLInputElement | null>;
  keyboardInputRef: React.RefObject<HTMLInputElement | null>;
  onChangeInputMode: (mode: 'ai' | 'keyboard') => void;
  onChangeAiPrompt: (val: string) => void;
  onSubmitAi: (customPrompt?: string) => void;
  onApproveAiActions: () => void;
  onDismissAiBanner: () => void;
  onOpenAiTab: () => void;
  onChangeKeyboardText: (val: string) => void;
  onTogglePressEnter: () => void;
  onSubmitKeyboardText: (e?: React.FormEvent) => void;
  onClose: () => void;
}

export const StreamAiKeyboardDock: React.FC<StreamAiKeyboardDockProps> = ({
  isOpen,
  isBg,
  inputMode,
  aiPrompt,
  isAiBusy,
  aiStatusReply,
  pendingAiActions,
  keyboardText,
  pressEnterOnType,
  aiInputRef,
  keyboardInputRef,
  onChangeInputMode,
  onChangeAiPrompt,
  onSubmitAi,
  onApproveAiActions,
  onDismissAiBanner,
  onOpenAiTab,
  onChangeKeyboardText,
  onTogglePressEnter,
  onSubmitKeyboardText,
  onClose,
}) => {
  if (!isOpen) return null;

  const suggestions = isBg
    ? ['Отвори Task Manager', 'Покажи работния плот', 'Отвори файлов мениджър', 'Напиши Hello World']
    : ['Open Task Manager', 'Show desktop', 'Open File Explorer', 'Type Hello World'];

  return (
    <div
      data-ai-dock="true"
      onPointerDown={(e) => e.stopPropagation()}
      className="glass-liquid-subtle border-t border-[var(--surface-border-subtle)] px-3 sm:px-4 py-2 shrink-0 space-y-1.5 z-30"
    >
      {(aiStatusReply || pendingAiActions.length > 0) && (
        <div className="motion-fade-in flex flex-wrap items-center justify-between gap-2 px-3 py-1 rounded-xl bg-[var(--theme-accent)]/12 border border-[var(--theme-accent)]/30 text-[11px] ink-primary">
          <div className="flex items-center gap-2 min-w-0 flex-1">
            <Sparkles className="w-3.5 h-3.5 text-[var(--theme-accent)] shrink-0" />
            <span className="truncate">{aiStatusReply}</span>
          </div>
          <div className="flex items-center gap-1.5 shrink-0">
            {pendingAiActions.length > 0 && (
              <button
                type="button"
                onClick={onApproveAiActions}
                className="px-2.5 py-0.5 rounded-full bg-emerald-500/20 hover:bg-emerald-500/30 border border-emerald-500/40 text-emerald-700 dark:text-emerald-300 text-[10.5px] font-display font-bold cursor-pointer"
              >
                {isBg ? `Потвърди (${pendingAiActions.length})` : `Approve (${pendingAiActions.length})`}
              </button>
            )}
            <button
              type="button"
              onClick={onDismissAiBanner}
              className="ink-secondary hover:ink-primary p-0.5 cursor-pointer"
              aria-label={isBg ? 'Затвори' : 'Dismiss'}
            >
              <X className="w-3.5 h-3.5" />
            </button>
          </div>
        </div>
      )}

      <div className="flex items-center gap-2">
        <div className="flex items-center liquid-terminal-entry p-0.5 rounded-full border border-[var(--surface-border-subtle)] shrink-0">
          <button
            type="button"
            onClick={() => onChangeInputMode('ai')}
            className={`px-2.5 py-1 rounded-full text-[11px] font-display font-bold flex items-center gap-1 cursor-pointer transition ${
              inputMode === 'ai' ? 'liquid-hero-btn preserve-white' : 'ink-secondary hover:ink-primary'
            }`}
          >
            <Sparkles className="w-3 h-3" />
            <span className="hidden sm:inline">AI</span>
          </button>
          <button
            type="button"
            onClick={() => onChangeInputMode('keyboard')}
            className={`px-2.5 py-1 rounded-full text-[11px] font-display font-bold flex items-center gap-1 cursor-pointer transition ${
              inputMode === 'keyboard' ? 'liquid-hero-btn preserve-white' : 'ink-secondary hover:ink-primary'
            }`}
          >
            <Keyboard className="w-3 h-3" />
            <span className="hidden sm:inline">{isBg ? 'Текст' : 'Text'}</span>
          </button>
        </div>

        {inputMode === 'ai' ? (
          <form
            onSubmit={(e) => {
              e.preventDefault();
              onSubmitAi();
            }}
            className="flex-1 flex items-center gap-1.5 min-w-0"
          >
            <input
              ref={aiInputRef}
              type="text"
              value={aiPrompt}
              onChange={(e) => onChangeAiPrompt(e.target.value)}
              placeholder={
                isBg
                  ? 'AI команда към PC (напр. "Отвори Task Manager")...'
                  : 'AI command for PC (e.g. "Open Task Manager")...'
              }
              className="flex-1 min-w-0 liquid-terminal-entry border border-[var(--surface-border-subtle)] rounded-full px-3.5 py-1.5 text-xs ink-primary placeholder:opacity-55 focus:outline-none focus:border-[var(--theme-accent)]"
            />
            <button
              type="submit"
              disabled={isAiBusy || !aiPrompt.trim()}
              className="px-3 py-1.5 rounded-full liquid-hero-btn preserve-white text-xs font-display font-bold flex items-center gap-1 disabled:opacity-45 shrink-0 cursor-pointer"
            >
              {isAiBusy ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Send className="w-3.5 h-3.5" />}
              <span className="hidden sm:inline">{isBg ? 'Изпълни' : 'Run'}</span>
            </button>
            <button
              type="button"
              onClick={onOpenAiTab}
              className="hidden md:flex px-2.5 py-1.5 rounded-full liquid-control-pill border border-violet-400/40 text-violet-400 text-[11px] font-display font-bold items-center gap-1 shrink-0 cursor-pointer"
              title={isBg ? 'Отвори екрана в AI Companion (Vision)' : 'Send frame to AI Companion'}
            >
              <Sparkles className="w-3 h-3" />
              <span>Vision</span>
            </button>
          </form>
        ) : (
          <form onSubmit={onSubmitKeyboardText} className="flex-1 flex items-center gap-1.5 min-w-0">
            <input
              ref={keyboardInputRef}
              type="text"
              value={keyboardText}
              onChange={(e) => onChangeKeyboardText(e.target.value)}
              placeholder={isBg ? 'Текст директно към активния прозорец...' : 'Type text directly to remote host...'}
              className="flex-1 min-w-0 liquid-terminal-entry border border-[var(--surface-border-subtle)] rounded-full px-3.5 py-1.5 text-xs ink-primary placeholder:opacity-55 focus:outline-none focus:border-[var(--theme-accent)]"
            />
            <button
              type="button"
              onClick={onTogglePressEnter}
              className={`px-2 py-1.5 rounded-full border text-[10.5px] font-mono font-bold shrink-0 cursor-pointer ${
                pressEnterOnType
                  ? 'bg-[var(--theme-accent)]/18 text-[var(--theme-accent)] border-[var(--theme-accent)]/40'
                  : 'liquid-control-pill ink-muted'
              }`}
              title={pressEnterOnType ? 'Press Enter after typing (On)' : 'Press Enter after typing (Off)'}
            >
              +↵
            </button>
            <button
              type="submit"
              disabled={!keyboardText.trim()}
              className="px-3 py-1.5 rounded-full liquid-hero-btn preserve-white text-xs font-display font-bold flex items-center gap-1 disabled:opacity-45 shrink-0 cursor-pointer"
            >
              <CornerDownLeft className="w-3.5 h-3.5" />
              <span className="hidden sm:inline">{isBg ? 'Напиши' : 'Type'}</span>
            </button>
          </form>
        )}

        <button
          type="button"
          onClick={onClose}
          className="w-7 h-7 rounded-full liquid-control-pill ink-muted hover:ink-primary flex items-center justify-center shrink-0 cursor-pointer"
          aria-label={isBg ? 'Скрий лентата' : 'Collapse dock'}
        >
          <X className="w-3.5 h-3.5" />
        </button>
      </div>

      {inputMode === 'ai' && (
        <div className="flex items-center gap-1.5 overflow-x-auto no-scrollbar">
          {suggestions.map((s) => (
            <button
              key={s}
              type="button"
              disabled={isAiBusy}
              onClick={() => onSubmitAi(s)}
              className="shrink-0 px-2.5 py-0.5 rounded-full liquid-control-pill text-[10.5px] ink-secondary hover:ink-primary cursor-pointer"
            >
              {s}
            </button>
          ))}
        </div>
      )}
    </div>
  );
};
