/**
 * AI NetController Network Worker (Off-Main-Thread WebSocket, Crypto, Decode & Canvas Engine)
 * - Zero-copy binary framing (0xC5 0x71 magic bytes) via Transferable ArrayBuffers & OffscreenCanvas
 * - Protocol v2 Frame Metadata Envelope (0x10), Dirty-Rect Tile Compositing, & 12B OP_FRAME_ACK (0x0E)
 * - WebCodecs H.264 Hardware VideoDecoder (in [SecureContext]) with seamless WebP/JPEG fallback
 * - Bounded PacketReassembler (32 sessions, 32 MiB cap, 5s TTL) for fragmented frames
 * - Mutual ECDH + ChaCha20-Poly1305 AEAD Vault (RFC 6479 128-bit replay guard)
 * - Resilient background reconnect + activity-aware heartbeat liveness + 1 Hz stream telemetry
 */

import {
  HEADER_SIZE,
  MAX_PAYLOAD_SIZE,
  Opcode,
  FLAG_IS_FRAGMENTED,
  FLAG_FRAME_META,
  FRAME_CODEC_JPEG,
  FRAME_CODEC_WEBP,
  FRAME_CODEC_H264_ANNEXB,
  FRAME_CODEC_HEVC_ANNEXB,
  FRAME_FLAG_KEYFRAME,
  FRAME_FLAG_DIRTY_RECTS,
  packFrame,
  parseValidatedFrame,
  parseFrameEnvelope,
  parseDirtyRectTiles,
  packFrameAckV2,
  PacketReassembler,
  FrameEnvelope,
  DirtyRectTile,
} from '../utils/binaryFramer';
import { WebCryptoVault, hmacSha256 } from '../utils/cryptoVault';
import { extractAvcCodecFromAnnexB } from '../utils/h264AnnexB';
import { resolveH264ChunkTimestampUs, transferVideoFrameToBitmap } from '../utils/h264FrameHandler';
import {
  FallbackDecodeQueue,
  H264FailureTracker,
  ImageDecoderFailureTracker,
  computeAdvertisedCodecs,
  needsH264Reconfigure,
  nextMonotonicSeq,
  resolveH264TargetCodec,
  safeCloseDrawable,
  shouldDropH264Delta,
} from '../utils/streamStateMachine';
import { APP_VERSION } from '../constants/version';
import type { StreamCodecName } from '../types';

const PING_PAYLOAD = new Uint8Array([0x50, 0x49, 0x4e, 0x47]); // "PING"
const UTF8_ENCODER = new TextEncoder();
const UTF8_DECODER = new TextDecoder();

let socket: WebSocket | null = null;
let currentUrl = 'ws://localhost:8765';
let currentToken = '';
let autoReconnectEnabled = false;
let reconnectTimer: ReturnType<typeof setTimeout> | null = null;
let reconnectAttempts = 0;
const FAST_RECONNECT_ATTEMPTS = 8;
const SLOW_BACKGROUND_RETRY_MS = 30000;

let heartbeatInterval: ReturnType<typeof setInterval> | null = null;
let pongTimeoutTimer: ReturnType<typeof setTimeout> | null = null;
let connectionWatchdog: ReturnType<typeof setTimeout> | null = null;
let authHandshakeTimer: ReturnType<typeof setTimeout> | null = null;
let streamStatsInterval: ReturnType<typeof setInterval> | null = null;

let lastPingTime = 0;
let lastInboundActivityAt = 0;
let missedPings = 0;
let sessionAuthenticated = false;
let authChallengeResponded = false;
let authRejected = false;
let sessionVault: WebCryptoVault | null = null;
let vaultHandshakePending = false;
let vaultEstablished = false;
const pendingPings = new Map<number, number>();

let outboundSeq = 0;

// Bounded fragment reassembler (32 sessions, 32 MiB cap, 5s TTL)
const packetReassembler = new PacketReassembler(32, 32 * 1024 * 1024, 5000);

// Fixed-capacity Float64Array circular latency buffer
const LATENCY_CAPACITY = 20;
const latencyRing = new Float64Array(LATENCY_CAPACITY);
let latencyHead = 0;
let latencyCount = 0;
let lastRttSample = 0;
let jitter = 0.8;

// Outbound message queue for transient disconnection resilience
type OutboundQueueItem =
  | { type: 'json'; payload: Record<string, unknown> }
  | { type: 'binary'; payload: ArrayBuffer }
  | { type: 'opcode'; opcode: number; payload: Uint8Array };
const outboundQueue: OutboundQueueItem[] = [];
const MAX_QUEUE_SIZE = 10;

// =====================================================================
// OffscreenCanvas + Dirty-Rect + WebCodecs H.264 Stream Engine State
// =====================================================================
let workerCanvas: OffscreenCanvas | null = null;
let workerCtx: OffscreenCanvasRenderingContext2D | null = null;
let canvasWidth = 0;
let canvasHeight = 0;
let baseImageReady = false;
let isStreamRequested = false;
let lastKeyframeSyncAt = 0;
let lastFullImageBytes: Uint8Array | null = null;
let lastFullImageMime: 'image/jpeg' | 'image/webp' = 'image/jpeg';

interface QueuedImageFrame {
  seq: number;
  width: number;
  height: number;
  mime: 'image/jpeg' | 'image/webp';
  codec: StreamCodecName;
  fullBytes: Uint8Array | null;
  tiles: DirtyRectTile[] | null;
}

const imageQueue: QueuedImageFrame[] = [];
let imageDecoding = false;

// Serialized non-OffscreenCanvas fallback queue (latest-frame-wins depth 1 for full frames, FIFO cap 3 for tiles)
const fallbackQueue = new FallbackDecodeQueue<QueuedImageFrame, QueuedImageFrame>(3);
let fallbackDecoding = false;

// Worker OffscreenCanvas rAF presentation pacing state (latest decoded frame wins per vblank)
let pendingPresentDrawable: {
  drawable: ImageDrawable;
  width: number;
  height: number;
  codec: StreamCodecName;
  decodeUs: number;
} | null = null;
let presentRafId: number | null = null;
let lastCachedSnapshotFrame: ImageBitmap | null = null;
let lastCachedSnapshotWidth = 0;
let lastCachedSnapshotHeight = 0;
let activeDecodeErrors = 0;

// WebCodecs VideoDecoder (Phase 3: [SecureContext] H.264 Annex-B)
let h264Supported = false;
let supportedAvcCodec: string | null = null;
let h264FallbackTriggered = false;
const h264FailureTracker = new H264FailureTracker(3);
const imageDecoderTracker = new ImageDecoderFailureTracker(3);
let videoDecoder: VideoDecoder | null = null;
let videoDecoderCodecConfigured: string | null = null;
let videoDecoderWidth = 0;
let videoDecoderHeight = 0;
let h264OutputCount = 0;
let h264ChunksFedSinceOutput = 0;
let h264FirstChunkAtMs = 0;
let needsH264Keyframe = true;
let lastH264TsUs = 0;
const pendingH264Meta = new Map<number, { seq: number; startedMs: number }>();

// Live stream telemetry (posted at 1 Hz while streaming)
let presentedFramesWindow = 0;
let droppedFramesTotal = 0;
let droppedDelta = 0;
let bytesWindow = 0;
let statsWindowStartMs = 0;
let decodeMsEwma = 0;
let decryptMsEwma = 0;
let activeCodec: StreamCodecName = 'none';
let lastFrameAtMs = 0;
let firstFrameNotified = false;
let lastFrameArrivalMs = 0;
let prevFrameIntervalMs = 0;
const JITTER_RING_CAP = 60;
const frameJitterRing = new Float64Array(JITTER_RING_CAP);
let frameJitterHead = 0;
let frameJitterCount = 0;

function resetStreamMetrics() {
  presentedFramesWindow = 0;
  droppedFramesTotal = 0;
  droppedDelta = 0;
  bytesWindow = 0;
  statsWindowStartMs = performance.now();
  decodeMsEwma = 0;
  decryptMsEwma = 0;
  activeCodec = 'none';
  lastFrameAtMs = 0;
  firstFrameNotified = false;
  lastFrameArrivalMs = 0;
  prevFrameIntervalMs = 0;
  frameJitterHead = 0;
  frameJitterCount = 0;
}

function resetVideoDecoder() {
  if (videoDecoder) {
    try {
      if (videoDecoder.state !== 'closed') {
        videoDecoder.close();
      }
    } catch {
      // ignore close errors
    }
    videoDecoder = null;
  }
  videoDecoderCodecConfigured = null;
  videoDecoderWidth = 0;
  videoDecoderHeight = 0;
  h264OutputCount = 0;
  h264ChunksFedSinceOutput = 0;
  h264FirstChunkAtMs = 0;
  needsH264Keyframe = true;
  lastH264TsUs = 0;
  pendingH264Meta.clear();
}

function clearPendingPresentation() {
  if (presentRafId !== null && typeof cancelAnimationFrame === 'function') {
    cancelAnimationFrame(presentRafId);
    presentRafId = null;
  }
  if (pendingPresentDrawable) {
    safeCloseDrawable(pendingPresentDrawable.drawable);
    pendingPresentDrawable = null;
  }
}

function clearCachedSnapshot() {
  if (lastCachedSnapshotFrame) {
    safeCloseDrawable(lastCachedSnapshotFrame);
    lastCachedSnapshotFrame = null;
  }
  lastCachedSnapshotWidth = 0;
  lastCachedSnapshotHeight = 0;
}

