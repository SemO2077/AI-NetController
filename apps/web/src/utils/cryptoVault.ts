/**
 * AI NetController - Zero-Dependency Cryptographic Vault Engine (Browser / Worker / Node)
 * ----------------------------------------------------------------------------------------
 * Matches `agent/crypto_vault.py` (`CST_ECDH_V2`) and `apps/mobile/lib/security/crypto_engine.dart` bit-for-bit:
 * - RFC 7748 X25519 (Curve25519) Ephemeral ECDH
 * - RFC 5869 HKDF-SHA256 Twin Directional Key Derivation ("cst-client-tx" / "cst-host-tx")
 * - RFC 8439 ChaCha20-Poly1305 AEAD Encryption / Authentication
 * - RFC 6479 128-bit Sliding Window Anti-Replay Guard
 * - CST-PAIR-X25519-V1 Encrypted PIN Onboarding Helpers
 */

const UTF8_ENCODER = new TextEncoder();
const UTF8_DECODER = new TextDecoder();

export const MAGIC_BYTE_0 = 0xc5;
export const MAGIC_BYTE_1 = 0x71;
export const HEADER_SIZE = 12;
export const KEY_SIZE = 32;
export const NONCE_SIZE = 12;
export const TAG_SIZE = 16;
export const SALT_SIZE = 16;
export const MAX_WIRE_PAYLOAD_SIZE = 10 * 1024 * 1024; // 10 MiB hard ceiling matching binaryFramer.ts

const PROTOCOL_MAGIC = UTF8_ENCODER.encode('CST_ECDH_V2');
const CTX_CLIENT_TX = UTF8_ENCODER.encode('cst-client-tx');
const CTX_HOST_TX = UTF8_ENCODER.encode('cst-host-tx');
const MUTUAL_INIT_PREFIX = UTF8_ENCODER.encode('INIT_ECDH_VAULT_M:');
const MUTUAL_CHAL_TAG = UTF8_ENCODER.encode('CST_HOST_CHAL_M:');

export function randomBytes(length: number): Uint8Array {
  const out = new Uint8Array(length);
  if (typeof globalThis.crypto !== 'undefined' && typeof globalThis.crypto.getRandomValues === 'function') {
    globalThis.crypto.getRandomValues(out);
    return out;
  }
  throw new Error('CSPRNG (crypto.getRandomValues) is required for WebCryptoVault.');
}

export function zeroize(buf?: Uint8Array | null): void {
  if (!buf) return;
  buf.fill(0);
}

export function constantTimeEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff === 0;
}

export function concatBytes(...chunks: Uint8Array[]): Uint8Array<ArrayBuffer> {
  let total = 0;
  for (let i = 0; i < chunks.length; i++) {
    total += chunks[i].length;
  }
  const out = new Uint8Array(total);
  let offset = 0;
  for (let i = 0; i < chunks.length; i++) {
    out.set(chunks[i], offset);
    offset += chunks[i].length;
  }
  return out;
}

export function toBase64(bytes: Uint8Array): string {
  if (typeof Buffer !== 'undefined') {
    return Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength).toString('base64');
  }
  let bin = '';
  const CHUNK = 0x8000;
  for (let i = 0; i < bytes.length; i += CHUNK) {
    const end = Math.min(i + CHUNK, bytes.length);
    bin += String.fromCharCode(...bytes.subarray(i, end));
  }
  return btoa(bin);
}

export function fromBase64(b64: string): Uint8Array {
  const clean = (b64 || '').trim();
  if (!clean) return new Uint8Array(0);
  if (typeof Buffer !== 'undefined') {
    const buf = Buffer.from(clean, 'base64');
    return new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
  }
  const bin = atob(clean);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) {
    out[i] = bin.charCodeAt(i) & 0xff;
  }
  return out;
}

// =====================================================================
// SHA-256 & HMAC-SHA256 & RFC 5869 HKDF-SHA256 (Synchronous Pure-TS)
// =====================================================================
const REUSABLE_SHA256_W = new Uint32Array(64);
const SHA256_K = new Uint32Array([
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]);

export function sha256(data: Uint8Array): Uint8Array<ArrayBuffer> {
  let h0 = 0x6a09e667;
  let h1 = 0xbb67ae85;
  let h2 = 0x3c6ef372;
  let h3 = 0xa54ff53a;
  let h4 = 0x510e527f;
  let h5 = 0x9b05688c;
  let h6 = 0x1f83d9ab;
  let h7 = 0x5be0cd19;

  const bitLen = data.length * 8;
  const padLen = (data.length + 9 + 63) & ~63;
  const padded = new Uint8Array(padLen);
  padded.set(data);
  padded[data.length] = 0x80;
  const view = new DataView(padded.buffer);
  view.setUint32(padLen - 4, bitLen >>> 0, false);
  view.setUint32(padLen - 8, Math.floor(bitLen / 0x100000000), false);

  const w = REUSABLE_SHA256_W;
  for (let offset = 0; offset < padLen; offset += 64) {
    for (let i = 0; i < 16; i++) {
      w[i] = view.getUint32(offset + i * 4, false);
    }
    for (let i = 16; i < 64; i++) {
      const w15 = w[i - 15];
      const w2 = w[i - 2];
      const s0 = ((w15 >>> 7) | (w15 << 25)) ^ ((w15 >>> 18) | (w15 << 14)) ^ (w15 >>> 3);
      const s1 = ((w2 >>> 17) | (w2 << 15)) ^ ((w2 >>> 19) | (w2 << 13)) ^ (w2 >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) >>> 0;
    }

    let a = h0;
    let b = h1;
    let c = h2;
    let d = h3;
    let e = h4;
    let f = h5;
    let g = h6;
    let h = h7;

    for (let i = 0; i < 64; i++) {
      const S1 = ((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7));
      const ch = (e & f) ^ (~e & g);
      const temp1 = (h + S1 + ch + SHA256_K[i] + w[i]) >>> 0;
      const S0 = ((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10));
      const maj = (a & b) ^ (a & c) ^ (b & c);
      const temp2 = (S0 + maj) >>> 0;

      h = g;
      g = f;
      f = e;
      e = (d + temp1) >>> 0;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) >>> 0;
    }

    h0 = (h0 + a) >>> 0;
    h1 = (h1 + b) >>> 0;
    h2 = (h2 + c) >>> 0;
    h3 = (h3 + d) >>> 0;
    h4 = (h4 + e) >>> 0;
    h5 = (h5 + f) >>> 0;
    h6 = (h6 + g) >>> 0;
    h7 = (h7 + h) >>> 0;
  }

  const out = new Uint8Array(32);
  const outDv = new DataView(out.buffer);
  outDv.setUint32(0, h0, false);
  outDv.setUint32(4, h1, false);
  outDv.setUint32(8, h2, false);
  outDv.setUint32(12, h3, false);
  outDv.setUint32(16, h4, false);
  outDv.setUint32(20, h5, false);
  outDv.setUint32(24, h6, false);
  outDv.setUint32(28, h7, false);
  w.fill(0);
  padded.fill(0);
  return out;
}

