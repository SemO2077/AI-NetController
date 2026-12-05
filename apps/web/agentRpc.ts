/**
 * Shared Hardened Encrypted WebSocket RPC Transport for Node Express / AI Companion
 * ---------------------------------------------------------------------------------
 * Implements the canonical AI-NET/3.0-SECURE binary wire handshake with the Host Agent:
 *   1. Pre-flight SSRF validation (validateLanAgentHost) & TCP reachability probe
 *   2. TLS certificate SHA-256 fingerprint pinning (or strict CA verification) for wss://
 *   3. OP_AUTH (0x06) 16-byte HMAC-SHA256 challenge-response
 *   4. Mutual X25519 ECDH + HKDF-SHA256 + ChaCha20-Poly1305 AEAD vault lock (CST_ECDH_V2)
 *   5. Strict 10 MiB payload ceiling, anti-downgrade enforcement, pre-auth OP_ERR abort,
 *      safe socket transmission, and guaranteed secret zeroization on teardown.
 */

import crypto from 'crypto';
import fs from 'fs';
import net from 'net';
import os from 'os';
import path from 'path';
import tls from 'tls';
import {
  HEADER_SIZE,
  MAGIC_BYTE_0,
  MAGIC_BYTE_1,
  MAX_WIRE_PAYLOAD_SIZE,
  WebCryptoVault,
} from './src/utils/cryptoVault.ts';
import { validateLanAgentHost } from './src/utils/networkGuard.ts';

export type TcpProbeFn = (ip: string, port: number, timeoutMs?: number) => Promise<{ open: boolean; rttMs: number }>;

export function normalizeCertSha256(raw?: string | null): string | undefined {
  if (!raw) return undefined;
  const cleaned = String(raw).replace(/[:\s-]/g, '').toLowerCase();
  return /^[0-9a-f]{64}$/.test(cleaned) ? cleaned : undefined;
}

export function readLocalTlsCertFingerprint(appDataDir?: string): string | undefined {
  const candidates: string[] = [];
  if (process.env.AI_TLS_CERT) candidates.push(process.env.AI_TLS_CERT);
  if (process.env.CST_TLS_CERT) candidates.push(process.env.CST_TLS_CERT);
  const baseDir =
    appDataDir ||
    (process.platform === 'win32'
      ? path.join(process.env.LOCALAPPDATA || path.join(process.env.USERPROFILE || os.homedir(), 'AppData', 'Local'), 'AI NetController')
      : path.join(os.homedir(), '.ai_netcontroller'));
  candidates.push(path.join(baseDir, 'tls_cert.pem'));

  for (const certPath of candidates) {
    try {
      if (!certPath || !fs.existsSync(certPath)) continue;
      const pem = fs.readFileSync(certPath);
      const x509 = new crypto.X509Certificate(pem);
      const fp = normalizeCertSha256(x509.fingerprint256);
      if (fp) return fp;
    } catch {
      // Try next candidate
    }
  }
  return undefined;
}

export function packPlainWireFrame(
  opcode: number,
  seq: number,
  payloadBytes: Uint8Array
): Uint8Array<ArrayBuffer> {
  if (payloadBytes.length > MAX_WIRE_PAYLOAD_SIZE) {
    throw new RangeError(`Wire payload (${payloadBytes.length}B) exceeds ${MAX_WIRE_PAYLOAD_SIZE}B ceiling`);
  }
  const out = new Uint8Array(HEADER_SIZE + payloadBytes.length);
  const dv = new DataView(out.buffer);
  out[0] = MAGIC_BYTE_0;
  out[1] = MAGIC_BYTE_1;
  out[2] = opcode & 0xff;
  out[3] = 0x00;
  dv.setUint32(4, seq >>> 0, false);
  dv.setUint32(8, payloadBytes.length >>> 0, false);
  out.set(payloadBytes, HEADER_SIZE);
  return out;
}

