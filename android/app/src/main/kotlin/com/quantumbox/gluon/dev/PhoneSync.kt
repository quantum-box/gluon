package com.quantumbox.gluon.dev

import androidx.annotation.StringRes
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.util.Base64
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** One request to the sync server, as the vault made it. */
class SyncQuestion(reply: Any) {
    class Send(val access: String?, val body: ByteArray)

    val group: String
    val at: Long
    val pass: String
    val send: Send?

    init {
        val p = Parts(reply, 4)
        group = p.text()
        at = p.number()
        pass = p.text()
        send = p.each(2) { s -> Send((s.next() as? List<*>)?.firstOrNull() as String?, s.bytes()) }.firstOrNull()
    }
}

fun interface SyncServing {
    /** The status and the body. */
    fun ask(q: SyncQuestion): kotlin.Pair<Int, ByteArray>
}

/** What is to be said to the owner, in the owner's words. */
class Trouble(@param:StringRes val text: Int) : Exception()

/** What the same QR code can bring along: this phone may answer the Mac's questions too. */
interface Answering {
    /** Tells the Mac about this phone. Nothing counts yet, and it is no trouble if that fails. */
    suspend fun offer(code: String)
    /** The owner has compared the digits. */
    fun takeUp()
    fun withdraw()
}

/** How this vault stands with the other devices of its owner. */
data class SyncState(val situation: Situation, val devices: List<Device>, val conflicting: Boolean) {
    enum class Situation { Off, On, Waiting, Outdated }
    data class Device(val id: Bytes, val isThis: Boolean) {
        /** Short enough to compare by eye. Tells devices apart, and proves nothing. */
        val number get() = id.b.take(4).joinToString("") { "%02X".format(it) }
    }
}

/**
 * Keeps the vault on this phone in step with the owner's other devices, while it is open. A trial. The same exchange
 * as in apple/AgentCore/Syncer.swift: what is sent, and what becomes of an answer, is up to the vault. Used on one
 * thread, that of the screens.
 */
class PhoneSync(private val scope: CoroutineScope, private val server: SyncServing, private val box: Mailbox, private val pause: Long = 1000) {
    /** Null while the vault is locked. */
    var state by mutableStateOf<SyncState?>(null); private set
    /** Why the last exchange did not end well. */
    var trouble by mutableStateOf<Int?>(null); private set
    /** Why something shared with other people did not arrive. */
    var sharing by mutableStateOf(false); private set
    /** How many items wait for the owner's choice, and how many were left out. */
    var conflicts by mutableStateOf(0); private set
    var left by mutableStateOf(0); private set
    /** The last time that everything was exchanged. */
    var last by mutableStateOf<Long?>(null); private set
    /** To be compared with those on the Mac. */
    var digits by mutableStateOf<String?>(null); private set
    /** Reading a code, or waiting for the Mac to answer it. */
    var working by mutableStateOf(false); private set
    var problem by mutableStateOf<Int?>(null); private set
    val isOn get() = state.let { it != null && it.situation != SyncState.Situation.Off }

    /** The items may be others now. */
    var arrived: suspend () -> Unit = {}
    var answering: Answering? = null

    private class Open(val vault: PhoneVault, val session: Long)
    private var open: Open? = null
    private var exchanging: Job? = null
    private var meeting: Job? = null
    private val hurried = Channel<Unit>(Channel.CONFLATED)
    /** The change in the vault up to which everything was compared. */
    private var seen: Long? = null
    /** Scanned before there was a vault, or while the camera's app was in front and the vault had to be opened again. */
    private var scanned by mutableStateOf<kotlin.Pair<String, Long>?>(null)
    val holds get() = scanned != null

    fun begin(vault: PhoneVault, session: Long) {
        stop()
        val o = Open(vault, session)
        open = o
        exchanging = scope.launch { exchange(o) }
        scanned?.let { (code, until) -> if (System.currentTimeMillis() < until) join(code) }
        scanned = null
    }
    /** At a lock. */
    fun stop() {
        exchanging?.cancel()
        cancel()
        open = null
        state = null
        trouble = null
        sharing = false
        conflicts = 0
        left = 0
        last = null
        seen = null
    }
    /** Without waiting for the next time. */
    fun hurry() { hurried.trySend(Unit) }

