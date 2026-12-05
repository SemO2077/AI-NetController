/**
 * AI NetController - Binary Protocol Framer (0xC5 0x71)
 * 
 * Strict 12-byte binary protocol framing for zero-allocation wire communication.
 * Header layout:
 * - 0..1: Magic (0xC5, 0x71)
 * - 2: Opcode (0x01 = PING, 0x02 = PONG, 0x03 = SCREEN_FRAME, 0x04 = COMMAND, 0x05 = HITL)
 * - 3: Flags (0x00 reserved)
 * - 4..7: Sequence ID (Uint32 Big-Endian)
 * - 8..11: Payload Length (Uint32 Big-Endian)
 */

export const MAGIC_BYTE_0 = 0xC5;
export const MAGIC_BYTE_1 = 0x71;
export const HEADER_SIZE = 12;
export const MAX_PAYLOAD_SIZE = 10 * 1024 * 1024; // 10 MiB hard frame ceiling (00-shared-contracts §1.2)

// Wire header flags bitmask
export const FLAG_NONE = 0x00;
export const FLAG_COMPRESSED = 0x01;
export const FLAG_ENCRYPTED = 0x02;
export const FLAG_IS_FRAGMENTED = 0x04;
export const FLAG_IS_LAST_FRAGMENT = 0x08;
export const FLAG_FRAME_META = 0x10;

// Protocol v2 Frame Metadata Envelope (!BBHHQHBB = 18 bytes) & Dirty-Rect Tiles (!HHHHI = 12 bytes)
export const FRAME_ENVELOPE_VERSION = 1;
export const FRAME_ENVELOPE_SIZE = 18;
export const DIRTY_RECT_HEADER_SIZE = 12;
export const MAX_DIRTY_RECTS = 64;
export const FRAME_ACK_V2_SIZE = 12;
export const FRAGMENT_HEADER_SIZE = 12;

export const FRAME_CODEC_JPEG = 0;
export const FRAME_CODEC_WEBP = 1;
export const FRAME_CODEC_H264_ANNEXB = 2;
export const FRAME_CODEC_HEVC_ANNEXB = 3;

export const FRAME_FLAG_KEYFRAME = 0x01;
export const FRAME_FLAG_DIRTY_RECTS = 0x02;
export const FRAME_FLAG_CHROMA_444 = 0x04;
export const FRAME_FLAG_SETTLING = 0x08;

export enum Opcode {
  OP_UNKNOWN = 0x00,
  OP_PING = 0x01,
  OP_TELEMETRY = 0x02,
  OP_SCREEN_FRAME = 0x03,
  OP_COMMAND = 0x04,
  OP_SHELL = 0x04,
  OP_HITL = 0x05,
  OP_AUTH = 0x06,
  OP_CLIP = 0x07,
  OP_INPUT = 0x08,
  OP_AUDIO = 0x09,
  OP_VIEWPORT_RESIZE = 0x0A,
  OP_LLM_STREAM = 0x0B,
  OP_FILE_TRANSFER = 0x0C,
  OP_DISPLAY_ENUM = 0x0D,
  OP_FRAME_ACK = 0x0E,
  OP_AI_CONTROL = 0x0F,
  OP_HELLO = 0x10,
  OP_UPDATE_TRIGGER = 0x11,
  OP_FRAME_SYNC = 0xED,
  OP_ERR = 0xEE,
  OP_ERROR = 0xEE,
}

export interface ParsedHeader {
  isValid: boolean;
  opcode: Opcode;
  flags: number;
  sequenceId: number;
  payloadLength: number;
}

function createEmptyHeader(): ParsedHeader {
  return {
    isValid: false,
    opcode: Opcode.OP_UNKNOWN,
    flags: 0,
    sequenceId: 0,
    payloadLength: 0,
  };
}

