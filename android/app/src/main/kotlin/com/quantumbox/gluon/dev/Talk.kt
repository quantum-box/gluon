// The same letters as apple/PhoneLink/Talk.swift, where the reasons are. Both are checked with phone-vectors.json.
package com.quantumbox.gluon.dev

import java.io.IOException
import java.math.BigInteger
import java.net.URI
import java.security.AlgorithmParameters
import java.security.GeneralSecurityException
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.PublicKey
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec
import org.json.JSONException
import org.json.JSONObject

interface Mailbox {
    fun put(letter: ByteArray, place: String)
    fun take(place: String): ByteArray?
    fun remove(place: String)
}

/** `welcome` is empty: the Mac's owner has said yes to this phone. */
enum class Letter { hello, question, answer, welcome }

/** What was read from the Mac's screen. It cannot say yes: that takes the key inside this phone. */
class Pair private constructor(private val secret: ByteArray, val relay: URI, val code: String) {
    fun place(l: Letter): String = key("place", l).copyOf(16).joinToString("") { "%02x".format(it) }

    fun seal(text: ByteArray, l: Letter): ByteArray =
        seal(key("letter", l), text.copyOf((text.size / 2048 + 1) * 2048).also { it.fill(' '.code.toByte(), text.size) })

    fun open(letter: ByteArray, l: Letter): ByteArray = open(key("letter", l), letter)

    private fun key(use: String, l: Letter) = hkdf(secret, ByteArray(0), "gluon phone $use ${l.name}")

    companion object {
        /** The one that stands after another code, in a picture that serves for both. */
        fun beside(code: String): Pair? = code.trim().split(Regex("\\s+")).takeIf { it.size == 2 }?.let { read(it[1]) }

        fun read(code: String): Pair? {
            val parts = code.split(":", limit = 4)
            if (parts.size != 4 || parts[0] != "gluon-phone" || parts[1] != "1") return null
            return try {
                val u = URI(parts[3])
                val good = u.scheme == "https" && !u.host.isNullOrEmpty() && u.rawUserInfo == null && u.rawPath in listOf("", "/") && u.rawQuery == null && u.rawFragment == null
                val secret = Base64.getDecoder().decode(parts[2])
                if (good && secret.size == 32) Pair(secret, u, code) else null
            } catch (_: Exception) { null }
        }
    }
}

/** A question as it arrived. The answer covers every byte of it. */
class Question private constructor(val bytes: ByteArray, val id: String, val text: String, val until: Double, val lock: ByteArray, val half: ByteArray?) {
    override fun equals(other: Any?) = other is Question && other.bytes.contentEquals(bytes)
    override fun hashCode() = bytes.contentHashCode()

    companion object {
        fun read(bytes: ByteArray): Question? = try {
            val j = JSONObject(String(bytes, Charsets.UTF_8))
            Question(bytes, j.getString("id"), j.getString("text"), j.getDouble("until"), unbase(j.getString("lock")), if (j.has("half")) unbase(j.getString("half")) else null)
        } catch (_: JSONException) { null } catch (_: IllegalArgumentException) { null }
    }
}

/** The key inside the phone. Using it takes the owner's face or finger, once for all of [partners]. */
interface PhoneKey {
    val public: ByteArray
    suspend fun agree(partners: List<PublicKey>): List<ByteArray>
}

/** The phone's side. */
class Approver(private val pair: Pair, private val key: PhoneKey, private val box: Mailbox) {
    fun hello(name: String) = send(JSONObject().put("key", base(key.public)).put("name", name), Letter.hello)

    /** Whether the Mac's owner has said yes to this phone. Says so once. */
    fun welcomed(): Boolean {
        val place = pair.place(Letter.welcome)
        val letter = box.take(place) ?: return false
        try { pair.open(letter, Letter.welcome) } catch (_: GeneralSecurityException) { return false }
        try { box.remove(place) } catch (_: IOException) {}
        return true
    }

