package cn.ynau.yunong

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.nio.charset.StandardCharsets
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL = "yunong/secure_storage"
        private const val PREFS_NAME = "yunong_secure_storage_v2"
        private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
        private const val KEY_ALIAS = "yunong_v2_secure_storage_aes"
        private const val GCM_IV_LENGTH = 12
        private const val GCM_TAG_BITS = 128
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "write" -> {
                            val key = call.argument<String>("key")
                            val value = call.argument<String>("value")
                            if (key.isNullOrEmpty() || value == null) {
                                result.error("BAD_ARGS", "Missing key or value", null)
                            } else {
                                writeSecret(key, value)
                                result.success(null)
                            }
                        }
                        "read" -> {
                            val key = call.argument<String>("key")
                            if (key.isNullOrEmpty()) {
                                result.error("BAD_ARGS", "Missing key", null)
                            } else {
                                result.success(readSecret(key))
                            }
                        }
                        "delete" -> {
                            val key = call.argument<String>("key")
                            if (key.isNullOrEmpty()) {
                                result.error("BAD_ARGS", "Missing key", null)
                            } else {
                                prefs().edit().remove(key).apply()
                                result.success(null)
                            }
                        }
                        "readAll" -> {
                            result.success(readAllSecrets())
                        }
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    result.error("KEYSTORE_ERROR", e.javaClass.simpleName, null)
                }
            }
    }

    private fun prefs() = applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    private fun getOrCreateKey(): SecretKey {
        val keyStore = KeyStore.getInstance(KEYSTORE_PROVIDER)
        keyStore.load(null)
        val existing = keyStore.getKey(KEY_ALIAS, null)
        if (existing is SecretKey) {
            return existing
        }
        val keyGenerator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE_PROVIDER)
        val spec = KeyGenParameterSpec.Builder(
            KEY_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        keyGenerator.init(spec)
        return keyGenerator.generateKey()
    }

    private fun writeSecret(key: String, value: String) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateKey())
        val iv = cipher.iv
        val encrypted = cipher.doFinal(value.toByteArray(StandardCharsets.UTF_8))
        val combined = ByteArray(iv.size + encrypted.size)
        System.arraycopy(iv, 0, combined, 0, iv.size)
        System.arraycopy(encrypted, 0, combined, iv.size, encrypted.size)
        val encoded = Base64.encodeToString(combined, Base64.NO_WRAP)
        prefs().edit().putString(key, encoded).apply()
    }

    private fun readSecret(key: String): String? {
        val encoded = prefs().getString(key, null) ?: return null
        val combined = Base64.decode(encoded, Base64.NO_WRAP)
        if (combined.size <= GCM_IV_LENGTH) {
            return null
        }
        val iv = combined.copyOfRange(0, GCM_IV_LENGTH)
        val ciphertext = combined.copyOfRange(GCM_IV_LENGTH, combined.size)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, getOrCreateKey(), GCMParameterSpec(GCM_TAG_BITS, iv))
        val plain = cipher.doFinal(ciphertext)
        return String(plain, StandardCharsets.UTF_8)
    }

    private fun readAllSecrets(): Map<String, String> {
        val out = HashMap<String, String>()
        for (entry in prefs().all.entries) {
            val k = entry.key
            try {
                val decoded = readSecret(k)
                if (decoded != null) {
                    out[k] = decoded
                }
            } catch (_: Exception) {
                // Skip unreadable/corrupted individual entry without blocking others.
            }
        }
        return out
    }
}
