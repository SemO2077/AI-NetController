import { create } from 'zustand';
import type { StreamCodecCapabilities, StreamCodecName, StreamStats } from '../types';
import { publishOrDisposeBitmaps } from '../utils/streamStateMachine';

interface ScreenState {
  screenBase64: string | null;
  setScreenBase64: (url: string | null) => void;
}

const pendingRevokeTimers = new Map<string, ReturnType<typeof setTimeout>>();

function revokeBlobNow(url: string) {
  const existing = pendingRevokeTimers.get(url);
  if (existing) {
    clearTimeout(existing);
    pendingRevokeTimers.delete(url);
  }
  if (typeof URL !== 'undefined' && typeof URL.revokeObjectURL === 'function') {
    try {
      URL.revokeObjectURL(url);
    } catch {
      // ignore
    }
  }
}

function scheduleBlobRevoke(url: string | null) {
  if (
    url &&
    url.startsWith('blob:') &&
    typeof URL !== 'undefined' &&
    typeof URL.revokeObjectURL === 'function'
  ) {
    if (pendingRevokeTimers.has(url)) return;
    // Delay revocation slightly so in-flight <img> paints complete without ERR_FILE_NOT_FOUND
    const timer = setTimeout(() => {
      pendingRevokeTimers.delete(url);
      try {
        URL.revokeObjectURL(url);
      } catch {
        // ignore
      }
    }, 1000);
    pendingRevokeTimers.set(url, timer);
  }
}

export const useScreenStore = create<ScreenState>((set) => ({
  screenBase64: null,
  setScreenBase64: (url) =>
    set((state) => {
      if (state.screenBase64 && state.screenBase64 !== url) {
        scheduleBlobRevoke(state.screenBase64);
      }
      return { screenBase64: url };
    }),
}));

export interface ScreenFramePayload {
  buffer: ArrayBuffer | Uint8Array<ArrayBuffer>;
  seq: number;
  width: number;
  height: number;
  codec: StreamCodecName;
  mime: 'image/jpeg' | 'image/webp';
}

export interface ScreenTileTransfer {
  x: number;
  y: number;
  width: number;
  height: number;
  buffer: ArrayBuffer;
}

export interface ScreenTilesPayload {
  seq: number;
  width: number;
  height: number;
  codec: StreamCodecName;
  mime: 'image/jpeg' | 'image/webp';
  tiles: ScreenTileTransfer[];
}

export interface ScreenBitmapTileTransfer {
  x: number;
  y: number;
  width: number;
  height: number;
  bitmap: ImageBitmap;
}

export interface ScreenBitmapTilesPayload {
  seq: number;
  width: number;
  height: number;
  codec: StreamCodecName;
  tiles: ScreenBitmapTileTransfer[];
}

export interface ScreenBitmapPayload {
  bitmap: ImageBitmap;
  width: number;
  height: number;
  seq: number;
  codec: StreamCodecName;
}

// High-frequency off-React pub/sub channels (zero main-thread React churn)
let latestFrameBuffer: ArrayBuffer | Uint8Array<ArrayBuffer> | null = null;
let latestFrameMeta: Omit<ScreenFramePayload, 'buffer'> | null = null;
let screenViewerActive = false;

let latestStreamStats: StreamStats = {
  presentedFps: 0,
  droppedFrames: 0,
  decodeMs: 0,
  decryptMs: 0,
  p95JitterMs: 0,
  bitrateMbps: 0,
  activeCodec: 'none',
  width: 0,
  height: 0,
  lastFrameAtMs: 0,
};

let latestCodecCaps: StreamCodecCapabilities = {
  h264Supported: false,
  webpSupported: false,
  secureContext: typeof window !== 'undefined' ? Boolean(window.isSecureContext) : false,
};

const frameSubscribers = new Set<(bytes: ArrayBuffer | Uint8Array<ArrayBuffer>, meta?: Omit<ScreenFramePayload, 'buffer'>) => void>();
const tileSubscribers = new Set<(payload: ScreenTilesPayload) => void>();
const bitmapTileSubscribers = new Set<(payload: ScreenBitmapTilesPayload) => void>();
const bitmapSubscribers = new Set<(payload: ScreenBitmapPayload) => void>();
const statsSubscribers = new Set<(stats: StreamStats) => void>();
const dimsSubscribers = new Set<(dims: { width: number; height: number }) => void>();
const firstFrameSubscribers = new Set<(info: { width: number; height: number; codec: StreamCodecName }) => void>();
const codecCapsSubscribers = new Set<(caps: StreamCodecCapabilities) => void>();

export function setScreenViewerActive(active: boolean): void {
  screenViewerActive = active;
}

export function isScreenViewerActive(): boolean {
  return screenViewerActive;
}

export function publishScreenFrame(
  bytes: ArrayBuffer | Uint8Array<ArrayBuffer>,
  meta?: Omit<ScreenFramePayload, 'buffer'>
): void {
  latestFrameBuffer = bytes;
  latestFrameMeta = meta ?? null;
  for (const listener of frameSubscribers) {
    try {
      listener(bytes, meta);
    } catch {
      // ignore subscriber failure
    }
  }
}