export function hmacSha256(key: Uint8Array, message: Uint8Array): Uint8Array<ArrayBuffer> {
  const blockSize = 64;
  const k = key.length > blockSize ? sha256(key) : key;
  const oKeyPad = new Uint8Array(blockSize + 32);
  const iKeyPad = new Uint8Array(blockSize + message.length);
  for (let i = 0; i < blockSize; i++) {
    const kb = i < k.length ? k[i] : 0;
    oKeyPad[i] = kb ^ 0x5c;
    iKeyPad[i] = kb ^ 0x36;
  }
  iKeyPad.set(message, blockSize);
  const innerHash = sha256(iKeyPad);
  oKeyPad.set(innerHash, blockSize);
  const mac = sha256(oKeyPad);
  zeroize(oKeyPad);
  zeroize(iKeyPad);
  zeroize(innerHash);
  return mac;
}

export function hkdfSha256(salt: Uint8Array, ikm: Uint8Array, info: Uint8Array, length: number): Uint8Array<ArrayBuffer> {
  const actualSalt = salt.length > 0 ? salt : new Uint8Array(32);
  const prk = hmacSha256(actualSalt, ikm);
  const blocks = Math.ceil(length / 32);
  const okm = new Uint8Array(blocks * 32);
  let prev: Uint8Array = new Uint8Array(0);

  for (let i = 1; i <= blocks; i++) {
    const input = new Uint8Array(prev.length + info.length + 1);
    input.set(prev, 0);
    input.set(info, prev.length);
    input[prev.length + info.length] = i & 0xff;
    prev = hmacSha256(prk, input);
    okm.set(prev, (i - 1) * 32);
    zeroize(input);
  }
  zeroize(prk);
  return okm.slice(0, length);
}

// =====================================================================
// RFC 7748 CURVE25519 / X25519 (Montgomery Ladder via BigInt mod 2^255-19)
// =====================================================================
const CURVE_P = (1n << 255n) - 19n;
const CURVE_A24 = 121665n;
const MASK_255 = (1n << 255n) - 1n;

export function clampX25519Scalar(scalar: Uint8Array): Uint8Array {
  if (scalar.length !== 32) {
    throw new RangeError(`X25519 scalar must be 32 bytes, got ${scalar.length}`);
  }
  const out = scalar.slice();
  out[0] &= 248;
  out[31] &= 127;
  out[31] |= 64;
  return out;
}

function bytesLeToBigInt(bytes: Uint8Array): bigint {
  let result = 0n;
  for (let i = bytes.length - 1; i >= 0; i--) {
    result = (result << 8n) | BigInt(bytes[i]);
  }
  return result;
}

function bigIntToBytesLe(val: bigint, length: number): Uint8Array {
  const out = new Uint8Array(length);
  let v = val;
  for (let i = 0; i < length; i++) {
    out[i] = Number(v & 0xffn);
    v >>= 8n;
  }
  return out;
}

function modP(n: bigint): bigint {
  const r = n % CURVE_P;
  return r >= 0n ? r : r + CURVE_P;
}

function modPow(base: bigint, exp: bigint, mod: bigint): bigint {
  let result = 1n;
  let b = base % mod;
  if (b < 0n) b += mod;
  let e = exp;
  while (e > 0n) {
    if ((e & 1n) === 1n) {
      result = (result * b) % mod;
    }
    e >>= 1n;
    if (e > 0n) {
      b = (b * b) % mod;
    }
  }
  return result;
}

export function x25519(kBytes: Uint8Array, uBytes: Uint8Array): Uint8Array {
  if (kBytes.length !== 32 || uBytes.length !== 32) {
    throw new RangeError('X25519 expects 32-byte scalar and u-coordinate.');
  }
  const clamped = clampX25519Scalar(kBytes);
  const k = bytesLeToBigInt(clamped);
  const u = (bytesLeToBigInt(uBytes) & MASK_255) % CURVE_P;
  zeroize(clamped);

  const x1 = u;
  let x2 = 1n;
  let z2 = 0n;
  let x3 = u;
  let z3 = 1n;
  let swap = 0n;

  for (let t = 254n; t >= 0n; t--) {
    const kt = (k >> t) & 1n;
    swap ^= kt;
    if (swap !== 0n) {
      let tmp = x2;
      x2 = x3;
      x3 = tmp;
      tmp = z2;
      z2 = z3;
      z3 = tmp;
    }
    swap = kt;

    const A = modP(x2 + z2);
    const AA = modP(A * A);
    const B = modP(x2 - z2);
    const BB = modP(B * B);
    const E = modP(AA - BB);
    const C = modP(x3 + z3);
    const D = modP(x3 - z3);
    const DA = modP(D * A);
    const CB = modP(C * B);
    const sumDaCb = modP(DA + CB);
    const diffDaCb = modP(DA - CB);
    x3 = modP(sumDaCb * sumDaCb);
    z3 = modP(x1 * modP(diffDaCb * diffDaCb));
    x2 = modP(AA * BB);
    z2 = modP(E * modP(AA + CURVE_A24 * E));
  }

  if (swap !== 0n) {
    const tx = x2;
    x2 = x3;
    x3 = tx;
    const tz = z2;
    z2 = z3;
    z3 = tz;
  }

  const res = modP(x2 * modPow(z2, CURVE_P - 2n, CURVE_P));
  return bigIntToBytesLe(res, 32);
}

export function generateX25519Keypair(): { priv: Uint8Array; pub: Uint8Array } {
  const priv = randomBytes(32);
  const basePoint = new Uint8Array(32);
  basePoint[0] = 9;
  const pub = x25519(priv, basePoint);
  return { priv, pub };
}

// =====================================================================
// RFC 8439 ChaCha20-Poly1305 AEAD (Zero-BigInt 26-bit Limb + Uint32 XOR)
// =====================================================================

function le32(b: Uint8Array, off: number): number {
  return (b[off] | (b[off + 1] << 8) | (b[off + 2] << 16) | (b[off + 3] << 24)) >>> 0;
}

function writeLe32(out: Uint8Array, off: number, val: number): void {
  out[off] = val & 0xff;
  out[off + 1] = (val >>> 8) & 0xff;
  out[off + 2] = (val >>> 16) & 0xff;
  out[off + 3] = (val >>> 24) & 0xff;
}

const IS_LITTLE_ENDIAN = new Uint8Array(new Uint32Array([1]).buffer)[0] === 1;
const REUSABLE_BLOCK_WORDS = new Uint32Array(16);
const REUSABLE_BLOCK_BYTES = new Uint8Array(REUSABLE_BLOCK_WORDS.buffer);
const REUSABLE_TAIL16 = new Uint8Array(16);
const REUSABLE_TAIL16_WORDS = new Uint32Array(REUSABLE_TAIL16.buffer, 0, 4);
const REUSABLE_POLY_KEY_WORDS = new Uint32Array(8);
const REUSABLE_TAG16 = new Uint8Array(TAG_SIZE);
const EMPTY_BYTES = new Uint8Array(0);
// Cached scratch Uint32Array views keyed by backing ArrayBuffer to avoid per-frame allocations
let cachedSrcBuf: ArrayBufferLike | null = null;
let cachedSrcOff = -1;
let cachedSrcLen = -1;
let cachedSrc32: Uint32Array | null = null;
let cachedDstBuf: ArrayBufferLike | null = null;
let cachedDstOff = -1;
let cachedDstLen = -1;
let cachedDst32: Uint32Array | null = null;
let cachedPolyBuf: ArrayBufferLike | null = null;
let cachedPolyOff = -1;
let cachedPolyLen = -1;
let cachedPoly32: Uint32Array | null = null;

