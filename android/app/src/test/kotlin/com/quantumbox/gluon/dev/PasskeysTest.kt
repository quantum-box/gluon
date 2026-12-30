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