function scheduleWorkerPresent(
  drawable: ImageDrawable,
  width: number,
  height: number,
  codec: StreamCodecName,
  decodeUs: number
) {
  if (!workerCanvas || !workerCtx) {
    safeCloseDrawable(drawable);
    return;
  }
  const paintNow = (d: ImageDrawable, w: number, h: number, c: StreamCodecName, us: number) => {
    try {
      if (!workerCanvas || !workerCtx) return;
      ensureWorkerCanvasSize(w, h);
      workerCtx.drawImage(d, 0, 0, w, h);
      baseImageReady = true;
      activeDecodeErrors = 0;
      recordDecodeCompletion(us, c, w, h);
    } finally {
      safeCloseDrawable(d);
    }
  };

  if (typeof requestAnimationFrame !== 'function') {
    paintNow(drawable, width, height, codec, decodeUs);
    return;
  }

  if (pendingPresentDrawable) {
    safeCloseDrawable(pendingPresentDrawable.drawable);
    droppedFramesTotal++;
    droppedDelta++;
  }
  pendingPresentDrawable = { drawable, width, height, codec, decodeUs };

  if (presentRafId !== null) return;
  presentRafId = requestAnimationFrame(() => {
    presentRafId = null;
    const next = pendingPresentDrawable;
    pendingPresentDrawable = null;
    if (!next) return;
    paintNow(next.drawable, next.width, next.height, next.codec, next.decodeUs);
  });
}

function resetStreamPipelineState(preserveSnapshot = false) {
  imageQueue.length = 0;
  imageDecoding = false;
  fallbackQueue.clear();
  fallbackDecoding = false;
  clearPendingPresentation();
  if (!preserveSnapshot) {
    clearCachedSnapshot();
    lastFullImageBytes = null;
  }
  baseImageReady = false;
  activeDecodeErrors = 0;
  resetVideoDecoder();
  resetStreamMetrics();
}

async function probeVideoDecoderSupport() {
  let detectedCodec: string | null = null;
  const secureCtx = typeof self !== 'undefined' && self.isSecureContext !== false;
  if (
    secureCtx &&
    !h264FallbackTriggered &&
    typeof VideoDecoder !== 'undefined' &&
    typeof EncodedVideoChunk !== 'undefined'
  ) {
    const candidates = ['avc1.424020', 'avc1.42E01F', 'avc1.42001E', 'avc1.4D401F', 'avc1.640028'];
    for (const codec of candidates) {
      try {
        const res = await VideoDecoder.isConfigSupported({
          codec,
          optimizeForLatency: true,
          avc: { format: 'annexb' },
        } as VideoDecoderConfig);
        if (res.supported) {
          detectedCodec = codec;
          break;
        }
      } catch {
        // try next profile
      }
    }
  }
  supportedAvcCodec = detectedCodec;
  h264Supported = Boolean(detectedCodec);
  self.postMessage({
    type: 'CODEC_CAPS',
    h264Supported,
    h264Disabled: h264FallbackTriggered,
    webpSupported: false,
    secureContext: secureCtx,
  });
}

void probeVideoDecoderSupport();

function requestKeyframeResync(force = false) {
  const now = performance.now();
  if (!force && now - lastKeyframeSyncAt < 250) {
    return;
  }
  lastKeyframeSyncAt = now;
  sendBinaryOpcode(Opcode.OP_FRAME_SYNC, UTF8_ENCODER.encode('{}'));
}

function sendFrameAck(seq: number, decodeTimeUs: number, queueDepth: number) {
  const delta = droppedDelta;
  droppedDelta = 0;
  sendBinaryOpcode(
    Opcode.OP_FRAME_ACK,
    packFrameAckV2(seq, decodeTimeUs, queueDepth, delta)
  );
}

function ensureWorkerCanvasSize(width: number, height: number) {
  if (!workerCanvas || !workerCtx) return;
  if (width <= 0 || height <= 0) return;
  if (canvasWidth !== width || canvasHeight !== height) {
    canvasWidth = width;
    canvasHeight = height;
    workerCanvas.width = width;
    workerCanvas.height = height;
    // Canvas resize clears rendering context attributes — always re-apply high smoothing quality
    workerCtx.imageSmoothingEnabled = true;
    workerCtx.imageSmoothingQuality = 'high';
    self.postMessage({ type: 'STREAM_DIMENSIONS', width, height });
  }
}

function recordDecodeCompletion(decodeUs: number, codec: StreamCodecName, width: number, height: number) {
  const decodeMs = decodeUs / 1000;
  decodeMsEwma = decodeMsEwma === 0 ? decodeMs : decodeMsEwma * 0.8 + decodeMs * 0.2;
  presentedFramesWindow++;
  activeCodec = codec;
  lastFrameAtMs = Date.now();
  if (!firstFrameNotified) {
    firstFrameNotified = true;
    self.postMessage({ type: 'FIRST_FRAME_READY', width, height, codec });
  }
}

function computeP95JitterMs(): number {
  if (frameJitterCount === 0) return 0;
  const arr = new Array<number>(frameJitterCount);
  const start = frameJitterCount < JITTER_RING_CAP ? 0 : frameJitterHead;
  for (let i = 0; i < frameJitterCount; i++) {
    arr[i] = frameJitterRing[(start + i) % JITTER_RING_CAP];
  }
  arr.sort((a, b) => a - b);
  const idx = Math.min(arr.length - 1, Math.floor(arr.length * 0.95));
  return Math.round(arr[idx] * 10) / 10;
}

function startStreamStatsTimer() {
  stopStreamStatsTimer();
  statsWindowStartMs = performance.now();
  streamStatsInterval = setInterval(() => {
    if (!sessionAuthenticated || !vaultEstablished) return;
    const now = performance.now();
    const elapsedSec = Math.max(0.25, (now - statsWindowStartMs) / 1000);
    const presentedFps = Math.round(presentedFramesWindow / elapsedSec);
    const bitrateMbps = Math.round(((bytesWindow * 8) / (elapsedSec * 1_000_000)) * 100) / 100;

    presentedFramesWindow = 0;
    bytesWindow = 0;
    statsWindowStartMs = now;

    if (isStreamRequested || presentedFps > 0 || lastFrameAtMs > 0) {
      self.postMessage({
        type: 'STREAM_STATS',
        stats: {
          presentedFps,
          droppedFrames: droppedFramesTotal,
          decodeMs: Math.round(decodeMsEwma * 10) / 10,
          decryptMs: Math.round(decryptMsEwma * 10) / 10,
          p95JitterMs: computeP95JitterMs(),
          bitrateMbps,
          activeCodec,
          width: canvasWidth,
          height: canvasHeight,
          lastFrameAtMs,
          activeDecodeErrors,
        },
      });
    }
  }, 1000);
}

function stopStreamStatsTimer() {
  if (streamStatsInterval) {
    clearInterval(streamStatsInterval);
    streamStatsInterval = null;
  }
}

type ImageDrawable = ImageBitmap | VideoFrame;

const imageDecoderSupported: Record<'image/jpeg' | 'image/webp', boolean> = {
  'image/jpeg': typeof ImageDecoder !== 'undefined',
  'image/webp': typeof ImageDecoder !== 'undefined',
};
void imageDecoderSupported;

async function decodeImageToDrawable(
  bytes: Uint8Array,
  mime: 'image/jpeg' | 'image/webp'
): Promise<ImageDrawable> {
  if (imageDecoderTracker.isAllowed(mime) && typeof ImageDecoder !== 'undefined') {
    try {
      const decoder = new ImageDecoder({
        data: bytes as Uint8Array<ArrayBuffer>,
        type: mime,
      });
      try {
        const { image } = await decoder.decode({ frameIndex: 0 });
        imageDecoderTracker.recordSuccess(mime);
        return image;
      } finally {
        decoder.close();
      }
    } catch {
      imageDecoderTracker.recordFailure(mime);
    }
  }
  return createImageBitmap(new Blob([bytes as Uint8Array<ArrayBuffer>], { type: mime }));
}

async function decodeImageToBitmap(
  bytes: Uint8Array,
  mime: 'image/jpeg' | 'image/webp'
): Promise<ImageBitmap> {
  const drawable = await decodeImageToDrawable(bytes, mime);
  if (typeof VideoFrame !== 'undefined' && drawable instanceof VideoFrame) {
    try {
      return await createImageBitmap(drawable);
    } finally {
      try {
        drawable.close();
      } catch {
        // ignore
      }
    }
  }
  return drawable as ImageBitmap;
}

async function pumpWorkerImageDecode() {
  if (imageDecoding || !workerCanvas || !workerCtx) return;
  const item = imageQueue.shift();
  if (!item) return;

  imageDecoding = true;
  const t0 = performance.now();

  try {
    if (item.tiles && item.tiles.length > 0) {
      if (!baseImageReady || item.width !== canvasWidth || item.height !== canvasHeight) {
        droppedFramesTotal++;
        droppedDelta++;
        sendFrameAck(item.seq, 0, imageQueue.length);
        requestKeyframeResync();
        return;
      }

      const drawables = await Promise.all(
        item.tiles.map((tile) => decodeImageToDrawable(tile.data, item.mime))
      );

      const decodeUs = Math.round((performance.now() - t0) * 1000);
      sendFrameAck(item.seq, decodeUs, imageQueue.length);

      try {
        for (let i = 0; i < drawables.length; i++) {
          const tile = item.tiles[i];
          workerCtx.drawImage(drawables[i], tile.x, tile.y, tile.width, tile.height);
        }
      } finally {
        for (let i = 0; i < drawables.length; i++) {
          try {
            drawables[i].close();
          } catch {
            // ignore
          }
        }
      }
      recordDecodeCompletion(decodeUs, item.codec, canvasWidth, canvasHeight);
    } else if (item.fullBytes) {
      lastFullImageBytes = item.fullBytes;
      lastFullImageMime = item.mime;

      const drawable = await decodeImageToDrawable(item.fullBytes, item.mime);
      const decodeUs = Math.round((performance.now() - t0) * 1000);
      sendFrameAck(item.seq, decodeUs, imageQueue.length);

      try {
        const natW = 'displayWidth' in drawable ? drawable.displayWidth : drawable.width;
        const natH = 'displayHeight' in drawable ? drawable.displayHeight : drawable.height;
        const targetW = item.width > 0 ? item.width : natW;
        const targetH = item.height > 0 ? item.height : natH;
        // Transfer ownership to vblank-paced OffscreenCanvas presenter
        scheduleWorkerPresent(drawable, targetW, targetH, item.codec, decodeUs);
      } catch {
        safeCloseDrawable(drawable);
      }
    }
  } catch {
    activeDecodeErrors++;
    requestKeyframeResync();
  } finally {
    imageDecoding = false;
    if (imageQueue.length > 0 && workerCanvas && workerCtx) {
      void pumpWorkerImageDecode();
    }
  }
}

