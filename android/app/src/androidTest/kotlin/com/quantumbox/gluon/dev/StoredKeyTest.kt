package com.quantumbox.gluon.dev

import android.security.keystore.UserNotAuthenticatedException
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.spec.ECGenParameterSpec
import java.util.Base64
import javax.crypto.KeyAgreement
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/** Needs a phone with a finger set up, and somebody to touch it: android/test-key.sh */
@RunWith(AndroidJUnit4::class)
class StoredKeyTest {
    private val pair = Pair.read("gluon-phone:1:${"A".repeat(43)}=:https://relay.example")!!
    private val letters = mutableMapOf<String, ByteArray>()
    private val box = object : Mailbox {
        override fun put(letter: ByteArray, place: String) { letters[place] = letter }
        override fun take(place: String) = letters[place]
        override fun remove(place: String) { letters.remove(place) }
    }
    private fun pairOfKeys() = KeyPairGenerator.getInstance("EC").run { initialize(ECGenParameterSpec("secp256r1")); generateKeyPair() }

    @After fun clean() = StoredKey.remove()

    @Test fun nobodyIsAskedForThePublicKeyAndNothingWorksWithoutTheOwner() {
        StoredKey.make()
        assertEquals(65, StoredKey.public().size)
        Thread.sleep(11_000) // the phone may just have been unlocked with the finger
        val key = KeyStore.getInstance("AndroidKeyStore").run { load(null); getKey("agree", null) }
        assertThrows(UserNotAuthenticatedException::class.java) {
            KeyAgreement.getInstance("ECDH", "AndroidKeyStore").run { init(key); doPhase(pairOfKeys().public, true); generateSecret() }
        }
    }

    @Test fun aFingerMakesTheYesThatTheMacExpects() {
        StoredKey.make()
        val (mac, half) = pairOfKeys() to pairOfKeys()
        val b64 = Base64.getEncoder()
        val q = JSONObject().put("id", "AQ==").put("text", "x").put("until", System.currentTimeMillis() / 1000.0 + 100)
            .put("lock", b64.encodeToString(P256.write(mac.public))).put("half", b64.encodeToString(P256.write(half.public)))
        box.put(pair.seal(q.toString().toByteArray(), Letter.question), pair.place(Letter.question))
        ActivityScenario.launch(MainActivity::class.java).use { s ->
            var activity: MainActivity? = null
            s.onActivity { activity = it }
            val approver = Approver(pair, StoredKey.on(activity!!), box)
            val asked = approver.question()!!
            approver.answer(runBlocking { withContext(Dispatchers.Main) { approver.allow(asked) } })
            val a = JSONObject(String(pair.open(letters[pair.place(Letter.answer)]!!, Letter.answer)))
            val yes = Base64.getDecoder().decode(a.getString("yes"))
            val phone = P256.read(StoredKey.public())
            fun shared(k: java.security.KeyPair) = KeyAgreement.getInstance("ECDH").run { init(k.private); doPhase(phone, true); generateSecret() }
            assertArrayEquals(yes, Yes.make(shared(mac), asked.bytes, shared(half), yes.copyOf(12)))
            assertTrue(a.getString("id") == "AQ==")
        }
    }
}
