package com.quantumbox.gluon.dev

import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class PasskeysTest {
    private val hash = ByteArray(32) { 7 }
    private val page = "https://login.example.com"

    @Test fun `what a site asks for is understood`() {
        val asked = Passkeys.read("""{"challenge":"AAAA","rpId":"example.com","allowCredentials":[{"type":"public-key","id":"-_8"}],"userVerification":"preferred"}""", page, hash)!!
        assertEquals("example.com", asked.site)
        assertArrayEquals(hash, asked.hash)
        assertEquals(1, asked.allowed.size)
        assertArrayEquals(byteArrayOf(-5, -1), asked.allowed[0])
        val short = Passkeys.read("""{"challenge":"AAAA"}""", "$page:8443", hash)!!
        assertEquals("the page itself, if no site is named", "login.example.com", short.site)
        assertEquals(0, short.allowed.size)
    }

    @Test fun `anything else is not answered`() {
        val good = """{"rpId":"example.com"}"""
        for (from in listOf("http://example.com", "android:apk-key-hash:AAAA", "", "https://")) assertNull(from, Passkeys.read(good, from, hash))
        for (bad in listOf("", "[]", """{"allowCredentials":[{"type":"public-key"}]}""", """{"allowCredentials":[{"id":"%%%"}]}""")) assertNull(bad, Passkeys.read(bad, page, hash))
        assertNull(Passkeys.read(good, page, ByteArray(31)))
    }

    @Test fun `the answer has the form of WebAuthn`() {
        val o = JSONObject(Passkeys.write(byteArrayOf(-5, -1), Signed(byteArrayOf(1), byteArrayOf(2, 3), byteArrayOf(4))))
        assertEquals(listOf("-_8", "-_8", "public-key"), listOf("id", "rawId", "type").map(o::getString))
        val r = o.getJSONObject("response")
        assertEquals(listOf("AQ", "AgM", "BA"), listOf("userHandle", "authenticatorData", "signature").map(r::getString))
        assertEquals("e30", r.getString("clientDataJSON"))
        assertEquals(0, o.getJSONObject("clientExtensionResults").length())
    }

    @Test fun `what a site asks for a new one is understood`() {
        fun ask(more: String = "", rp: String = """{"id":"example.com","name":"Example"}""", id: String = "-_8") =
            Passkeys.readNew("""{"rp":$rp,"user":{"id":"$id","name":"hanako","displayName":"Hanako"},"challenge":"AAAA"$more}""", page, hash)
        val n = ask(""","pubKeyCredParams":[{"type":"public-key","alg":-7},{"type":"public-key","alg":-257},{"type":"other","alg":-8}],"excludeCredentials":[{"type":"public-key","id":"AQ"}]""")!!
        assertEquals(listOf("example.com", "hanako", listOf(-7, -257)), listOf(n.site, n.user, n.algorithms))
        assertArrayEquals(byteArrayOf(-5, -1), n.handle)
        assertArrayEquals(byteArrayOf(1), n.excluded.single())
        assertEquals(listOf(7, 257), n.values[3])
        val short = ask(rp = """{"name":"Example"}""")!!
        assertEquals("the page itself, and the usual kind", "login.example.com" to listOf(-7), short.site to short.algorithms)
        assertNull(ask(id = "%%"))
        assertNull(Passkeys.readNew("""{"rp":{},"user":{"id":"AQ","name":"x"}}""", "http://example.com", hash))
        for (bad in listOf("", "{}", """{"rp":{"id":"example.com"}}""")) assertNull(bad, Passkeys.readNew(bad, page, hash))
    }

    @Test fun `a new one is told in the form of WebAuthn`() {
        val (x, y) = ByteArray(32) { 1 } to ByteArray(32) { 2 }
        fun hex(s: String) = s.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
        val data = ByteArray(37 + 16 + 2 + 16) { 9 } + hex("a5010203262001215820") + x + hex("225820") + y
        val all = hex("a363666d74646e6f6e656761747453746d74a0686175746844617461") + byteArrayOf(0x58, data.size.toByte()) + data
        val o = JSONObject(Passkeys.write(MadePasskey(byteArrayOf(-5, -1), all)))
        assertEquals("-_8", o.getString("id"))
        val r = o.getJSONObject("response")
        fun bytes(name: String) = java.util.Base64.getUrlDecoder().decode(r.getString(name))
        assertArrayEquals(all, bytes("attestationObject"))
        assertArrayEquals(data, bytes("authenticatorData"))
        assertEquals(-7, r.getInt("publicKeyAlgorithm"))
        val key = bytes("publicKey")
        assertEquals(91, key.size)
        assertArrayEquals(x + y, key.copyOfRange(27, 91))
        try {
            Passkeys.write(MadePasskey(byteArrayOf(1), all.copyOf(all.size - 1)))
            org.junit.Assert.fail("cut off")
        } catch (_: BadMessage) {}
    }

    @Test fun `Android is told the same browsers`() {
        val apps = JSONObject(Passkeys.trusted()).getJSONArray("apps")
        val told = (0 until apps.length()).associate { i ->
            val info = apps.getJSONObject(i).getJSONObject("info")
            val by = info.getJSONArray("signatures")
            info.getString("package_name") to (0 until by.length()).map { by.getJSONObject(it).getString("cert_fingerprint_sha256").replace(":", "").lowercase() }
        }
        assertEquals(Browsers.known, told)
        assertEquals(95, apps.getJSONObject(0).getJSONObject("info").getJSONArray("signatures").getJSONObject(0).getString("cert_fingerprint_sha256").length)
    }

    @Test fun `only passkeys are offered`() {
        val names = Regex("capability name=\"([^\"]+)\"").findAll(File("src/main/res/xml/passkeys.xml").readText()).map { it.groupValues[1] }.toList()
        assertEquals(listOf("androidx.credentials.TYPE_PUBLIC_KEY_CREDENTIAL"), names)
    }
}