async function pumpFallbackImageDecode() {
  if (fallbackDecoding || workerCanvas) return;
  const next = fallbackQueue.shiftNext();
  if (!next) return;

  const item = next.item;
  fallbackDecoding = true;
  const t0 = performance.now();

  try {
    if (next.kind === 'tile' && item.tiles && item.tiles.length > 0) {
      if (typeof createImageBitmap === 'function') {
        const bitmaps = await Promise.all(
          item.tiles.map((t) => decodeImageToBitmap(t.data, item.mime))
        );
        if (workerCanvas) {
          for (let i = 0; i < bitmaps.length; i++) safeCloseDrawable(bitmaps[i]);
          return;
        }
        if (item.width > 0 && item.height > 0) {
          canvasWidth = item.width;
          canvasHeight = item.height;
        }
        const decodeUs = Math.round((performance.now() - t0) * 1000);
        sendFrameAck(item.seq, decodeUs, fallbackQueue.depth);
        activeDecodeErrors = 0;
        recordDecodeCompletion(decodeUs, item.codec, item.width, item.height);
        const transferTiles = item.tiles.map((t, idx) => ({
          x: t.x,
          y: t.y,
          width: t.width,
          height: t.height,
          bitmap: bitmaps[idx],
        }));
        (self as unknown as Worker).postMessage(
          {
            type: 'SCREEN_BITMAP_TILES',
            seq: item.seq,
            width: item.width,
            height: item.height,
            codec: item.codec,
            tiles: transferTiles,
          },
          bitmaps
        );
      } else {
        const transferTiles: Array<{ x: number; y: number; width: number; height: number; buffer: ArrayBuffer }> = [];
        const transferables: ArrayBuffer[] = [];
        for (let i = 0; i < item.tiles.length; i++) {
          const t = item.tiles[i];
          const buf = t.data.slice().buffer as ArrayBuffer;
          transferTiles.push({ x: t.x, y: t.y, width: t.width, height: t.height, buffer: buf });
          transferables.push(buf);
        }
        if (item.width > 0 && item.height > 0) {
          canvasWidth = item.width;
          canvasHeight = item.height;
        }
        const decodeUs = Math.round((performance.now() - t0) * 1000);
        sendFrameAck(item.seq, decodeUs, fallbackQueue.depth);
        activeCodec = item.codec;
        lastFrameAtMs = Date.now();
        (self as unknown as Worker).postMessage(
          {
            type: 'SCREEN_FRAME_TILES',
            seq: item.seq,
            width: item.width,
            height: item.height,
            codec: item.codec,
            mime: item.mime,
            tiles: transferTiles,
          },
          transferables
        );
      }
    } else if (next.kind === 'full' && item.fullBytes) {
      lastFullImageBytes = item.fullBytes;
      lastFullImageMime = item.mime;
      if (isStreamRequested && typeof createImageBitmap === 'function') {
        const bitmap = await decodeImageToBitmap(item.fullBytes, item.mime);
        if (workerCanvas) {
          safeCloseDrawable(bitmap);
          return;
        }
        const targetW = item.width > 0 ? item.width : bitmap.width;
        const targetH = item.height > 0 ? item.height : bitmap.height;
        canvasWidth = targetW;
        canvasHeight = targetH;
        const decodeUs = Math.round((performance.now() - t0) * 1000);
        sendFrameAck(item.seq, decodeUs, fallbackQueue.depth);
        activeDecodeErrors = 0;
        recordDecodeCompletion(decodeUs, item.codec, targetW, targetH);
        (self as unknown as Worker).postMessage(
          { type: 'SCREEN_BITMAP', bitmap, width: targetW, height: targetH, seq: item.seq, codec: item.codec },
          [bitmap]
        );
      } else {
        // Legacy fallback / background thumbnail: copy slice when transferring if buffer is shared
        const frameBuffer = item.fullBytes.slice().buffer as ArrayBuffer;
        if (item.width > 0 && item.height > 0) {
          canvasWidth = item.width;
          canvasHeight = item.height;
        }
        activeCodec = item.codec;
        lastFrameAtMs = Date.now();
        (self as unknown as Worker).postMessage(
          {
            type: 'SCREEN_FRAME',
            buffer: frameBuffer,
            byteOffset: 0,
            byteLength: frameBuffer.byteLength,
            seq: item.seq,
            width: item.width,
            height: item.height,
            codec: item.codec,
            mime: item.mime,
          },
          [frameBuffer]
        );
      }
    }
  } catch {
    activeDecodeErrors++;
    requestKeyframeResync();
  } finally {
    fallbackDecoding = false;
    if (!workerCanvas && fallbackQueue.depth > 0) {
      void pumpFallbackImageDecode();
    }
  }
}

function enqueueImageFrame(
  seq: number,
  envelope: FrameEnvelope | null,
  mime: 'image/jpeg' | 'image/webp',
  fullBytes: Uint8Array | null,
  tiles: DirtyRectTile[] | null
) {
  const codec: StreamCodecName = mime === 'image/webp' ? 'webp' : 'jpeg';
  const width = envelope ? envelope.width : canvasWidth;
  const height = envelope ? envelope.height : canvasHeight;

  if (!workerCanvas || !workerCtx) {
    // Serialized fallback mode (latest-frame-wins depth 1 for full frames, FIFO cap 3 for dirty rects)
    if (tiles && tiles.length > 0 && envelope) {
      const res = fallbackQueue.enqueueTiles({
        seq,
        width: envelope.width,
        height: envelope.height,
        mime,
        codec,
        fullBytes: null,
        tiles,
      });
      if (res.droppedTiles.length > 0) {
        for (const dropped of res.droppedTiles) {
          droppedFramesTotal++;
          droppedDelta++;
          sendFrameAck(dropped.seq, 0, fallbackQueue.depth);
        }
      }
      if (res.needsResync) {
        requestKeyframeResync();
        return;
      }
      void pumpFallbackImageDecode();
      return;
    }

    if (fullBytes) {
      const res = fallbackQueue.enqueueFull({
        seq,
        width,
        height,
        mime,
        codec,
        fullBytes,
        tiles: null,
      });
      if (res.supersededFull) {
        droppedFramesTotal++;
        droppedDelta++;
        sendFrameAck(res.supersededFull.seq, 0, fallbackQueue.depth);
      }
      for (const droppedTile of res.droppedTiles) {
        droppedFramesTotal++;
        droppedDelta++;
        sendFrameAck(droppedTile.seq, 0, fallbackQueue.depth);
      }
      void pumpFallbackImageDecode();
    }
    return;
  }

  // Worker OffscreenCanvas pipeline
  if (tiles && tiles.length > 0) {
    if (!baseImageReady || width !== canvasWidth || height !== canvasHeight) {
      droppedFramesTotal++;
      droppedDelta++;
      sendFrameAck(seq, 0, imageQueue.length);
      requestKeyframeResync();
      return;
    }
    if (imageQueue.length >= 3) {
      // Delta queue backed up: drop stale deltas and resync keyframe cleanly
      while (imageQueue.length > 0) {
        const dropped = imageQueue.shift()!;
        droppedFramesTotal++;
        droppedDelta++;
        sendFrameAck(dropped.seq, 0, imageQueue.length);
      }
      droppedFramesTotal++;
      droppedDelta++;
      sendFrameAck(seq, 0, 0);
      requestKeyframeResync();
      return;
    }
    imageQueue.push({ seq, width, height, mime, codec, fullBytes: null, tiles });
  } else if (fullBytes) {
    // Latest-frame-wins coalescing for full frames
    while (imageQueue.length > 0) {
      const superseded = imageQueue.shift()!;
      droppedFramesTotal++;
      droppedDelta++;
      sendFrameAck(superseded.seq, 0, imageQueue.length);
    }
    imageQueue.push({ seq, width, height, mime, codec, fullBytes, tiles: null });
  }

  void pumpWorkerImageDecode();
}

function disableH264AndFallback() {
  h264FallbackTriggered = true;
  h264Supported = false;
  supportedAvcCodec = null;
  resetVideoDecoder();
  self.postMessage({
    type: 'CODEC_CAPS',
    h264Supported: false,
    h264Disabled: true,
    webpSupported: false,
    secureContext: typeof self !== 'undefined' && self.isSecureContext !== false,
  });
  requestKeyframeResync(true);
}

function handleH264DecoderFailure() {
  activeDecodeErrors++;
  const shouldDisable = h264FailureTracker.recordFailure();
  if (shouldDisable) {
    disableH264AndFallback();
    return;
  }
  resetVideoDecoder();
  requestKeyframeResync(true);
}

