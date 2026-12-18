/// Typed `dart:ffi` bindings for every export in `native/win/ainet_native/include/ainet_native.h` (ABI v1).
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

const int kAinetAbiVersion = 1;

// Opaque native handles
final class AinetCaptureSession extends Opaque {}

final class AinetJobObject extends Opaque {}

// Structs matching C ABI in ainet_native.h
final class AinetMonitorInfo extends Struct {
  @Int32()
  external int index;
  @Int32()
  external int adapterIndex;
  @Int32()
  external int outputIndex;
  @Int32()
  external int left;
  @Int32()
  external int top;
  @Int32()
  external int right;
  @Int32()
  external int bottom;
  @Int32()
  external int width;
  @Int32()
  external int height;
  @Int32()
  external int rotationDeg;
  @Int32()
  external int isPrimary;
  @Int32()
  external int isAttached;

  @Array(128)
  external Array<Uint8> adapterName;

  @Array(64)
  external Array<Uint8> deviceName;
}

final class AinetCaptureConfig extends Struct {
  @Int32()
  external int monitorIndex;
  @Int32()
  external int targetWidth;
  @Int32()
  external int targetHeight;
  @Int32()
  external int fps;
  @Int32()
  external int bitrateBps;
  @Int32()
  external int gopSize;
  @Int32()
  external int codec;
  @Int32()
  external int preferHardware;
  @Int32()
  external int compositeCursor;
}

final class AinetEncodedPacketInfo extends Struct {
  @Uint32()
  external int bytesWritten;
  @Uint32()
  external int width;
  @Uint32()
  external int height;
  @Int32()
  external int isKeyframe;
  @Int32()
  external int codec;
  @Int32()
  external int isHardware;
  @Int32()
  external int pointerVisible;
  @Int32()
  external int pointerX;
  @Int32()
  external int pointerY;
  @Int64()
  external int timestampUs;

  @Array(128)
  external Array<Uint8> backendName;
}

final class AinetDirtyRect extends Struct {
  @Int32()
  external int x;
  @Int32()
  external int y;
  @Int32()
  external int width;
  @Int32()
  external int height;
}

final class AinetDirtyJpegInfo extends Struct {
  @Uint32()
  external int jpegBytesWritten;
  @Uint32()
  external int frameWidth;
  @Uint32()
  external int frameHeight;
  @Int32()
  external int dirtyRectCount;
  @Int32()
  external int isFullFrame;
  @Int32()
  external int pointerVisible;
  @Int32()
  external int pointerX;
  @Int32()
  external int pointerY;
  @Int64()
  external int timestampUs;
}

final class AinetMouseInput extends Struct {
  @Int32()
  external int action;
  @Int32()
  external int button;
  @Int32()
  external int x;
  @Int32()
  external int y;
  @Int32()
  external int wheelDelta;
  @Int32()
  external int isNormalized;
}

final class AinetKeyInput extends Struct {
  @Int32()
  external int action;
  @Uint16()
  external int vk;
  @Uint16()
  external int scancode;
  @Int32()
  external int extended;
  external Pointer<Utf8> utf8Text;
}

final class AinetTouchPoint extends Struct {
  @Uint32()
  external int id;
  @Uint32()
  external int flags;
  @Int32()
  external int x;
  @Int32()
  external int y;
  @Uint32()
  external int pressure;
  @Uint32()
  external int radiusPx;
}

final class AinetExecOptions extends Struct {
  external Pointer<Utf8> executableUtf8;
  external Pointer<Utf8> commandLineUtf8;
  external Pointer<Utf8> workingDirUtf8;
  @Uint32()
  external int timeoutMs;
  @Uint64()
  external int memoryLimitBytes;
  @Int32()
  external int hideWindow;
}

final class AinetExecResult extends Struct {
  @Uint32()
  external int exitCode;
  @Int32()
  external int timedOut;
  external Pointer<Utf8> stdoutUtf8;
  @Uint32()
  external int stdoutLen;
  external Pointer<Utf8> stderrUtf8;
  @Uint32()
  external int stderrLen;
}

typedef AinetEncodedFrameCallbackNative = Void Function(
  Pointer<Uint8> data,
  Uint32 size,
  Pointer<AinetEncodedPacketInfo> info,
  Pointer<Void> userData,
);

