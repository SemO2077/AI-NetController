/**
 * Pure, DOM-free streaming state-machine & math helpers shared by:
 *  - apps/web/src/workers/networkWorker.ts
 *  - apps/web/src/components/modals/ScreenViewerModal.tsx (and stream/* subcomponents)
 *  - apps/web/src/tests/verifyNetworkWorkerStateMachine.ts
 */

export type CodecPreference = 'auto' | 'h264' | 'jpeg' | 'sharp';

export interface H264ConfigState {
  configured: boolean;
  codec: string | null;
  width: number;
  height: number;
}

/**
 * Resolves the target AVC codec string for `ensureVideoDecoder`.
 * Preserves the currently configured SPS codec on delta frames where `codecOverride`
 * is null, preventing spurious decoder resets on Frame #2 for non-Baseline streams.
 */
export function resolveH264TargetCodec(
  codecOverride: string | null | undefined,
  configuredCodec: string | null | undefined,
  supportedAvcCodec: string | null | undefined
): string | null {
  return codecOverride || configuredCodec || supportedAvcCodec || null;
}

/**
 * Returns true when the WebCodecs VideoDecoder must be (re)configured
 * due to missing configuration, codec change, or positive dimension change.
 */
export function needsH264Reconfigure(
  state: H264ConfigState,
  targetCodec: string | null,
  width: number,
  height: number
): boolean {
  if (!targetCodec) return false;
  if (!state.configured || state.codec !== targetCodec) return true;
  if (width > 0 && state.width !== width) return true;
  if (height > 0 && state.height !== height) return true;
  return false;
}

/**
 * Returns true when an incoming H.264 delta chunk must be dropped cleanly
 * (e.g., immediately after configure() or a mid-stream resolution change)
 * instead of throwing WebCodecs DataError.
 */
export function shouldDropH264Delta(needsKeyframe: boolean, isKeyframe: boolean): boolean {
  return needsKeyframe && !isKeyframe;
}

/**
 * Tracks consecutive H.264 unrendered/error failures.
 * Only disables H.264 permanently after `threshold` (default 3) consecutive failures,
 * and allows manual retry via `reset()`.
 */
export class H264FailureTracker {
  public consecutiveFailures = 0;
  public disabled = false;
  private readonly threshold: number;

  constructor(threshold = 3) {
    this.threshold = Math.max(1, threshold);
  }

  recordSuccess(): void {
    this.consecutiveFailures = 0;
  }

  recordFailure(): boolean {
    this.consecutiveFailures += 1;
    if (this.consecutiveFailures >= this.threshold) {
      this.disabled = true;
    }
    return this.disabled;
  }

  reset(): void {
    this.consecutiveFailures = 0;
    this.disabled = false;
  }
}

/**
 * Tracks consecutive ImageDecoder failures per MIME type.
 * Prevents a single corrupt frame from disabling ImageDecoder for the whole session.
 */
export class ImageDecoderFailureTracker {
  private readonly counts = new Map<string, number>();
  private readonly disabledSet = new Set<string>();
  private readonly threshold: number;

  constructor(threshold = 3) {
    this.threshold = Math.max(1, threshold);
  }

  isAllowed(mime: string): boolean {
    return !this.disabledSet.has(mime);
  }

  recordSuccess(mime: string): void {
    this.counts.set(mime, 0);
  }

  recordFailure(mime: string): boolean {
    const next = (this.counts.get(mime) ?? 0) + 1;
    this.counts.set(mime, next);
    if (next >= this.threshold) {
      this.disabledSet.add(mime);
      return true;
    }
    return false;
  }

  reset(mime?: string): void {
    if (mime) {
      this.counts.delete(mime);
      this.disabledSet.delete(mime);
    } else {
      this.counts.clear();
      this.disabledSet.clear();
    }
  }
}

/**
 * Serialized fallback decode queue (for non-OffscreenCanvas environments).
 *  - Full frames: latest-frame-wins depth 1 (returns any superseded item for cleanup).
 *  - Dirty-rect tiles: ordered FIFO queue capped at `maxTiles`. Overflow drops stale deltas and asks for IDR/keyframe resync.
 */
export class FallbackDecodeQueue<TFull, TTile> {
  public pendingFull: TFull | null = null;
  public readonly tileQueue: TTile[] = [];
  private readonly maxTiles: number;

  constructor(maxTiles = 3) {
    this.maxTiles = Math.max(1, maxTiles);
  }

  get depth(): number {
    return (this.pendingFull !== null ? 1 : 0) + this.tileQueue.length;
  }

