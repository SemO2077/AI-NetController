#ifndef AINET_NATIVE_H
#define AINET_NATIVE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32)
  #if defined(AINET_NATIVE_EXPORTS)
    #define AINET_API __declspec(dllexport)
  #elif defined(AINET_NATIVE_IMPORTS)
    #define AINET_API __declspec(dllimport)
  #else
    #define AINET_API
  #endif
  #define AINET_CALL __cdecl
#else
  #define AINET_API
  #define AINET_CALL
#endif

#define AINET_ABI_VERSION 1u

/* Status codes returned by ainet_native exports */
typedef enum AinetStatus {
  AINET_OK                    = 0,
  AINET_STATUS_TIMEOUT        = 1,   /* DXGI_ERROR_WAIT_TIMEOUT / unchanged frame */
  AINET_STATUS_NEED_MORE      = 2,   /* Encoder buffered input; call again */
  AINET_ERR_INVALID_ARG       = -1,
  AINET_ERR_NOT_SUPPORTED     = -2,
  AINET_ERR_INIT_FAILED       = -3,
  AINET_ERR_ACCESS_LOST       = -4,  /* DXGI_ERROR_ACCESS_LOST / session disconnected */
  AINET_ERR_BUFFER_TOO_SMALL  = -5,
  AINET_ERR_ENCODE_FAILED     = -6,
  AINET_ERR_AUTH_TAG_INVALID  = -7,  /* ChaCha20-Poly1305 authentication failed */
  AINET_ERR_TIMEOUT           = -8,  /* Process / IPC timeout */
  AINET_ERR_OS_FAILED         = -9,
  AINET_ERR_INTERNAL          = -10
} AinetStatus;

typedef enum AinetVideoCodec {
  AINET_CODEC_H264 = 0,
  AINET_CODEC_HEVC = 1
} AinetVideoCodec;

typedef enum AinetMouseAction {
  AINET_MOUSE_MOVE_ABS   = 0,
  AINET_MOUSE_MOVE_REL   = 1,
  AINET_MOUSE_DOWN       = 2,
  AINET_MOUSE_UP         = 3,
  AINET_MOUSE_CLICK      = 4,
  AINET_MOUSE_DBLCLICK   = 5,
  AINET_MOUSE_WHEEL      = 6,
  AINET_MOUSE_HWHEEL     = 7
} AinetMouseAction;

typedef enum AinetMouseButton {
  AINET_BTN_NONE   = 0,
  AINET_BTN_LEFT   = 1,
  AINET_BTN_RIGHT  = 2,
  AINET_BTN_MIDDLE = 3,
  AINET_BTN_X1     = 4,
  AINET_BTN_X2     = 5
} AinetMouseButton;

typedef enum AinetKeyAction {
  AINET_KEY_DOWN    = 0,
  AINET_KEY_UP      = 1,
  AINET_KEY_PRESS   = 2,
  AINET_KEY_UNICODE = 3  /* Inject UTF-8 string via KEYEVENTF_UNICODE */
} AinetKeyAction;

typedef enum AinetTouchFlags {
  AINET_TOUCH_DOWN    = 0x01,
  AINET_TOUCH_UPDATE  = 0x02,
  AINET_TOUCH_UP      = 0x04,
  AINET_TOUCH_CANCEL  = 0x08
} AinetTouchFlags;

/* --------------------------------------------------------------------------
 * Diagnostics & Version
 * -------------------------------------------------------------------------- */
AINET_API uint32_t AINET_CALL ainet_abi_version(void);
AINET_API int32_t  AINET_CALL ainet_get_last_error(char* out_utf8, int32_t capacity);

/* --------------------------------------------------------------------------
 * 1. 0-Copy GPU Capture & Hardware Encode Pipeline
 * -------------------------------------------------------------------------- */
typedef struct AinetMonitorInfo {
  int32_t  index;              /* 0-based global output index */
  int32_t  adapter_index;
  int32_t  output_index;
  int32_t  left;
  int32_t  top;
  int32_t  right;
  int32_t  bottom;
  int32_t  width;
  int32_t  height;
  int32_t  rotation_deg;       /* 0, 90, 180, 270 */
  int32_t  is_primary;         /* 1 if primary desktop origin (0,0) */
  int32_t  is_attached;        /* 1 if AttachedToDesktop */
  char     adapter_name[128];  /* UTF-8 */
  char     device_name[64];    /* UTF-8 e.g. \\.\DISPLAY1 */
} AinetMonitorInfo;

