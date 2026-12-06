import React, { useEffect, useId, useRef, useState, useMemo, useCallback } from 'react';
import {
  Activity,
  Maximize2,
  Minimize2,
  RotateCcw,
  Zap,
  Power,
  Shield,
  Server,
  Monitor,
  Play,
  Pause,
  Network,
  Copy,
  Check,
} from 'lucide-react';
import { HostDevice } from '../../types';
import { copyToClipboard } from '../../utils/clipboard';
import { useTranslation } from '../../i18n/useTranslation';
import { computeViewportMetrics } from '../../utils/viewportScale';
import { useUIStore } from '../../store/uiStore';

export interface TopologyNode {
  id: string;
  name: string;
  ip: string;
  mac: string;
  os: 'windows' | 'linux' | 'controller';
  deviceType: 'pc' | 'laptop' | 'server' | 'gateway';
  isOnline: boolean;
  ping?: number;
  cpu?: number;
  ram?: number;
  tags?: string[];
  isController?: boolean;
  isQuarantined?: boolean;
  isCircuitTripped?: boolean;
  x?: number;
  y?: number;
  vx?: number;
  vy?: number;
  fx?: number | null;
  fy?: number | null;
}

export interface TopologyLink {
  source: string | TopologyNode;
  target: string | TopologyNode;
  latency: number;
  health: 'healthy' | 'warning' | 'offline';
  linkType: 'uplink' | 'peer' | 'lab_mesh';
  throughputMbps?: number;
}

interface NetworkTopologyGraphProps {
  hosts: HostDevice[];
  selectedHostId?: string;
  quarantinedHosts?: string[];
  circuitTrippedHosts?: string[];
  onSelectHost?: (hostId: string) => void;
  onSendWol?: (device: HostDevice) => void;
  onViewScreen?: (device: HostDevice) => void;
  className?: string;
}

interface NodePos {
  x: number;
  y: number;
  vx: number;
  vy: number;
  fx: number | null;
  fy: number | null;
}

interface ResolvedLink {
  sourceId: string;
  targetId: string;
  health: TopologyLink['health'];
  linkType: TopologyLink['linkType'];
}