export function subscribeScreenFrames(
  listener: (bytes: ArrayBuffer | Uint8Array<ArrayBuffer>, meta?: Omit<ScreenFramePayload, 'buffer'>) => void
): () => void {
  frameSubscribers.add(listener);
  return () => {
    frameSubscribers.delete(listener);
  };
}

export function getLatestScreenFrame(): ArrayBuffer | Uint8Array<ArrayBuffer> | null {
  return latestFrameBuffer;
}

export function getLatestScreenFrameMeta(): Omit<ScreenFramePayload, 'buffer'> | null {
  return latestFrameMeta;
}

export function publishScreenTiles(payload: ScreenTilesPayload): void {
  for (const listener of tileSubscribers) {
    try {
      listener(payload);
    } catch {
      // ignore
    }
  }
}

export function subscribeScreenTiles(listener: (payload: ScreenTilesPayload) => void): () => void {
  tileSubscribers.add(listener);
  return () => {
    tileSubscribers.delete(listener);
  };
}

export function publishScreenBitmapTiles(payload: ScreenBitmapTilesPayload): void {
  const bitmaps = payload.tiles.map((t) => t.bitmap);
  publishOrDisposeBitmaps(bitmapTileSubscribers.size, bitmaps, () => {
    for (const listener of bitmapTileSubscribers) {
      try {
        listener(payload);
      } catch {
        // ignore
      }
    }
  });
}

export function subscribeScreenBitmapTiles(listener: (payload: ScreenBitmapTilesPayload) => void): () => void {
  bitmapTileSubscribers.add(listener);
  return () => {
    bitmapTileSubscribers.delete(listener);
  };
}

export function publishScreenBitmap(payload: ScreenBitmapPayload): void {
  publishOrDisposeBitmaps(bitmapSubscribers.size, [payload.bitmap], () => {
    for (const listener of bitmapSubscribers) {
      try {
        listener(payload);
      } catch {
        // ignore
      }
    }
  });
}

export function subscribeScreenBitmaps(listener: (payload: ScreenBitmapPayload) => void): () => void {
  bitmapSubscribers.add(listener);
  return () => {
    bitmapSubscribers.delete(listener);
  };
}

export function publishStreamStats(stats: StreamStats): void {
  latestStreamStats = stats;
  for (const listener of statsSubscribers) {
    try {
      listener(stats);
    } catch {
      // ignore
    }
  }
}

export function subscribeStreamStats(listener: (stats: StreamStats) => void): () => void {
  statsSubscribers.add(listener);
  return () => {
    statsSubscribers.delete(listener);
  };
}

export function getLatestStreamStats(): StreamStats {
  return latestStreamStats;
}

export function publishStreamDimensions(width: number, height: number): void {
  for (const listener of dimsSubscribers) {
    try {
      listener({ width, height });
    } catch {
      // ignore
    }
  }
}

export function subscribeStreamDimensions(
  listener: (dims: { width: number; height: number }) => void
): () => void {
  dimsSubscribers.add(listener);
  return () => {
    dimsSubscribers.delete(listener);
  };
}

export function publishFirstFrameReady(width: number, height: number, codec: StreamCodecName): void {
  for (const listener of firstFrameSubscribers) {
    try {
      listener({ width, height, codec });
    } catch {
      // ignore
    }
  }
}

export function subscribeFirstFrameReady(
  listener: (info: { width: number; height: number; codec: StreamCodecName }) => void
): () => void {
  firstFrameSubscribers.add(listener);
  return () => {
    firstFrameSubscribers.delete(listener);
  };
}

export function publishCodecCaps(caps: StreamCodecCapabilities): void {
  latestCodecCaps = caps;
  for (const listener of codecCapsSubscribers) {
    try {
      listener(caps);
    } catch {
      // ignore
    }
  }
}

export function subscribeCodecCaps(listener: (caps: StreamCodecCapabilities) => void): () => void {
  codecCapsSubscribers.add(listener);
  return () => {
    codecCapsSubscribers.delete(listener);
  };
}

export function getLatestCodecCaps(): StreamCodecCapabilities {
  return latestCodecCaps;
}

export function clearScreenFrames(): void {
  latestFrameBuffer = null;
  latestFrameMeta = null;
  latestStreamStats = {
    presentedFps: 0,
    droppedFrames: 0,
    decodeMs: 0,
    decryptMs: 0,
    p95JitterMs: 0,
    bitrateMbps: 0,
    activeCodec: 'none',
    width: 0,
    height: 0,
    lastFrameAtMs: 0,
  };
  const current = useScreenStore.getState().screenBase64;
  useScreenStore.getState().setScreenBase64(null);
  if (current && current.startsWith('blob:')) {
    revokeBlobNow(current);
  }
  for (const url of Array.from(pendingRevokeTimers.keys())) {
    revokeBlobNow(url);
  }
}
