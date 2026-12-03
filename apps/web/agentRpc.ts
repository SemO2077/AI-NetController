/**
 * Shared Hardened Encrypted WebSocket RPC Transport for Node Express / AI Companion
 * ---------------------------------------------------------------------------------
 * Implements the canonical AI-NET/3.0-SECURE binary wire handshake with the Host Agent:
 *   1. Pre-flight SSRF validation (validateLanAgentHost) & TCP reachability probe
 *   2. OP_AUTH (0x06) 16-byte HMAC-SHA256 challenge-response
 *   3. Mutual X25519 ECDH + HKDF-SHA256 + ChaCha20-Poly1305 AEAD vault lock (CST_ECDH_V2)
 *   4. Strict 10 MiB payload ceiling, anti-downgrade enforcement, pre-auth OP_ERR abort,
 *      safe socket transmission, and guaranteed secret zeroization on teardown.
 */

import crypto from 'crypto';
import {
  HEADER_SIZE,
  MAGIC_BYTE_0,
  MAGIC_BYTE_1,
  MAX_WIRE_PAYLOAD_SIZE,
  WebCryptoVault,
} from './src/utils/cryptoVault.ts';
import { validateLanAgentHost } from './src/utils/networkGuard.ts';

export type TcpProbeFn = (ip: string, port: number, timeoutMs?: number) => Promise<{ open: boolean; rttMs: number }>;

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

export interface AgentRpcSessionCallbacks<T> {
  targetHost: string;
  port?: number;
  secret: string;
  useTls?: boolean;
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

  return new Promise<T>((resolve) => {
    let ws: WebSocket | null = null;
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
          if (activeWs.readyState === WebSocket.OPEN || activeWs.readyState === WebSocket.CONNECTING) {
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
        if (ws && ws.readyState === WebSocket.OPEN) {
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

      let sock: WebSocket;
      try {
        sock = new WebSocket(`${scheme}://${wsHost}:${safePort}`);
        sock.binaryType = 'arraybuffer';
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
              opts.onVaultReady(sendEncrypted, finish);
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

        opts.onDecryptedFrame(effectiveOpcode, effectivePayload, finish);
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

      sock.addEventListener('error', () => {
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
        finish(opts.onError(`Socket error contacting Host Agent at ${currentScheme}://${wsHost}:${safePort}`));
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
