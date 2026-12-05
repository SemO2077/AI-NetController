package com.cst.autonomouslan

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.display.DisplayManager
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.BatteryManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.util.Base64
import android.view.Surface
import android.view.WindowManager
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BasicMessageChannel
import io.flutter.plugin.common.BinaryCodec
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.security.InvalidKeyException
import java.security.KeyStore
import java.security.SecureRandom
import java.security.UnrecoverableKeyException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlin.math.abs

class MainActivity : FlutterFragmentActivity() {
    companion object {
        private const val KEYSTORE_CHANNEL = "com.cst.autonomouslan/keystore"
        private const val DEEPLINK_CHANNEL = "com.cst.autonomouslan/deeplink"
        private const val WIDGET_CHANNEL = "com.cst.autonomouslan/home_widget"
        private const val THERMAL_CHANNEL = "com.cst.autonomouslan/thermal"
        private const val NATIVE_CRYPTO_CTRL_CHANNEL = "com.cst.autonomouslan/native_crypto_ctrl"
        private const val NATIVE_CRYPTO_DATA_CHANNEL = "com.cst.autonomouslan/native_crypto"
        private const val VIDEO_DECODER_CHANNEL = "com.cst.autonomouslan/video_decoder"
        private const val WIDGET_PREFS_NAME = "ai_net_home_widget_prefs"
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val MASTER_KEY_ALIAS = "ai_netcontroller_master_aes_v1"
        private const val PREFS_NAME = "ai_net_keystore_prefs"
        private const val WRAPPED_KEY_PREF = "wrapped_hive_key_v1"
        private const val AES_GCM_TRANSFORMATION = "AES/GCM/NoPadding"
        private const val GCM_TAG_BITS = 128
        private const val GCM_TAG_BYTES = 16
        private const val MIN_IV_BYTES = 12
        private const val MAX_IV_BYTES = 16
        private const val HIVE_KEY_BYTES = 32
        private const val MAX_PAIRING_URI_CHARS = 2048
        private const val MAX_WIDGET_KEY_CHARS = 128
        private const val MAX_WIDGET_STR_CHARS = 4096
        private const val CHACHA_KEY_BYTES = 32
        private const val CST_HEADER_BYTES = 12
        private const val CHACHA_NONCE_BYTES = 12
        private const val CHACHA_TAG_BYTES = 16
        private const val AVC_MIME = MediaFormat.MIMETYPE_VIDEO_AVC
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val keystoreLock = Any()

    private class DecoderSession(
        val decoderId: Long,
        val lock: Any = Any(),
        var surfaceProducer: TextureRegistry.SurfaceProducer? = null,
        var mediaCodec: MediaCodec? = null,
        var width: Int = 0,
        var height: Int = 0,
        var desiredSurfaceFps: Float = 60.0f,
        @Volatile var hasRenderedFirstFrame: Boolean = false,
    )

    private var deeplinkChannel: MethodChannel? = null
    private var keystoreChannel: MethodChannel? = null
    private var widgetChannel: MethodChannel? = null
    private var thermalChannel: EventChannel? = null
    private var nativeCryptoCtrlChannel: MethodChannel? = null
    private var nativeCryptoDataChannel: BasicMessageChannel<ByteBuffer?>? = null
    private var videoDecoderChannel: MethodChannel? = null
    private var updaterChannel: MethodChannel? = null
    private var updaterBridge: ApkUpdaterBridge? = null
    private var pendingInitialUri: String? = null

    // Thermal & battery monitoring state
    @Volatile private var thermalEventSink: EventChannel.EventSink? = null
    private var batteryReceiver: BroadcastReceiver? = null
    private var thermalListenerObj: Any? = null
    @Volatile private var lastThermalStatus: Int = 0
    @Volatile private var lastBatteryPct: Int = 100
    @Volatile private var lastIsCharging: Boolean = false

    // Display refresh-rate listener
    private var displayListener: DisplayManager.DisplayListener? = null

    // Multi-instance Hardware H.264 MediaCodec + Flutter SurfaceProducer registry
    @Volatile private var textureRegistry: TextureRegistry? = null
    private val decoders = ConcurrentHashMap<Long, DecoderSession>()
    private val nextAutoDecoderId = AtomicLong(1_000_000L)
    @Volatile private var activeDecoderId: Long? = null
    @Volatile private var chachaSupportedCached: Boolean? = null
    @Volatile private var h264SupportedCached: Boolean? = null

    private fun extractPairingUri(intent: Intent?): String? {
        val data = intent?.data ?: return null
        if ("ainet".equals(data.scheme, ignoreCase = true) && "pair".equals(data.host, ignoreCase = true)) {
            val raw = data.toString()
            if (raw.length <= MAX_PAIRING_URI_CHARS) {
                return raw
            }
        }
        return null
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        textureRegistry = flutterEngine.renderer
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        deeplinkChannel = MethodChannel(messenger, DEEPLINK_CHANNEL).also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "getInitialUri" -> {
                        val uri = pendingInitialUri
                        pendingInitialUri = null
                        result.success(uri)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        keystoreChannel = MethodChannel(messenger, KEYSTORE_CHANNEL).also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "getOrCreateHiveKey" -> {
                        try {
                            result.success(getOrCreateHiveKey())
                        } catch (e: Exception) {
                            result.error("KEYSTORE_ERROR", "Failed to unlock hardware-backed vault key", null)
                        }
                    }
                    "sealSecret" -> {
                        val plain = call.argument<ByteArray>("plain")
                        if (plain == null) {
                            result.error("INVALID_ARGS", "Missing 'plain' byte array", null)
                        } else {
                            try {
                                result.success(synchronized(keystoreLock) { sealWithKeystore(plain) })
                            } catch (e: Exception) {
                                result.error("KEYSTORE_SEAL_ERROR", "Failed to seal secret", null)
                            } finally {
                                plain.fill(0)
                            }
                        }
                    }
                    "unsealSecret" -> {
                        val blob = call.argument<ByteArray>("blob")
                        if (blob == null || blob.size < 1 + MIN_IV_BYTES + GCM_TAG_BYTES) {
                            result.error("INVALID_ARGS", "Missing or malformed sealed blob", null)
                        } else {
                            try {
                                result.success(synchronized(keystoreLock) { unsealWithKeystore(blob) })
                            } catch (e: Exception) {
                                result.error("KEYSTORE_UNSEAL_ERROR", "Failed to unseal secret", null)
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }
        widgetChannel = MethodChannel(messenger, WIDGET_CHANNEL).also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "setAppGroupId" -> {
                        val groupId = (call.argument<String>("groupId") ?: "").take(MAX_WIDGET_KEY_CHARS)
                        getSharedPreferences(WIDGET_PREFS_NAME, Context.MODE_PRIVATE)
                            .edit()
                            .putString("app_group_id", groupId)
                            .apply()
                        result.success(true)
                    }
                    "saveWidgetData" -> {
                        val id = call.argument<String>("id")
                        if (id.isNullOrEmpty() || id.length > MAX_WIDGET_KEY_CHARS) {
                            result.success(false)
                        } else {
                            val prefs = getSharedPreferences(WIDGET_PREFS_NAME, Context.MODE_PRIVATE)
                            val editor = prefs.edit()
                            val data = call.argument<Any>("data")
                            when (data) {
                                null -> editor.remove(id)
                                is Boolean -> editor.putBoolean(id, data)
                                is Int -> editor.putInt(id, data)
                                is Long -> editor.putLong(id, data)
                                is Float -> editor.putFloat(id, data)
                                is Double -> editor.putFloat(id, data.toFloat())
                                else -> editor.putString(id, data.toString().take(MAX_WIDGET_STR_CHARS))
                            }
                            editor.apply()
                            result.success(true)
                        }
                    }
                    "updateWidget" -> {
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        // 1. Android Thermal + Battery EventChannel
        thermalChannel = EventChannel(messenger, THERMAL_CHANNEL).also { ch ->
            ch.setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    thermalEventSink = events
                    startThermalAndBatteryMonitoring()
                }

                override fun onCancel(arguments: Any?) {
                    stopThermalAndBatteryMonitoring()
                    thermalEventSink = null
                }
            })
        }

        // 2. BoringSSL ChaCha20-Poly1305 Native Crypto Bridge (Background TaskQueue)
        nativeCryptoCtrlChannel = MethodChannel(messenger, NATIVE_CRYPTO_CTRL_CHANNEL).also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "isChaChaSupported" -> result.success(isChaChaPoly1305Supported())
                    else -> result.notImplemented()
                }
            }
        }
        val cryptoTaskQueue = messenger.makeBackgroundTaskQueue()
        nativeCryptoDataChannel = BasicMessageChannel(
            messenger,
            NATIVE_CRYPTO_DATA_CHANNEL,
            BinaryCodec.INSTANCE,
            cryptoTaskQueue
        ).also { ch ->
            ch.setMessageHandler { message, reply ->
                reply.reply(handleNativeChaChaDecrypt(message))
            }
        }

