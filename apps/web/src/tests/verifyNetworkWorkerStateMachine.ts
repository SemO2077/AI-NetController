/**
 * Unit tests for streaming state-machine helpers, WebCodecs H.264 lifecycle,
 * OffscreenCanvas gating, ImageBitmap disposal, normalized input coords,
 * HiDPI preset capping, and ImageDecoder transient error recovery.
 *
 * Run: npx tsx apps/web/src/tests/verifyNetworkWorkerStateMachine.ts
 */

import assert from 'node:assert/strict';
import {
  FallbackDecodeQueue,
  H264FailureTracker,
  ImageDecoderFailureTracker,
  computeAdvertisedCodecs,
  computeNegotiatedResolution,
  computeNormalizedPointerCoords,
  isDeviceReachableForStream,
  needsH264Reconfigure,
  nextMonotonicSeq,
  publishOrDisposeBitmaps,
  resolveH264TargetCodec,
  shouldDropH264Delta,
  shouldSendStreamEnabled,
  shouldTriggerWatchdogSync,
} from '../utils/streamStateMachine';
import {
  isDeviceRemembered,
  saveAuthToken,
  getStoredAuthToken,
  setRememberDevice,
} from '../services/securityService';

let passed = 0;

function test(name: string, fn: () => void): void {
  fn();
  passed += 1;
  console.log(`  PASS: ${name}`);
}

console.log('=== Verifying Network Worker & Streaming State Machine ===');

// 1. P0-1: IDR avc1.64002A -> delta spsCodec=null stays on H.264 without reset
test('P0-1: IDR avc1.64002A followed by delta spsCodec=null keeps configured codec without reset', () => {
  const supportedAvcCodec = 'avc1.424020'; // Baseline L3.2 fallback from probe
  // Frame #1: IDR carrying High Profile L4.2 SPS
  const idrTarget = resolveH264TargetCodec('avc1.64002A', null, supportedAvcCodec);
  assert.equal(idrTarget, 'avc1.64002A');
  assert.equal(
    needsH264Reconfigure({ configured: false, codec: null, width: 0, height: 0 }, idrTarget, 1920, 1080),
    true
  );

  // Decoder is now configured with avc1.64002A @ 1920x1080
  const state = { configured: true, codec: 'avc1.64002A', width: 1920, height: 1080 };

  // Frame #2: Delta P-frame has spsCodec = null
  const deltaTarget = resolveH264TargetCodec(null, state.codec, supportedAvcCodec);
  assert.equal(deltaTarget, 'avc1.64002A', 'Must preserve configured SPS codec on delta frames');
  assert.equal(
    needsH264Reconfigure(state, deltaTarget, 1920, 1080),
    false,
    'Must NOT reset/reconfigure VideoDecoder on Frame #2'
  );
  assert.equal(shouldDropH264Delta(false, false), false, 'Delta frame must be decoded normally');
});

// 2. P0-1: Mid-stream resolution change cleanly awaits next IDR instead of throwing DataError
test('P0-1: mid-stream resolution change reconfigures and drops stale delta cleanly', () => {
  const state = { configured: true, codec: 'avc1.64002A', width: 1920, height: 1080 };
  const targetCodec = resolveH264TargetCodec(null, state.codec, 'avc1.424020');
  assert.equal(needsH264Reconfigure(state, targetCodec, 2560, 1440), true);

  // After reconfigure, needsH264Keyframe is set true -> delta must be dropped cleanly
  assert.equal(shouldDropH264Delta(true, false), true);
  // Next IDR clears keyframe gate
  assert.equal(shouldDropH264Delta(true, true), false);
});

// 3. H.264 failure threshold & manual retry
test('H264FailureTracker only disables after >=3 consecutive failures and allows manual reset', () => {
  const tracker = new H264FailureTracker(3);
  assert.equal(tracker.recordFailure(), false);
  assert.equal(tracker.recordFailure(), false);
  assert.equal(tracker.disabled, false);

  // Success resets consecutive count
  tracker.recordSuccess();
  assert.equal(tracker.consecutiveFailures, 0);
  assert.equal(tracker.recordFailure(), false);
  assert.equal(tracker.recordFailure(), false);
  assert.equal(tracker.recordFailure(), true);
  assert.equal(tracker.disabled, true);

  // Manual retry
  tracker.reset();
  assert.equal(tracker.disabled, false);
  assert.equal(tracker.consecutiveFailures, 0);
});