function chacha20BlockWordsInto32(
  s4: number, s5: number, s6: number, s7: number,
  s8: number, s9: number, s10: number, s11: number,
  s12: number,
  s13: number, s14: number, s15: number,
  outWords16: Uint32Array
): void {
  const s0 = 0x61707865;
  const s1 = 0x3320646e;
  const s2 = 0x79622d32;
  const s3 = 0x6b206574;

  let x0 = s0, x1 = s1, x2 = s2, x3 = s3;
  let x4 = s4, x5 = s5, x6 = s6, x7 = s7;
  let x8 = s8, x9 = s9, x10 = s10, x11 = s11;
  let x12 = s12 >>> 0, x13 = s13, x14 = s14, x15 = s15;

  for (let i = 0; i < 10; i++) {
    // Column rounds
    x0 = (x0 + x4) >>> 0; x12 ^= x0; x12 = ((x12 << 16) | (x12 >>> 16)) >>> 0;
    x8 = (x8 + x12) >>> 0; x4 ^= x8; x4 = ((x4 << 12) | (x4 >>> 20)) >>> 0;
    x0 = (x0 + x4) >>> 0; x12 ^= x0; x12 = ((x12 << 8) | (x12 >>> 24)) >>> 0;
    x8 = (x8 + x12) >>> 0; x4 ^= x8; x4 = ((x4 << 7) | (x4 >>> 25)) >>> 0;

    x1 = (x1 + x5) >>> 0; x13 ^= x1; x13 = ((x13 << 16) | (x13 >>> 16)) >>> 0;
    x9 = (x9 + x13) >>> 0; x5 ^= x9; x5 = ((x5 << 12) | (x5 >>> 20)) >>> 0;
    x1 = (x1 + x5) >>> 0; x13 ^= x1; x13 = ((x13 << 8) | (x13 >>> 24)) >>> 0;
    x9 = (x9 + x13) >>> 0; x5 ^= x9; x5 = ((x5 << 7) | (x5 >>> 25)) >>> 0;

    x2 = (x2 + x6) >>> 0; x14 ^= x2; x14 = ((x14 << 16) | (x14 >>> 16)) >>> 0;
    x10 = (x10 + x14) >>> 0; x6 ^= x10; x6 = ((x6 << 12) | (x6 >>> 20)) >>> 0;
    x2 = (x2 + x6) >>> 0; x14 ^= x2; x14 = ((x14 << 8) | (x14 >>> 24)) >>> 0;
    x10 = (x10 + x14) >>> 0; x6 ^= x10; x6 = ((x6 << 7) | (x6 >>> 25)) >>> 0;

    x3 = (x3 + x7) >>> 0; x15 ^= x3; x15 = ((x15 << 16) | (x15 >>> 16)) >>> 0;
    x11 = (x11 + x15) >>> 0; x7 ^= x11; x7 = ((x7 << 12) | (x7 >>> 20)) >>> 0;
    x3 = (x3 + x7) >>> 0; x15 ^= x3; x15 = ((x15 << 8) | (x15 >>> 24)) >>> 0;
    x11 = (x11 + x15) >>> 0; x7 ^= x11; x7 = ((x7 << 7) | (x7 >>> 25)) >>> 0;

    // Diagonal rounds
    x0 = (x0 + x5) >>> 0; x15 ^= x0; x15 = ((x15 << 16) | (x15 >>> 16)) >>> 0;
    x10 = (x10 + x15) >>> 0; x5 ^= x10; x5 = ((x5 << 12) | (x5 >>> 20)) >>> 0;
    x0 = (x0 + x5) >>> 0; x15 ^= x0; x15 = ((x15 << 8) | (x15 >>> 24)) >>> 0;
    x10 = (x10 + x15) >>> 0; x5 ^= x10; x5 = ((x5 << 7) | (x5 >>> 25)) >>> 0;

    x1 = (x1 + x6) >>> 0; x12 ^= x1; x12 = ((x12 << 16) | (x12 >>> 16)) >>> 0;
    x11 = (x11 + x12) >>> 0; x6 ^= x11; x6 = ((x6 << 12) | (x6 >>> 20)) >>> 0;
    x1 = (x1 + x6) >>> 0; x12 ^= x1; x12 = ((x12 << 8) | (x12 >>> 24)) >>> 0;
    x11 = (x11 + x12) >>> 0; x6 ^= x11; x6 = ((x6 << 7) | (x6 >>> 25)) >>> 0;

    x2 = (x2 + x7) >>> 0; x13 ^= x2; x13 = ((x13 << 16) | (x13 >>> 16)) >>> 0;
    x8 = (x8 + x13) >>> 0; x7 ^= x8; x7 = ((x7 << 12) | (x7 >>> 20)) >>> 0;
    x2 = (x2 + x7) >>> 0; x13 ^= x2; x13 = ((x13 << 8) | (x13 >>> 24)) >>> 0;
    x8 = (x8 + x13) >>> 0; x7 ^= x8; x7 = ((x7 << 7) | (x7 >>> 25)) >>> 0;

    x3 = (x3 + x4) >>> 0; x14 ^= x3; x14 = ((x14 << 16) | (x14 >>> 16)) >>> 0;
    x9 = (x9 + x14) >>> 0; x4 ^= x9; x4 = ((x4 << 12) | (x4 >>> 20)) >>> 0;
    x3 = (x3 + x4) >>> 0; x14 ^= x3; x14 = ((x14 << 8) | (x14 >>> 24)) >>> 0;
    x9 = (x9 + x14) >>> 0; x4 ^= x9; x4 = ((x4 << 7) | (x4 >>> 25)) >>> 0;
  }

  outWords16[0] = (x0 + s0) >>> 0;
  outWords16[1] = (x1 + s1) >>> 0;
  outWords16[2] = (x2 + s2) >>> 0;
  outWords16[3] = (x3 + s3) >>> 0;
  outWords16[4] = (x4 + s4) >>> 0;
  outWords16[5] = (x5 + s5) >>> 0;
  outWords16[6] = (x6 + s6) >>> 0;
  outWords16[7] = (x7 + s7) >>> 0;
  outWords16[8] = (x8 + s8) >>> 0;
  outWords16[9] = (x9 + s9) >>> 0;
  outWords16[10] = (x10 + s10) >>> 0;
  outWords16[11] = (x11 + s11) >>> 0;
  outWords16[12] = (x12 + (s12 >>> 0)) >>> 0;
  outWords16[13] = (x13 + s13) >>> 0;
  outWords16[14] = (x14 + s14) >>> 0;
  outWords16[15] = (x15 + s15) >>> 0;
}

