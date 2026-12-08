import { create } from 'zustand';
import {
  HostDevice,
  LatencyDataPoint,
  WolPacketPayload,
  WolPacketTriggerSource,
  WolSchedule,
} from '../types';
import {
  generateMagicPacket,
  loadWolSchedules,
  resolveScheduleTargets,
  saveWolSchedules,
} from '../services/wolService';
import { logStore } from './logStore';
import { wolHistoryStore } from './wolHistoryStore';
import { useUIStore } from './uiStore';
import { readStorage, writeStorage } from '../utils/storage';

const STORAGE_KEY = 'ai_netcontroller_hosts';
const LEGACY_STORAGE_KEY = 'cst_netcontroller_hosts';
const LEGACY_MOCK_HOST_IDS = new Set([
  'CST-LAB-PC-1',
  'HOME-WORKSTATION',
  'CST-FIELD-LAPTOP',
  'NFS-STORAGE-SERVER',
  'TEST-PC-1',
  'TEST-WORKSTATION',
  'TEST-LAPTOP',
  'TEST-SERVER',
]);

function loadInitialHosts(): HostDevice[] {
  if (typeof window === 'undefined') return [];
  try {
    const saved = readStorage(STORAGE_KEY) || readStorage(LEGACY_STORAGE_KEY);
    if (saved) {
      const parsed = JSON.parse(saved);
      if (Array.isArray(parsed)) {
        return parsed.filter((h: any) => h && typeof h.id === 'string' && !LEGACY_MOCK_HOST_IDS.has(h.id));
      }
    }
  } catch (e) {
    console.error('Failed to load persisted hosts:', e);
  }
  return [];
}

function buildHostsById(hosts: HostDevice[]): Record<string, HostDevice> {
  const map: Record<string, HostDevice> = {};
  for (let i = 0; i < hosts.length; i++) {
    map[hosts[i].id] = hosts[i];
  }
  return map;
}

function resolveNextSelectedTarget(hosts: HostDevice[], currentTarget: string): string {
  if (hosts.length === 0) return '';
  if (currentTarget && hosts.some((h) => h.id === currentTarget)) return currentTarget;
  return hosts[0].id;
}

function isValidUniqueMac(mac: string): boolean {
  const upper = mac.trim().toUpperCase();
  return Boolean(upper) && upper !== '00:00:00:00:00:00' && upper !== 'FF:FF:FF:FF:FF:FF';
}

export interface FleetState {
  hosts: HostDevice[];
  hostsById: Record<string, HostDevice>;
  selectedTarget: string;
  isScanning: boolean;
  wolSchedules: WolSchedule[];
  activeWolSchedulesCount: number;

  setSelectedTarget: (targetId: string) => void;
  updateHostTelemetry: (rawData: unknown) => void;
  markHostUnreachable: (targetId: string, reason: string) => void;
  scanMdns: () => Promise<void>;
  sendWolPacket: (
    payload: WolPacketPayload,
    deviceId: string,
    source?: WolPacketTriggerSource,
    customDeviceName?: string,
    skipConfirm?: boolean
  ) => Promise<boolean>;
  triggerSchedule: (scheduleId: string) => void;
  updateSchedules: (schedules: WolSchedule[]) => void;
  updateHostInstructions: (
    hostId: string,
    type: 'persistent' | 'session',
    instructions: string[]
  ) => void;
  addCustomHost: (newHost: HostDevice) => void;
  editHost: (updatedHost: HostDevice, previousId?: string) => void;
  deleteHost: (hostId: string) => void;
}

const initialHosts = loadInitialHosts();
const initialSchedules = loadWolSchedules();
let backendScheduleSyncOk = false;
const lastTriggeredSchedule = new Map<string, string>();

