/**
 * AI NetController - Streaming Protocol v2, Crypto Speed & Reassembly Verification Suite
 */

import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import {
  chacha20Poly1305Encrypt,
  chacha20Poly1305Decrypt,
  WebCryptoVault,
} from '../utils/cryptoVault.ts';
import {
  Opcode,
  FLAG_FRAME_META,
  FLAG_IS_FRAGMENTED,
  FLAG_IS_LAST_FRAGMENT,
  FRAME_CODEC_JPEG,
  FRAME_CODEC_WEBP,
  FRAME_CODEC_H264_ANNEXB,
  FRAME_FLAG_KEYFRAME,
  FRAME_FLAG_DIRTY_RECTS,
  FRAME_FLAG_CHROMA_444,
  FRAME_ENVELOPE_SIZE,
  DIRTY_RECT_HEADER_SIZE,
  FRAME_ACK_V2_SIZE,
  MAX_PAYLOAD_SIZE,
  parseFrameEnvelope,
  parseDirtyRectTiles,
  packFrameAckV2,
  packAbsMouseMove,
  PacketReassembler,
} from '../utils/binaryFramer.ts';
import { computeContainedScreenRect } from '../utils/viewportScale.ts';
import { extractAvcCodecFromAnnexB } from '../utils/h264AnnexB.ts';
import { resolveH264ChunkTimestampUs, transferVideoFrameToBitmap } from '../utils/h264FrameHandler.ts';
import { useFleetStore } from '../store/fleetStore.ts';

let total = 0;
let passed = 0;

function check(cond: boolean, name: string, detail: string) {
  total++;
  if (cond) {
    passed++;
    console.log(`  [PASS] ${name}: ${detail}`);
  } else {
    console.error(`  [FAIL] ${name}: ${detail}`);
    process.exitCode = 1;
  }
}

function buildEnvelopeBytes(opts: {
  ver?: number;
  codec: number;
  frameFlags: number;
  width: number;
  height: number;
  captureTsUs: bigint;
  rectCount: number;
  quality: number;
  reserved?: number;
  body: Uint8Array;
}): Uint8Array {
  const out = new Uint8Array(FRAME_ENVELOPE_SIZE + opts.body.length);
  const dv = new DataView(out.buffer);
  const ver = opts.ver ?? 1;
  dv.setUint8(0, ((ver & 0x0f) << 4) | (opts.codec & 0x0f));
  dv.setUint8(1, opts.frameFlags & 0xff);
  dv.setUint16(2, opts.width, false);
  dv.setUint16(4, opts.height, false);
  dv.setBigUint64(6, opts.captureTsUs, false);
  dv.setUint16(14, opts.rectCount, false);
  dv.setUint8(16, opts.quality);
  dv.setUint8(17, opts.reserved ?? 0);
  out.set(opts.body, FRAME_ENVELOPE_SIZE);
  return out;
}

function buildDirtyTile(x: number, y: number, w: number, h: number, data: Uint8Array): Uint8Array {
  const out = new Uint8Array(DIRTY_RECT_HEADER_SIZE + data.length);
  const dv = new DataView(out.buffer);
  dv.setUint16(0, x, false);
  dv.setUint16(2, y, false);
  dv.setUint16(4, w, false);
  dv.setUint16(6, h, false);
  dv.setUint32(8, data.length >>> 0, false);
  out.set(data, DIRTY_RECT_HEADER_SIZE);
  return out;
}

console.log('================================================================');
console.log('  AI NetController - Streaming Protocol v2 & Crypto Verification');
console.log('================================================================\n');