function chacha20XorWordsInto(
  k0: number, k1: number, k2: number, k3: number,
  k4: number, k5: number, k6: number, k7: number,
  n0: number, n1: number, n2: number,
  blockWords16: Uint32Array,
  blockBytes64: Uint8Array,
  src: Uint8Array,
  srcOff: number,
  dst: Uint8Array,
  dstOff: number,
  len: number
): void {
  const canWordXor =
    IS_LITTLE_ENDIAN &&
    ((src.byteOffset + srcOff) & 3) === 0 &&
    ((dst.byteOffset + dstOff) & 3) === 0;
  let src32: Uint32Array | null = null;
  let dst32: Uint32Array | null = null;
  if (canWordXor) {
    const sByteOff = src.byteOffset + srcOff;
    const dByteOff = dst.byteOffset + dstOff;
    const wLen = len >>> 2;
    if (cachedSrcBuf === src.buffer && cachedSrcOff === sByteOff && cachedSrcLen === wLen && cachedSrc32) {
      src32 = cachedSrc32;
    } else {
      src32 = new Uint32Array(src.buffer, sByteOff, wLen);
      cachedSrcBuf = src.buffer;
      cachedSrcOff = sByteOff;
      cachedSrcLen = wLen;
      cachedSrc32 = src32;
    }
    if (src.buffer === dst.buffer && sByteOff === dByteOff) {
      dst32 = src32;
    } else if (cachedDstBuf === dst.buffer && cachedDstOff === dByteOff && cachedDstLen === wLen && cachedDst32) {
      dst32 = cachedDst32;
    } else {
      dst32 = new Uint32Array(dst.buffer, dByteOff, wLen);
      cachedDstBuf = dst.buffer;
      cachedDstOff = dByteOff;
      cachedDstLen = wLen;
      cachedDst32 = dst32;
    }
  }

  let ctr = 1;
  let offset = 0;
  while (offset < len) {
    chacha20BlockWordsInto32(k0, k1, k2, k3, k4, k5, k6, k7, ctr, n0, n1, n2, blockWords16);
    const remaining = len - offset;
    if (src32 !== null && dst32 !== null && remaining >= 64) {
      const wOff = offset >>> 2;
      dst32[wOff] = src32[wOff] ^ blockWords16[0];
      dst32[wOff + 1] = src32[wOff + 1] ^ blockWords16[1];
      dst32[wOff + 2] = src32[wOff + 2] ^ blockWords16[2];
      dst32[wOff + 3] = src32[wOff + 3] ^ blockWords16[3];
      dst32[wOff + 4] = src32[wOff + 4] ^ blockWords16[4];
      dst32[wOff + 5] = src32[wOff + 5] ^ blockWords16[5];
      dst32[wOff + 6] = src32[wOff + 6] ^ blockWords16[6];
      dst32[wOff + 7] = src32[wOff + 7] ^ blockWords16[7];
      dst32[wOff + 8] = src32[wOff + 8] ^ blockWords16[8];
      dst32[wOff + 9] = src32[wOff + 9] ^ blockWords16[9];
      dst32[wOff + 10] = src32[wOff + 10] ^ blockWords16[10];
      dst32[wOff + 11] = src32[wOff + 11] ^ blockWords16[11];
      dst32[wOff + 12] = src32[wOff + 12] ^ blockWords16[12];
      dst32[wOff + 13] = src32[wOff + 13] ^ blockWords16[13];
      dst32[wOff + 14] = src32[wOff + 14] ^ blockWords16[14];
      dst32[wOff + 15] = src32[wOff + 15] ^ blockWords16[15];
      offset += 64;
    } else if (src32 !== null && dst32 !== null && remaining >= 4) {
      const fullWords = remaining >>> 2;
      const wOff = offset >>> 2;
      for (let w = 0; w < fullWords; w++) {
        dst32[wOff + w] = src32[wOff + w] ^ blockWords16[w];
      }
      const byteDone = fullWords << 2;
      const sBase = srcOff + offset;
      const dBase = dstOff + offset;
      if (IS_LITTLE_ENDIAN) {
        for (let i = byteDone; i < remaining; i++) {
          dst[dBase + i] = src[sBase + i] ^ blockBytes64[i];
        }
      } else {
        for (let i = byteDone; i < remaining; i++) {
          const kb = (blockWords16[i >>> 2] >>> ((i & 3) << 3)) & 0xff;
          dst[dBase + i] = src[sBase + i] ^ kb;
        }
      }
      offset += remaining;
    } else {
      const take = remaining < 64 ? remaining : 64;
      const sBase = srcOff + offset;
      const dBase = dstOff + offset;
      if (IS_LITTLE_ENDIAN) {
        for (let i = 0; i < take; i++) {
          dst[dBase + i] = src[sBase + i] ^ blockBytes64[i];
        }
      } else {
        for (let i = 0; i < take; i++) {
          const kb = (blockWords16[i >>> 2] >>> ((i & 3) << 3)) & 0xff;
          dst[dBase + i] = src[sBase + i] ^ kb;
        }
      }
      offset += take;
    }
    ctr = (ctr + 1) >>> 0;
  }
}

/**
 * Pure-TS 26-bit limb Poly1305-AEAD tag computation (RFC 8439 §2.8).
 * Zero BigInt allocations; all intermediate sums remain strictly < 2^49 (< Number.MAX_SAFE_INTEGER).
 */
