package com.quantumbox.gluon.dev

import android.app.PendingIntent
import android.content.Intent
import android.os.CancellationSignal
import android.os.OutcomeReceiver
import androidx.annotation.RequiresApi
import androidx.credentials.CreatePublicKeyCredentialRequest
import androidx.credentials.CreatePublicKeyCredentialResponse
import androidx.credentials.GetCredentialResponse
import androidx.credentials.GetPublicKeyCredentialOption
import androidx.credentials.PublicKeyCredential
import androidx.credentials.exceptions.ClearCredentialException
import androidx.credentials.exceptions.CreateCredentialException
import androidx.credentials.exceptions.CreateCredentialUnsupportedException
import androidx.credentials.exceptions.GetCredentialException
import androidx.credentials.exceptions.domerrors.InvalidStateError
import androidx.credentials.exceptions.publickeycredential.CreatePublicKeyCredentialDomException
import androidx.credentials.provider.BeginCreateCredentialRequest
import androidx.credentials.provider.BeginCreateCredentialResponse
import androidx.credentials.provider.BeginCreatePublicKeyCredentialRequest
import androidx.credentials.provider.BeginGetCredentialRequest
import androidx.credentials.provider.BeginGetCredentialResponse
import androidx.credentials.provider.BeginGetPublicKeyCredentialOption
import androidx.credentials.provider.CallingAppInfo
import androidx.credentials.provider.CreateEntry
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

    /** As [read], for a new one. */
    fun readNew(json: String, origin: String, hash: ByteArray): NewPasskey? = try {
        val o = JSONObject(json)
        val site = o.getJSONObject("rp").optString("id").ifEmpty { null }
        val user = o.getJSONObject("user")
        fun all(name: String) = (o.optJSONArray(name) ?: JSONArray()).let { a -> List(a.length(), a::getJSONObject) }
        val host = origin.takeIf { it.startsWith("https://") }?.removePrefix("https://")?.substringBefore(':')
        if (host.isNullOrEmpty() || hash.size != 32) null
        else NewPasskey(
            site ?: host, user.getString("name"), Base64.getUrlDecoder().decode(user.getString("id")), all("excludeCredentials").map { Base64.getUrlDecoder().decode(it.getString("id")) },
            // None at all means, in WebAuthn, that the site takes the usual two.
            all("pubKeyCredParams").filter { it.optString("type") == "public-key" }.map { it.getInt("alg") }.ifEmpty { listOf(ES256) })
    } catch (_: JSONException) { null } catch (_: IllegalArgumentException) { null }

    fun write(m: MadePasskey): String {
        fun text(b: ByteArray) = Base64.getUrlEncoder().withoutPadding().encodeToString(b)
        // The vault writes it last, with its length in one byte, and its own end is the key: two numbers of 32 bytes.
        val name = "authData".toByteArray()
        val at = (0..m.attestation.size - name.size - 2).firstOrNull { i -> name.indices.all { m.attestation[i + it] == name[it] } } ?: throw BadMessage()
        val data = m.attestation.copyOfRange(at + name.size + 2, m.attestation.size)
        if (m.attestation[at + name.size] != 0x58.toByte() || data.size != m.attestation[at + name.size + 1].toInt() and 255 || data.size < 37 + 77) throw BadMessage()
        val key = P256 + data.copyOfRange(data.size - 67, data.size - 35) + data.copyOfRange(data.size - 32, data.size)
        val answer = JSONObject().put("attestationObject", text(m.attestation)).put("authenticatorData", text(data)).put("publicKey", text(key)).put("publicKeyAlgorithm", ES256)
            .put("transports", JSONArray(listOf("internal"))).put("clientDataJSON", text("{}".toByteArray())) // as below
        return JSONObject().put("id", text(m.credential)).put("rawId", text(m.credential)).put("type", "public-key").put("authenticatorAttachment", "platform")
            .put("clientExtensionResults", JSONObject()).put("response", answer).toString()
    }
    private const val ES256 = -7
    /** What stands before the two numbers of a key on this curve, in the form of X.509. */
    private val P256 = "3059301306072a8648ce3d020106082a8648ce3d03010703420004".chunked(2).map { it.toInt(16).toByte() }.toByteArray()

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

    /** Whether this phone may save anything shows only once the vault is open. */
    override fun onBeginCreateCredentialRequest(
        request: BeginCreateCredentialRequest, cancel: CancellationSignal, callback: OutcomeReceiver<BeginCreateCredentialResponse, CreateCredentialException>,
    ) {
        if (request !is BeginCreatePublicKeyCredentialRequest || request.callingAppInfo?.packageName?.let { Browsers.has(this, it) } != true) return callback.onError(CreateCredentialUnsupportedException())
        val open = PendingIntent.getActivity(this, 4, Intent(this, NewPasskeyActivity::class.java), PendingIntent.FLAG_MUTABLE or PendingIntent.FLAG_CANCEL_CURRENT)
        callback.onResult(BeginCreateCredentialResponse.Builder().addCreateEntry(CreateEntry(getString(R.string.passkey_place), open)).build())
    }

    override fun onClearCredentialStateRequest(
        request: ProviderClearCredentialStateRequest, cancel: CancellationSignal, callback: OutcomeReceiver<Void?, ClearCredentialException>,
    ) = callback.onResult(null)
}