typedef AinetClipboardCallbackNative = Void Function(
  Pointer<Utf8> utf8Text,
  Uint32 seqNum,
  Pointer<Void> userData,
);

typedef AinetTrayMenuCallbackNative = Void Function(
  Int32 menuId,
  Pointer<Void> userData,
);

final class AinetTrayConfig extends Struct {
  external Pointer<Utf8> tooltipUtf8;
  external Pointer<Utf8> iconPathUtf8;
  @Int32()
  external int isPaused;
  @Int32()
  external int isViewOnly;
  external Pointer<NativeFunction<AinetTrayMenuCallbackNative>> callback;
  external Pointer<Void> userData;
}

final class AinetSystemMetrics extends Struct {
  @Double()
  external double cpuPercent;
  @Double()
  external double ramTotalGb;
  @Double()
  external double ramUsedGb;
  @Double()
  external double diskPercent;
}

final class AinetInstallRegOptions extends Struct {
  external Pointer<Utf8> targetExeUtf8;
  external Pointer<Utf8> appVersionUtf8;
  external Pointer<Utf8> iconPathUtf8;
  external Pointer<Utf8> aumidUtf8;
  @Int32()
  external int createDesktopShortcut;
  @Int32()
  external int createStartMenuShortcut;
  @Int32()
  external int enableAutostart;
  @Int32()
  external int registerUninstall;
  @Int32()
  external int uninstall;
}

/// Decodes a null-terminated UTF-8 fixed `Array<Uint8>` from a C struct.
String readFixedUtf8Array(Array<Uint8> arr, int maxLen) {
  final Uint8List bytes = Uint8List(maxLen);
  int len = 0;
  for (int i = 0; i < maxLen; i++) {
    final int b = arr[i];
    if (b == 0) break;
    bytes[len++] = b;
  }
  if (len == 0) return '';
  return utf8.decode(Uint8List.sublistView(bytes, 0, len), allowMalformed: true);
}

/// Complete typed wrapper around `ainet_native.dll` exports.
class AinetNativeBindings {
  final DynamicLibrary library;

  AinetNativeBindings(this.library);

  // Diagnostics & Version
  late final int Function() abiVersion = library
      .lookupFunction<Uint32 Function(), int Function()>('ainet_abi_version');

  late final int Function(Pointer<Utf8>, int) getLastError =
      library.lookupFunction<Int32 Function(Pointer<Utf8>, Int32),
          int Function(Pointer<Utf8>, int)>('ainet_get_last_error');

  // 1. GPU Capture & Hardware Encode
  late final int Function(Pointer<AinetMonitorInfo>, int, Pointer<Int32>)
      enumMonitors = library.lookupFunction<
          Int32 Function(Pointer<AinetMonitorInfo>, Int32, Pointer<Int32>),
          int Function(Pointer<AinetMonitorInfo>, int, Pointer<Int32>)>(
      'ainet_enum_monitors');

  late final int Function(
          Pointer<AinetCaptureConfig>, Pointer<Pointer<AinetCaptureSession>>)
      captureCreate = library.lookupFunction<
          Int32 Function(
              Pointer<AinetCaptureConfig>, Pointer<Pointer<AinetCaptureSession>>),
          int Function(Pointer<AinetCaptureConfig>,
              Pointer<Pointer<AinetCaptureSession>>)>('ainet_capture_create');

  late final void Function(Pointer<AinetCaptureSession>) captureDestroy =
      library.lookupFunction<Void Function(Pointer<AinetCaptureSession>),
          void Function(Pointer<AinetCaptureSession>)>('ainet_capture_destroy');

  late final int Function(
          Pointer<AinetCaptureSession>, Pointer<AinetCaptureConfig>)
      captureReconfigure = library.lookupFunction<
          Int32 Function(
              Pointer<AinetCaptureSession>, Pointer<AinetCaptureConfig>),
          int Function(Pointer<AinetCaptureSession>,
              Pointer<AinetCaptureConfig>)>('ainet_capture_reconfigure');

