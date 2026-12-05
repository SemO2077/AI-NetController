package com.cst.autonomouslan

import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageInfo
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.core.content.pm.PackageInfoCompat
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.security.MessageDigest
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

class ApkUpdaterBridge(
    private val activity: Activity,
) : MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL_NAME = "com.cst.autonomouslan/updater"
        private const val UPDATES_SUBDIR = "updates"
        private const val INSTALL_ACTION_PREFIX = "com.cst.autonomouslan.APK_INSTALL_STATUS_"
        private const val PENDING_TIMEOUT_MS = 180_000L
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newSingleThreadExecutor()
    private var activeReceiver: BroadcastReceiver? = null
    private var activeTimeoutRunnable: Runnable? = null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getAppIdentity" -> {
                try {
                    result.success(getAppIdentity())
                } catch (e: Exception) {
                    result.error("IDENTITY_ERROR", e.message ?: "Failed to read package info", null)
                }
            }
            "canRequestPackageInstalls" -> {
                result.success(canRequestPackageInstalls())
            }
            "openUnknownSourcesSettings" -> {
                result.success(openUnknownSourcesSettings())
            }
            "installApk" -> {
                val filePath = call.argument<String>("filePath") ?: ""
                val expectedSha256 = call.argument<String>("expectedSha256") ?: ""
                if (filePath.isBlank()) {
                    result.success(
                        mapOf(
                            "status" to "ERROR",
                            "message" to "Missing filePath argument",
                        ),
                    )
                    return
                }
                installApkAsync(filePath, expectedSha256, result)
            }
            else -> result.notImplemented()
        }
    }

    fun dispose() {
        clearActiveInstallReceiver()
        ioExecutor.shutdownNow()
    }

    private fun getAppIdentity(): Map<String, Any?> {
        val pm = activity.packageManager
        val pkgName = activity.packageName
        val pkgInfo: PackageInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            pm.getPackageInfo(
                pkgName,
                PackageManager.PackageInfoFlags.of(PackageManager.GET_SIGNING_CERTIFICATES.toLong()),
            )
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            @Suppress("DEPRECATION")
            pm.getPackageInfo(pkgName, PackageManager.GET_SIGNING_CERTIFICATES)
        } else {
            @Suppress("DEPRECATION")
            pm.getPackageInfo(pkgName, PackageManager.GET_SIGNATURES)
        }

        val versionName = pkgInfo.versionName ?: ""
        val versionCode = PackageInfoCompat.getLongVersionCode(pkgInfo)
        val supportedAbis = Build.SUPPORTED_ABIS?.toList() ?: emptyList()
        val primaryAbi = supportedAbis.firstOrNull() ?: ""
        val signingCertSha256 = extractSignerSha256(pkgInfo) ?: ""

        return mapOf(
            "packageName" to pkgName,
            "versionName" to versionName,
            "versionCode" to versionCode,
            "primaryAbi" to primaryAbi,
            "supportedAbis" to supportedAbis,
            "signingCertSha256" to signingCertSha256,
        )
    }

    private fun extractSignerSha256(pkgInfo: PackageInfo): String? {
        val rawCertBytes: ByteArray? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val signingInfo = pkgInfo.signingInfo
            val signers = signingInfo?.apkContentsSigners ?: signingInfo?.signingCertificateHistory
            signers?.firstOrNull()?.toByteArray()
        } else {
            @Suppress("DEPRECATION")
            pkgInfo.signatures?.firstOrNull()?.toByteArray()
        }
        if (rawCertBytes == null || rawCertBytes.isEmpty()) return null
        val digest = MessageDigest.getInstance("SHA-256").digest(rawCertBytes)
        return digest.joinToString("") { "%02x".format(it) }
    }

    private fun canRequestPackageInstalls(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                activity.packageManager.canRequestPackageInstalls()
            } catch (_: Throwable) {
                false
            }
        } else {
            true
        }
    }

    private fun openUnknownSourcesSettings(): Boolean {
        return try {
            val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:${activity.packageName}"),
                )
            } else {
                Intent(Settings.ACTION_SECURITY_SETTINGS)
            }
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            activity.startActivity(intent)
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun installApkAsync(
        filePath: String,
        expectedSha256: String,
        result: MethodChannel.Result,
    ) {
        ioExecutor.execute {
            val responded = AtomicBoolean(false)
            fun replyOnce(status: String, message: String) {
                if (!responded.compareAndSet(false, true)) return
                mainHandler.post {
                    clearActiveInstallReceiver()
                    result.success(
                        mapOf(
                            "status" to status,
                            "message" to message,
                        ),
                    )
                }
            }

            try {
                val apkFile = File(filePath).canonicalFile
                val updatesDir = File(activity.cacheDir, UPDATES_SUBDIR).canonicalFile
                val cacheRoot = activity.cacheDir.canonicalFile
                val inAllowedCache = apkFile.path.startsWith(updatesDir.path + File.separator) ||
                    apkFile.path.startsWith(cacheRoot.path + File.separator)
                if (!inAllowedCache) {
                    replyOnce("ERROR", "APK path must reside inside app cache directory")
                    return@execute
                }
                if (!apkFile.isFile || !apkFile.canRead() || !apkFile.name.lowercase().endsWith(".apk")) {
                    replyOnce("ERROR", "APK file is missing or unreadable")
                    return@execute
                }

                val actualSha = sha256Hex(apkFile)
                val normExpected = expectedSha256.trim().lowercase()
                if (normExpected.length != 64 || !actualSha.equals(normExpected, ignoreCase = true)) {
                    replyOnce(
                        "SIGNATURE_MISMATCH",
                        "SHA-256 verification failed (expected $normExpected, got $actualSha)",
                    )
                    return@execute
                }

                // Pre-check APK archive signer against currently installed signer when readable
                val installedSigner = runCatching { getAppIdentity()["signingCertSha256"] as? String }.getOrNull()
                if (!installedSigner.isNullOrEmpty()) {
                    val archiveSigner = readArchiveSignerSha256(apkFile)
                    if (archiveSigner != null && !archiveSigner.equals(installedSigner, ignoreCase = true)) {
                        replyOnce(
                            "SIGNATURE_MISMATCH",
                            "APK signing certificate ($archiveSigner) does not match installed app ($installedSigner)",
                        )
                        return@execute
                    }
                }

                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !canRequestPackageInstalls()) {
                    replyOnce("ERROR", "Install unknown apps permission not granted")
                    return@execute
                }

                installViaPackageInstallerSession(apkFile, ::replyOnce)
            } catch (e: SecurityException) {
                replyOnce("ERROR", e.message ?: "SecurityException during APK install")
            } catch (e: Exception) {
                replyOnce("ERROR", e.message ?: "Failed to install APK")
            }
        }
    }

    private fun readArchiveSignerSha256(apkFile: File): String? {
        return try {
            val pm = activity.packageManager
            val info: PackageInfo? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.getPackageArchiveInfo(
                    apkFile.absolutePath,
                    PackageManager.PackageInfoFlags.of(PackageManager.GET_SIGNING_CERTIFICATES.toLong()),
                )
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                @Suppress("DEPRECATION")
                pm.getPackageArchiveInfo(apkFile.absolutePath, PackageManager.GET_SIGNING_CERTIFICATES)
            } else {
                @Suppress("DEPRECATION")
                pm.getPackageArchiveInfo(apkFile.absolutePath, PackageManager.GET_SIGNATURES)
            }
            info?.let { extractSignerSha256(it) }
        } catch (_: Throwable) {
            null
        }
    }

    private fun sha256Hex(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(64 * 1024)
        FileInputStream(file).use { fis ->
            while (true) {
                val n = fis.read(buf)
                if (n <= 0) break
                digest.update(buf, 0, n)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    private fun installViaPackageInstallerSession(
        apkFile: File,
        replyOnce: (status: String, message: String) -> Unit,
    ) {
        val installer = activity.packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
        params.setAppPackageName(activity.packageName)
        params.setSize(apkFile.length())
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
        }

        var sessionId = -1
        var session: PackageInstaller.Session? = null
        try {
            sessionId = installer.createSession(params)
            val action = "$INSTALL_ACTION_PREFIX$sessionId"
            val callbackIntent = Intent(action).apply {
                setPackage(activity.packageName)
            }
            val piFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE
            } else {
                PendingIntent.FLAG_UPDATE_CURRENT
            }
            val pendingIntent = PendingIntent.getBroadcast(
                activity.applicationContext,
                sessionId,
                callbackIntent,
                piFlags,
            )

            val receiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    if (intent == null) return
                    val status = intent.getIntExtra(
                        PackageInstaller.EXTRA_STATUS,
                        PackageInstaller.STATUS_FAILURE,
                    )
                    val msg = intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE) ?: ""
                    when (status) {
                        PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                            val confirmIntent: Intent? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                                intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
                            } else {
                                @Suppress("DEPRECATION")
                                intent.getParcelableExtra(Intent.EXTRA_INTENT)
                            }
                            if (confirmIntent != null) {
                                confirmIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                try {
                                    activity.startActivity(confirmIntent)
                                } catch (e: Throwable) {
                                    if (!launchFileProviderFallback(apkFile)) {
                                        replyOnce("ERROR", e.message ?: "Unable to launch installer UI")
                                    } else {
                                        replyOnce("PENDING_USER_ACTION", "Opened system APK installer")
                                    }
                                }
                            } else {
                                replyOnce("PENDING_USER_ACTION", "Awaiting user confirmation")
                            }
                        }
                        PackageInstaller.STATUS_SUCCESS -> {
                            replyOnce("SUCCESS", "Package installed successfully")
                        }
                        PackageInstaller.STATUS_FAILURE_ABORTED -> {
                            replyOnce("USER_CANCELLED", msg.ifBlank { "Installation cancelled by user" })
                        }
                        PackageInstaller.STATUS_FAILURE_CONFLICT,
                        PackageInstaller.STATUS_FAILURE_INCOMPATIBLE -> {
                            val upper = msg.uppercase()
                            if (upper.contains("INCOMPATIBLE") || upper.contains("SIGNATURE") || upper.contains("CERT")) {
                                replyOnce("SIGNATURE_MISMATCH", msg.ifBlank { "Incompatible APK signing certificate" })
                            } else {
                                replyOnce("ERROR", msg.ifBlank { "Package install conflict/incompatible ($status)" })
                            }
                        }
                        else -> {
                            replyOnce("ERROR", msg.ifBlank { "PackageInstaller failed with status $status" })
                        }
                    }
                }
            }

            mainHandler.post {
                clearActiveInstallReceiver()
                activeReceiver = receiver
                ContextCompat.registerReceiver(
                    activity.applicationContext,
                    receiver,
                    IntentFilter(action),
                    ContextCompat.RECEIVER_NOT_EXPORTED,
                )
                val timeoutRunnable = Runnable {
                    replyOnce("PENDING_USER_ACTION", "System installer prompt active")
                }
                activeTimeoutRunnable = timeoutRunnable
                mainHandler.postDelayed(timeoutRunnable, PENDING_TIMEOUT_MS)
            }

            session = installer.openSession(sessionId)
            session.openWrite("base.apk", 0, apkFile.length()).use { out ->
                FileInputStream(apkFile).use { input ->
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        val n = input.read(buf)
                        if (n <= 0) break
                        out.write(buf, 0, n)
                    }
                }
                session.fsync(out)
            }
            session.commit(pendingIntent.intentSender)
            session.close()
            session = null
        } catch (e: Throwable) {
            try {
                session?.abandon()
            } catch (_: Throwable) {}
            if (sessionId >= 0) {
                try {
                    installer.abandonSession(sessionId)
                } catch (_: Throwable) {}
            }
            if (launchFileProviderFallback(apkFile)) {
                replyOnce("PENDING_USER_ACTION", "Opened system APK installer via FileProvider")
            } else {
                replyOnce("ERROR", e.message ?: "PackageInstaller session failed")
            }
        }
    }

    private fun launchFileProviderFallback(apkFile: File): Boolean {
        return try {
            val authority = "${activity.packageName}.fileprovider"
            val contentUri = FileProvider.getUriForFile(activity, authority, apkFile)
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(contentUri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            activity.startActivity(intent)
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun clearActiveInstallReceiver() {
        activeTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        activeTimeoutRunnable = null
        activeReceiver?.let { receiver ->
            try {
                activity.applicationContext.unregisterReceiver(receiver)
            } catch (_: Throwable) {}
        }
        activeReceiver = null
    }
}
