import React, { Suspense, useCallback, useMemo } from 'react';
import { useUIStore } from '../../store/uiStore';
import { useFleetStore } from '../../store/fleetStore';
import {
  useWorkerStore,
  addHostAndSync,
  selectHostForTerminalAndSync,
  viewHostScreenAndConnect,
} from '../../store/workerStore';
import { useTranslation } from '../../i18n/useTranslation';
import { buildHostWsUri, pairHostWithPin, saveAuthToken } from '../../services/securityService';
import { generateMagicPacket } from '../../services/wolService';
import { HostDevice } from '../../types';

const WolModal = React.lazy(() => import('./WolModal').then((m) => ({ default: m.WolModal })));
const ScreenViewerModal = React.lazy(() =>
  import('./ScreenViewerModal').then((m) => ({ default: m.ScreenViewerModal }))
);
const BottomSheet = React.lazy(() =>
  import('../ui/BottomSheet').then((m) => ({ default: m.BottomSheet }))
);
const MemoryManager = React.lazy(() =>
  import('../settings/MemoryManager').then((m) => ({ default: m.MemoryManager }))
);
const CodeExportModal = React.lazy(() =>
  import('./CodeExportModal').then((m) => ({ default: m.CodeExportModal }))
);
const WsConfigModal = React.lazy(() =>
  import('./WsConfigModal').then((m) => ({ default: m.WsConfigModal }))
);
const SystemUpdateModal = React.lazy(() =>
  import('./SystemUpdateModal').then((m) => ({ default: m.SystemUpdateModal }))
);
const HostDetailsModal = React.lazy(() =>
  import('./HostDetailsModal').then((m) => ({ default: m.HostDetailsModal }))
);
const AddHostModal = React.lazy(() =>
  import('./AddHostModal').then((m) => ({ default: m.AddHostModal }))
);
const PcDaemonGuiModal = React.lazy(() =>
  import('./PcDaemonGuiModal').then((m) => ({ default: m.PcDaemonGuiModal }))
);
const QuickSetupModal = React.lazy(() =>
  import('./QuickSetupModal').then((m) => ({ default: m.QuickSetupModal }))
);
const KeyboardShortcutsModal = React.lazy(() =>
  import('./KeyboardShortcutsModal').then((m) => ({ default: m.KeyboardShortcutsModal }))
);
const OnboardingModal = React.lazy(() =>
  import('./OnboardingModal').then((m) => ({ default: m.OnboardingModal }))
);

interface ModalManagerProps {
  onToast?: (msg: string) => void;
}

const HostDetailsModalLeaf: React.FC<{ payload: any; onClose: () => void }> = ({ payload, onClose }) => {
  const payloadHost = payload && typeof payload === 'object' && 'id' in payload ? (payload as HostDevice) : null;
  const hostId = payloadHost?.id ?? '';
  const liveHost = useFleetStore((s) => (hostId ? s.hostsById[hostId] : undefined));
  const hostForDetails = liveHost || payloadHost;
  const quarantinedHosts = useWorkerStore((s) => s.quarantinedHosts);
  const circuitTrippedHosts = useWorkerStore((s) => s.circuitTrippedHosts);

  return (
    <HostDetailsModal
      isOpen={true}
      onClose={onClose}
      host={hostForDetails}
      isQuarantined={hostForDetails ? quarantinedHosts.includes(hostForDetails.id) : false}
      onToggleQuarantine={useWorkerStore.getState().toggleQuarantine}
      isCircuitTripped={hostForDetails ? circuitTrippedHosts.includes(hostForDetails.id) : false}
      onResetCircuit={useWorkerStore.getState().resetHostCircuit}
      onSelectForTerminal={selectHostForTerminalAndSync}
      onViewScreen={viewHostScreenAndConnect}
      onSendWol={(h) => {
        try {
          const packet = generateMagicPacket(h.mac, '255.255.255.255', 9);
          void useFleetStore.getState().sendWolPacket(packet, h.id);
        } catch {
          useUIStore.getState().openModal('wol', h);
        }
      }}
      onEditHost={(h) => useUIStore.getState().openModal('addHost', h)}
      onDeleteHost={useFleetStore.getState().deleteHost}
    />
  );
};

