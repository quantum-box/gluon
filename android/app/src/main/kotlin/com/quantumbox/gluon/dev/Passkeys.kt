package com.quantumbox.gluon.dev

import android.app.PendingIntent
import android.content.Intent
import android.os.CancellationSignal
import android.os.OutcomeReceiver
import androidx.annotation.RequiresApi
import androidx.credentials.GetCredentialResponse
import androidx.credentials.GetPublicKeyCredentialOption
import androidx.credentials.PublicKeyCredential
import androidx.credentials.exceptions.ClearCredentialException
import androidx.credentials.exceptions.CreateCredentialException
import androidx.credentials.exceptions.CreateCredentialUnsupportedException
import androidx.credentials.exceptions.GetCredentialException
import androidx.credentials.provider.BeginCreateCredentialRequest
import androidx.credentials.provider.BeginCreateCredentialResponse
import androidx.credentials.provider.BeginGetCredentialRequest
import androidx.credentials.provider.BeginGetCredentialResponse
import androidx.credentials.provider.BeginGetPublicKeyCredentialOption
import androidx.credentials.provider.CallingAppInfo
import androidx.credentials.provider.CredentialProviderService
import androidx.credentials.provider.PendingIntentHandler
import androidx.credentials.provider.ProviderClearCredentialStateRequest
import androidx.credentials.provider.PublicKeyCredentialEntry
import java.util.Base64
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

/** What a browser and a site say to each other about a passkey: the JSON of WebAuthn. */
object Passkeys {
    /** Null if it is not for a page with TLS, or cannot be understood. [origin] is where the page is from. */
    fun read(json: String, origin: String, hash: ByteArray): SignIn? = try {
        val o = JSONObject(json)
        val host = origin.takeIf { it.startsWith("https://") }?.removePrefix("https://")?.substringBefore(':')
        val allowed = o.optJSONArray("allowCredentials") ?: JSONArray()
        if (host.isNullOrEmpty() || hash.size != 32) null
        else SignIn(if (o.has("rpId")) o.getString("rpId") else host, hash, List(allowed.length()) { Base64.getUrlDecoder().decode(allowed.getJSONObject(it).getString("id")) })
    } catch (_: JSONException) { null } catch (_: IllegalArgumentException) { null }

    fun write(credential: ByteArray, s: Signed): String {
        fun text(b: ByteArray) = Base64.getUrlEncoder().withoutPadding().encodeToString(b)
        val answer = JSONObject().put("authenticatorData", text(s.authenticator)).put("signature", text(s.signature)).put("userHandle", text(s.user))
            .put("clientDataJSON", text("{}".toByteArray())) // the browser puts in its own, whose hash was signed
        return JSONObject().put("id", text(credential)).put("rawId", text(credential)).put("type", "public-key").put("authenticatorAttachment", "platform")
            .put("clientExtensionResults", JSONObject()).put("response", answer).toString()
    }

    /** The browsers in the form that Android compares the caller with. */
    fun trusted(): String {
        fun signed(c: String) = JSONObject().put("build", "release").put("cert_fingerprint_sha256", c.uppercase().chunked(2).joinToString(":"))
        val apps = Browsers.known.map { (app, by) ->
            JSONObject().put("type", "android").put("info", JSONObject().put("package_name", app).put("signatures", JSONArray(by.map(::signed))))
        }
        return JSONObject().put("apps", JSONArray(apps)).toString()
    }
}

/** Says beside the other passkeys of the phone that there is Gluon. As [FillService], it opens nothing and does not say whether anything fits. */
@RequiresApi(34)
class PasskeyService : CredentialProviderService() {
    override fun onBeginGetCredentialRequest(
        request: BeginGetCredentialRequest, cancel: CancellationSignal, callback: OutcomeReceiver<BeginGetCredentialResponse, GetCredentialException>,
    ) {
        val answer = BeginGetCredentialResponse.Builder()
        val asked = request.beginGetCredentialOptions.filterIsInstance<BeginGetPublicKeyCredentialOption>().firstOrNull()
        // An app that is no browser gets nothing: that it belongs to a site is not checked yet.
        if (asked != null && request.callingAppInfo?.packageName?.let { Browsers.has(this, it) } == true) {
            // Android adds what is asked for to it, which is why it has to be one that can be changed.
            val open = PendingIntent.getActivity(this, 2, Intent(this, PasskeyActivity::class.java), PendingIntent.FLAG_MUTABLE or PendingIntent.FLAG_CANCEL_CURRENT)
            answer.addCredentialEntry(PublicKeyCredentialEntry.Builder(this, getString(R.string.passkey_choose), open, asked).build())
        }
        callback.onResult(answer.build())
    }

    /** Items are changed only on the Mac. */
    override fun onBeginCreateCredentialRequest(
        request: BeginCreateCredentialRequest, cancel: CancellationSignal, callback: OutcomeReceiver<BeginCreateCredentialResponse, CreateCredentialException>,
    ) = callback.onError(CreateCredentialUnsupportedException())

    override fun onClearCredentialStateRequest(
        request: ProviderClearCredentialStateRequest, cancel: CancellationSignal, callback: OutcomeReceiver<Void?, ClearCredentialException>,
    ) = callback.onResult(null)
}

/** Asks the owner and signs in with the passkey that was chosen. */
@RequiresApi(34)
class PasskeyActivity : ChoosingActivity<Passkey>() {
    private lateinit var asked: SignIn

    override val nothing = R.string.passkey_nothing

    override fun read(): Boolean {
        val request = PendingIntentHandler.retrieveProviderGetCredentialRequest(intent) ?: return false
        val option = request.credentialOptions.filterIsInstance<GetPublicKeyCredentialOption>().firstOrNull() ?: return false
        asked = Passkeys.read(option.requestJson, page(request.callingAppInfo) ?: return false, option.clientDataHash ?: return false) ?: return false
        return true
    }
    /** Only one of the known browsers may say which page it shows. */
    private fun page(app: CallingAppInfo) = try { app.getOrigin(Passkeys.trusted()) } catch (_: IllegalStateException) { null }

    override suspend fun find(vault: PhoneVault) = vault.passkeys(asked)
    override fun names(one: Passkey) = one.title to one.user
    override suspend fun give(vault: PhoneVault, one: Passkey): Intent {
        val answer = GetCredentialResponse(PublicKeyCredential(Passkeys.write(one.credential.b, vault.sign(asked, one))))
        return Intent().also { PendingIntentHandler.setGetCredentialResponse(it, answer) }
    }
}