export function parseHeaderInto(dv: DataView, out: ParsedHeader = createEmptyHeader()): ParsedHeader {
  if (dv.byteLength < HEADER_SIZE) {
    out.isValid = false;
    out.opcode = Opcode.OP_UNKNOWN;
    out.flags = 0;
    out.sequenceId = 0;
    out.payloadLength = 0;
    return out;
  }

  // Validate 16-bit magic header 0xC571 in a single 16-bit big-endian read
  if (dv.getUint16(0, false) !== 0xC571) {
    out.isValid = false;
    out.opcode = Opcode.OP_UNKNOWN;
    out.flags = 0;
    out.sequenceId = 0;
    out.payloadLength = 0;
    return out;
  }

  out.isValid = true;
  out.opcode = dv.getUint8(2) as Opcode;
  out.flags = dv.getUint8(3);
  out.sequenceId = dv.getUint32(4, false);
  out.payloadLength = dv.getUint32(8, false);
  return out;
}

export function parseHeader(dv: DataView): ParsedHeader {
  if (dv.byteLength < HEADER_SIZE || dv.getUint16(0, false) !== 0xC571) {
    return createEmptyHeader();
  }

  return {
    isValid: true,
    opcode: dv.getUint8(2) as Opcode,
    flags: dv.getUint8(3),
    sequenceId: dv.getUint32(4, false),
    payloadLength: dv.getUint32(8, false)
  };
}

export function parseValidatedFrame(dv: DataView): ParsedHeader {
  const parsed = parseHeader(dv);
  if (!parsed.isValid) return parsed;
  if (parsed.payloadLength > MAX_PAYLOAD_SIZE || dv.byteLength !== HEADER_SIZE + parsed.payloadLength) {
    return createEmptyHeader();
  }
  return parsed;
}

export function packControlFrameFast(opcode: Opcode, sequenceId: number, payload?: Uint8Array): DataView {
  return new DataView(packFrame(opcode, sequenceId >>> 0, payload));
}

export function packFrame(opcode: Opcode, sequenceId: number, payload?: Uint8Array, flags = 0x00): ArrayBuffer {
  const payloadLen = payload ? payload.byteLength : 0;
  if (payloadLen > MAX_PAYLOAD_SIZE) {
    throw new RangeError(`Binary frame payload (${payloadLen}B) exceeds ${MAX_PAYLOAD_SIZE}B ceiling`);
  }
  const safeSeq = sequenceId >>> 0;
  const totalLength = HEADER_SIZE + payloadLen;
  const buffer = new ArrayBuffer(totalLength);
  const dv = new DataView(buffer);

  dv.setUint16(0, 0xC571, false);
  dv.setUint8(2, opcode & 0xff);
  dv.setUint8(3, flags & 0xff);
  dv.setUint32(4, safeSeq, false);
  dv.setUint32(8, payloadLen >>> 0, false);

  if (payload && payloadLen > 0) {
    new Uint8Array(buffer, HEADER_SIZE).set(payload);
  }

  return buffer;
}

export interface FrameEnvelope {
  version: number;
  codec: number;
  frameFlags: number;
  width: number;
  height: number;
  captureTsUs: number;
  rectCount: number;
  quality: number;
  reserved: number;
}

export interface ParsedFrameEnvelope {
  envelope: FrameEnvelope;
  payload: Uint8Array;
}

export interface DirtyRectTile {
  x: number;
  y: number;
  width: number;
  height: number;
  data: Uint8Array;
}

/**
 * Parses the 18-byte Big-Endian Protocol v2 frame metadata envelope (!BBHHQHBB)
 * carried in OP_SCREEN_FRAME plaintext when header `flags & FLAG_FRAME_META` is set.
 */
export function parseFrameEnvelope(u8: Uint8Array): ParsedFrameEnvelope | null {
  if (u8.byteLength < FRAME_ENVELOPE_SIZE) {
    return null;
  }
  const dv = new DataView(u8.buffer, u8.byteOffset, u8.byteLength);
  const verCodec = dv.getUint8(0);
  const version = (verCodec >>> 4) & 0x0f;
  const codec = verCodec & 0x0f;
  if (version !== FRAME_ENVELOPE_VERSION || codec > FRAME_CODEC_HEVC_ANNEXB) {
    return null;
  }

  const frameFlags = dv.getUint8(1);
  const width = dv.getUint16(2, false);
  const height = dv.getUint16(4, false);
  if (width < 1 || width > 7680 || height < 1 || height > 4320) {
    return null;
  }

  const captureTsUs = Number(dv.getBigUint64(6, false));
  const rectCount = dv.getUint16(14, false);
  const quality = dv.getUint8(16);
  const reserved = dv.getUint8(17);

  if ((frameFlags & FRAME_FLAG_DIRTY_RECTS) !== 0) {
    if (rectCount < 1 || rectCount > MAX_DIRTY_RECTS) {
      return null;
    }
  }

  return {
    envelope: {
      version,
      codec,
      frameFlags,
      width,
      height,
      captureTsUs,
      rectCount,
      quality,
      reserved,
    },
    payload: u8.subarray(FRAME_ENVELOPE_SIZE),
  };
}

