package com.quantumbox.gluon.dev

import java.io.File
import java.io.IOException
import java.math.BigInteger
import java.net.URI
import java.security.GeneralSecurityException
import java.security.KeyFactory
import java.security.spec.ECPrivateKeySpec
import java.util.Base64
import javax.crypto.KeyAgreement
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assume.assumeNotNull
import org.junit.Test

class TalkTest {
    private val v = JSONObject(File("../../phone-vectors.json").readText())
    private fun data(name: String) = Base64.getDecoder().decode(v.getString(name))
    private val pair = Pair.read(v.getString("code"))!!

    @Test fun `it speaks as the Mac does`() {
        assertEquals(listOf("hello", "question", "answer").map(v::getString), listOf(Letter.hello, Letter.question, Letter.answer).map(pair::place))
        val bytes = pair.open(data("letter"), Letter.question)
        val q = Question.read(bytes)!!
        assertEquals(v.getString("text"), q.text)
        assertEquals(1_800_000_000.5, q.until, 0.0)
        val key = KeyFactory.getInstance("EC").generatePrivate(ECPrivateKeySpec(BigInteger(1, data("phone")), P256.curve))
        val shared = KeyAgreement.getInstance("ECDH").run { init(key); doPhase(P256.read(q.lock), true); generateSecret() }
        assertArrayEquals(data("yes"), Yes.make(shared, bytes, data("more"), data("nonce")))
        assertArrayEquals(q.lock, P256.write(P256.read(q.lock)))
    }

    @Test fun `letters are of one size and of one kind`() {
        val a = pair.seal(ByteArray(3) { 'x'.code.toByte() }, Letter.answer)
        assertEquals(a.size, pair.seal(ByteArray(900), Letter.answer).size)
        assertEquals("xxx", String(pair.open(a, Letter.answer)).trimEnd())
        assertThrows(GeneralSecurityException::class.java) { pair.open(a, Letter.question) }
    }

    @Test fun `only a right code is read`() {
        val c = v.getString("code")
        assertNotNull(Pair.read(c))
        for (bad in listOf("", "x", "gluon-phone:1:YQ==:https://relay.example", c.replace("https", "http"), "$c/path", "$c?a", c.replace("https://", "https://a@"), c.replace(":1:", ":2:"))) assertNull(bad, Pair.read(bad))
    }

    @Test fun `the Mac says yes to this phone once`() {
        val letters = mutableMapOf<String, ByteArray>()
        val box = object : Mailbox {
            override fun put(letter: ByteArray, place: String) { letters[place] = letter }
            override fun take(place: String) = letters[place]
            override fun remove(place: String) { letters.remove(place) }
        }
        val key = object : PhoneKey {
            override val public = ByteArray(0)
            override suspend fun agree(partners: List<java.security.PublicKey>) = emptyList<ByteArray>()
        }
        val phone = Approver(pair, key, box)
        assertEquals(false, phone.welcomed())
        letters[pair.place(Letter.welcome)] = pair.seal(ByteArray(0), Letter.hello)
        assertEquals("another kind of letter", false, phone.welcomed())
        letters[pair.place(Letter.welcome)] = pair.seal(ByteArray(0), Letter.welcome)
        assertEquals(true, phone.welcomed())
        assertEquals(false, phone.welcomed())
    }

    @Test fun `it is also found beside the code for syncing`() {
        val c = v.getString("code")
        assertEquals(c, Pair.beside("gluon-sync:1:AQID $c")!!.code)
        for (none in listOf(c, "gluon-sync:1:AQID", "gluon-sync:1:AQID x", "")) assertNull(none, Pair.beside(none))
        assertNull(Pair.read("gluon-sync:1:AQID $c"))
        assertEquals(c, Pair.beside("gluon-sync:1:AQID $c gluon-same:1:BAUG")!!.code)
        assertNull(Pair.beside("gluon-sync:1:AQID gluon-same:1:BAUG"))
        for (some in listOf("gluon-sync:1:AQID $c gluon-same:1:BAUG", "gluon-sync:1:AQID gluon-same:1:BAUG")) assertEquals(listOf<Byte>(4, 5, 6), PhoneSync.hint(some)!!.toList())
        for (none in listOf("gluon-sync:1:AQID $c", "gluon-same:1:BAUG", "gluon-sync:1:AQID gluon-same:2:BAUG", "gluon-sync:1:AQID gluon-same:1:?")) assertNull(none, PhoneSync.hint(none))
        assertEquals(listOf<Byte>(1, 2, 3), PhoneSync.read("gluon-sync:1:AQID $c")!!.toList())
    }

    @Test fun `a point off the curve is refused`() {
        val good = Question.read(pair.open(data("letter"), Letter.question))!!.lock
        assertThrows(GeneralSecurityException::class.java) { P256.read(good.copyOf().also { it[64] = (it[64] + 1).toByte() }) }
        assertThrows(GeneralSecurityException::class.java) { P256.read(good.copyOf(33)) }
    }

    /** Only with GLUON_RELAY, the address of `node relay/start.mjs`. */
    @Test fun `a real server carries a letter`() {
        val at = System.getenv("GLUON_RELAY")
        assumeNotNull(at)
        val (relay, place) = Relay(URI(at)) to "00000000000000000000000000000001"
        relay.put(byteArrayOf(1, 2), place)
        assertArrayEquals(byteArrayOf(1, 2), relay.take(place))
        assertThrows(IOException::class.java) { relay.wake("x".repeat(40), place) } // this one has no key for it, and says so
        relay.wakeNoMore(place)
    }
}
