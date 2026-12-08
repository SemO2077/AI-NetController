/**
 * AI NetController - Cryptographic Vault, Node Crypto Interop & SSRF Guard Verification Suite
 */

import crypto from 'node:crypto';
import {
  x25519,
  chacha20Poly1305Encrypt,
  chacha20Poly1305Decrypt,
  SlidingWindowReplayGuard,
  WebCryptoVault,
  createEncryptedPairInit,
  createEncryptedPairFinish,
  decryptEncryptedPairResult,
  destroyEncryptedPairSession,
  toBase64,
  fromBase64,
  MAX_WIRE_PAYLOAD_SIZE,
} from '../utils/cryptoVault.ts';
import { validateLanAgentHost } from '../utils/networkGuard.ts';
import { packFrame, Opcode } from '../utils/binaryFramer.ts';
import {
  buildHostWsUri,
  deobfuscateShellCommand,
  getStoredAuthToken,
  inspectCommandSecurity,
  saveAuthToken,
} from '../services/securityService.ts';
import { compareSemver } from '../utils/semver.ts';
import {
  applyUpdateExecutionOutcome,
  reconcileUpdateComponentsFromServer,
} from '../utils/updateStateHelpers.ts';

let totalTests = 0;
let passedTests = 0;
let failedTests = 0;

function assert(condition: boolean, suite: string, detail: string) {
  totalTests++;
  if (condition) {
    passedTests++;
    console.log(`  [PASS] ${suite}: ${detail}`);
  } else {
    failedTests++;
    console.error(`  [FAIL] ${suite}: ${detail}`);
  }
}

