package com.cst.autonomouslan

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.display.DisplayManager
import android.os.BatteryManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.view.WindowManager
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlin.math.abs

class ThermalDisplayBridge(
    private val activity: Activity,
) : MethodChannel.MethodCallHandler {
    companion object {
        const val THERMAL_CHANNEL = "com.cst.autonomouslan/thermal"
        const val DISPLAY_CHANNEL = "com.cst.autonomouslan/display"
    }

    private val mainHandler = Handler(Looper.getMainLooper())

    private var thermalChannel: EventChannel? = null
    private var displayChannel: MethodChannel? = null

    @Volatile private var thermalEventSink: EventChannel.EventSink? = null
    private var batteryReceiver: BroadcastReceiver? = null
    private var thermalListenerObj: Any? = null
    @Volatile private var lastThermalStatus: Int = 0
    @Volatile private var lastBatteryPct: Int = 100
    @Volatile private var lastIsCharging: Boolean = false

    private var displayListener: DisplayManager.DisplayListener? = null
    @Volatile private var highRefreshRequested: Boolean = false

    fun register(messenger: BinaryMessenger) {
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

        displayChannel = MethodChannel(messenger, DISPLAY_CHANNEL).also { ch ->
            ch.setMethodCallHandler(this)
        }
    }

    fun startDisplayListener() {
        applyRefreshRateMode(highRefreshRequested)
        try {
            val dm = activity.getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager ?: return
            val listener = object : DisplayManager.DisplayListener {
                override fun onDisplayAdded(displayId: Int) = applyRefreshRateMode(highRefreshRequested)
                override fun onDisplayRemoved(displayId: Int) = applyRefreshRateMode(highRefreshRequested)
                override fun onDisplayChanged(displayId: Int) = applyRefreshRateMode(highRefreshRequested)
            }
            dm.registerDisplayListener(listener, mainHandler)
            displayListener = listener
        } catch (_: Throwable) {}
    }

    fun stopDisplayListener() {
        displayListener?.let { listener ->
            try {
                val dm = activity.getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager
                dm?.unregisterDisplayListener(listener)
            } catch (_: Throwable) {}
        }
        displayListener = null
    }

    fun dispose() {
        stopThermalAndBatteryMonitoring()
        thermalChannel?.setStreamHandler(null)
        thermalChannel = null
        thermalEventSink = null
        displayChannel?.setMethodCallHandler(null)
        displayChannel = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "setScreenAwake" -> {
                val enabled = call.argument<Boolean>("enabled") == true
                mainHandler.post {
                    try {
                        if (enabled) {
                            activity.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        } else {
                            activity.window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        }
                    } catch (_: Throwable) {}
                }
                result.success(true)
            }
            "setHighRefreshRate" -> {
                val enabled = call.argument<Boolean>("enabled") == true
                highRefreshRequested = enabled
                mainHandler.post {
                    applyRefreshRateMode(enabled)
                }
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun emitThermalAndBattery() {
        val payload = hashMapOf<String, Any>(
            "thermalStatus" to lastThermalStatus,
            "batteryPct" to lastBatteryPct,
            "isCharging" to lastIsCharging,
        )
        mainHandler.post {
            thermalEventSink?.success(payload)
        }
    }

    private fun startThermalAndBatteryMonitoring() {
        stopThermalAndBatteryMonitoring()

        val batteryIntent = ContextCompat.registerReceiver(
            activity,
            object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    updateBatteryFromIntent(intent)
                    emitThermalAndBattery()
                }
            }.also { batteryReceiver = it },
            IntentFilter(Intent.ACTION_BATTERY_CHANGED),
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )
        updateBatteryFromIntent(batteryIntent)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            try {
                val pm = activity.getSystemService(Context.POWER_SERVICE) as? PowerManager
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
                activity.unregisterReceiver(receiver)
            } catch (_: Throwable) {}
        }
        batteryReceiver = null

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && thermalListenerObj != null) {
            try {
                val pm = activity.getSystemService(Context.POWER_SERVICE) as? PowerManager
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

    private fun applyRefreshRateMode(preferHighRefresh: Boolean) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            try {
                val targetModeId = selectRefreshRateModeId(preferHighRefresh)
                if (activity.window.attributes.preferredDisplayModeId != targetModeId) {
                    val params = activity.window.attributes
                    params.preferredDisplayModeId = targetModeId
                    activity.window.attributes = params
                }
            } catch (_: Throwable) {}
        }
    }

    /// Dynamic refresh rate selection:
    /// - When [preferHighRefresh] is true (active stream or scroll), prefer 120Hz
    ///   (integer multiple of 60 FPS) over 90Hz to eliminate cadence judder.
    /// - When [preferHighRefresh] is false (idle UI), prefer 60Hz to conserve battery.
    private fun selectRefreshRateModeId(preferHighRefresh: Boolean): Int {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return 0
        val activeDisplay = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                activity.display ?: @Suppress("DEPRECATION") activity.windowManager.defaultDisplay
            } else {
                @Suppress("DEPRECATION")
                activity.windowManager.defaultDisplay
            }
        } catch (_: Throwable) {
            @Suppress("DEPRECATION")
            activity.windowManager.defaultDisplay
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
                if (mode120Id == 0) mode120Id = mode.modeId
            } else if (abs(rate - 60.0f) <= 1.0f) {
                if (mode60Id == 0) mode60Id = mode.modeId
            } else if (rate > fallbackHighRate) {
                fallbackHighRate = rate
                fallbackHighId = mode.modeId
            }
        }

        if (!preferHighRefresh) {
            return if (mode60Id != 0) mode60Id else 0
        }
        if (mode120Id != 0) return mode120Id
        if (fallbackHighId != 0) return fallbackHighId
        return mode60Id
    }
}