function poly1305AeadTag(
  polyKeyWords: Uint32Array,
  aad: Uint8Array,
  ct: Uint8Array,
  ctOff: number,
  ctLen: number,
  outTag?: Uint8Array
): Uint8Array {
  const t0 = polyKeyWords[0] & 0x0fffffff;
  const t1 = polyKeyWords[1] & 0x0ffffffc;
  const t2 = polyKeyWords[2] & 0x0ffffffc;
  const t3 = polyKeyWords[3] & 0x0ffffffc;

  const r0 = t0 & 0x3ffffff;
  const r1 = ((t0 >>> 26) | (t1 << 6)) & 0x3ffffff;
  const r2 = ((t1 >>> 20) | (t2 << 12)) & 0x3ffffff;
  const r3 = ((t2 >>> 14) | (t3 << 18)) & 0x3ffffff;
  const r4 = (t3 >>> 8) & 0x3ffffff;

  const s1 = r1 * 5;
  const s2 = r2 * 5;
  const s3 = r3 * 5;
  const s4 = r4 * 5;

  let h0 = 0;
  let h1 = 0;
  let h2 = 0;
  let h3 = 0;
  let h4 = 0;

  const mulBlock = (m0: number, m1: number, m2: number, m3: number): void => {
    h0 += m0 & 0x3ffffff;
    h1 += ((m0 >>> 26) | (m1 << 6)) & 0x3ffffff;
    h2 += ((m1 >>> 20) | (m2 << 12)) & 0x3ffffff;
    h3 += ((m2 >>> 14) | (m3 << 18)) & 0x3ffffff;
    h4 += (m3 >>> 8) | 0x1000000;

    // Split each 26/27-bit h_i into 16-bit low and 11-bit high so 5-term sums stay < 2^49
    const l0 = h0 & 0xffff;
    const u0 = h0 >>> 16;
    const l1 = h1 & 0xffff;
    const u1 = h1 >>> 16;
    const l2 = h2 & 0xffff;
    const u2 = h2 >>> 16;
    const l3 = h3 & 0xffff;
    const u3 = h3 >>> 16;
    const l4 = h4 & 0xffff;
    const u4 = h4 >>> 16;

    let lo = l0 * r0 + l1 * s4 + l2 * s3 + l3 * s2 + l4 * s1;
    let hi = u0 * r0 + u1 * s4 + u2 * s3 + u3 * s2 + u4 * s1;
    let t = hi + Math.floor(lo / 65536);
    h0 = (lo & 0xffff) + (t & 0x3ff) * 65536;
    let c = Math.floor(t / 1024);

    lo = c + l0 * r1 + l1 * r0 + l2 * s4 + l3 * s3 + l4 * s2;
    hi = u0 * r1 + u1 * r0 + u2 * s4 + u3 * s3 + u4 * s2;
    t = hi + Math.floor(lo / 65536);
    h1 = (lo & 0xffff) + (t & 0x3ff) * 65536;
    c = Math.floor(t / 1024);

    lo = c + l0 * r2 + l1 * r1 + l2 * r0 + l3 * s4 + l4 * s3;
    hi = u0 * r2 + u1 * r1 + u2 * r0 + u3 * s4 + u4 * s3;
    t = hi + Math.floor(lo / 65536);
    h2 = (lo & 0xffff) + (t & 0x3ff) * 65536;
    c = Math.floor(t / 1024);

    lo = c + l0 * r3 + l1 * r2 + l2 * r1 + l3 * r0 + l4 * s4;
    hi = u0 * r3 + u1 * r2 + u2 * r1 + u3 * r0 + u4 * s4;
    t = hi + Math.floor(lo / 65536);
    h3 = (lo & 0xffff) + (t & 0x3ff) * 65536;
    c = Math.floor(t / 1024);

    lo = c + l0 * r4 + l1 * r3 + l2 * r2 + l3 * r1 + l4 * r0;
    hi = u0 * r4 + u1 * r3 + u2 * r2 + u3 * r1 + u4 * r0;
    t = hi + Math.floor(lo / 65536);
    h4 = (lo & 0xffff) + (t & 0x3ff) * 65536;
    c = Math.floor(t / 1024);

    h0 += c * 5;
    c = Math.floor(h0 / 67108864);
    h0 &= 0x3ffffff;
    h1 += c;
  };

  const processSlice = (buf: Uint8Array, baseOff: number, totalLen: number): void => {
    const fullEnd = totalLen & ~15;
    if (IS_LITTLE_ENDIAN && ((buf.byteOffset + baseOff) & 3) === 0 && fullEnd >= 16) {
      const pByteOff = buf.byteOffset + baseOff;
      const pWLen = fullEnd >>> 2;
      let words: Uint32Array;
      if (cachedPolyBuf === buf.buffer && cachedPolyOff === pByteOff && cachedPolyLen === pWLen && cachedPoly32) {
        words = cachedPoly32;
      } else {
        words = new Uint32Array(buf.buffer, pByteOff, pWLen);
        cachedPolyBuf = buf.buffer;
        cachedPolyOff = pByteOff;
        cachedPolyLen = pWLen;
        cachedPoly32 = words;
      }
      for (let w = 0; w < words.length; w += 4) {
        mulBlock(words[w], words[w + 1], words[w + 2], words[w + 3]);
      }
    } else {
      for (let i = 0; i < fullEnd; i += 16) {
        const p = baseOff + i;
        mulBlock(le32(buf, p), le32(buf, p + 4), le32(buf, p + 8), le32(buf, p + 12));
      }
    }
    if (fullEnd < totalLen) {
      REUSABLE_TAIL16.fill(0);
      const tailLen = totalLen - fullEnd;
      for (let i = 0; i < tailLen; i++) {
        REUSABLE_TAIL16[i] = buf[baseOff + fullEnd + i];
      }
      if (IS_LITTLE_ENDIAN) {
        mulBlock(
          REUSABLE_TAIL16_WORDS[0],
          REUSABLE_TAIL16_WORDS[1],
          REUSABLE_TAIL16_WORDS[2],
          REUSABLE_TAIL16_WORDS[3]
        );
      } else {
        mulBlock(
          le32(REUSABLE_TAIL16, 0),
          le32(REUSABLE_TAIL16, 4),
          le32(REUSABLE_TAIL16, 8),
          le32(REUSABLE_TAIL16, 12)
        );
      }
    }
  };

  if (aad.length > 0) {
    processSlice(aad, 0, aad.length);
  }
  if (ctLen > 0) {
    processSlice(ct, ctOff, ctLen);
  }

  // Final 16-byte length block: le64(aad.length) || le64(ctLen) with bit 128 set
  const aadLo = aad.length >>> 0;
  const aadHi = Math.floor(aad.length / 0x100000000) >>> 0;
  const ctLo = ctLen >>> 0;
  const ctHi = Math.floor(ctLen / 0x100000000) >>> 0;
  mulBlock(aadLo, aadHi, ctLo, ctHi);

  // Full carry propagation & constant-time reduction mod (2^130 - 5)
  let c = h1 >>> 26;
  h1 &= 0x3ffffff;
  h2 += c;
  c = h2 >>> 26;
  h2 &= 0x3ffffff;
  h3 += c;
  c = h3 >>> 26;
  h3 &= 0x3ffffff;
  h4 += c;
  c = h4 >>> 26;
  h4 &= 0x3ffffff;
  h0 += c * 5;
  c = h0 >>> 26;
  h0 &= 0x3ffffff;
  h1 += c;

  let g0 = h0 + 5;
  c = g0 >>> 26;
  g0 &= 0x3ffffff;
  let g1 = h1 + c;
  c = g1 >>> 26;
  g1 &= 0x3ffffff;
  let g2 = h2 + c;
  c = g2 >>> 26;
  g2 &= 0x3ffffff;
  let g3 = h3 + c;
  c = g3 >>> 26;
  g3 &= 0x3ffffff;
  const g4 = h4 + c - (1 << 26);

  const mask = (g4 >>> 31) - 1;
  const nmask = ~mask;
  h0 = (h0 & nmask) | (g0 & mask);
  h1 = (h1 & nmask) | (g1 & mask);
  h2 = (h2 & nmask) | (g2 & mask);
  h3 = (h3 & nmask) | (g3 & mask);
  h4 = (h4 & nmask) | (g4 & mask);

  const f0 = (h0 | (h1 << 26)) >>> 0;
  const f1 = ((h1 >>> 6) | (h2 << 20)) >>> 0;
  const f2 = ((h2 >>> 12) | (h3 << 14)) >>> 0;
  const f3 = ((h3 >>> 18) | (h4 << 8)) >>> 0;

  const s0 = polyKeyWords[4];
  const s1w = polyKeyWords[5];
  const s2w = polyKeyWords[6];
  const s3w = polyKeyWords[7];

  const sum0 = f0 + (s0 >>> 0);
  const sum1 = f1 + (s1w >>> 0) + Math.floor(sum0 / 0x100000000);
  const sum2 = f2 + (s2w >>> 0) + Math.floor(sum1 / 0x100000000);
  const sum3 = f3 + (s3w >>> 0) + Math.floor(sum2 / 0x100000000);

  const tag = outTag ?? new Uint8Array(TAG_SIZE);
  writeLe32(tag, 0, sum0 >>> 0);
  writeLe32(tag, 4, sum1 >>> 0);
  writeLe32(tag, 8, sum2 >>> 0);
  writeLe32(tag, 12, sum3 >>> 0);
  return tag;
}

