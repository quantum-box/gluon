package com.quantumbox.gluon.dev

import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import kotlin.math.abs
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

// Passwords that are in known leaks. As apple/AgentCore/Leaks.swift, see docs/adr/0013-leaked-passwords.md.

fun interface LeakAsking {
    /** What the service says about all passwords whose fingerprint begins with these five digits. */
    fun answer(prefix: String): String
}

/** Have I Been Pwned. It learns five digits, which about a thousand leaked passwords share, and our address. */
object PwnedPasswords : LeakAsking {
    private const val MOST = 1024 * 1024
    override fun answer(prefix: String): String {
        if (!Regex("[0-9A-F]{5}").matches(prefix)) throw IOException()
        val c = URI("https://api.pwnedpasswords.com/range/$prefix").toURL().openConnection() as HttpURLConnection
        try {
            c.connectTimeout = 15_000
            c.readTimeout = 15_000
            c.instanceFollowRedirects = false
            c.useCaches = false
            c.setRequestProperty("User-Agent", "Gluon")
            // The length of an answer would tell which one it was, so the service fills it up.
            c.setRequestProperty("Add-Padding", "true")
            if (c.responseCode != 200) throw IOException()
            val all = java.io.ByteArrayOutputStream()
            val some = ByteArray(8192)
            c.inputStream.use { s ->
                while (true) {
                    val n = s.read(some)
                    if (n < 0) break
                    all.write(some, 0, n)
                    if (all.size() > MOST) throw IOException()
                }
            }
            return all.toString(Charsets.UTF_8.name())
        } finally { c.disconnect() }
    }
}

/**
 * Asks only when it is told to, and about the same password once a day at most. An app on a phone does not stay, so what
 * is known is written down with [keep]. It says of sealed items only which ones to look at.
 */
class Leaks(private val service: LeakAsking, stored: Set<String> = emptySet(), private val keep: (Set<String>) -> Unit = {}) {
    private class Known(val found: Boolean, val at: Long)

    /** By the item and its revision, because a change may bring another password. */
    private var known = stored.mapNotNull { s -> s.split(' ').takeIf { it.size == 3 }?.let { (k, f, at) -> at.toLongOrNull()?.let { k to Known(f == "1", it) } } }.toMap()
    private val one = Mutex()

    /** The items whose password was leaked. [ask] goes to the open vault, and fails once it is locked. */
    suspend fun find(now: Long = System.currentTimeMillis() / 1000, ask: suspend (Int, Array<Any>) -> Any): Set<Bytes> = one.withLock {
        class Login(val item: Bytes, val revision: Bytes, val prefix: String) { val key = (item.b + revision.b).joinToString("") { "%02x".format(it) } }
        val all = (ask(PhoneVault.LEAK_PREFIXES, emptyArray()) as List<*>).map { o -> Parts(o!!, 3).let { Login(Bytes(it.bytes()), Bytes(it.bytes()), it.text()) } }
        val keys = all.map { it.key }.toSet()
        known = known.filter { (k, v) -> k in keys && abs(now - v.at) < GOOD }
        try {
            // In no order that says anything.
            for (some in all.filter { it.key !in known }.groupBy { it.prefix }.entries.shuffled().chunked(TOGETHER)) {
                val answers = coroutineScope { some.map { (prefix, logins) -> async(Dispatchers.IO) { logins to service.answer(prefix) } }.awaitAll() }
                for ((logins, text) in answers) for (l in logins) try {
                    val times = Parts(ask(PhoneVault.LEAK_COUNT, arrayOf(l.item.b, l.revision.b, text)), 1).number()
                    known = known + (l.key to Known(times > 0, now))
                } catch (f: Failure) {
                    // Changed meanwhile, so it comes again.
                    if (f.code != Failure.REVISION_CONFLICT && f.code != Failure.NOT_FOUND) throw f
                }
            }
        } finally { keep(known.map { (k, v) -> "$k ${if (v.found) 1 else 0} ${v.at}" }.toSet()) }
        all.filter { known[it.key]?.found == true }.map { it.item }.toSet()
    }

    companion object {
        const val GOOD = 24 * 60 * 60L
        private const val TOGETHER = 6
    }
}