/**
 * Parses `envelope.rectCount` dirty-rect tile records (!HHHHI = 12B header + tile bytes)
 * and strictly validates tile bounds and exact payload length.
 */
export function parseDirtyRectTiles(payload: Uint8Array, envelope: FrameEnvelope): DirtyRectTile[] | null {
  if ((envelope.frameFlags & FRAME_FLAG_DIRTY_RECTS) === 0) {
    return null;
  }
  const count = envelope.rectCount;
  if (count < 1 || count > MAX_DIRTY_RECTS) {
    return null;
  }
  if (payload.byteLength < count * DIRTY_RECT_HEADER_SIZE) {
    return null;
  }

  const dv = new DataView(payload.buffer, payload.byteOffset, payload.byteLength);
  const tiles: DirtyRectTile[] = new Array(count);
  let offset = 0;

  for (let i = 0; i < count; i++) {
    if (offset + DIRTY_RECT_HEADER_SIZE > payload.byteLength) {
      return null;
    }
    const x = dv.getUint16(offset, false);
    const y = dv.getUint16(offset + 2, false);
    const tileW = dv.getUint16(offset + 4, false);
    const tileH = dv.getUint16(offset + 6, false);
    const tileLen = dv.getUint32(offset + 8, false);
    offset += DIRTY_RECT_HEADER_SIZE;

    if (
      tileW < 1 ||
      tileH < 1 ||
      x + tileW > envelope.width ||
      y + tileH > envelope.height ||
      tileLen < 1 ||
      offset + tileLen > payload.byteLength
    ) {
      return null;
    }

    tiles[i] = {
      x,
      y,
      width: tileW,
      height: tileH,
      data: payload.subarray(offset, offset + tileLen),
    };
    offset += tileLen;
  }

  if (offset !== payload.byteLength) {
    return null;
  }
  return tiles;
}

/**
 * Packs 12-byte Big-Endian OP_FRAME_ACK v2 payload (!IIHH):
 * [ack_seq: uint32, decode_time_us: uint32, queue_depth: uint16, dropped_delta: uint16]
 */
export function packFrameAckV2(
  seq: number,
  decodeTimeUs: number,
  queueDepth: number,
  droppedDelta: number
): Uint8Array {
  const out = new Uint8Array(FRAME_ACK_V2_SIZE);
  const dv = new DataView(out.buffer);
  dv.setUint32(0, seq >>> 0, false);
  const clampedUs = Number.isFinite(decodeTimeUs)
    ? Math.max(0, Math.min(0xffffffff, Math.round(decodeTimeUs)))
    : 0;
  const clampedQueue = Number.isFinite(queueDepth)
    ? Math.max(0, Math.min(0xffff, Math.round(queueDepth)))
    : 0;
  const clampedDropped = Number.isFinite(droppedDelta)
    ? Math.max(0, Math.min(0xffff, Math.round(droppedDelta)))
    : 0;
  dv.setUint32(4, clampedUs >>> 0, false);
  dv.setUint16(8, clampedQueue, false);
  dv.setUint16(10, clampedDropped, false);
  return out;
}

/**
 * Packs 6-byte Big-Endian OP_INPUT absolute mouse move (!BHHB, event_type=4, 0..65535).
 */
export function packAbsMouseMove(xNorm01: number, yNorm01: number): Uint8Array {
  const out = new Uint8Array(6);
  const dv = new DataView(out.buffer);
  const ux = Math.max(0, Math.min(65535, Math.round((Number.isFinite(xNorm01) ? xNorm01 : 0.5) * 65535)));
  const uy = Math.max(0, Math.min(65535, Math.round((Number.isFinite(yNorm01) ? yNorm01 : 0.5) * 65535)));
  dv.setUint8(0, 4);
  dv.setUint16(1, ux, false);
  dv.setUint16(3, uy, false);
  dv.setUint8(5, 0);
  return out;
}