function chacha20Poly1305EncryptInto(
  key: Uint8Array,
  nonce: Uint8Array,
  plaintext: Uint8Array,
  aad: Uint8Array,
  out: Uint8Array,
  outOff: number
): void {
  const k0 = le32(key, 0), k1 = le32(key, 4), k2 = le32(key, 8), k3 = le32(key, 12);
  const k4 = le32(key, 16), k5 = le32(key, 20), k6 = le32(key, 24), k7 = le32(key, 28);
  const n0 = le32(nonce, 0), n1 = le32(nonce, 4), n2 = le32(nonce, 8);

  const blockWords = REUSABLE_BLOCK_WORDS;
  const blockBytes = REUSABLE_BLOCK_BYTES;
  const polyKeyWords = REUSABLE_POLY_KEY_WORDS;
  chacha20BlockWordsInto32(k0, k1, k2, k3, k4, k5, k6, k7, 0, n0, n1, n2, blockWords);
  if (IS_LITTLE_ENDIAN) {
    polyKeyWords.set(blockWords.subarray(0, 8));
  } else {
    for (let i = 0; i < 8; i++) {
      const w = blockWords[i];
      polyKeyWords[i] =
        (((w & 0xff) << 24) | ((w & 0xff00) << 8) | ((w >>> 8) & 0xff00) | ((w >>> 24) & 0xff)) >>> 0;
    }
  }

  chacha20XorWordsInto(
    k0, k1, k2, k3, k4, k5, k6, k7, n0, n1, n2,
    blockWords, blockBytes, plaintext, 0, out, outOff, plaintext.length
  );
  poly1305AeadTag(polyKeyWords, aad, out, outOff, plaintext.length, REUSABLE_TAG16);
  out.set(REUSABLE_TAG16, outOff + plaintext.length);
  blockWords.fill(0);
  polyKeyWords.fill(0);
  REUSABLE_TAG16.fill(0);
}

export function chacha20Poly1305Encrypt(
  key: Uint8Array,
  nonce: Uint8Array,
  plaintext: Uint8Array,
  aad: Uint8Array = EMPTY_BYTES
): Uint8Array {
  if (key.length !== KEY_SIZE || nonce.length !== NONCE_SIZE) {
    throw new RangeError('ChaCha20-Poly1305 requires 32-byte key and 12-byte nonce.');
  }
  const out = new Uint8Array(plaintext.length + TAG_SIZE);
  chacha20Poly1305EncryptInto(key, nonce, plaintext, aad, out, 0);
  return out;
}

export function chacha20Poly1305Decrypt(
  key: Uint8Array,
  nonce: Uint8Array,
  ciphertextAndTag: Uint8Array,
  aad: Uint8Array = EMPTY_BYTES,
  outBuf?: Uint8Array
): Uint8Array | null {
  if (key.length !== KEY_SIZE || nonce.length !== NONCE_SIZE || ciphertextAndTag.length < TAG_SIZE) {
    return null;
  }
  const ctLen = ciphertextAndTag.length - TAG_SIZE;
  const k0 = le32(key, 0), k1 = le32(key, 4), k2 = le32(key, 8), k3 = le32(key, 12);
  const k4 = le32(key, 16), k5 = le32(key, 20), k6 = le32(key, 24), k7 = le32(key, 28);
  const n0 = le32(nonce, 0), n1 = le32(nonce, 4), n2 = le32(nonce, 8);

  const blockWords = REUSABLE_BLOCK_WORDS;
  const blockBytes = REUSABLE_BLOCK_BYTES;
  const polyKeyWords = REUSABLE_POLY_KEY_WORDS;
  chacha20BlockWordsInto32(k0, k1, k2, k3, k4, k5, k6, k7, 0, n0, n1, n2, blockWords);
  if (IS_LITTLE_ENDIAN) {
    polyKeyWords.set(blockWords.subarray(0, 8));
  } else {
    for (let i = 0; i < 8; i++) {
      const w = blockWords[i];
      polyKeyWords[i] =
        (((w & 0xff) << 24) | ((w & 0xff00) << 8) | ((w >>> 8) & 0xff00) | ((w >>> 24) & 0xff)) >>> 0;
    }
  }
  const computedTag = poly1305AeadTag(polyKeyWords, aad, ciphertextAndTag, 0, ctLen, REUSABLE_TAG16);
  polyKeyWords.fill(0);

  let diff = 0;
  for (let i = 0; i < TAG_SIZE; i++) {
    diff |= computedTag[i] ^ ciphertextAndTag[ctLen + i];
  }
  REUSABLE_TAG16.fill(0);
  if (diff !== 0) {
    blockWords.fill(0);
    return null;
  }
  const pt =
    outBuf && outBuf.length >= ctLen
      ? outBuf.subarray(0, ctLen)
      : new Uint8Array(ctLen);
  chacha20XorWordsInto(
    k0, k1, k2, k3, k4, k5, k6, k7, n0, n1, n2,
    blockWords, blockBytes, ciphertextAndTag, 0, pt, 0, ctLen
  );
  blockWords.fill(0);
  return pt;
}

// =====================================================================
// RFC 6479 128-bit Sliding Window Replay Guard
// =====================================================================
export class SlidingWindowReplayGuard {
  private readonly windowSize: bigint;
  private maxSeq = 0n;
  private bitmap = 0n;
  private initialized = false;

  constructor(windowSize = 128) {
    this.windowSize = BigInt(windowSize);
  }

  canAccept(seq: number): boolean {
    if (!Number.isInteger(seq) || seq <= 0) return false;
    const s = BigInt(seq);
    if (!this.initialized) return true;
    const diff = s - this.maxSeq;
    if (diff > 0n) return true;
    const absDiff = -diff;
    if (absDiff >= this.windowSize) return false;
    return (this.bitmap & (1n << absDiff)) === 0n;
  }

  validateAndUpdate(seq: number): boolean {
    if (!this.canAccept(seq)) return false;
    const s = BigInt(seq);
    if (!this.initialized) {
      this.maxSeq = s;
      this.bitmap = 1n;
      this.initialized = true;
      return true;
    }
    const diff = s - this.maxSeq;
    if (diff > 0n) {
      this.bitmap = diff < this.windowSize ? (this.bitmap << diff) | 1n : 1n;
      this.maxSeq = s;
      this.bitmap &= (1n << this.windowSize) - 1n;
    } else {
      this.bitmap |= 1n << -diff;
    }
    return true;
  }
}

// =====================================================================
// WEB CRYPTO VAULT (CST_ECDH_V2 + Mutual ECDH + AEAD Framing)
// =====================================================================
export class WebCryptoVault {
  private psk: Uint8Array;
  private cliPriv: Uint8Array;
  private cliPub: Uint8Array;
  private cliNonceN1: Uint8Array;
  private mutualChallenge: Uint8Array;
  private kSend: Uint8Array | null = null;
  private kRecv: Uint8Array | null = null;
  private txSeq = 0;
  private replayGuard = new SlidingWindowReplayGuard(128);
  private _keysReady = false;
  private _established = false;
  private _closed = false;