function ensureVideoDecoder(
  width?: number,
  height?: number,
  codecOverride?: string | null
): VideoDecoder | null {
  const targetCodec = resolveH264TargetCodec(
    codecOverride,
    videoDecoderCodecConfigured,
    supportedAvcCodec
  );
  if (!h264Supported || !targetCodec || typeof VideoDecoder === 'undefined') {
    return null;
  }
  const targetW = width && width > 0 ? width : 0;
  const targetH = height && height > 0 ? height : 0;
  const needsReconfig = needsH264Reconfigure(
    {
      configured: Boolean(videoDecoder && videoDecoder.state === 'configured'),
      codec: videoDecoderCodecConfigured,
      width: videoDecoderWidth,
      height: videoDecoderHeight,
    },
    targetCodec,
    targetW,
    targetH
  );
  if (!needsReconfig && videoDecoder) {
    return videoDecoder;
  }
  resetVideoDecoder();
  try {
    const decoder = new VideoDecoder({
      output: (frame: VideoFrame) => {
        let ownershipTransferred = false;
        try {
          h264OutputCount++;
          h264ChunksFedSinceOutput = 0;
          h264FirstChunkAtMs = 0;
          h264FailureTracker.recordSuccess();
          activeDecodeErrors = 0;

          const meta = pendingH264Meta.get(frame.timestamp);
          if (meta) {
            pendingH264Meta.delete(frame.timestamp);
          }
          const decodeUs = meta ? Math.round((performance.now() - meta.startedMs) * 1000) : 1000;
          const seq = meta?.seq ?? 0;
          const w = frame.displayWidth || frame.codedWidth || canvasWidth || 1920;
          const h = frame.displayHeight || frame.codedHeight || canvasHeight || 1080;

          if (seq > 0) {
            sendFrameAck(seq, decodeUs, decoder.decodeQueueSize);
          }

          if (workerCanvas && workerCtx) {
            // Transfer ownership to vblank-paced OffscreenCanvas presenter
            ownershipTransferred = true;
            scheduleWorkerPresent(frame, w, h, 'h264', decodeUs);
          } else {
            // Main-thread VideoFrame fallback via transferable ImageBitmap;
            // keep a lightweight snapshot clone for CAPTURE_SNAPSHOT in non-OffscreenCanvas H.264 mode.
            ownershipTransferred = true;
            void transferVideoFrameToBitmap(
              frame,
              (f) => createImageBitmap(f),
              (bitmap) => {
                canvasWidth = w;
                canvasHeight = h;
                recordDecodeCompletion(decodeUs, 'h264', w, h);
                if (typeof createImageBitmap === 'function') {
                  void createImageBitmap(bitmap)
                    .then((snap) => {
                      clearCachedSnapshot();
                      lastCachedSnapshotFrame = snap;
                      lastCachedSnapshotWidth = w;
                      lastCachedSnapshotHeight = h;
                    })
                    .catch(() => {});
                }
                (self as unknown as Worker).postMessage(
                  { type: 'SCREEN_BITMAP', bitmap, width: w, height: h, seq, codec: 'h264' },
                  [bitmap]
                );
              }
            );
          }
        } finally {
          if (!ownershipTransferred) {
            safeCloseDrawable(frame);
          }
        }
      },
      error: () => {
        handleH264DecoderFailure();
      },
    });

    const cfg: VideoDecoderConfig & { avc?: { format: 'annexb' | 'avc' } } = {
      codec: targetCodec,
      optimizeForLatency: true,
      avc: { format: 'annexb' },
    };
    if (targetW > 0 && targetH > 0) {
      cfg.codedWidth = targetW;
      cfg.codedHeight = targetH;
    }
    decoder.configure(cfg);
    videoDecoder = decoder;
    videoDecoderCodecConfigured = targetCodec;
    videoDecoderWidth = targetW;
    videoDecoderHeight = targetH;
    needsH264Keyframe = true;
    return decoder;
  } catch {
    handleH264DecoderFailure();
    return null;
  }
}

function enqueueH264Frame(seq: number, envelope: FrameEnvelope, annexBBytes: Uint8Array) {
  if (!h264Supported || typeof VideoDecoder === 'undefined' || typeof EncodedVideoChunk === 'undefined') {
    handleH264DecoderFailure();
    return;
  }
  const isKeyframe = (envelope.frameFlags & FRAME_FLAG_KEYFRAME) !== 0;
  if (shouldDropH264Delta(needsH264Keyframe, isKeyframe)) {
    droppedFramesTotal++;
    droppedDelta++;
    sendFrameAck(seq, 0, 0);
    requestKeyframeResync();
    return;
  }

  // Zero-output watchdog: fall back cleanly to JPEG if WebCodecs produces no frames across sustained chunks
  if (
    h264OutputCount === 0 &&
    h264ChunksFedSinceOutput > 0 &&
    (h264ChunksFedSinceOutput >= 6 ||
      (h264FirstChunkAtMs > 0 && performance.now() - h264FirstChunkAtMs > 1800))
  ) {
    droppedFramesTotal++;
    droppedDelta++;
    sendFrameAck(seq, 0, 0);
    handleH264DecoderFailure();
    return;
  }

  const spsCodec = isKeyframe ? extractAvcCodecFromAnnexB(annexBBytes) : null;
  const decoder = ensureVideoDecoder(envelope.width, envelope.height, spsCodec);
  if (!decoder || !videoDecoderCodecConfigured) {
    droppedFramesTotal++;
    droppedDelta++;
    sendFrameAck(seq, 0, 0);
    return;
  }

  // Re-check keyframe requirement AFTER ensureVideoDecoder() in case a mid-stream
  // resolution/codec change reconfigured the decoder and set needsH264Keyframe = true.
  if (shouldDropH264Delta(needsH264Keyframe, isKeyframe)) {
    droppedFramesTotal++;
    droppedDelta++;
    sendFrameAck(seq, 0, decoder.decodeQueueSize);
    requestKeyframeResync(true);
    return;
  }

  if (!isKeyframe && decoder.decodeQueueSize > 3) {
    droppedFramesTotal++;
    droppedDelta++;
    needsH264Keyframe = true;
    sendFrameAck(seq, 0, decoder.decodeQueueSize);
    requestKeyframeResync();
    return;
  }

  const tsUs = resolveH264ChunkTimestampUs(envelope.captureTsUs, lastH264TsUs);
  lastH264TsUs = tsUs;
  pendingH264Meta.set(tsUs, { seq, startedMs: performance.now() });
  if (pendingH264Meta.size > 32) {
    const oldest = pendingH264Meta.keys().next().value;
    if (oldest !== undefined) pendingH264Meta.delete(oldest);
  }

  try {
    const chunk = new EncodedVideoChunk({
      type: isKeyframe ? 'key' : 'delta',
      timestamp: tsUs,
      data: annexBBytes,
    });
    decoder.decode(chunk);
    h264ChunksFedSinceOutput++;
    if (h264FirstChunkAtMs === 0) {
      h264FirstChunkAtMs = performance.now();
    }
    if (isKeyframe) {
      needsH264Keyframe = false;
    }
  } catch {
    pendingH264Meta.delete(tsUs);
    handleH264DecoderFailure();
  }
}

// =====================================================================
// Vault, Heartbeat, Framing & WebSocket Transport
// =====================================================================
function resetVaultState() {
  vaultHandshakePending = false;
  vaultEstablished = false;
  if (sessionVault) {
    sessionVault.close();
    sessionVault = null;
  }
}

function sendBinaryOpcode(opcode: number, bodyBytes: Uint8Array): boolean {
  if (
    socket &&
    socket.readyState === WebSocket.OPEN &&
    sessionAuthenticated &&
    vaultEstablished &&
    sessionVault &&
    opcode !== Opcode.OP_AUTH
  ) {
    outboundSeq = nextMonotonicSeq(outboundSeq);
    const seq = outboundSeq;
    try {
      socket.send(sessionVault.encryptWirePacket(opcode, bodyBytes, seq));
      return true;
    } catch {
      return false;
    }
  }
  return false;
}

function calculateJitter(currentRtt: number): number[] {
  if (latencyCount > 0) {
    const diff = Math.abs(currentRtt - lastRttSample);
    jitter = jitter + (diff - jitter) / 16;
  }
  lastRttSample = currentRtt;
  latencyRing[latencyHead] = currentRtt;
  latencyHead = (latencyHead + 1) % LATENCY_CAPACITY;
  if (latencyCount < LATENCY_CAPACITY) {
    latencyCount++;
  }

  const history = new Array<number>(latencyCount);
  const start = latencyCount < LATENCY_CAPACITY ? 0 : latencyHead;
  for (let i = 0; i < latencyCount; i++) {
    history[i] = latencyRing[(start + i) % LATENCY_CAPACITY];
  }
  return history;
}

function handlePongReceived(seq?: number) {
  let startTime = lastPingTime;
  if (typeof seq === 'number' && seq > 0) {
    const tracked = pendingPings.get(seq);
    if (tracked === undefined) {
      return; // Ignore stale or uncorrelated PONG frames
    }
    startTime = tracked;
    for (const key of pendingPings.keys()) {
      if (key <= seq) {
        pendingPings.delete(key);
      }
    }
  } else if (pendingPings.size > 0) {
    const latestKey = Array.from(pendingPings.keys()).pop();
    if (latestKey !== undefined) {
      startTime = pendingPings.get(latestKey) ?? lastPingTime;
      pendingPings.delete(latestKey);
    }
  }

  if (pendingPings.size === 0) {
    if (pongTimeoutTimer) {
      clearTimeout(pongTimeoutTimer);
      pongTimeoutTimer = null;
    }
  }
  missedPings = 0;

  const rtt = Math.max(1, Math.round(performance.now() - startTime));
  const history = calculateJitter(rtt);

  self.postMessage({
    type: 'METRICS',
    latency: rtt,
    jitter: Math.round(jitter * 10) / 10,
    history,
  });
}

function flushOutboundQueue() {
  if (!socket || socket.readyState !== WebSocket.OPEN || !sessionAuthenticated || !vaultEstablished || !sessionVault) {
    return;
  }
  while (outboundQueue.length > 0) {
    const item = outboundQueue.shift();
    if (!item) break;
    try {
      if (item.type === 'opcode') {
        sendBinaryOpcode(item.opcode, item.payload);
      } else if (item.type === 'json') {
        dispatchJsonOrEncrypted(item.payload);
      } else if (item.type === 'binary') {
        dispatchBinaryBuffer(item.payload);
      }
    } catch {
      // ignore
    }
  }
}

function clearAuthHandshakeTimer() {
  if (authHandshakeTimer) {
    clearTimeout(authHandshakeTimer);
    authHandshakeTimer = null;
  }
}

function sendPing() {
  if (!socket || socket.readyState !== WebSocket.OPEN || !sessionAuthenticated || !vaultEstablished || !sessionVault) {
    return;
  }

  outboundSeq = nextMonotonicSeq(outboundSeq);
  const sentSeq = outboundSeq;
  const sentAt = performance.now();
  lastPingTime = sentAt;
  pendingPings.set(sentSeq, sentAt);
  if (pendingPings.size > 16) {
    const oldestKey = pendingPings.keys().next().value;
    if (oldestKey !== undefined) {
      pendingPings.delete(oldestKey);
    }
  }

  try {
    socket.send(sessionVault.encryptWirePacket(Opcode.OP_PING, PING_PAYLOAD, sentSeq));
  } catch {
    // ignore
  }

  // Watchdog shorter than 2500ms ping interval, but tolerate active video/telemetry streams
  if (pongTimeoutTimer) clearTimeout(pongTimeoutTimer);
  pongTimeoutTimer = setTimeout(() => {
    if (pendingPings.has(sentSeq) && socket && socket.readyState === WebSocket.OPEN) {
      pendingPings.delete(sentSeq);
      if (performance.now() - lastInboundActivityAt < 2200) {
        missedPings = 0;
        return;
      }
      missedPings++;
      if (missedPings === 1) {
        self.postMessage({ type: 'STATUS', status: 'degraded', missedPings });
      } else if (missedPings >= 2) {
        self.postMessage({ type: 'STATUS', status: 'unresponsive', missedPings });
        try {
          socket.close(4002, 'Heartbeat timeout');
        } catch {
          // ignore
        }
      }
    }
  }, 2000);
}

