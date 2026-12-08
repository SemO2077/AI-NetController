/// Maps wire key names and media commands to Win32 Virtual-Key (VK_*) codes.
library;

const Map<String, ({int vk, bool extended})> kWinVkMap =
    <String, ({int vk, bool extended})>{
  'backspace': (vk: 0x08, extended: false),
  'tab': (vk: 0x09, extended: false),
  'enter': (vk: 0x0D, extended: false),
  'return': (vk: 0x0D, extended: false),
  'shift': (vk: 0x10, extended: false),
  'shiftleft': (vk: 0xA0, extended: false),
  'shiftright': (vk: 0xA1, extended: false),
  'ctrl': (vk: 0x11, extended: false),
  'control': (vk: 0x11, extended: false),
  'ctrlleft': (vk: 0xA2, extended: false),
  'ctrlright': (vk: 0xA3, extended: true),
  'alt': (vk: 0x12, extended: false),
  'altleft': (vk: 0xA4, extended: false),
  'altright': (vk: 0xA5, extended: true),
  'pause': (vk: 0x13, extended: false),
  'capslock': (vk: 0x14, extended: false),
  'esc': (vk: 0x1B, extended: false),
  'escape': (vk: 0x1B, extended: false),
  'space': (vk: 0x20, extended: false),
  ' ': (vk: 0x20, extended: false),
  'pageup': (vk: 0x21, extended: true),
  'pgup': (vk: 0x21, extended: true),
  'pagedown': (vk: 0x22, extended: true),
  'pgdn': (vk: 0x22, extended: true),
  'end': (vk: 0x23, extended: true),
  'home': (vk: 0x24, extended: true),
  'left': (vk: 0x25, extended: true),
  'arrowleft': (vk: 0x25, extended: true),
  'up': (vk: 0x26, extended: true),
  'arrowup': (vk: 0x26, extended: true),
  'right': (vk: 0x27, extended: true),
  'arrowright': (vk: 0x27, extended: true),
  'down': (vk: 0x28, extended: true),
  'arrowdown': (vk: 0x28, extended: true),
  'printscreen': (vk: 0x2C, extended: true),
  'insert': (vk: 0x2D, extended: true),
  'del': (vk: 0x2E, extended: true),
  'delete': (vk: 0x2E, extended: true),
  'win': (vk: 0x5B, extended: true),
  'winleft': (vk: 0x5B, extended: true),
  'winright': (vk: 0x5C, extended: true),
  'meta': (vk: 0x5B, extended: true),
  'super': (vk: 0x5B, extended: true),
  'cmd': (vk: 0x5B, extended: true),
  'command': (vk: 0x5B, extended: true),
  'f1': (vk: 0x70, extended: false),
  'f2': (vk: 0x71, extended: false),
  'f3': (vk: 0x72, extended: false),
  'f4': (vk: 0x73, extended: false),
  'f5': (vk: 0x74, extended: false),
  'f6': (vk: 0x75, extended: false),
  'f7': (vk: 0x76, extended: false),
  'f8': (vk: 0x77, extended: false),
  'f9': (vk: 0x78, extended: false),
  'f10': (vk: 0x79, extended: false),
  'f11': (vk: 0x7A, extended: false),
  'f12': (vk: 0x7B, extended: false),
  'volume_mute': (vk: 0xAD, extended: true),
  'mute': (vk: 0xAD, extended: true),
  'volume_down': (vk: 0xAE, extended: true),
  'vol_down': (vk: 0xAE, extended: true),
  'volume_up': (vk: 0xAF, extended: true),
  'vol_up': (vk: 0xAF, extended: true),
  'next': (vk: 0xB0, extended: true),
  'next_track': (vk: 0xB0, extended: true),
  'prev': (vk: 0xB1, extended: true),
  'previous': (vk: 0xB1, extended: true),
  'prev_track': (vk: 0xB1, extended: true),
  'previous_track': (vk: 0xB1, extended: true),
  'play_pause': (vk: 0xB3, extended: true),
};

({int vk, bool extended})? lookupVirtualKey(String rawKey) {
  final String k = rawKey == ' ' ? 'space' : rawKey.trim().toLowerCase();
  if (k.isEmpty) return null;
  final ({int vk, bool extended})? mapped = kWinVkMap[k];
  if (mapped != null) return mapped;
  if (k.length == 1) {
    final int code = k.codeUnitAt(0);
    if (code >= 0x61 && code <= 0x7A) {
      // 'a'..'z' -> 'A'..'Z'
      return (vk: code - 32, extended: false);
    }
    if (code >= 0x30 && code <= 0x39) {
      return (vk: code, extended: false);
    }
  }
  return null;
}

String normalizeComboAlias(String key) {
  switch (key.trim().toLowerCase()) {
    case 'ctrlleft':
    case 'ctrlright':
    case 'control':
      return 'ctrl';
    case 'altleft':
    case 'altright':
      return 'alt';
    case 'shiftleft':
    case 'shiftright':
      return 'shift';
    case 'escape':
      return 'esc';
    case 'delete':
      return 'del';
    default:
      return key.trim().toLowerCase();
  }
}

bool isBlockedHotkeyCombo(List<String> keys) {
  final Set<String> normalized = keys.map(normalizeComboAlias).toSet();
  if (normalized.length == 3 &&
      normalized.containsAll(const <String>['ctrl', 'alt', 'del'])) {
    return true;
  }
  if (normalized.length == 3 &&
      normalized.containsAll(const <String>['ctrl', 'shift', 'esc'])) {
    return true;
  }
  return false;
}