  constructor(preSharedKey: string | Uint8Array) {
    const raw = typeof preSharedKey === 'string' ? UTF8_ENCODER.encode(preSharedKey.trim()) : preSharedKey.slice();
    if (raw.length === 0) {
      throw new Error('Pre-shared key (PSK) cannot be empty.');
    }
    this.psk = raw;
    const kp = generateX25519Keypair();
    this.cliPriv = kp.priv;
    this.cliPub = kp.pub;
    this.cliNonceN1 = randomBytes(SALT_SIZE);
    this.mutualChallenge = randomBytes(SALT_SIZE);
  }

  get isKeysReady(): boolean {
    return this._keysReady && !this._closed;
  }

  get isEstablished(): boolean {
    return this._established && !this._closed;
  }

  /** Builds 34-byte mutual-auth vault initiation payload (`INIT_ECDH_VAULT_M:` + 16B challenge). */
  createMutualInitPayload(): Uint8Array<ArrayBuffer> {
    return concatBytes(MUTUAL_INIT_PREFIX, this.mutualChallenge);
  }

  /**
   * Verifies 91-byte host-authenticated mutual ECDH challenge (`CST_ECDH_V2`) and returns 80-byte response:
   * [32B CLIENT_PUB] [16B CLIENT_NONCE_N1] [32B HMAC_PROOF].
   * Rejects 59-byte unauthenticated challenges to prevent LAN MITM downgrade.
   */
  processHostChallenge(hostChallengePayload: Uint8Array): Uint8Array<ArrayBuffer> | null {
    if (this._closed || this._keysReady || hostChallengePayload.length !== 91) {
      return null;
    }
    const core59 = hostChallengePayload.subarray(0, 59);
    const hostMac = hostChallengePayload.subarray(59, 91);
    const macInput = concatBytes(MUTUAL_CHAL_TAG, this.mutualChallenge, core59);
    const expectedMac = hmacSha256(this.psk, macInput);
    zeroize(macInput);
    const valid = constantTimeEqual(hostMac, expectedMac);
    zeroize(expectedMac);
    if (!valid) {
      return null;
    }

    if (!constantTimeEqual(core59.subarray(0, 11), PROTOCOL_MAGIC)) {
      return null;
    }
    const hostPub = core59.subarray(11, 43);
    const hostNonceN2 = core59.subarray(43, 59);

    const shared = x25519(this.cliPriv, hostPub);
    let nonZero = 0;
    for (let i = 0; i < shared.length; i++) nonZero |= shared[i];
    if (nonZero === 0) {
      zeroize(shared);
      return null;
    }

    const proofData = concatBytes(PROTOCOL_MAGIC, hostPub, this.cliPub, this.cliNonceN1, hostNonceN2);
    const clientHmac = hmacSha256(this.psk, proofData);
    zeroize(proofData);

    const salt = concatBytes(this.cliNonceN1, hostNonceN2);
    this.kSend = hkdfSha256(salt, shared, CTX_CLIENT_TX, KEY_SIZE);
    this.kRecv = hkdfSha256(salt, shared, CTX_HOST_TX, KEY_SIZE);
    zeroize(shared);
    zeroize(salt);
    zeroize(this.cliPriv);

    const response80 = concatBytes(this.cliPub, this.cliNonceN1, clientHmac);
    zeroize(clientHmac);
    this._keysReady = true;
    return response80;
  }

  confirmEstablished(): void {
    if (!this._closed && this._keysReady) {
      this._established = true;
    }
  }

  encryptFrame(
    plaintext: Uint8Array,
    aad: Uint8Array = EMPTY_BYTES,
    forcedSeq?: number
  ): { framedPayload: Uint8Array; seq: number } {
    if (this._closed || !this._keysReady || !this.kSend) {
      throw new Error('WebCryptoVault is not initialized.');
    }
    let seq: number;
    if (forcedSeq !== undefined) {
      if (!Number.isInteger(forcedSeq) || forcedSeq <= 0 || forcedSeq <= this.txSeq) {
        throw new RangeError('Sequence number must strictly advance.');
      }
      seq = forcedSeq;
      this.txSeq = seq;
    } else {
      this.txSeq += 1;
      seq = this.txSeq;
    }

    const framedPayload = new Uint8Array(NONCE_SIZE + plaintext.length + TAG_SIZE);
    const dv = new DataView(framedPayload.buffer);
    dv.setUint32(0, 0, false);
    dv.setUint32(4, Math.floor(seq / 0x100000000) >>> 0, false);
    dv.setUint32(8, seq >>> 0, false);

    const nonce = framedPayload.subarray(0, NONCE_SIZE);
    chacha20Poly1305EncryptInto(this.kSend, nonce, plaintext, aad, framedPayload, NONCE_SIZE);
    return { framedPayload, seq };
  }

  decryptFrame(
    framedPayload: Uint8Array,
    aad: Uint8Array = EMPTY_BYTES,
    outBuf?: Uint8Array
  ): { plaintext: Uint8Array; seq: number } | null {
    if (this._closed || !this._keysReady || !this.kRecv || framedPayload.length < NONCE_SIZE + TAG_SIZE) {
      return null;
    }
    const nonce = framedPayload.subarray(0, NONCE_SIZE);
    const ctAndTag = framedPayload.subarray(NONCE_SIZE);
    const dv = new DataView(nonce.buffer, nonce.byteOffset, NONCE_SIZE);
    const epoch = dv.getUint32(0, false);
    if (epoch !== 0) {
      return null;
    }
    const seqHi = dv.getUint32(4, false);
    const seqLo = dv.getUint32(8, false);
    const seq = seqHi * 0x100000000 + seqLo;
    if (seq <= 0 || !Number.isSafeInteger(seq)) {
      return null;
    }
    if (!this.replayGuard.canAccept(seq)) {
      return null;
    }
    const pt = chacha20Poly1305Decrypt(this.kRecv, nonce, ctAndTag, aad, outBuf);
    if (pt === null) {
      return null;
    }
    if (!this.replayGuard.validateAndUpdate(seq)) {
      zeroize(pt);
      return null;
    }
    return { plaintext: pt, seq };
  }

  /**
   * Decrypts `framedPayload` in-place into its own ciphertext slice after verifying the Poly1305 tag
   * and replay window, avoiding per-frame plaintext buffer allocations when caller owns the buffer.
   */
  decryptFrameInPlace(
    framedPayload: Uint8Array,
    aad: Uint8Array = EMPTY_BYTES
  ): { plaintext: Uint8Array; seq: number } | null {
    if (framedPayload.length < NONCE_SIZE + TAG_SIZE) {
      return null;
    }
    const inPlaceTarget = framedPayload.subarray(NONCE_SIZE, framedPayload.length - TAG_SIZE);
    return this.decryptFrame(framedPayload, aad, inPlaceTarget);
  }