  enqueueFull(frame: TFull): { supersededFull: TFull | null; droppedTiles: TTile[] } {
    const supersededFull = this.pendingFull;
    const droppedTiles = this.tileQueue.splice(0, this.tileQueue.length);
    this.pendingFull = frame;
    return { supersededFull, droppedTiles };
  }

  enqueueTiles(tile: TTile): { accepted: boolean; droppedTiles: TTile[]; needsResync: boolean } {
    if (this.tileQueue.length >= this.maxTiles) {
      const droppedTiles = this.tileQueue.splice(0, this.tileQueue.length);
      droppedTiles.push(tile);
      return { accepted: false, droppedTiles, needsResync: true };
    }
    this.tileQueue.push(tile);
    return { accepted: true, droppedTiles: [], needsResync: false };
  }

  shiftNext(): { kind: 'tile'; item: TTile } | { kind: 'full'; item: TFull } | null {
    if (this.tileQueue.length > 0) {
      return { kind: 'tile', item: this.tileQueue.shift()! };
    }
    if (this.pendingFull !== null) {
      const item = this.pendingFull;
      this.pendingFull = null;
      return { kind: 'full', item };
    }
    return null;
  }

  clear(): { full: TFull | null; tiles: TTile[] } {
    const full = this.pendingFull;
    this.pendingFull = null;
    const tiles = this.tileQueue.splice(0, this.tileQueue.length);
    return { full, tiles };
  }
}

/**
 * Computes the codec list advertised in `OP_HELLO` and `OP_VIEWPORT_RESIZE`.
 * Only advertises `'h264'` in SecureContext with WebCodecs VideoDecoder available.
 * Never advertises unsupported `'webp'`.
 */
export function computeAdvertisedCodecs(opts: {
  secureContext: boolean;
  hasVideoDecoder: boolean;
  h264Disabled: boolean;
  preference?: CodecPreference;
}): string[] {
  const pref = opts.preference ?? 'auto';
  const canH264 = opts.secureContext && opts.hasVideoDecoder && !opts.h264Disabled;
  if (pref === 'jpeg' || pref === 'sharp') {
    return ['jpeg'];
  }
  if (pref === 'h264') {
    return canH264 ? ['h264', 'jpeg'] : ['jpeg'];
  }
  return canH264 ? ['h264', 'jpeg'] : ['jpeg'];
}

/**
 * Determines whether a host device should be treated as online/reachable for streaming.
 * Active authenticated WS (`isWsReady`) is immediately considered online — fixing the
 * `(isWsReady && hasFrame)` Catch-22 for newly paired / localhost hosts.
 */
export function isDeviceReachableForStream(
  device: { isOnline?: boolean; status?: string } | null | undefined,
  isWsReady: boolean
): boolean {
  if (!device) return false;
  return Boolean(device.isOnline || device.status === 'Online' || isWsReady);
}

/**
 * Gates sending `stream_enabled: true` until the canvas attachment has settled
 * so initial keyframes are never decoded with zero subscribers.
 */
export function shouldSendStreamEnabled(params: {
  isOpen: boolean;
  hasDevice: boolean;
  isDeviceOnline: boolean;
  isWsReady: boolean;
  isPaused: boolean;
  isTabHidden: boolean;
  canvasSettled: boolean;
}): boolean {
  return Boolean(
    params.isOpen &&
      params.hasDevice &&
      params.isDeviceOnline &&
      params.isWsReady &&
      !params.isPaused &&
      !params.isTabHidden &&
      params.canvasSettled
  );
}

/**
 * Computes clamped display percentage `[0, 100]` and normalized `[0, 1]` coordinates
 * for multi-monitor & scaled viewport parity with `packAbsMouseMove` / daemon `_mapNormalizedXy`.
 */
export function computeNormalizedPointerCoords(
  clientX: number,
  clientY: number,
  rect: { left: number; top: number; width: number; height: number } | null | undefined
): { xPct: number; yPct: number; nx: number; ny: number } {
  if (!rect || rect.width <= 0 || rect.height <= 0) {
    return { xPct: 50, yPct: 50, nx: 0.5, ny: 0.5 };
  }
  const nx = Math.max(0, Math.min(1, (clientX - rect.left) / rect.width));
  const ny = Math.max(0, Math.min(1, (clientY - rect.top) / rect.height));
  return {
    xPct: nx * 100,
    yPct: ny * 100,
    nx: Math.round(nx * 10000) / 10000,
    ny: Math.round(ny * 10000) / 10000,
  };
}

