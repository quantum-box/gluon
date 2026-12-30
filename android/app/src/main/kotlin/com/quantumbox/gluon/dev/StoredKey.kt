package com.quantumbox.gluon.dev

import android.content.Context
import android.hardware.biometrics.BiometricManager.Authenticators.BIOMETRIC_STRONG
import android.hardware.biometrics.BiometricPrompt
import android.os.CancellationSignal
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PublicKey
import java.security.spec.ECGenParameterSpec
import javax.crypto.KeyAgreement
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.suspendCancellableCoroutine

class NotAnswered(val code: Int) : Exception()

/**
 * Two keys that the phone's hardware keeps and never gives out.
 *
 * AGREE says yes. Android before 16 QPR2 cannot tie that kind of key to one single look at the owner, only to
 * some seconds after it. GUARD can be: it works once for each, and Android promises that it is lost when a face
 * or finger is added, so nobody can add their own and say yes. Both are needed every time.
 */
object StoredKey {
    private const val AGREE = "agree"
    private const val GUARD = "guard"
    private const val STORE = "AndroidKeyStore"
    private const val SECONDS = 10
    private val store get() = KeyStore.getInstance(STORE).apply { load(null) }

    fun make() {
        remove()
        KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, STORE).run {
            initialize(
                KeyGenParameterSpec.Builder(AGREE, KeyProperties.PURPOSE_AGREE_KEY)
                    .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                    .setUserAuthenticationRequired(true)
                    .setUserAuthenticationParameters(SECONDS, KeyProperties.AUTH_BIOMETRIC_STRONG)
                    .setUnlockedDeviceRequired(true).build())
            generateKeyPair()
        }
        KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_HMAC_SHA256, STORE).run {
            init(
                KeyGenParameterSpec.Builder(GUARD, KeyProperties.PURPOSE_SIGN)
                    .setUserAuthenticationRequired(true)
                    .setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG)
                    .setInvalidatedByBiometricEnrollment(true).build())
            generateKey()
        }
    }
    fun remove() = store.run { for (name in listOf(AGREE, GUARD)) if (containsAlias(name)) deleteEntry(name) }
    fun exists() = store.run { containsAlias(AGREE) && containsAlias(GUARD) }

    fun public(): ByteArray = P256.write(store.getCertificate(AGREE).publicKey)

    /** [activity] must be on the screen. */
    fun on(activity: Context) = object : PhoneKey {
        override val public get() = public()
        override suspend fun agree(partners: List<PublicKey>): List<ByteArray> {
            val guard = Mac.getInstance("HmacSHA256").apply { init(store.getKey(GUARD, null)) }
            askOwner(activity, activity.getString(R.string.prompt_title), BiometricPrompt.CryptoObject(guard))
            guard.doFinal(byteArrayOf(1))
            val key = store.getKey(AGREE, null)
            return partners.map { KeyAgreement.getInstance("ECDH", STORE).run { init(key); doPhase(it, true); generateSecret() } }
        }
    }
}

/** Returns once the owner has shown a face or a finger for exactly this use of a key. */
suspend fun askOwner(activity: Context, title: String, use: BiometricPrompt.CryptoObject): Unit = suspendCancellableCoroutine { c ->
    val stop = CancellationSignal()
    c.invokeOnCancellation { stop.cancel() }
    BiometricPrompt.Builder(activity)
        .setTitle(title)
        .setAllowedAuthenticators(BIOMETRIC_STRONG)
        .setNegativeButton(activity.getString(R.string.prompt_cancel), activity.mainExecutor) { _, _ -> if (c.isActive) c.resumeWithException(NotAnswered(BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED)) }
        .build()
        .authenticate(use, stop, activity.mainExecutor, object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult) { if (c.isActive) c.resume(Unit) }
            override fun onAuthenticationError(code: Int, text: CharSequence) { if (c.isActive) c.resumeWithException(NotAnswered(code)) }
        })
}