typedef struct AinetCaptureConfig {
  int32_t  monitor_index;      /* 0-based monitor index (or -1 for primary) */
  int32_t  target_width;       /* 0 = native monitor width (rounded even) */
  int32_t  target_height;      /* 0 = native monitor height (rounded even) */
  int32_t  fps;                /* Target framerate [5..120], default 60 */
  int32_t  bitrate_bps;        /* Target bitrate bps [250000..50000000] */
  int32_t  gop_size;           /* Keyframe interval in frames (0 = 2 * fps) */
  int32_t  codec;              /* AinetVideoCodec (H264=0, HEVC=1) */
  int32_t  prefer_hardware;    /* 1 = NVENC/QSV/HW primary, 0 = allow SW first */
  int32_t  composite_cursor;   /* 1 = composite cursor in VRAM via VideoProcessor */
} AinetCaptureConfig;

typedef struct AinetEncodedPacketInfo {
  uint32_t bytes_written;
  uint32_t width;
  uint32_t height;
  int32_t  is_keyframe;        /* 1 if IDR (prefixed with SPS/PPS or VPS/SPS/PPS) */
  int32_t  codec;              /* AinetVideoCodec */
  int32_t  is_hardware;        /* 1 if HW MFT (NVENC/QSV/AMF), 0 if SW */
  int32_t  pointer_visible;
  int32_t  pointer_x;
  int32_t  pointer_y;
  int64_t  timestamp_us;
  char     backend_name[128];
} AinetEncodedPacketInfo;

typedef struct AinetDirtyRect {
  int32_t x;
  int32_t y;
  int32_t width;
  int32_t height;
} AinetDirtyRect;

typedef struct AinetDirtyJpegInfo {
  uint32_t jpeg_bytes_written;
  uint32_t frame_width;
  uint32_t frame_height;
  int32_t  dirty_rect_count;   /* Number of coalesced rects written or -1 for full frame */
  int32_t  is_full_frame;
  int32_t  pointer_visible;
  int32_t  pointer_x;
  int32_t  pointer_y;
  int64_t  timestamp_us;
} AinetDirtyJpegInfo;

typedef struct AinetCaptureSession AinetCaptureSession;

typedef void (AINET_CALL *AinetEncodedFrameCallback)(
    const uint8_t* data,
    uint32_t size,
    const AinetEncodedPacketInfo* info,
    void* user_data);

AINET_API int32_t AINET_CALL ainet_enum_monitors(
    AinetMonitorInfo* out_monitors,
    int32_t max_count,
    int32_t* out_count);

AINET_API int32_t AINET_CALL ainet_capture_create(
    const AinetCaptureConfig* config,
    AinetCaptureSession** out_session);

AINET_API void AINET_CALL ainet_capture_destroy(AinetCaptureSession* session);

AINET_API int32_t AINET_CALL ainet_capture_reconfigure(
    AinetCaptureSession* session,
    const AinetCaptureConfig* config);

AINET_API int32_t AINET_CALL ainet_capture_set_bitrate(
    AinetCaptureSession* session,
    int32_t bitrate_bps);

AINET_API int32_t AINET_CALL ainet_capture_request_keyframe(
    AinetCaptureSession* session);

AINET_API int32_t AINET_CALL ainet_capture_encode_next(
    AinetCaptureSession* session,
    int32_t timeout_ms,
    uint8_t* out_buf,
    uint32_t out_buf_capacity,
    AinetEncodedPacketInfo* out_info);

AINET_API int32_t AINET_CALL ainet_capture_encode_next_cb(
    AinetCaptureSession* session,
    int32_t timeout_ms,
    AinetEncodedFrameCallback callback,
    void* user_data);

AINET_API int32_t AINET_CALL ainet_capture_dirty_jpeg(
    AinetCaptureSession* session,
    int32_t timeout_ms,
    int32_t jpeg_quality,
    uint8_t* out_jpeg_buf,
    uint32_t out_jpeg_capacity,
    AinetDirtyRect* out_dirty_rects,
    int32_t max_dirty_rects,
    AinetDirtyJpegInfo* out_info);

/* Explicit thumbnail capture ONLY (copies scaled/cropped BGRA when requested). */
AINET_API int32_t AINET_CALL ainet_capture_grab_thumbnail_bgra(
    AinetCaptureSession* session,
    int32_t timeout_ms,
    uint8_t* out_bgra,
    uint32_t out_capacity,
    uint32_t* out_width,
    uint32_t* out_height,
    uint32_t* out_stride);