/** Only one of the known browsers may say which page it shows. */
private fun CallingAppInfo.page() = try { getOrigin(Passkeys.trusted()) } catch (_: IllegalStateException) { null }

/** Asks the owner and signs in with the passkey that was chosen. */
@RequiresApi(34)
class PasskeyActivity : ChoosingActivity<Passkey>() {
    private lateinit var asked: SignIn

    override val nothing = R.string.passkey_nothing

    override fun read(): Boolean {
        val request = PendingIntentHandler.retrieveProviderGetCredentialRequest(intent) ?: return false
        val option = request.credentialOptions.filterIsInstance<GetPublicKeyCredentialOption>().firstOrNull() ?: return false
        asked = Passkeys.read(option.requestJson, request.callingAppInfo.page() ?: return false, option.clientDataHash ?: return false) ?: return false
        return true
    }
    override suspend fun find(vault: PhoneVault) = vault.passkeys(asked)
    override fun names(one: Passkey) = one.title to one.user
    override suspend fun give(vault: PhoneVault, one: Passkey): Intent {
        val answer = GetCredentialResponse(PublicKeyCredential(Passkeys.write(one.credential.b, vault.sign(asked, one))))
        return Intent().also { PendingIntentHandler.setGetCredentialResponse(it, answer) }
    }
}

/** Asks the owner, and makes a passkey for the site. */
@RequiresApi(34)
class NewPasskeyActivity : ChoosingActivity<Login>() {
    private lateinit var asked: NewPasskey
    override val saves = true
    override val prompt get() = getString(R.string.passkey_make, asked.site.visible)
    override val nothing = R.string.passkey_cannot

    override fun read(): Boolean {
        val request = PendingIntentHandler.retrieveProviderCreateCredentialRequest(intent) ?: return false
        val wanted = request.callingRequest as? CreatePublicKeyCredentialRequest ?: return false
        asked = Passkeys.readNew(wanted.requestJson, request.callingAppInfo.page() ?: return false, wanted.clientDataHash ?: return false) ?: return false
        return true
    }
    override fun refused() = if (PhoneVault.canMake(asked)) null else R.string.passkey_cannot

    override suspend fun find(vault: PhoneVault): List<Login>? {
        if (!vault.syncs()) throw Trouble(R.string.save_copy)
        val new = vault.make(asked)
        answer = Intent().also {
            if (new != null) PendingIntentHandler.setCreateCredentialResponse(it, CreatePublicKeyCredentialResponse(Passkeys.write(new)))
            // The owner agreed to tell the site that there is a passkey here already.
            else PendingIntentHandler.setCreateCredentialException(it, CreatePublicKeyCredentialDomException(InvalidStateError()))
        }
        if (new != null) send(vault)
        return null
    }
    override fun names(one: Login) = one.title to one.user
    override suspend fun give(vault: PhoneVault, one: Login) = Intent()
}