function startHeartbeat() {
  stopHeartbeat();
  lastInboundActivityAt = performance.now();
  sendPing();
  heartbeatInterval = setInterval(sendPing, 2500);
}

function stopHeartbeat() {
  if (heartbeatInterval) {
    clearInterval(heartbeatInterval);
    heartbeatInterval = null;
  }
  if (pongTimeoutTimer) {
    clearTimeout(pongTimeoutTimer);
    pongTimeoutTimer = null;
  }
  pendingPings.clear();
  missedPings = 0;
}

function clearConnectionWatchdog() {
  if (connectionWatchdog) {
    clearTimeout(connectionWatchdog);
    connectionWatchdog = null;
  }
}

function establishConnection(url: string, token: string = currentToken) {
  if (reconnectTimer) {
    clearTimeout(reconnectTimer);
    reconnectTimer = null;
  }
  clearConnectionWatchdog();
  clearAuthHandshakeTimer();
  stopHeartbeat();
  stopStreamStatsTimer();
  packetReassembler.clear();
  resetStreamPipelineState();

  const switchedEndpoint = url !== currentUrl;
  if (switchedEndpoint) {
    outboundQueue.length = 0;
    latencyHead = 0;
    latencyCount = 0;
    lastRttSample = 0;
    jitter = 0.8;
  }

  if (socket) {
    try {
      socket.onopen = null;
      socket.onmessage = null;
      socket.onerror = null;
      socket.onclose = null;
      socket.close();
    } catch {
      // ignore
    }
    socket = null;
  }

  currentUrl = url;
  currentToken = token;
  outboundSeq = 0;
  missedPings = 0;
  sessionAuthenticated = false;
  authChallengeResponded = false;
  authRejected = false;
  resetVaultState();
  pendingPings.clear();

  if (!currentToken.trim()) {
    autoReconnectEnabled = false;
    self.postMessage({
      type: 'STATUS',
      status: 'auth_required',
      message: 'Pre-shared key (PSK) is required before connecting.',
    });
    return;
  }

  const isHttps = typeof self !== 'undefined' && self.location && self.location.protocol === 'https:';
  if (isHttps && url.trim().toLowerCase().startsWith('ws://')) {
    self.postMessage({
      type: 'STATUS',
      status: 'disconnected',
      message: 'Browser blocks unencrypted ws:// on HTTPS origins. Use a wss:// gateway or local TLS proxy.',
    });
    autoReconnectEnabled = false;
    return;
  }

  self.postMessage({
    type: 'STATUS',
    status: reconnectAttempts > 0 ? 'reconnecting' : 'connecting',
    attempt: reconnectAttempts,
  });

  try {
    const ws = new WebSocket(url);
    ws.binaryType = 'arraybuffer';
    socket = ws;
    let hadSocketError = false;

    connectionWatchdog = setTimeout(() => {
      if (socket === ws && ws.readyState === WebSocket.CONNECTING) {
        ws.onopen = null;
        ws.onmessage = null;
        ws.onerror = null;
        ws.onclose = null;
        socket = null;
        try {
          ws.close();
        } catch {
          // ignore
        }
        self.postMessage({ type: 'STATUS', status: 'timeout' });
        if (autoReconnectEnabled) {
          scheduleReconnect();
        }
      }
    }, 3500);

    ws.onopen = () => {
      if (socket !== ws) return;
      clearConnectionWatchdog();
      autoReconnectEnabled = true;

      clearAuthHandshakeTimer();
      authHandshakeTimer = setTimeout(() => {
        if ((!sessionAuthenticated || !vaultEstablished) && socket === ws && ws.readyState === WebSocket.OPEN) {
          ws.onopen = null;
          ws.onmessage = null;
          ws.onerror = null;
          ws.onclose = null;
          socket = null;
          stopHeartbeat();
          stopStreamStatsTimer();
          sessionAuthenticated = false;
          authChallengeResponded = false;
          resetVaultState();
          pendingPings.clear();
          self.postMessage({
            type: 'STATUS',
            status: 'timeout',
            message: 'Host agent did not complete OP_AUTH + ECDH AEAD handshake within 8s.',
          });
          try {
            ws.close(4008, 'Auth handshake timeout');
          } catch {
            // ignore
          }
          if (autoReconnectEnabled) {
            scheduleReconnect();
          }
        }
      }, 8000);
    };

    ws.onmessage = (e: MessageEvent) => {
      if (socket !== ws) return;
      if (e.data instanceof ArrayBuffer) {
        parseBinaryFrame(new Uint8Array(e.data));
      } else if (typeof e.data === 'string') {
        if (vaultEstablished) {
          self.postMessage({
            type: 'JSON_FRAME',
            data: {
              event: 'ERROR',
              error: 'Anti-downgrade guard: rejected plaintext text frame after AEAD vault lock.',
            },
          });
          return;
        }
        let errMessage = 'Rejected unauthenticated plaintext JSON frame (binary OP_AUTH + ECDH AEAD vault required).';
        try {
          const parsed = JSON.parse(e.data);
          if (parsed && typeof parsed === 'object' && parsed.event === 'ERROR' && typeof parsed.error === 'string' && parsed.error.trim()) {
            errMessage = parsed.error.trim();
          }
        } catch {
          // Keep default security rejection message
        }
        authRejected = true;
        sessionAuthenticated = false;
        autoReconnectEnabled = false;
        clearAuthHandshakeTimer();
        resetVaultState();
        self.postMessage({
          type: 'STATUS',
          status: 'auth_required',
          message: errMessage,
        });
        self.postMessage({
          type: 'JSON_FRAME',
          data: { event: 'ERROR', error: errMessage },
        });
        try {
          ws.close(4001, 'Plaintext JSON protocol rejected');
        } catch {
          // ignore
        }
      }
    };

    ws.onerror = () => {
      if (socket !== ws) return;
      hadSocketError = true;
      clearConnectionWatchdog();
    };

    ws.onclose = (event) => {
      if (socket !== ws) return;
      socket = null;
      clearConnectionWatchdog();
      clearAuthHandshakeTimer();
      stopHeartbeat();
      stopStreamStatsTimer();
      packetReassembler.clear();
      resetStreamPipelineState();
      sessionAuthenticated = false;
      authChallengeResponded = false;
      resetVaultState();
      pendingPings.clear();
      const policyRejected = authRejected || event.code === 1008 || event.code === 4001 || event.code === 4003;
      if (policyRejected) {
        autoReconnectEnabled = false;
      }
      self.postMessage({
        type: 'STATUS',
        status: 'disconnected',
        code: event.code,
        wasClean: event.wasClean,
        message: policyRejected
          ? 'Authentication or security policy rejected by host agent.'
          : hadSocketError
          ? 'WebSocket connection dropped or host unreachable.'
          : undefined,
      });

      if (autoReconnectEnabled && !policyRejected) {
        scheduleReconnect();
      }
    };
  } catch (err: unknown) {
    clearConnectionWatchdog();
    const message = err instanceof Error ? err.message : String(err ?? 'Connection error');
    self.postMessage({ type: 'STATUS', status: 'disconnected', message });
    if (autoReconnectEnabled) {
      scheduleReconnect();
    }
  }
}

function scheduleReconnect() {
  if (reconnectTimer) clearTimeout(reconnectTimer);
  reconnectAttempts++;

  // Fast exponential backoff for attempts 1..8, then slow 30s background retry (never permanently gives up)
  const backoff =
    reconnectAttempts <= FAST_RECONNECT_ATTEMPTS
      ? Math.min(30000, 1000 * Math.pow(2, Math.max(0, reconnectAttempts - 1)))
      : SLOW_BACKGROUND_RETRY_MS;
  const jitterOffset = Math.floor(Math.random() * 400);
  const delay = backoff + jitterOffset;

  self.postMessage({
    type: 'STATUS',
    status: 'reconnecting',
    attempt: reconnectAttempts,
    nextAttemptMs: delay,
    backgroundRetry: reconnectAttempts > FAST_RECONNECT_ATTEMPTS,
  });

  reconnectTimer = setTimeout(() => {
    if (autoReconnectEnabled) {
      establishConnection(currentUrl, currentToken);
    }
  }, delay);
}

function hmacSha256HexSync(secretStr: string, msgText: string): string {
  const sigBytes = hmacSha256(UTF8_ENCODER.encode(secretStr), UTF8_ENCODER.encode(msgText));
  let hex = '';
  for (let i = 0; i < sigBytes.length; i++) {
    hex += sigBytes[i].toString(16).padStart(2, '0');
  }
  return hex;
}

function respondToBinaryAuthChallenge(nonceBytes: Uint8Array, seq: number) {
  if (!socket || socket.readyState !== WebSocket.OPEN || authChallengeResponded) return;
  const secretStr = currentToken.trim();
  if (!secretStr) {
    authRejected = true;
    autoReconnectEnabled = false;
    sessionAuthenticated = false;
    clearAuthHandshakeTimer();
    self.postMessage({
      type: 'STATUS',
      status: 'auth_required',
      message: 'Authentication token required before connecting.',
    });
    self.postMessage({
      type: 'JSON_FRAME',
      data: {
        event: 'ERROR',
        error: 'Authentication token required. Set your PSK token or pair using the host PIN before connecting.',
      },
    });
    try {
      socket.close(4001, 'Missing authentication token');
    } catch {
      // ignore
    }
    return;
  }
  authChallengeResponded = true;
  const sigBytes = hmacSha256(UTF8_ENCODER.encode(secretStr), nonceBytes);
  try {
    socket.send(packFrame(Opcode.OP_AUTH, seq, sigBytes));
  } catch {
    // Socket closed mid-handshake; onclose handles state transition
  }
}