// 1. 26-bit limb Poly1305 + Uint32 ChaCha20 edge-case sizes, all-FF stress, & 200KB frame throughput
{
  const edgeSizes = [0, 1, 7, 15, 16, 17, 31, 32, 63, 64, 65, 129, 1023, 16384, 65537];
  const key = new Uint8Array(32).fill(0xff);
  const nonce = new Uint8Array(12).fill(0xa5);
  const aad = new Uint8Array(12);
  new DataView(aad.buffer).setUint16(0, 0xc571, false);
  new DataView(aad.buffer).setUint8(2, Opcode.OP_SCREEN_FRAME);
  new DataView(aad.buffer).setUint8(3, 0x02 | FLAG_FRAME_META);

  let allEdgeOk = true;
  for (const sz of edgeSizes) {
    const pt = new Uint8Array(sz);
    for (let i = 0; i < sz; i++) pt[i] = (i * 131 + 17) & 0xff;
    const ct = chacha20Poly1305Encrypt(key, nonce, pt, aad);
    const dec = chacha20Poly1305Decrypt(key, nonce, ct, aad);
    if (!dec || dec.length !== sz) {
      allEdgeOk = false;
      break;
    }
    for (let i = 0; i < sz; i++) {
      if (dec[i] !== pt[i]) {
        allEdgeOk = false;
        break;
      }
    }
    if (sz > 0) {
      const bad = ct.slice();
      bad[sz >>> 1] ^= 0x04;
      if (chacha20Poly1305Decrypt(key, nonce, bad, aad) !== null) {
        allEdgeOk = false;
        break;
      }
    }
  }
  check(
    allEdgeOk,
    '26-bit Limb AEAD Edge Cases',
    `Verified encrypt/decrypt/tamper rejection across ${edgeSizes.length} boundary payload sizes (0..65537B, all-0xFF key)`
  );

  // Cross-check unaligned subarrays & 200KB frame AEAD decrypt throughput
  const frame200k = new Uint8Array(200 * 1024);
  for (let i = 0; i < frame200k.length; i++) frame200k[i] = (i * 73) & 0xff;
  const ct200k = chacha20Poly1305Encrypt(key, nonce, frame200k, aad);
  // Warm up JIT
  for (let w = 0; w < 5; w++) {
    const warmed = chacha20Poly1305Decrypt(key, nonce, ct200k, aad);
    assert.ok(warmed && warmed.length === frame200k.length);
  }
  const iters = 50;
  const t0 = performance.now();
  for (let i = 0; i < iters; i++) {
    const dec = chacha20Poly1305Decrypt(key, nonce, ct200k, aad);
    assert.ok(dec !== null && dec[0] === frame200k[0]);
  }
  const elapsedMs = Math.max(0.01, performance.now() - t0);
  const perFrameMs = elapsedMs / iters;
  const mbPerSec = ((iters * frame200k.length) / (1024 * 1024)) / (elapsedMs / 1000);
  check(
    perFrameMs < 25,
    '200KB Frame AEAD Throughput',
    `Decrypted ${iters} x 200KB frames in ${elapsedMs.toFixed(2)}ms (${perFrameMs.toFixed(2)} ms/frame, ${mbPerSec.toFixed(1)} MB/s)`
  );

  // Node OpenSSL ChaCha20-Poly1305 interoperability on Protocol v2 FLAG_FRAME_META (0x10) header
  {
    const decipher = crypto.createDecipheriv('chacha20-poly1305', key, nonce, { authTagLength: 16 });
    decipher.setAAD(aad);
    decipher.setAuthTag(ct200k.subarray(ct200k.length - 16));
    const pt = Buffer.concat([
      decipher.update(ct200k.subarray(0, ct200k.length - 16)),
      decipher.final(),
    ]);
    check(
      pt.length === frame200k.length && pt[0] === frame200k[0],
      '26-bit Poly1305 <-> OpenSSL ChaCha20Poly1305',
      `Node OpenSSL ChaCha20Poly1305 verified 200KB TS ciphertext & tag (${pt.length}B)`
    );
  }
}