export const useFleetStore = create<FleetState>((set, get) => ({
  hosts: initialHosts,
  hostsById: buildHostsById(initialHosts),
  selectedTarget: initialHosts[0]?.id || '',
  isScanning: false,
  wolSchedules: initialSchedules,
  activeWolSchedulesCount: initialSchedules.filter((s) => s.enabled).length,

  setSelectedTarget: (targetId) =>
    set((state) => (state.selectedTarget === targetId ? state : { selectedTarget: targetId })),

  updateHostTelemetry: (rawData) => {
    if (!rawData || typeof rawData !== 'object') return;
    const data = rawData as Record<string, unknown>;
    const now = Date.now();
    const cutoff = now - 30000;
    const nowLabel = new Date().toLocaleTimeString('en-GB', { hour12: false });
    const reportedIp = typeof data.ip === 'string' ? data.ip : undefined;
    const localIp = typeof data.local_ip === 'string' ? data.local_ip : undefined;
    const reportedOs = typeof data.os === 'string' ? data.os.toLowerCase() : '';
    const normalizedOs = reportedOs.includes('windows')
      ? 'windows'
      : reportedOs.includes('linux')
      ? 'linux'
      : undefined;
    const reportedMac = typeof data.mac === 'string' ? data.mac.toUpperCase() : '';
    const hasRealMac = Boolean(reportedMac && reportedMac !== '00:00:00:00:00:00');
    const reportedDisk =
      typeof data.disk_percent === 'number' && Number.isFinite(data.disk_percent)
        ? `${Math.round(data.disk_percent)}%`
        : typeof data.diskUsage === 'string'
        ? data.diskUsage
        : undefined;
    const reportedCpu =
      typeof data.cpu_percent === 'number' && Number.isFinite(data.cpu_percent) ? data.cpu_percent : undefined;
    const reportedRam =
      typeof data.ram_percent === 'number' && Number.isFinite(data.ram_percent) ? data.ram_percent : undefined;

    set((state) => {
      let matchedAny = false;
      let nextHostsById: Record<string, HostDevice> | null = null;
      const nextHosts = state.hosts.map((h) => {
        const matchesPort = !data.port || !h.port || Number(h.port) === Number(data.port);
        const matchesWsIp = Boolean(reportedIp && h.ip === reportedIp && matchesPort);
        const matchesLocalIp = Boolean(localIp && h.ip === localIp && matchesPort);
        const matchesHostname = Boolean(typeof data.hostname === 'string' && h.id === data.hostname && matchesPort);
        const matchesTarget = Boolean(
          typeof data.targetId === 'string' &&
            h.id === data.targetId &&
            (!reportedIp || h.ip === reportedIp || !localIp || h.ip === localIp)
        );
        if (!matchesTarget && !matchesWsIp && !matchesLocalIp && !matchesHostname) {
          return h;
        }
        matchedAny = true;
        const newPing = typeof data.ping === 'number' && Number.isFinite(data.ping) ? data.ping : h.ping;
        const prevHistory = (h.latencyHistory || []).filter((p) => p.timestamp >= cutoff);
        const updatedHistory: LatencyDataPoint[] =
          typeof newPing === 'number'
            ? [...prevHistory.slice(-19), { timestamp: now, latency: newPing }]
            : prevHistory;
        const hasPlaceholderName =
          !h.name ||
          h.name === h.id ||
          h.name.startsWith('PC-') ||
          h.name.startsWith('Host PC') ||
          h.name.startsWith('AI-AGENT-');
        const resolvedName =
          hasPlaceholderName && typeof data.hostname === 'string' && data.hostname.trim()
            ? data.hostname.trim()
            : h.name;
        const resolvedMac =
          hasRealMac && (!h.mac || h.mac === '00:00:00:00:00:00' || h.mac === '00:00:00:00:00')
            ? reportedMac
            : h.mac;

        const updated: HostDevice = {
          ...h,
          name: resolvedName,
          mac: resolvedMac,
          os: normalizedOs ?? h.os,
          isOnline: true,
          lastSeen: nowLabel,
          cpuUsage: reportedCpu ?? h.cpuUsage,
          ramUsage: reportedRam ?? h.ramUsage,
          diskUsage: reportedDisk ?? h.diskUsage,
          ping: newPing,
          latencyHistory: updatedHistory,
          specStatus: reportedCpu !== undefined ? 'READY' : h.specStatus,
        };
        if (!nextHostsById) nextHostsById = { ...state.hostsById };
        nextHostsById[updated.id] = updated;
        return updated;
      });
      if (!matchedAny) return state;
      return {
        hosts: nextHosts,
        hostsById: nextHostsById ?? state.hostsById,
      };
    });
  },

  markHostUnreachable: (targetId, reason) => {
    set((state) => {
      let changed = false;
      let nextHostsById: Record<string, HostDevice> | null = null;
      const nextHosts = state.hosts.map((h) => {
        if (h.id === targetId && h.isOnline) {
          changed = true;
          const updated = { ...h, isOnline: false };
          if (!nextHostsById) nextHostsById = { ...state.hostsById };
          nextHostsById[updated.id] = updated;
          return updated;
        }
        return h;
      });
      return changed
        ? { hosts: nextHosts, hostsById: nextHostsById ?? state.hostsById }
        : state;
    });
    if (useUIStore.getState().isSystemStateAlerts) {
      logStore.addLog('SYSTEM_MDNS', targetId, 'error', `Хостът е недостъпен: ${reason}`);
    }
  },

  scanMdns: async () => {
    set({ isScanning: true });
    logStore.addLog('SYSTEM_MDNS', 'NETWORK', 'info', 'Сканиране за mDNS услуги и локални LAN устройства...');

    try {
      const res = await fetch('/api/hosts/scan', { method: 'POST', credentials: 'include' });
      if (res.ok) {
        const data = await res.json();
        if (data.hosts && Array.isArray(data.hosts) && data.hosts.length > 0) {
          set((state) => {
            const discoveredByIp = new Map<string, any>();
            const discoveredByMac = new Map<string, any>();
            data.hosts.forEach((dh: any) => {
              if (dh.ip) discoveredByIp.set(dh.ip, dh);
              if (dh.mac && isValidUniqueMac(String(dh.mac))) {
                discoveredByMac.set(String(dh.mac).toUpperCase(), dh);
              }
            });

            const existingIps = new Set(state.hosts.map((h) => h.ip));
            const existingMacs = new Set(
              state.hosts.map((h) => (h.mac || '').toUpperCase()).filter(isValidUniqueMac)
            );
            const updatedPrev = state.hosts.map((h) => {
              const hMacUpper = (h.mac || '').toUpperCase();
              const match =
                discoveredByIp.get(h.ip) ||
                (isValidUniqueMac(hMacUpper) ? discoveredByMac.get(hMacUpper) : undefined);
              if (!match) return h;
              const measuredPing = typeof match.ping === 'number' ? match.ping : h.ping;
              const nextMac = isValidUniqueMac(String(match.mac || '')) ? match.mac : h.mac;
              return {
                ...h,
                isOnline: true,
                name: h.name || match.name,
                mac: nextMac,
                ping: measuredPing,
                lastSeen: 'Active (LAN scan)',
              };
            });

            const newDiscovered: HostDevice[] = [];
            data.hosts.forEach((dh: any) => {
              const macUpper = String(dh.mac || '').toUpperCase();
              const validMac = isValidUniqueMac(macUpper);
              if (!existingIps.has(dh.ip) && (!validMac || !existingMacs.has(macUpper))) {
                newDiscovered.push({
                  id: dh.id,
                  name: dh.name,
                  ip: dh.ip,
                  mac: dh.mac,
                  os: dh.os === 'linux' ? 'linux' : 'windows',
                  tags: ['LAN', 'Discovered'],
                  isOnline: true,
                  ping: typeof dh.ping === 'number' ? dh.ping : undefined,
                  latencyHistory: [],
                  lastSeen: 'Discovered on LAN',
                  cpuUsage: 0,
                  ramUsage: 0,
                  persistentInstructions: [],
                  sessionInstructions: [],
                });
              }
            });

            if (newDiscovered.length > 0 && useUIStore.getState().isSystemStateAlerts) {
              logStore.addLog(
                'SYSTEM_MDNS',
                'NETWORK',
                'success',
                `Открити ${newDiscovered.length} нови устройства на подмрежата!`
              );
            }
            const nextHosts = [...updatedPrev, ...newDiscovered];
            return {
              hosts: nextHosts,
              hostsById: buildHostsById(nextHosts),
              selectedTarget: resolveNextSelectedTarget(nextHosts, state.selectedTarget),
            };
          });
        }
        if (useUIStore.getState().isSystemStateAlerts) {
          logStore.addLog('SYSTEM_MDNS', 'NETWORK', 'success', 'Сканирането завърши успешно.');
        }
      } else {
        logStore.addLog('SYSTEM_MDNS', 'NETWORK', 'warn', `Сканирането на мрежата върна статус HTTP ${res.status}.`);
      }
    } catch (err) {
      console.warn('Network scan API error, fallback to mDNS discovery', err);
      logStore.addLog('SYSTEM_MDNS', 'NETWORK', 'warn', 'Грешка при сканиране на локалната подмрежа.');
    } finally {
      set({ isScanning: false });
    }
  },

  sendWolPacket: async (
    payload,
    deviceId,
    source = 'manual',
    customDeviceName,
    skipConfirm = false
  ) => {
    const matchedHost = get().hosts.find(
      (h) => h.id === deviceId || h.mac?.toUpperCase() === payload.mac?.toUpperCase()
    );
    const resolvedDeviceName =
      customDeviceName ||
      matchedHost?.name ||
      (deviceId && deviceId !== 'CUSTOM' && deviceId !== 'CUSTOM-MAC'
        ? deviceId
        : `Custom NIC (${payload.mac})`);

    if (
      source === 'manual' &&
      !skipConfirm &&
      useUIStore.getState().isCommandConfirmations &&
      typeof window !== 'undefined' &&
      typeof window.confirm === 'function'
    ) {
      const lang = useUIStore.getState().language;
      const confirmed = window.confirm(
        lang === 'bg'
          ? `Потвърдете изпращане на Wake-on-LAN (Magic Packet) към ${resolvedDeviceName} (${payload.mac})?`
          : `Confirm sending Wake-on-LAN (Magic Packet) to ${resolvedDeviceName} (${payload.mac})?`
      );
      if (!confirmed) {
        return false;
      }
    }

    const bcast = payload.broadcastIp || '255.255.255.255';
    const port = payload.port || 9;
    const bytesCount = payload.bytesCount || 102;
    const cleanMac = String(payload.mac || '').replace(/[^a-fA-F0-9]/g, '');

    const startTime = Date.now();
    let dispatchSucceeded = true;
    let failureMessage = '';

    if (cleanMac.length !== 12) {
      dispatchSucceeded = false;
      failureMessage = 'Invalid MAC address (expected 12 hex characters)';
    } else {
      try {
        const res = await fetch('/api/wol', {
          method: 'POST',
          credentials: 'include',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            mac: payload.mac,
            broadcastIp: bcast,
            port,
            ...(payload.secureOn ? { secureOn: payload.secureOn } : {}),
          }),
        });
        if (!res.ok) {
          const errData = await res.json().catch(() => ({}));
          dispatchSucceeded = false;
          failureMessage = errData.error || `HTTP ${res.status} UDP socket rejection`;
        }
      } catch (err: any) {
        console.error('Real WoL dispatch error:', err);
        dispatchSucceeded = false;
        failureMessage = err?.message || 'UDP broadcast socket unreachable';
      }
    }

    if (dispatchSucceeded) {
      logStore.addLog(
        'WOL_ENGINE',
        deviceId,
        'packet',
        `Изпратен Magic Packet (${bytesCount} байта) към ${resolvedDeviceName} (${payload.mac})`
      );
    }

    const latencyMs = Math.max(1, Date.now() - startTime);

    if (dispatchSucceeded) {
      wolHistoryStore.addEntry({
        deviceId: matchedHost?.id || deviceId || 'CUSTOM-MAC',
        deviceName: resolvedDeviceName,
        mac: payload.mac,
        broadcastIp: bcast,
        port,
        bytesCount,
        status: 'success',
        source,
        latencyMs,
        details: `UDP ${bytesCount}-byte Magic Packet broadcast delivered to ${bcast}:${port} (${latencyMs}ms).`,
        detailsBg: `Изпратен ${bytesCount}-байтов UDP Magic Packet към ${bcast}:${port} (${latencyMs}ms).`,
      });

      set((state) => {
        let changed = false;
        let nextHostsById: Record<string, HostDevice> | null = null;
        const nextHosts = state.hosts.map((h) => {
          if (h.id === deviceId || h.mac?.toUpperCase() === payload.mac?.toUpperCase()) {
            changed = true;
            const updated = { ...h, lastSeen: 'Magic Packet sent (Waking...)' };
            if (!nextHostsById) nextHostsById = { ...state.hostsById };
            nextHostsById[updated.id] = updated;
            return updated;
          }
          return h;
        });
        return changed
          ? { hosts: nextHosts, hostsById: nextHostsById ?? state.hostsById }
          : state;
      });
    } else {
      wolHistoryStore.addEntry({
        deviceId: matchedHost?.id || deviceId || 'CUSTOM-MAC',
        deviceName: resolvedDeviceName,
        mac: payload.mac,
        broadcastIp: bcast,
        port,
        bytesCount,
        status: 'failed',
        source,
        latencyMs,
        details: `Dispatch failed on ${bcast}:${port} — ${failureMessage}`,
        detailsBg: `Неуспешно изпращане към ${bcast}:${port} — ${failureMessage}`,
      });
      logStore.addLog(
        'WOL_ENGINE',
        deviceId,
        'error',
        `Грешка при изпращане на Magic Packet към ${resolvedDeviceName}: ${failureMessage}`
      );
    }

    return dispatchSucceeded;
  },

  triggerSchedule: (scheduleId) => {
    const state = get();
    const sched = state.wolSchedules.find((s) => s.id === scheduleId);
    if (!sched) return;
    const targets = resolveScheduleTargets(sched, state.hosts);
    targets.forEach((t) => {
      try {
        const p = generateMagicPacket(t.mac, sched.broadcastIp, sched.port);
        void get().sendWolPacket(p, t.id, 'schedule', t.name);
      } catch (err: any) {
        wolHistoryStore.addEntry({
          deviceId: t.id,
          deviceName: t.name,
          mac: t.mac,
          broadcastIp: sched.broadcastIp,
          port: sched.port,
          bytesCount: 102,
          status: 'failed',
          source: 'schedule',
          details: `Schedule "${sched.name}" failed: ${err?.message || 'Invalid target MAC address'}`,
          detailsBg: `Графикът „${sched.name}“ се провали: ${err?.message || 'Невалиден MAC адрес'}`,
        });
      }
    });
  },

  updateSchedules: (schedules) => {
    saveWolSchedules(schedules);
    set({
      wolSchedules: schedules,
      activeWolSchedulesCount: schedules.filter((s) => s.enabled).length,
    });
    if (typeof window !== 'undefined' && typeof fetch === 'function') {
      const hosts = get().hosts;
      const enriched = schedules.map((sched) => {
        const targets = resolveScheduleTargets(sched, hosts);
        return {
          ...sched,
          targetMacs: targets.map((t) => t.mac).filter(Boolean),
        };
      });
      fetch('/api/wol/schedules', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ schedules: enriched }),
      })
        .then((res) => {
          backendScheduleSyncOk = res.ok;
        })
        .catch(() => {
          backendScheduleSyncOk = false;
        });
    }
  },

  updateHostInstructions: (hostId, type, instructions) =>
    set((state) => {
      let changed = false;
      let nextHostsById: Record<string, HostDevice> | null = null;
      const nextHosts = state.hosts.map((h) => {
        if (h.id !== hostId) return h;
        changed = true;
        const updated = {
          ...h,
          [type === 'persistent' ? 'persistentInstructions' : 'sessionInstructions']: instructions,
        };
        if (!nextHostsById) nextHostsById = { ...state.hostsById };
        nextHostsById[updated.id] = updated;
        return updated;
      });
      return changed
        ? { hosts: nextHosts, hostsById: nextHostsById ?? state.hostsById }
        : state;
    }),

  addCustomHost: (newHost) => {
    set((state) => {
      const existsIdx = state.hosts.findIndex((h) => h.id === newHost.id);
      let nextHosts: HostDevice[];
      if (existsIdx !== -1) {
        nextHosts = [...state.hosts];
        nextHosts[existsIdx] = { ...state.hosts[existsIdx], ...newHost };
      } else {
        nextHosts = [newHost, ...state.hosts];
      }
      return {
        hosts: nextHosts,
        hostsById: buildHostsById(nextHosts),
        selectedTarget: newHost.id,
      };
    });
    logStore.addLog(
      'SYSTEM_MDNS',
      newHost.id,
      'success',
      `Добавен нов хост към флота: ${newHost.name} (${newHost.ip})`
    );
  },

  editHost: (updatedHost, previousId) => {
    const matchId = previousId || updatedHost.id;
    set((state) => {
      const nextHosts = state.hosts.map((h) => (h.id === matchId ? { ...h, ...updatedHost } : h));
      const nextTarget = state.selectedTarget === matchId ? updatedHost.id : state.selectedTarget;
      return {
        hosts: nextHosts,
        hostsById: buildHostsById(nextHosts),
        selectedTarget: resolveNextSelectedTarget(nextHosts, nextTarget),
      };
    });
    logStore.addLog(
      'SYSTEM_MDNS',
      updatedHost.id,
      'info',
      `Обновена конфигурация на хост: ${updatedHost.name} (${updatedHost.ip})`
    );
  },

  deleteHost: (hostId) => {
    set((state) => {
      const nextHosts = state.hosts.filter((h) => h.id !== hostId);
      return {
        hosts: nextHosts,
        hostsById: buildHostsById(nextHosts),
        selectedTarget: resolveNextSelectedTarget(nextHosts, state.selectedTarget),
      };
    });
    logStore.addLog('SYSTEM_MDNS', hostId, 'warn', `Хост ${hostId} беше премахнат от флота.`);
  },
}));