interface RpcSocketLike {
  readyState: number;
  binaryType: string;
  send(data: Uint8Array | string): void;
  close(code?: number, reason?: string): void;
  addEventListener(type: 'message', listener: (ev: { data: unknown }) => void): void;
  addEventListener(type: 'error', listener: (ev?: unknown) => void): void;
  addEventListener(type: 'close', listener: (ev: { code: number; reason: string }) => void): void;
}

const WS_CONNECTING = 0;
const WS_OPEN = 1;
const WS_CLOSING = 2;
const WS_CLOSED = 3;
const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

/**
 * Minimal RFC 6455 WebSocket client over Node `tls.connect` supporting
 * strict SHA-256 certificate pinning for self-signed LAN `wss://` Host Agents.
 * When no pin is provided, enforces `rejectUnauthorized: true` (never disables TLS auth unpinned).
 */
class PinnedWssSocket implements RpcSocketLike {
  public readyState = WS_CONNECTING;
  public binaryType = 'arraybuffer';

  private tlsSock: tls.TLSSocket;
  private messageListeners: Array<(ev: { data: unknown }) => void> = [];
  private errorListeners: Array<(ev?: unknown) => void> = [];
  private closeListeners: Array<(ev: { code: number; reason: string }) => void> = [];
  private rxBuf: Buffer = Buffer.alloc(0);
  private handshakeDone = false;
  private expectedAccept = '';
  private fragOpcode: number | null = null;
  private fragChunks: Buffer[] = [];
  private fragBytes = 0;
  private closedEmitted = false;
  private closeCode = 1006;
  private closeReason = '';

  constructor(host: string, port: number, pinnedCertSha256?: string) {
    const normalizedPin = normalizeCertSha256(pinnedCertSha256);
    if (pinnedCertSha256 && !normalizedPin) {
      throw new Error('Invalid TLS SHA-256 fingerprint format (expected 64 hex characters)');
    }

    const cleanHost = host.replace(/^\[|\]$/g, '');
    const keyBytes = crypto.randomBytes(16).toString('base64');
    this.expectedAccept = crypto
      .createHash('sha1')
      .update(keyBytes + WS_GUID)
      .digest('base64');

    const tlsOpts: tls.ConnectionOptions = {
      host: cleanHost,
      port,
      // Only set SNI servername for DNS hostnames (RFC 6066 forbids IP literals in SNI)
      servername: net.isIP(cleanHost) === 0 ? cleanHost : undefined,
      rejectUnauthorized: !normalizedPin,
      minVersion: 'TLSv1.2',
    };

    this.tlsSock = tls.connect(tlsOpts);

    this.tlsSock.on('secureConnect', () => {
      if (normalizedPin) {
        const cert = this.tlsSock.getPeerCertificate(false);
        if (!cert || !Buffer.isBuffer(cert.raw) || cert.raw.length === 0) {
          this.failWithError('Host Agent presented no TLS certificate for pinned verification');
          return;
        }
        const actualHex = crypto.createHash('sha256').update(cert.raw).digest('hex');
        const expectedBuf = Buffer.from(normalizedPin, 'hex');
        const actualBuf = Buffer.from(actualHex, 'hex');
        if (expectedBuf.length !== actualBuf.length || !crypto.timingSafeEqual(expectedBuf, actualBuf)) {
          this.failWithError(
            `Host Agent TLS certificate fingerprint mismatch (expected ${normalizedPin.slice(0, 12)}..., got ${actualHex.slice(0, 12)}...)`
          );
          return;
        }
      }

      const hostHeader = net.isIPv6(cleanHost) ? `[${cleanHost}]:${port}` : `${cleanHost}:${port}`;
      const reqLines = [
        `GET / HTTP/1.1`,
        `Host: ${hostHeader}`,
        `Upgrade: websocket`,
        `Connection: Upgrade`,
        `Sec-WebSocket-Key: ${keyBytes}`,
        `Sec-WebSocket-Version: 13`,
        '',
        '',
      ];
      this.tlsSock.write(reqLines.join('\r\n'));
    });

    this.tlsSock.on('data', (chunk: Buffer) => {
      this.handleData(chunk);
    });

    this.tlsSock.on('error', (err: Error) => {
      this.failWithError(err.message || 'TLS WebSocket error');
    });

    this.tlsSock.on('close', () => {
      this.emitClose(this.closeCode, this.closeReason);
    });
  }