function startVaultHandshake() {
  if (!socket || socket.readyState !== WebSocket.OPEN) return;
  const secretStr = currentToken.trim();
  if (!secretStr) return;
  resetVaultState();
  sessionVault = new WebCryptoVault(secretStr);
  vaultHandshakePending = true;
  outboundSeq = nextMonotonicSeq(outboundSeq);
  try {
    socket.send(packFrame(Opcode.OP_AUTH, outboundSeq, sessionVault.createMutualInitPayload()));
  } catch {
    resetVaultState();
  }
}

function handleInboundScreenFrame(seq: number, flags: number, payloadSlice: Uint8Array, rawByteLen: number) {
  const nowMs = performance.now();
  bytesWindow += rawByteLen;
  if (lastFrameArrivalMs > 0) {
    const interval = nowMs - lastFrameArrivalMs;
    if (prevFrameIntervalMs > 0) {
      const dev = Math.abs(interval - prevFrameIntervalMs);
      frameJitterRing[frameJitterHead] = dev;
      frameJitterHead = (frameJitterHead + 1) % JITTER_RING_CAP;
      if (frameJitterCount < JITTER_RING_CAP) frameJitterCount++;
    }
    prevFrameIntervalMs = interval;
  }
  lastFrameArrivalMs = nowMs;

  if ((flags & FLAG_FRAME_META) !== 0) {
    const parsedEnv = parseFrameEnvelope(payloadSlice);
    if (!parsedEnv) {
      requestKeyframeResync();
      return;
    }
    const { envelope, payload: mediaPayload } = parsedEnv;
    const isDirty = (envelope.frameFlags & FRAME_FLAG_DIRTY_RECTS) !== 0;

    if (envelope.codec === FRAME_CODEC_H264_ANNEXB) {
      if (isDirty) {
        requestKeyframeResync();
        return;
      }
      enqueueH264Frame(seq, envelope, mediaPayload);
      return;
    }

    if (envelope.codec === FRAME_CODEC_JPEG || envelope.codec === FRAME_CODEC_WEBP) {
      const mime: 'image/jpeg' | 'image/webp' =
        envelope.codec === FRAME_CODEC_WEBP ? 'image/webp' : 'image/jpeg';
      if (isDirty) {
        const tiles = parseDirtyRectTiles(mediaPayload, envelope);
        if (!tiles) {
          requestKeyframeResync();
          return;
        }
        enqueueImageFrame(seq, envelope, mime, null, tiles);
      } else {
        enqueueImageFrame(seq, envelope, mime, mediaPayload, null);
      }
      return;
    }

    if (envelope.codec === FRAME_CODEC_HEVC_ANNEXB) {
      requestKeyframeResync();
      return;
    }
    return;
  }

  // Legacy raw JPEG OP_FRAME (flags & FLAG_FRAME_META === 0)
  if (
    payloadSlice.length < 4 ||
    payloadSlice[0] !== 0xff ||
    payloadSlice[1] !== 0xd8 ||
    payloadSlice[payloadSlice.length - 2] !== 0xff ||
    payloadSlice[payloadSlice.length - 1] !== 0xd9
  ) {
    return;
  }
  enqueueImageFrame(seq, null, 'image/jpeg', payloadSlice, null);
}

function parseBinaryFrame(bytes: Uint8Array) {
  const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const parsed = parseValidatedFrame(dv);
  if (!parsed.isValid) return;

  const { opcode, flags: headerFlags, sequenceId: headerSeq, payloadLength: length } = parsed;
  let flags = headerFlags;
  let seq = headerSeq;
  let payloadSlice = bytes.subarray(HEADER_SIZE, HEADER_SIZE + length);

  // Decrypt AEAD payload when WebCryptoVault is established (and strictly block plaintext downgrade)
  // Note: decryptFrame binds the exact 12B wire header as AAD and enforces the RFC 6479 128-bit replay guard on dec.seq,
  // while tolerating legacy OP_PING seq echoes without dropping subsequent video frames.
  if (vaultEstablished && sessionVault) {
    if ((flags & 0x02) === 0) {
      self.postMessage({
        type: 'JSON_FRAME',
        data: {
          event: 'ERROR',
          error: 'Anti-downgrade guard: rejected plaintext binary frame after AEAD vault lock.',
        },
      });
      return;
    }
    const aad = bytes.subarray(0, HEADER_SIZE);
    const decStart = opcode === Opcode.OP_SCREEN_FRAME ? performance.now() : 0;
    const dec = sessionVault.decryptFrameInPlace(payloadSlice, aad);
    if (!dec) {
      return;
    }
    if (opcode === Opcode.OP_SCREEN_FRAME) {
      const decMs = performance.now() - decStart;
      decryptMsEwma = decryptMsEwma === 0 ? decMs : decryptMsEwma * 0.8 + decMs * 0.2;
    }
    payloadSlice = dec.plaintext;
    if (seq <= 0) {
      seq = dec.seq >>> 0;
    }
    lastInboundActivityAt = performance.now();
    missedPings = 0;
  } else if ((flags & 0x02) !== 0) {
    self.postMessage({
      type: 'JSON_FRAME',
      data: {
        event: 'ERROR',
        error: 'AEAD-encrypted frame (flag 0x02) received without an established ECDH session vault.',
      },
    });
    return;
  }

  // Fail-closed pre-authentication gate
  if (!sessionAuthenticated && opcode === Opcode.OP_ERR) {
    const errText = UTF8_DECODER.decode(payloadSlice).trim();
    authRejected = true;
    autoReconnectEnabled = false;
    clearAuthHandshakeTimer();
    self.postMessage({
      type: 'STATUS',
      status: 'auth_required',
      message: errText || 'Authentication rejected by host agent.',
    });
    self.postMessage({
      type: 'JSON_FRAME',
      data: { event: 'ERROR', error: errText || 'Authentication rejected by host agent.' },
    });
    try {
      socket?.close(4001, 'Pre-auth error');
    } catch {
      // ignore
    }
    return;
  }

  if (
    (!sessionAuthenticated || !vaultEstablished) &&
    opcode !== Opcode.OP_AUTH &&
    opcode !== Opcode.OP_ERR
  ) {
    return;
  }

  // Application-layer fragment reassembly when FLAG_IS_FRAGMENTED (0x04) is set
  let effectiveOpcode = opcode;
  if ((flags & FLAG_IS_FRAGMENTED) !== 0) {
    const reassembled = packetReassembler.ingestPacket(opcode, flags, seq, payloadSlice);
    if (reassembled.needsFrameSync && isStreamRequested) {
      requestKeyframeResync();
    }
    if (!reassembled.packet) {
      return;
    }
    effectiveOpcode = reassembled.packet.opcode;
    flags = reassembled.packet.flags;
    seq = reassembled.packet.seq;
    payloadSlice = reassembled.packet.payload;
  }

  if (effectiveOpcode === Opcode.OP_PING) {
    handlePongReceived(seq);
  } else if (effectiveOpcode === Opcode.OP_TELEMETRY) {
    try {
      self.postMessage({ type: 'TELEMETRY', data: JSON.parse(UTF8_DECODER.decode(payloadSlice)) });
    } catch {
      // Ignore parse failure
    }
  } else if (effectiveOpcode === Opcode.OP_SCREEN_FRAME) {
    handleInboundScreenFrame(seq, flags, payloadSlice, bytes.byteLength);
  } else if (effectiveOpcode === Opcode.OP_SHELL) {
    try {
      self.postMessage({
        type: 'JSON_FRAME',
        data: { event: 'SHELL_RESULT', ...JSON.parse(UTF8_DECODER.decode(payloadSlice)) },
      });
    } catch {
      // Ignore
    }
  } else if (effectiveOpcode === Opcode.OP_HELLO) {
    try {
      self.postMessage({
        type: 'JSON_FRAME',
        data: JSON.parse(UTF8_DECODER.decode(payloadSlice)),
      });
    } catch {
      // Ignore parse failure
    }
  } else if (effectiveOpcode === Opcode.OP_HITL) {
    try {
      self.postMessage({
        type: 'JSON_FRAME',
        data: { event: 'HITL_REQUIRED', ...JSON.parse(UTF8_DECODER.decode(payloadSlice)) },
      });
    } catch {
      // Ignore
    }
  } else if (effectiveOpcode === Opcode.OP_AUTH) {
    const statusStr = payloadSlice.length > 0 ? UTF8_DECODER.decode(payloadSlice).trim() : '';
    if (statusStr === 'OK_ECDH_VAULT') {
      if (!sessionVault || !sessionVault.isKeysReady) {
        authRejected = true;
        sessionAuthenticated = false;
        autoReconnectEnabled = false;
        clearAuthHandshakeTimer();
        resetVaultState();
        self.postMessage({
          type: 'JSON_FRAME',
          data: {
            event: 'ERROR',
            error: 'Unexpected OK_ECDH_VAULT received before ECDH key agreement completed.',
          },
        });
        try {
          socket?.close(4001, 'Premature vault ack');
        } catch {
          // ignore
        }
        return;
      }
      reconnectAttempts = 0;
      vaultHandshakePending = false;
      vaultEstablished = true;
      sessionVault.confirmEstablished();
      sessionAuthenticated = true;
      clearAuthHandshakeTimer();
      self.postMessage({ type: 'STATUS', status: 'connected', encrypted: true });
      self.postMessage({ type: 'JSON_FRAME', data: { event: 'AUTHENTICATED', status: 'OK', encrypted: true } });
      startHeartbeat();
      startStreamStatsTimer();
      flushOutboundQueue();
      const secureCtx = typeof self !== 'undefined' && self.isSecureContext !== false;
      const advertisedCodecs = computeAdvertisedCodecs({
        secureContext: secureCtx,
        hasVideoDecoder: typeof VideoDecoder !== 'undefined' && typeof EncodedVideoChunk !== 'undefined',
        h264Disabled: h264FallbackTriggered,
        preference: 'auto',
      });
      const helloCaps = [
        'frame_ack',
        'frame_ack_v2',
        'frame_envelope',
        'dirty_rects',
        ...(advertisedCodecs.includes('h264') ? ['h264'] : []),
        'x25519_aead',
        'op_hello',
      ];
      sendBinaryOpcode(
        Opcode.OP_HELLO,
        UTF8_ENCODER.encode(
          JSON.stringify({
            app_version: APP_VERSION,
            protocol_version: 3,
            capabilities: helloCaps,
          })
        )
      );
      sendBinaryOpcode(Opcode.OP_DISPLAY_ENUM, new Uint8Array(0));
      if (!isStreamRequested) {
        sendBinaryOpcode(
          Opcode.OP_VIEWPORT_RESIZE,
          UTF8_ENCODER.encode(JSON.stringify({ stream_enabled: false }))
        );
      }
    } else if (
      vaultHandshakePending &&
      (flags & 0x01) !== 0 &&
      payloadSlice.length === 91
    ) {
      const hsResp = sessionVault?.processHostChallenge(payloadSlice) || null;
      if (!hsResp) {
        authRejected = true;
        sessionAuthenticated = false;
        autoReconnectEnabled = false;
        clearAuthHandshakeTimer();
        resetVaultState();
        self.postMessage({
          type: 'JSON_FRAME',
          data: { event: 'ERROR', error: 'Host ECDH mutual cryptographic proof verification failed.' },
        });
        try {
          socket?.close(4001, 'ECDH mutual proof failed');
        } catch {
          // ignore
        }
        return;
      }
      outboundSeq = nextMonotonicSeq(outboundSeq);
      try {
        socket?.send(packFrame(Opcode.OP_AUTH, outboundSeq, hsResp));
      } catch {
        // Socket closed during handshake
      }
    } else if (vaultHandshakePending && (flags & 0x01) !== 0 && payloadSlice.length === 59) {
      authRejected = true;
      sessionAuthenticated = false;
      autoReconnectEnabled = false;
      clearAuthHandshakeTimer();
      resetVaultState();
      self.postMessage({
        type: 'JSON_FRAME',
        data: { event: 'ERROR', error: 'Rejected unauthenticated 59-byte ECDH challenge (MITM downgrade protection).' },
      });
      try {
        socket?.close(4001, 'ECDH downgrade rejected');
      } catch {
        // ignore
      }
      return;
    } else if (statusStr === 'OK_AUTHENTICATED' || statusStr === 'AUTH_OK') {
      startVaultHandshake();
    } else if (payloadSlice.length === 16 && !authChallengeResponded) {
      respondToBinaryAuthChallenge(payloadSlice, seq);
    } else if (payloadSlice.length > 0 && statusStr !== 'OK_AUTHENTICATED' && statusStr !== 'AUTH_OK') {
      authRejected = true;
      sessionAuthenticated = false;
      autoReconnectEnabled = false;
      clearAuthHandshakeTimer();
      resetVaultState();
      self.postMessage({ type: 'JSON_FRAME', data: { event: 'ERROR', error: statusStr } });
      try {
        socket?.close(4001, 'Authentication failed');
      } catch {
        // ignore
      }
    }
  } else if (effectiveOpcode === Opcode.OP_CLIP) {
    try {
      self.postMessage({
        type: 'JSON_FRAME',
        data: { event: 'CLIPBOARD_SYNC', text: UTF8_DECODER.decode(payloadSlice) },
      });
    } catch {
      // Ignore
    }
  } else if (effectiveOpcode === Opcode.OP_LLM_STREAM) {
    try {
      self.postMessage({
        type: 'JSON_FRAME',
        data: { event: 'LLM_STREAM', chunk: UTF8_DECODER.decode(payloadSlice), seq },
      });
    } catch {
      // Ignore
    }
  } else if (effectiveOpcode === Opcode.OP_DISPLAY_ENUM) {
    try {
      const parsedEnum = JSON.parse(UTF8_DECODER.decode(payloadSlice));
      self.postMessage({ type: 'JSON_FRAME', data: { event: 'DISPLAY_ENUM', ...parsedEnum } });
    } catch {
      // Ignore
    }
  } else if (effectiveOpcode === Opcode.OP_FRAME_SYNC) {
    try {
      const rawSync = UTF8_DECODER.decode(payloadSlice);
      const parsedSync = rawSync.startsWith('{') ? JSON.parse(rawSync) : { detail: rawSync };
      self.postMessage({ type: 'JSON_FRAME', data: { event: 'FRAME_SYNC', seq, ...parsedSync } });
    } catch {
      // Ignore
    }
  } else if (effectiveOpcode === Opcode.OP_ERR) {
    try {
      const errText = UTF8_DECODER.decode(payloadSlice);
      const parsedErr = errText.startsWith('{') ? JSON.parse(errText) : { error: errText };
      self.postMessage({ type: 'JSON_FRAME', data: { event: 'ERROR', ...parsedErr } });
    } catch {
      // Ignore
    }
  }
}