  late final int Function(Pointer<AinetCaptureSession>, int) captureSetBitrate =
      library.lookupFunction<
          Int32 Function(Pointer<AinetCaptureSession>, Int32),
          int Function(Pointer<AinetCaptureSession>, int)>(
      'ainet_capture_set_bitrate');

  late final int Function(Pointer<AinetCaptureSession>) captureRequestKeyframe =
      library.lookupFunction<Int32 Function(Pointer<AinetCaptureSession>),
          int Function(Pointer<AinetCaptureSession>)>(
      'ainet_capture_request_keyframe');

  late final int Function(Pointer<AinetCaptureSession>, int, Pointer<Uint8>,
          int, Pointer<AinetEncodedPacketInfo>) captureEncodeNext =
      library.lookupFunction<
          Int32 Function(Pointer<AinetCaptureSession>, Int32, Pointer<Uint8>,
              Uint32, Pointer<AinetEncodedPacketInfo>),
          int Function(Pointer<AinetCaptureSession>, int, Pointer<Uint8>, int,
              Pointer<AinetEncodedPacketInfo>)>('ainet_capture_encode_next');

  late final int Function(
          Pointer<AinetCaptureSession>,
          int,
          Pointer<NativeFunction<AinetEncodedFrameCallbackNative>>,
          Pointer<Void>) captureEncodeNextCb =
      library.lookupFunction<
          Int32 Function(
              Pointer<AinetCaptureSession>,
              Int32,
              Pointer<NativeFunction<AinetEncodedFrameCallbackNative>>,
              Pointer<Void>),
          int Function(
              Pointer<AinetCaptureSession>,
              int,
              Pointer<NativeFunction<AinetEncodedFrameCallbackNative>>,
              Pointer<Void>)>('ainet_capture_encode_next_cb');

  late final int Function(
          Pointer<AinetCaptureSession>,
          int,
          int,
          Pointer<Uint8>,
          int,
          Pointer<AinetDirtyRect>,
          int,
          Pointer<AinetDirtyJpegInfo>) captureDirtyJpeg =
      library.lookupFunction<
          Int32 Function(
              Pointer<AinetCaptureSession>,
              Int32,
              Int32,
              Pointer<Uint8>,
              Uint32,
              Pointer<AinetDirtyRect>,
              Int32,
              Pointer<AinetDirtyJpegInfo>),
          int Function(
              Pointer<AinetCaptureSession>,
              int,
              int,
              Pointer<Uint8>,
              int,
              Pointer<AinetDirtyRect>,
              int,
              Pointer<AinetDirtyJpegInfo>)>('ainet_capture_dirty_jpeg');

  late final int Function(
          Pointer<AinetCaptureSession>,
          int,
          Pointer<Uint8>,
          int,
          Pointer<Uint32>,
          Pointer<Uint32>,
          Pointer<Uint32>) captureGrabThumbnailBgra =
      library.lookupFunction<
          Int32 Function(
              Pointer<AinetCaptureSession>,
              Int32,
              Pointer<Uint8>,
              Uint32,
              Pointer<Uint32>,
              Pointer<Uint32>,
              Pointer<Uint32>),
          int Function(
              Pointer<AinetCaptureSession>,
              int,
              Pointer<Uint8>,
              int,
              Pointer<Uint32>,
              Pointer<Uint32>,
              Pointer<Uint32>)>('ainet_capture_grab_thumbnail_bgra');

  late final int Function(
          int,
          int,
          int,
          int,
          Pointer<Utf8>,
          int,
          Pointer<Int32>,
          Pointer<Uint32>) probeHwEncoder =
      library.lookupFunction<
          Int32 Function(Int32, Int32, Int32, Int32, Pointer<Utf8>, Int32,
              Pointer<Int32>, Pointer<Uint32>),
          int Function(int, int, int, int, Pointer<Utf8>, int, Pointer<Int32>,
              Pointer<Uint32>)>('ainet_probe_hw_encoder');

  // 2. Native OS Primitives
  late final int Function(Pointer<AinetMouseInput>) sendMouse =
      library.lookupFunction<Int32 Function(Pointer<AinetMouseInput>),
          int Function(Pointer<AinetMouseInput>)>('ainet_send_mouse');