  addEventListener(type: 'message', listener: (ev: { data: unknown }) => void): void;
  addEventListener(type: 'error', listener: (ev?: unknown) => void): void;
  addEventListener(type: 'close', listener: (ev: { code: number; reason: string }) => void): void;
  addEventListener(type: string, listener: (...args: any[]) => void): void {
    if (type === 'message') this.messageListeners.push(listener);
    else if (type === 'error') this.errorListeners.push(listener);
    else if (type === 'close') this.closeListeners.push(listener);
  }

  private failWithError(msg: string) {
    if (this.closedEmitted) return;
    this.readyState = WS_CLOSED;
    if (!this.closeReason) this.closeReason = msg;
    try {
      this.tlsSock.destroy();
    } catch {
      // ignore
    }
    for (const fn of this.errorListeners) {
      try {
        fn(new Error(msg));
      } catch {
        // ignore listener failure
      }
    }
    this.emitClose(1006, msg);
  }

  private emitClose(code: number, reason: string) {
    if (this.closedEmitted) return;
    this.closedEmitted = true;
    this.readyState = WS_CLOSED;
    for (const fn of this.closeListeners) {
      try {
        fn({ code, reason });
      } catch {
        // ignore
      }
    }
  }

  private writeFrame(opcode: number, payload: Buffer) {
    if (this.readyState !== WS_OPEN && opcode !== 0x08 && opcode !== 0x0a) return;
    const len = payload.length;
    const mask = crypto.randomBytes(4);
    let header: Buffer;
    if (len < 126) {
      header = Buffer.alloc(6);
      header[0] = 0x80 | (opcode & 0x0f);
      header[1] = 0x80 | len;
      mask.copy(header, 2);
    } else if (len <= 0xffff) {
      header = Buffer.alloc(8);
      header[0] = 0x80 | (opcode & 0x0f);
      header[1] = 0x80 | 126;
      header.writeUInt16BE(len, 2);
      mask.copy(header, 4);
    } else {
      header = Buffer.alloc(14);
      header[0] = 0x80 | (opcode & 0x0f);
      header[1] = 0x80 | 127;
      header.writeBigUInt64BE(BigInt(len), 2);
      mask.copy(header, 10);
    }
    const masked = Buffer.allocUnsafe(len);
    for (let i = 0; i < len; i++) {
      masked[i] = payload[i] ^ mask[i & 3];
    }
    try {
      this.tlsSock.write(Buffer.concat([header, masked]));
    } catch {
      // ignore write after close
    }
  }

  public send(data: Uint8Array | string): void {
    if (this.readyState !== WS_OPEN) {
      throw new Error('WebSocket is not open');
    }
    if (typeof data === 'string') {
      this.writeFrame(0x01, Buffer.from(data, 'utf-8'));
    } else {
      this.writeFrame(0x02, Buffer.from(data.buffer, data.byteOffset, data.byteLength));
    }
  }

  public close(code = 1000, reason = ''): void {
    if (this.readyState === WS_CLOSED || this.readyState === WS_CLOSING) return;
    this.closeCode = code;
    this.closeReason = reason;
    const wasOpen = this.readyState === WS_OPEN;
    this.readyState = WS_CLOSING;
    if (wasOpen) {
      const reasonBuf = Buffer.from(reason, 'utf-8').subarray(0, 123);
      const body = Buffer.alloc(2 + reasonBuf.length);
      body.writeUInt16BE(code, 0);
      reasonBuf.copy(body, 2);
      this.writeFrame(0x08, body);
    }
    try {
      this.tlsSock.end();
    } catch {
      // ignore
    }
  }

