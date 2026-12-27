package com.quantumbox.gluon.dev

import android.app.Application
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricManager.Authenticators.BIOMETRIC_STRONG
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.security.keystore.KeyPermanentlyInvalidatedException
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
        getSystemService(NotificationManager::class.java)
            .createNotificationChannel(NotificationChannel("questions", "Macからの確認", NotificationManager.IMPORTANCE_HIGH))
        if (BuildConfig.fcmProject.isNotEmpty()) FirebaseApp.initializeApp(
            this,
            FirebaseOptions.Builder().setProjectId(BuildConfig.fcmProject).setApplicationId(BuildConfig.fcmApp)
                .setApiKey(BuildConfig.fcmKey).setGcmSenderId(BuildConfig.fcmSender).build())
    }
}

sealed interface Told {
    data object Nothing : Told
    data class Good(val text: String) : Told
    data class Bad(val text: String) : Told
}

class PhoneModel(app: Application) : AndroidViewModel(app) {
    private val kept = app.getSharedPreferences("pair", Context.MODE_PRIVATE)
    private var pair by mutableStateOf(kept.getString("code", null)?.let(Pair::read)?.takeIf { StoredKey.exists() })
    private val answered = mutableSetOf<String>()
    private var example = false

    val isPaired get() = pair != null
    var asked by mutableStateOf<Question?>(null); private set
    var told by mutableStateOf<Told>(Told.Nothing); private set
    var working by mutableStateOf(false); private set
    var canNotify by mutableStateOf(true); private set

    /** Whatever was read by the camera. */
    fun pair(code: String) {
        if (working) return
        val new = Pair.read(code) ?: return tell(Told.Bad("GluonのQRコードではありません。Macの「スマホを追加」の画面のものを読み取ってください"))
        if (getApplication<App>().getSystemService(BiometricManager::class.java).canAuthenticate(BIOMETRIC_STRONG) != BiometricManager.BIOMETRIC_SUCCESS)
            return tell(Told.Bad("このスマホに、指紋か顔を登録してください（Androidの設定 → セキュリティ）。顔は、機種によっては使えません"))
        work {
            withContext(Dispatchers.IO) {
                StoredKey.make()
                try {
                    // Asking the owner has no part in this, so no screen is needed.
                    Approver(new, StoredKey.on(getApplication()), Relay(new.relay)).hello("${Build.MANUFACTURER} ${Build.MODEL}")
                } catch (e: Exception) {
                    StoredKey.remove()
                    throw e
                }
            }
            kept.edit { putString("code", new.code) }
            pair = new
            told = Told.Good("Macに送りました。Macの画面で、登録を許可してください")
        }
    }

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
        while (true) {
            look()
            delay(2000)
        }
    }
    private suspend fun look() {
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
            return tell(Told.Bad("時間切れです。何も渡していません"))
        }
        work {
            val a = Approver(now, StoredKey.on(activity), Relay(now.relay))
            val j = if (yes) a.allow(q) else a.refuse(q)
            withContext(Dispatchers.IO) { a.answer(j) }
            answered += q.id
            asked = null
            told = Told.Good(if (yes) "「許可」を送りました。結果はMacの「使用の記録」で見られます" else "断りました")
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
        e is KeyPermanentlyInvalidatedException -> Told.Bad("指紋か顔の登録が変わったので、鍵が無効になりました。つながりを消して、もう一度Macとつないでください")
        e is NotAnswered && e.code in listOf(BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED, BiometricPrompt.BIOMETRIC_ERROR_CANCELED) -> Told.Bad("取り消しました。まだ答えていません")
        e is NotAnswered && e.code in listOf(BiometricPrompt.BIOMETRIC_ERROR_LOCKOUT, BiometricPrompt.BIOMETRIC_ERROR_LOCKOUT_PERMANENT) -> Told.Bad("何度も失敗したので、生体認証が止まっています。スマホのロックを解除し直してください")
        e is NotAnswered -> Told.Bad("本人を確かめられませんでした。まだ答えていません")
        else -> Told.Bad("できませんでした。まだ答えていません")
    }

    /** Only for looking at the screens, and only called in a debug build. */
    fun show(example: String) {
        this.example = true // nothing is asked of a server
        if (example == "start") return
        pair = Pair.read("gluon-phone:1:${"A".repeat(43)}=:https://relay.invalid")
        if (example == "question") {
            val text = "vltコマンドから、ロック中の保管庫を一度だけ開き、項目「GitHub」の欄「credential」を、ターミナルのプログラムにそのままの文字で出力（呼び出したのは「node」、その親は「claude」。この名前は未確認）"
            val j = org.json.JSONObject().put("id", "AQ==").put("text", text).put("until", System.currentTimeMillis() / 1000.0 + 100).put("lock", "AQ==")
            asked = Question.read(j.toString().toByteArray())
        }
    }

    private companion object { val NO_SERVER = Told.Bad("中継サーバーにつながりません。通信を確かめてください") }
}