const WolModalLeaf: React.FC<{ payload: any; onClose: () => void }> = ({ payload, onClose }) => {
  const hosts = useFleetStore((s) => s.hosts);
  const wolSchedules = useFleetStore((s) => s.wolSchedules);
  const rawWolDevice =
    payload?.device || (payload && typeof payload === 'object' && 'id' in payload ? payload : null);
  const wolDevice = rawWolDevice
    ? hosts.find((h) => h.id === rawWolDevice.id) || rawWolDevice
    : null;

  return (
    <WolModal
      isOpen={true}
      onClose={onClose}
      device={wolDevice}
      hosts={hosts}
      onSendPacket={useFleetStore.getState().sendWolPacket}
      onTriggerSchedule={(s) => useFleetStore.getState().triggerSchedule(s.id)}
      schedules={wolSchedules}
      onUpdateSchedules={useFleetStore.getState().updateSchedules}
      initialTab={payload?.tab || (wolDevice ? 'direct' : 'schedules')}
    />
  );
};

/**
 * Subscribes only to static/rarely-changing host fields (id/name/ip/port/os/isOnline)
 * so 1 Hz telemetry (CPU/RAM/ping) & 2.5s heartbeat ticks NEVER re-render ScreenViewerModal.
 */
const ScreenModalLeaf: React.FC<{ payload: any; onClose: () => void }> = ({ payload, onClose }) => {
  const payloadHost = payload && typeof payload === 'object' && 'id' in payload ? (payload as HostDevice) : null;
  const deviceId = payloadHost?.id ?? '';

  const liveName = useFleetStore((s) => (deviceId ? s.hostsById[deviceId]?.name : undefined));
  const liveIp = useFleetStore((s) => (deviceId ? s.hostsById[deviceId]?.ip : undefined));
  const livePort = useFleetStore((s) => (deviceId ? s.hostsById[deviceId]?.port : undefined));
  const liveOs = useFleetStore((s) => (deviceId ? s.hostsById[deviceId]?.os : undefined));
  const liveIsOnline = useFleetStore((s) => (deviceId ? s.hostsById[deviceId]?.isOnline : undefined));

  const liveScreenDevice = useMemo<HostDevice | null>(() => {
    if (!payloadHost) return null;
    if (liveName === undefined && liveIp === undefined && liveIsOnline === undefined) {
      return payloadHost;
    }
    return {
      ...payloadHost,
      name: liveName ?? payloadHost.name,
      ip: liveIp ?? payloadHost.ip,
      port: livePort ?? payloadHost.port,
      os: liveOs ?? payloadHost.os,
      isOnline: liveIsOnline ?? payloadHost.isOnline,
    };
  }, [payloadHost, liveName, liveIp, livePort, liveOs, liveIsOnline]);

  const isConnected = useWorkerStore((s) => s.isConnected);
  const isConnecting = useWorkerStore((s) => s.isConnecting);
  const isReconnecting = useWorkerStore((s) => s.isReconnecting);
  const reconnectAttempt = useWorkerStore((s) => s.reconnectAttempt);
  const lastDisconnectMessage = useWorkerStore((s) => s.lastDisconnectMessage);
  const isCapturingScreen = useWorkerStore((s) => s.isCapturingScreen);
  const wsUrl = useWorkerStore((s) => s.wsUrl);
  const availableDisplays = useWorkerStore((s) => s.availableDisplays);
  const activeDisplayIndex = useWorkerStore((s) => s.activeDisplayIndex);
  const lastHostClipboard = useWorkerStore((s) => s.lastHostClipboard);
  const isVaultEncrypted = useWorkerStore((s) => s.isVaultEncrypted);

  const handleOpenConnection = useCallback(() => useUIStore.getState().openModal('wsConfig'), []);
  const handleSendWol = useCallback((dev: HostDevice) => {
    try {
      const wolPayload = generateMagicPacket(dev.mac);
      void useFleetStore.getState().sendWolPacket(wolPayload, dev.id, 'manual', dev.name);
    } catch {
      useUIStore.getState().openModal('wol', dev);
    }
  }, []);
  const handleRefreshFrame = useCallback(
    (dims?: { width: number; height: number }, silent?: boolean) => {
      if (deviceId) {
        useWorkerStore.getState().requestScreenRefresh(deviceId, dims, silent);
      }
    },
    [deviceId]
  );

  const workerActions = useWorkerStore.getState();

  return (
    <ScreenViewerModal
      isOpen={true}
      onClose={onClose}
      device={liveScreenDevice}
      isCapturing={isCapturingScreen}
      isConnected={isConnected}
      isConnecting={isConnecting}
      isReconnecting={isReconnecting}
      reconnectAttempt={reconnectAttempt}
      lastDisconnectMessage={lastDisconnectMessage}
      wsUrl={wsUrl}
      availableDisplays={availableDisplays}
      activeDisplayIndex={activeDisplayIndex}
      lastHostClipboard={lastHostClipboard}
      isVaultEncrypted={isVaultEncrypted}
      onConnectWs={workerActions.connect}
      onReconnectNow={workerActions.reconnectNow}
      onRetryH264={workerActions.retryH264}
      onSendWol={handleSendWol}
      onOpenConnection={handleOpenConnection}
      onRefreshFrame={handleRefreshFrame}
      onSendInputOpcode={workerActions.sendInputOpcode}
      onSendBinaryInput={workerActions.sendBinaryInput}
      onAttachOffscreenCanvas={workerActions.attachOffscreenCanvas}
      onDetachOffscreenCanvas={workerActions.detachOffscreenCanvas}
      onSendFrameAck={workerActions.sendFrameAckFromMain}
      onCaptureOffscreenSnapshot={workerActions.captureOffscreenSnapshot}
    />
  );
};

