import React, { useEffect, useRef } from 'react';
import { X } from 'lucide-react';
import { Presence } from './Presence';

interface BottomSheetProps {
  isOpen: boolean;
  onClose: () => void;
  title: string;
  subtitle?: string;
  children: React.ReactNode;
}

export const BottomSheet: React.FC<BottomSheetProps> = ({
  isOpen,
  onClose,
  title,
  subtitle,
  children,
}) => {
  const sheetRef = useRef<HTMLDivElement>(null);
  const dragRef = useRef<{ startY: number; startAt: number; dy: number } | null>(null);

  useEffect(() => {
    if (!isOpen) return;
    const handleKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.preventDefault();
        onClose();
      }
    };
    window.addEventListener('keydown', handleKeyDown);
    return () => window.removeEventListener('keydown', handleKeyDown);
  }, [isOpen, onClose]);

  const startDrag = (e: React.PointerEvent) => {
    if ((e.target as HTMLElement).closest('button')) return;
    dragRef.current = { startY: e.clientY, startAt: performance.now(), dy: 0 };
    if (sheetRef.current) sheetRef.current.style.transition = 'none';
    (e.currentTarget as HTMLElement).setPointerCapture?.(e.pointerId);
  };

  const moveDrag = (e: React.PointerEvent) => {
    const d = dragRef.current;
    if (!d || !sheetRef.current) return;
    const raw = Math.max(0, e.clientY - d.startY);
    d.dy = raw;
    sheetRef.current.style.transform = `translate3d(0, ${raw}px, 0)`;
  };

  const endDrag = () => {
    const d = dragRef.current;
    dragRef.current = null;
    if (!d || !sheetRef.current) return;
    const dt = Math.max(1, performance.now() - d.startAt);
    const velocityPxPerSec = (d.dy / dt) * 1000;
    sheetRef.current.style.transition = 'transform 0.22s var(--ease-fluid)';
    if (d.dy > 100 || velocityPxPerSec > 500) {
      onClose();
    } else {
      sheetRef.current.style.transform = '';
    }
  };

  return (
    <Presence show={isOpen} exitMs={150}>
      {(isExiting) => (
        <div className="fixed inset-0 z-50 flex items-end sm:items-center justify-center select-none p-0 sm:p-4">
          {/* Adaptive Backdrop Scrim */}
          <div
            onClick={onClose}
            style={{ backgroundColor: 'var(--backdrop-scrim)' }}
            className={`fixed inset-0 backdrop-blur-md transform-gpu modal-backdrop-scrim ${
              isExiting ? 'motion-fade-out' : 'motion-fade-in'
            }`}
          />

          {/* Liquid Glass Sheet / Dialog Surface */}
          <div
            ref={sheetRef}
            className={`
              glass-liquid-modal
              relative z-10 w-full max-w-2xl
              rounded-t-[2.25rem] sm:rounded-[2.25rem]
              flex flex-col overflow-hidden
              max-h-[90dvh] sm:max-h-[86dvh]
              transform-gpu
              ${isExiting ? 'motion-sheet-out' : 'motion-sheet-in'}
            `}
          >
            {/* Top Specular Rim Reflection */}
            <div className="absolute inset-x-10 top-0 h-[1.5px] bg-gradient-to-r from-transparent via-white/85 to-transparent pointer-events-none" />

            {/* Tactile Drag Handle (Mobile) */}
            <div
              onPointerDown={startDrag}
              onPointerMove={moveDrag}
              onPointerUp={endDrag}
              onPointerCancel={endDrag}
              style={{ touchAction: 'none' }}
              className="pt-3 pb-1 cursor-grab active:cursor-grabbing w-full flex justify-center sm:hidden"
            >
              <div className="w-12 h-1.5 bg-current opacity-20 rounded-full hover:opacity-35 transition-opacity" />
            </div>

            {/* Header */}
            <div
              onPointerDown={startDrag}
              onPointerMove={moveDrag}
              onPointerUp={endDrag}
              onPointerCancel={endDrag}
              style={{ touchAction: 'none' }}
              className="px-5 sm:px-6 pt-3.5 sm:pt-5 pb-2.5 flex items-center justify-between gap-3 shrink-0 cursor-grab active:cursor-grabbing sm:cursor-default"
            >
              <div className="min-w-0 flex-1">
                <h3 className="text-base sm:text-lg font-display font-bold ink-primary tracking-tight truncate">
                  {title}
                </h3>
                {subtitle && (
                  <p className="text-xs ink-muted truncate mt-0.5">{subtitle}</p>
                )}
              </div>

              <button
                type="button"
                onClick={onClose}
                className="motion-btn-lg w-9 h-9 rounded-full liquid-control-pill flex items-center justify-center shrink-0"
                aria-label="Close modal"
              >
                <X className="w-4 h-4" />
              </button>
            </div>

            {/* Scrollable Body */}
            <div className="flex-1 min-h-0 overflow-y-auto px-5 sm:px-6 pb-6 pt-1 bouncy-scroll">
              {children}
            </div>
          </div>
        </div>
      )}
    </Presence>
  );
};