function dispatchBinaryBuffer(buffer: ArrayBuffer) {
  if (!socket || socket.readyState !== WebSocket.OPEN || !sessionAuthenticated || !vaultEstablished || !sessionVault) {
    return;
  }
  try {
    const dv = new DataView(buffer);
    const parsed = parseValidatedFrame(dv);
    if (!parsed.isValid || parsed.opcode === Opcode.OP_AUTH) return;
    if ((parsed.flags & 0x02) !== 0) {
      socket.send(buffer);
      return;
    }
    const body = new Uint8Array(buffer, HEADER_SIZE, parsed.payloadLength);
    sendBinaryOpcode(parsed.opcode, body);
  } catch {
    // send failed
  }
}

function dispatchJsonOrEncrypted(envelope: Record<string, unknown>) {
  if (!socket || socket.readyState !== WebSocket.OPEN || !sessionAuthenticated || !vaultEstablished || !sessionVault) {
    return;
  }
  const action = String(envelope.action || '').toUpperCase();
  if (action === 'EXECUTE_PROMPT') {
    const cmd = String(envelope.prompt || envelope.command || '');
    sendBinaryOpcode(Opcode.OP_SHELL, UTF8_ENCODER.encode(cmd));
    return;
  }
  if (action === 'APPROVAL_RESPONSE' || action === 'PANIC_KILL_ALL' || action === 'PANIC') {
    sendBinaryOpcode(Opcode.OP_HITL, UTF8_ENCODER.encode(JSON.stringify(envelope)));
    return;
  }
  if (action === 'CLIPBOARD_SYNC') {
    sendBinaryOpcode(Opcode.OP_CLIP, UTF8_ENCODER.encode(String(envelope.text || '')));
    return;
  }
  if (action === 'INPUT_EVENT' || action === 'PC_CONTROL') {
    sendBinaryOpcode(Opcode.OP_INPUT, UTF8_ENCODER.encode(JSON.stringify(envelope)));
    return;
  }
  sendBinaryOpcode(Opcode.OP_INPUT, UTF8_ENCODER.encode(JSON.stringify(envelope)));
}

function sendOrQueueJson(envelope: Record<string, unknown>) {
  if (socket && socket.readyState === WebSocket.OPEN && sessionAuthenticated && vaultEstablished && sessionVault) {
    try {
      dispatchJsonOrEncrypted(envelope);
    } catch {
      // send failed
    }
  } else if (autoReconnectEnabled || (socket && socket.readyState === WebSocket.OPEN && (!sessionAuthenticated || !vaultEstablished))) {
    if (outboundQueue.length < MAX_QUEUE_SIZE) {
      outboundQueue.push({ type: 'json', payload: envelope });
    }
  }
}

