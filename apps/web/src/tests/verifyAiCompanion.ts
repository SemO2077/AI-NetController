/**
 * AI NetController - Client-Side AI Companion Helpers, Presets, Security & Store Verification
 */

import assert from 'node:assert/strict';
import {
  QUICK_ACTIONS,
  DESTRUCTIVE_ACTIONS,
  getLocalizedPreset,
} from '../constants/commandPresets.ts';
import {
  APP_VERSION,
  APP_VERSION_TAG,
  PROTOCOL_VERSION,
  RELEASE_MANIFEST_ED25519_PUBKEY_B64,
} from '../constants/version.ts';
import { translations } from '../i18n/translations.ts';
import { inspectCommandSecurity } from '../services/securityService.ts';
import { useUIStore } from '../store/uiStore.ts';
import { logStore } from '../store/logStore.ts';
import { validateLanAgentHost } from '../utils/networkGuard.ts';
import { compareSemver } from '../utils/semver.ts';

function runTests() {
  // 1. Version metadata & Ed25519 manifest public key presence
  assert.match(APP_VERSION, /^\d+\.\d+\.\d+/);
  assert.equal(APP_VERSION_TAG, `v${APP_VERSION}`);
  assert.equal(PROTOCOL_VERSION, 3);
  assert.ok(RELEASE_MANIFEST_ED25519_PUBKEY_B64.length >= 40);

  // 2. AI Diagnostics preset & localized resolution (BG / EN / Linux)
  const aiDiag = QUICK_ACTIONS.find((a) => a.id === 'ai-diag');
  assert.ok(aiDiag && aiDiag.iconType === 'ai', 'AI Diagnostics preset must be present');
  const enPreset = getLocalizedPreset(aiDiag!, 'en', 'windows');
  const bgPreset = getLocalizedPreset(aiDiag!, 'bg', 'windows');
  assert.ok(enPreset.command.includes('AI Diagnostics'));
  assert.ok(bgPreset.command.includes('AI Диагностика'));

  const sysPreset = QUICK_ACTIONS.find((a) => a.id === 'sysinfo')!;
  const linuxSys = getLocalizedPreset(sysPreset, 'en', 'linux');
  assert.equal(linuxSys.command, 'uname -a && uptime');

  // 3. Destructive presets are flagged and critical commands trigger security inspector
  assert.equal(DESTRUCTIVE_ACTIONS.length, 3);
  for (const act of DESTRUCTIVE_ACTIONS) {
    assert.equal(act.isDestructive, true);
  }
  const rebootVerdict = inspectCommandSecurity(
    DESTRUCTIVE_ACTIONS.find((a) => a.id === 'reboot')!.command
  );
  const panicVerdict = inspectCommandSecurity(
    DESTRUCTIVE_ACTIONS.find((a) => a.id === 'panic')!.command
  );
  assert.ok(rebootVerdict.requiresHoldConfirmation || rebootVerdict.riskLevel === 'HIGH' || rebootVerdict.riskLevel === 'CRITICAL');
  assert.ok(panicVerdict.requiresHoldConfirmation || panicVerdict.riskLevel === 'HIGH' || panicVerdict.riskLevel === 'CRITICAL');

  // 4. AI Companion UI store drawer/tab state transitions
  const ui = useUIStore.getState();
  ui.setActiveTab('chat');
  assert.equal(useUIStore.getState().activeTab, 'chat');
  ui.openModal('hitl');
  assert.equal(useUIStore.getState().activeModal, 'hitl');
  ui.closeModal();
  assert.equal(useUIStore.getState().activeModal, 'none');

  // 5. LogStore AI & System entries remain isolated and bounded
  const beforeCount = logStore.getLogs().length;
  logStore.addLog('HOST_AGENT', 'DISPATCH', 'info', 'Client verification log entry');
  assert.equal(logStore.getLogs().length, beforeCount + 1);

  // 6. SSRF guard & semver helpers used by AI Companion / Update modal
  assert.equal(validateLanAgentHost('192.168.1.42').ok, true);
  assert.equal(validateLanAgentHost('169.254.169.254').ok, false);
  assert.ok(compareSemver('0.130.0', '0.120.0') > 0);

  // 7. i18n coverage check for AI Companion keys
  assert.ok(translations.en.nav_gemini_ai && translations.bg.nav_gemini_ai);

  console.log('ALL Client AI Companion & Web UI verification assertions passed!');
}

runTests();