  encryptWirePacket(opcode: number, plaintext: Uint8Array, forcedSeq?: number): Uint8Array<ArrayBuffer> {
    if (this._closed || !this._keysReady || !this.kSend) {
      throw new Error('WebCryptoVault is not initialized.');
    }
    let seq: number;
    if (forcedSeq !== undefined) {
      if (!Number.isInteger(forcedSeq) || forcedSeq <= 0 || forcedSeq <= this.txSeq) {
        throw new RangeError('Sequence number must strictly advance.');
      }
      seq = forcedSeq;
      this.txSeq = seq;
    } else {
      this.txSeq += 1;
      seq = this.txSeq;
    }

    const wireLen = NONCE_SIZE + plaintext.length + TAG_SIZE;
    if (wireLen > MAX_WIRE_PAYLOAD_SIZE) {
      throw new RangeError(`Encrypted wire payload (${wireLen}B) exceeds ${MAX_WIRE_PAYLOAD_SIZE}B ceiling.`);
    }
    const out = new Uint8Array(HEADER_SIZE + wireLen);
    const dv = new DataView(out.buffer);
    out[0] = MAGIC_BYTE_0;
    out[1] = MAGIC_BYTE_1;
    out[2] = opcode & 0xff;
    out[3] = 0x02;
    dv.setUint32(4, seq >>> 0, false);
    dv.setUint32(8, wireLen >>> 0, false);
    dv.setUint32(12, 0, false);
    dv.setUint32(16, Math.floor(seq / 0x100000000) >>> 0, false);
    dv.setUint32(20, seq >>> 0, false);

    const aad = out.subarray(0, HEADER_SIZE);
    const nonce = out.subarray(HEADER_SIZE, HEADER_SIZE + NONCE_SIZE);
    chacha20Poly1305EncryptInto(this.kSend, nonce, plaintext, aad, out, HEADER_SIZE + NONCE_SIZE);
    return out;
  }

  decryptWirePacket(rawWireFrame: Uint8Array): { opcode: number; flags: number; seq: number; plaintext: Uint8Array } | null {
    if (rawWireFrame.length < HEADER_SIZE + NONCE_SIZE + TAG_SIZE) {
      return null;
    }
    if (rawWireFrame[0] !== MAGIC_BYTE_0 || rawWireFrame[1] !== MAGIC_BYTE_1) {
      return null;
    }
    const flags = rawWireFrame[3];
    if ((flags & 0x02) === 0) {
      return null;
    }
    const dv = new DataView(rawWireFrame.buffer, rawWireFrame.byteOffset, rawWireFrame.byteLength);
    const opcode = dv.getUint8(2);
    const wireSeq = dv.getUint32(4, false);
    const wireLen = dv.getUint32(8, false);
    if (wireLen > MAX_WIRE_PAYLOAD_SIZE || rawWireFrame.length !== HEADER_SIZE + wireLen) {
      return null;
    }
    const aad = rawWireFrame.subarray(0, HEADER_SIZE);
    const payload = rawWireFrame.subarray(HEADER_SIZE);
    const dec = this.decryptFrame(payload, aad);
    if (!dec) {
      return null;
    }
    // Enforce header sequence matches authenticated AEAD nonce sequence
    if (wireSeq !== (dec.seq >>> 0)) {
      zeroize(dec.plaintext);
      return null;
    }
    return { opcode, flags, seq: dec.seq, plaintext: dec.plaintext };
  }

  close(): void {
    this._closed = true;
    this._established = false;
    this._keysReady = false;
    zeroize(this.psk);
    zeroize(this.cliPriv);
    zeroize(this.cliNonceN1);
    zeroize(this.mutualChallenge);
    zeroize(this.kSend);
    zeroize(this.kRecv);
    this.kSend = null;
    this.kRecv = null;
  }
}

// =====================================================================
// CST-PAIR-X25519-V1 ENCRYPTED PIN ONBOARDING
// =====================================================================
export interface EncryptedPairSession {
  priv: Uint8Array;
  pub: Uint8Array;
  cliNonce: Uint8Array;
  pairKey?: Uint8Array;
  aad?: Uint8Array;
}

export function createEncryptedPairInit(deviceLabel: string): {
  session: EncryptedPairSession;
  message: { action: 'PAIR_INIT'; client_pub: string; client_nonce: string; device: string };
} {
  const { priv, pub } = generateX25519Keypair();
  const cliNonce = randomBytes(SALT_SIZE);
  return {
    session: { priv, pub, cliNonce },
    message: {
      action: 'PAIR_INIT',
      client_pub: toBase64(pub),
      client_nonce: toBase64(cliNonce),
      device: deviceLabel,
    },
  };
}

export function createEncryptedPairFinish(
  session: EncryptedPairSession,
  hostPubB64: string,
  hostNonceB64: string,
  pin: string,
  deviceLabel: string
): { action: 'PAIR_FINISH'; ciphertext: string; device: string } | null {
  const srvPub = fromBase64(hostPubB64);
  const srvNonce = fromBase64(hostNonceB64);
  if (srvPub.length !== 32 || srvNonce.length !== 16) {
    return null;
  }
  const shared = x25519(session.priv, srvPub);
  let nonZero = 0;
  for (let i = 0; i < shared.length; i++) nonZero |= shared[i];
  if (nonZero === 0) {
    zeroize(shared);
    return null;
  }
  zeroize(session.priv);

  const salt = concatBytes(session.cliNonce, srvNonce);
  const info = UTF8_ENCODER.encode('CST_PAIR_WRAP_V1');
  const pairKey = hkdfSha256(salt, shared, info, KEY_SIZE);
  zeroize(shared);
  zeroize(salt);

  const prefix = UTF8_ENCODER.encode('CST_PAIR_V1');
  const aad = concatBytes(prefix, session.pub, srvPub, session.cliNonce, srvNonce);
  session.pairKey = pairKey;
  session.aad = aad;

  const clientNonce = new Uint8Array(NONCE_SIZE); // 0x00 * 12
  const plaintext = UTF8_ENCODER.encode(JSON.stringify({ pin: pin.trim(), device: deviceLabel }));
  const ctAndTag = chacha20Poly1305Encrypt(pairKey, clientNonce, plaintext, aad);
  zeroize(plaintext);
  const wrapped = concatBytes(clientNonce, ctAndTag);

  return {
    action: 'PAIR_FINISH',
    ciphertext: toBase64(wrapped),
    device: deviceLabel,
  };
}

export function decryptEncryptedPairResult(
  session: EncryptedPairSession,
  ciphertextB64: string
): { pairingToken?: string; event?: string; [key: string]: unknown } | null {
  if (!session.pairKey || !session.aad) return null;
  const rawCt = fromBase64(ciphertextB64);
  if (rawCt.length < NONCE_SIZE + TAG_SIZE) return null;

  const expectedNonce = new Uint8Array(NONCE_SIZE);
  const ndv = new DataView(expectedNonce.buffer);
  ndv.setUint32(0, 0, false);
  ndv.setBigUint64(4, 1n, false);

  const gotNonce = rawCt.subarray(0, NONCE_SIZE);
  if (!constantTimeEqual(gotNonce, expectedNonce)) {
    return null;
  }
  const pt = chacha20Poly1305Decrypt(session.pairKey, gotNonce, rawCt.subarray(NONCE_SIZE), session.aad);
  if (pt === null) return null;

  try {
    const parsed = JSON.parse(UTF8_DECODER.decode(pt));
    return parsed && typeof parsed === 'object' ? parsed : null;
  } catch {
    return null;
  } finally {
    zeroize(pt);
  }
}

export function destroyEncryptedPairSession(session?: EncryptedPairSession | null): void {
  if (!session) return;
  zeroize(session.priv);
  zeroize(session.cliNonce);
  zeroize(session.pairKey);
}