export const NetworkTopologyGraph: React.FC<NetworkTopologyGraphProps> = ({
  hosts,
  selectedHostId,
  quarantinedHosts = [],
  circuitTrippedHosts = [],
  onSelectHost,
  onSendWol,
  onViewScreen,
  className = '',
}) => {
  const { language } = useTranslation();
  const svgIdPrefix = useId().replace(/:/g, '');
  const glowFilterId = `${svgIdPrefix}-neon-glow`;
  const gradGatewayId = `${svgIdPrefix}-grad-gateway`;
  const gradOnlineId = `${svgIdPrefix}-grad-online`;
  const gradWarningId = `${svgIdPrefix}-grad-warning`;
  const gradSleepingId = `${svgIdPrefix}-grad-sleeping`;
  const themeMode = useUIStore((s) => s.themeMode);
  const isLight = themeMode === 'light';

  const containerRef = useRef<HTMLDivElement>(null);
  const svgRef = useRef<SVGSVGElement>(null);

  const [activeNode, setActiveNode] = useState<TopologyNode | null>(null);
  const [isPaused, setIsPaused] = useState(false);
  const [filterMode, setFilterMode] = useState<'all' | 'online' | 'servers'>('all');
  const [isFullScreen, setIsFullScreen] = useState(false);
  const [copiedIp, setCopiedIp] = useState(false);
  const [hoveredNodeId, setHoveredNodeId] = useState<string | null>(null);
  const [viewportSize, setViewportSize] = useState<{ w: number; h: number }>({ w: 800, h: 450 });
  const [transform, setTransform] = useState<{ x: number; y: number; k: number }>({ x: 0, y: 0, k: 1 });
  const [isResetAnimating, setIsResetAnimating] = useState(false);
  const [positions, setPositions] = useState<Record<string, { x: number; y: number }>>({});

  const copyTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const resetTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const simNodesRef = useRef<Map<string, NodePos>>(new Map());
  const simLinksRef = useRef<ResolvedLink[]>([]);
  const alphaRef = useRef(0);
  const rafRef = useRef<number | null>(null);
  const isPausedRef = useRef(isPaused);
  const dragStateRef = useRef<{
    kind: 'node' | 'pan';
    nodeId?: string;
    startClientX: number;
    startClientY: number;
    startTx: number;
    startTy: number;
    moved: boolean;
  } | null>(null);
  const transformRef = useRef(transform);
  transformRef.current = transform;
  isPausedRef.current = isPaused;

  useEffect(() => {
    return () => {
      if (copyTimerRef.current) clearTimeout(copyTimerRef.current);
      if (resetTimerRef.current) clearTimeout(resetTimerRef.current);
      if (rafRef.current !== null) cancelAnimationFrame(rafRef.current);
    };
  }, []);

  const visibleHosts = useMemo(
    () =>
      hosts.filter((h) => {
        if (filterMode === 'online') return h.isOnline;
        if (filterMode === 'servers') return h.deviceType === 'server' || h.id.includes('SRV');
        return true;
      }),
    [hosts, filterMode]
  );

  const topologySignature = useMemo(
    () =>
      visibleHosts
        .map(
          (h) =>
            `${h.id}-${h.name}-${h.ip}-${h.mac}-${h.isOnline}-${h.deviceType}-${quarantinedHosts.includes(
              h.id
            )}-${circuitTrippedHosts.includes(h.id)}`
        )
        .join('|') + `_${filterMode}`,
    [visibleHosts, filterMode, quarantinedHosts, circuitTrippedHosts]
  );

  const graphData = useMemo(() => {
    const hostNodes: TopologyNode[] = visibleHosts.map((h) => ({
      id: h.id,
      name: h.name,
      ip: h.ip,
      mac: h.mac,
      os: h.os,
      deviceType: h.deviceType || (h.id.includes('SRV') ? 'server' : 'pc'),
      isOnline: h.isOnline,
      ping: h.ping,
      cpu: h.cpuUsage ?? h.cpu,
      ram: h.ramUsage ?? h.ram,
      tags: h.tags || [],
      isController: false,
      isQuarantined: quarantinedHosts.includes(h.id),
      isCircuitTripped: circuitTrippedHosts.includes(h.id),
    }));

    const links: ResolvedLink[] = [];
    const subnetOf = (ip?: string) => (ip ? ip.split('.').slice(0, 3).join('.') : '');

    for (let i = 0; i < hostNodes.length; i++) {
      for (let j = i + 1; j < hostNodes.length; j++) {
        const a = hostNodes[i];
        const b = hostNodes[j];
        const sharedTag = a.tags?.some((tag) => b.tags?.includes(tag));
        const sameSubnet = Boolean(subnetOf(a.ip) && subnetOf(a.ip) === subnetOf(b.ip));
        if (sharedTag || sameSubnet || hostNodes.length <= 4) {
          const anyOffline = !a.isOnline || !b.isOnline;
          const maxPing = Math.max(a.ping ?? 0, b.ping ?? 0);
          const health: TopologyLink['health'] = anyOffline
            ? 'offline'
            : maxPing <= 25
            ? 'healthy'
            : 'warning';
          links.push({
            sourceId: a.id,
            targetId: b.id,
            health,
            linkType: sharedTag ? 'lab_mesh' : 'peer',
          });
        }
      }
    }

    return { nodes: hostNodes, links };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [topologySignature]);

  const metrics = useMemo(() => {
    const total = visibleHosts.length;
    const online = visibleHosts.filter((h) => h.isOnline).length;
    const pings = visibleHosts
      .filter((h) => h.isOnline && typeof h.ping === 'number' && Number.isFinite(h.ping))
      .map((h) => h.ping!);
    const avgPing =
      pings.length > 0 ? (pings.reduce((a, b) => a + b, 0) / pings.length).toFixed(1) : null;
    return { total, online, sleeping: total - online, avgPing };
  }, [visibleHosts]);

  // Bounded spring simulation loop: runs ONLY while alpha > 0.004 or actively dragging
  const stepSimulation = useCallback(() => {
    rafRef.current = null;
    if (isPausedRef.current || (typeof document !== 'undefined' && document.hidden)) {
      return;
    }

    const alpha = alphaRef.current;
    const isDraggingNode = dragStateRef.current?.kind === 'node';
    if (alpha <= 0.004 && !isDraggingNode) {
      alphaRef.current = 0;
      return;
    }

    const nodes = simNodesRef.current;
    const ids = Array.from(nodes.keys());
    const { w, h } = viewportSize;
    const cx = w / 2;
    const cy = h / 2;
    const cfg = computeViewportMetrics(w, h).topologyForceConfig;
    const effAlpha = Math.max(alpha, isDraggingNode ? 0.14 : 0);

    // Pairwise Coulomb repulsion + collision separation
    const minDist = cfg.nodeRadius * 1.45;
    for (let i = 0; i < ids.length; i++) {
      const a = nodes.get(ids[i])!;
      for (let j = i + 1; j < ids.length; j++) {
        const b = nodes.get(ids[j])!;
        let dx = b.x - a.x;
        let dy = b.y - a.y;
        let distSq = dx * dx + dy * dy;
        if (distSq < 1) {
          dx = (Math.random() - 0.5) * 2;
          dy = (Math.random() - 0.5) * 2;
          distSq = dx * dx + dy * dy;
        }
        const dist = Math.sqrt(distSq);
        const repulse = (cfg.chargeStrength * effAlpha) / distSq;
        const fx = (dx / dist) * repulse;
        const fy = (dy / dist) * repulse;
        a.vx += fx;
        a.vy += fy;
        b.vx -= fx;
        b.vy -= fy;

        if (dist < minDist) {
          const push = ((minDist - dist) / dist) * 0.35;
          a.vx -= dx * push;
          a.vy -= dy * push;
          b.vx += dx * push;
          b.vy += dy * push;
        }
      }
    }

    // Hooke's law link springs
    for (const link of simLinksRef.current) {
      const a = nodes.get(link.sourceId);
      const b = nodes.get(link.targetId);
      if (!a || !b) continue;
      const dx = b.x - a.x;
      const dy = b.y - a.y;
      const dist = Math.max(1, Math.sqrt(dx * dx + dy * dy));
      const targetDist = link.linkType === 'uplink' ? cfg.uplinkDistance : cfg.meshDistance;
      const k = ((dist - targetDist) / dist) * 0.14 * effAlpha;
      a.vx += dx * k;
      a.vy += dy * k;
      b.vx -= dx * k;
      b.vy -= dy * k;
    }

    // Gentle centering force + velocity damping
    const nextPositions: Record<string, { x: number; y: number }> = {};
    for (const id of ids) {
      const n = nodes.get(id)!;
      if (n.fx !== null && n.fy !== null) {
        n.x = n.fx;
        n.y = n.fy;
        n.vx = 0;
        n.vy = 0;
      } else {
        n.vx = (n.vx + (cx - n.x) * 0.018 * effAlpha) * 0.62;
        n.vy = (n.vy + (cy - n.y) * 0.018 * effAlpha) * 0.62;
        n.x += n.vx;
        n.y += n.vy;
      }
      nextPositions[id] = { x: n.x, y: n.y };
    }

    alphaRef.current = alpha * 0.94;
    setPositions(nextPositions);

    if (alphaRef.current > 0.004 || isDraggingNode) {
      rafRef.current = requestAnimationFrame(stepSimulation);
    } else {
      alphaRef.current = 0;
    }
  }, [viewportSize]);

  const wakeSimulation = useCallback(
    (targetAlpha = 0.75) => {
      alphaRef.current = Math.max(alphaRef.current, targetAlpha);
      if (!isPausedRef.current && rafRef.current === null) {
        rafRef.current = requestAnimationFrame(stepSimulation);
      }
    },
    [stepSimulation]
  );

  // Sync nodes/links & seed initial positions on structural changes
  useEffect(() => {
    const { w, h } = viewportSize;
    const cx = w / 2;
    const cy = h / 2;
    const existing = simNodesRef.current;
    const nextMap = new Map<string, NodePos>();
    const count = Math.max(1, graphData.nodes.length);
    const radius = Math.min(w, h) * 0.28;

    graphData.nodes.forEach((n, idx) => {
      const prev = existing.get(n.id);
      if (prev) {
        nextMap.set(n.id, prev);
      } else {
        const angle = (idx / count) * Math.PI * 2;
        nextMap.set(n.id, {
          x: cx + Math.cos(angle) * radius,
          y: cy + Math.sin(angle) * radius,
          vx: 0,
          vy: 0,
          fx: null,
          fy: null,
        });
      }
    });

    simNodesRef.current = nextMap;
    simLinksRef.current = graphData.links;

    const snap: Record<string, { x: number; y: number }> = {};
    nextMap.forEach((v, k) => {
      snap[k] = { x: v.x, y: v.y };
    });
    setPositions(snap);

    if (graphData.nodes.length > 0 && !isPausedRef.current) {
      wakeSimulation(0.85);
    }
  }, [graphData, viewportSize, wakeSimulation]);

  // Container resize observer
  useEffect(() => {
    const el = containerRef.current;
    if (!el) return;
    const update = () => {
      if (el.clientWidth > 0 && el.clientHeight > 0) {
        setViewportSize({ w: el.clientWidth, h: el.clientHeight });
      }
    };
    update();
    const ro = new ResizeObserver((entries) => {
      for (const entry of entries) {
        const { width, height } = entry.contentRect;
        if (width > 0 && height > 0) {
          setViewportSize({ w: width, h: height });
        }
      }
    });
    ro.observe(el);
    return () => ro.disconnect();
  }, []);

  // Pause when document becomes hidden
  useEffect(() => {
    const onVis = () => {
      if (document.hidden) {
        if (rafRef.current !== null) {
          cancelAnimationFrame(rafRef.current);
          rafRef.current = null;
        }
      } else if (!isPausedRef.current && alphaRef.current > 0.004) {
        wakeSimulation(alphaRef.current);
      }
    };
    document.addEventListener('visibilitychange', onVis);
    return () => document.removeEventListener('visibilitychange', onVis);
  }, [wakeSimulation]);

  // Escape closes fullscreen
  useEffect(() => {
    if (!isFullScreen) return;
    const handleKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') setIsFullScreen(false);
    };
    window.addEventListener('keydown', handleKeyDown);
    return () => window.removeEventListener('keydown', handleKeyDown);
  }, [isFullScreen]);

  // Global pointer move/up handlers for node dragging & canvas panning
  useEffect(() => {
    const onPointerMove = (e: PointerEvent) => {
      const ds = dragStateRef.current;
      if (!ds) return;
      const dx = e.clientX - ds.startClientX;
      const dy = e.clientY - ds.startClientY;
      if (Math.hypot(dx, dy) > 3) ds.moved = true;

      if (ds.kind === 'pan') {
        setTransform((prev) => ({ ...prev, x: ds.startTx + dx, y: ds.startTy + dy }));
      } else if (ds.kind === 'node' && ds.nodeId && svgRef.current) {
        const rect = svgRef.current.getBoundingClientRect();
        const t = transformRef.current;
        const wx = (e.clientX - rect.left - t.x) / t.k;
        const wy = (e.clientY - rect.top - t.y) / t.k;
        const node = simNodesRef.current.get(ds.nodeId);
        if (node) {
          node.fx = wx;
          node.fy = wy;
          node.x = wx;
          node.y = wy;
          setPositions((prev) => ({ ...prev, [ds.nodeId!]: { x: wx, y: wy } }));
          wakeSimulation(0.25);
        }
      }
    };

    const onPointerUp = () => {
      const ds = dragStateRef.current;
      if (!ds) return;
      if (ds.kind === 'node' && ds.nodeId) {
        const node = simNodesRef.current.get(ds.nodeId);
        if (node) {
          node.fx = null;
          node.fy = null;
        }
        if (!ds.moved) {
          const clicked = graphData.nodes.find((n) => n.id === ds.nodeId) || null;
          if (clicked) {
            setActiveNode(clicked);
            if (!clicked.isController && onSelectHost) {
              onSelectHost(clicked.id);
            }
          }
        }
      }
      dragStateRef.current = null;
    };

    window.addEventListener('pointermove', onPointerMove);
    window.addEventListener('pointerup', onPointerUp);
    window.addEventListener('pointercancel', onPointerUp);
    return () => {
      window.removeEventListener('pointermove', onPointerMove);
      window.removeEventListener('pointerup', onPointerUp);
      window.removeEventListener('pointercancel', onPointerUp);
    };
  }, [graphData.nodes, onSelectHost, wakeSimulation]);

  const handleWheel = useCallback((e: React.WheelEvent<SVGSVGElement>) => {
    e.preventDefault();
    const svg = svgRef.current;
    if (!svg) return;
    const rect = svg.getBoundingClientRect();
    const px = e.clientX - rect.left;
    const py = e.clientY - rect.top;
    const factor = e.deltaY < 0 ? 1.12 : 0.89;
    setTransform((prev) => {
      const nextK = Math.min(3.5, Math.max(0.4, prev.k * factor));
      const ratio = nextK / prev.k;
      return {
        k: nextK,
        x: px - (px - prev.x) * ratio,
        y: py - (py - prev.y) * ratio,
      };
    });
  }, []);

  const handleResetZoom = useCallback(() => {
    setIsResetAnimating(true);
    setTransform({ x: 0, y: 0, k: 1 });
    if (resetTimerRef.current) clearTimeout(resetTimerRef.current);
    resetTimerRef.current = setTimeout(() => setIsResetAnimating(false), 380);
  }, []);

  const togglePauseSimulation = () => {
    if (isPaused) {
      isPausedRef.current = false;
      setIsPaused(false);
      wakeSimulation(0.35);
    } else {
      isPausedRef.current = true;
      setIsPaused(true);
      if (rafRef.current !== null) {
        cancelAnimationFrame(rafRef.current);
        rafRef.current = null;
      }
    }
  };

  const handleReheat = () => {
    if (isPaused) {
      isPausedRef.current = false;
      setIsPaused(false);
    }
    wakeSimulation(0.95);
  };

  const liveActiveNode = useMemo(() => {
    if (!activeNode) return null;
    const liveHost = hosts.find((h) => h.id === activeNode.id);
    if (!liveHost) {
      return graphData.nodes.find((n) => n.id === activeNode.id) || activeNode;
    }
    return {
      ...activeNode,
      name: liveHost.name,
      ip: liveHost.ip,
      mac: liveHost.mac,
      isOnline: liveHost.isOnline,
      ping: liveHost.ping,
      cpu: liveHost.cpuUsage ?? liveHost.cpu,
      ram: liveHost.ramUsage ?? liveHost.ram,
    };
  }, [activeNode, hosts, graphData.nodes]);

  const handleCopyNodeIp = useCallback(async (ip: string) => {
    if (!ip) return;
    const ok = await copyToClipboard(ip);
    if (ok) {
      setCopiedIp(true);
      if (copyTimerRef.current) clearTimeout(copyTimerRef.current);
      copyTimerRef.current = setTimeout(() => setCopiedIp(false), 1600);
    }
  }, []);

  const liveHostById = useMemo(() => {
    const map = new Map<string, HostDevice>();
    hosts.forEach((h) => map.set(h.id, h));
    return map;
  }, [hosts]);

  const labelHalo = isLight ? 'rgba(255, 255, 255, 0.92)' : '#090b1d';

  return (
    <div
      ref={containerRef}
      className={`relative w-full rounded-[28px] glass-liquid overflow-hidden flex flex-col transition-all duration-300 ${
        isFullScreen
          ? 'fixed inset-2 sm:inset-3 z-50 h-[calc(100dvh-16px)] sm:h-[calc(100dvh-24px)]'
          : 'h-[clamp(340px,62dvh,660px)]'
      } ${className}`}
    >
      {/* Top Floating Liquid Glass HUD Bar */}
      <div className="absolute top-3 inset-x-3 z-20 px-3.5 py-2.5 rounded-[22px] glass-liquid-elevated flex items-center justify-between gap-2 flex-wrap pointer-events-auto">
        <div className="flex items-center space-x-2.5 min-w-0">
          <div className="w-8 h-8 squircle-badge squircle-hero flex items-center justify-center shrink-0">
            <Activity className="w-4 h-4 animate-pulse" />
          </div>
          <div className="min-w-0">
            <div className="flex items-center space-x-2">
              <span className="text-xs sm:text-sm font-display font-extrabold ink-primary tracking-tight truncate">
                {language === 'bg' ? 'Мрежова топология' : 'Network Topology'}
              </span>
              <span className="text-[10px] font-mono font-bold px-2 py-0.5 rounded-full bg-emerald-500/14 text-emerald-400 border border-emerald-500/35 shrink-0">
                AI-NET/3.0
              </span>
            </div>
            <p className="text-[10.5px] ink-muted flex items-center gap-2 font-mono tabular-nums">
              <span>
                {language === 'bg'
                  ? `${metrics.online}/${metrics.total} Онлайн`
                  : `${metrics.online}/${metrics.total} Online`}
              </span>
              <span>•</span>
              <span className="text-cyan-400 font-semibold">
                {metrics.avgPing !== null ? `RTT: ~${metrics.avgPing}ms` : 'RTT: —'}
              </span>
            </p>
          </div>
        </div>

        <div className="flex items-center gap-1.5 flex-wrap w-full sm:w-auto justify-between sm:justify-end">
          <div className="flex items-center glass-liquid-subtle rounded-full p-0.5 text-[11px]">
            {(
              [
                { id: 'all' as const, label: language === 'bg' ? 'Всички' : 'All' },
                { id: 'online' as const, label: language === 'bg' ? 'Онлайн' : 'Online' },
                { id: 'servers' as const, label: language === 'bg' ? 'Сървъри' : 'Servers' },
              ]
            ).map((opt) => (
              <button
                key={opt.id}
                type="button"
                onClick={() => setFilterMode(opt.id)}
                className={`px-2.5 py-1 rounded-full transition cursor-pointer font-semibold ${
                  filterMode === opt.id
                    ? 'liquid-hero-btn preserve-white'
                    : 'ink-secondary hover:ink-primary'
                }`}
              >
                {opt.label}
              </button>
            ))}
          </div>

          <div className="flex items-center gap-1.5">
            <button
              type="button"
              onClick={togglePauseSimulation}
              className="w-8 h-8 rounded-full liquid-control-pill flex items-center justify-center cursor-pointer"
              title={
                isPaused
                  ? language === 'bg'
                    ? 'Продължи физиката'
                    : 'Resume Physics'
                  : language === 'bg'
                  ? 'Замрази възлите'
                  : 'Freeze Nodes'
              }
              aria-label={isPaused ? 'Resume Physics' : 'Freeze Nodes'}
            >
              {isPaused ? <Play className="w-3.5 h-3.5 text-emerald-400" /> : <Pause className="w-3.5 h-3.5" />}
            </button>

            <button
              type="button"
              onClick={handleResetZoom}
              className="w-8 h-8 rounded-full liquid-control-pill flex items-center justify-center cursor-pointer"
              title={language === 'bg' ? 'Нулирай мащаба' : 'Reset Zoom / Pan'}
              aria-label="Reset Zoom"
            >
              <RotateCcw className="w-3.5 h-3.5" />
            </button>

            <button
              type="button"
              onClick={handleReheat}
              className="w-8 h-8 rounded-full liquid-control-pill flex items-center justify-center cursor-pointer"
              title={language === 'bg' ? 'Пренареди графа' : 'Re-balance Graph'}
              aria-label="Re-balance Graph"
            >
              <Zap className="w-3.5 h-3.5 text-cyan-400" />
            </button>

            <button
              type="button"
              onClick={() => setIsFullScreen(!isFullScreen)}
              className="w-8 h-8 rounded-full liquid-control-pill flex items-center justify-center cursor-pointer"
              title={
                isFullScreen
                  ? language === 'bg'
                    ? 'Изход от цял екран'
                    : 'Exit Full Screen'
                  : language === 'bg'
                  ? 'Цял екран'
                  : 'Full Screen'
              }
              aria-label={isFullScreen ? 'Exit Full Screen' : 'Full Screen'}
            >
              {isFullScreen ? <Minimize2 className="w-3.5 h-3.5" /> : <Maximize2 className="w-3.5 h-3.5" />}
            </button>
          </div>
        </div>
      </div>

      {/* Main Adaptive Daylight / Vibrant Dark Interactive SVG Canvas */}
      <svg
        ref={svgRef}
        onWheel={handleWheel}
        onPointerDown={(e) => {
          if ((e.target as HTMLElement).closest('.topology-node')) return;
          dragStateRef.current = {
            kind: 'pan',
            startClientX: e.clientX,
            startClientY: e.clientY,
            startTx: transform.x,
            startTy: transform.y,
            moved: false,
          };
        }}
        style={{
          touchAction: 'none',
          background: isLight
            ? 'radial-gradient(circle at 50% 48%, rgba(255,255,255,0.68) 0%, rgba(238,242,255,0.45) 100%)'
            : 'radial-gradient(circle at 50% 48%, rgba(20,24,58,0.82) 0%, rgba(9,11,29,0.92) 100%)',
        }}
        className="w-full h-full cursor-grab active:cursor-grabbing select-none"
      >
        <defs>
          <filter id={glowFilterId} x="-50%" y="-50%" width="200%" height="200%">
            <feGaussianBlur stdDeviation="4" result="coloredBlur" />
            <feMerge>
              <feMergeNode in="coloredBlur" />
              <feMergeNode in="SourceGraphic" />
            </feMerge>
          </filter>
          <radialGradient id={gradGatewayId}>
            <stop offset="0%" stopColor="#38bdf8" />
            <stop offset="100%" stopColor="#0284c7" />
          </radialGradient>
          <radialGradient id={gradOnlineId}>
            <stop offset="0%" stopColor={isLight ? '#a855f7' : '#38bdf8'} />
            <stop offset="100%" stopColor={isLight ? '#6366f1' : '#0891b2'} />
          </radialGradient>
          <radialGradient id={gradWarningId}>
            <stop offset="0%" stopColor="#fbbf24" />
            <stop offset="100%" stopColor="#d97706" />
          </radialGradient>
          <radialGradient id={gradSleepingId}>
            <stop offset="0%" stopColor={isLight ? '#cbd5e1' : '#475569'} />
            <stop offset="100%" stopColor={isLight ? '#94a3b8' : '#1e293b'} />
          </radialGradient>
        </defs>

        <g
          transform={`translate(${transform.x},${transform.y}) scale(${transform.k})`}
          style={isResetAnimating ? { transition: 'transform 360ms cubic-bezier(0.16, 1, 0.3, 1)' } : undefined}
        >
          {/* Links */}
          <g className="links">
            {graphData.links.map((link) => {
              const p1 = positions[link.sourceId];
              const p2 = positions[link.targetId];
              if (!p1 || !p2) return null;
              const stroke =
                link.health === 'offline'
                  ? isLight
                    ? 'rgba(99, 102, 241, 0.20)'
                    : 'rgba(255, 255, 255, 0.14)'
                  : link.health === 'warning'
                  ? 'rgba(245, 158, 11, 0.65)'
                  : link.linkType === 'lab_mesh'
                  ? isLight
                    ? 'rgba(124, 58, 237, 0.42)'
                    : 'rgba(192, 132, 252, 0.45)'
                  : isLight
                  ? 'rgba(14, 165, 233, 0.58)'
                  : 'rgba(34, 211, 238, 0.68)';

              return (
                <g key={`${link.sourceId}->${link.targetId}`}>
                  <line
                    x1={p1.x}
                    y1={p1.y}
                    x2={p2.x}
                    y2={p2.y}
                    stroke={stroke}
                    strokeWidth={link.linkType === 'uplink' ? 2.2 : 1.5}
                    strokeDasharray={link.health === 'offline' ? '4,4' : undefined}
                    strokeOpacity={0.85}
                  />
                  {link.health === 'healthy' && !isPaused && (
                    <line
                      x1={p1.x}
                      y1={p1.y}
                      x2={p2.x}
                      y2={p2.y}
                      stroke={isLight ? '#7c3aed' : '#38bdf8'}
                      strokeWidth={2.4}
                      strokeLinecap="round"
                      strokeDasharray="4 20"
                      className="topology-pulse-line"
                      opacity={0.75}
                    />
                  )}
                </g>
              );
            })}
          </g>

          {/* Nodes */}
          <g className="nodes">
            {graphData.nodes.map((d) => {
              const pos = positions[d.id];
              if (!pos) return null;
              const live = liveHostById.get(d.id);
              const isOnline = d.isController ? true : (live?.isOnline ?? d.isOnline);
              const ping = live?.ping ?? d.ping;
              const isQuar = quarantinedHosts.includes(d.id);
              const isTripped = circuitTrippedHosts.includes(d.id);
              const isSelected = d.id === selectedHostId;
              const isHovered = d.id === hoveredNodeId;

              const outerStroke = isQuar || isTripped
                ? '#f43f5e'
                : d.isController
                ? '#38bdf8'
                : !isOnline
                ? isLight
                  ? 'rgba(99,102,241,0.28)'
                  : 'rgba(255,255,255,0.20)'
                : (ping ?? 10) <= 25
                ? isLight
                  ? '#7c3aed'
                  : '#22d3ee'
                : '#f59e0b';

              const coreFill = d.isController
                ? `url(#${gradGatewayId})`
                : !isOnline
                ? `url(#${gradSleepingId})`
                : (ping ?? 10) <= 25
                ? `url(#${gradOnlineId})`
                : `url(#${gradWarningId})`;

              const glyph = d.isController
                ? '🌐'
                : d.deviceType === 'server'
                ? '🖳'
                : !isOnline
                ? '💤'
                : '💻';

              const badgeText = d.isController
                ? `${ping ?? 0}ms • ${d.ip}`
                : !isOnline
                ? `OFFLINE • ${d.ip}`
                : typeof ping === 'number'
                ? `${ping}ms • ${d.ip}`
                : `ONLINE • ${d.ip}`;

              const badgeFill = !isOnline
                ? isLight
                  ? '#64748b'
                  : '#94a3b8'
                : (ping ?? 10) <= 25
                ? isLight
                  ? '#6d28d9'
                  : '#38bdf8'
                : isLight
                ? '#b45309'
                : '#fbbf24';

              return (
                <g
                  key={d.id}
                  transform={`translate(${pos.x},${pos.y})`}
                  className="topology-node cursor-pointer"
                  onMouseEnter={() => setHoveredNodeId(d.id)}
                  onMouseLeave={() => setHoveredNodeId((prev) => (prev === d.id ? null : prev))}
                  onPointerDown={(e) => {
                    e.stopPropagation();
                    dragStateRef.current = {
                      kind: 'node',
                      nodeId: d.id,
                      startClientX: e.clientX,
                      startClientY: e.clientY,
                      startTx: transform.x,
                      startTy: transform.y,
                      moved: false,
                    };
                  }}
                >
                  <circle
                    className="node-outer-ring"
                    r={d.isController ? 28 : 22}
                    fill="none"
                    stroke={outerStroke}
                    strokeWidth={isSelected ? 3.5 : 1.75}
                    strokeDasharray={!isOnline ? '3,3' : undefined}
                    filter={isOnline ? `url(#${glowFilterId})` : undefined}
                    opacity={0.92}
                    style={{
                      transform: isHovered ? 'scale(1.15)' : 'scale(1)',
                      transition: 'transform 150ms ease',
                    }}
                  />
                  <circle
                    r={d.isController ? 20 : 15}
                    fill={coreFill}
                    stroke="#ffffff"
                    strokeWidth={1.75}
                    strokeOpacity={isLight ? 0.9 : 0.45}
                  />
                  <text
                    textAnchor="middle"
                    dominantBaseline="central"
                    fontSize={d.isController ? '14px' : '11px'}
                    pointerEvents="none"
                  >
                    {glyph}
                  </text>
                  <text
                    dy={d.isController ? 38 : 30}
                    textAnchor="middle"
                    fill={isLight ? '#141530' : '#f7f9ff'}
                    fontSize="11px"
                    fontWeight="700"
                    fontFamily="ui-monospace, monospace"
                    paintOrder="stroke"
                    stroke={labelHalo}
                    strokeWidth={3.5}
                    strokeLinejoin="round"
                  >
                    {d.name.length > 16 ? d.name.slice(0, 14) + '…' : d.name}
                  </text>
                  <text
                    className="node-latency-badge"
                    dy={d.isController ? 50 : 42}
                    textAnchor="middle"
                    fill={badgeFill}
                    fontSize="9.5px"
                    fontWeight="600"
                    fontFamily="ui-monospace, monospace"
                    paintOrder="stroke"
                    stroke={labelHalo}
                    strokeWidth={2.8}
                  >
                    {badgeText}
                  </text>
                </g>
              );
            })}
          </g>
        </g>
      </svg>

      {/* Empty State Overlay when no nodes match or fleet is empty */}
      {graphData.nodes.length === 0 && (
        <div className="absolute inset-0 z-10 flex items-center justify-center p-6 pointer-events-none">
          <div className="glass-liquid-modal rounded-[26px] px-6 py-5 max-w-xs text-center space-y-2.5 pointer-events-auto">
            <div className="w-11 h-11 squircle-badge squircle-hero mx-auto flex items-center justify-center">
              <Network className="w-5 h-5" />
            </div>
            <h4 className="font-display text-sm font-extrabold ink-primary">
              {hosts.length === 0
                ? language === 'bg'
                  ? 'Няма възли в топологията'
                  : 'No Nodes in Topology'
                : language === 'bg'
                ? 'Няма съвпадащи устройства'
                : 'No Matching Nodes'}
            </h4>
            <p className="text-xs ink-muted leading-relaxed">
              {hosts.length === 0
                ? language === 'bg'
                  ? 'Добавете компютър или сканирайте локалната мрежа, за да визуализирате живата LAN топология.'
                  : 'Add a computer or scan your LAN to map live hosts and subnet links here.'
                : language === 'bg'
                ? 'Текущият филтър скрива всички устройства в мрежовия граф.'
                : 'The active topology filter has no matching hosts.'}
            </p>
            {hosts.length > 0 && filterMode !== 'all' && (
              <button
                type="button"
                onClick={() => setFilterMode('all')}
                className="h-8.5 px-4 rounded-full liquid-hero-btn text-xs font-bold inline-flex items-center gap-1.5 cursor-pointer"
              >
                <span>{language === 'bg' ? 'Покажи всички' : 'Show All Nodes'}</span>
              </button>
            )}
          </div>
        </div>
      )}

      {/* Bottom Floating Legend & Frosted Selected Node Inspector */}
      <div className="absolute bottom-3 inset-x-3 z-20 flex flex-col sm:flex-row items-stretch sm:items-end justify-between gap-2 pointer-events-none">
        <div className="px-3.5 py-2 rounded-[20px] glass-liquid-elevated flex items-center flex-wrap gap-x-3 gap-y-1 text-[10.5px] ink-secondary font-medium pointer-events-auto">
          <div className="flex items-center space-x-1.5">
            <span className="w-2.5 h-2.5 rounded-full bg-violet-500" />
            <span>{language === 'bg' ? '<25ms (Бърз)' : '<25ms (Fast)'}</span>
          </div>
          <div className="flex items-center space-x-1.5">
            <span className="w-2.5 h-2.5 rounded-full bg-amber-400" />
            <span>{language === 'bg' ? '>25ms (Джитър)' : '>25ms (Jitter)'}</span>
          </div>
          <div className="flex items-center space-x-1.5">
            <span className="w-2.5 h-2.5 rounded-full bg-slate-400 border border-dashed border-current" />
            <span>{language === 'bg' ? 'Спящ (WoL)' : 'Sleeping (WoL)'}</span>
          </div>
          <span className="ink-muted hidden md:inline">
            {language === 'bg'
              ? '• Влачете възлите • Колелце за мащаб'
              : '• Drag to reposition • Scroll to zoom'}
          </span>
        </div>

        {liveActiveNode && (
          <div className="p-3.5 rounded-[24px] glass-liquid-modal text-xs ink-primary max-w-sm pointer-events-auto flex items-start space-x-3">
            <div
              className={`w-9 h-9 squircle-badge shrink-0 flex items-center justify-center ${
                liveActiveNode.isOnline ? 'squircle-hero' : 'squircle-amber opacity-80'
              }`}
            >
              {liveActiveNode.isController ? (
                <Shield className="w-4 h-4" />
              ) : liveActiveNode.deviceType === 'server' ? (
                <Server className="w-4 h-4" />
              ) : (
                <Monitor className="w-4 h-4" />
              )}
            </div>

            <div className="flex-1 min-w-0">
              <div className="flex items-center justify-between gap-2">
                <span className="font-display font-bold ink-primary truncate">
                  {liveActiveNode.name}
                </span>
                <span
                  className={`text-[10px] font-mono font-bold px-2 py-0.5 rounded-full shrink-0 ${
                    liveActiveNode.isOnline
                      ? 'bg-emerald-500/16 text-emerald-400 border border-emerald-500/35'
                      : 'liquid-control-pill ink-muted'
                  }`}
                >
                  {liveActiveNode.isOnline
                    ? `${liveActiveNode.ping ?? 0}ms`
                    : language === 'bg'
                    ? 'СПЯЩ'
                    : 'SLEEPING'}
                </span>
              </div>

              <div className="flex items-center gap-1.5 text-[11px] font-mono ink-secondary mt-1">
                <button
                  type="button"
                  onClick={() => handleCopyNodeIp(liveActiveNode.ip)}
                  className="inline-flex items-center gap-1 text-cyan-400 hover:underline cursor-pointer truncate"
                  title={language === 'bg' ? 'Копирай IP' : 'Copy IP'}
                >
                  <span>{liveActiveNode.ip}</span>
                  {copiedIp ? (
                    <Check className="w-3 h-3 text-emerald-400 shrink-0" />
                  ) : (
                    <Copy className="w-2.5 h-2.5 opacity-65 shrink-0" />
                  )}
                </button>
                {liveActiveNode.mac && (
                  <>
                    <span className="opacity-35">·</span>
                    <span className="truncate ink-muted">{liveActiveNode.mac}</span>
                  </>
                )}
              </div>

              {!liveActiveNode.isController && (
                <div className="mt-2.5 pt-2 border-t border-white/[0.10] flex items-center gap-1.5">
                  {!liveActiveNode.isOnline && onSendWol && (
                    <button
                      type="button"
                      onClick={() => {
                        const targetHost = hosts.find((h) => h.id === liveActiveNode.id);
                        if (targetHost) onSendWol(targetHost);
                      }}
                      className="px-3 py-1 rounded-full squircle-amber preserve-white text-[11px] font-bold flex items-center space-x-1 cursor-pointer"
                    >
                      <Power className="w-3 h-3" />
                      <span>{language === 'bg' ? 'Събуди (WoL)' : 'Wake (WoL)'}</span>
                    </button>
                  )}

                  {liveActiveNode.isOnline && onViewScreen && (
                    <button
                      type="button"
                      onClick={() => {
                        const targetHost = hosts.find((h) => h.id === liveActiveNode.id);
                        if (targetHost) onViewScreen(targetHost);
                      }}
                      className="px-3 py-1 rounded-full liquid-hero-btn text-[11px] font-bold flex items-center space-x-1 cursor-pointer"
                    >
                      <Monitor className="w-3 h-3" />
                      <span>{language === 'bg' ? 'Екран' : 'Screen'}</span>
                    </button>
                  )}

                  <button
                    type="button"
                    onClick={() => setActiveNode(null)}
                    className="ml-auto w-7 h-7 rounded-full liquid-control-pill text-[11px] flex items-center justify-center cursor-pointer"
                    aria-label={language === 'bg' ? 'Затвори' : 'Close'}
                  >
                    ✕
                  </button>
                </div>
              )}
            </div>
          </div>
        )}
      </div>
    </div>
  );
};
