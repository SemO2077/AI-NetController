import React, { useEffect, useRef } from 'react';
import { useUIStore } from '../../store/uiStore';

interface StarParticle {
  x: number;
  y: number;
  z: number;
  r: number;
  phase: number;
  huePick: 0 | 1 | 2;
}

const StarfieldCanvas: React.FC<{ paused: boolean }> = ({ paused }) => {
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const themeMode = useUIStore((s) => s.themeMode);
  const accentColor = useUIStore((s) => s.accentColor);
  const customPrimaryHex = useUIStore((s) => s.customPrimaryHex);
  const customSecondaryHex = useUIStore((s) => s.customSecondaryHex);
  const backdropSpeed = useUIStore((s) => s.backdropSpeed);
  const backdropIntensity = useUIStore((s) => s.backdropIntensity);

  useEffect(() => {
    const canvas = canvasRef.current;
    if (!canvas) return;
    const ctx = canvas.getContext('2d');
    if (!ctx) return;

    const styles = getComputedStyle(document.documentElement);
    const c1 = styles.getPropertyValue('--theme-accent').trim() || '#c084fc';
    const c2 = styles.getPropertyValue('--theme-secondary').trim() || '#38bdf8';
    const c3 = themeMode === 'light' ? '#4338ca' : '#ffffff';

    const count = 95;
    const stars: StarParticle[] = Array.from({ length: count }, (_, i) => ({
      x: Math.random(),
      y: Math.random(),
      z: 0.25 + ((i % 5) / 5) * 0.95,
      r: 0.75 + (i % 3) * 0.65,
      phase: Math.random() * Math.PI * 2,
      huePick: (i % 3) as 0 | 1 | 2,
    }));

    let width = 1;
    let height = 1;
    const resize = () => {
      const dpr = Math.min(window.devicePixelRatio || 1, 1.5);
      width = Math.max(1, window.innerWidth);
      height = Math.max(1, window.innerHeight);
      canvas.width = Math.round(width * dpr);
      canvas.height = Math.round(height * dpr);
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    };
    resize();
    window.addEventListener('resize', resize);

    const speedFactor =
      backdropSpeed === 'calm' ? 0.45 : backdropSpeed === 'energetic' ? 1.85 : 1.0;
    const alphaMult =
      backdropIntensity === 'subtle' ? 0.55 : backdropIntensity === 'bold' ? 1.25 : 0.92;

    let rafId: number | null = null;
    let lastDraw = 0;

    const renderFrame = (now: number) => {
      if (paused || document.hidden) {
        rafId = null;
        return;
      }
      if (now - lastDraw >= 32) {
        const dt = lastDraw === 0 ? 0.032 : Math.min(0.1, (now - lastDraw) / 1000);
        lastDraw = now;
        ctx.clearRect(0, 0, width, height);

        const tSec = now * 0.001;
        for (let i = 0; i < stars.length; i++) {
          const st = stars[i];
          st.y -= dt * 0.024 * st.z * speedFactor;
          st.x += dt * 0.008 * st.z * speedFactor;
          if (st.y < -0.02) st.y = 1.02;
          if (st.x > 1.02) st.x = -0.02;

          const twinkle = 0.42 + 0.58 * Math.sin(tSec * (1.2 + st.z) + st.phase);
          const alpha = Math.min(0.95, twinkle * st.z * alphaMult);
          ctx.globalAlpha = themeMode === 'light' ? alpha * 0.55 : alpha;
          ctx.fillStyle = st.huePick === 0 ? c1 : st.huePick === 1 ? c2 : c3;
          ctx.beginPath();
          ctx.arc(st.x * width, st.y * height, st.r * (0.7 + st.z * 0.5), 0, Math.PI * 2);
          ctx.fill();
        }
        ctx.globalAlpha = 1;
      }
      rafId = requestAnimationFrame(renderFrame);
    };

    if (paused) {
      renderFrame(performance.now());
    } else {
      rafId = requestAnimationFrame(renderFrame);
    }

    return () => {
      window.removeEventListener('resize', resize);
      if (rafId !== null) cancelAnimationFrame(rafId);
    };
  }, [
    paused,
    themeMode,
    accentColor,
    customPrimaryHex,
    customSecondaryHex,
    backdropSpeed,
    backdropIntensity,
  ]);

  return <canvas ref={canvasRef} className="absolute inset-0 w-full h-full pointer-events-none" />;
};

