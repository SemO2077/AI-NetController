package com.cst.autonomouslan

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.util.Base64
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.InvalidKeyException
import java.security.KeyStore
import java.security.SecureRandom
import java.security.UnrecoverableKeyException
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class VaultKeystoreBridge(
    private val context: Context,
) : MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL_NAME = "com.cst.autonomouslan/keystore"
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
    }

    private val keystoreLock = Any()
    private var channel: MethodChannel? = null

    fun register(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, CHANNEL_NAME).also { ch ->
            ch.setMethodCallHandler(this)
        }
    }

    fun dispose() {
        channel?.setMethodCallHandler(null)
        channel = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getOrCreateHiveKey" -> {
                try {
                    result.success(getOrCreateHiveKey())
                } catch (_: Exception) {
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
                    } catch (_: Exception) {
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
                    } catch (_: Exception) {
                        result.error("KEYSTORE_UNSEAL_ERROR", "Failed to unseal secret", null)
                    }
                }
            }
            else -> result.notImplemented()
        }
    }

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
            cipher.init(Cipher.ENCRYPT_MODE, getOrCreateMasterKey(forceRegenerate = true))
        } catch (_: UnrecoverableKeyException) {
            cipher.init(Cipher.ENCRYPT_MODE, getOrCreateMasterKey(forceRegenerate = true))
        } catch (_: InvalidKeyException) {
            cipher.init(Cipher.ENCRYPT_MODE, getOrCreateMasterKey(forceRegenerate = true))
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
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val encoded = prefs.getString(WRAPPED_KEY_PREF, null)
            if (!encoded.isNullOrEmpty()) {
                try {
                    val unwrapped = unsealWithKeystore(Base64.decode(encoded, Base64.NO_WRAP))
                    if (unwrapped.size == HIVE_KEY_BYTES) {
                        return unwrapped
                    }
                    unwrapped.fill(0)
                    throw AEADBadTagException("Unexpected wrapped Hive key size")
                } catch (_: KeyPermanentlyInvalidatedException) {
                } catch (_: AEADBadTagException) {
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
}