  private handleData(chunk: Buffer): void {
    this.rxBuf = this.rxBuf.length > 0 ? Buffer.concat([this.rxBuf, chunk]) : chunk;

    if (!this.handshakeDone) {
      const sep = this.rxBuf.indexOf('\r\n\r\n');
      if (sep < 0) {
        if (this.rxBuf.length > 16384) {
          this.failWithError('WebSocket upgrade header too large');
        }
        return;
      }
      const rawHeaders = this.rxBuf.subarray(0, sep).toString('latin1');
      this.rxBuf = this.rxBuf.subarray(sep + 4);
      const lines = rawHeaders.split('\r\n');
      const statusLine = lines[0] || '';
      if (!/^HTTP\/1\.[01]\s+101\b/i.test(statusLine)) {
        this.failWithError(`WebSocket upgrade failed: ${statusLine}`);
        return;
      }
      let acceptHeader = '';
      for (const line of lines.slice(1)) {
        const idx = line.indexOf(':');
        if (idx <= 0) continue;
        const k = line.slice(0, idx).trim().toLowerCase();
        const v = line.slice(idx + 1).trim();
        if (k === 'sec-websocket-accept') {
          acceptHeader = v;
        }
      }
      if (acceptHeader !== this.expectedAccept) {
        this.failWithError('Invalid Sec-WebSocket-Accept header');
        return;
      }
      this.handshakeDone = true;
      this.readyState = WS_OPEN;
    }

    while (this.rxBuf.length >= 2) {
      const b0 = this.rxBuf[0];
      const b1 = this.rxBuf[1];
      const fin = (b0 & 0x80) !== 0;
      const opcode = b0 & 0x0f;
      const masked = (b1 & 0x80) !== 0;
      let payloadLen = b1 & 0x7f;
      let offset = 2;

      if (payloadLen === 126) {
        if (this.rxBuf.length < 4) return;
        payloadLen = this.rxBuf.readUInt16BE(2);
        offset = 4;
      } else if (payloadLen === 127) {
        if (this.rxBuf.length < 10) return;
        const bigLen = this.rxBuf.readBigUInt64BE(2);
        if (bigLen > BigInt(MAX_WIRE_PAYLOAD_SIZE + HEADER_SIZE)) {
          this.failWithError('WebSocket frame exceeds maximum wire payload size');
          return;
        }
        payloadLen = Number(bigLen);
        offset = 10;
      }

      if (payloadLen > MAX_WIRE_PAYLOAD_SIZE + HEADER_SIZE) {
        this.failWithError('WebSocket frame exceeds maximum wire payload size');
        return;
      }

      const maskLen = masked ? 4 : 0;
      const totalLen = offset + maskLen + payloadLen;
      if (this.rxBuf.length < totalLen) return;

      let payload = this.rxBuf.subarray(offset + maskLen, totalLen);
      if (masked) {
        const maskKey = this.rxBuf.subarray(offset, offset + 4);
        const unmasked = Buffer.allocUnsafe(payloadLen);
        for (let i = 0; i < payloadLen; i++) {
          unmasked[i] = payload[i] ^ maskKey[i & 3];
        }
        payload = unmasked;
      }
      this.rxBuf = this.rxBuf.subarray(totalLen);

      if (opcode === 0x08) {
        this.closeCode = payload.length >= 2 ? payload.readUInt16BE(0) : 1000;
        this.closeReason = payload.length > 2 ? payload.subarray(2).toString('utf-8') : '';
        this.close(this.closeCode, this.closeReason);
        return;
      }
      if (opcode === 0x09) {
        this.writeFrame(0x0a, payload);
        continue;
      }
      if (opcode === 0x0a) {
        continue;
      }

      let finalOpcode = opcode;
      let fullPayload = payload;
      if (opcode !== 0x00) {
        if (!fin) {
          this.fragOpcode = opcode;
          this.fragChunks = [payload];
          this.fragBytes = payload.length;
          continue;
        }
      } else {
        if (this.fragOpcode === null) {
          this.failWithError('Unexpected WebSocket continuation frame');
          return;
        }
        this.fragBytes += payload.length;
        if (this.fragBytes > MAX_WIRE_PAYLOAD_SIZE + HEADER_SIZE) {
          this.failWithError('Fragmented WebSocket message exceeds ceiling');
          return;
        }
        this.fragChunks.push(payload);
        if (!fin) continue;
        finalOpcode = this.fragOpcode;
        fullPayload = Buffer.concat(this.fragChunks);
        this.fragOpcode = null;
        this.fragChunks = [];
        this.fragBytes = 0;
      }

      let eventData: unknown;
      if (finalOpcode === 0x01) {
        eventData = fullPayload.toString('utf-8');
      } else {
        const ab = new ArrayBuffer(fullPayload.length);
        new Uint8Array(ab).set(fullPayload);
        eventData = ab;
      }

      for (const fn of this.messageListeners) {
        try {
          fn({ data: eventData });
        } catch {
          // ignore listener failure
        }
      }
    }
  }
}