const AmbientBackdropComponent: React.FC = () => {
  const ambientMode = useUIStore((s) => s.ambientMode);
  const activeModal = useUIStore((s) => s.activeModal);
  const reducedMotionOverride = useUIStore((s) => s.reducedMotionOverride);
  const [hidden, setHidden] = React.useState(
    () => typeof document !== 'undefined' && document.hidden
  );

  useEffect(() => {
    const onVis = () => setHidden(document.hidden);
    document.addEventListener('visibilitychange', onVis);
    return () => document.removeEventListener('visibilitychange', onVis);
  }, []);

  useEffect(() => {
    if (typeof document === 'undefined') return;
    if (activeModal === 'screen') {
      document.documentElement.setAttribute('data-stream-active', 'true');
      return () => {
        document.documentElement.removeAttribute('data-stream-active');
      };
    }
    document.documentElement.removeAttribute('data-stream-active');
  }, [activeModal]);

  if (ambientMode === 'minimal') return null;

  const isReduced =
    reducedMotionOverride ||
    (typeof window !== 'undefined' &&
      window.matchMedia?.('(prefers-reduced-motion: reduce)').matches);
  const paused = hidden || activeModal === 'screen' || isReduced;

  return (
    <div
      className="fixed inset-0 pointer-events-none z-0 overflow-hidden select-none"
      style={{ contain: 'strict', opacity: 'var(--ambient-opacity-mult, 1)' }}
      aria-hidden="true"
    >
      {ambientMode === 'caustics' && (
        <>
          <div
            className="ambient-anim-layer caustic-shimmer absolute top-1/2 left-1/2 w-[145vmax] h-[145vmax] rounded-full opacity-55"
            style={{
              background:
                'conic-gradient(from 40deg at 50% 50%, var(--aurora-orb-1) 0deg, transparent 70deg, var(--aurora-orb-2) 150deg, transparent 225deg, var(--aurora-orb-3) 300deg, transparent 360deg)',
            }}
          />
          <div
            className="ambient-anim-layer caustic-pool-1 absolute -top-[18%] -left-[12%] w-[86vw] h-[78vh] rounded-full"
            style={{
              background:
                'radial-gradient(ellipse closest-side at 46% 48%, var(--aurora-orb-1) 0%, var(--aurora-orb-3) 44%, transparent 100%)',
            }}
          />
          <div
            className="ambient-anim-layer caustic-pool-2 absolute -bottom-[20%] -right-[14%] w-[90vw] h-[82vh] rounded-full"
            style={{
              background:
                'radial-gradient(ellipse closest-side at 52% 52%, var(--aurora-orb-2) 0%, var(--aurora-orb-4) 46%, transparent 100%)',
            }}
          />
        </>
      )}

      {ambientMode === 'fluid' && (
        <>
          <div
            className="fluid-vortex-layer absolute top-1/2 left-1/2 w-[150vmax] h-[150vmax] rounded-full opacity-55"
            style={{
              background:
                'conic-gradient(from 0deg at 50% 50%, var(--aurora-orb-1) 0deg, transparent 85deg, var(--aurora-orb-2) 170deg, transparent 255deg, var(--aurora-orb-3) 340deg, var(--aurora-orb-1) 360deg)',
            }}
          />
          <div
            className="fluid-blob-1 absolute -top-[22%] -left-[18%] w-[92vw] h-[86vh] rounded-full"
            style={{
              background:
                'radial-gradient(ellipse closest-side at 50% 50%, var(--aurora-orb-1) 0%, var(--aurora-orb-2) 48%, transparent 100%)',
            }}
          />
          <div
            className="fluid-blob-2 absolute top-[8%] -right-[20%] w-[90vw] h-[88vh] rounded-full"
            style={{
              background:
                'radial-gradient(ellipse closest-side at 50% 50%, var(--aurora-orb-2) 0%, var(--aurora-orb-3) 48%, transparent 100%)',
            }}
          />
          <div
            className="fluid-blob-3 absolute -bottom-[24%] left-[4%] w-[96vw] h-[84vh] rounded-full"
            style={{
              background:
                'radial-gradient(ellipse closest-side at 50% 50%, var(--aurora-orb-3) 0%, var(--aurora-orb-4) 46%, transparent 100%)',
            }}
          />
        </>
      )}

      {ambientMode === 'aurora' && (
        <>
          <div
            className="aurora-ribbon-1 absolute -top-[24%] -left-[20%] w-[144%] h-[78%] rounded-full"
            style={{
              background:
                'radial-gradient(ellipse closest-side at 50% 50%, var(--aurora-orb-1) 0%, var(--aurora-orb-2) 50%, transparent 100%)',
            }}
          />
          <div
            className="aurora-ribbon-2 absolute -bottom-[26%] -right-[20%] w-[144%] h-[80%] rounded-full"
            style={{
              background:
                'radial-gradient(ellipse closest-side at 50% 50%, var(--aurora-orb-3) 0%, var(--aurora-orb-1) 48%, transparent 100%)',
            }}
          />
          <div
            className="aurora-ribbon-3 absolute top-[14%] left-[10%] w-[84vw] h-[76vh] rounded-full"
            style={{
              background:
                'radial-gradient(ellipse closest-side at 50% 50%, var(--aurora-orb-4) 0%, var(--aurora-orb-2) 45%, transparent 100%)',
            }}
          />
        </>
      )}

      {ambientMode === 'cyber' && (
        <>
          <div className="cyber-grid-pattern absolute inset-0 opacity-75" />
          <div className="ambient-anim-layer horizon-grid-plane absolute inset-x-[-20%] bottom-[-8%] h-[54vh] opacity-65" />
          <div
            className="cyber-core-pulse absolute top-[44%] left-1/2 w-[92vw] h-[78vh] rounded-full"
            style={{
              background:
                'radial-gradient(ellipse closest-side at 50% 50%, var(--aurora-orb-1) 0%, var(--aurora-orb-2) 44%, transparent 100%)',
            }}
          />
          <div
            className="cyber-scan-beam absolute inset-x-0 h-44 opacity-45"
            style={{
              background:
                'linear-gradient(to bottom, transparent 0%, var(--theme-accent-glow) 50%, transparent 100%)',
            }}
          />
        </>
      )}

      {ambientMode === 'starfield' && (
        <>
          <div
            className="aurora-ribbon-1 absolute -top-[18%] -left-[12%] w-[90vw] h-[72vh] rounded-full opacity-55"
            style={{
              background:
                'radial-gradient(ellipse closest-side at 50% 50%, var(--aurora-orb-1) 0%, transparent 100%)',
            }}
          />
          <div
            className="aurora-ribbon-2 absolute -bottom-[20%] -right-[10%] w-[88vw] h-[70vh] rounded-full opacity-50"
            style={{
              background:
                'radial-gradient(ellipse closest-side at 50% 50%, var(--aurora-orb-2) 0%, transparent 100%)',
            }}
          />
          <StarfieldCanvas paused={paused} />
        </>
      )}

      {ambientMode === 'bokeh' && (
        <>
          <div
            className="ambient-anim-layer bokeh-orb-1 absolute top-[8%] left-[12%] w-72 h-72 rounded-full border border-white/25"
            style={{
              background:
                'radial-gradient(circle at 35% 35%, rgba(255,255,255,0.22) 0%, var(--aurora-orb-1) 48%, transparent 100%)',
            }}
          />
          <div
            className="ambient-anim-layer bokeh-orb-2 absolute bottom-[12%] right-[10%] w-96 h-96 rounded-full border border-white/20"
            style={{
              background:
                'radial-gradient(circle at 35% 35%, rgba(255,255,255,0.18) 0%, var(--aurora-orb-2) 52%, transparent 100%)',
            }}
          />
          <div
            className="ambient-anim-layer bokeh-orb-3 absolute top-[38%] right-[32%] w-64 h-64 rounded-full border border-white/20"
            style={{
              background:
                'radial-gradient(circle at 35% 35%, rgba(255,255,255,0.20) 0%, var(--aurora-orb-3) 50%, transparent 100%)',
            }}
          />
        </>
      )}

      {ambientMode === 'waves' && (
        <>
          <div
            className="ambient-anim-layer wave-ribbon-1 absolute -top-[10%] -left-[25%] w-[150%] h-[58%] rounded-full opacity-75"
            style={{
              background:
                'linear-gradient(115deg, transparent 10%, var(--aurora-orb-1) 38%, var(--aurora-orb-2) 66%, transparent 92%)',
            }}
          />
          <div
            className="ambient-anim-layer wave-ribbon-2 absolute -bottom-[14%] -right-[25%] w-[150%] h-[58%] rounded-full opacity-70"
            style={{
              background:
                'linear-gradient(245deg, transparent 10%, var(--aurora-orb-3) 38%, var(--aurora-orb-4) 68%, transparent 92%)',
            }}
          />
        </>
      )}
    </div>
  );
};

export const AmbientBackdrop = React.memo(AmbientBackdropComponent);
