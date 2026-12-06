import React, { useEffect, useState } from 'react';

/**
 * Lightweight CSS presence hook: keeps a conditionally rendered node mounted
 * long enough for its exit keyframe animation to complete, then unmounts cleanly.
 */
export function usePresence(isOpen: boolean, exitMs = 140): { mounted: boolean; isExiting: boolean } {
  const [mounted, setMounted] = useState(isOpen);

  useEffect(() => {
    if (isOpen) {
      setMounted(true);
      return;
    }
    if (!mounted) return;
    const reduced =
      typeof window !== 'undefined' &&
      typeof window.matchMedia === 'function' &&
      window.matchMedia('(prefers-reduced-motion: reduce)').matches;
    const delay = reduced ? 0 : exitMs;
    const id = window.setTimeout(() => setMounted(false), delay);
    return () => window.clearTimeout(id);
  }, [isOpen, mounted, exitMs]);

  return { mounted, isExiting: mounted && !isOpen };
}

interface PresenceProps {
  show: boolean;
  exitMs?: number;
  children: (isExiting: boolean) => React.ReactNode;
}

export const Presence: React.FC<PresenceProps> = ({ show, exitMs = 140, children }) => {
  const { mounted, isExiting } = usePresence(show, exitMs);
  if (!mounted) return null;
  return <>{children(isExiting)}</>;
};