// 4. ImageDecoder transient error tolerance
test('ImageDecoderFailureTracker tolerates transient corrupt frames per MIME', () => {
  const tracker = new ImageDecoderFailureTracker(3);
  assert.equal(tracker.isAllowed('image/jpeg'), true);
  assert.equal(tracker.recordFailure('image/jpeg'), false);
  assert.equal(tracker.recordFailure('image/jpeg'), false);
  assert.equal(tracker.isAllowed('image/jpeg'), true, 'Must stay enabled after 2 transient errors');

  tracker.recordSuccess('image/jpeg');
  assert.equal(tracker.recordFailure('image/jpeg'), false);
  assert.equal(tracker.recordFailure('image/jpeg'), false);
  assert.equal(tracker.isAllowed('image/jpeg'), true);
  assert.equal(tracker.recordFailure('image/jpeg'), true);
  assert.equal(tracker.isAllowed('image/jpeg'), false, 'Disabled after 3 consecutive failures');
  assert.equal(tracker.isAllowed('image/webp'), true, 'Other MIME unaffected');
});

// 5. FallbackDecodeQueue serialization & latest-frame-wins depth 1
test('FallbackDecodeQueue coalesces full frames (depth 1) and bounds dirty-rect tiles (cap 3)', () => {
  const q = new FallbackDecodeQueue<{ seq: number }, { seq: number }>(3);
  assert.equal(q.depth, 0);

  const f1 = q.enqueueFull({ seq: 1 });
  assert.equal(f1.supersededFull, null);
  assert.equal(q.depth, 1);

  const f2 = q.enqueueFull({ seq: 2 });
  assert.equal(f2.supersededFull?.seq, 1, 'Previous full frame must be superseded and returned');
  assert.equal(q.depth, 1);

  const t1 = q.enqueueTiles({ seq: 3 });
  const t2 = q.enqueueTiles({ seq: 4 });
  const t3 = q.enqueueTiles({ seq: 5 });
  assert.equal(t1.accepted && t2.accepted && t3.accepted, true);
  assert.equal(q.tileQueue.length, 3);

  const overflow = q.enqueueTiles({ seq: 6 });
  assert.equal(overflow.accepted, false);
  assert.equal(overflow.needsResync, true);
  assert.equal(overflow.droppedTiles.length, 4);
  assert.equal(q.tileQueue.length, 0);
});

// 6. P0-4: ATTACH_CANVAS / stream_enabled gate + unsubscribed ImageBitmap.close()
test('P0-4: stream_enabled gated on canvasSettled and unsubscribed ImageBitmaps are closed', () => {
  assert.equal(
    shouldSendStreamEnabled({
      isOpen: true,
      hasDevice: true,
      isDeviceOnline: true,
      isWsReady: true,
      isPaused: false,
      isTabHidden: false,
      canvasSettled: false,
    }),
    false,
    'Must NOT enable stream before canvas attachment settles'
  );
  assert.equal(
    shouldSendStreamEnabled({
      isOpen: true,
      hasDevice: true,
      isDeviceOnline: true,
      isWsReady: true,
      isPaused: false,
      isTabHidden: false,
      canvasSettled: true,
    }),
    true
  );

  let closedCount = 0;
  let dispatched = false;
  const mockBmp = { close: () => { closedCount += 1; } };
  const okZero = publishOrDisposeBitmaps(0, [mockBmp, mockBmp], () => { dispatched = true; });
  assert.equal(okZero, false);
  assert.equal(dispatched, false);
  assert.equal(closedCount, 2, 'Unsubscribed bitmaps MUST be closed to prevent GPU leaks');

  const okSub = publishOrDisposeBitmaps(1, [mockBmp], () => { dispatched = true; });
  assert.equal(okSub, true);
  assert.equal(dispatched, true);
  assert.equal(closedCount, 2, 'Subscribed bitmaps ownership passes to subscriber');
});

// 7. OP_HELLO codec advertisement (no webp; h264 only on SecureContext + VideoDecoder)
test('computeAdvertisedCodecs omits webp and gates h264 on SecureContext + VideoDecoder', () => {
  assert.deepEqual(
    computeAdvertisedCodecs({ secureContext: false, hasVideoDecoder: true, h264Disabled: false }),
    ['jpeg']
  );
  assert.deepEqual(
    computeAdvertisedCodecs({ secureContext: true, hasVideoDecoder: false, h264Disabled: false }),
    ['jpeg']
  );
  assert.deepEqual(
    computeAdvertisedCodecs({ secureContext: true, hasVideoDecoder: true, h264Disabled: true }),
    ['jpeg']
  );
  assert.deepEqual(
    computeAdvertisedCodecs({ secureContext: true, hasVideoDecoder: true, h264Disabled: false }),
    ['h264', 'jpeg']
  );
  assert.deepEqual(
    computeAdvertisedCodecs({ secureContext: true, hasVideoDecoder: true, h264Disabled: false, preference: 'jpeg' }),
    ['jpeg']
  );
  assert.deepEqual(
    computeAdvertisedCodecs({ secureContext: true, hasVideoDecoder: true, h264Disabled: false, preference: 'sharp' }),
    ['jpeg']
  );
});

