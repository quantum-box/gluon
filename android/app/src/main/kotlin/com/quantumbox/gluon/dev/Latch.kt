package com.quantumbox.gluon.dev

import android.content.Context
import android.hardware.biometrics.BiometricPrompt
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import java.io.File
import java.io.IOException
import java.security.GeneralSecurityException
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.spec.MGF1ParameterSpec
import java.security.spec.X509EncodedKeySpec
import javax.crypto.Cipher
import javax.crypto.spec.OAEPParameterSpec
import javax.crypto.spec.PSource

/**
 * Opens the vault with a face or a finger, after the password has opened it once. As apple/PhoneVault/Latch.swift.
 *
 * The secret is locked with a key that the phone's hardware never gives out. Locking takes only its public half, so
 * nobody is asked then. The other half works once for each look at the owner, and is lost when a face or finger is added.
 */
class Latch private constructor(private val since: Long, private val failures: Int, private val sealed: ByteArray, private val box: ByteArray) {
    /** It cannot open the vault any more, so the password is needed. */
    class Over : Exception()

    fun isOver(now: Long = System.currentTimeMillis()) = failures >= FAILURES || now < since || now - since > LIFE

    /** Asks the owner. [activity] must be on the screen. */
    suspend fun open(activity: Context, title: String): PhoneVault.Kept = try {
        val key = store.getKey(KEY, null) ?: throw Over()
        val cipher = Cipher.getInstance(KIND).apply { init(Cipher.DECRYPT_MODE, key, padding) }
        askOwner(activity, title, BiometricPrompt.CryptoObject(cipher))
        PhoneVault.Kept(cipher.doFinal(sealed), box)
    } catch (_: KeyPermanentlyInvalidatedException) { throw Over() } catch (_: GeneralSecurityException) { throw Over() }

    fun countFailure(c: Context) = Latch(since, failures + 1, sealed, box).save(c)

    private fun save(c: Context) {
        val (new, file) = File(c.noBackupFilesDir, "latch.new") to file(c)
        new.writeBytes(Cbor.write(listOf(since, failures, sealed, box)))
        if (!new.renameTo(file)) throw IOException()
    }

    companion object {
        const val LIFE = 14 * 24 * 60 * 60 * 1000L
        const val FAILURES = 5
        private const val KEY = "latch"
        private const val STORE = "AndroidKeyStore"
        private const val KIND = "RSA/ECB/OAEPPadding"
        private val padding = OAEPParameterSpec("SHA-256", "MGF1", MGF1ParameterSpec.SHA1, PSource.PSpecified.DEFAULT) // all that every phone can do
        private val store get() = KeyStore.getInstance(STORE).apply { load(null) }
        private fun file(c: Context) = File(c.noBackupFilesDir, "latch")

        /** Fails if the phone has no face or finger that it trusts. */
        fun keep(c: Context, k: PhoneVault.Kept, now: Long = System.currentTimeMillis()): Latch {
            remove(c)
            val made = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_RSA, STORE).run {
                initialize(
                    KeyGenParameterSpec.Builder(KEY, KeyProperties.PURPOSE_DECRYPT)
                        .setKeySize(2048)
                        .setDigests(KeyProperties.DIGEST_SHA256)
                        .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_RSA_OAEP)
                        .setUserAuthenticationRequired(true)
                        .setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG)
                        .setInvalidatedByBiometricEnrollment(true)
                        .setUnlockedDeviceRequired(true).build())
                generateKeyPair().public
            }
            val public = KeyFactory.getInstance("RSA").generatePublic(X509EncodedKeySpec(made.encoded))
            val sealed = Cipher.getInstance(KIND).run { init(Cipher.ENCRYPT_MODE, public, padding); doFinal(k.secret) }
            return Latch(now, 0, sealed, k.box).also { it.save(c) }
        }

        /** Null if there is none that still works. An old one is thrown away. */
        fun load(c: Context): Latch? = try {
            val p = Parts(Cbor.read(file(c).readBytes()), 4)
            Latch(p.number(), p.number().toInt(), p.bytes(), p.bytes()).takeUnless { it.isOver() } ?: null.also { remove(c) }
        } catch (_: IOException) { null } catch (_: BadMessage) { null }

        fun remove(c: Context) {
            file(c).delete()
            store.run { if (containsAlias(KEY)) deleteEntry(KEY) }
        }
    }
}