    // Exchanging

    private suspend fun exchange(o: Open) {
        var failures = 0
        while (true) {
            var wait = EVERY
            try {
                wait = once(o)
                failures = 0
                trouble = null
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                trouble = said(e)
                wait = minOf(EVERY shl minOf(failures++, 5), LONGEST)
            }
            withTimeoutOrNull(wait) { hurried.receive() }?.let { failures = 0 }
        }
    }

    /** Returns when to look again. */
    private suspend fun once(o: Open): Long {
        if (see(o).situation !in listOf(SyncState.Situation.On, SyncState.Situation.Waiting)) return EVERY
        var came = false
        repeat(REQUESTS) {
            val q = SyncQuestion(o.ask(SYNC_REQUEST))
            val (status, body) = try { withContext(Dispatchers.IO) { server.ask(q) } } catch (_: IOException) { throw Trouble(R.string.sync_unreachable) }
            when (Parts(o.ask(SYNC_ANSWERED, status, body), 1).number()) {
                0L -> { came = true; return@repeat }
                1L -> {}
                2L -> throw Trouble(R.string.sync_unreachable)
                3L -> throw Trouble(R.string.sync_unknown)
                // Until the other device has let this one in, that is all the server can say.
                4L -> if (see(o).situation == SyncState.Situation.Waiting) return SOON else throw Trouble(R.string.sync_shut)
                5L -> throw Trouble(R.string.sync_full)
                6L -> return@repeat // the next of several groups
                else -> throw BadMessage()
            }
            val now = see(o)
            if (now.situation != SyncState.Situation.On) return SOON
            if (now.conflicting) throw Trouble(R.string.sync_conflicting)
            val change = Parts(o.ask(PhoneVault.STATE)).run { next(); number() }
            if (came || change != seen) {
                val p = Parts(o.ask(SYNC_STEP), 7)
                val brought = p.number()
                conflicts = p.count()
                left = p.count() + p.count()
                p.next() // changed here in vain, but nothing can be changed here
                sharing = p.number() != 0L
                val more = p.flag()
                seen = change // what it brought is one more change, and is looked at once more
                came = false
                if (brought > 0) arrived()
                if (more) return@repeat
            }
            last = System.currentTimeMillis()
            return EVERY
        }
        throw Trouble(R.string.sync_unreachable) // a server could say for ever that there is more
    }

    private suspend fun see(o: Open): SyncState {
        val p = Parts(o.ask(SYNC_STATE), 3)
        val situation = SyncState.Situation.entries.getOrNull(p.number().toInt()) ?: throw BadMessage()
        val devices = p.each(3) { d -> SyncState.Device(Bytes(d.bytes()), d.run { number(); flag() }) }
        return SyncState(situation, devices, p.flag()).also { if (open === o) state = it }
    }

    // Joining the Mac

    /** Whatever was read by the camera. */
    fun join(code: String) {
        val o = open ?: run {
            problem = if (read(code) == null) R.string.sync_wrong_code else null
            scanned = if (problem == null) code to System.currentTimeMillis() + MEETING else null
            return
        }
        cancel()
        working = true
        meeting = scope.launch {
            var places = emptyList<String>()
            try {
                val bytes = read(code) ?: throw Trouble(R.string.sync_wrong_code)
                val mine = try { Parts(o.ask(SYNC_JOIN, bytes), 3) } catch (e: Failure) { throw if (e.code == Failure.SYNC_REFUSED) Trouble(R.string.sync_wrong_code) else e }
                val letter = mine.bytes()
                answering?.offer(code) // first, so that the Mac knows of it when it shows the digits
                places = listOf(mine.text(), mine.text())
                try { withContext(Dispatchers.IO) { box.put(letter, places[0]) } } catch (_: IOException) { throw Trouble(R.string.sync_unreachable) }
                val reply = withTimeoutOrNull(MEETING) { answer(places[1]) } ?: throw Trouble(R.string.sync_no_answer)
                digits = Parts(o.ask(SYNC_JOINED, reply), 1).text()
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                problem = said(e)
            } finally {
                if (places.isNotEmpty()) scope.launch(Dispatchers.IO) { for (p in places) try { box.remove(p) } catch (_: IOException) {} }
            }
            working = false
        }
    }
    private suspend fun answer(place: String): ByteArray {
        while (true) {
            try { withContext(Dispatchers.IO) { box.take(place) }?.let { return it } } catch (_: IOException) {}
            delay(pause)
        }
    }

