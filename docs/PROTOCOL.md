# Binary Wire Protocol & Cryptographic Specification

AI NetController uses a framed binary WebSocket protocol designed for low-overhead LAN telemetry, adaptive JPEG screen streaming, input forwarding, chunked file transfer, and shell supervision across the Python Host Agent (`agent/`), Flutter mobile client (`apps/mobile/`), and Web control console (`apps/web/`).

## 1. Frame Format

Every WebSocket binary frame starts with a fixed **12-byte big-endian header** (`!2sBBII` in Python `struct`):

| Offset | Size (Bytes) | Field | Encoding | Description |
| :--- | :--- | :--- | :--- | :--- |
| `0` | `2` | `magic` | `0xC5 0x71` | Protocol frame identifier |
| `2` | `1` | `opcode` | `uint8` | Message type (`0x01`–`0xEE`) |
| `3` | `1` | `flags` | `uint8` bitmask | Encoding and fragmentation flags |
| `4` | `4` | `seq` | `uint32` BE | Monotonic sequence counter (`>= 1` post-auth) |
| `8` | `4` | `length` | `uint32` BE | Payload byte length (`<= 10 MiB`) |
| `12` | `length` | `payload` | `bytes` | Plaintext or AEAD-protected body |

Frames whose magic bytes do not equal `0xC5 0x71`, whose `length > 10 * 1024 * 1024`, or whose WebSocket frame length differs from `12 + length` are rejected immediately.

### Flags Bitmask

| Bit / Value | Constant | Meaning |
| :--- | :--- | :--- |
| `0x00` | `NONE` | Uncompressed, unencrypted, single-frame payload |
| `0x01` | `COMPRESSED` / handshake flag | Compressed payload (post-auth) or handshake phase flag on `OP_AUTH` |
| `0x02` | `ENCRYPTED` | Payload encrypted and authenticated with ChaCha20-Poly1305 AEAD |
| `0x04` | `IS_FRAGMENTED` | Sub-MTU / 64 KiB fragment chunk |
| `0x08` | `IS_LAST_FRAGMENT` | Final fragment of a multi-part message |
| `0x10` | `FLAG_FRAME_META` | Protocol v2 `OP_FRAME` carries an 18-byte `FrameEnvelope` header inside its plaintext payload (AEAD binds the exact 12-byte outer header as AAD) |

## 2. Canonical Opcode Registry

| Opcode | Name | Direction | Purpose |
| :--- | :--- | :--- | :--- |
| `0x01` | `OP_PING` | Bidirectional | Heartbeat keepalive (`PONG`) |
| `0x02` | `OP_TELEMETRY` | Agent -> Client | JSON host telemetry (CPU, RAM, disk, OS, security flags, active display) |
| `0x03` | `OP_FRAME` | Agent -> Client | JPEG desktop capture frame |
| `0x04` | `OP_SHELL` | Bidirectional | Remote command dispatch and stdout/stderr/exit status |
| `0x05` | `OP_HITL` | Bidirectional | Human-in-the-Loop approval challenges and HMAC-signed operator responses |
| `0x06` | `OP_AUTH` | Bidirectional | Nonce authentication and `INIT_ECDH_VAULT` / `INIT_ECDH_VAULT_M` setup |
| `0x07` | `OP_CLIP` | Bidirectional | Clipboard synchronization (policy-gated on the host) |
| `0x08` | `OP_INPUT` | Client -> Agent | 6-byte binary input packet (`!BhhB`) or structured pointer/key event |
| `0x09` | `OP_AUDIO` | Client -> Agent | Media session playback and volume controls |
| `0x0A` | `OP_VIEWPORT_RESIZE` | Client -> Agent | Target display stream dimensions (`width`, `height`) |
| `0x0B` | `OP_LLM_STREAM` | Bidirectional | Local Ollama / LM Studio / llama.cpp host relay (`list_models`, multi-turn `chat` with optional Vision images, or legacy `prompt` stream) |
| `0x0C` | `OP_FILE_TRANSFER` | Bidirectional | 64 KiB chunked file upload with rolling SHA-256 parity and ACKs |
| `0x0D` | `OP_DISPLAY_ENUM` | Bidirectional | Multi-monitor enumeration and active display selection |
| `0x0E` | `OP_FRAME_ACK` | Client -> Agent | Frame decode credit ACK (`frame_seq`, `decode_time_us`) for zero-bufferbloat streaming |
| `0x0F` | `OP_AI_CONTROL` | Bidirectional | Authenticated AI Companion RPC (`discover_apps`, zero-shell `launch_app` with per-PC defaults & disambiguation, `memory_get` / `memory_update`, `capture_snapshot` for Vision, `clipboard_read` / `clipboard_write`, `health_snapshot`) |
| `0xED` | `OP_FRAME_SYNC` | Client -> Agent | Explicit keyframe / stream resynchronization request |
| `0xEE` | `OP_ERR` | Agent -> Client | Structured error notification |