interface CoveredInterval {
  start: number;
  end: number;
}

class FragmentAssemblySession {
  readonly key: string;
  readonly messageId: number;
  readonly opcode: number;
  readonly totalLength: number;
  readonly baseFlags: number;
  readonly baseSeq: number;
  readonly buffer: Uint8Array;
  private intervals: CoveredInterval[] = [];
  private bytesAccumulated = 0;
  lastActivityMs: number;

  constructor(
    key: string,
    messageId: number,
    opcode: number,
    totalLength: number,
    baseFlags: number,
    baseSeq: number,
    nowMs: number
  ) {
    this.key = key;
    this.messageId = messageId;
    this.opcode = opcode;
    this.totalLength = totalLength;
    this.baseFlags = baseFlags;
    this.baseSeq = baseSeq;
    this.buffer = new Uint8Array(totalLength);
    this.lastActivityMs = nowMs;
  }

  addChunk(offset: number, chunk: Uint8Array, nowMs: number): boolean {
    const end = offset + chunk.length;
    if (offset < 0 || chunk.length === 0 || end > this.totalLength) {
      return false;
    }
    this.buffer.set(chunk, offset);
    const added = this.recordCoveredRange(offset, end);
    if (added > 0) {
      this.lastActivityMs = nowMs;
      return true;
    }
    return false;
  }

  private recordCoveredRange(start: number, end: number): number {
    if (start >= end) return 0;
    const prev = this.bytesAccumulated;

    let insertIdx = 0;
    while (insertIdx < this.intervals.length && this.intervals[insertIdx].start < start) {
      insertIdx++;
    }
    this.intervals.splice(insertIdx, 0, { start, end });

    let writeIdx = 0;
    let total = 0;
    let current = this.intervals[0];
    for (let i = 1; i < this.intervals.length; i++) {
      const next = this.intervals[i];
      if (next.start <= current.end) {
        if (next.end > current.end) {
          current.end = next.end;
        }
      } else {
        this.intervals[writeIdx++] = current;
        total += current.end - current.start;
        current = next;
      }
    }
    this.intervals[writeIdx++] = current;
    total += current.end - current.start;
    this.intervals.length = writeIdx;

    this.bytesAccumulated = total;
    return total - prev;
  }

  get isComplete(): boolean {
    return (
      this.bytesAccumulated === this.totalLength &&
      this.intervals.length === 1 &&
      this.intervals[0].start === 0 &&
      this.intervals[0].end === this.totalLength
    );
  }
}

export interface ReassembledPacket {
  opcode: number;
  flags: number;
  seq: number;
  payload: Uint8Array;
}

export interface ReassembleResult {
  packet: ReassembledPacket | null;
  needsFrameSync: boolean;
}

/**
 * Bounded application-layer fragment reassembler matching `apps/mobile` & `agent` wire format:
 * 12B sub-header `[4B messageId BE | 4B offset BE | 4B totalLength BE]` when `flags & FLAG_IS_FRAGMENTED`.
 * Enforces max 32 active sessions, 32 MiB buffered bytes cap, and 5s TTL.
 */
export class PacketReassembler {
  private readonly maxSessions: number;
  private readonly maxTotalBufferedBytes: number;
  private readonly sessionTtlMs: number;
  private readonly sessions = new Map<string, FragmentAssemblySession>();
  private totalBufferedBytes = 0;
  private lastVideoMessageId = 0;

  constructor(
    maxSessions = 32,
    maxTotalBufferedBytes = 32 * 1024 * 1024,
    sessionTtlMs = 5000
  ) {
    this.maxSessions = maxSessions;
    this.maxTotalBufferedBytes = maxTotalBufferedBytes;
    this.sessionTtlMs = sessionTtlMs;
  }

  get activeSessionCount(): number {
    return this.sessions.size;
  }

  get bufferedBytes(): number {
    return this.totalBufferedBytes;
  }