        // 3. Hardware H.264 MediaCodec + Flutter SurfaceProducer Channel (Background TaskQueue)
        val decoderTaskQueue = messenger.makeBackgroundTaskQueue()
        videoDecoderChannel = MethodChannel(
            messenger,
            VIDEO_DECODER_CHANNEL,
            io.flutter.plugin.common.StandardMethodCodec.INSTANCE,
            decoderTaskQueue
        ).also { ch ->
            ch.setMethodCallHandler { call, result ->
                val reqDecoderId = call.argument<Number>("decoderId")?.toLong()
                when (call.method) {
                    "isSupported" -> result.success(isHardwareH264Supported())
                    "createDecoder" -> {
                        val width = call.argument<Int>("width") ?: 0
                        val height = call.argument<Int>("height") ?: 0
                        val fps = (call.argument<Number>("fps")?.toFloat() ?: 60.0f)
                        if (width <= 0 || height <= 0) {
                            result.error("INVALID_ARGS", "Invalid decoder dimensions", null)
                        } else {
                            try {
                                val resolvedId = reqDecoderId ?: nextAutoDecoderId.incrementAndGet()
                                val texId = createOrResizeH264Decoder(resolvedId, width, height, fps)
                                if (texId != null) {
                                    activeDecoderId = resolvedId
                                    result.success(texId)
                                } else {
                                    result.error("DECODER_INIT_FAILED", "Unable to start MediaCodec H.264 decoder", null)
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
                        val targetId = reqDecoderId ?: activeDecoderId
                        if (bytes == null || bytes.isEmpty() || targetId == null) {
                            result.success(mapOf("ok" to false, "rendered" to false))
                        } else {
                            result.success(feedH264AnnexB(targetId, bytes, ptsUs, isKeyframe, width, height))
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
                            releaseH264Decoder(targetId)
                        }
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        // 4. Verified In-App APK Updater Channel
        val bridge = ApkUpdaterBridge(this)
        updaterBridge = bridge
        updaterChannel = MethodChannel(messenger, ApkUpdaterBridge.CHANNEL_NAME).also { ch ->
            ch.setMethodCallHandler(bridge)
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        stopThermalAndBatteryMonitoring()
        thermalChannel?.setStreamHandler(null)
        thermalChannel = null
        thermalEventSink = null

        releaseAllH264Decoders()
        videoDecoderChannel?.setMethodCallHandler(null)
        videoDecoderChannel = null
        textureRegistry = null

        updaterChannel?.setMethodCallHandler(null)
        updaterChannel = null
        updaterBridge?.dispose()
        updaterBridge = null

        nativeCryptoDataChannel?.setMessageHandler(null)
        nativeCryptoDataChannel = null
        nativeCryptoCtrlChannel?.setMethodCallHandler(null)
        nativeCryptoCtrlChannel = null

        deeplinkChannel?.setMethodCallHandler(null)
        deeplinkChannel = null
        keystoreChannel?.setMethodCallHandler(null)
        keystoreChannel = null
        widgetChannel?.setMethodCallHandler(null)
        widgetChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    // =========================================================================
    // THERMAL & BATTERY GOVERNOR BRIDGE
    // =========================================================================

    private fun emitThermalAndBattery() {
        val payload = hashMapOf<String, Any>(
            "thermalStatus" to lastThermalStatus,
            "batteryPct" to lastBatteryPct,
            "isCharging" to lastIsCharging
        )
        mainHandler.post {
            thermalEventSink?.success(payload)
        }
    }

    private fun startThermalAndBatteryMonitoring() {
        stopThermalAndBatteryMonitoring()

        val batteryIntent = ContextCompat.registerReceiver(
            this,
            object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    updateBatteryFromIntent(intent)
                    emitThermalAndBattery()
                }
            }.also { batteryReceiver = it },
            IntentFilter(Intent.ACTION_BATTERY_CHANGED),
            ContextCompat.RECEIVER_NOT_EXPORTED
        )
        updateBatteryFromIntent(batteryIntent)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            try {
                val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
                if (pm != null) {
                    lastThermalStatus = pm.currentThermalStatus
                    val listener = PowerManager.OnThermalStatusChangedListener { status ->
                        lastThermalStatus = status
                        emitThermalAndBattery()
                    }
                    pm.addThermalStatusListener(listener)
                    thermalListenerObj = listener
                }
            } catch (_: Throwable) {}
        }
        emitThermalAndBattery()
    }

    private fun stopThermalAndBatteryMonitoring() {
        batteryReceiver?.let { receiver ->
            try {
                unregisterReceiver(receiver)
            } catch (_: Throwable) {}
        }
        batteryReceiver = null

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && thermalListenerObj != null) {
            try {
                val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
                val listener = thermalListenerObj as? PowerManager.OnThermalStatusChangedListener
                if (pm != null && listener != null) {
                    pm.removeThermalStatusListener(listener)
                }
            } catch (_: Throwable) {}
        }
        thermalListenerObj = null
    }

    private fun updateBatteryFromIntent(intent: Intent?) {
        if (intent == null) return
        val level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
        val scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, -1)
        if (level >= 0 && scale > 0) {
            lastBatteryPct = ((level * 100f) / scale).toInt().coerceIn(0, 100)
        }
        val status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
        lastIsCharging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
            status == BatteryManager.BATTERY_STATUS_FULL
    }

    // =========================================================================
    // NATIVE BORINGSSL CHACHA20-POLY1305 AEAD DECRYPTOR (API 28+)
    // =========================================================================

    private fun isChaChaPoly1305Supported(): Boolean {
        chachaSupportedCached?.let { return it }
        val ok = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            try {
                Cipher.getInstance("ChaCha20-Poly1305")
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

    private fun handleNativeChaChaDecrypt(message: ByteBuffer?): ByteBuffer {
        if (!isChaChaPoly1305Supported() || message == null) {
            return makeStatusReply(2)
        }
        val total = message.remaining()
        val minPacketLen = CST_HEADER_BYTES + CHACHA_NONCE_BYTES + CHACHA_TAG_BYTES
        if (total < CHACHA_KEY_BYTES + minPacketLen) {
            return makeStatusReply(2)
        }

        val keyBytes = ByteArray(CHACHA_KEY_BYTES)
        val wireBytes = ByteArray(total - CHACHA_KEY_BYTES)
        message.get(keyBytes)
        message.get(wireBytes)

        try {
            if (wireBytes[0] != 0xC5.toByte() || wireBytes[1] != 0x71.toByte()) {
                return makeStatusReply(2)
            }
            val nonceBytes = wireBytes.copyOfRange(CST_HEADER_BYTES, CST_HEADER_BYTES + CHACHA_NONCE_BYTES)
            val cipher = Cipher.getInstance("ChaCha20-Poly1305")
            cipher.init(
                Cipher.DECRYPT_MODE,
                SecretKeySpec(keyBytes, "ChaCha20"),
                IvParameterSpec(nonceBytes)
            )
            cipher.updateAAD(wireBytes, 0, CST_HEADER_BYTES)
            val plain = cipher.doFinal(
                wireBytes,
                CST_HEADER_BYTES + CHACHA_NONCE_BYTES,
                wireBytes.size - (CST_HEADER_BYTES + CHACHA_NONCE_BYTES)
            )
            val out = ByteBuffer.allocateDirect(1 + plain.size)
            out.put(0.toByte())
            out.put(plain)
            out.flip()
            return out
        } catch (_: javax.crypto.AEADBadTagException) {
            return makeStatusReply(1)
        } catch (_: Throwable) {
            return makeStatusReply(2)
        } finally {
            keyBytes.fill(0)
        }
    }

    // =========================================================================
    // HARDWARE H.264 MEDIACODEC + FLUTTER SURFACEPRODUCER
    // =========================================================================

    private fun isHardwareH264Supported(): Boolean {
        h264SupportedCached?.let { return it }
        val ok = try {
            val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
            list.codecInfos.any { info ->
                if (info.isEncoder) return@any false
                if (!info.supportedTypes.any { it.equals(AVC_MIME, ignoreCase = true) }) {
                    return@any false
                }
                val lowerName = info.name.lowercase()
                if (lowerName.startsWith("c2.android.") || lowerName.startsWith("omx.google.")) {
                    return@any false
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && !info.isHardwareAccelerated) {
                    return@any false
                }
                true
            }
        } catch (_: Throwable) {
            false
        }
        h264SupportedCached = ok
        return ok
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
        synchronized(session.lock) {
            session.desiredSurfaceFps = clamped
        }
        mainHandler.post {
            val surface = try {
                session.surfaceProducer?.surface
            } catch (_: Throwable) {
                null
            }
            applySurfaceFrameRate(surface, clamped)
        }
    }

    private fun releaseProducerSafely(prod: TextureRegistry.SurfaceProducer?) {
        if (prod == null) return
        val released = runOnMainThreadSync(timeoutMs = 1000L) {
            try {
                prod.setCallback(null)
                prod.release()
            } catch (_: Throwable) {}
        }
        if (released == null && Looper.myLooper() != Looper.getMainLooper()) {
            mainHandler.post {
                try {
                    prod.setCallback(null)
                    prod.release()
                } catch (_: Throwable) {}
            }
        }
    }

    private fun createOrResizeH264Decoder(
        decoderId: Long,
        width: Int,
        height: Int,
        fps: Float
    ): Long? {
        val reg = textureRegistry ?: return null
        val clampedFps = fps.coerceIn(5.0f, 120.0f)
        val session = decoders.computeIfAbsent(decoderId) { DecoderSession(it) }

        var existingProd: TextureRegistry.SurfaceProducer? = null
        var fastPathId: Long? = null
        synchronized(session.lock) {
            session.desiredSurfaceFps = clampedFps
            if (session.mediaCodec != null &&
                session.surfaceProducer != null &&
                session.width == width &&
                session.height == height
            ) {
                fastPathId = session.surfaceProducer!!.id()
            } else {
                stopCodecOnlyLocked(session)
                existingProd = session.surfaceProducer
            }
        }
        if (fastPathId != null) {
            mainHandler.post {
                val s = try { session.surfaceProducer?.surface } catch (_: Throwable) { null }
                applySurfaceFrameRate(s, clampedFps)
            }
            return fastPathId
        }

        val createdNewProducer = existingProd == null
        // CRITICAL: Never hold session.lock while blocking on Main Thread (callbacks also acquire session.lock)
        val surfaceAndId: Triple<TextureRegistry.SurfaceProducer, Surface, Long>? = runOnMainThreadSync {
            var prod = existingProd
            if (prod == null) {
                prod = reg.createSurfaceProducer()
                prod.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
                    override fun onSurfaceAvailable() {
                        synchronized(session.lock) {
                            val surf = try { session.surfaceProducer?.surface } catch (_: Throwable) { null }
                            if (surf != null && session.mediaCodec != null) {
                                try {
                                    session.mediaCodec?.setOutputSurface(surf)
                                    applySurfaceFrameRate(surf, session.desiredSurfaceFps)
                                } catch (_: Throwable) {}
                            }
                        }
                    }

                    override fun onSurfaceCleanup() {
                        synchronized(session.lock) {
                            stopCodecOnlyLocked(session)
                        }
                    }
                })
            }
            prod.setSize(width, height)
            val surf = prod.surface
            applySurfaceFrameRate(surf, clampedFps)
            Triple(prod, surf, prod.id())
        }
        if (surfaceAndId == null) return null

        val (producer, surface, texId) = surfaceAndId
        synchronized(session.lock) {
            stopCodecOnlyLocked(session)
            var codec: MediaCodec? = null
            return try {
                val format = MediaFormat.createVideoFormat(AVC_MIME, width, height)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                }
                codec = MediaCodec.createDecoderByType(AVC_MIME)
                codec.configure(format, surface, null, 0)
                codec.start()

                session.surfaceProducer = producer
                session.mediaCodec = codec
                session.width = width
                session.height = height
                session.hasRenderedFirstFrame = false
                texId
            } catch (_: Throwable) {
                try { codec?.release() } catch (_: Throwable) {}
                if (createdNewProducer) {
                    session.surfaceProducer = null
                    mainHandler.post {
                        try {
                            producer.setCallback(null)
                            producer.release()
                        } catch (_: Throwable) {}
                    }
                }
                null
            }
        }
    }

    private fun extractAnnexBSpsPpsAndSlice(bytes: ByteArray): Pair<ByteArray, ByteArray> {
        val starts = ArrayList<Pair<Int, Int>>()
        var i = 0
        val n = bytes.size
        while (i < n - 2) {
            if (bytes[i].toInt() == 0 && bytes[i + 1].toInt() == 0) {
                if (i + 3 < n && bytes[i + 2].toInt() == 0 && bytes[i + 3].toInt() == 1) {
                    starts.add(i to 4)
                    i += 4
                    continue
                }
                if (bytes[i + 2].toInt() == 1) {
                    starts.add(i to 3)
                    i += 3
                    continue
                }
            }
            i++
        }
        if (starts.isEmpty()) {
            return ByteArray(0) to bytes
        }
        val csdOut = ByteArrayOutputStream()
        val sliceOut = ByteArrayOutputStream()
        val sc4 = byteArrayOf(0, 0, 0, 1)
        for (idx in starts.indices) {
            val (pos, scLen) = starts[idx]
            val end = if (idx + 1 < starts.size) starts[idx + 1].first else n
            val nalStart = pos + scLen
            val nalLen = end - nalStart
            if (nalLen <= 0) continue
            val nalType = bytes[nalStart].toInt() and 0x1F
            val dst = if (nalType == 7 || nalType == 8) csdOut else sliceOut
            dst.write(sc4)
            dst.write(bytes, nalStart, nalLen)
        }
        return csdOut.toByteArray() to sliceOut.toByteArray()
    }

    private fun feedH264AnnexB(
        decoderId: Long,
        bytes: ByteArray,
        ptsUs: Long,
        isKeyframe: Boolean,
        width: Int?,
        height: Int?
    ): Map<String, Any?> {
        val session = decoders[decoderId] ?: return mapOf("ok" to false, "rendered" to false)
        val needsInitOrResize = synchronized(session.lock) {
            (width != null && height != null && width > 0 && height > 0 &&
                (width != session.width || height != session.height)) || session.mediaCodec == null
        }
        if (needsInitOrResize) {
            val targetW = if (width != null && width > 0) width else session.width
            val targetH = if (height != null && height > 0) height else session.height
            if (targetW <= 0 || targetH <= 0) {
                return mapOf("ok" to false, "rendered" to false)
            }
            createOrResizeH264Decoder(decoderId, targetW, targetH, session.desiredSurfaceFps)
                ?: return mapOf("ok" to false, "rendered" to false)
        }

        val (csdBytes, frameBytes) = extractAnnexBSpsPpsAndSlice(bytes)
        var renderedAny = false
        var activeTexId: Long? = null

        synchronized(session.lock) {
            val codec = session.mediaCodec ?: return mapOf("ok" to false, "rendered" to false)
            val prod = session.surfaceProducer ?: return mapOf("ok" to false, "rendered" to false)
            activeTexId = prod.id()

            try {
                if (csdBytes.isNotEmpty()) {
                    val csdIdx = codec.dequeueInputBuffer(10_000)
                    if (csdIdx >= 0) {
                        val csdBuf = codec.getInputBuffer(csdIdx)
                        if (csdBuf != null) {
                            csdBuf.clear()
                            if (csdBytes.size <= csdBuf.remaining()) {
                                csdBuf.put(csdBytes)
                                codec.queueInputBuffer(
                                    csdIdx,
                                    0,
                                    csdBytes.size,
                                    0L,
                                    MediaCodec.BUFFER_FLAG_CODEC_CONFIG
                                )
                            } else {
                                codec.queueInputBuffer(csdIdx, 0, 0, 0L, 0)
                            }
                        }
                    }
                }

                val slicePayload = when {
                    frameBytes.isNotEmpty() -> frameBytes
                    csdBytes.isEmpty() -> bytes
                    else -> null
                }
                if (slicePayload != null) {
                    val inputIdx = codec.dequeueInputBuffer(10_000)
                    if (inputIdx < 0) {
                        return mapOf("ok" to false, "rendered" to false)
                    }
                    val inputBuf = codec.getInputBuffer(inputIdx)
                        ?: return mapOf("ok" to false, "rendered" to false)
                    inputBuf.clear()
                    if (slicePayload.size > inputBuf.remaining()) {
                        codec.queueInputBuffer(inputIdx, 0, 0, ptsUs, 0)
                        return mapOf("ok" to false, "rendered" to false)
                    }
                    inputBuf.put(slicePayload)
                    val flags = if (isKeyframe) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                    codec.queueInputBuffer(inputIdx, 0, slicePayload.size, ptsUs, flags)
                }

                val info = MediaCodec.BufferInfo()
                var loops = 0
                while (loops < 32) {
                    val waitUs = when {
                        loops == 0 && (!session.hasRenderedFirstFrame || isKeyframe) -> 15_000L
                        loops == 0 -> 4_000L
                        !renderedAny && !session.hasRenderedFirstFrame -> 8_000L
                        else -> 0L
                    }
                    loops++
                    val outIdx = codec.dequeueOutputBuffer(info, waitUs)
                    if (outIdx >= 0) {
                        val isCodecConfig = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                        val isEos = (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0
                        // Hardware Surface MediaCodec buffers frequently report info.size == 0
                        val render = !isCodecConfig && !isEos
                        codec.releaseOutputBuffer(outIdx, render)
                        if (render) {
                            renderedAny = true
                            session.hasRenderedFirstFrame = true
                        }
                    } else if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                        val newFmt = codec.outputFormat
                        val hasCrop = newFmt.containsKey("crop-right") && newFmt.containsKey("crop-left") &&
                            newFmt.containsKey("crop-bottom") && newFmt.containsKey("crop-top")
                        val w = if (hasCrop) {
                            newFmt.getInteger("crop-right") - newFmt.getInteger("crop-left") + 1
                        } else if (newFmt.containsKey(MediaFormat.KEY_WIDTH)) {
                            newFmt.getInteger(MediaFormat.KEY_WIDTH)
                        } else {
                            session.width
                        }
                        val h = if (hasCrop) {
                            newFmt.getInteger("crop-bottom") - newFmt.getInteger("crop-top") + 1
                        } else if (newFmt.containsKey(MediaFormat.KEY_HEIGHT)) {
                            newFmt.getInteger(MediaFormat.KEY_HEIGHT)
                        } else {
                            session.height
                        }
                        if (w > 0 && h > 0) {
                            mainHandler.post {
                                try {
                                    session.surfaceProducer?.setSize(w, h)
                                } catch (_: Throwable) {}
                            }
                        }
                    } else if (outIdx == MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED) {
                        continue
                    } else {
                        break
                    }
                }
            } catch (_: Throwable) {
                stopCodecOnlyLocked(session)
                return mapOf("ok" to false, "rendered" to false)
            }
        }

        if (renderedAny) {
            mainHandler.post {
                try {
                    session.surfaceProducer?.scheduleFrame()
                } catch (_: Throwable) {}
            }
        }
        return mapOf(
            "ok" to true,
            "rendered" to renderedAny,
            "textureId" to activeTexId,
        )
    }

    private fun stopCodecOnlyLocked(session: DecoderSession) {
        session.mediaCodec?.let { codec ->
            try {
                codec.stop()
            } catch (_: Throwable) {}
            try {
                codec.release()
            } catch (_: Throwable) {}
        }
        session.mediaCodec = null
        session.width = 0
        session.height = 0
        session.hasRenderedFirstFrame = false
    }

    private fun releaseH264Decoder(decoderId: Long) {
        val session = decoders.remove(decoderId) ?: return
        if (activeDecoderId == decoderId) {
            activeDecoderId = decoders.keys.firstOrNull()
        }
        val prod: TextureRegistry.SurfaceProducer?
        synchronized(session.lock) {
            stopCodecOnlyLocked(session)
            prod = session.surfaceProducer
            session.surfaceProducer = null
        }
        releaseProducerSafely(prod)
    }

    private fun releaseAllH264Decoders() {
        val ids = decoders.keys.toList()
        for (id in ids) {
            releaseH264Decoder(id)
        }
        activeDecoderId = null
    }

    // =========================================================================
    // ANDROID KEYSTORE VAULT
    // =========================================================================

    private fun getOrCreateMasterKey(forceRegenerate: Boolean = false): SecretKey {
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        if (forceRegenerate) {
            try {
                if (keyStore.containsAlias(MASTER_KEY_ALIAS)) {
                    keyStore.deleteEntry(MASTER_KEY_ALIAS)
                }
            } catch (_: Exception) {}
        } else {
            try {
                val existing = keyStore.getKey(MASTER_KEY_ALIAS, null) as? SecretKey
                if (existing != null) return existing
            } catch (_: UnrecoverableKeyException) {
                try {
                    keyStore.deleteEntry(MASTER_KEY_ALIAS)
                } catch (_: Exception) {}
            } catch (_: KeyPermanentlyInvalidatedException) {
                try {
                    keyStore.deleteEntry(MASTER_KEY_ALIAS)
                } catch (_: Exception) {}
            }
        }

        val keyGenerator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
        val spec = KeyGenParameterSpec.Builder(
            MASTER_KEY_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)
            .build()
        keyGenerator.init(spec)
        return keyGenerator.generateKey()
    }

    private fun sealWithKeystore(plain: ByteArray): ByteArray {
        val masterKey = getOrCreateMasterKey()
        val cipher = Cipher.getInstance(AES_GCM_TRANSFORMATION)
        try {
            cipher.init(Cipher.ENCRYPT_MODE, masterKey)
        } catch (_: KeyPermanentlyInvalidatedException) {
            val freshMaster = getOrCreateMasterKey(forceRegenerate = true)
            cipher.init(Cipher.ENCRYPT_MODE, freshMaster)
        } catch (_: UnrecoverableKeyException) {
            val freshMaster = getOrCreateMasterKey(forceRegenerate = true)
            cipher.init(Cipher.ENCRYPT_MODE, freshMaster)
        } catch (_: InvalidKeyException) {
            val freshMaster = getOrCreateMasterKey(forceRegenerate = true)
            cipher.init(Cipher.ENCRYPT_MODE, freshMaster)
        }
        val iv = cipher.iv
        val encrypted = cipher.doFinal(plain)
        val out = ByteArray(1 + iv.size + encrypted.size)
        out[0] = iv.size.toByte()
        System.arraycopy(iv, 0, out, 1, iv.size)
        System.arraycopy(encrypted, 0, out, 1 + iv.size, encrypted.size)
        return out
    }

    private fun unsealWithKeystore(blob: ByteArray): ByteArray {
        if (blob.isEmpty()) {
            throw IllegalArgumentException("Malformed keystore sealed payload")
        }
        val ivLen = blob[0].toInt() and 0xFF
        if (ivLen < MIN_IV_BYTES || ivLen > MAX_IV_BYTES || blob.size < 1 + ivLen + GCM_TAG_BYTES) {
            throw IllegalArgumentException("Malformed keystore sealed payload")
        }
        val iv = blob.copyOfRange(1, 1 + ivLen)
        val ct = blob.copyOfRange(1 + ivLen, blob.size)
        val masterKey = getOrCreateMasterKey()
        val cipher = Cipher.getInstance(AES_GCM_TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, masterKey, GCMParameterSpec(GCM_TAG_BITS, iv))
        return cipher.doFinal(ct)
    }

    private fun getOrCreateHiveKey(): ByteArray {
        synchronized(keystoreLock) {
            val prefs = getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val encoded = prefs.getString(WRAPPED_KEY_PREF, null)
            if (!encoded.isNullOrEmpty()) {
                try {
                    val unwrapped = unsealWithKeystore(Base64.decode(encoded, Base64.NO_WRAP))
                    if (unwrapped.size == HIVE_KEY_BYTES) {
                        return unwrapped
                    }
                    unwrapped.fill(0)
                    // Unexpected unwrapped length without Keystore error: treat as permanent corruption
                    throw AEADBadTagException("Unexpected wrapped Hive key size")
                } catch (_: KeyPermanentlyInvalidatedException) {
                    // Master key permanently invalidated (e.g. lock screen/biometric reset): regenerate below.
                } catch (_: AEADBadTagException) {
                    // Ciphertext/tag mismatch or regenerated master key: regenerate below.
                }
            }
            val freshKey = ByteArray(HIVE_KEY_BYTES)
            SecureRandom().nextBytes(freshKey)
            val sealed = sealWithKeystore(freshKey)
            val persisted = prefs.edit()
                .putString(WRAPPED_KEY_PREF, Base64.encodeToString(sealed, Base64.NO_WRAP))
                .commit()
            if (!persisted) {
                freshKey.fill(0)
                throw IllegalStateException("Failed to persist wrapped vault key to SharedPreferences")
            }
            return freshKey
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val uri = extractPairingUri(intent) ?: return
        if (deeplinkChannel != null) {
            deeplinkChannel?.invokeMethod("onUri", uri)
        } else {
            pendingInitialUri = uri
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        extractPairingUri(intent)?.let { pendingInitialUri = it }

        // Enable hardware accelerated smooth rendering pipeline
        try {
            window.setFlags(
                WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED,
                WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED
            )
        } catch (_: Throwable) {}

        applyOptimalRefreshRateMode()
        registerDisplayRefreshListener()
    }

    override fun onDestroy() {
        unregisterDisplayRefreshListener()
        super.onDestroy()
    }

    private fun registerDisplayRefreshListener() {
        try {
            val dm = getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager ?: return
            val listener = object : DisplayManager.DisplayListener {
                override fun onDisplayAdded(displayId: Int) = applyOptimalRefreshRateMode()
                override fun onDisplayRemoved(displayId: Int) = applyOptimalRefreshRateMode()
                override fun onDisplayChanged(displayId: Int) = applyOptimalRefreshRateMode()
            }
            dm.registerDisplayListener(listener, mainHandler)
            displayListener = listener
        } catch (_: Throwable) {}
    }

    private fun unregisterDisplayRefreshListener() {
        displayListener?.let { listener ->
            try {
                val dm = getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager
                dm?.unregisterDisplayListener(listener)
            } catch (_: Throwable) {}
        }
        displayListener = null
    }

    private fun applyOptimalRefreshRateMode() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            try {
                val targetModeId = getOptimalRefreshRateModeId()
                if (targetModeId != 0 && window.attributes.preferredDisplayModeId != targetModeId) {
                    val params = window.attributes
                    params.preferredDisplayModeId = targetModeId
                    window.attributes = params
                }
            } catch (_: Throwable) {}
        }
    }

    /// Prefers integer multiples of 60 FPS (120Hz first, then 60Hz) over 90Hz
    /// to avoid 1-2-1-2 frame cadence judder during 60 FPS desktop streaming.
    private fun getOptimalRefreshRateModeId(): Int {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val activeDisplay = try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    display ?: @Suppress("DEPRECATION") windowManager.defaultDisplay
                } else {
                    @Suppress("DEPRECATION")
                    windowManager.defaultDisplay
                }
            } catch (_: Throwable) {
                @Suppress("DEPRECATION")
                windowManager.defaultDisplay
            }
            val modes = activeDisplay?.supportedModes ?: return 0
            val activeMode = activeDisplay.mode

            var mode120Id = 0
            var mode60Id = 0
            var fallbackHighId = 0
            var fallbackHighRate = 60.0f

            for (mode in modes) {
                if (activeMode != null &&
                    (mode.physicalWidth != activeMode.physicalWidth ||
                        mode.physicalHeight != activeMode.physicalHeight)
                ) {
                    continue
                }
                val rate = mode.refreshRate
                if (abs(rate - 120.0f) <= 1.0f || rate >= 119.0f) {
                    if (mode120Id == 0) {
                        mode120Id = mode.modeId
                    }
                } else if (abs(rate - 60.0f) <= 1.0f) {
                    if (mode60Id == 0) {
                        mode60Id = mode.modeId
                    }
                } else if (rate > fallbackHighRate) {
                    fallbackHighRate = rate
                    fallbackHighId = mode.modeId
                }
            }

            if (mode120Id != 0) return mode120Id
            if (mode60Id != 0) return mode60Id
            return fallbackHighId
        }
        return 0
    }
}