  late final int Function(Pointer<AinetKeyInput>) sendKey =
      library.lookupFunction<Int32 Function(Pointer<AinetKeyInput>),
          int Function(Pointer<AinetKeyInput>)>('ainet_send_key');

  late final int Function(Pointer<AinetTouchPoint>, int) sendTouch =
      library.lookupFunction<Int32 Function(Pointer<AinetTouchPoint>, Int32),
          int Function(Pointer<AinetTouchPoint>, int)>('ainet_send_touch');

  late final int Function(
          Pointer<Utf8>, int, Pointer<Int32>, Pointer<Uint32>) clipboardGet =
      library.lookupFunction<
          Int32 Function(Pointer<Utf8>, Int32, Pointer<Int32>, Pointer<Uint32>),
          int Function(Pointer<Utf8>, int, Pointer<Int32>, Pointer<Uint32>)>(
      'ainet_clipboard_get');

  late final int Function(Pointer<Utf8>, Pointer<Uint32>) clipboardSet =
      library.lookupFunction<Int32 Function(Pointer<Utf8>, Pointer<Uint32>),
          int Function(Pointer<Utf8>, Pointer<Uint32>)>('ainet_clipboard_set');

  late final int Function(int) clipboardIsEcho = library.lookupFunction<
      Int32 Function(Uint32), int Function(int)>('ainet_clipboard_is_echo');

  late final int Function(
          Pointer<NativeFunction<AinetClipboardCallbackNative>>, Pointer<Void>)
      clipboardWatchStart = library.lookupFunction<
          Int32 Function(Pointer<NativeFunction<AinetClipboardCallbackNative>>,
              Pointer<Void>),
          int Function(Pointer<NativeFunction<AinetClipboardCallbackNative>>,
              Pointer<Void>)>('ainet_clipboard_watch_start');

  late final void Function() clipboardWatchStop = library
      .lookupFunction<Void Function(), void Function()>(
          'ainet_clipboard_watch_stop');

  late final int Function(Pointer<Utf8>, Pointer<Pointer<Utf8>>) dpapiSeal =
      library.lookupFunction<
          Int32 Function(Pointer<Utf8>, Pointer<Pointer<Utf8>>),
          int Function(Pointer<Utf8>, Pointer<Pointer<Utf8>>)>(
      'ainet_dpapi_seal');

  late final int Function(Pointer<Utf8>, Pointer<Pointer<Utf8>>) dpapiUnseal =
      library.lookupFunction<
          Int32 Function(Pointer<Utf8>, Pointer<Pointer<Utf8>>),
          int Function(Pointer<Utf8>, Pointer<Pointer<Utf8>>)>(
      'ainet_dpapi_unseal');

  late final void Function(Pointer<Utf8>) dpapiFree = library.lookupFunction<
      Void Function(Pointer<Utf8>), void Function(Pointer<Utf8>)>(
      'ainet_dpapi_free');

  late final int Function(int, Pointer<Pointer<AinetJobObject>>) jobCreate =
      library.lookupFunction<
          Int32 Function(Uint64, Pointer<Pointer<AinetJobObject>>),
          int Function(int, Pointer<Pointer<AinetJobObject>>)>(
      'ainet_job_create');

  late final int Function(Pointer<AinetJobObject>) jobAssignCurrent =
      library.lookupFunction<Int32 Function(Pointer<AinetJobObject>),
          int Function(Pointer<AinetJobObject>)>('ainet_job_assign_current');

  late final int Function(Pointer<AinetJobObject>, int) jobAssignPid =
      library.lookupFunction<Int32 Function(Pointer<AinetJobObject>, Uint32),
          int Function(Pointer<AinetJobObject>, int)>('ainet_job_assign_pid');

  late final void Function(Pointer<AinetJobObject>) jobDestroy =
      library.lookupFunction<Void Function(Pointer<AinetJobObject>),
          void Function(Pointer<AinetJobObject>)>('ainet_job_destroy');

  late final int Function(Pointer<AinetExecOptions>, Pointer<AinetExecResult>)
      execSandboxed = library.lookupFunction<
          Int32 Function(Pointer<AinetExecOptions>, Pointer<AinetExecResult>),
          int Function(Pointer<AinetExecOptions>, Pointer<AinetExecResult>)>(
      'ainet_exec_sandboxed');

