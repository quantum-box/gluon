package com.quantumbox.gluon.dev

import android.app.Application
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.res.Configuration
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricManager.Authenticators.BIOMETRIC_STRONG
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.security.keystore.KeyPermanentlyInvalidatedException
import androidx.annotation.StringRes
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.edit
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.google.firebase.FirebaseApp
import com.google.firebase.FirebaseOptions
import com.google.firebase.messaging.FirebaseMessaging
import java.io.IOException
import kotlin.coroutines.resume
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext

class App : Application() {
    override fun onCreate() {
        super.onCreate()
        nameChannel()
        if (BuildConfig.fcmProject.isNotEmpty()) FirebaseApp.initializeApp(
            this,
            FirebaseOptions.Builder().setProjectId(BuildConfig.fcmProject).setApplicationId(BuildConfig.fcmApp)
                .setApiKey(BuildConfig.fcmKey).setGcmSenderId(BuildConfig.fcmSender).build())
    }

    /** The language may have changed. */
    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        nameChannel()
    }

    private fun nameChannel() = getSystemService(NotificationManager::class.java)
        .createNotificationChannel(NotificationChannel("questions", getString(R.string.channel), NotificationManager.IMPORTANCE_HIGH))
}

sealed interface Told {
    data object Nothing : Told
    data class Good(@param:StringRes val text: Int) : Told
    data class Bad(@param:StringRes val text: Int) : Told
}

class PhoneModel(app: Application) : AndroidViewModel(app), Answering {
    private val kept = app.getSharedPreferences("pair", Context.MODE_PRIVATE)
    private var pair by mutableStateOf<Pair?>(null)
    /** The Mac's owner has not said yes, as far as this phone knows. */
    private var waiting: Pair? = null
    private val answered = mutableSetOf<String>()
    private var example = false
    /** The Mac has heard of it. Counts once the owner has compared the digits. */
    private var offered: Pair? = null

    init {
        val old = kept.getString("code", null)?.let(Pair::read)?.takeIf { StoredKey.exists() }
        if (kept.getBoolean("waits", false)) waiting = old else pair = old
    }

    val isPaired get() = pair != null
    var asked by mutableStateOf<Question?>(null); private set
    var told by mutableStateOf<Told>(Told.Nothing); private set
    var working by mutableStateOf(false); private set
    var canNotify by mutableStateOf(true); private set

    /** Whatever was read by the camera. */
    fun pair(code: String) {
        if (working) return
        val new = Pair.read(code) ?: return tell(Told.Bad(R.string.told_wrong_code))
        if (!hasBiometrics()) return tell(Told.Bad(R.string.told_no_biometrics))
        work {
            greet(new)
            keep(new)
        }
    }
    private fun hasBiometrics() = getApplication<App>().getSystemService(BiometricManager::class.java).canAuthenticate(BIOMETRIC_STRONG) == BiometricManager.BIOMETRIC_SUCCESS
    private suspend fun greet(new: Pair) = withContext(Dispatchers.IO) {
        StoredKey.make()
        try {
            // Asking the owner has no part in this, so no screen is needed.
            Approver(new, StoredKey.on(getApplication()), Relay(new.relay)).hello("${Build.MANUFACTURER} ${Build.MODEL}")
        } catch (e: Exception) {
            StoredKey.remove()
            throw e
        }
    }
    private fun keep(new: Pair, waits: Boolean = false) {
        kept.edit { putString("code", new.code); putBoolean("waits", waits) }
        waiting = new.takeIf { waits }
        pair = new.takeIf { !waits }
        told = Told.Good(R.string.told_paired)
    }

    override suspend fun offer(code: String) {
        offered = null
        val new = Pair.beside(code) ?: return
        // Without a finger or a face there is no key, and the vault still comes.
        if (isPaired || working || !hasBiometrics()) return
        waiting = null // its key is replaced
        try {
            greet(new)
            if (!isPaired) offered = new
        } catch (e: CancellationException) { throw e } catch (_: Exception) {}
    }
    override fun takeUp() {
        val new = offered ?: return
        offered = null
        if (!isPaired) keep(new, waits = true)
    }
    /** The owner may have said no at the Mac, where this phone cannot see it. So it is connected only once the Mac says so. */
    private suspend fun hear() {
        val new = waiting ?: return
        val yes = try {
            withContext(Dispatchers.IO) { Approver(new, StoredKey.on(getApplication()), Relay(new.relay)).run { question() != null || welcomed() } }
        } catch (_: IOException) { false }
        if (!yes || working || waiting !== new) return
        keep(new)
        told = Told.Nothing
    }
    override fun withdraw() { offered = null }

