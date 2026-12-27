package com.quantumbox.gluon.dev

import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import org.json.JSONObject

/** Our small server, relay/worker.js. */
class Relay(private val at: URI) : Mailbox {
    override fun put(letter: ByteArray, place: String) { ask("PUT", place, letter) }
    override fun take(place: String): ByteArray? = ask("GET", place)

    /** Which phone to wake when a letter comes to this place. */
    fun wake(token: String, place: String) { ask("PUT", "$place/phone", JSONObject().put("kind", "fcm").put("token", token).toString().toByteArray()) }
    fun wakeNoMore(place: String) { ask("DELETE", "$place/phone") }

    private fun ask(method: String, path: String, body: ByteArray? = null): ByteArray? {
        val c = at.resolve("/v1/$path").toURL().openConnection() as HttpURLConnection
        try {
            c.requestMethod = method
            c.connectTimeout = 10_000 // somebody is waiting
            c.readTimeout = 10_000
            c.instanceFollowRedirects = false
            c.useCaches = false
            if (body != null) {
                c.doOutput = true
                c.setFixedLengthStreamingMode(body.size)
                c.outputStream.use { it.write(body) }
            }
            return when (c.responseCode) {
                204 -> null
                200 -> c.inputStream.use { it.readNBytes(MAX + 1) }.also { if (it.size > MAX) throw IOException("too long") }
                else -> throw IOException("refused")
            }
        } finally { c.disconnect() }
    }

    private companion object { const val MAX = 16 * 1024 }
}