/* Self-test / capability probe: verifies D3D11 VideoProcessor (BGRA->NV12 in VRAM)
 * + IMFDXGIDeviceManager + HW/SW MFT encode on a synthetic VRAM texture without
 * requiring DXGI Desktop Duplication interactive session privileges. */
AINET_API int32_t AINET_CALL ainet_probe_hw_encoder(
    int32_t codec,
    int32_t width,
    int32_t height,
    int32_t prefer_hardware,
    char* out_backend_name,
    int32_t backend_name_cap,
    int32_t* out_is_hardware,
    uint32_t* out_encoded_bytes);

/* --------------------------------------------------------------------------
 * 2. Native Windows OS Primitives
 * -------------------------------------------------------------------------- */
typedef struct AinetMouseInput {
  int32_t action;              /* AinetMouseAction */
  int32_t button;              /* AinetMouseButton */
  int32_t x;                   /* Screen/virtual desktop pixels (or dx for REL) */
  int32_t y;                   /* Screen/virtual desktop pixels (or dy for REL) */
  int32_t wheel_delta;         /* Signed delta (e.g. +-120 per detent) */
  int32_t is_normalized;       /* 1 if x,y are already [0..65535] */
} AinetMouseInput;

typedef struct AinetKeyInput {
  int32_t     action;          /* AinetKeyAction */
  uint16_t    vk;              /* Virtual-Key code (VK_*) */
  uint16_t    scancode;        /* Hardware scancode */
  int32_t     extended;        /* 1 to set KEYEVENTF_EXTENDEDKEY */
  const char* utf8_text;       /* Non-NULL for AINET_KEY_UNICODE */
} AinetKeyInput;

typedef struct AinetTouchPoint {
  uint32_t id;                 /* Pointer contact ID [0..255] */
  uint32_t flags;              /* Bitmask of AinetTouchFlags */
  int32_t  x;                  /* Screen coordinates in pixels */
  int32_t  y;
  uint32_t pressure;           /* [0..1024], 0 = default 512 */
  uint32_t radius_px;          /* Contact radius in pixels (0 = default) */
} AinetTouchPoint;

AINET_API int32_t AINET_CALL ainet_send_mouse(const AinetMouseInput* input);
AINET_API int32_t AINET_CALL ainet_send_key(const AinetKeyInput* input);
AINET_API int32_t AINET_CALL ainet_send_touch(const AinetTouchPoint* points, int32_t count);

/* Echo-free Clipboard */
typedef void (AINET_CALL *AinetClipboardCallback)(
    const char* utf8_text,
    uint32_t seq_num,
    void* user_data);

AINET_API int32_t AINET_CALL ainet_clipboard_get(
    char* out_utf8,
    int32_t capacity,
    int32_t* out_len,
    uint32_t* out_seq);

AINET_API int32_t AINET_CALL ainet_clipboard_set(
    const char* utf8_text,
    uint32_t* out_seq);

AINET_API int32_t AINET_CALL ainet_clipboard_is_echo(uint32_t seq);

AINET_API int32_t AINET_CALL ainet_clipboard_watch_start(
    AinetClipboardCallback callback,
    void* user_data);

AINET_API void AINET_CALL ainet_clipboard_watch_stop(void);

/* DPAPI (compatible with Python `dpapi_v1:` + entropy `AI_NetController_Config_DPAPI_v1`) */
AINET_API int32_t AINET_CALL ainet_dpapi_seal(
    const char* plaintext_utf8,
    char** out_sealed_ascii);

AINET_API int32_t AINET_CALL ainet_dpapi_unseal(
    const char* sealed_or_plain_utf8,
    char** out_plaintext_utf8);

AINET_API void AINET_CALL ainet_dpapi_free(char* ptr);

/* Windows Job Object & Sandboxed / Detached Process Execution */
typedef struct AinetJobObject AinetJobObject;

typedef struct AinetExecOptions {
  const char* executable_utf8; /* Optional; if NULL, command_line_utf8 is parsed */
  const char* command_line_utf8;
  const char* working_dir_utf8;
  uint32_t    timeout_ms;      /* 0 = 30000 ms default */
  uint64_t    memory_limit_bytes; /* 0 = 256 MB default */
  int32_t     hide_window;     /* 1 = CREATE_NO_WINDOW */
} AinetExecOptions;

typedef struct AinetExecResult {
  uint32_t exit_code;
  int32_t  timed_out;
  char*    stdout_utf8;
  uint32_t stdout_len;
  char*    stderr_utf8;
  uint32_t stderr_len;
} AinetExecResult;