    fun unpair() {
        val old = pair ?: return
        kept.edit { clear() }
        StoredKey.remove()
        pair = null
        asked = null
        told = Told.Nothing
        viewModelScope.launch(Dispatchers.IO) { try { Relay(old.relay).wakeNoMore(old.place(Letter.question)) } catch (_: IOException) {} }
    }

    /** Also each time the app is opened: the phone may have another name by now, and the server forgets. */
    fun register(allowed: Boolean) {
        val now = pair ?: return
        canNotify = allowed && BuildConfig.fcmProject.isNotEmpty()
        if (!canNotify) return
        viewModelScope.launch {
            @Suppress("DEPRECATION") // the new way gives another kind of name, which the relay does not know
            val token = suspendCancellableCoroutine<String?> { c -> FirebaseMessaging.getInstance().token.addOnCompleteListener { c.resume(if (it.isSuccessful) it.result else null) } }
            canNotify = token != null && try {
                withContext(Dispatchers.IO) { Relay(now.relay).wake(token, now.place(Letter.question)) }
                true
            } catch (_: IOException) { false }
        }
    }

    /** While the app is on the screen. */
    suspend fun watch() {
        getApplication<App>().getSystemService(NotificationManager::class.java).cancelAll() // the question is here, or over
        while (true) {
            look()
            delay(2000)
        }
    }
    private suspend fun look() {
        if (!working && !example) hear()
        val now = pair ?: return
        if (working || example) return
        try {
            val new = withContext(Dispatchers.IO) { Approver(now, StoredKey.on(getApplication()), Relay(now.relay)).question() }
            if (working || pair !== now) return
            val next = new?.takeIf { it.id !in answered }
            if (next != null && next != asked || told == NO_SERVER) told = Told.Nothing
            asked = next
        } catch (_: IOException) { if (asked == null) told = NO_SERVER }
    }

    fun answer(yes: Boolean, q: Question, activity: Context) {
        val now = pair ?: return
        if (working || asked != q) return
        if (q.until <= System.currentTimeMillis() / 1000.0) {
            asked = null
            return tell(Told.Bad(R.string.told_too_late))
        }
        work {
            val a = Approver(now, StoredKey.on(activity), Relay(now.relay))
            val j = if (yes) a.allow(q) else a.refuse(q)
            withContext(Dispatchers.IO) { a.answer(j) }
            answered += q.id
            asked = null
            told = Told.Good(if (yes) R.string.told_allowed else R.string.told_declined)
        }
    }

    fun tell(t: Told) { told = t }

    private fun work(act: suspend () -> Unit) {
        working = true
        told = Told.Nothing
        viewModelScope.launch {
            try { act() } catch (e: CancellationException) { throw e } catch (e: Exception) { told = why(e) } finally { working = false }
        }
    }

    private fun why(e: Exception): Told = when {
        e is IOException -> NO_SERVER
        e is KeyPermanentlyInvalidatedException -> Told.Bad(R.string.told_key_lost)
        e is NotAnswered && e.code in listOf(BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED, BiometricPrompt.BIOMETRIC_ERROR_CANCELED) -> Told.Bad(R.string.told_canceled)
        e is NotAnswered && e.code in listOf(BiometricPrompt.BIOMETRIC_ERROR_LOCKOUT, BiometricPrompt.BIOMETRIC_ERROR_LOCKOUT_PERMANENT) -> Told.Bad(R.string.told_locked_out)
        e is NotAnswered -> Told.Bad(R.string.told_not_owner)
        else -> Told.Bad(R.string.told_failed)
    }

    /** Only for looking at the screens, and only called in a debug build. */
    fun show(example: String) {
        this.example = true // nothing is asked of a server
        if (example == "start") return
        pair = Pair.read("gluon-phone:1:${"A".repeat(43)}=:https://relay.invalid")
        if (example == "question") {
            val text = getApplication<App>().getString(R.string.example_question)
            val j = org.json.JSONObject().put("id", "AQ==").put("text", text).put("until", System.currentTimeMillis() / 1000.0 + 100).put("lock", "AQ==")
            asked = Question.read(j.toString().toByteArray())
        }
    }

    private companion object { val NO_SERVER = Told.Bad(R.string.told_no_server) }
}