// 2. PacketReassembler (in-order, out-of-order, overlap guard, gap detection, TTL & 32-session cap)
{
  const reassembler = new PacketReassembler(32, 32 * 1024 * 1024, 5000);
  const fullPayload = new Uint8Array(150_000);
  for (let i = 0; i < fullPayload.length; i++) fullPayload[i] = (i * 19 + 3) & 0xff;

  const makeFrag = (msgId: number, offset: number, totalLen: number, chunk: Uint8Array) => {
    const out = new Uint8Array(12 + chunk.length);
    const dv = new DataView(out.buffer);
    dv.setUint32(0, msgId, false);
    dv.setUint32(4, offset, false);
    dv.setUint32(8, totalLen, false);
    out.set(chunk, 12);
    return out;
  };

  // Out-of-order + overlapping chunk test
  const c0 = makeFrag(1, 0, fullPayload.length, fullPayload.subarray(0, 65536));
  const c2 = makeFrag(1, 131072, fullPayload.length, fullPayload.subarray(131072));
  const cOverlap = makeFrag(1, 32768, fullPayload.length, fullPayload.subarray(32768, 98304));
  const c1 = makeFrag(1, 65536, fullPayload.length, fullPayload.subarray(65536, 131072));

  const flagsMid = 0x02 | FLAG_IS_FRAGMENTED | FLAG_FRAME_META;
  const flagsLast = flagsMid | FLAG_IS_LAST_FRAGMENT;

  const r0 = reassembler.ingestPacket(Opcode.OP_SCREEN_FRAME, flagsMid, 10, c0, 1000);
  const r2 = reassembler.ingestPacket(Opcode.OP_SCREEN_FRAME, flagsLast, 11, c2, 1010);
  const rOv = reassembler.ingestPacket(Opcode.OP_SCREEN_FRAME, flagsMid, 12, cOverlap, 1020);
  assert.equal(r0.packet, null);
  assert.equal(r2.packet, null);
  assert.equal(rOv.packet, null); // Must NOT prematurely complete on overlapping bytes
  const r1 = reassembler.ingestPacket(Opcode.OP_SCREEN_FRAME, flagsMid, 13, c1, 1030);
  const reassembled = r1.packet;
  check(
    reassembled !== null &&
      reassembled.flags === (0x02 | FLAG_FRAME_META) &&
      reassembled.payload.length === fullPayload.length &&
      reassembled.payload.every((b, idx) => b === fullPayload[idx]),
    'PacketReassembler OOO + Overlap Guard',
    'Reassembled 150KB out-of-order fragmented OP_FRAME, stripped fragment flags while preserving FLAG_FRAME_META (0x10)'
  );

  // Video messageId gap detection -> needsFrameSync
  const gapRes = reassembler.ingestPacket(
    Opcode.OP_SCREEN_FRAME,
    flagsMid,
    14,
    makeFrag(3, 0, 1000, new Uint8Array(500)),
    1050
  );
  check(
    gapRes.needsFrameSync === true && reassembler.activeSessionCount === 1,
    'PacketReassembler Gap & Resync',
    'Detected skipped video messageId (1 -> 3) and signaled OP_FRAME_SYNC'
  );

  // TTL expiration (5s)
  const expired = reassembler.purgeStale(7000);
  check(
    expired === true && reassembler.activeSessionCount === 0 && reassembler.bufferedBytes === 0,
    'PacketReassembler 5s TTL Eviction',
    'Purged stale fragmented video session after 5000ms TTL and reclaimed buffered byte accounting'
  );

  // 32-session cap eviction
  for (let m = 10; m < 50; m++) {
    reassembler.ingestPacket(
      Opcode.OP_SCREEN_FRAME,
      flagsMid,
      100 + m,
      makeFrag(m, 0, 1024, new Uint8Array(512)),
      8000
    );
  }
  check(
    reassembler.activeSessionCount === 32,
    'PacketReassembler 32-Session Cap',
    `Strictly bounded active sessions to ${reassembler.activeSessionCount}/32`
  );

  // Oversized totalLength rejection
  const bogus = makeFrag(99, 0, MAX_PAYLOAD_SIZE + 1, new Uint8Array(32));
  const bogusRes = reassembler.ingestPacket(Opcode.OP_SCREEN_FRAME, flagsMid, 200, bogus, 8100);
  check(bogusRes.packet === null, 'PacketReassembler Bounds', 'Rejected fragment exceeding 10 MiB ceiling');
}