const WsConfigModalLeaf: React.FC<{ onClose: () => void }> = ({ onClose }) => {
  const wsUrl = useWorkerStore((s) => s.wsUrl);
  const isConnected = useWorkerStore((s) => s.isConnected);
  const isConnecting = useWorkerStore((s) => s.isConnecting);
  const heartbeatMetrics = useWorkerStore((s) => s.heartbeatMetrics);
  const heartbeatStatus = useWorkerStore((s) => s.heartbeatStatus);
  const latency = useWorkerStore((s) => s.latency);
  const workerActions = useWorkerStore.getState();

  return (
    <WsConfigModal
      isOpen={true}
      onClose={onClose}
      wsUrl={wsUrl}
      setWsUrl={workerActions.setWsUrl}
      isConnected={isConnected}
      isConnecting={isConnecting}
      onConnect={workerActions.connect}
      onDisconnect={workerActions.disconnect}
      heartbeatMetrics={heartbeatMetrics}
      heartbeatStatus={heartbeatStatus}
      heartbeatLatencyMs={latency}
    />
  );
};

const MemoryModalLeaf: React.FC<{ onClose: () => void; title: string; subtitle: string }> = ({
  onClose,
  title,
  subtitle,
}) => {
  const hosts = useFleetStore((s) => s.hosts);
  return (
    <BottomSheet isOpen={true} onClose={onClose} title={title} subtitle={subtitle}>
      <MemoryManager hosts={hosts} onUpdateInstructions={useFleetStore.getState().updateHostInstructions} />
    </BottomSheet>
  );
};

const QuickSetupModalLeaf: React.FC<{
  onClose: () => void;
  language: string;
  onToast?: (msg: string) => void;
}> = ({ onClose, language, onToast }) => {
  const isConnected = useWorkerStore((s) => s.isConnected);
  return (
    <QuickSetupModal
      isOpen={true}
      onClose={onClose}
      isConnected={isConnected}
      onAutoPairHost={(hostData) => {
        addHostAndSync({
          id: hostData.id,
          name: hostData.name,
          ip: hostData.ip,
          mac: hostData.mac,
          os: hostData.os,
          deviceType: 'pc',
          isOnline: false,
          lastSeen: 'Paired (awaiting handshake)',
          tags: ['Paired-PC', 'LAN-8765'],
        });
        const workerActions = useWorkerStore.getState();
        workerActions.setWsUrl(hostData.wsUri);
        if (hostData.pairingToken) {
          saveAuthToken(hostData.pairingToken, hostData.wsUri);
          workerActions.connect(hostData.wsUri);
        } else if (hostData.pairingPin) {
          void pairHostWithPin(hostData.wsUri, hostData.pairingPin).then((tok) => {
            if (tok) {
              workerActions.connect(hostData.wsUri);
              onToast?.(
                language === 'bg'
                  ? `✓ Сдвоен и свързан с ${hostData.name}`
                  : `✓ Paired & connected to ${hostData.name}`
              );
            } else {
              onToast?.(
                language === 'bg'
                  ? `Неуспешно PIN сдвояване с ${hostData.name}. Уверете се, че PC агентът работи.`
                  : `PIN pairing failed for ${hostData.name}. Check that the PC Host Agent is running.`
              );
            }
          });
        } else {
          workerActions.connect(hostData.wsUri);
        }
      }}
    />
  );
};

