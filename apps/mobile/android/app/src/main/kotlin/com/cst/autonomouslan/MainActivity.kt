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
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BasicMessageChannel
import io.flutter.plugin.common.BinaryCodec
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.nio.ByteBuffer
import java.security.InvalidKeyException
import java.security.KeyStore
import java.security.SecureRandom
import java.security.UnrecoverableKeyException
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
    private val decoderLock = Any()

    private var deeplinkChannel: MethodChannel? = null
    private var keystoreChannel: MethodChannel? = null
    private var widgetChannel: MethodChannel? = null
    private var thermalChannel: EventChannel? = null
    private var nativeCryptoCtrlChannel: MethodChannel? = null
    private var nativeCryptoDataChannel: BasicMessageChannel<ByteBuffer?>? = null
    private var videoDecoderChannel: MethodChannel? = null
    private var pendingInitialUri: String? = null

    // Thermal & battery monitoring state
    private var thermalEventSink: EventChannel.EventSink? = null
    private var batteryReceiver: BroadcastReceiver? = null
    private var thermalListenerObj: Any? = null
    private var lastThermalStatus: Int = 0
    private var lastBatteryPct: Int = 100
    private var lastIsCharging: Boolean = false

    // Display refresh-rate listener
    private var displayListener: DisplayManager.DisplayListener? = null

    // Hardware H.264 MediaCodec + Flutter SurfaceProducer state
    private var textureRegistry: TextureRegistry? = null
    private var surfaceProducer: TextureRegistry.SurfaceProducer? = null
    private var mediaCodec: MediaCodec? = null
    private var decoderWidth: Int = 0
    private var decoderHeight: Int = 0
    private var desiredSurfaceFps: Float = 60.0f
    private var chachaSupportedCached: Boolean? = null
    private var h264SupportedCached: Boolean? = null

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
                                val texId = createOrResizeH264Decoder(width, height, fps)
                                if (texId != null) {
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
                        if (bytes == null || bytes.isEmpty()) {
                            result.success(false)
                        } else {
                            result.success(feedH264AnnexB(bytes, ptsUs, isKeyframe, width, height))
                        }
                    }
                    "setFrameRate" -> {
                        val fps = call.argument<Number>("fps")?.toFloat() ?: 60.0f
                        updateDecoderFrameRate(fps)
                        result.success(true)
                    }
                    "releaseDecoder" -> {
                        releaseH264Decoder()
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        stopThermalAndBatteryMonitoring()
        thermalChannel?.setStreamHandler(null)
        thermalChannel = null
        thermalEventSink = null

        releaseH264Decoder()
        videoDecoderChannel?.setMethodCallHandler(null)
        videoDecoderChannel = null
        textureRegistry = null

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

        val batteryIntent = registerReceiver(
            object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    updateBatteryFromIntent(intent)
                    emitThermalAndBattery()
                }
            }.also { batteryReceiver = it },
            IntentFilter(Intent.ACTION_BATTERY_CHANGED)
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
                !info.isEncoder && info.supportedTypes.any { it.equals(AVC_MIME, ignoreCase = true) }
            }
        } catch (_: Throwable) {
            false
        }
        h264SupportedCached = ok
        return ok
    }

    private fun applySurfaceFrameRate(surface: Surface?, fps: Float) {
        if (surface == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        try {
            if (fps > 0.0f) {
                surface.setFrameRate(fps, Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE)
            }
        } catch (_: Throwable) {}
    }

    private fun updateDecoderFrameRate(fps: Float) {
        synchronized(decoderLock) {
            desiredSurfaceFps = fps.coerceIn(5.0f, 120.0f)
            val surface = try {
                surfaceProducer?.surface
            } catch (_: Throwable) {
                null
            }
            applySurfaceFrameRate(surface, desiredSurfaceFps)
        }
    }

    private fun createOrResizeH264Decoder(width: Int, height: Int, fps: Float): Long? {
        val reg = textureRegistry ?: return null
        synchronized(decoderLock) {
            desiredSurfaceFps = fps.coerceIn(5.0f, 120.0f)
            if (mediaCodec != null && surfaceProducer != null && decoderWidth == width && decoderHeight == height) {
                applySurfaceFrameRate(surfaceProducer?.surface, desiredSurfaceFps)
                return surfaceProducer!!.id()
            }

            // Tear down existing MediaCodec before reconfiguring dimensions, reusing SurfaceProducer if present
            stopCodecOnlyLocked()

            var producer = surfaceProducer
            if (producer == null) {
                producer = reg.createSurfaceProducer()
                producer.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
                    override fun onSurfaceAvailable() {
                        synchronized(decoderLock) {
                            val surf = surfaceProducer?.surface
                            if (surf != null && mediaCodec != null) {
                                try {
                                    mediaCodec?.setOutputSurface(surf)
                                    applySurfaceFrameRate(surf, desiredSurfaceFps)
                                } catch (_: Throwable) {}
                            }
                        }
                    }

                    override fun onSurfaceCleanup() {
                        synchronized(decoderLock) {
                            stopCodecOnlyLocked()
                        }
                    }
                })
                surfaceProducer = producer
            }
            producer.setSize(width, height)
            val surface = producer.surface
            applySurfaceFrameRate(surface, desiredSurfaceFps)

            val format = MediaFormat.createVideoFormat(AVC_MIME, width, height)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
            val codec = MediaCodec.createDecoderByType(AVC_MIME)
            codec.configure(format, surface, null, 0)
            codec.start()

            mediaCodec = codec
            decoderWidth = width
            decoderHeight = height
            return producer.id()
        }
    }

    private fun feedH264AnnexB(
        bytes: ByteArray,
        ptsUs: Long,
        isKeyframe: Boolean,
        width: Int?,
        height: Int?
    ): Boolean {
        synchronized(decoderLock) {
            if (width != null && height != null && width > 0 && height > 0 &&
                (width != decoderWidth || height != decoderHeight || mediaCodec == null)
            ) {
                createOrResizeH264Decoder(width, height, desiredSurfaceFps) ?: return false
            }

            val codec = mediaCodec ?: return false
            val producer = surfaceProducer ?: return false

            return try {
                val inputIdx = codec.dequeueInputBuffer(10_000)
                if (inputIdx < 0) {
                    return false
                }
                val inputBuf = codec.getInputBuffer(inputIdx) ?: return false
                inputBuf.clear()
                if (bytes.size > inputBuf.remaining()) {
                    codec.queueInputBuffer(inputIdx, 0, 0, ptsUs, 0)
                    return false
                }
                inputBuf.put(bytes)
                val flags = if (isKeyframe) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                codec.queueInputBuffer(inputIdx, 0, bytes.size, ptsUs, flags)

                val info = MediaCodec.BufferInfo()
                var renderedAny = false
                while (true) {
                    val outIdx = codec.dequeueOutputBuffer(info, 0)
                    if (outIdx >= 0) {
                        val render = info.size > 0
                        codec.releaseOutputBuffer(outIdx, render)
                        if (render) {
                            renderedAny = true
                        }
                    } else if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                        val newFmt = codec.outputFormat
                        val w = if (newFmt.containsKey(MediaFormat.KEY_WIDTH)) newFmt.getInteger(MediaFormat.KEY_WIDTH) else decoderWidth
                        val h = if (newFmt.containsKey(MediaFormat.KEY_HEIGHT)) newFmt.getInteger(MediaFormat.KEY_HEIGHT) else decoderHeight
                        if (w > 0 && h > 0) {
                            producer.setSize(w, h)
                        }
                    } else {
                        break
                    }
                }
                if (renderedAny) {
                    producer.scheduleFrame()
                }
                true
            } catch (_: Throwable) {
                stopCodecOnlyLocked()
                false
            }
        }
    }

    private fun stopCodecOnlyLocked() {
        mediaCodec?.let { codec ->
            try {
                codec.stop()
            } catch (_: Throwable) {}
            try {
                codec.release()
            } catch (_: Throwable) {}
        }
        mediaCodec = null
        decoderWidth = 0
        decoderHeight = 0
    }

    private fun releaseH264Decoder() {
        synchronized(decoderLock) {
            stopCodecOnlyLocked()
            surfaceProducer?.let { prod ->
                try {
                    prod.setCallback(null)
                    prod.release()
                } catch (_: Throwable) {}
            }
            surfaceProducer = null
        }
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
                } catch (_: Exception) {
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