// 3. Protocol v2 18B FrameEnvelope & 12B DirtyRectTile parsing + bounds validation
{
  const rawBody = new Uint8Array([0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x10]); // mock WebP header
  const envBytes = buildEnvelopeBytes({
    codec: FRAME_CODEC_WEBP,
    frameFlags: FRAME_FLAG_KEYFRAME | FRAME_FLAG_CHROMA_444,
    width: 2560,
    height: 1440,
    captureTsUs: 1733234567890123n,
    rectCount: 0,
    quality: 88,
    body: rawBody,
  });
  const parsed = parseFrameEnvelope(envBytes);
  check(
    parsed !== null &&
      parsed.envelope.version === 1 &&
      parsed.envelope.codec === FRAME_CODEC_WEBP &&
      parsed.envelope.width === 2560 &&
      parsed.envelope.height === 1440 &&
      parsed.envelope.quality === 88 &&
      parsed.payload.length === rawBody.length,
    'Protocol v2 18B Envelope',
    'Parsed 2560x1440 WebP 4:4:4 keyframe envelope (!BBHHQHBB) accurately'
  );

  // Dirty-rect multi-tile parsing
  const t1 = buildDirtyTile(0, 0, 64, 64, new Uint8Array([0xff, 0xd8, 0xaa, 0xff, 0xd9]));
  const t2 = buildDirtyTile(128, 256, 128, 64, new Uint8Array([0xff, 0xd8, 0xbb, 0xcc, 0xff, 0xd9]));
  const combinedTiles = new Uint8Array(t1.length + t2.length);
  combinedTiles.set(t1, 0);
  combinedTiles.set(t2, t1.length);

  const dirtyEnvBytes = buildEnvelopeBytes({
    codec: FRAME_CODEC_JPEG,
    frameFlags: FRAME_FLAG_DIRTY_RECTS,
    width: 1920,
    height: 1080,
    captureTsUs: 42000n,
    rectCount: 2,
    quality: 85,
    body: combinedTiles,
  });
  const parsedDirty = parseFrameEnvelope(dirtyEnvBytes);
  const tiles = parsedDirty ? parseDirtyRectTiles(parsedDirty.payload, parsedDirty.envelope) : null;
  check(
    tiles !== null &&
      tiles.length === 2 &&
      tiles[0].x === 0 &&
      tiles[0].width === 64 &&
      tiles[1].x === 128 &&
      tiles[1].y === 256 &&
      tiles[1].data.length === 6,
    'Protocol v2 Dirty-Rect Tiles',
    'Parsed 2 dirty-rect JPEG tiles (!HHHHI) with exact coordinates and payload slices'
  );

  // Out-of-bounds tile rejection (x + tileW > width)
  const oobTile = buildDirtyTile(1900, 0, 64, 64, new Uint8Array([0x01, 0x02]));
  const oobEnv = buildEnvelopeBytes({
    codec: FRAME_CODEC_JPEG,
    frameFlags: FRAME_FLAG_DIRTY_RECTS,
    width: 1920,
    height: 1080,
    captureTsUs: 42001n,
    rectCount: 1,
    quality: 85,
    body: oobTile,
  });
  const parsedOob = parseFrameEnvelope(oobEnv);
  const oobRes = parsedOob ? parseDirtyRectTiles(parsedOob.payload, parsedOob.envelope) : null;
  check(oobRes === null, 'Dirty-Rect Bounds Rejection', 'Rejected out-of-bounds tile (1900 + 64 > 1920)');

  // rect_count > 64 rejection
  const overRectEnv = buildEnvelopeBytes({
    codec: FRAME_CODEC_JPEG,
    frameFlags: FRAME_FLAG_DIRTY_RECTS,
    width: 1920,
    height: 1080,
    captureTsUs: 42002n,
    rectCount: 65,
    quality: 85,
    body: new Uint8Array(65 * DIRTY_RECT_HEADER_SIZE),
  });
  check(
    parseFrameEnvelope(overRectEnv) === null,
    'Dirty-Rect Count Cap',
    'Rejected envelope with rect_count=65 (> 64 cap)'
  );

  // Trailing garbage byte rejection
  const trailing = new Uint8Array(dirtyEnvBytes.length + 1);
  trailing.set(dirtyEnvBytes, 0);
  trailing[trailing.length - 1] = 0x7f;
  const parsedTrailing = parseFrameEnvelope(trailing);
  const trailingRes = parsedTrailing ? parseDirtyRectTiles(parsedTrailing.payload, parsedTrailing.envelope) : null;
  check(trailingRes === null, 'Dirty-Rect Exact Length Guard', 'Rejected tile packet with trailing unparsed bytes');

  // H.264 Annex-B envelope
  const h264Env = buildEnvelopeBytes({
    codec: FRAME_CODEC_H264_ANNEXB,
    frameFlags: FRAME_FLAG_KEYFRAME,
    width: 3840,
    height: 2160,
    captureTsUs: 999999n,
    rectCount: 0,
    quality: 90,
    body: new Uint8Array([0x00, 0x00, 0x00, 0x01, 0x67]),
  });
  const parsedH264 = parseFrameEnvelope(h264Env);
  check(
    parsedH264 !== null &&
      parsedH264.envelope.codec === FRAME_CODEC_H264_ANNEXB &&
      parsedH264.envelope.width === 3840 &&
      parsedH264.envelope.height === 2160,
    'H.264 Annex-B 4K Envelope',
    'Parsed 3840x2160 H.264 Annex-B envelope header cleanly'
  );
}