function hexToBytes(hex: string): Uint8Array {
  const clean = hex.replace(/\s+/g, '');
  const out = new Uint8Array(clean.length / 2);
  for (let i = 0; i < out.length; i++) {
    out[i] = parseInt(clean.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
}

function bytesToHex(bytes: Uint8Array): string {
  return Array.from(bytes)
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
}

// SPKI/PKCS8 DER prefixes for raw 32-byte X25519 keys in Node.js crypto
const X25519_SPKI_PREFIX = Buffer.from('302a300506032b656e032100', 'hex');
const X25519_PKCS8_PREFIX = Buffer.from('302e020100300506032b656e04220420', 'hex');

function nodeX25519FromRawPub(pubRaw: Uint8Array): crypto.KeyObject {
  return crypto.createPublicKey({
    key: Buffer.concat([X25519_SPKI_PREFIX, Buffer.from(pubRaw)]),
    format: 'der',
    type: 'spki',
  });
}

function nodeX25519RawPub(pubKey: crypto.KeyObject): Uint8Array {
  const der = pubKey.export({ format: 'der', type: 'spki' }) as Buffer;
  return new Uint8Array(der.subarray(der.length - 32));
}

function nodeX25519Shared(privKey: crypto.KeyObject, peerPubRaw: Uint8Array): Uint8Array {
  return new Uint8Array(
    crypto.diffieHellman({
      privateKey: privKey,
      publicKey: nodeX25519FromRawPub(peerPubRaw),
    })
  );
}

console.log('================================================================');
console.log('  AI NetController - Crypto Vault & Security Verification');
console.log('================================================================\n');

// 1. RFC 7748 Section 6.1 X25519 Test Vector
{
  const alicePriv = hexToBytes('77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a');
  const expectedAlicePub = '8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a';
  const bobPriv = hexToBytes('5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb');
  const expectedBobPub = 'de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f';
  const expectedShared = '4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742';

  const basePoint = new Uint8Array(32);
  basePoint[0] = 9;
  const alicePub = x25519(alicePriv, basePoint);
  const bobPub = x25519(bobPriv, basePoint);
  const sharedA = x25519(alicePriv, bobPub);
  const sharedB = x25519(bobPriv, alicePub);

  assert(
    bytesToHex(alicePub) === expectedAlicePub &&
      bytesToHex(bobPub) === expectedBobPub &&
      bytesToHex(sharedA) === expectedShared &&
      bytesToHex(sharedB) === expectedShared,
    'RFC 7748 X25519',
    'Public key generation and shared secret derivation match RFC 7748 §6.1 bit-for-bit'
  );
}

// 2. RFC 8439 Section 2.8.2 ChaCha20-Poly1305 AEAD Vector + Tamper Rejection
{
  const key = hexToBytes('808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f');
  const nonce = hexToBytes('070000004041424344454647');
  const aad = hexToBytes('50515253c0c1c2c3c4c5c6c7');
  const ptText = "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.";
  const pt = new TextEncoder().encode(ptText);

  const expectedCtHex =
    'd31a8d34648e60db7b86afbc53ef7ec2' +
    'a4aded51296e08fea9e2b5a736ee62d6' +
    '3dbea45e8ca9671282fafb69da92728b' +
    '1a71de0a9e060b2905d6a5b67ecd3b36' +
    '92ddbd7f2d778b8c9803aee328091b58' +
    'fab324e4fad675945585808b4831d7bc' +
    '3ff4def08e4b7a9de576d26586cec64b' +
    '6116';
  const expectedTagHex = '1ae10b594f09e26a7e902ecbd0600691';

  const ctAndTag = chacha20Poly1305Encrypt(key, nonce, pt, aad);
  const ctHex = bytesToHex(ctAndTag.subarray(0, pt.length));
  const tagHex = bytesToHex(ctAndTag.subarray(pt.length));
  const decrypted = chacha20Poly1305Decrypt(key, nonce, ctAndTag, aad);

  const tamperedCt = ctAndTag.slice();
  tamperedCt[10] ^= 0x01;
  const tamperedAad = aad.slice();
  tamperedAad[0] ^= 0x01;

  assert(
    ctHex === expectedCtHex &&
      tagHex === expectedTagHex &&
      decrypted !== null &&
      new TextDecoder().decode(decrypted) === ptText &&
      chacha20Poly1305Decrypt(key, nonce, tamperedCt, aad) === null &&
      chacha20Poly1305Decrypt(key, nonce, ctAndTag, tamperedAad) === null,
    'RFC 8439 ChaCha20-Poly1305',
    'AEAD encryption, decryption, and ciphertext/AAD tamper rejection match RFC 8439 §2.8.2'
  );
}

// 3. RFC 6479 Sliding Window Replay Guard
{
  const guard = new SlidingWindowReplayGuard(128);
  const okInit = guard.validateAndUpdate(1) && guard.validateAndUpdate(2) && guard.validateAndUpdate(5);
  const okOod = guard.canAccept(3) && guard.validateAndUpdate(3);
  const dupRejected = !guard.canAccept(3) && !guard.validateAndUpdate(3);
  const zeroRejected = !guard.validateAndUpdate(0);
  const jumpOk = guard.validateAndUpdate(200);
  const staleRejected = !guard.canAccept(50) && !guard.validateAndUpdate(50);

  assert(
    okInit && okOod && dupRejected && zeroRejected && jumpOk && staleRejected,
    'SlidingWindowReplayGuard',
    'Allows out-of-order packets in window while blocking duplicates, seq 0, and stale packets'
  );
}

// 4. TS WebCryptoVault <-> Node OpenSSL Crypto (X25519 + HKDF-SHA256 + ChaCha20-Poly1305) & CST-PAIR-X25519-V1 Interop
{
  const psk = 'interop_test_psk_0123456789abcdef';
  const pskBuf = Buffer.from(psk, 'utf-8');
  const vault = new WebCryptoVault(psk);
  const initPayload = vault.createMutualInitPayload();

  const pairSession = createEncryptedPairInit('WebInteropHarness');
  const pin = '654321';

  // Host side simulated using Node OpenSSL native crypto
  const cliChal = Buffer.from(initPayload.subarray(18, 34));
  const hostKp = crypto.generateKeyPairSync('x25519');
  const hostPubRaw = nodeX25519RawPub(hostKp.publicKey);
  const hostN2 = crypto.randomBytes(16);
  const protocolMagic = Buffer.from('CST_ECDH_V2', 'ascii');
  const core59 = Buffer.concat([protocolMagic, Buffer.from(hostPubRaw), hostN2]);
  const chalMac = crypto
    .createHmac('sha256', pskBuf)
    .update(Buffer.concat([Buffer.from('CST_HOST_CHAL_M:', 'ascii'), cliChal, core59]))
    .digest();
  const chal91 = new Uint8Array(Buffer.concat([core59, chalMac]));

  // Downgrade guard: 59-byte unauthenticated challenge must be rejected
  const downgrade59Vault = new WebCryptoVault(psk);
  const rejected59 = downgrade59Vault.processHostChallenge(chal91.subarray(0, 59));
  downgrade59Vault.close();
  assert(
    rejected59 === null,
    'Mutual ECDH Anti-Downgrade',
    'WebCryptoVault strictly rejects 59-byte unauthenticated ECDH challenge'
  );

  const resp80 = vault.processHostChallenge(chal91);
  assert(
    resp80 !== null && resp80.length === 80,
    'TS<->OpenSSL ECDH',
    'WebCryptoVault verified 91-byte mutual MAC and produced 80-byte response'
  );

  if (resp80) {
    vault.confirmEstablished();
    const tsPacket = vault.encryptWirePacket(0x04, new TextEncoder().encode('echo hello-aead'), 1);

    // Host verifies resp80 and derives twin directional keys via Node crypto
    const cliPubRaw = resp80.subarray(0, 32);
    const cliN1 = resp80.subarray(32, 48);
    const cliMac = resp80.subarray(48, 80);
    const expectedCliMac = crypto
      .createHmac('sha256', pskBuf)
      .update(Buffer.concat([protocolMagic, Buffer.from(hostPubRaw), Buffer.from(cliPubRaw), Buffer.from(cliN1), hostN2]))
      .digest();
    const macOk = crypto.timingSafeEqual(Buffer.from(cliMac), expectedCliMac);

    const shared = nodeX25519Shared(hostKp.privateKey, cliPubRaw);
    const salt = Buffer.concat([Buffer.from(cliN1), hostN2]);
    const kClientTx = Buffer.from(crypto.hkdfSync('sha256', shared, salt, Buffer.from('cst-client-tx'), 32));
    const kHostTx = Buffer.from(crypto.hkdfSync('sha256', shared, salt, Buffer.from('cst-host-tx'), 32));

    // Decrypt TS wire packet using OpenSSL ChaCha20-Poly1305
    const hdr = Buffer.from(tsPacket.subarray(0, 12));
    const nonce = Buffer.from(tsPacket.subarray(12, 24));
    const ct = Buffer.from(tsPacket.subarray(24, tsPacket.length - 16));
    const tag = Buffer.from(tsPacket.subarray(tsPacket.length - 16));
    const decipher = crypto.createDecipheriv('chacha20-poly1305', kClientTx, nonce, { authTagLength: 16 });
    decipher.setAAD(hdr);
    decipher.setAuthTag(tag);
    const decPt = Buffer.concat([decipher.update(ct), decipher.final()]).toString('utf-8');

    // Encrypt host reply packet with OpenSSL and decrypt with WebCryptoVault
    const replyPt = Buffer.from('{"event":"EXECUTION_RESULT","output":"from-openssl"}', 'utf-8');
    const hostSeq = 1;
    const hostHdr = Buffer.alloc(12);
    hostHdr[0] = 0xc5;
    hostHdr[1] = 0x71;
    hostHdr[2] = 0x04;
    hostHdr[3] = 0x02;
    hostHdr.writeUInt32BE(hostSeq, 4);
    hostHdr.writeUInt32BE(12 + replyPt.length + 16, 8);
    const hostNonce = Buffer.alloc(12);
    hostNonce.writeBigUInt64BE(BigInt(hostSeq), 4);
    const cipher = crypto.createCipheriv('chacha20-poly1305', kHostTx, hostNonce, { authTagLength: 16 });
    cipher.setAAD(hostHdr);
    const hostCt = Buffer.concat([cipher.update(replyPt), cipher.final()]);
    const hostTag = cipher.getAuthTag();
    const hostPkt = new Uint8Array(Buffer.concat([hostHdr, hostNonce, hostCt, hostTag]));

    const decTs = vault.decryptWirePacket(hostPkt);
    const tamperPkt = hostPkt.slice();
    tamperPkt[tamperPkt.length - 1] ^= 0x80;
    const tamperRes = vault.decryptWirePacket(tamperPkt);
    const replayRes = vault.decryptWirePacket(hostPkt);

    assert(
      macOk &&
        decPt === 'echo hello-aead' &&
        decTs !== null &&
        decTs.opcode === 0x04 &&
        decTs.seq === 1 &&
        new TextDecoder().decode(decTs.plaintext).includes('from-openssl') &&
        tamperRes === null &&
        replayRes === null,
      'TS<->OpenSSL AEAD Round-Trip',
      'Mutual WebCryptoVault <-> Node OpenSSL AEAD encryption, decryption, tamper block, and anti-replay verified'
    );

    // Encrypted PIN pairing interop (CST-PAIR-X25519-V1)
    const pairHostKp = crypto.generateKeyPairSync('x25519');
    const pairHostPub = nodeX25519RawPub(pairHostKp.publicKey);
    const pairHostNonce = crypto.randomBytes(16);
    const pairFinish = createEncryptedPairFinish(
      pairSession.session,
      toBase64(pairHostPub),
      toBase64(new Uint8Array(pairHostNonce)),
      pin,
      'WebInteropHarness'
    );
    assert(pairFinish !== null, 'CST-PAIR-X25519-V1', 'Generated encrypted PAIR_FINISH payload');

    const pairCliPub = fromBase64(pairSession.message.client_pub);
    const pairCliNonce = fromBase64(pairSession.message.client_nonce);
    const pairShared = nodeX25519Shared(pairHostKp.privateKey, pairCliPub);
    const pairSalt = Buffer.concat([Buffer.from(pairCliNonce), pairHostNonce]);
    const pairKey = Buffer.from(crypto.hkdfSync('sha256', pairShared, pairSalt, Buffer.from('CST_PAIR_WRAP_V1'), 32));
    const pairAad = Buffer.concat([
      Buffer.from('CST_PAIR_V1', 'ascii'),
      Buffer.from(pairCliPub),
      Buffer.from(pairHostPub),
      Buffer.from(pairCliNonce),
      pairHostNonce,
    ]);
    const wrappedFinish = Buffer.from(fromBase64(pairFinish!.ciphertext));
    const finDec = crypto.createDecipheriv('chacha20-poly1305', pairKey, wrappedFinish.subarray(0, 12), {
      authTagLength: 16,
    });
    finDec.setAAD(pairAad);
    finDec.setAuthTag(wrappedFinish.subarray(wrappedFinish.length - 16));
    const finPlain = JSON.parse(
      Buffer.concat([finDec.update(wrappedFinish.subarray(12, wrappedFinish.length - 16)), finDec.final()]).toString('utf-8')
    );

    const resNonce = Buffer.alloc(12);
    resNonce.writeBigUInt64BE(1n, 4);
    const resPlain = Buffer.from(JSON.stringify({ event: 'AUTHENTICATED', pairingToken: 'ainet_interop_token_xyz' }), 'utf-8');
    const resEnc = crypto.createCipheriv('chacha20-poly1305', pairKey, resNonce, { authTagLength: 16 });
    resEnc.setAAD(pairAad);
    const resCt = Buffer.concat([resEnc.update(resPlain), resEnc.final()]);
    const resWrapped = Buffer.concat([resNonce, resCt, resEnc.getAuthTag()]);
    const pairResult = decryptEncryptedPairResult(pairSession.session, toBase64(new Uint8Array(resWrapped)));

    assert(
      finPlain.pin === pin && pairResult !== null && pairResult.pairingToken === 'ainet_interop_token_xyz',
      'CST-PAIR-X25519-V1 Interop',
      'End-to-end encrypted PIN pairing round-trip verified against OpenSSL X25519+AEAD'
    );
  }

  vault.close();
  destroyEncryptedPairSession(pairSession.session);
}

// 5. SSRF Guard Tests (validateLanAgentHost)
{
  const validHosts = [
    '127.0.0.1',
    'localhost',
    '192.168.1.50',
    '10.0.0.5',
    '172.16.0.1',
    '172.31.255.254',
    '::1',
    '[::1]',
    'fd12:3456:789a::1',
    '::ffff:192.168.1.10',
  ];
  const invalidHosts = [
    '169.254.169.254',
    '0.0.0.0',
    '8.8.8.8',
    '172.15.0.1',
    '172.32.0.1',
    '100.64.0.1',
    '224.0.0.1',
    'evil.com',
    '127.0.0.1@evil.com',
    '127.0.0.1/path',
    '0177.0.0.1',
    'fe80::1',
  ];

  const badValid = validHosts.filter((h) => !validateLanAgentHost(h).ok);
  const badInvalid = invalidHosts.filter((h) => validateLanAgentHost(h).ok);

  assert(
    badValid.length === 0 && badInvalid.length === 0,
    'SSRF Guard (validateLanAgentHost)',
    `Accepted all ${validHosts.length} LAN/loopback hosts and rejected all ${invalidHosts.length} non-LAN/injected targets`
  );
}

// 6. Wire Frame Size Bounds & Command Firewall Evasion Regression Tests
{
  let oversizedBlocked = false;
  try {
    packFrame(Opcode.OP_AI_CONTROL, 1, new Uint8Array(MAX_WIRE_PAYLOAD_SIZE + 1));
  } catch (err) {
    oversizedBlocked = err instanceof RangeError;
  }
  assert(
    oversizedBlocked && Opcode.OP_FRAME_ACK === 0x0e && Opcode.OP_AI_CONTROL === 0x0f,
    'BinaryFramer Bounds',
    'packFrame enforces 10 MiB payload cap and exposes canonical OP_FRAME_ACK (0x0E) & OP_AI_CONTROL (0x0F)'
  );

  const dangerousVariants = [
    'rm -rf /',
    'rm -r -f /',
    'rm --recursive --force /',
    'rm -rf ~',
    'rm -rf $HOME',
    '\\r\\m -rf /',
    'r\\m -r -f /',
  ];
  const unblocked = dangerousVariants.filter((cmd) => {
    const r = inspectCommandSecurity(cmd);
    return r.isAllowed || r.category !== 'BLOCKED_MALICIOUS';
  });
  const winPathPreserved = deobfuscateShellCommand('dir C:\\Windows\\System32') === 'dir C:\\Windows\\System32';
  assert(
    unblocked.length === 0 && winPathPreserved,
    'Command Firewall Evasion',
    `Blocked all ${dangerousVariants.length} destructive rm/POSIX-escape variants while preserving Windows drive paths`
  );
}

// 7. PSK Host Isolation, IPv6 URI, Semver Prerelease & Honest Update State Machine
{
  // Per-host PSK isolation (never falls back to Host A token for Host B)
  saveAuthToken('secret-host-a-token', 'ws://192.168.1.10:8765');
  const tokA = getStoredAuthToken('ws://192.168.1.10:8765');
  const tokB = getStoredAuthToken('ws://192.168.1.20:8765');
  const tokGlobal = getStoredAuthToken();
  const ipv6Uri = buildHostWsUri('::1', 8765);
  assert(
    tokA === 'secret-host-a-token' && tokB === '' && tokGlobal === '' && ipv6Uri === 'ws://[::1]:8765',
    'PSK Host Isolation & IPv6 URI',
    'Host A PSK never leaks to Host B or global scope; IPv6 brackets formatted cleanly'
  );

  // Semver prerelease ordering
  const semverOk =
    compareSemver('0.130.0', '0.130.0-beta.1') > 0 &&
    compareSemver('0.130.0-beta.10', '0.130.0-beta.2') > 0 &&
    compareSemver('0.130.0-beta.1', '0.130.0-alpha.9') > 0 &&
    compareSemver('v0.130.0', '0.130.0') === 0;
  assert(
    semverOk,
    'Semver Prerelease Precedence',
    'Enforces SemVer 2.0.0 prerelease precedence across stable and beta tags'
  );

  // Honest SystemUpdateModal state transitions (never fake completed version)
  const reconciled = reconcileUpdateComponentsFromServer([], [
    {
      id: 'cst-host-agent',
      name: 'Windows Host Agent',
      category: 'core_system',
      currentVersion: 'v0.120.0',
      latestVersion: 'v0.130.0',
      status: 'available',
      agentReachable: true,
    },
  ]);
  const afterApply = applyUpdateExecutionOutcome(reconciled, 'cst-host-agent', {
    ok: true,
    updateStatus: 'applying',
  });
  const afterFail = applyUpdateExecutionOutcome(reconciled, 'cst-host-agent', {
    ok: false,
    updateStatus: 'error',
    error: 'Host offline',
  });
  assert(
    afterApply[0].status === 'applying' &&
      afterApply[0].currentVersion === 'v0.120.0' &&
      afterFail[0].status === 'error' &&
      afterFail[0].currentVersion === 'v0.120.0',
    'Honest Update State Machine',
    'Never mutates currentVersion to latestVersion or fakes completed on applying/error outcomes'
  );
}

console.log('\n================================================================');
console.log(`  RESULT: ${passedTests}/${totalTests} checks passed`);
console.log('================================================================');
if (failedTests > 0) {
  process.exit(1);
}