// 8. P0-3: isDeviceOnline Catch-22 eliminated
test('P0-3: isDeviceReachableForStream returns true when isWsReady && !hasFrame', () => {
  assert.equal(isDeviceReachableForStream({ isOnline: false }, true), true);
  assert.equal(isDeviceReachableForStream({ isOnline: false }, false), false);
  assert.equal(isDeviceReachableForStream({ isOnline: true }, false), true);
  assert.equal(isDeviceReachableForStream({ status: 'Online' }, false), true);
  assert.equal(isDeviceReachableForStream(null, true), false);
});

// 9. P0-5: Normalized pointer coordinates across multi-monitor & scaled viewports
test('P0-5: computeNormalizedPointerCoords maps scaled/offset rects into clamped [0,1]', () => {
  const rect = { left: 100, top: 50, width: 1280, height: 720 };
  const center = computeNormalizedPointerCoords(740, 410, rect);
  assert.equal(center.nx, 0.5);
  assert.equal(center.ny, 0.5);
  assert.equal(center.xPct, 50);
  assert.equal(center.yPct, 50);

  const corner = computeNormalizedPointerCoords(420, 230, rect);
  assert.equal(corner.nx, 0.25);
  assert.equal(corner.ny, 0.25);

  const outOfBounds = computeNormalizedPointerCoords(-50, 9999, rect);
  assert.equal(outOfBounds.nx, 0);
  assert.equal(outOfBounds.ny, 1);
});

// 10. HiDPI preset cap enforcement
test('computeNegotiatedResolution respects explicit user preset cap on HiDPI displays', () => {
  const r720 = computeNegotiatedResolution({
    presetMaxW: 1280,
    srcWidth: 2560,
    srcHeight: 1440,
    stageWidth: 1100,
    dpr: 2, // Would have inflated to ~2200px before fix!
    zoomFactor: 1.5,
  });
  assert.ok(r720.width <= 1280, `720p cap violated: got width=${r720.width}`);
  assert.equal(r720.width % 2, 0);
  assert.equal(r720.height % 2, 0);

  const r480 = computeNegotiatedResolution({
    presetMaxW: 854,
    srcWidth: 1920,
    srcHeight: 1080,
    stageWidth: 1440,
    dpr: 3,
  });
  assert.ok(r480.width <= 854, `480p cap violated: got width=${r480.width}`);

  const rNative = computeNegotiatedResolution({
    presetMaxW: 3840,
    isNative: true,
    srcWidth: 2560,
    srcHeight: 1440,
  });
  assert.equal(rNative.width, 2560);
  assert.equal(rNative.height, 1440);
});

// 11. Stall watchdog silent on healthy static desktops
test('shouldTriggerWatchdogSync does not spam OP_FRAME_SYNC on healthy static desktop', () => {
  assert.equal(
    shouldTriggerWatchdogSync({
      hasFrame: true,
      isPaused: false,
      isTabHidden: false,
      wsConnected: true,
      heartbeatHealthy: true,
      activeDecodeErrors: 0,
      lastFrameAtMs: 1000,
      lastSyncAtMs: 0,
      nowMs: 60000, // 59s static desktop
    }),
    false
  );
  assert.equal(
    shouldTriggerWatchdogSync({
      hasFrame: true,
      isPaused: false,
      isTabHidden: false,
      wsConnected: true,
      heartbeatHealthy: true,
      activeDecodeErrors: 2,
      lastFrameAtMs: 1000,
      lastSyncAtMs: 0,
      nowMs: 10000,
    }),
    true
  );
});

// 12. Monotonic sequence past 2^32 (no 32-bit wrap to 1)
test('nextMonotonicSeq advances past 2^32 without wrapping to 1', () => {
  const afterWrap = nextMonotonicSeq(0xffffffff);
  assert.equal(afterWrap, 0x100000000);
  assert.ok(afterWrap > 0xffffffff);
});

// 13. Opt-in remember-device helper in securityService (in-memory Node fallback)
test('securityService remember-device flag & scoped token persistence', () => {
  const hostA = 'ws://192.168.1.50:8765';
  const hostB = 'ws://192.168.1.51:8765';
  saveAuthToken('token-A', hostA, true);
  saveAuthToken('token-B', hostB, false);
  assert.equal(isDeviceRemembered(hostA), true);
  assert.equal(isDeviceRemembered(hostB), false);
  assert.equal(getStoredAuthToken(hostA), 'token-A');
  assert.equal(getStoredAuthToken(hostB), 'token-B');
  setRememberDevice(hostA, false);
  assert.equal(isDeviceRemembered(hostA), false);
});

console.log(`ALL ${passed} TESTS PASSED`);