// 4. 12B OP_FRAME_ACK (!IIHH) & 6B OP_INPUT (!BHHB) & WebCryptoVault integration
{
  const ack = packFrameAckV2(123456, 4321, 2, 1);
  const dv = new DataView(ack.buffer);
  check(
    ack.byteLength === FRAME_ACK_V2_SIZE &&
      dv.getUint32(0, false) === 123456 &&
      dv.getUint32(4, false) === 4321 &&
      dv.getUint16(8, false) === 2 &&
      dv.getUint16(10, false) === 1,
    '12B OP_FRAME_ACK v2 (!IIHH)',
    'Encoded ack_seq=123456, decode_time_us=4321, queue_depth=2, dropped_delta=1 in 12B BE'
  );

  const absMove = packAbsMouseMove(0.5, 1.0);
  const mdv = new DataView(absMove.buffer);
  check(
    absMove.byteLength === 6 &&
      mdv.getUint8(0) === 4 &&
      mdv.getUint16(1, false) === 32768 &&
      mdv.getUint16(3, false) === 65535 &&
      mdv.getUint8(5) === 0,
    '6B Binary OP_INPUT (!BHHB)',
    'Encoded normalized absolute mouse move (0.5, 1.0) -> (32768, 65535)'
  );

  // Verify WebCryptoVault sanity + zero-alloc in-place AEAD decrypt
  const v = new WebCryptoVault('stream_test_secret_12345');
  assert.equal(v.createMutualInitPayload().length, 34);
  v.close();

  const kInPlace = new Uint8Array(32).fill(0x42);
  const nInPlace = new Uint8Array(12).fill(0x24);
  const aadInPlace = new Uint8Array([0xc5, 0x71, 0x03, 0x12, 0, 0, 0, 1, 0, 0, 0, 64]);
  const ptInPlace = new Uint8Array(37);
  for (let i = 0; i < ptInPlace.length; i++) ptInPlace[i] = (i * 29 + 7) & 0xff;
  const ctInPlace = chacha20Poly1305Encrypt(kInPlace, nInPlace, ptInPlace, aadInPlace);
  const tamperedCopy = ctInPlace.slice();
  tamperedCopy[0] ^= 0x80;
  const tamperedBeforeXor = chacha20Poly1305Decrypt(
    kInPlace,
    nInPlace,
    tamperedCopy,
    aadInPlace,
    tamperedCopy.subarray(0, ptInPlace.length)
  );
  const decInPlace = chacha20Poly1305Decrypt(
    kInPlace,
    nInPlace,
    ctInPlace,
    aadInPlace,
    ctInPlace.subarray(0, ptInPlace.length)
  );
  check(
    tamperedBeforeXor === null &&
      decInPlace !== null &&
      decInPlace.buffer === ctInPlace.buffer &&
      decInPlace.length === ptInPlace.length &&
      decInPlace.every((b, idx) => b === ptInPlace[idx]),
    'Zero-Alloc In-Place AEAD Decrypt',
    'Decrypts in-place into caller buffer with exact buffer identity and blocks tampered ciphertext before XOR'
  );

  // Verify FleetStore structural sharing on 1 Hz telemetry updates
  useFleetStore.getState().addCustomHost({
    id: 'HOST-A',
    name: 'Host A',
    ip: '192.168.1.10',
    mac: 'AA:BB:CC:DD:EE:01',
    port: 8765,
    os: 'windows',
    deviceType: 'pc',
    isOnline: true,
    lastSeen: 'now',
    tags: [],
  });
  useFleetStore.getState().addCustomHost({
    id: 'HOST-B',
    name: 'Host B',
    ip: '192.168.1.11',
    mac: 'AA:BB:CC:DD:EE:02',
    port: 8765,
    os: 'windows',
    deviceType: 'pc',
    isOnline: true,
    lastSeen: 'now',
    tags: [],
  });
  const hostBBefore = useFleetStore.getState().hostsById['HOST-B'];
  useFleetStore.getState().updateHostTelemetry({
    targetId: 'HOST-A',
    ip: '192.168.1.10',
    port: 8765,
    cpu_percent: 42,
    ram_percent: 61,
    ping: 3,
  });
  const stateAfter = useFleetStore.getState();
  check(
    stateAfter.hostsById['HOST-A']?.cpuUsage === 42 &&
      stateAfter.hostsById['HOST-B'] === hostBBefore,
    'FleetStore 1Hz Structural Sharing',
    'Telemetry update mutates only target host while preserving sibling host object identity'
  );
}