export interface AgentRpcSessionCallbacks<T> {
  targetHost: string;
  port?: number;
  secret: string;
  useTls?: boolean;
  tlsFingerprint?: string;
  timeoutMs: number;
  probeTimeoutMs?: number;
  closeReason?: string;
  probeTcpPort: TcpProbeFn;
  onOffline: (wsHost: string, port: number) => T;
  onInvalidHost: (error: string) => T;
  onError: (error: string) => T;
  onTimeout: (wsHost: string, port: number) => T;
  onCloseBeforeFinish?: (code: number, reason: string) => T;
  onVaultReady: (
    sendEncrypted: (opcode: number, plaintext: Uint8Array) => boolean,
    finish: (result: T) => void
  ) => void;
  onDecryptedFrame: (
    opcode: number,
    payload: Uint8Array,
    finish: (result: T) => void
  ) => void;
}

export async function runEncryptedAgentRpc<T>(opts: AgentRpcSessionCallbacks<T>): Promise<T> {
  const hostCheck = validateLanAgentHost(opts.targetHost);
  if (!hostCheck.ok) {
    return opts.onInvalidHost(hostCheck.error || 'Invalid target host');
  }
  const host = hostCheck.host;
  const wsHost = hostCheck.wsHost;
  const rawPort = opts.port ?? 8765;
  const safePort = Number.isInteger(rawPort) && rawPort >= 1 && rawPort <= 65535 ? rawPort : 8765;

  const probe = await opts.probeTcpPort(host, safePort, opts.probeTimeoutMs ?? 550);
  if (!probe.open) {
    return opts.onOffline(wsHost, safePort);
  }

  const secret = String(opts.secret || '').trim();
  if (!secret) {
    return opts.onError('Missing Host Agent authentication secret (PSK).');
  }

  const isLocalTarget = host === '127.0.0.1' || host === 'localhost' || host === '::1';
  const effectivePin =
    opts.tlsFingerprint !== undefined
      ? normalizeCertSha256(opts.tlsFingerprint)
      : isLocalTarget
      ? readLocalTlsCertFingerprint()
      : undefined;

  if (opts.tlsFingerprint && !effectivePin) {
    return opts.onError('Invalid pinned TLS SHA-256 fingerprint');
  }

  return new Promise<T>((resolve) => {
    let ws: RpcSocketLike | null = null;
    let settled = false;
    let authenticated = false;
    let challengeResponded = false;
    let vault: WebCryptoVault | null = null;
    let vaultReady = false;
    let readyCallbackFired = false;
    let currentScheme: 'ws' | 'wss' = opts.useTls === true ? 'wss' : 'ws';
    let tlsFallbackAttempted = opts.useTls !== undefined;

    const finish = (result: T) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try {
        vault?.close();
      } catch {
        // ignore zeroize cleanup errors
      }
      vault = null;
      const activeWs = ws;
      ws = null;
      if (activeWs) {
        try {
          if (activeWs.readyState === WS_OPEN || activeWs.readyState === WS_CONNECTING) {
            activeWs.close(1000, opts.closeReason || 'RPC complete');
          }
        } catch {
          // ignore close errors
        }
      }
      resolve(result);
    };

    const safeSend = (data: Uint8Array<ArrayBuffer>): boolean => {
      try {
        if (ws && ws.readyState === WS_OPEN) {
          ws.send(data);
          return true;
        }
        finish(opts.onError('Host Agent socket closed before message dispatch'));
        return false;
      } catch (err: unknown) {
        const msg = err instanceof Error ? err.message : 'Failed to transmit message to Host Agent';
        finish(opts.onError(msg));
        return false;
      }
    };

    const sendEncrypted = (opcode: number, plaintext: Uint8Array): boolean => {
      if (!vault || !vaultReady) {
        finish(opts.onError('Encrypted AEAD vault is not established'));
        return false;
      }
      try {
        const pkt = vault.encryptWirePacket(opcode, plaintext);
        return safeSend(pkt);
      } catch (err: unknown) {
        const msg = err instanceof Error ? err.message : 'AEAD encryption failed';
        finish(opts.onError(msg));
        return false;
      }
    };

    const timer = setTimeout(() => {
      finish(opts.onTimeout(wsHost, safePort));
    }, opts.timeoutMs);

    const openSocket = (scheme: 'ws' | 'wss') => {
      currentScheme = scheme;
      authenticated = false;
      challengeResponded = false;
      try {
        vault?.close();
      } catch {
        // ignore
      }
      vault = null;
      vaultReady = false;
      readyCallbackFired = false;

      let sock: RpcSocketLike;
      try {
        if (scheme === 'wss') {
          sock = new PinnedWssSocket(host, safePort, effectivePin);
        } else {
          const nativeWs = new WebSocket(`${scheme}://${wsHost}:${safePort}`);
          nativeWs.binaryType = 'arraybuffer';
          sock = nativeWs as unknown as RpcSocketLike;
        }
        ws = sock;
      } catch (err: unknown) {
        const msg = err instanceof Error ? err.message : 'WebSocket connection initialization failed';
        finish(opts.onError(msg));
        return;
      }

      sock.addEventListener('message', (ev) => {
        if (settled || ws !== sock) return;

        if (ev.data instanceof ArrayBuffer || ArrayBuffer.isView(ev.data)) {
          const bytes =
            ev.data instanceof ArrayBuffer
              ? new Uint8Array(ev.data)
              : new Uint8Array(ev.data.buffer, ev.data.byteOffset, ev.data.byteLength);
          if (bytes.length < HEADER_SIZE || bytes[0] !== MAGIC_BYTE_0 || bytes[1] !== MAGIC_BYTE_1) {
            return;
          }
          const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
          const opcode = dv.getUint8(2);
          const flags = dv.getUint8(3);
          const seq = dv.getUint32(4, false);
          const len = dv.getUint32(8, false);
          if (len > MAX_WIRE_PAYLOAD_SIZE || bytes.length !== HEADER_SIZE + len) {
            return;
          }
          const payload = bytes.subarray(HEADER_SIZE, HEADER_SIZE + len);

          // Pre-auth and post-auth OP_AUTH (0x06) state machine
          if (opcode === 0x06) {
            const statusStr = len <= 64 ? Buffer.from(payload).toString('utf-8').trim() : '';
            if (statusStr === 'OK_AUTHENTICATED' || statusStr === 'AUTH_OK') {
              authenticated = true;
              if (!vault) {
                vault = new WebCryptoVault(secret);
              }
              safeSend(packPlainWireFrame(0x06, 0, vault.createMutualInitPayload()));
              return;
            }
            if (statusStr === 'OK_ECDH_VAULT') {
              if (!vault || !vault.isKeysReady) {
                finish(opts.onError('Unexpected OK_ECDH_VAULT before ECDH key derivation'));
                return;
              }
              vault.confirmEstablished();
              vaultReady = true;
              if (!readyCallbackFired) {
                readyCallbackFired = true;
                try {
                  opts.onVaultReady(sendEncrypted, finish);
                } catch (err: unknown) {
                  const msg = err instanceof Error ? err.message : 'onVaultReady callback failed';
                  finish(opts.onError(msg));
                }
              }
              return;
            }
            if (len === 16 && !authenticated && !challengeResponded) {
              challengeResponded = true;
              const sig = crypto
                .createHmac('sha256', Buffer.from(secret, 'utf-8'))
                .update(payload)
                .digest();
              safeSend(packPlainWireFrame(0x06, seq, sig));
              return;
            }
            if (authenticated && vault && !vault.isKeysReady && len === 91) {
              const resp80 = vault.processHostChallenge(payload);
              if (!resp80) {
                finish(opts.onError('Host ECDH mutual authentication failed'));
                return;
              }
              safeSend(packPlainWireFrame(0x06, 0, resp80));
              return;
            }
            if (authenticated && vault && !vault.isKeysReady && len === 59) {
              finish(opts.onError('Rejected unauthenticated 59-byte ECDH challenge (MITM downgrade protection)'));
              return;
            }
            if (statusStr) {
              finish(opts.onError(statusStr));
            }
            return;
          }

          // Fail closed before AEAD vault is established: only OP_ERR (0xEE) is accepted
          if (!vaultReady) {
            if (opcode === 0xee) {
              const errStr = Buffer.from(payload).toString('utf-8').trim();
              finish(opts.onError(errStr || 'Agent authentication rejected'));
            }
            return;
          }

          let effectiveOpcode = opcode;
          let effectivePayload = payload;
          if ((flags & 0x02) !== 0) {
            if (!vault) return;
            const dec = vault.decryptWirePacket(bytes);
            if (!dec) return;
            effectiveOpcode = dec.opcode;
            effectivePayload = dec.plaintext;
          } else if (opcode !== 0xee) {
            // Anti-downgrade: reject unencrypted operational frames once AEAD vault is active
            return;
          }

          try {
            opts.onDecryptedFrame(effectiveOpcode, effectivePayload, finish);
          } catch (err: unknown) {
            const msg = err instanceof Error ? err.message : 'onDecryptedFrame callback failed';
            finish(opts.onError(msg));
          }
          return;
        }

        if (typeof ev.data !== 'string') return;
        // Anti-downgrade & fail-closed: never accept plaintext JSON operational/auth frames
        if (vaultReady) {
          finish(opts.onError('Anti-downgrade guard: rejected plaintext text frame after AEAD vault lock'));
          return;
        }

        try {
          const parsed: unknown = JSON.parse(ev.data);
          if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
            const obj = parsed as Record<string, unknown>;
            if (obj.event === 'ERROR') {
              finish(opts.onError(String(obj.error || 'Agent authentication rejected')));
              return;
            }
          }
        } catch {
          // Fall through to fail-closed rejection below
        }
        finish(opts.onError('Rejected unauthenticated plaintext JSON frame (binary OP_AUTH + ECDH AEAD vault required)'));
      });

      sock.addEventListener('error', (err?: unknown) => {
        if (settled || ws !== sock) return;
        if (!authenticated && !tlsFallbackAttempted && currentScheme === 'ws') {
          tlsFallbackAttempted = true;
          try {
            sock.close();
          } catch {
            // ignore
          }
          openSocket('wss');
          return;
        }
        const detail = err instanceof Error && err.message ? `: ${err.message}` : '';
        finish(opts.onError(`Socket error contacting Host Agent at ${currentScheme}://${wsHost}:${safePort}${detail}`));
      });

      sock.addEventListener('close', (ev) => {
        if (settled || ws !== sock) return;
        if (!authenticated && !tlsFallbackAttempted && currentScheme === 'ws') {
          tlsFallbackAttempted = true;
          openSocket('wss');
          return;
        }
        if (opts.onCloseBeforeFinish) {
          finish(opts.onCloseBeforeFinish(ev.code, ev.reason || ''));
        } else {
          finish(opts.onError(ev.reason || `Host Agent closed connection (code ${ev.code})`));
        }
      });
    };

    openSocket(currentScheme);
  });
}