### 6-Byte Binary Input (`OP_INPUT`)

Pointer deltas and key actions can be coalesced at 16 ms intervals into a compact `!BhhB` struct (`event_type`, `dx`, `dy`, `button_or_key`) to minimize allocation pressure during active remote-desktop interaction.

## 3. Authentication & Encrypted Transport

1. **Pre-Authentication Firewall**: Before `OP_AUTH` succeeds, the host drops or closes (`1008`) any privileged opcode (`OP_SHELL`, `OP_INPUT`, `OP_CLIP`, `OP_FILE_TRANSFER`, `OP_AUDIO`, `OP_DISPLAY_ENUM`, `OP_LLM_STREAM`, `OP_AI_CONTROL`). Only `OP_AUTH` and `OP_PING` are processed unauthenticated.
2. **Nonce Challenge-Response**: Upon WebSocket open, the host issues `OP_AUTH` (`seq=0`, `flags=0x00`) with a 16-byte CSPRNG nonce valid for `10s`. Clients compute `HMAC-SHA256(utf8(secret), nonce)` and receive `OK_AUTHENTICATED` (`16` ASCII bytes; clients distinguish handshake ACK from nonce frames before vault establishment).
3. **Encrypted PIN Pairing (`PAIR_INIT` / `PAIR_FINISH`)**: When pairing with a 6-digit PIN (`PIN_TTL_SECONDS = 900`), mobile clients negotiate an ephemeral X25519 shared secret and transmit PIN verification inside a ChaCha20-Poly1305 encrypted envelope to obtain the host pairing token and optional TLS certificate SHA-256 fingerprint.
4. **Mutual Authenticated Vault (`CST_ECDH_V2`)**:
   - Client initiates via `OP_AUTH` carrying `INIT_ECDH_VAULT_M:` + 16-byte client challenge (`34` bytes).
   - Host replies with a **91-byte** signed challenge (`[11B "CST_ECDH_V2" | 32B host_pub | 16B host_nonce_n2 | 32B HMAC-SHA256]`), authenticating the host ephemeral key and nonce against the client challenge and enforcing RFC 7748 low-order all-zero shared secret rejection.
   - Both sides derive twin directional 256-bit keys via HKDF-SHA256 using distinct `info` contexts (`cst-client-tx` and `cst-host-tx`) so reflected packets cannot validate on the sender side.
   - Encrypted frames set `flags = 0x02` (`ENCRYPTED`), bind the **12-byte wire header as AEAD AAD**, use a monotonic counter (`seq >= 1`), and update the RFC 6479 **128-bit sliding-window replay guard** only after Poly1305 tag verification passes.
5. **Optional `wss://` TLS Pinning**: When enabled, [`agent/tls_manager.py`](../agent/tls_manager.py) generates a SAN-bound ECDSA P-256 certificate and exposes its SHA-256 digest for client pinning.

## 4. Human-in-the-Loop (HITL) Safety Gate

Commands submitted on `OP_SHELL` are parsed by [`agent/command_ast_firewall.py`](../agent/command_ast_firewall.py):

- **Blocked**: Destructive wipe/credential patterns are unconditionally rejected without an override prompt.
- **Requires Confirmation (`OP_HITL`)**: Elevated or state-mutating operations generate an unpredictable `approval_id` and `challenge_nonce`. Standard remote profiles require an explicit `HMAC-SHA256` signed approval bound to the originating WebSocket session; `strict` host policy accepts local host-UI confirmation only.

## 5. Streaming Protocol v2 Extensions (Adaptive Codecs, Dirty-Rects & Telemetry ACKs)

Protocol v2 extends screen streaming without changing the outer 12-byte header or breaking legacy v1 clients. Legacy clients that omit `cap_v >= 2` and `frame_envelope: true` continue receiving raw JPEG frames (`flags & 0x10 == 0`).

### 5.1 Capability Negotiation (`OP_VIEWPORT_RESIZE` `0x0A` & `OP_TELEMETRY` `0x02`)

Clients advertise v2 capabilities via additive JSON fields in `OP_VIEWPORT_RESIZE (0x0A)`:

| Field | Type / Range | Description |
| :--- | :--- | :--- |
| `stream_enabled` | `bool` | Enables or pauses live video streaming for this session |
| `width`, `height` | `int` (`160..7680` × `90..4320`) | Requested target stream dimensions (snapshot-only requests must not overwrite live stream targets) |
| `quality` | `int` (`10..100`) | Target encoder quality |
| `fps` | `int` (`5..120`) | Target capture/stream frame rate |
| `frame_ack` | `bool` | Enables `OP_FRAME_ACK` decode credit pacing |
| `cap_v` | `int >= 2` | Protocol capability version |
| `frame_envelope` | `bool` | Requests 18-byte `FrameEnvelope` frames (`flags & 0x10`) |
| `dirty_rects` | `bool` | Enables `DIRTY_RECTS` tile-batch frames (`JPEG` / `WebP`) |
| `codecs` | `list[str]` | Ordered client-supported codecs, e.g. `["h264", "webp", "jpeg"]` |
| `chroma` | `"auto" \| "444" \| "420"` | Chroma subsampling preference (`"444"` for crisp text/UI) |
| `quality_mode` | `"sharp" \| "balanced" \| "smooth"` | Client preference between sharp still-text encoding and smooth video motion |

The host responds in `OP_TELEMETRY (0x02)` with an additive `"stream_caps"` object:

```json
{
  "cap_v": 2,
  "codecs": ["h264", "webp", "jpeg"],
  "dirty_rects": true,
  "max_fps": 120,
  "max_width": 5120,
  "max_height": 2160,
  "capture_backend": "dxgi",
  "hw_encoder": "mf_h264",
  "active_codec": "h264",
  "workstation_locked": false
}
```

### 5.2 Frame Metadata Envelope (`OP_FRAME` `0x03`, `flags & 0x10 != 0`)

When `FLAG_FRAME_META (0x10)` is set in the outer 12-byte header (and bound into the AEAD AAD), the plaintext `OP_FRAME` payload begins with an **18-byte big-endian `FrameEnvelope` (`!BBHHQHBB`)**:

| Offset | Size | Field | Format | Description |
| :--- | :--- | :--- | :--- | :--- |
| `0` | `1` | `ver_codec` | `uint8` | `(1 << 4) \| codec_id` (`0=JPEG`, `1=WEBP`, `2=H264_ANNEXB`, `3=HEVC_ANNEXB`) |
| `1` | `1` | `frame_flags` | `uint8` | `0x01=KEYFRAME`, `0x02=DIRTY_RECTS`, `0x04=CHROMA_444`, `0x08=SETTLING` |
| `2` | `2` | `width` | `uint16 BE` | Logical frame width (`1..7680`) |
| `4` | `2` | `height` | `uint16 BE` | Logical frame height (`1..4320`) |
| `6` | `8` | `capture_ts_us` | `uint64 BE` | Host monotonic capture timestamp in microseconds |
| `14` | `2` | `rect_count` | `uint16 BE` | `0` when `(frame_flags & 0x02) == 0`; `1..64` when `DIRTY_RECTS` |
| `16` | `1` | `quality` | `uint8` | Encoder quality (`0..100`) |
| `17` | `1` | `reserved` | `uint8` | Reserved (`0`) |

- **Full-Frame / Video (`(frame_flags & 0x02) == 0`)**: Remaining bytes are raw `JPEG`, `WebP`, or `H.264/HEVC Annex-B` NALUs. All H.264 IDR keyframes (`frame_flags & 0x01`) MUST prepend `SPS (0x67)` + `PPS (0x68)` + `IDR (0x65)` using `00 00 00 01` Annex-B start codes.
- **Dirty-Rect Tile Batch (`(frame_flags & 0x02) != 0`)**: Remaining bytes contain `rect_count` (`1..64`) sequential tile records, each starting with a **12-byte big-endian tile header (`!HHHHI`)**:
  - `x` (`uint16 BE`), `y` (`uint16 BE`), `tile_w` (`uint16 BE`), `tile_h` (`uint16 BE`), `tile_len` (`uint32 BE`), followed immediately by `tile_len` encoded `JPEG` or `WebP` bytes.
  - Strict bounds: `x + tile_w <= width`, `y + tile_h <= height`, `1 <= rect_count <= 64`, `tile_len > 0`, and exact total payload length match. Clients missing a prior base frame or encountering a dimension mismatch request `OP_FRAME_SYNC (0xED)`.

### 5.3 Extended Decode Feedback (`OP_FRAME_ACK` `0x0E`)

In addition to legacy 4-byte `!I` (`ack_seq`) and JSON `{"ack_seq": ...}`, v2 clients emit a **12-byte big-endian `!IIHH` payload** immediately upon frame decode completion (before vsync paint):

| Offset | Size | Field | Format | Description |
| :--- | :--- | :--- | :--- | :--- |
| `0` | `4` | `ack_seq` | `uint32 BE` | Outer wire `seq` of the decoded `OP_FRAME` |
| `4` | `4` | `decode_time_us` | `uint32 BE` | Client decode duration in microseconds |
| `8` | `2` | `queue_depth` | `uint16 BE` | Pending client decode/render queue depth |
| `10` | `2` | `dropped_delta` | `uint16 BE` | Frames dropped on client since previous ACK |