    /** The owner has compared the digits. */
    fun confirm() { if (digits != null) act(SYNC_CONFIRM) }
    /** The items stay. The other devices are not told. */
    fun leave() = act(SYNC_LEAVE)
    private fun act(op: Int) {
        val o = open ?: return
        if (working) return
        working = true
        meeting = scope.launch {
            try {
                o.ask(op)
                if (op == SYNC_CONFIRM) answering?.takeUp()
                digits = null
                problem = null
                seen = null
                see(o)
                hurry()
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                problem = said(e)
            }
            working = false
        }
    }
    fun cancel() {
        meeting?.cancel()
        answering?.withdraw()
        digits = null
        working = false
        problem = null
    }

    /** The owner went back. */
    fun giveUp() { cancel(); scanned = null }

    fun fail(@StringRes why: Int) { problem = why }

    private suspend fun Open.ask(op: Int, vararg values: Any): Any = vault.pass(session, op, *values)

    /** Only for looking at the screens. */
    fun show(s: SyncState, digits: String?) {
        state = s
        this.digits = digits
        last = 1_800_000_000_000
    }

    companion object {
        private const val EVERY = 30_000L
        /** While another device is about to let this one in. */
        private const val SOON = 5_000L
        private const val LONGEST = 10 * 60_000L
        private const val MEETING = 5 * 60_000L
        private const val REQUESTS = 2000
        private const val CODE = "gluon-sync:1:"

        const val SYNC_STATE = 51
        const val SYNC_REQUEST = 53
        const val SYNC_ANSWERED = 54
        const val SYNC_STEP = 55
        const val SYNC_JOIN = 59
        const val SYNC_JOINED = 60
        const val SYNC_CONFIRM = 61
        const val SYNC_LEAVE = 66

        /** Null if this build knows no sync server. */
        fun built(scope: CoroutineScope): PhoneSync? {
            if (BuildConfig.sync.isEmpty() || BuildConfig.relay.isEmpty()) return null
            return PhoneSync(scope, SyncServer(URI(BuildConfig.sync)), Relay(URI(BuildConfig.relay)))
        }

        /** The one that the Mac shows for adding a device. The one for another person begins differently. */
        fun read(code: String): ByteArray? {
            val c = code.trim().split(Regex("\\s+")).first() // what lets this phone answer may follow
            if (!c.startsWith(CODE) || c.length >= 512) return null
            return try { Base64.getDecoder().decode(c.removePrefix(CODE)) } catch (_: IllegalArgumentException) { null }
        }
    }
}

/** Our small server, sync/worker.js. It keeps what is sealed. The vault checks all that it says. */
class SyncServer(private val at: URI) : SyncServing {
    override fun ask(q: SyncQuestion): kotlin.Pair<Int, ByteArray> {
        val c = at.resolve("/v1/${q.group}?at=${java.lang.Long.toUnsignedString(q.at)}").toURL().openConnection() as HttpURLConnection
        try {
            c.connectTimeout = 30_000
            c.readTimeout = 30_000
            c.instanceFollowRedirects = false // what lets this phone in is for one server only
            c.useCaches = false
            c.setRequestProperty("Authorization", "Bearer ${q.pass}")
            c.setRequestProperty("User-Agent", "Gluon")
            if (q.send != null) {
                c.requestMethod = "POST"
                c.doOutput = true
                c.setRequestProperty("Content-Type", "application/octet-stream")
                if (q.send.access != null) c.setRequestProperty("X-Access", q.send.access)
                c.setFixedLengthStreamingMode(q.send.body.size)
                c.outputStream.use { it.write(q.send.body) }
            }
            val status = c.responseCode
            val body = (if (status >= 400) c.errorStream else c.inputStream)?.use { it.readUpTo(MAX) } ?: ByteArray(0)
            return status to body
        } finally { c.disconnect() }
    }

    private companion object { const val MAX = 4 * 1024 * 1024 }
}