AINET_API int32_t AINET_CALL ainet_job_create(
    uint64_t memory_limit_bytes,
    AinetJobObject** out_job);

AINET_API int32_t AINET_CALL ainet_job_assign_current(AinetJobObject* job);
AINET_API int32_t AINET_CALL ainet_job_assign_pid(AinetJobObject* job, uint32_t pid);
AINET_API void    AINET_CALL ainet_job_destroy(AinetJobObject* job);

AINET_API int32_t AINET_CALL ainet_exec_sandboxed(
    const AinetExecOptions* options,
    AinetExecResult* out_result);

AINET_API void AINET_CALL ainet_exec_result_free(AinetExecResult* result);

AINET_API int32_t AINET_CALL ainet_spawn_detached(
    const char* executable_utf8,
    const char* arguments_utf8,
    const char* working_dir_utf8,
    uint32_t* out_pid);

/* Native Windows System Tray (Shell_NotifyIconW) */
typedef enum AinetTrayMenuId {
  AINET_TRAY_CMD_OPEN          = 1001,
  AINET_TRAY_CMD_COPY_ENDPOINT = 1002,
  AINET_TRAY_CMD_COPY_PIN      = 1003,
  AINET_TRAY_CMD_TOGGLE_PAUSE  = 1004,
  AINET_TRAY_CMD_TOGGLE_VIEW   = 1005,
  AINET_TRAY_CMD_EXIT          = 1099
} AinetTrayMenuId;

typedef void (AINET_CALL *AinetTrayMenuCallback)(int32_t menu_id, void* user_data);

typedef struct AinetTrayConfig {
  const char* tooltip_utf8;
  const char* icon_path_utf8;  /* Optional .ico path; NULL = built-in cyber orb icon */
  int32_t     is_paused;
  int32_t     is_view_only;
  AinetTrayMenuCallback callback;
  void*       user_data;
} AinetTrayConfig;

AINET_API int32_t AINET_CALL ainet_tray_start(const AinetTrayConfig* config);
AINET_API int32_t AINET_CALL ainet_tray_update(const AinetTrayConfig* config);
AINET_API void    AINET_CALL ainet_tray_stop(void);

/* Install Registration, Shortcuts, Autostart, AUMID & MOTW ADS */
typedef struct AinetInstallRegOptions {
  const char* target_exe_utf8;
  const char* app_version_utf8;
  const char* icon_path_utf8;
  const char* aumid_utf8;      /* NULL = "AINetController.HostAgent.Daemon" */
  int32_t     create_desktop_shortcut;
  int32_t     create_start_menu_shortcut;
  int32_t     enable_autostart;
  int32_t     register_uninstall;
  int32_t     uninstall;       /* 1 = remove shortcuts, autostart, and uninstall reg */
} AinetInstallRegOptions;

AINET_API int32_t AINET_CALL ainet_set_aumid(const char* aumid_utf8);
AINET_API int32_t AINET_CALL ainet_register_install(const AinetInstallRegOptions* options);
AINET_API int32_t AINET_CALL ainet_write_motw_ads(const char* file_path_utf8, int32_t zone_id);

/* System Metrics & Workstation Lock */
typedef struct AinetSystemMetrics {
  double cpu_percent;
  double ram_total_gb;
  double ram_used_gb;
  double disk_percent;
} AinetSystemMetrics;

AINET_API int32_t AINET_CALL ainet_get_system_metrics(AinetSystemMetrics* out_metrics);
AINET_API int32_t AINET_CALL ainet_lock_workstation(void);

/* --------------------------------------------------------------------------
 * 3. Native SIMD ChaCha20-Poly1305 & Secure Memory Zeroization
 * -------------------------------------------------------------------------- */
AINET_API int32_t AINET_CALL ainet_chacha20_poly1305_encrypt(
    const uint8_t* key32,
    const uint8_t* nonce12,
    const uint8_t* aad,
    size_t aad_len,
    const uint8_t* plaintext,
    size_t plaintext_len,
    uint8_t* out_ciphertext,
    uint8_t* out_tag16);

AINET_API int32_t AINET_CALL ainet_chacha20_poly1305_decrypt(
    const uint8_t* key32,
    const uint8_t* nonce12,
    const uint8_t* aad,
    size_t aad_len,
    const uint8_t* ciphertext,
    size_t ciphertext_len,
    const uint8_t* tag16,
    uint8_t* out_plaintext);

AINET_API void AINET_CALL ainet_zero_memory(void* ptr, size_t len);

#ifdef __cplusplus
}
#endif

#endif /* AINET_NATIVE_H */