/**
 * Computes negotiated stream width/height honoring the user's explicit preset ceiling.
 * HiDPI `dpr` and stage size NEVER inflate a user-selected `480p`/`720p`/`1080p` preset
 * above its configured maximum width (`presetMaxW`). When `isNative` is true, it tracks
 * the monitor's native dimensions capped at 3840x2160.
 */
export function computeNegotiatedResolution(params: {
  presetMaxW: number;
  isNative?: boolean;
  srcWidth: number;
  srcHeight: number;
  zoomFactor?: number;
  stageWidth?: number;
  dpr?: number;
}): { width: number; height: number } {
  const srcW = params.srcWidth > 0 ? params.srcWidth : 1920;
  const srcH = params.srcHeight > 0 ? params.srcHeight : 1080;
  const srcAspect = Math.max(0.25, srcW / Math.max(1, srcH));

  let maxAllowedW: number;
  if (params.isNative) {
    maxAllowedW = Math.min(3840, Math.max(320, Math.round(srcW)));
  } else {
    const capW = Math.min(3840, Math.max(320, Math.round(params.presetMaxW)));
    const safeDpr = Math.min(3, Math.max(1, params.dpr ?? 1));
    const stageBoostW =
      params.stageWidth && params.stageWidth > 0
        ? Math.round(params.stageWidth * safeDpr * Math.max(1, params.zoomFactor ?? 1))
        : capW;
    // Strictly honor the explicit user preset cap (never inflate 480p/720p/1080p on HiDPI displays)
    if (!params.stageWidth || params.stageWidth <= 0) {
      maxAllowedW = capW;
    } else {
      maxAllowedW = Math.min(capW, Math.max(Math.min(capW, 640), stageBoostW));
    }
  }

  let targetW = maxAllowedW;
  let targetH = Math.round(targetW / srcAspect);
  if (targetH > 2160) {
    targetH = 2160;
    targetW = Math.round(targetH * srcAspect);
  }
  targetW = Math.max(320, Math.min(3840, targetW & ~1));
  targetH = Math.max(180, Math.min(2160, targetH & ~1));
  return { width: targetW, height: targetH };
}

/**
 * Watchdog guard that prevents spamming `OP_FRAME_SYNC` every 5s on static desktops.
 * Triggers recovery ONLY when:
 *  - stream is active & not paused/hidden & WS is healthy, AND
 *  - either active decode errors were reported, OR the worker has explicitly stalled
 *    with a missed heartbeat / prolonged gap during active motion (> 15s only when
 *    explicitly marked unhealthy). On a healthy static desktop, returns false.
 */
export function shouldTriggerWatchdogSync(params: {
  hasFrame: boolean;
  isPaused: boolean;
  isTabHidden: boolean;
  wsConnected: boolean;
  heartbeatHealthy: boolean;
  activeDecodeErrors: number;
  lastFrameAtMs: number;
  lastSyncAtMs: number;
  nowMs: number;
}): boolean {
  if (!params.hasFrame || params.isPaused || params.isTabHidden || !params.wsConnected) {
    return false;
  }
  if (params.nowMs - params.lastSyncAtMs < 5000) {
    return false;
  }
  if (params.activeDecodeErrors > 0) {
    return true;
  }
  if (!params.heartbeatHealthy && params.lastFrameAtMs > 0 && params.nowMs - params.lastFrameAtMs >= 5000) {
    return true;
  }
  return false;
}

/**
 * Safely advances an outbound sequence counter as a strictly increasing 53-bit integer
 * so AEAD nonces never wrap back to 1 after 2^32 packets and trip `WebCryptoVault.txSeq`.
 */
export function nextMonotonicSeq(current: number): number {
  if (!Number.isFinite(current) || current < 0 || current >= Number.MAX_SAFE_INTEGER - 1) {
    return 1;
  }
  return Math.trunc(current) + 1;
}

/**
 * Helper to close an ImageBitmap safely if it supports `.close()`.
 */
export function safeCloseDrawable(drawable: { close?: () => void } | null | undefined): void {
  if (!drawable || typeof drawable.close !== 'function') return;
  try {
    drawable.close();
  } catch {
    // ignore already-closed or detached bitmap errors
  }
}

/**
 * Closes all ImageBitmap tiles when a publish event has zero subscribers.
 */
export function publishOrDisposeBitmaps<T extends { close?: () => void }>(
  subscriberCount: number,
  bitmaps: T[],
  dispatch: () => void
): boolean {
  if (subscriberCount <= 0) {
    for (let i = 0; i < bitmaps.length; i++) {
      safeCloseDrawable(bitmaps[i]);
    }
    return false;
  }
  dispatch();
  return true;
}
