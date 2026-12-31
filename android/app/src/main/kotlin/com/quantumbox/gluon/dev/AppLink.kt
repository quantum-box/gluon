package com.quantumbox.gluon.dev

import android.content.Context
import android.content.pm.PackageManager
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.net.URISyntaxException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONException

/**
 * Whether a site shares its logins with an app. The name of an app proves nothing, as anybody can give any name to theirs. So the
 * site itself has to name the app and the key that signs it: https://developers.google.com/identity/credential-sharing/set-up
 */
object AppLink {
    /** Asks the site. Only for an item that the owner has chosen, or the sites would learn what else is in the vault. */
    suspend fun has(c: Context, origin: String, app: String): Boolean {
        val said = withContext(Dispatchers.IO) { fetch(origin) } ?: return false
        return keys(said, app).any { c.packageManager.hasSigningCertificate(app, it, PackageManager.CERT_INPUT_SHA256) }
    }

    /** Null if the site says nothing. */
    private fun fetch(origin: String): String? {
        val c = URI("$origin/.well-known/assetlinks.json").toURL().openConnection() as HttpURLConnection
        try {
            c.connectTimeout = 10_000
            c.readTimeout = 10_000
            c.instanceFollowRedirects = false // another place does not speak for this site
            c.useCaches = false
            c.setRequestProperty("User-Agent", "Gluon")
            if (c.responseCode != 200) return null
            return c.inputStream.use { it.readUpTo(MAX) }.decodeToString()
        } catch (_: IOException) { throw Trouble(R.string.fill_app_offline) } finally { c.disconnect() }
    }

    /** The SHA-256 of each certificate that [said] names for the logins of [app]. */
    fun keys(said: String, app: String): List<ByteArray> = try {
        val all = JSONArray(said)
        (0 until all.length()).mapNotNull(all::optJSONObject).flatMap { one ->
            val to = one.optJSONObject("target")
            if (LOGINS !in one.optJSONArray("relation").texts() || to?.optString("namespace") != "android_app" || to.optString("package_name") != app) emptyList()
            else to.optJSONArray("sha256_cert_fingerprints").texts().filter(form::matches).map { it.split(':').map { b -> b.toInt(16).toByte() }.toByteArray() }
        }
    } catch (_: JSONException) { emptyList() }
    private fun JSONArray?.texts() = if (this == null) emptyList() else (0 until length()).mapNotNull { opt(it) as? String }

    /** Like `https://example.com`, or null if nothing could be trusted that comes from there. */
    fun origin(site: String): String? = try {
        URI(site).takeIf { it.scheme.equals("https", true) && it.host != null && it.userInfo == null }?.let { "https://" + it.host.lowercase() + if (it.port in listOf(-1, 443)) "" else ":${it.port}" }
    } catch (_: URISyntaxException) { null }

    /** Only to put the likely ones first: `com.github.android` looks like `github.com`. */
    fun looksLike(site: String, app: String): Boolean {
        val names = origin(site)?.substringAfter("://")?.substringBefore(':')?.split('.')?.dropLast(1).orEmpty()
        return app.lowercase().split('.').any { it.length > 2 && it !in COMMON && it in names }
    }

    private const val LOGINS = "delegate_permission/common.get_login_creds"
    private const val MAX = 1024 * 1024
    private val form = Regex("[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){31}")
    private val COMMON = setOf("com", "org", "net", "app", "apps", "www", "android", "mobile", "login", "accounts")
}
