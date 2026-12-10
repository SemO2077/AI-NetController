package com.cst.autonomouslan

import android.content.Intent
import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
    companion object {
        private const val DEEPLINK_CHANNEL = "com.cst.autonomouslan/deeplink"
        private const val MAX_PAIRING_URI_CHARS = 2048
    }

    private var deeplinkChannel: MethodChannel? = null
    private var videoCryptoBridge: VideoCryptoBridge? = null
    private var vaultKeystoreBridge: VaultKeystoreBridge? = null
    private var thermalDisplayBridge: ThermalDisplayBridge? = null
    private var updaterChannel: MethodChannel? = null
    private var updaterBridge: ApkUpdaterBridge? = null
    private var pendingInitialUri: String? = null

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

        vaultKeystoreBridge = VaultKeystoreBridge(this).also { it.register(messenger) }
        thermalDisplayBridge = ThermalDisplayBridge(this).also {
            it.register(messenger)
            it.startDisplayListener()
        }
        videoCryptoBridge = VideoCryptoBridge(flutterEngine.renderer).also { it.register(messenger) }

        val bridge = ApkUpdaterBridge(this)
        updaterBridge = bridge
        updaterChannel = MethodChannel(messenger, ApkUpdaterBridge.CHANNEL_NAME).also { ch ->
            ch.setMethodCallHandler(bridge)
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        thermalDisplayBridge?.stopDisplayListener()
        thermalDisplayBridge?.dispose()
        thermalDisplayBridge = null

        videoCryptoBridge?.dispose()
        videoCryptoBridge = null

        vaultKeystoreBridge?.dispose()
        vaultKeystoreBridge = null

        updaterChannel?.setMethodCallHandler(null)
        updaterChannel = null
        updaterBridge?.dispose()
        updaterBridge = null

        deeplinkChannel?.setMethodCallHandler(null)
        deeplinkChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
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
        try {
            window.setFlags(
                WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED,
                WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED,
            )
        } catch (_: Throwable) {}
    }

    override fun onDestroy() {
        thermalDisplayBridge?.stopDisplayListener()
        super.onDestroy()
    }
}