const OnboardingModalLeaf: React.FC<{
  onClose: () => void;
  language: string;
  onToast?: (msg: string) => void;
}> = ({ onClose, language, onToast }) => {
  const hosts = useFleetStore((s) => s.hosts);
  const isConnected = useWorkerStore((s) => s.isConnected);
  return (
    <OnboardingModal
      isOpen={true}
      onClose={onClose}
      hosts={hosts}
      isConnected={isConnected}
      onRescanMdns={useFleetStore.getState().scanMdns}
      onOpenQuickSetup={() => useUIStore.getState().openModal('quickSetup')}
      onOpenAiTab={() => useUIStore.getState().setActiveTab('chat')}
      onAutoPairHost={async ({ ip, port, pin, hostname }) => {
        const name = hostname?.trim() || `PC-${ip}`;
        const wsUri = buildHostWsUri(ip, port || 8765);
        const hostId = `host-${ip.replace(/[^a-zA-Z0-9]/g, '-')}`;
        addHostAndSync({
          id: hostId,
          name,
          ip,
          port: port || 8765,
          mac: '',
          os: 'windows',
          deviceType: 'pc',
          isOnline: false,
          lastSeen: 'Pairing...',
          tags: ['Guided-Pair'],
        });
        const workerActions = useWorkerStore.getState();
        workerActions.setWsUrl(wsUri);
        if (pin?.trim()) {
          const tok = await pairHostWithPin(wsUri, pin.trim());
          if (!tok) {
            throw new Error(
              language === 'bg'
                ? `PIN сдвояването с ${name} се провали — проверете PIN кода и агента.`
                : `PIN pairing failed for ${name} — double-check the 6-digit PIN and Host Agent.`
            );
          }
          workerActions.connect(wsUri);
          onToast?.(language === 'bg' ? `✓ Сдвоен с ${name}` : `✓ Paired with ${name}`);
        } else {
          workerActions.connect(wsUri);
        }
      }}
    />
  );
};

export const ModalManager: React.FC<ModalManagerProps> = ({ onToast }) => {
  const { language } = useTranslation();
  const activeModal = useUIStore((s) => s.activeModal);
  const payload = useUIStore((s) => s.modalPayload);
  const closeModal = useUIStore((s) => s.closeModal);

  return (
    <Suspense fallback={null}>
      {activeModal === 'hostDetails' && <HostDetailsModalLeaf payload={payload} onClose={closeModal} />}

      {activeModal === 'wol' && <WolModalLeaf payload={payload} onClose={closeModal} />}

      {activeModal === 'screen' && <ScreenModalLeaf payload={payload} onClose={closeModal} />}

      {activeModal === 'wsConfig' && <WsConfigModalLeaf onClose={closeModal} />}

      {activeModal === 'code' && <CodeExportModal isOpen={true} onClose={closeModal} />}

      {activeModal === 'update' && <SystemUpdateModal isOpen={true} onClose={closeModal} />}

      {activeModal === 'memory' && (
        <MemoryModalLeaf
          onClose={closeModal}
          title={language === 'bg' ? 'Системни правила и контекстна памет' : 'System Rules & Contextual Memory'}
          subtitle={
            language === 'bg'
              ? 'Постоянни правила и временна оперативна памет за всеки хост'
              : 'Persistent host rules & active session memory'
          }
        />
      )}

      {activeModal === 'addHost' && (
        <AddHostModal
          isOpen={true}
          onClose={closeModal}
          editingHost={payload && typeof payload === 'object' && 'id' in payload ? payload : null}
          onAddHost={(newHost, pairingPin) => {
            addHostAndSync(newHost);
            if (pairingPin && newHost?.ip) {
              const targetWs = buildHostWsUri(newHost.ip, newHost.port || 8765);
              const workerActions = useWorkerStore.getState();
              workerActions.setWsUrl(targetWs);
              void pairHostWithPin(targetWs, pairingPin).then((tok) => {
                if (tok) {
                  workerActions.connect(targetWs);
                  onToast?.(
                    language === 'bg'
                      ? `✓ Сдвоен и свързан с ${newHost.name}`
                      : `✓ Paired and connected to ${newHost.name}`
                  );
                } else {
                  onToast?.(
                    language === 'bg'
                      ? 'Хостът е добавен, но PIN сдвояването се провали.'
                      : 'Host added, but PIN pairing failed — verify the 6-digit PIN.'
                  );
                }
              });
            }
          }}
          onEditHost={useFleetStore.getState().editHost}
        />
      )}

      {activeModal === 'pcDaemonGui' && (
        <PcDaemonGuiModal
          isOpen={true}
          onClose={closeModal}
          onOpenCodeReleases={() => useUIStore.getState().openModal('code')}
        />
      )}

      {activeModal === 'quickSetup' && (
        <QuickSetupModalLeaf onClose={closeModal} language={language} onToast={onToast} />
      )}

      {activeModal === 'shortcuts' && <KeyboardShortcutsModal isOpen={true} onClose={closeModal} />}

      {activeModal === 'onboarding' && (
        <OnboardingModalLeaf onClose={closeModal} language={language} onToast={onToast} />
      )}
    </Suspense>
  );
};