  purgeStale(nowMs: number = Date.now()): boolean {
    let expiredVideo = false;
    for (const [key, session] of this.sessions.entries()) {
      if (nowMs - session.lastActivityMs > this.sessionTtlMs) {
        this.sessions.delete(key);
        this.totalBufferedBytes = Math.max(0, this.totalBufferedBytes - session.totalLength);
        if (session.opcode === Opcode.OP_SCREEN_FRAME) {
          expiredVideo = true;
        }
      }
    }
    return expiredVideo;
  }

  clear(): void {
    this.sessions.clear();
    this.totalBufferedBytes = 0;
    this.lastVideoMessageId = 0;
  }

  ingestPacket(
    opcode: number,
    flags: number,
    seq: number,
    payload: Uint8Array,
    nowMs: number = Date.now()
  ): ReassembleResult {
    if ((flags & FLAG_IS_FRAGMENTED) === 0) {
      return {
        packet: { opcode, flags, seq, payload },
        needsFrameSync: false,
      };
    }

    if (payload.byteLength <= FRAGMENT_HEADER_SIZE) {
      return { packet: null, needsFrameSync: false };
    }

    const dv = new DataView(payload.buffer, payload.byteOffset, payload.byteLength);
    const messageId = dv.getUint32(0, false);
    const offset = dv.getUint32(4, false);
    const totalLength = dv.getUint32(8, false);
    const chunkLen = payload.byteLength - FRAGMENT_HEADER_SIZE;

    if (
      totalLength <= 0 ||
      totalLength > MAX_PAYLOAD_SIZE ||
      chunkLen <= 0 ||
      offset + chunkLen > totalLength
    ) {
      return { packet: null, needsFrameSync: false };
    }

    let needsFrameSync = this.purgeStale(nowMs);
    const key = `${opcode}:${messageId}`;

    if (!this.sessions.has(key)) {
      while (
        this.sessions.size > 0 &&
        (this.sessions.size >= this.maxSessions ||
          this.totalBufferedBytes + totalLength > this.maxTotalBufferedBytes)
      ) {
        const oldestKey = this.sessions.keys().next().value;
        if (!oldestKey) break;
        const removed = this.sessions.get(oldestKey);
        this.sessions.delete(oldestKey);
        if (removed) {
          this.totalBufferedBytes = Math.max(0, this.totalBufferedBytes - removed.totalLength);
          if (removed.opcode === Opcode.OP_SCREEN_FRAME) {
            needsFrameSync = true;
          }
        }
      }
    }

    if (opcode === Opcode.OP_SCREEN_FRAME) {
      const isWraparound =
        this.lastVideoMessageId >= 0x7fffff00 && messageId > 0 && messageId < 1024;
      if (isWraparound) {
        if (messageId > 1) needsFrameSync = true;
        this.lastVideoMessageId = messageId;
      } else {
        if (this.lastVideoMessageId !== 0 && messageId > this.lastVideoMessageId + 1) {
          needsFrameSync = true;
        }
        if (messageId > this.lastVideoMessageId) {
          this.lastVideoMessageId = messageId;
        }
      }
    }

    let session = this.sessions.get(key);
    if (!session) {
      const baseFlags = flags & ~(FLAG_IS_FRAGMENTED | FLAG_IS_LAST_FRAGMENT);
      session = new FragmentAssemblySession(
        key,
        messageId,
        opcode,
        totalLength,
        baseFlags,
        seq,
        nowMs
      );
      this.sessions.set(key, session);
      this.totalBufferedBytes += totalLength;
    } else if (session.totalLength !== totalLength || session.opcode !== opcode) {
      return { packet: null, needsFrameSync };
    }

    const chunkData = payload.subarray(FRAGMENT_HEADER_SIZE);
    session.addChunk(offset, chunkData, nowMs);

    if (session.isComplete) {
      this.sessions.delete(key);
      this.totalBufferedBytes = Math.max(0, this.totalBufferedBytes - session.totalLength);
      return {
        packet: {
          opcode: session.opcode,
          flags: session.baseFlags,
          seq: session.baseSeq,
          payload: session.buffer,
        },
        needsFrameSync,
      };
    }

    return { packet: null, needsFrameSync };
  }
}
