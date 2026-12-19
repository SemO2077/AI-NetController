package com.cst.autonomouslan

import android.media.MediaCodec
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.util.Log
import android.view.Surface
import io.flutter.plugin.common.BasicMessageChannel
import io.flutter.plugin.common.BinaryCodec
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import io.flutter.view.TextureRegistry
import java.nio.ByteBuffer
import java.util.ArrayDeque
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import java.util.concurrent.locks.ReentrantLock
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlin.concurrent.withLock

class VideoCryptoBridge(
    private val textureRegistry: TextureRegistry,
) {
    companion object {
        const val NATIVE_CRYPTO_CTRL_CHANNEL = "com.cst.autonomouslan/native_crypto_ctrl"
        const val NATIVE_CRYPTO_DATA_CHANNEL = "com.cst.autonomouslan/native_crypto"
        const val VIDEO_FUSED_CHANNEL = "com.cst.autonomouslan/video_fused"
        const val VIDEO_DECODER_CHANNEL = "com.cst.autonomouslan/video_decoder"

        private const val CHACHA_ALG = "ChaCha20-Poly1305"
        private const val CHACHA_KEY_BYTES = 32
        private const val CST_HEADER_BYTES = 12
        private const val CHACHA_NONCE_BYTES = 12
        private const val CHACHA_TAG_BYTES = 16
        private const val FRAME_ENVELOPE_BYTES = 18
        private const val FUSED_META_BYTES = 16
        private const val MAX_PACKET_BYTES = 10 * 1024 * 1024

        private const val OPCODE_FRAME = 0x03
        private const val FLAG_ENCRYPTED = 0x02
        private const val FLAG_IS_FRAGMENTED = 0x04
        private const val FLAG_FRAME_META = 0x10

        private const val CODEC_JPEG = 0
        private const val CODEC_WEBP = 1
        private const val CODEC_H264 = 2
        private const val CODEC_HEVC = 3

        private const val ENV_FLAG_KEYFRAME = 0x01
        private const val ENV_FLAG_DIRTY_RECTS = 0x02

        private const val FUSED_STATUS_DECODED_OK = VideoCryptoHelpers.FUSED_STATUS_DECODED_OK
        private const val FUSED_STATUS_AEAD_FAIL = VideoCryptoHelpers.FUSED_STATUS_AEAD_FAIL
        private const val FUSED_STATUS_FALLBACK = VideoCryptoHelpers.FUSED_STATUS_FALLBACK
        private const val FUSED_STATUS_FRAGMENTED_PLAINTEXT = VideoCryptoHelpers.FUSED_STATUS_FRAGMENTED_PLAINTEXT
        private const val FUSED_STATUS_PLAINTEXT_FRAME = VideoCryptoHelpers.FUSED_STATUS_PLAINTEXT_FRAME
        private const val FUSED_STATUS_HEADER_ERR = VideoCryptoHelpers.FUSED_STATUS_HEADER_ERR
        private const val FUSED_STATUS_CODEC_ERR = VideoCryptoHelpers.FUSED_STATUS_CODEC_ERR
        private const val FUSED_STATUS_NEED_INPUT = VideoCryptoHelpers.FUSED_STATUS_NEED_INPUT

        private const val AVC_MIME = MediaFormat.MIMETYPE_VIDEO_AVC
        private const val HEVC_MIME = MediaFormat.MIMETYPE_VIDEO_HEVC
        private const val TAG = "VideoCryptoBridge"
        private const val COLD_START_BUFFER_WAIT_MS = 75L
        private const val STEADY_BUFFER_WAIT_MS = 25L
        private const val FIRST_FRAME_RENDER_WAIT_MS = 40L
    }

    private class SessionCryptoState(
        val sessionId: Int,
        keyBytes: ByteArray,
    ) {
        val lock = Any()
        val keySpec = SecretKeySpec(keyBytes, "ChaCha20")
        val cipher: Cipher = Cipher.getInstance(CHACHA_ALG)
        var scratchWire = ByteArray(65536)
        var scratchPlain = ByteArray(65536)
        val scratchNonce = ByteArray(CHACHA_NONCE_BYTES)

        fun ensureWireCap(needed: Int): ByteArray {
            if (scratchWire.size < needed) {
                var cap = scratchWire.size.coerceAtLeast(65536)
                while (cap < needed) cap = cap shl 1
                scratchWire = ByteArray(cap)
            }
            return scratchWire
        }

        fun ensurePlainCap(needed: Int): ByteArray {
            if (scratchPlain.size < needed) {
                var cap = scratchPlain.size.coerceAtLeast(65536)
                while (cap < needed) cap = cap shl 1
                scratchPlain = ByteArray(cap)
            }
            return scratchPlain
        }

        fun dispose() {
            synchronized(lock) {
                scratchWire.fill(0)
                scratchPlain.fill(0)
                scratchNonce.fill(0)
            }
        }
    }

    private class DecoderSession(val decoderId: Long) {
        val lock = ReentrantLock()
        val lifecycleLock = ReentrantLock()
        val inputAvailable = lock.newCondition()
        val firstFrameRendered = lock.newCondition()
        val availableInputs = ArrayDeque<Int>(16)

        var codecThread: HandlerThread? = null
        var codecHandler: Handler? = null
        @Volatile var surfaceProducer: TextureRegistry.SurfaceProducer? = null
        @Volatile var surfaceTextureEntry: TextureRegistry.SurfaceTextureEntry? = null
        @Volatile var surfaceTextureSurface: Surface? = null
        @Volatile var mediaCodec: MediaCodec? = null

        fun textureId(): Long? = surfaceProducer?.id() ?: surfaceTextureEntry?.id()
        fun activeSurface(): Surface? =
            surfaceTextureSurface ?: try { surfaceProducer?.surface } catch (_: Throwable) { null }
        var mime: String = AVC_MIME
        var width: Int = 0
        var height: Int = 0
        var desiredSurfaceFps: Float = 60.0f
        var codecGeneration: Int = 0
        @Volatile var hasRenderedFirstFrame: Boolean = false
        @Volatile var codecError: Boolean = false
        val frameSchedulePending = AtomicBoolean(false)

        // Dynamically growing Annex-B NAL scan scratch buffer (capped at 2048)
        val nalScanBuffer = VideoCryptoHelpers.NalScanBuffer()
        val keyframeGate = VideoCryptoHelpers.KeyframeCsdGate()

        fun ensureHandler(): Handler {
            var handler = codecHandler
            if (handler != null) return handler
            val thread = HandlerThread("AinCodec-$decoderId").apply { start() }
            codecThread = thread
            handler = Handler(thread.looper)
            codecHandler = handler
            return handler
        }

        fun quitThread() {
            val thread = codecThread
            codecThread = null
            codecHandler = null
            if (thread != null) {
                try {
                    thread.quitSafely()
                } catch (_: Throwable) {}
            }
        }
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var nativeCryptoCtrlChannel: MethodChannel? = null
    private var nativeCryptoDataChannel: BasicMessageChannel<ByteBuffer?>? = null
    private var videoFusedChannel: BasicMessageChannel<ByteBuffer?>? = null
    private var videoDecoderChannel: MethodChannel? = null

    private val sessionKeys = ConcurrentHashMap<Int, SessionCryptoState>()
    private val decoders = ConcurrentHashMap<Long, DecoderSession>()
    private val nextAutoDecoderId = AtomicLong(1_000_000L)
    @Volatile private var activeDecoderId: Long? = null
    @Volatile private var chachaSupportedCached: Boolean? = null
    @Volatile private var h264SupportedCached: Boolean? = null
    @Volatile private var hevcSupportedCached: Boolean? = null

    private val legacyThreadLocalCipher = ThreadLocal.withInitial {
        if (isChaChaPoly1305Supported()) Cipher.getInstance(CHACHA_ALG) else null
    }

    fun register(messenger: BinaryMessenger) {
        nativeCryptoCtrlChannel = MethodChannel(messenger, NATIVE_CRYPTO_CTRL_CHANNEL).also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "isChaChaSupported" -> result.success(isChaChaPoly1305Supported())
                    "registerSessionKey" -> {
                        val sessionId = call.argument<Number>("sessionId")?.toInt()
                        val key = call.argument<ByteArray>("key")
                        if (sessionId == null || key == null || key.size != CHACHA_KEY_BYTES || !isChaChaPoly1305Supported()) {
                            key?.fill(0)
                            result.success(false)
                        } else {
                            try {
                                val copy = key.copyOf()
                                key.fill(0)
                                val state = SessionCryptoState(sessionId, copy)
                                copy.fill(0)
                                sessionKeys.put(sessionId, state)?.dispose()
                                result.success(true)
                            } catch (_: Throwable) {
                                key.fill(0)
                                result.success(false)
                            }
                        }
                    }
                    "unregisterSessionKey" -> {
                        val sessionId = call.argument<Number>("sessionId")?.toInt()
                        if (sessionId != null) {
                            sessionKeys.remove(sessionId)?.dispose()
                        }
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        val cryptoTaskQueue = messenger.makeBackgroundTaskQueue()
        nativeCryptoDataChannel = BasicMessageChannel(
            messenger,
            NATIVE_CRYPTO_DATA_CHANNEL,
            BinaryCodec.INSTANCE,
            cryptoTaskQueue,
        ).also { ch ->
            ch.setMessageHandler { message, reply ->
                reply.reply(handleLegacyChaChaDecrypt(message))
            }
        }

        videoFusedChannel = BasicMessageChannel(
            messenger,
            VIDEO_FUSED_CHANNEL,
            BinaryCodec.INSTANCE,
            cryptoTaskQueue,
        ).also { ch ->
            ch.setMessageHandler { message, reply ->
                reply.reply(handleFusedDecryptAndDecode(message))
            }
        }

        val decoderTaskQueue = messenger.makeBackgroundTaskQueue()
        videoDecoderChannel = MethodChannel(
            messenger,
            VIDEO_DECODER_CHANNEL,
            StandardMethodCodec.INSTANCE,
            decoderTaskQueue,
        ).also { ch ->
            ch.setMethodCallHandler { call, result ->
                val reqDecoderId = call.argument<Number>("decoderId")?.toLong()
                when (call.method) {
                    "isSupported" -> {
                        val mime = call.argument<String>("mime") ?: AVC_MIME
                        result.success(isHardwareVideoSupported(mime))
                    }
                    "isHevcSupported" -> result.success(isHardwareVideoSupported(HEVC_MIME))
                    "getDecoderInfo" -> {
                        val mime = normalizeMime(call.argument<String>("mime"))
                        val hwName = findHardwareCodecName(mime)
                        val selected = hwName ?: findPlatformVideoDecoderName(mime)
                        result.success(mapOf(
                            "mime" to mime,
                            "codecName" to selected,
                            "isHardware" to (hwName != null),
                            "supported" to (selected != null),
                        ))
                    }
                    "createDecoder" -> {
                        val width = call.argument<Int>("width") ?: 0
                        val height = call.argument<Int>("height") ?: 0
                        val fps = call.argument<Number>("fps")?.toFloat() ?: 60.0f
                        val mime = normalizeMime(call.argument<String>("mime"))
                        if (width <= 0 || height <= 0) {
                            result.error("INVALID_ARGS", "Invalid decoder dimensions", null)
                        } else {
                            try {
                                val resolvedId = reqDecoderId ?: nextAutoDecoderId.incrementAndGet()
                                val texId = createOrResizeDecoder(resolvedId, width, height, fps, mime)
                                if (texId != null) {
                                    activeDecoderId = resolvedId
                                    result.success(texId)
                                } else {
                                    result.error("DECODER_INIT_FAILED", "Unable to start MediaCodec decoder ($mime)", null)
                                }
                            } catch (e: Exception) {
                                result.error("DECODER_INIT_FAILED", e.message, null)
                            }
                        }
                    }
                    "feedAnnexB" -> {
                        val bytes = call.argument<ByteArray>("bytes")
                        val ptsUs = call.argument<Number>("ptsUs")?.toLong() ?: 0L
                        val isKeyframe = call.argument<Boolean>("isKeyframe") ?: false
                        val width = call.argument<Int>("width")
                        val height = call.argument<Int>("height")
                        val mime = normalizeMime(call.argument<String>("mime"))
                        val targetId = reqDecoderId ?: activeDecoderId
                        if (bytes == null || bytes.isEmpty() || targetId == null) {
                            result.success(mapOf("ok" to false, "rendered" to false))
                        } else {
                            result.success(feedAnnexB(targetId, bytes, 0, bytes.size, ptsUs, isKeyframe, width, height, mime))
                        }
                    }
                    "setFrameRate" -> {
                        val fps = call.argument<Number>("fps")?.toFloat() ?: 60.0f
                        val targetId = reqDecoderId ?: activeDecoderId
                        if (targetId != null) {
                            updateDecoderFrameRate(targetId, fps)
                        }
                        result.success(true)
                    }
                    "releaseDecoder" -> {
                        val targetId = reqDecoderId ?: activeDecoderId
                        if (targetId != null) {
                            releaseDecoder(targetId)
                        }
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    fun dispose() {
        releaseAllDecoders()
        for (state in sessionKeys.values) {
            state.dispose()
        }
        sessionKeys.clear()

        videoDecoderChannel?.setMethodCallHandler(null)
        videoDecoderChannel = null
        videoFusedChannel?.setMessageHandler(null)
        videoFusedChannel = null
        nativeCryptoDataChannel?.setMessageHandler(null)
        nativeCryptoDataChannel = null
        nativeCryptoCtrlChannel?.setMethodCallHandler(null)
        nativeCryptoCtrlChannel = null
        try {
            legacyThreadLocalCipher.remove()
        } catch (_: Throwable) {}
    }

    // =========================================================================
    // CRYPTO SUPPORT & LEGACY DECRYPT BRIDGE
    // =========================================================================

    private fun isChaChaPoly1305Supported(): Boolean {
        chachaSupportedCached?.let { return it }
        val ok = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            try {
                Cipher.getInstance(CHACHA_ALG)
                true
            } catch (_: Throwable) {
                false
            }
        } else {
            false
        }
        chachaSupportedCached = ok
        return ok
    }

    private fun makeStatusReply(status: Byte): ByteBuffer {
        val out = ByteBuffer.allocateDirect(1)
        out.put(status)
        out.flip()
        return out
    }

    private fun makeFusedMetaReply(
        status: Int,
        codecId: Int = 0,
        flags: Int = 0,
        rendered: Boolean = false,
        needKeyframe: Boolean = false,
        outerFlags: Int = 0,
        width: Int = 0,
        height: Int = 0,
        textureId: Int = -1,
        elapsedUs: Int = 0,
        mediaBytes: Int = 0,
        includeMediaBytes: Boolean = false,
        payload: ByteArray? = null,
        payloadOffset: Int = 0,
        payloadLength: Int = 0,
    ): ByteBuffer {
        val header = VideoCryptoHelpers.encodeFusedHeader(
            status = status,
            codecId = codecId,
            frameFlags = flags,
            rendered = rendered,
            needKeyframe = needKeyframe,
            outerFlags = outerFlags,
            width = width,
            height = height,
            textureId = textureId,
            elapsedUs = elapsedUs,
            mediaBytes = mediaBytes,
            includeMediaBytes = includeMediaBytes,
        )
        val extraLen = if (payload != null && payloadLength > 0) payloadLength else 0
        val out = ByteBuffer.allocateDirect(header.size + extraLen)
        out.put(header)
        if (payload != null && payloadLength > 0) {
            out.put(payload, payloadOffset, payloadLength)
        }
        out.flip()
        return out
    }

    private fun handleLegacyChaChaDecrypt(message: ByteBuffer?): ByteBuffer {
        if (!isChaChaPoly1305Supported() || message == null) {
            return makeStatusReply(2)
        }
        val total = message.remaining()
        val minPacketLen = CST_HEADER_BYTES + CHACHA_NONCE_BYTES + CHACHA_TAG_BYTES
        if (total < CHACHA_KEY_BYTES + minPacketLen) {
            return makeStatusReply(2)
        }

        val cipher = legacyThreadLocalCipher.get() ?: return makeStatusReply(2)
        val keyBytes = ByteArray(CHACHA_KEY_BYTES)
        val wireBytes = ByteArray(total - CHACHA_KEY_BYTES)
        message.get(keyBytes)
        message.get(wireBytes)

        try {
            if (wireBytes[0] != 0xC5.toByte() || wireBytes[1] != 0x71.toByte()) {
                return makeStatusReply(2)
            }
            if (!VideoCryptoHelpers.hasZeroEpoch(wireBytes, CST_HEADER_BYTES)) {
                return makeStatusReply(2)
            }
            val nonceBytes = ByteArray(CHACHA_NONCE_BYTES)
            System.arraycopy(wireBytes, CST_HEADER_BYTES, nonceBytes, 0, CHACHA_NONCE_BYTES)
            cipher.init(
                Cipher.DECRYPT_MODE,
                SecretKeySpec(keyBytes, "ChaCha20"),
                IvParameterSpec(nonceBytes),
            )
            cipher.updateAAD(wireBytes, 0, CST_HEADER_BYTES)
            val plain = cipher.doFinal(
                wireBytes,
                CST_HEADER_BYTES + CHACHA_NONCE_BYTES,
                wireBytes.size - (CST_HEADER_BYTES + CHACHA_NONCE_BYTES),
            )
            val out = ByteBuffer.allocateDirect(1 + plain.size)
            out.put(0.toByte())
            out.put(plain)
            out.flip()
            return out
        } catch (_: AEADBadTagException) {
            return makeStatusReply(1)
        } catch (_: Throwable) {
            return makeStatusReply(2)
        } finally {
            keyBytes.fill(0)
            try {
                legacyThreadLocalCipher.remove()
            } catch (_: Throwable) {}
        }
    }

    // =========================================================================
    // FUSED SINGLE-CALL DECRYPT + PARSE ENVELOPE + ZERO-ALLOC NAL + ASYNC DECODE
    // =========================================================================

    private fun readUint16BE(buf: ByteArray, off: Int): Int =
        ((buf[off].toInt() and 0xFF) shl 8) or (buf[off + 1].toInt() and 0xFF)

    private fun readUint32BE(buf: ByteArray, off: Int): Int =
        ((buf[off].toInt() and 0xFF) shl 24) or
            ((buf[off + 1].toInt() and 0xFF) shl 16) or
            ((buf[off + 2].toInt() and 0xFF) shl 8) or
            (buf[off + 3].toInt() and 0xFF)

    private fun readUint64BE(buf: ByteArray, off: Int): Long =
        ((buf[off].toLong() and 0xFFL) shl 56) or
            ((buf[off + 1].toLong() and 0xFFL) shl 48) or
            ((buf[off + 2].toLong() and 0xFFL) shl 40) or
            ((buf[off + 3].toLong() and 0xFFL) shl 32) or
            ((buf[off + 4].toLong() and 0xFFL) shl 24) or
            ((buf[off + 5].toLong() and 0xFFL) shl 16) or
            ((buf[off + 6].toLong() and 0xFFL) shl 8) or
            (buf[off + 7].toLong() and 0xFFL)

    private fun handleFusedDecryptAndDecode(message: ByteBuffer?): ByteBuffer {
        if (!isChaChaPoly1305Supported() || message == null) {
            return makeFusedMetaReply(FUSED_STATUS_FALLBACK)
        }
        val t0 = System.nanoTime()
        val total = message.remaining()
        val prefixLen = 12 // 4B sessionId + 8B decoderId
        val minPacketLen = CST_HEADER_BYTES + CHACHA_NONCE_BYTES + CHACHA_TAG_BYTES
        if (total < prefixLen + minPacketLen) {
            return makeFusedMetaReply(FUSED_STATUS_HEADER_ERR)
        }

        val sessionId = message.getInt()
        val decoderId = message.getLong()
        val wireLen = total - prefixLen
        if (wireLen > MAX_PACKET_BYTES) {
            return makeFusedMetaReply(FUSED_STATUS_HEADER_ERR)
        }

        val cryptoState = sessionKeys[sessionId]
            ?: return makeFusedMetaReply(FUSED_STATUS_FALLBACK)

        synchronized(cryptoState.lock) {
            val wireBuf = cryptoState.ensureWireCap(wireLen)
            message.get(wireBuf, 0, wireLen)

            // Validate 12-byte outer CST header
            if (wireBuf[0] != 0xC5.toByte() || wireBuf[1] != 0x71.toByte()) {
                return makeFusedMetaReply(FUSED_STATUS_HEADER_ERR)
            }
            val opcode = wireBuf[2].toInt() and 0xFF
            val outerFlags = wireBuf[3].toInt() and 0xFF
            val payloadLen = readUint32BE(wireBuf, 8)
            if (opcode != OPCODE_FRAME ||
                (outerFlags and FLAG_ENCRYPTED) == 0 ||
                payloadLen != wireLen - CST_HEADER_BYTES ||
                payloadLen < CHACHA_NONCE_BYTES + CHACHA_TAG_BYTES
            ) {
                return makeFusedMetaReply(FUSED_STATUS_HEADER_ERR, outerFlags = outerFlags)
            }

            // Validate epoch == 0 (first 4 bytes of 12B nonce)
            if (!VideoCryptoHelpers.hasZeroEpoch(wireBuf, CST_HEADER_BYTES)) {
                return makeFusedMetaReply(FUSED_STATUS_HEADER_ERR, outerFlags = outerFlags)
            }

            System.arraycopy(wireBuf, CST_HEADER_BYTES, cryptoState.scratchNonce, 0, CHACHA_NONCE_BYTES)

            val ctOffset = CST_HEADER_BYTES + CHACHA_NONCE_BYTES
            val ctLen = wireLen - ctOffset
            val maxPlainNeeded = (ctLen - CHACHA_TAG_BYTES).coerceAtLeast(0)
            val plainBuf = cryptoState.ensurePlainCap(maxPlainNeeded)

            val plainLen: Int
            try {
                cryptoState.cipher.init(
                    Cipher.DECRYPT_MODE,
                    cryptoState.keySpec,
                    IvParameterSpec(cryptoState.scratchNonce),
                )
                cryptoState.cipher.updateAAD(wireBuf, 0, CST_HEADER_BYTES)
                plainLen = cryptoState.cipher.doFinal(wireBuf, ctOffset, ctLen, plainBuf, 0)
            } catch (_: AEADBadTagException) {
                return makeFusedMetaReply(FUSED_STATUS_AEAD_FAIL, outerFlags = outerFlags)
            } catch (_: Throwable) {
                return makeFusedMetaReply(FUSED_STATUS_FALLBACK, outerFlags = outerFlags)
            }

            val elapsedDecryptUs = ((System.nanoTime() - t0) / 1000L).toInt().coerceAtLeast(0)

            // Fragmented frames return decrypted fragment to Dart PacketReassembler
            if ((outerFlags and FLAG_IS_FRAGMENTED) != 0) {
                return makeFusedMetaReply(
                    status = FUSED_STATUS_FRAGMENTED_PLAINTEXT,
                    outerFlags = outerFlags,
                    elapsedUs = elapsedDecryptUs,
                    payload = plainBuf,
                    payloadOffset = 0,
                    payloadLength = plainLen,
                )
            }

            // Legacy non-envelope frame
            if ((outerFlags and FLAG_FRAME_META) == 0) {
                return makeFusedMetaReply(
                    status = FUSED_STATUS_PLAINTEXT_FRAME,
                    codecId = CODEC_JPEG,
                    outerFlags = outerFlags,
                    elapsedUs = elapsedDecryptUs,
                    payload = plainBuf,
                    payloadOffset = 0,
                    payloadLength = plainLen,
                )
            }

            if (plainLen < FRAME_ENVELOPE_BYTES) {
                return makeFusedMetaReply(FUSED_STATUS_HEADER_ERR, outerFlags = outerFlags)
            }

            // Parse 18-byte Protocol v2/v3 FrameEnvelope (!BBHHQHBB)
            val b0 = plainBuf[0].toInt() and 0xFF
            val envVer = (b0 ushr 4) and 0x0F
            val codecId = b0 and 0x0F
            val frameFlags = plainBuf[1].toInt() and 0xFF
            val width = readUint16BE(plainBuf, 2)
            val height = readUint16BE(plainBuf, 4)
            val captureTsUs = readUint64BE(plainBuf, 6)
            if (envVer != 1 || width <= 0 || height <= 0) {
                return makeFusedMetaReply(FUSED_STATUS_HEADER_ERR, outerFlags = outerFlags)
            }

            val isDirtyRects = (frameFlags and ENV_FLAG_DIRTY_RECTS) != 0
            val isVideoCodec = (codecId == CODEC_H264 || codecId == CODEC_HEVC) && !isDirtyRects

            if (isVideoCodec && decoderId > 0L) {
                val mime = if (codecId == CODEC_HEVC) HEVC_MIME else AVC_MIME
                val mediaOffset = FRAME_ENVELOPE_BYTES
                val mediaLen = plainLen - FRAME_ENVELOPE_BYTES
                if (mediaLen <= 0) {
                    return makeFusedMetaReply(
                        status = FUSED_STATUS_HEADER_ERR,
                        codecId = codecId,
                        flags = frameFlags,
                        outerFlags = outerFlags,
                        width = width,
                        height = height,
                    )
                }
                val isKeyframe = (frameFlags and ENV_FLAG_KEYFRAME) != 0
                val ptsUs = if (captureTsUs > 0L) captureTsUs else (System.nanoTime() / 1000L)
                val feed = feedAnnexBInternal(
                    decoderId = decoderId,
                    bytes = plainBuf,
                    offset = mediaOffset,
                    length = mediaLen,
                    ptsUs = ptsUs,
                    isKeyframe = isKeyframe,
                    width = width,
                    height = height,
                    mime = mime,
                )
                val totalElapsedUs = ((System.nanoTime() - t0) / 1000L).toInt().coerceAtLeast(0)
                if (feed.needInput) {
                    return makeFusedMetaReply(
                        status = FUSED_STATUS_NEED_INPUT,
                        codecId = codecId,
                        flags = frameFlags,
                        rendered = feed.rendered,
                        needKeyframe = feed.needKeyframe,
                        outerFlags = outerFlags,
                        width = width,
                        height = height,
                        textureId = feed.textureId?.toInt() ?: -1,
                        elapsedUs = totalElapsedUs,
                        mediaBytes = mediaLen,
                        includeMediaBytes = true,
                    )
                }
                if (!feed.ok) {
                    return makeFusedMetaReply(
                        status = FUSED_STATUS_CODEC_ERR,
                        codecId = codecId,
                        flags = frameFlags,
                        rendered = feed.rendered,
                        needKeyframe = feed.needKeyframe,
                        outerFlags = outerFlags,
                        width = width,
                        height = height,
                        textureId = feed.textureId?.toInt() ?: -1,
                        elapsedUs = totalElapsedUs,
                        mediaBytes = mediaLen,
                        includeMediaBytes = true,
                    )
                }
                return makeFusedMetaReply(
                    status = FUSED_STATUS_DECODED_OK,
                    codecId = codecId,
                    flags = frameFlags,
                    rendered = feed.rendered,
                    needKeyframe = feed.needKeyframe,
                    outerFlags = outerFlags,
                    width = width,
                    height = height,
                    textureId = feed.textureId?.toInt() ?: -1,
                    elapsedUs = totalElapsedUs,
                    mediaBytes = mediaLen,
                    includeMediaBytes = true,
                )
            }

            // Still JPEG / WebP / Dirty-Rects or no active hardware video decoder:
            // return 16B metadata + decrypted plaintext in one hop.
            return makeFusedMetaReply(
                status = FUSED_STATUS_PLAINTEXT_FRAME,
                codecId = codecId,
                flags = frameFlags and 0x7F,
                outerFlags = outerFlags,
                width = width,
                height = height,
                elapsedUs = elapsedDecryptUs,
                payload = plainBuf,
                payloadOffset = 0,
                payloadLength = plainLen,
            )
        }
    }

    // =========================================================================
    // MULTI-INSTANCE ASYNC MEDIACODEC (H.264 + HEVC) + SURFACEPRODUCER
    // =========================================================================

    private fun normalizeMime(raw: String?): String = when (raw?.trim()?.lowercase()) {
        "video/hevc", "hevc", "h265", "video/h265" -> HEVC_MIME
        else -> AVC_MIME
    }

    private fun findHardwareCodecName(mime: String): String? {
        val norm = normalizeMime(mime)
        return try {
            val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
            list.codecInfos.firstOrNull { info ->
                if (info.isEncoder) return@firstOrNull false
                if (!info.supportedTypes.any { it.equals(norm, ignoreCase = true) }) {
                    return@firstOrNull false
                }
                val lowerName = info.name.lowercase()
                if (lowerName.startsWith("c2.android.") || lowerName.startsWith("omx.google.")) {
                    return@firstOrNull false
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && !info.isHardwareAccelerated) {
                    return@firstOrNull false
                }
                true
            }?.name
        } catch (_: Throwable) {
            null
        }
    }

    private fun isAndroidEmulator(): Boolean {
        val fp = (Build.FINGERPRINT ?: "").lowercase()
        val model = (Build.MODEL ?: "").lowercase()
        val product = (Build.PRODUCT ?: "").lowercase()
        val hardware = (Build.HARDWARE ?: "").lowercase()
        return fp.startsWith("generic") ||
            fp.contains("emu") ||
            fp.contains("vbox") ||
            model.contains("emulator") ||
            model.contains("android sdk built for") ||
            product.contains("sdk") ||
            product.contains("emulator") ||
            hardware.contains("goldfish") ||
            hardware.contains("ranchu")
    }

    private fun findPlatformVideoDecoderName(mime: String): String? {
        val norm = normalizeMime(mime)
        findHardwareCodecName(norm)?.let { return it }
        if (!isAndroidEmulator() && norm != AVC_MIME) {
            return null
        }
        return try {
            val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
            val candidates = list.codecInfos.filter { info ->
                !info.isEncoder && info.supportedTypes.any { it.equals(norm, ignoreCase = true) }
            }
            // Prefer goldfish/hw-bridge codecs on emulators before pure SW c2.android.*
            candidates.firstOrNull { info ->
                val n = info.name.lowercase()
                n.contains("goldfish") || n.contains("ranchu")
            }?.name ?: if (isAndroidEmulator()) {
                candidates.firstOrNull()?.name
            } else {
                // On rare real devices without HW AVC, allow c2.android.avc.decoder for H.264.
                candidates.firstOrNull { it.name.lowercase().contains("avc") }?.name
            }
        } catch (_: Throwable) {
            null
        }
    }

    private fun isHardwareVideoSupported(mime: String): Boolean {
        val norm = normalizeMime(mime)
        if (norm == AVC_MIME) h264SupportedCached?.let { return it }
        if (norm == HEVC_MIME) hevcSupportedCached?.let { return it }

        val ok = findHardwareCodecName(norm) != null ||
            (isAndroidEmulator() && findPlatformVideoDecoderName(norm) != null)
        if (norm == AVC_MIME) h264SupportedCached = ok
        if (norm == HEVC_MIME) hevcSupportedCached = ok
        return ok
    }

    private fun codecSupportsLowLatency(codec: MediaCodec, mime: String): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return false
        return try {
            val caps = codec.codecInfo.getCapabilitiesForType(mime)
            caps.isFeatureSupported(android.media.MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)
        } catch (_: Throwable) {
            false
        }
    }

    private fun <T> runOnMainThreadSync(timeoutMs: Long = 2000L, block: () -> T): T? {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            return block()
        }
        val latch = CountDownLatch(1)
        val resRef = AtomicReference<T?>(null)
        val errRef = AtomicReference<Throwable?>(null)
        mainHandler.post {
            try {
                resRef.set(block())
            } catch (t: Throwable) {
                errRef.set(t)
            } finally {
                latch.countDown()
            }
        }
        val completed = try {
            latch.await(timeoutMs, TimeUnit.MILLISECONDS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            false
        }
        errRef.get()?.let { throw it }
        return if (completed) resRef.get() else null
    }

    private fun applySurfaceFrameRate(surface: Surface?, fps: Float) {
        if (surface == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        try {
            if (fps > 0.0f) {
                surface.setFrameRate(fps, Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE)
            }
        } catch (_: Throwable) {}
    }

    private fun updateDecoderFrameRate(decoderId: Long, fps: Float) {
        val session = decoders[decoderId] ?: return
        val clamped = fps.coerceIn(5.0f, 120.0f)
        session.lock.withLock {
            session.desiredSurfaceFps = clamped
        }
        mainHandler.post {
            val surface = session.activeSurface()
            applySurfaceFrameRate(surface, clamped)
        }
    }

    private fun releaseSurfaceResourcesSafely(
        prod: TextureRegistry.SurfaceProducer?,
        stEntry: TextureRegistry.SurfaceTextureEntry?,
        stSurface: Surface?,
    ) {
        if (prod == null && stEntry == null && stSurface == null) return
        val task = {
            try { stSurface?.release() } catch (_: Throwable) {}
            try { stEntry?.release() } catch (_: Throwable) {}
            try {
                prod?.setCallback(null)
                prod?.release()
            } catch (_: Throwable) {}
        }
        val released = runOnMainThreadSync(timeoutMs = 1000L) { task() }
        if (released == null && Looper.myLooper() != Looper.getMainLooper()) {
            mainHandler.post { task() }
        }
    }

    private data class CreatedSurfaceTarget(
        val producer: TextureRegistry.SurfaceProducer?,
        val stEntry: TextureRegistry.SurfaceTextureEntry?,
        val surface: Surface,
        val textureId: Long,
        val isSurfaceTexture: Boolean,
    )

    private fun createOrResizeDecoder(
        decoderId: Long,
        width: Int,
        height: Int,
        fps: Float,
        mime: String = AVC_MIME,
    ): Long? {
        val normMime = normalizeMime(mime)
        val clampedFps = fps.coerceIn(5.0f, 120.0f)
        val session = decoders.computeIfAbsent(decoderId) { DecoderSession(it) }
        val useSurfaceTexture = isAndroidEmulator()

        // Serialize create/resize across videoDecoderChannel and videoFusedChannel
        // so duplicate surfaces can never race and leak.
        session.lifecycleLock.withLock {
            var existingProd: TextureRegistry.SurfaceProducer? = null
            var existingStEntry: TextureRegistry.SurfaceTextureEntry? = null
            var existingStSurface: Surface? = null
            var fastPathId: Long? = null
            session.lock.withLock {
                session.desiredSurfaceFps = clampedFps
                val existingTexId = session.textureId()
                if (session.mediaCodec != null &&
                    existingTexId != null &&
                    !session.codecError &&
                    session.width == width &&
                    session.height == height &&
                    session.mime == normMime
                ) {
                    fastPathId = existingTexId
                } else {
                    stopCodecOnlyLocked(session)
                    existingProd = session.surfaceProducer
                    existingStEntry = session.surfaceTextureEntry
                    existingStSurface = session.surfaceTextureSurface
                }
            }
            if (fastPathId != null) {
                mainHandler.post {
                    applySurfaceFrameRate(session.activeSurface(), clampedFps)
                }
                return fastPathId
            }

            val createdNewTarget = existingProd == null && existingStEntry == null
            val target: CreatedSurfaceTarget? = runOnMainThreadSync {
                if (useSurfaceTexture) {
                    val entry = existingStEntry ?: textureRegistry.createSurfaceTexture()
                    val st = entry.surfaceTexture()
                    st.setDefaultBufferSize(width, height)
                    val surf = existingStSurface ?: Surface(st)
                    applySurfaceFrameRate(surf, clampedFps)
                    CreatedSurfaceTarget(
                        producer = null,
                        stEntry = entry,
                        surface = surf,
                        textureId = entry.id(),
                        isSurfaceTexture = true,
                    )
                } else {
                    var prod = existingProd
                    if (prod == null) {
                        prod = textureRegistry.createSurfaceProducer()
                        prod.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
                            override fun onSurfaceAvailable() {
                                val handler = session.codecHandler
                                val applySurface = {
                                    session.lock.withLock {
                                        val surf = try { session.surfaceProducer?.surface } catch (_: Throwable) { null }
                                        val mc = session.mediaCodec
                                        if (surf != null && mc != null) {
                                            try {
                                                mc.setOutputSurface(surf)
                                                applySurfaceFrameRate(surf, session.desiredSurfaceFps)
                                            } catch (_: Throwable) {}
                                        }
                                    }
                                }
                                if (handler != null) {
                                    handler.post(applySurface)
                                } else {
                                    applySurface()
                                }
                            }

                            override fun onSurfaceCleanup() {
                                val oldCodec: MediaCodec?
                                session.lock.withLock {
                                    session.codecGeneration++
                                    session.availableInputs.clear()
                                    session.codecError = true
                                    session.hasRenderedFirstFrame = false
                                    session.width = 0
                                    session.height = 0
                                    session.keyframeGate.reset()
                                    oldCodec = session.mediaCodec
                                    session.mediaCodec = null
                                    session.inputAvailable.signalAll()
                                }
                                if (oldCodec != null) {
                                    val releaseTask = Runnable {
                                        try { oldCodec.stop() } catch (_: Throwable) {}
                                        try { oldCodec.release() } catch (_: Throwable) {}
                                    }
                                    val handler = session.codecHandler
                                    if (handler != null) {
                                        handler.post(releaseTask)
                                    } else {
                                        Thread(releaseTask, "AinCodecRel-$decoderId").start()
                                    }
                                }
                            }
                        })
                    }
                    prod.setSize(width, height)
                    val surf = prod.surface
                    applySurfaceFrameRate(surf, clampedFps)
                    CreatedSurfaceTarget(
                        producer = prod,
                        stEntry = null,
                        surface = surf,
                        textureId = prod.id(),
                        isSurfaceTexture = false,
                    )
                }
            }
            if (target == null) return null

            val texId = target.textureId
            val surface = target.surface
            val gen: Int
            val codecHandler: Handler
            session.lock.withLock {
                stopCodecOnlyLocked(session)
                gen = ++session.codecGeneration
                codecHandler = session.ensureHandler()
                session.surfaceProducer = target.producer
                session.surfaceTextureEntry = target.stEntry
                session.surfaceTextureSurface = if (target.isSurfaceTexture) surface else null
                session.keyframeGate.reset()
            }

            var codec: MediaCodec? = null
            return try {
                val hwName = findHardwareCodecName(normMime) ?: findPlatformVideoDecoderName(normMime)
                codec = if (hwName != null) {
                    try {
                        MediaCodec.createByCodecName(hwName)
                    } catch (_: Throwable) {
                        MediaCodec.createDecoderByType(normMime)
                    }
                } else {
                    MediaCodec.createDecoderByType(normMime)
                }
                val selectedName = try { codec.name } catch (_: Throwable) { hwName ?: normMime }

                val lowLatencySupported = codecSupportsLowLatency(codec, normMime)

                val callback = object : MediaCodec.Callback() {
                    override fun onInputBufferAvailable(mc: MediaCodec, index: Int) {
                        session.lock.withLock {
                            if (session.codecGeneration == gen && session.mediaCodec === mc) {
                                session.availableInputs.addLast(index)
                                session.inputAvailable.signalAll()
                            }
                        }
                    }

                    override fun onOutputBufferAvailable(
                        mc: MediaCodec,
                        index: Int,
                        info: MediaCodec.BufferInfo,
                    ) {
                        val isCodecConfig = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                        val isEos = (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0
                        val render = !isCodecConfig && !isEos
                        try {
                            mc.releaseOutputBuffer(index, render)
                        } catch (_: Throwable) {
                            return
                        }
                        if (render && session.codecGeneration == gen) {
                            var notifyFirstFrame = false
                            var notifyTexId: Long? = null
                            var notifyW = 0
                            var notifyH = 0
                            session.lock.withLock {
                                if (!session.hasRenderedFirstFrame) {
                                    session.hasRenderedFirstFrame = true
                                    notifyFirstFrame = true
                                    notifyTexId = session.textureId()
                                    notifyW = session.width
                                    notifyH = session.height
                                    session.firstFrameRendered.signalAll()
                                }
                            }
                            if (notifyFirstFrame) {
                                Log.i(
                                    TAG,
                                    "First frame rendered decoderId=${session.decoderId} texId=$notifyTexId ${notifyW}x${notifyH}",
                                )
                                mainHandler.post {
                                    try {
                                        session.surfaceProducer?.scheduleFrame()
                                    } catch (_: Throwable) {}
                                    if (notifyTexId != null) {
                                        try {
                                            videoDecoderChannel?.invokeMethod(
                                                "onFirstFrameRendered",
                                                mapOf(
                                                    "decoderId" to session.decoderId,
                                                    "textureId" to notifyTexId,
                                                    "width" to notifyW,
                                                    "height" to notifyH,
                                                ),
                                            )
                                        } catch (_: Throwable) {}
                                    }
                                }
                            }
                        }
                    }

                    override fun onError(mc: MediaCodec, e: MediaCodec.CodecException) {
                        Log.w(TAG, "MediaCodec error: ${e.diagnosticInfo}")
                        session.lock.withLock {
                            if (session.codecGeneration == gen && session.mediaCodec === mc) {
                                session.codecError = true
                                session.inputAvailable.signalAll()
                            }
                        }
                    }

                    override fun onOutputFormatChanged(mc: MediaCodec, newFmt: MediaFormat) {
                        if (session.codecGeneration != gen) return
                        val hasCrop = newFmt.containsKey("crop-right") && newFmt.containsKey("crop-left") &&
                            newFmt.containsKey("crop-bottom") && newFmt.containsKey("crop-top")
                        val w = if (hasCrop) {
                            newFmt.getInteger("crop-right") - newFmt.getInteger("crop-left") + 1
                        } else if (newFmt.containsKey(MediaFormat.KEY_WIDTH)) {
                            newFmt.getInteger(MediaFormat.KEY_WIDTH)
                        } else {
                            width
                        }
                        val h = if (hasCrop) {
                            newFmt.getInteger("crop-bottom") - newFmt.getInteger("crop-top") + 1
                        } else if (newFmt.containsKey(MediaFormat.KEY_HEIGHT)) {
                            newFmt.getInteger(MediaFormat.KEY_HEIGHT)
                        } else {
                            height
                        }
                        if (w <= 0 || h <= 0) return

                        val stEntry = session.surfaceTextureEntry
                        if (stEntry != null) {
                            var sizeChanged = false
                            session.lock.withLock {
                                if (session.codecGeneration == gen && (session.width != w || session.height != h)) {
                                    session.width = w
                                    session.height = h
                                    sizeChanged = true
                                }
                            }
                            if (sizeChanged) {
                                mainHandler.post {
                                    try {
                                        stEntry.surfaceTexture().setDefaultBufferSize(w, h)
                                    } catch (_: Throwable) {}
                                }
                            }
                            return
                        }

                        val prod = session.surfaceProducer ?: return
                        mainHandler.post {
                            if (session.codecGeneration != gen) return@post
                            if (prod.width == w && prod.height == h) return@post
                            try {
                                prod.setSize(w, h)
                                val newSurf = prod.surface
                                applySurfaceFrameRate(newSurf, session.desiredSurfaceFps)
                                val rebind = {
                                    session.lock.withLock {
                                        if (session.codecGeneration == gen && session.mediaCodec === mc) {
                                            try {
                                                mc.setOutputSurface(newSurf)
                                                session.width = w
                                                session.height = h
                                            } catch (t: Throwable) {
                                                Log.w(TAG, "Failed to rebind resized SurfaceProducer surface: ${t.message}")
                                            }
                                        }
                                    }
                                }
                                val hnd = session.codecHandler
                                if (hnd != null) {
                                    hnd.post(rebind)
                                } else {
                                    rebind()
                                }
                            } catch (t: Throwable) {
                                Log.w(TAG, "SurfaceProducer resize failed: ${t.message}")
                            }
                        }
                    }
                }

                // Publish codec reference BEFORE start() so async callbacks match gen & mediaCodec.
                codec.setCallback(callback, codecHandler)
                val configuredFormat = MediaFormat.createVideoFormat(normMime, width, height)
                if (lowLatencySupported && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    configuredFormat.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                }
                try {
                    codec.configure(configuredFormat, surface, null, 0)
                } catch (ce: MediaCodec.CodecException) {
                    if (lowLatencySupported && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        val retryFormat = MediaFormat.createVideoFormat(normMime, width, height)
                        codec.configure(retryFormat, surface, null, 0)
                    } else {
                        throw ce
                    }
                }

                session.lock.withLock {
                    if (session.codecGeneration != gen) {
                        try { codec.release() } catch (_: Throwable) {}
                        return null
                    }
                    session.mediaCodec = codec
                    session.mime = normMime
                    session.width = width
                    session.height = height
                    session.hasRenderedFirstFrame = false
                    session.codecError = false
                    session.availableInputs.clear()
                }
                codec.start()
                Log.i(
                    TAG,
                    "Started $selectedName ($normMime) ${width}x${height} texId=$texId via ${if (target.isSurfaceTexture) "SurfaceTexture" else "SurfaceProducer"}",
                )
                texId
            } catch (t: Throwable) {
                Log.w(TAG, "Decoder init failed ($normMime ${width}x${height}): ${t.message}")
                session.lock.withLock {
                    if (session.mediaCodec === codec) {
                        session.mediaCodec = null
                        session.width = 0
                        session.height = 0
                    }
                }
                try { codec?.release() } catch (_: Throwable) {}
                if (createdNewTarget) {
                    session.lock.withLock {
                        if (target.producer != null && session.surfaceProducer === target.producer) {
                            session.surfaceProducer = null
                        }
                        if (target.stEntry != null && session.surfaceTextureEntry === target.stEntry) {
                            session.surfaceTextureEntry = null
                            session.surfaceTextureSurface = null
                        }
                    }
                    mainHandler.post {
                        try {
                            if (target.isSurfaceTexture) {
                                target.surface.release()
                                target.stEntry?.release()
                            } else {
                                target.producer?.setCallback(null)
                                target.producer?.release()
                            }
                        } catch (_: Throwable) {}
                    }
                }
                null
            }
        }
    }

    private fun takeInputBufferIndexLocked(session: DecoderSession, timeoutMs: Long): Int {
        if (session.availableInputs.isNotEmpty()) {
            return session.availableInputs.removeFirst()
        }
        var remainingNs = TimeUnit.MILLISECONDS.toNanos(timeoutMs)
        while (session.availableInputs.isEmpty() && !session.codecError && session.mediaCodec != null && remainingNs > 0L) {
            remainingNs = try {
                session.inputAvailable.awaitNanos(remainingNs)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                return -1
            }
        }
        return if (session.availableInputs.isNotEmpty() && !session.codecError) {
            session.availableInputs.removeFirst()
        } else {
            -1
        }
    }

    private data class FeedInternalResult(
        val ok: Boolean,
        val rendered: Boolean,
        val textureId: Long?,
        val needInput: Boolean = false,
        val needKeyframe: Boolean = false,
    )

    private fun feedAnnexB(
        decoderId: Long,
        bytes: ByteArray,
        offset: Int,
        length: Int,
        ptsUs: Long,
        isKeyframe: Boolean,
        width: Int?,
        height: Int?,
        mime: String,
    ): Map<String, Any?> {
        val res = feedAnnexBInternal(decoderId, bytes, offset, length, ptsUs, isKeyframe, width, height, mime)
        return mapOf(
            "ok" to res.ok,
            "rendered" to res.rendered,
            "textureId" to res.textureId,
            "needInput" to res.needInput,
            "needKeyframe" to res.needKeyframe,
        )
    }

    private fun feedAnnexBInternal(
        decoderId: Long,
        bytes: ByteArray,
        offset: Int,
        length: Int,
        ptsUs: Long,
        isKeyframe: Boolean,
        width: Int?,
        height: Int?,
        mime: String,
    ): FeedInternalResult {
        val normMime = normalizeMime(mime)
        val isHevc = normMime == HEVC_MIME
        val session = decoders.computeIfAbsent(decoderId) { DecoderSession(it) }
        val needsInitOrResize = session.lock.withLock {
            (width != null && height != null && width > 0 && height > 0 &&
                (width != session.width || height != session.height)) ||
                session.mediaCodec == null ||
                session.codecError ||
                session.mime != normMime
        }
        if (needsInitOrResize) {
            val targetW = if (width != null && width > 0) width else session.width
            val targetH = if (height != null && height > 0) height else session.height
            if (targetW <= 0 || targetH <= 0) {
                return FeedInternalResult(ok = false, rendered = false, textureId = null, needKeyframe = true)
            }
            createOrResizeDecoder(decoderId, targetW, targetH, session.desiredSurfaceFps, normMime)
                ?: return FeedInternalResult(ok = false, rendered = false, textureId = null)
        }

        session.lock.withLock {
            val codec = session.mediaCodec ?: return FeedInternalResult(false, false, null, needKeyframe = true)
            val texId = session.textureId() ?: return FeedInternalResult(false, false, null, needKeyframe = true)

            val scanBuf = session.nalScanBuffer
            val summary = VideoCryptoHelpers.scanAnnexBNals(scanBuf, bytes, offset, length, isHevc)
            val csdToQueue = session.keyframeGate.updateCsdFromScan(bytes, scanBuf, summary, isHevc)
            val decision = session.keyframeGate.evaluate(summary, isKeyframe, isHevc)

            if (decision == VideoCryptoHelpers.KeyframeCsdGate.GateDecision.DROP_NEED_KEYFRAME) {
                return FeedInternalResult(
                    ok = true,
                    rendered = session.hasRenderedFirstFrame,
                    textureId = texId,
                    needInput = false,
                    needKeyframe = true,
                )
            }

            val waitMs = if (!session.keyframeGate.hasQueuedIdr || !session.hasRenderedFirstFrame) {
                COLD_START_BUFFER_WAIT_MS
            } else {
                STEADY_BUFFER_WAIT_MS
            }

            try {
                val shouldQueueCsd = csdToQueue != null && (
                    decision == VideoCryptoHelpers.KeyframeCsdGate.GateDecision.ALLOW_WITH_CSD ||
                        decision == VideoCryptoHelpers.KeyframeCsdGate.GateDecision.CACHE_CSD_ONLY
                    )
                if (shouldQueueCsd) {
                    val csdIdx = takeInputBufferIndexLocked(session, waitMs)
                    if (csdIdx < 0) {
                        return FeedInternalResult(
                            ok = false,
                            rendered = session.hasRenderedFirstFrame,
                            textureId = texId,
                            needInput = true,
                            needKeyframe = !session.keyframeGate.hasQueuedIdr,
                        )
                    }
                    val csdBuf = codec.getInputBuffer(csdIdx)
                    if (csdBuf == null) {
                        session.availableInputs.addFirst(csdIdx)
                        return FeedInternalResult(
                            ok = false,
                            rendered = session.hasRenderedFirstFrame,
                            textureId = texId,
                            needInput = true,
                            needKeyframe = !session.keyframeGate.hasQueuedIdr,
                        )
                    }
                    csdBuf.clear()
                    val csdBytes = csdToQueue!!
                    if (csdBytes.size > csdBuf.remaining()) {
                        session.availableInputs.addFirst(csdIdx)
                        return FeedInternalResult(
                            ok = false,
                            rendered = session.hasRenderedFirstFrame,
                            textureId = texId,
                            needKeyframe = true,
                        )
                    }
                    csdBuf.put(csdBytes)
                    codec.queueInputBuffer(
                        csdIdx,
                        0,
                        csdBytes.size,
                        0L,
                        MediaCodec.BUFFER_FLAG_CODEC_CONFIG,
                    )
                    session.keyframeGate.markCsdQueued()
                }

                if (decision == VideoCryptoHelpers.KeyframeCsdGate.GateDecision.CACHE_CSD_ONLY) {
                    return FeedInternalResult(
                        ok = true,
                        rendered = session.hasRenderedFirstFrame,
                        textureId = texId,
                        needKeyframe = !session.keyframeGate.hasQueuedIdr,
                    )
                }

                if (summary.hasSlice || summary.nalCount == 0) {
                    val inputIdx = takeInputBufferIndexLocked(session, waitMs)
                    if (inputIdx < 0) {
                        return FeedInternalResult(
                            ok = false,
                            rendered = session.hasRenderedFirstFrame,
                            textureId = texId,
                            needInput = true,
                            needKeyframe = !session.keyframeGate.hasQueuedIdr,
                        )
                    }
                    val inputBuf = codec.getInputBuffer(inputIdx)
                    if (inputBuf == null) {
                        session.availableInputs.addFirst(inputIdx)
                        return FeedInternalResult(
                            ok = false,
                            rendered = session.hasRenderedFirstFrame,
                            textureId = texId,
                            needInput = true,
                            needKeyframe = !session.keyframeGate.hasQueuedIdr,
                        )
                    }
                    inputBuf.clear()

                    var written = 0
                    if (summary.nalCount > 0 && summary.hasSlice) {
                        for (k in 0 until scanBuf.count) {
                            if (scanBuf.isCsd[k]) continue
                            val nl = scanBuf.lengths[k]
                            if (4 + nl > inputBuf.remaining()) {
                                codec.queueInputBuffer(inputIdx, 0, 0, ptsUs, 0)
                                return FeedInternalResult(false, session.hasRenderedFirstFrame, texId, needKeyframe = true)
                            }
                            inputBuf.put(0.toByte())
                            inputBuf.put(0.toByte())
                            inputBuf.put(0.toByte())
                            inputBuf.put(1.toByte())
                            inputBuf.put(bytes, scanBuf.offsets[k], nl)
                            written += 4 + nl
                        }
                    } else {
                        if (length > inputBuf.remaining()) {
                            codec.queueInputBuffer(inputIdx, 0, 0, ptsUs, 0)
                            return FeedInternalResult(false, session.hasRenderedFirstFrame, texId, needKeyframe = true)
                        }
                        inputBuf.put(bytes, offset, length)
                        written = length
                    }

                    val isIdrFrame = summary.hasIdr || isKeyframe
                    val flags = if (isIdrFrame) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                    codec.queueInputBuffer(inputIdx, 0, written, ptsUs, flags)
                    if (isIdrFrame) {
                        session.keyframeGate.markIdrQueued()
                    }
                    // On cold start / static desktop, wait briefly (<=40ms) for MediaCodec
                    // to render Frame #1 so feedAnnexB returns rendered=true immediately.
                    if (!session.hasRenderedFirstFrame && session.keyframeGate.hasQueuedIdr) {
                        var remNs = TimeUnit.MILLISECONDS.toNanos(FIRST_FRAME_RENDER_WAIT_MS)
                        while (!session.hasRenderedFirstFrame &&
                            !session.codecError &&
                            session.mediaCodec != null &&
                            remNs > 0L
                        ) {
                            remNs = try {
                                session.firstFrameRendered.awaitNanos(remNs)
                            } catch (_: InterruptedException) {
                                Thread.currentThread().interrupt()
                                break
                            }
                        }
                    }
                }

                return FeedInternalResult(
                    ok = true,
                    rendered = session.hasRenderedFirstFrame,
                    textureId = texId,
                )
            } catch (_: Throwable) {
                stopCodecOnlyLocked(session)
                return FeedInternalResult(false, false, texId, needKeyframe = true)
            }
        }
    }

    private fun stopCodecOnlyLocked(session: DecoderSession) {
        session.codecGeneration++
        session.availableInputs.clear()
        session.codecError = false
        session.keyframeGate.reset()
        session.inputAvailable.signalAll()
        session.firstFrameRendered.signalAll()
        session.mediaCodec?.let { codec ->
            try { codec.stop() } catch (_: Throwable) {}
            try { codec.release() } catch (_: Throwable) {}
        }
        session.mediaCodec = null
        session.width = 0
        session.height = 0
        session.hasRenderedFirstFrame = false
    }

    private fun releaseDecoder(decoderId: Long) {
        val session = decoders[decoderId] ?: return
        val prod: TextureRegistry.SurfaceProducer?
        val stEntry: TextureRegistry.SurfaceTextureEntry?
        val stSurface: Surface?
        session.lifecycleLock.withLock {
            decoders.remove(decoderId, session)
            if (activeDecoderId == decoderId) {
                activeDecoderId = decoders.keys.firstOrNull()
            }
            session.lock.withLock {
                stopCodecOnlyLocked(session)
                prod = session.surfaceProducer
                session.surfaceProducer = null
                stEntry = session.surfaceTextureEntry
                session.surfaceTextureEntry = null
                stSurface = session.surfaceTextureSurface
                session.surfaceTextureSurface = null
            }
        }
        session.quitThread()
        releaseSurfaceResourcesSafely(prod, stEntry, stSurface)
    }

    private fun releaseAllDecoders() {
        val ids = decoders.keys.toList()
        for (id in ids) {
            releaseDecoder(id)
        }
        activeDecoderId = null
    }
}