self.onmessage = (event: MessageEvent) => {
  const { type, payload } = event.data;

  switch (type) {
    case 'CONNECT': {
      autoReconnectEnabled = true;
      reconnectAttempts = 0;
      const nextUrl = payload?.url !== undefined ? String(payload.url) : currentUrl;
      const nextToken = payload?.token !== undefined ? String(payload.token) : currentToken;
      establishConnection(nextUrl, nextToken);
      break;
    }

    case 'RETRY_NOW':
    case 'NETWORK_ONLINE':
    case 'PAGE_VISIBLE': {
      if (type === 'NETWORK_ONLINE' || type === 'PAGE_VISIBLE') {
        if (
          !autoReconnectEnabled ||
          authRejected ||
          (socket && (socket.readyState === WebSocket.OPEN || socket.readyState === WebSocket.CONNECTING))
        ) {
          break;
        }
      }
      if (reconnectTimer) clearTimeout(reconnectTimer);
      reconnectAttempts = 0;
      autoReconnectEnabled = true;
      establishConnection(currentUrl, currentToken);
      break;
    }

    case 'DISCONNECT': {
      autoReconnectEnabled = false;
      isStreamRequested = false;
      sessionAuthenticated = false;
      authChallengeResponded = false;
      resetVaultState();
      packetReassembler.clear();
      resetStreamPipelineState();
      if (reconnectTimer) {
        clearTimeout(reconnectTimer);
        reconnectTimer = null;
      }
      clearConnectionWatchdog();
      clearAuthHandshakeTimer();
      stopHeartbeat();
      stopStreamStatsTimer();
      if (socket) {
        const oldSocket = socket;
        socket = null;
        try {
          oldSocket.onopen = null;
          oldSocket.onmessage = null;
          oldSocket.onerror = null;
          oldSocket.onclose = null;
          oldSocket.close(1000, 'User disconnect');
        } catch {
          // ignore
        }
      }
      outboundQueue.length = 0;
      self.postMessage({ type: 'STATUS', status: 'disconnected' });
      break;
    }

    case 'ATTACH_CANVAS': {
      const offscreen = payload?.canvas as OffscreenCanvas | undefined;
      if (offscreen) {
        fallbackQueue.clear();
        workerCanvas = offscreen;
        workerCtx = offscreen.getContext('2d', { alpha: false, desynchronized: true } as any) as OffscreenCanvasRenderingContext2D | null;
        canvasWidth = offscreen.width || 0;
        canvasHeight = offscreen.height || 0;
        baseImageReady = false;
        firstFrameNotified = false;
        if (workerCtx) {
          workerCtx.imageSmoothingEnabled = true;
          workerCtx.imageSmoothingQuality = 'high';
        }
        if (lastCachedSnapshotFrame && workerCtx) {
          const w = lastCachedSnapshotWidth || lastCachedSnapshotFrame.width;
          const h = lastCachedSnapshotHeight || lastCachedSnapshotFrame.height;
          ensureWorkerCanvasSize(w, h);
          workerCtx.drawImage(lastCachedSnapshotFrame, 0, 0, w, h);
          baseImageReady = true;
          recordDecodeCompletion(1000, activeCodec !== 'none' ? activeCodec : 'h264', w, h);
        } else if (lastFullImageBytes && lastFullImageBytes.byteLength > 0 && workerCtx && typeof createImageBitmap === 'function') {
          const cachedMime = lastFullImageMime;
          void decodeImageToDrawable(lastFullImageBytes, cachedMime)
            .then((drawable) => {
              if (!workerCanvas || !workerCtx) {
                safeCloseDrawable(drawable);
                return;
              }
              const w = 'displayWidth' in drawable ? drawable.displayWidth : drawable.width;
              const h = 'displayHeight' in drawable ? drawable.displayHeight : drawable.height;
              scheduleWorkerPresent(drawable, w, h, cachedMime === 'image/webp' ? 'webp' : 'jpeg', 1000);
            })
            .catch(() => {});
        }
        if (sessionAuthenticated && vaultEstablished) {
          isStreamRequested = true;
          if (!baseImageReady || needsH264Keyframe) {
            requestKeyframeResync(true);
          }
        }
        self.postMessage({ type: 'CANVAS_ATTACHED' });
      }
      break;
    }

    case 'DETACH_CANVAS': {
      workerCanvas = null;
      workerCtx = null;
      canvasWidth = 0;
      canvasHeight = 0;
      isStreamRequested = false;
      resetStreamPipelineState();
      break;
    }

    case 'RETRY_H264': {
      h264FailureTracker.reset();
      h264FallbackTriggered = false;
      resetVideoDecoder();
      void probeVideoDecoderSupport().then(() => {
        if (sessionAuthenticated && vaultEstablished && isStreamRequested) {
          requestKeyframeResync(true);
        }
      });
      break;
    }

    case 'PROBE_CODECS': {
      void probeVideoDecoderSupport();
      break;
    }

    case 'FRAME_ACK_MAIN': {
      const seq = Number(payload?.seq || 0);
      const decodeTimeUs = Number(payload?.decodeTimeUs || 0);
      const queueDepth = Number(payload?.queueDepth || 0);
      const mainDropped = Number(payload?.droppedDelta || 0);
      if (mainDropped > 0) {
        droppedFramesTotal += mainDropped;
        droppedDelta += mainDropped;
      }
      if (decodeTimeUs > 0) {
        const decodeMs = decodeTimeUs / 1000;
        decodeMsEwma = decodeMsEwma === 0 ? decodeMs : decodeMsEwma * 0.8 + decodeMs * 0.2;
      }
      if (!payload?.skipStatsCount) {
        presentedFramesWindow++;
      }
      if (seq > 0) {
        sendFrameAck(seq, decodeTimeUs, queueDepth);
      }
      break;
    }

    case 'CAPTURE_SNAPSHOT': {
      const reqId = String(payload?.reqId || '');
      const quality = typeof payload?.quality === 'number' ? payload.quality : 0.92;
      if (workerCanvas && baseImageReady && canvasWidth > 0 && canvasHeight > 0 && typeof workerCanvas.convertToBlob === 'function') {
        void workerCanvas
          .convertToBlob({ type: 'image/jpeg', quality })
          .then((blob) => blob.arrayBuffer())
          .then((buffer) => {
            (self as unknown as Worker).postMessage(
              { type: 'SNAPSHOT_RESULT', reqId, buffer, width: canvasWidth, height: canvasHeight },
              [buffer]
            );
          })
          .catch(() => {
            self.postMessage({ type: 'SNAPSHOT_RESULT', reqId, buffer: null });
          });
      } else if (lastCachedSnapshotFrame && typeof OffscreenCanvas !== 'undefined') {
        try {
          const snapW = lastCachedSnapshotWidth || lastCachedSnapshotFrame.width;
          const snapH = lastCachedSnapshotHeight || lastCachedSnapshotFrame.height;
          const tmp = new OffscreenCanvas(snapW, snapH);
          const ctx = tmp.getContext('2d');
          if (!ctx) throw new Error('No 2d ctx');
          ctx.drawImage(lastCachedSnapshotFrame, 0, 0, snapW, snapH);
          void tmp
            .convertToBlob({ type: 'image/jpeg', quality })
            .then((blob) => blob.arrayBuffer())
            .then((buffer) => {
              (self as unknown as Worker).postMessage(
                { type: 'SNAPSHOT_RESULT', reqId, buffer, width: snapW, height: snapH },
                [buffer]
              );
            })
            .catch(() => {
              self.postMessage({ type: 'SNAPSHOT_RESULT', reqId, buffer: null });
            });
        } catch {
          self.postMessage({ type: 'SNAPSHOT_RESULT', reqId, buffer: null });
        }
      } else if (lastFullImageBytes && lastFullImageBytes.byteLength > 0) {
        const buffer = lastFullImageBytes.slice().buffer as ArrayBuffer;
        (self as unknown as Worker).postMessage(
          { type: 'SNAPSHOT_RESULT', reqId, buffer, width: canvasWidth, height: canvasHeight },
          [buffer]
        );
      } else {
        self.postMessage({ type: 'SNAPSHOT_RESULT', reqId, buffer: null });
      }
      break;
    }

    case 'SEND_JSON': {
      if (payload?.action === 'AUTHENTICATE') {
        break;
      }
      outboundSeq = nextMonotonicSeq(outboundSeq);
      const seqNum = outboundSeq;
      const envelope: Record<string, unknown> = {
        ...payload,
        _seq: seqNum,
        _nonce: `${Date.now()}-${seqNum}`,
      };

      if (
        payload?.action === 'APPROVAL_RESPONSE' &&
        payload?.approved === true &&
        typeof payload?.challenge_nonce === 'string' &&
        payload.challenge_nonce.length > 0 &&
        currentToken.trim().length > 0
      ) {
        const approvalId = String(payload.approval_id || payload.command_id || '');
        const proofInput = `${approvalId}:${payload.challenge_nonce}:${String(payload.command ?? '')}`;
        const hmacHex = hmacSha256HexSync(currentToken.trim(), proofInput);
        sendOrQueueJson({
          ...envelope,
          signature: hmacHex,
          approval_hmac: hmacHex,
        });
        break;
      }

      sendOrQueueJson(envelope);
      break;
    }

    case 'SEND_BINARY': {
      if (!(payload?.buffer instanceof ArrayBuffer)) break;
      if (socket && socket.readyState === WebSocket.OPEN && sessionAuthenticated && vaultEstablished && sessionVault) {
        dispatchBinaryBuffer(payload.buffer);
      } else if (autoReconnectEnabled || (socket && socket.readyState === WebSocket.OPEN && (!sessionAuthenticated || !vaultEstablished))) {
        if (outboundQueue.length < MAX_QUEUE_SIZE) {
          outboundQueue.push({ type: 'binary', payload: payload.buffer });
        }
      }
      break;
    }

    case 'SEND_OPCODE_BYTES': {
      const rawOpcode = Number(payload?.opcode);
      if (!Number.isInteger(rawOpcode) || rawOpcode <= 0 || rawOpcode > 0xff || rawOpcode === Opcode.OP_AUTH) {
        return;
      }
      const opcode = rawOpcode & 0xff;
      const bytes = payload?.bytes instanceof Uint8Array
        ? payload.bytes
        : payload?.buffer instanceof ArrayBuffer
        ? new Uint8Array(payload.buffer)
        : null;
      if (!bytes || bytes.byteLength > MAX_PAYLOAD_SIZE) return;
      if (socket && socket.readyState === WebSocket.OPEN && sessionAuthenticated && vaultEstablished && sessionVault) {
        sendBinaryOpcode(opcode, bytes);
      }
      break;
    }

    case 'SEND_OPCODE': {
      const rawOpcode = Number(payload?.opcode);
      if (!Number.isInteger(rawOpcode) || rawOpcode <= 0 || rawOpcode > 0xff || rawOpcode === Opcode.OP_AUTH) {
        return;
      }
      const opcode = rawOpcode & 0xff;
      let rawObj: Record<string, unknown> | null = null;
      let rawText: string;
      if (typeof payload.data === 'string') {
        rawText = payload.data;
        if (opcode === Opcode.OP_VIEWPORT_RESIZE && rawText.trim().startsWith('{')) {
          try {
            rawObj = JSON.parse(rawText);
          } catch {
            rawObj = null;
          }
        }
      } else {
        rawObj = (payload.data || {}) as Record<string, unknown>;
        rawText = JSON.stringify(rawObj);
      }

      if (opcode === Opcode.OP_VIEWPORT_RESIZE && rawObj) {
        if (typeof rawObj.stream_enabled === 'boolean') {
          isStreamRequested = rawObj.stream_enabled;
          if (!rawObj.stream_enabled) {
            imageQueue.length = 0;
            needsH264Keyframe = true;
          }
        }
        if (typeof rawObj.width === 'number' || typeof rawObj.height === 'number') {
          needsH264Keyframe = true;
        }
      }

      const bodyBytes = UTF8_ENCODER.encode(rawText);
      if (bodyBytes.length > MAX_PAYLOAD_SIZE) {
        return;
      }

      if (socket && socket.readyState === WebSocket.OPEN && sessionAuthenticated && vaultEstablished && sessionVault) {
        if (opcode === Opcode.OP_FRAME_SYNC) {
          const now = performance.now();
          if (now - lastKeyframeSyncAt < 250) {
            break;
          }
          lastKeyframeSyncAt = now;
        }
        sendBinaryOpcode(opcode, bodyBytes);
      } else if (autoReconnectEnabled || (socket && socket.readyState === WebSocket.OPEN && (!sessionAuthenticated || !vaultEstablished))) {
        if (outboundQueue.length < MAX_QUEUE_SIZE) {
          outboundQueue.push({ type: 'opcode', opcode, payload: bodyBytes });
        }
      }
      break;
    }
  }
};