/**
 * Starts headless fleet persistence, backend WoL schedule hydration, and fallback schedule timer
 * without subscribing any React component to 1 Hz telemetry ticks.
 */
export function initFleetLifecycle(): () => void {
  if (typeof window === 'undefined') return () => {};

  let cancelled = false;
  let persistTimer: ReturnType<typeof setTimeout> | null = null;
  let persistDirty = false;

  if (typeof fetch === 'function') {
    fetch('/api/wol/schedules', { credentials: 'include' })
      .then((res) => {
        if (res.ok) backendScheduleSyncOk = true;
        return res.ok ? res.json() : null;
      })
      .then((data) => {
        if (!cancelled && data && Array.isArray(data.schedules) && data.schedules.length > 0) {
          saveWolSchedules(data.schedules);
          useFleetStore.setState({
            wolSchedules: data.schedules,
            activeWolSchedulesCount: data.schedules.filter((s: WolSchedule) => s.enabled).length,
          });
        }
      })
      .catch(() => {});
  }

  let prevHosts = useFleetStore.getState().hosts;
  const unsubHosts = useFleetStore.subscribe((state) => {
    if (state.hosts === prevHosts) return;
    prevHosts = state.hosts;
    persistDirty = true;
    if (persistTimer) clearTimeout(persistTimer);
    persistTimer = setTimeout(() => {
      persistTimer = null;
      persistDirty = false;
      try {
        writeStorage(STORAGE_KEY, JSON.stringify(useFleetStore.getState().hosts));
      } catch (e) {
        console.error('Failed to persist hosts state:', e);
      }
    }, 400);
  });

  const flushHosts = () => {
    if (!persistDirty) return;
    persistDirty = false;
    if (persistTimer) {
      clearTimeout(persistTimer);
      persistTimer = null;
    }
    try {
      writeStorage(STORAGE_KEY, JSON.stringify(useFleetStore.getState().hosts));
    } catch {
      // ignore storage failures on unload
    }
  };

  window.addEventListener('beforeunload', flushHosts);
  window.addEventListener('pagehide', flushHosts);

  const checkSchedules = () => {
    if (backendScheduleSyncOk) return;
    const activeSchedules = useFleetStore.getState().wolSchedules;
    if (activeSchedules.length === 0) return;
    const now = new Date();
    const hhmm = `${String(now.getHours()).padStart(2, '0')}:${String(now.getMinutes()).padStart(2, '0')}`;
    const dayNames = ['sun', 'mon', 'tue', 'wed', 'thu', 'fri', 'sat'] as const;
    const dayToken = dayNames[now.getDay()];
    const dateKey = `${now.toDateString()}-${hhmm}`;

    if (lastTriggeredSchedule.size > 100) {
      lastTriggeredSchedule.clear();
    }

    for (const sched of activeSchedules) {
      if (!sched.enabled) continue;
      if (sched.time !== hhmm) continue;
      const days = sched.days || [];
      const matchesDay = days.length === 0 || days.includes(dayToken);
      if (!matchesDay) continue;
      if (lastTriggeredSchedule.get(sched.id) === dateKey) continue;
      lastTriggeredSchedule.set(sched.id, dateKey);
      useFleetStore.getState().triggerSchedule(sched.id);
    }
  };
  const schedTimer = setInterval(checkSchedules, 20000);

  return () => {
    cancelled = true;
    unsubHosts();
    flushHosts();
    clearInterval(schedTimer);
    window.removeEventListener('beforeunload', flushHosts);
    window.removeEventListener('pagehide', flushHosts);
  };
}