// 5. Viewport aspect ratio scaling with sourceAspect
{
  const rect219 = computeContainedScreenRect(1920, 1080, 'fit', 1, 3440 / 1440);
  const rectPortrait = computeContainedScreenRect(1920, 1080, 'fit', 1, 9 / 16);
  check(
    rect219.width === 1920 &&
      Math.abs(rect219.height - 804) <= 2 &&
      rectPortrait.height === 1080 &&
      Math.abs(rectPortrait.width - 608) <= 2,
    'Adaptive Source Aspect Fit',
    `Fitted 21:9 (${rect219.width}x${rect219.height}) and 9:16 portrait (${rectPortrait.width}x${rectPortrait.height}) inside 1920x1080 stage`
  );
}

// 6. H.264 Annex-B SPS -> avc1.PPCCLL codec string extraction
{
  const qsvSps = new Uint8Array([0x00, 0x00, 0x00, 0x01, 0x27, 0x42, 0x40, 0x20, 0x95]);
  const nvencSps3 = new Uint8Array([0x00, 0x00, 0x01, 0x67, 0x42, 0xc0, 0x1f, 0x8b]);
  const highAfterAud = new Uint8Array([
    0x00, 0x00, 0x00, 0x01, 0x09, 0x10,
    0x00, 0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x28, 0xac,
  ]);
  const nonSpsOnly = new Uint8Array([0x00, 0x00, 0x00, 0x01, 0x41, 0x9a, 0x22, 0x33]);

  const c1 = extractAvcCodecFromAnnexB(qsvSps);
  const c2 = extractAvcCodecFromAnnexB(nvencSps3);
  const c3 = extractAvcCodecFromAnnexB(highAfterAud);
  const c4 = extractAvcCodecFromAnnexB(nonSpsOnly);
  check(
    c1 === 'avc1.424020' && c2 === 'avc1.42C01F' && c3 === 'avc1.640028' && c4 === null,
    'H.264 Annex-B SPS Codec Extraction',
    `Extracted QSV=${c1}, NVENC(3B)=${c2}, High(after AUD)=${c3}, non-SPS=${c4}`
  );
}

// 7. WebCodecs VideoFrame async close & real captureTsUs timestamp regression tests
{
  const realTs1 = resolveH264ChunkTimestampUs(1733412000123456, 0);
  const realTs2 = resolveH264ChunkTimestampUs(1733412000140122, realTs1);
  const fallbackTs = resolveH264ChunkTimestampUs(0, realTs2);
  check(
    realTs1 === 1733412000123456 && realTs2 === 1733412000140122 && fallbackTs === realTs2 + 1,
    'H.264 Real Capture Timestamp',
    'Uses real envelope.captureTsUs and preserves strict monotonicity on 0/regressing timestamps'
  );

  let closedDuringRead = false;
  let closedAfterSuccess = false;
  let receivedBitmap: string | null = null;
  const mockFrameSuccess = {
    closed: false,
    close() {
      this.closed = true;
      closedAfterSuccess = true;
    },
  };
  const ok = await transferVideoFrameToBitmap(
    mockFrameSuccess,
    async (f) => {
      await new Promise((r) => setTimeout(r, 10));
      if (f.closed) {
        closedDuringRead = true;
        throw new Error('InvalidStateError: VideoFrame closed before createImageBitmap read');
      }
      return 'bitmap-ok';
    },
    (bmp) => {
      receivedBitmap = bmp;
    }
  );

  let closedAfterReject = false;
  const mockFrameFail = {
    close() {
      closedAfterReject = true;
    },
  };
  const failRes = await transferVideoFrameToBitmap(
    mockFrameFail,
    async () => {
      await new Promise((r) => setTimeout(r, 5));
      throw new Error('decode failed');
    },
    () => {}
  );

  check(
    ok === true &&
      !closedDuringRead &&
      closedAfterSuccess &&
      receivedBitmap === 'bitmap-ok' &&
      failRes === false &&
      closedAfterReject,
    'VideoFrame Async Bitmap Close',
    'Awaits createImageBitmap(frame) before closing frame in .finally() on both resolve and reject'
  );
}

console.log('\n================================================================');
console.log(`  STREAMING PIPELINE RESULT: ${passed}/${total} checks passed`);
console.log('================================================================');
if (passed !== total) {
  process.exit(1);
}