    /** Null if there is none, or none that could still be answered. */
    fun question(now: Double = System.currentTimeMillis() / 1000.0): Question? {
        val letter = box.take(pair.place(Letter.question)) ?: return null
        val bytes = try { pair.open(letter, Letter.question) } catch (_: GeneralSecurityException) { return null }
        return Question.read(bytes)?.takeIf { it.until > now }
    }

    /** Gives back what is to be sent, since only asking the owner belongs on the main thread. */
    suspend fun allow(q: Question): JSONObject {
        val shared = key.agree(listOfNotNull(q.lock, q.half).map(P256::read))
        return JSONObject().put("id", q.id).put("yes", base(Yes.make(shared[0], q.bytes, shared.getOrElse(1) { ByteArray(0) })))
    }

    fun refuse(q: Question): JSONObject = JSONObject().put("id", q.id)

    fun answer(j: JSONObject) = send(j, Letter.answer)

    private fun send(j: JSONObject, l: Letter) = box.put(pair.seal(j.toString().toByteArray(), l), pair.place(l))
}

object Yes {
    fun make(shared: ByteArray, question: ByteArray, more: ByteArray, nonce: ByteArray? = null): ByteArray =
        seal(hkdf(shared, MessageDigest.getInstance("SHA-256").digest(question), "gluon phone yes"), more, nonce)
}

object P256 {
    val curve: ECParameterSpec = AlgorithmParameters.getInstance("EC").run {
        init(ECGenParameterSpec("secp256r1"))
        getParameterSpec(ECParameterSpec::class.java)
    }

    /** 04, x, y */
    fun read(b: ByteArray): PublicKey {
        if (b.size != 65 || b[0] != 4.toByte()) throw GeneralSecurityException("not a point")
        val point = ECPoint(BigInteger(1, b.copyOfRange(1, 33)), BigInteger(1, b.copyOfRange(33, 65)))
        val (x, y) = point.affineX to point.affineY
        val p = (curve.curve.field as java.security.spec.ECFieldFp).p
        if (x >= p || y >= p || (y * y - (x * x * x + curve.curve.a * x + curve.curve.b)).mod(p) != BigInteger.ZERO) throw GeneralSecurityException("not on the curve")
        return KeyFactory.getInstance("EC").generatePublic(ECPublicKeySpec(point, curve))
    }
    fun write(k: PublicKey): ByteArray {
        val w = (k as ECPublicKey).w
        return byteArrayOf(4) + fixed(w.affineX) + fixed(w.affineY)
    }
    private fun fixed(n: BigInteger): ByteArray = n.toByteArray().let { if (it.size > 32) it.copyOfRange(it.size - 32, it.size) else ByteArray(32 - it.size) + it }
}

private fun base(b: ByteArray): String = Base64.getEncoder().encodeToString(b)
private fun unbase(s: String): ByteArray = Base64.getDecoder().decode(s)

/** 32 bytes, so one round is enough. */
private fun hkdf(secret: ByteArray, salt: ByteArray, info: String): ByteArray {
    fun mac(k: ByteArray, d: ByteArray) = Mac.getInstance("HmacSHA256").run { init(SecretKeySpec(k, "HmacSHA256")); doFinal(d) }
    return mac(mac(if (salt.isEmpty()) ByteArray(32) else salt, secret), info.toByteArray() + 1)
}

private const val CHACHA = "ChaCha20-Poly1305"

/** The nonce goes before the text, as CryptoKit has it. Only the tests choose one. */
private fun seal(key: ByteArray, text: ByteArray, nonce: ByteArray? = null): ByteArray {
    val n = nonce ?: ByteArray(12).also { java.security.SecureRandom().nextBytes(it) }
    return n + Cipher.getInstance(CHACHA).run { init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "ChaCha20"), IvParameterSpec(n)); doFinal(text) }
}
private fun open(key: ByteArray, sealed: ByteArray): ByteArray {
    if (sealed.size < 28) throw GeneralSecurityException("too short")
    return Cipher.getInstance(CHACHA).run { init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "ChaCha20"), IvParameterSpec(sealed, 0, 12)); doFinal(sealed, 12, sealed.size - 12) }
}
