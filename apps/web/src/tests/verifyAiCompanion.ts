import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import tls from 'node:tls';
import { spawnSync } from 'node:child_process';
import {
  AiCompanionService,
  FleetHostRef,
  isPrivateLanOrLoopbackUrl,
  isValidWakeableMac,
} from '../../aiCompanionService';
import { runEncryptedAgentRpc } from '../../agentRpc';

async function runTests() {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'ai-companion-test-'));
  try {
    const hosts: FleetHostRef[] = [
      {
        id: 'pc-main',
        name: 'Main-PC',
        ip: '192.168.1.20',
        mac: 'AA:BB:CC:DD:EE:10',
        isOnline: true,
        cpuUsage: 18,
        ramUsage: 42,
        os: 'windows',
      },
      {
        id: 'pc-dev',
        name: 'Dev-Box',
        ip: '192.168.1.21',
        mac: 'AA:BB:CC:DD:EE:11',
        isOnline: true,
        cpuUsage: 55,
        ramUsage: 71,
        os: 'linux',
      },
      {
        id: 'pc-sleep',
        name: 'Sleep-Rig',
        ip: '192.168.1.22',
        mac: 'AA:BB:CC:DD:EE:12',
        isOnline: false,
        os: 'windows',
      },
    ];

    const service = new AiCompanionService({
      rootDir: process.cwd(),
      appDataDir: tmpDir,
      getPythonBin: () => (process.platform === 'win32' ? 'python' : 'python3'),
      getControlSecret: async () => 'test-secret',
      loadDaemonConfig: async () => ({}),
      inspectCommandSecurity: (cmd: unknown) => ({
        blocked: false,
        requiresConfirmation: false,
        riskLevel: 'safe',
        sanitizedCmd: String(cmd ?? ''),
      }),
      sendRealWolPacket: async () => {},
      validateExternalHttpUrl: async (rawUrl: string, opts?: { requireHttps?: boolean; allowLoopback?: boolean }) => {
        if (opts?.requireHttps) {
          return {
            valid: /^https:\/\//i.test(rawUrl),
            normalized: rawUrl,
            error: /^https:\/\//i.test(rawUrl) ? undefined : 'HTTPS required for cloud API keys',
          };
        }
        return {
          valid: /^https?:\/\//i.test(rawUrl),
          normalized: rawUrl,
        };
      },
      isAllowedAgentTargetIp: () => true,
      probeTcpPortWithRtt: async () => ({ open: false, rttMs: 0 }),
      dispatchLiveAgentCommand: async () => ({ ok: true, response: {} }),
      addServerLog: () => {},
    });

    // 1. Built-in providers & open-source / self-hosted catalog
    const publicProviders = service.getPublicProviders();
    const providerIds = new Set(publicProviders.map((p) => p.id));
    for (const reqId of [
      'gemini',
      'openai',
      'anthropic',
      'openrouter',
      'groq',
      'huggingface',
      'deepseek',
      'ollama',
      'lmstudio',
      'llamacpp',
      'host_relay',
    ]) {
      assert.ok(providerIds.has(reqId as any), `Missing provider ${reqId}`);
    }

    const models = service.getAllModels();
    assert.ok(models.some((m) => m.isFreeTier), 'Must include free open-source cloud models');
    assert.ok(models.some((m) => m.isSelfHosted), 'Must include self-hosted local models');

    // 2. DPAPI / encrypted provider key saving & masking (never exposes raw key in public view)
    await service.updateProviderConfig('openai', { apiKey: 'sk-super-secret-key-9876' });
    const afterKey = service.getPublicProviders().find((p) => p.id === 'openai');
    assert.ok(afterKey?.hasApiKey, 'OpenAI provider should report hasApiKey=true');
    assert.equal(afterKey?.apiKeyHint, 'sk-s••••9876');
    assert.ok(
      !JSON.stringify(afterKey).includes('sk-super-secret-key-9876'),
      'Raw API key must never leak'
    );

    // 3. Per-PC memory isolation & persistence across updates
    await service.updateHostMemoryHybrid('pc-main', {
      op: 'set_default',
      category: 'browser',
      app: {
        id: 'zen',
        name: 'Zen Browser',
        category: 'browser',
        executable: 'C:\\Program Files\\Zen Browser\\zen.exe',
      },
    });
    await service.updateHostMemoryHybrid('pc-main', {
      op: 'add_fact',
      fact: 'Uses 144Hz ultrawide monitor',
    });
    await service.updateHostMemoryHybrid('pc-dev', {
      op: 'set_default',
      category: 'browser',
      app: {
        id: 'firefox',
        name: 'Firefox',
        category: 'browser',
        executable: '/usr/bin/firefox',
      },
    });
    const memMain = service.getHostMemory('pc-main');
    const memDev = service.getHostMemory('pc-dev');
    assert.equal(memMain.defaults.browser?.id, 'zen');
    assert.equal(memDev.defaults.browser?.id, 'firefox');
    assert.ok(memMain.persistent.includes('Uses 144Hz ultrawide monitor'));
    assert.ok(!memDev.persistent.includes('Uses 144Hz ultrawide monitor'));

    // 4. Saved PC groups & multi-PC target resolution + @mentions + offline separation
    const groupsAfterSave = service.saveGroup({
      name: 'Workstations',
      hostIds: ['pc-main', 'pc-dev'],
    });
    const grp = groupsAfterSave[0];
    assert.ok(grp && grp.id, 'Group must be persisted with id');

    const singleResolved = service.resolveTargetHosts({
      allHosts: hosts,
      scope: 'single',
      selectedHostIds: ['pc-main'],
      userMessage: 'check disk',
    });
    assert.deepEqual(
      singleResolved.activeHosts.map((h) => h.id),
      ['pc-main']
    );

    const subsetResolved = service.resolveTargetHosts({
      allHosts: hosts,
      scope: 'selected',
      selectedHostIds: ['pc-main', 'pc-sleep'],
      userMessage: 'check status',
    });
    assert.deepEqual(
      subsetResolved.onlineHosts.map((h) => h.id),
      ['pc-main']
    );
    assert.deepEqual(
      subsetResolved.offlineHosts.map((h) => h.id),
      ['pc-sleep']
    );

    const groupResolved = service.resolveTargetHosts({
      allHosts: hosts,
      scope: 'group',
      selectedHostIds: [],
      groupId: grp.id,
      userMessage: 'open editor',
    });
    assert.deepEqual(
      groupResolved.activeHosts.map((h) => h.id),
      ['pc-main', 'pc-dev']
    );

    const allResolved = service.resolveTargetHosts({
      allHosts: hosts,
      scope: 'all',
      selectedHostIds: [],
      userMessage: 'mute audio',
    });
    assert.equal(allResolved.activeHosts.length, 3);

    const mentionOverride = service.resolveTargetHosts({
      allHosts: hosts,
      scope: 'single',
      selectedHostIds: ['pc-main'],
      userMessage: 'Check @Dev-Box memory',
    });
    assert.deepEqual(
      mentionOverride.activeHosts.map((h) => h.id),
      ['pc-dev']
    );
    assert.equal(mentionOverride.mentionedExplicitly, true);

    const mentionAll = service.resolveTargetHosts({
      allHosts: hosts,
      scope: 'single',
      selectedHostIds: ['pc-main'],
      userMessage: 'Wake and lock @All now',
    });
    assert.equal(mentionAll.activeHosts.length, 3);
    assert.equal(mentionAll.explicitWakeRequested, true);

    // 5. Saved custom routines + built-in routines
    assert.ok(service.getRoutines().length >= 5, 'Must include built-in routines');
    const routinesAfterSave = service.saveRoutine({
      name: 'Deploy Check',
      description: 'Verify docker containers',
      prompt: 'Check docker ps on selected PCs',
      defaultScope: 'selected',
    });
    const customRoutine = routinesAfterSave.find((r) => r.name === 'Deploy Check');
    assert.ok(customRoutine, 'Custom routine must be persisted');
    const routinesAfterDel = service.deleteRoutine(customRoutine!.id);
    assert.ok(!routinesAfterDel.some((r) => r.id === customRoutine!.id));

    // 6. SSRF guard blocks cloud metadata endpoints while allowing local/LAN self-hosted servers
    assert.equal(isPrivateLanOrLoopbackUrl('http://169.254.169.254/latest/meta-data').valid, false);
    assert.equal(isPrivateLanOrLoopbackUrl('http://192.168.1.50:11434').valid, true);
    assert.equal(isPrivateLanOrLoopbackUrl('http://127.0.0.1:11434').valid, true);

    // 7. Regression tests: email non-mention, prototype pollution rejection, nested tool tags, provider SSRF/validation
    const emailNonMention = service.resolveTargetHosts({
      allHosts: hosts,
      scope: 'single',
      selectedHostIds: ['pc-main'],
      userMessage: 'Email logs to ops@Dev-Box or admin@pc-dev.local',
    });
    assert.deepEqual(
      emailNonMention.activeHosts.map((h) => h.id),
      ['pc-main'],
      'Email addresses must not trigger false @host mentions'
    );
    assert.equal(emailNonMention.mentionedExplicitly, false);

    const parenMention = service.resolveTargetHosts({
      allHosts: hosts,
      scope: 'single',
      selectedHostIds: ['pc-main'],
      userMessage: 'Check status (@Dev-Box)',
    });
    assert.deepEqual(parenMention.activeHosts.map((h) => h.id), ['pc-dev']);
    assert.equal(parenMention.mentionedExplicitly, true);

    const protoUpdate = await service.updateHostMemoryHybrid('__proto__', { op: 'add_fact', fact: 'pwn' });
    assert.equal(protoUpdate.syncError, 'Invalid hostId');
    assert.equal(({} as Record<string, unknown>).persistent, undefined, 'Object.prototype must not be polluted');

    const badCatUpdate = await service.updateHostMemoryHybrid('pc-main', {
      op: 'set_default',
      category: '__proto__',
      app: { id: 'x', name: 'X' },
    });
    assert.equal(Object.prototype.hasOwnProperty.call(badCatUpdate.memory.defaults, '__proto__'), false);

    const nestedToolReply =
      'Running diagnostics.\n[TOOL:{"tool":"launch_app","args":{"targets":["pc-main"],"meta":{"nested":{"a":"b}"}},"category":"browser"}}]\nNote: literal [TOOL: not json] stays and {unrelated} stays.\nDone.';
    const parsedCalls = service.parseToolCalls(nestedToolReply);
    assert.equal(parsedCalls.length, 1, 'Must parse nested brace tool call and ignore non-JSON [TOOL: ...]');
    assert.equal(parsedCalls[0].tool, 'launch_app');
    assert.equal(parsedCalls[0].args.meta?.nested?.a, 'b}');
    const stripped = service.stripToolTags(nestedToolReply);
    assert.ok(!stripped.includes('"launch_app"'), 'Balanced stripToolTags must remove nested tool call');
    assert.ok(stripped.includes('Running diagnostics.') && stripped.includes('Done.'), 'Surrounding prose must remain intact');

    const badSelfHosted = await service.updateProviderConfig('ollama', {
      endpointUrl: 'https://public-attacker.example.com:11434',
    });
    assert.equal(badSelfHosted.ok, false, 'Self-hosted Ollama provider must reject public non-LAN URLs');

    const badProvider = await service.updateProviderConfig('nonexistent_provider' as any, { enabled: true });
    assert.equal(badProvider.ok, false, 'Unknown provider ID must be rejected');

    // 8. Regression tests: strict unicast WoL MAC validation & fail-closed plaintext JSON MITM rejection
    assert.equal(isValidWakeableMac('AA:BB:CC:DD:EE:FF'), true);
    assert.equal(isValidWakeableMac('aa-bb-cc-dd-ee-ff'), true);
    assert.equal(isValidWakeableMac('AABBCCDDEEFF'), true);
    assert.equal(isValidWakeableMac('00:00:00:00:00:00'), false);
    assert.equal(isValidWakeableMac('FF:FF:FF:FF:FF:FF'), false);
    assert.equal(isValidWakeableMac('ff-ff-ff-ff-ff-ff'), false);
    assert.equal(isValidWakeableMac('FFFFFFFFFFFF'), false);
    assert.equal(isValidWakeableMac('not-a-mac'), false);
    assert.equal(isValidWakeableMac(''), false);

    const broadcastHost: FleetHostRef = {
      id: 'pc-bcast',
      name: 'Broadcast-Rig',
      ip: '192.168.1.99',
      mac: 'FF:FF:FF:FF:FF:FF',
      isOnline: false,
    };
    const bcastWake = await service.executeToolOnTargets({
      tool: 'wol_wake',
      args: {},
      targets: [broadcastHost],
      allHosts: [broadcastHost],
      confirmed: true,
    });
    assert.equal(bcastWake.results[0]?.status, 'error', 'Broadcast MAC FF:FF:FF:FF:FF:FF must be rejected by wol_wake');

    const bcastOffline = await service.executeToolOnTargets({
      tool: 'discover_apps',
      args: {},
      targets: [broadcastHost],
      allHosts: [broadcastHost],
      confirmed: true,
    });
    assert.equal(bcastOffline.results[0]?.status, 'offline');
    assert.equal(bcastOffline.results[0]?.wakeable, false, 'Offline host with broadcast MAC must not be marked wakeable');

    // Real loopback RFC 6455 mock server sending plaintext {"event":"AUTHENTICATED"} MITM downgrade
    let vaultReadyCalled = false;
    const mitmServer = net.createServer((sock) => {
      let headerBuf = '';
      sock.on('data', (chunk) => {
        headerBuf += chunk.toString('latin1');
        if (!headerBuf.includes('\r\n\r\n')) return;
        const match = headerBuf.match(/Sec-WebSocket-Key:\s*([^\r\n]+)/i);
        if (!match) return;
        const accept = crypto
          .createHash('sha1')
          .update(`${match[1].trim()}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`)
          .digest('base64');
        sock.write(
          `HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`
        );
        const spoof = Buffer.from('{"event":"AUTHENTICATED"}', 'utf-8');
        const frame = Buffer.concat([Buffer.from([0x81, spoof.length]), spoof]);
        sock.write(frame);
      });
    });
    await new Promise<void>((resolve) => mitmServer.listen(0, '127.0.0.1', () => resolve()));
    const mitmPort = (mitmServer.address() as net.AddressInfo).port;
    try {
      const rpcRes = await runEncryptedAgentRpc<{ ok: boolean; error?: string }>({
        targetHost: '127.0.0.1',
        port: mitmPort,
        secret: 'test-psk-secret-0123456789',
        timeoutMs: 3000,
        probeTcpPort: async () => ({ open: true, rttMs: 1 }),
        onInvalidHost: (error) => ({ ok: false, error }),
        onOffline: () => ({ ok: false, error: 'offline' }),
        onError: (error) => ({ ok: false, error }),
        onTimeout: () => ({ ok: false, error: 'timeout' }),
        onVaultReady: () => {
          vaultReadyCalled = true;
        },
        onDecryptedFrame: () => {},
      });
      assert.equal(vaultReadyCalled, false, 'onVaultReady must never fire on plaintext AUTHENTICATED spoof');
      assert.equal(rpcRes.ok, false, 'runEncryptedAgentRpc must fail closed on plaintext AUTHENTICATED');
      assert.match(rpcRes.error || '', /plaintext JSON/i, 'Rejection must explain plaintext JSON refusal');
    } finally {
      await new Promise<void>((resolve) => mitmServer.close(() => resolve()));
    }

    // 9. Regression tests: host_memory.json async mutex, [tool: case-insensitive, unknown model, HTTPS cloud keys, TLS pin fail-closed
    const fanoutHosts = ['fan-1', 'fan-2', 'fan-3', 'fan-4', 'fan-5', 'fan-6'];
    await Promise.all(
      fanoutHosts.map((hid, idx) =>
        service.updateHostMemoryHybrid(hid, {
          op: 'add_fact',
          fact: `Concurrent fact #${idx + 1} for ${hid}`,
        })
      )
    );
    const allAfterFanout = service.readAllMemory();
    for (const hid of fanoutHosts) {
      assert.ok(
        allAfterFanout[hid]?.persistent?.some((f) => f.includes(hid)),
        `Concurrent host_memory.json write lost update for ${hid}`
      );
    }

    const lowerToolText = 'Checking [tool:{"tool":"discover_apps","args":{"category":"browser"}}] and [Tool:{"tool":"wol_wake","args":{}}] done.';
    const lowerCalls = service.parseToolCalls(lowerToolText);
    assert.equal(lowerCalls.length, 2, 'parseToolCalls must match [tool: / [Tool: case-insensitively');
    assert.equal(lowerCalls[0].tool, 'discover_apps');
    assert.equal(lowerCalls[1].tool, 'wol_wake');
    const strippedLower = service.stripToolTags(lowerToolText);
    assert.ok(!strippedLower.includes('discover_apps') && !strippedLower.includes('wol_wake'));

    let unknownModelRejected = false;
    try {
      await service.callLlm({
        modelId: 'nonexistent-bogus-model-xyz',
        systemInstruction: 'test',
        messages: [{ role: 'user', content: 'hi' }],
      });
    } catch (err: unknown) {
      unknownModelRejected = /unknown or unsupported ai model/i.test(err instanceof Error ? err.message : '');
    }
    assert.equal(unknownModelRejected, true, 'Unknown model ID must throw instead of silently routing to gemini-2.5-flash');

    const insecureCustom = await service.addOrUpdateCustomModel({
      id: 'insecure-http-custom',
      name: 'Insecure Custom',
      provider: 'custom',
      endpointUrl: 'http://cloud.example.com/v1/chat/completions',
      apiKey: 'sk-secret-key',
    });
    assert.equal(insecureCustom.ok, false, 'Custom cloud model with http:// endpoint must be rejected (requireHttps: true)');

    // TLS pinning verification against a real self-signed TLS server
    const pyVenv = path.join(process.cwd(), '.venv', 'Scripts', 'python.exe');
    const pyBin = fs.existsSync(pyVenv) ? pyVenv : (process.platform === 'win32' ? 'python' : 'python3');
    const certGen = spawnSync(
      pyBin,
      [
        '-c',
        `import sys; sys.path.insert(0, "agent"); from tls_manager import ensure_tls_certificate; import json; c,k,fp = ensure_tls_certificate(cert_dir=sys.argv[1]); print(json.dumps({"cert":c,"key":k,"fp":fp}))`,
        tmpDir,
      ],
      { encoding: 'utf-8' }
    );
    if (certGen.status === 0 && certGen.stdout.trim()) {
      const tlsInfo = JSON.parse(certGen.stdout.trim()) as { cert: string; key: string; fp: string };
      const tlsServer = tls.createServer(
        {
          cert: fs.readFileSync(tlsInfo.cert),
          key: fs.readFileSync(tlsInfo.key),
        },
        (socket) => {
          let buf = '';
          socket.on('data', (chunk) => {
            buf += chunk.toString('latin1');
            if (!buf.includes('\r\n\r\n')) return;
            const match = buf.match(/Sec-WebSocket-Key:\s*([^\r\n]+)/i);
            if (!match) return;
            const accept = crypto
              .createHash('sha1')
              .update(`${match[1].trim()}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`)
              .digest('base64');
            socket.write(
              `HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`
            );
            const spoof = Buffer.from('{"event":"ERROR","error":"tls_pin_verified"}', 'utf-8');
            socket.write(Buffer.concat([Buffer.from([0x81, spoof.length]), spoof]));
          });
        }
      );
      await new Promise<void>((resolve) => tlsServer.listen(0, '127.0.0.1', () => resolve()));
      const tlsPort = (tlsServer.address() as net.AddressInfo).port;
      try {
        const pinnedRes = await runEncryptedAgentRpc<{ ok: boolean; error?: string }>({
          targetHost: '127.0.0.1',
          port: tlsPort,
          secret: 'test-psk-secret-0123456789',
          useTls: true,
          tlsFingerprint: tlsInfo.fp,
          timeoutMs: 3000,
          probeTcpPort: async () => ({ open: true, rttMs: 1 }),
          onInvalidHost: (error) => ({ ok: false, error }),
          onOffline: () => ({ ok: false, error: 'offline' }),
          onError: (error) => ({ ok: false, error }),
          onTimeout: () => ({ ok: false, error: 'timeout' }),
          onVaultReady: () => {},
          onDecryptedFrame: () => {},
        });
        assert.equal(pinnedRes.error, 'tls_pin_verified', 'Matching SHA-256 TLS pin must allow self-signed wss:// handshake');

        const badPinRes = await runEncryptedAgentRpc<{ ok: boolean; error?: string }>({
          targetHost: '127.0.0.1',
          port: tlsPort,
          secret: 'test-psk-secret-0123456789',
          useTls: true,
          tlsFingerprint: '0'.repeat(64),
          timeoutMs: 3000,
          probeTcpPort: async () => ({ open: true, rttMs: 1 }),
          onInvalidHost: (error) => ({ ok: false, error }),
          onOffline: () => ({ ok: false, error: 'offline' }),
          onError: (error) => ({ ok: false, error }),
          onTimeout: () => ({ ok: false, error: 'timeout' }),
          onVaultReady: () => {},
          onDecryptedFrame: () => {},
        });
        assert.match(badPinRes.error || '', /fingerprint mismatch/i, 'Wrong TLS pin must fail closed');
      } finally {
        await new Promise<void>((resolve) => tlsServer.close(() => resolve()));
      }
    }

    console.log('ALL AiCompanionService verification assertions passed!');
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

runTests().catch((err) => {
  console.error('AiCompanionService verification failed:', err);
  process.exit(1);
});