  late final void Function(Pointer<AinetExecResult>) execResultFree =
      library.lookupFunction<Void Function(Pointer<AinetExecResult>),
          void Function(Pointer<AinetExecResult>)>('ainet_exec_result_free');

  late final int Function(
          Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Uint32>)
      spawnDetached = library.lookupFunction<
          Int32 Function(
              Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Uint32>),
          int Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>,
              Pointer<Uint32>)>('ainet_spawn_detached');

  late final int Function(Pointer<AinetTrayConfig>) trayStart =
      library.lookupFunction<Int32 Function(Pointer<AinetTrayConfig>),
          int Function(Pointer<AinetTrayConfig>)>('ainet_tray_start');

  late final int Function(Pointer<AinetTrayConfig>) trayUpdate =
      library.lookupFunction<Int32 Function(Pointer<AinetTrayConfig>),
          int Function(Pointer<AinetTrayConfig>)>('ainet_tray_update');

  late final void Function() trayStop = library
      .lookupFunction<Void Function(), void Function()>('ainet_tray_stop');

  late final int Function(Pointer<Utf8>) setAumid = library.lookupFunction<
      Int32 Function(Pointer<Utf8>), int Function(Pointer<Utf8>)>(
      'ainet_set_aumid');

  late final int Function(Pointer<AinetInstallRegOptions>) registerInstall =
      library.lookupFunction<Int32 Function(Pointer<AinetInstallRegOptions>),
          int Function(Pointer<AinetInstallRegOptions>)>(
      'ainet_register_install');

  late final int Function(Pointer<Utf8>, int) writeMotwAds =
      library.lookupFunction<Int32 Function(Pointer<Utf8>, Int32),
          int Function(Pointer<Utf8>, int)>('ainet_write_motw_ads');

  late final int Function(Pointer<AinetSystemMetrics>) getSystemMetrics =
      library.lookupFunction<Int32 Function(Pointer<AinetSystemMetrics>),
          int Function(Pointer<AinetSystemMetrics>)>('ainet_get_system_metrics');

  late final int Function() lockWorkstation = library
      .lookupFunction<Int32 Function(), int Function()>('ainet_lock_workstation');

  // 3. SIMD ChaCha20-Poly1305 & Zeroization
  late final int Function(
          Pointer<Uint8>,
          Pointer<Uint8>,
          Pointer<Uint8>,
          int,
          Pointer<Uint8>,
          int,
          Pointer<Uint8>,
          Pointer<Uint8>) chacha20Poly1305Encrypt =
      library.lookupFunction<
          Int32 Function(
              Pointer<Uint8>,
              Pointer<Uint8>,
              Pointer<Uint8>,
              Size,
              Pointer<Uint8>,
              Size,
              Pointer<Uint8>,
              Pointer<Uint8>),
          int Function(
              Pointer<Uint8>,
              Pointer<Uint8>,
              Pointer<Uint8>,
              int,
              Pointer<Uint8>,
              int,
              Pointer<Uint8>,
              Pointer<Uint8>)>('ainet_chacha20_poly1305_encrypt');

  late final int Function(
          Pointer<Uint8>,
          Pointer<Uint8>,
          Pointer<Uint8>,
          int,
          Pointer<Uint8>,
          int,
          Pointer<Uint8>,
          Pointer<Uint8>) chacha20Poly1305Decrypt =
      library.lookupFunction<
          Int32 Function(
              Pointer<Uint8>,
              Pointer<Uint8>,
              Pointer<Uint8>,
              Size,
              Pointer<Uint8>,
              Size,
              Pointer<Uint8>,
              Pointer<Uint8>),
          int Function(
              Pointer<Uint8>,
              Pointer<Uint8>,
              Pointer<Uint8>,
              int,
              Pointer<Uint8>,
              int,
              Pointer<Uint8>,
              Pointer<Uint8>)>('ainet_chacha20_poly1305_decrypt');

  late final void Function(Pointer<Void>, int) zeroMemory =
      library.lookupFunction<Void Function(Pointer<Void>, Size),
          void Function(Pointer<Void>, int)>('ainet_zero_memory');
}
