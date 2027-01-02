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
    val more: String
    val pass: String
    val send: Send?

    init {
        val p = Parts(reply, 5)
        group = p.text()
        at = p.number()
        more = p.text()
        pass = p.text()
        send = p.each(2) { s -> Send((s.next() as? List<*>)?.firstOrNull() as String?, s.bytes()) }.firstOrNull()
    }
}

/** One request while this phone comes in with the Secret Key. */
class KeyQuestion(p: Parts) {
    val method = p.text()
    val path = p.text()
    val pass = p.text()
    val header = p.each(2) { it.text() to it.text() }.firstOrNull()
    val body = p.bytes()
}

interface SyncServing {
    /** The status and the body. */
    fun ask(q: SyncQuestion): kotlin.Pair<Int, ByteArray>
    fun ask(q: KeyQuestion): kotlin.Pair<Int, ByteArray>
}

/** What is to be said to the owner, in the owner's words. */
class Trouble(@param:StringRes val text: Int) : Exception()
/** The owner said no, and knows it. */
class Declined : Exception()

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
    /** [byKey]: it came in with the Secret Key, so no other device was asked. */
    data class Device(val id: Bytes, val isThis: Boolean, val byKey: Boolean = false) {
        /** Short enough to compare by eye. Tells devices apart, and proves nothing. */
        val number get() = id.b.take(4).joinToString("") { "%02X".format(it) }
    }
}

/** Whom the owner shares single items with, and what. As `Sharing` in apple/Core/Sync.swift. */
data class Sharing(
    val people: List<Person> = emptyList(), val given: List<Share> = emptyList(), val received: List<Share> = emptyList(),
    val givenSpaces: List<Whole> = emptyList(), val receivedSpaces: List<Whole> = emptyList(),
) {
    enum class Role { None, Reads, Changes }
    /** [isIn]: they have confirmed it too, so something can be shared. */
    data class Person(val id: Bytes, val name: String, val isIn: Boolean)
    /** [Role.None]: being taken back, or not here yet. With [programs], those of the one who gets it may use it. */
    data class Share(val item: Bytes, val person: Bytes, val role: Role, val programs: Boolean = false)

    /** A vault with all that is in it, also what comes into it later. [space] is as in [Space.id]. */
    data class Whole(val space: String, val person: Bytes, val role: Role, val programs: Boolean = false)

    fun person(id: Bytes) = people.find { it.id == id }
    fun given(item: Bytes) = given.filter { it.item == item }
    fun received(item: Bytes) = received.find { it.item == item }
    fun hasNothing(with: Person) = (given + received).none { it.person == with.id } && (givenSpaces + receivedSpaces).none { it.person == with.id }
    /** Who can get this item. The vault takes no more during the trial. */
    fun possible(item: Bytes) = people.filter { p -> p.isIn && (given(item).any { it.person == p.id } || given.count { it.person == p.id } < 10) }

    fun given(space: Space) = givenSpaces.filter { it.space == space.id }
    /** Whose vault it is. Null for an own one, and for one that is no longer shared. */
    fun received(space: Space) = receivedSpaces.find { it.space == space.id }
    /** Who has confirmed, and can take one more. */
    fun possible(space: Space) = people.filter { p -> p.isIn && (given(space).any { it.person == p.id } || givenSpaces.count { it.person == p.id } < 10) }
    /** Whether the owner can put something into it. */
    fun takes(space: Space) = !space.isTheirs || received(space)?.role == Role.Changes
    /** Not what is in a vault that its owner lets others only read. How it is kept can still be changed. */
    fun mayChange(item: Item) = received(Space(item.shelf.space)).let { it == null || it.role == Role.Changes }
    /** Where the item can go. What is in a vault of someone else stays there, and what came by itself is not passed on. */
    fun places(item: Item, all: List<Space>) = if (Space(item.shelf.space).isTheirs) emptyList() else all.filter { !it.isTheirs || takes(it) && received(item.id) == null }

    companion object {
        const val PEOPLE = 8
        /** From the replies to SHARE_STATE and SHARE_VAULTS. */
        fun read(reply: Any, vaults: Any): Sharing {
            val (p, v) = Parts(reply, 4) to Parts(vaults, 2)
            fun role(n: Int) = Role.entries.getOrNull(n and 3) ?: throw BadMessage()
            val people = p.each(3) { Person(Bytes(it.bytes()), it.text(), it.number() > 0) }
            fun shares() = p.each(3) { s ->
                val (item, person, n) = Triple(Bytes(s.bytes()), Bytes(s.bytes()), s.number().toInt())
                Share(item, person, role(n), n > 4)
            }
            fun wholes() = v.each(3) { s ->
                val (space, person, n) = Triple(s.text(), Bytes(s.bytes()), s.number().toInt())
                Whole(space, person, role(n), n > 4)
            }
            return Sharing(people, shares(), shares(), wholes(), wholes())
        }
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
    /** The server has little room left for what these devices keep there. */
    var nearlyFull by mutableStateOf(false); private set
    /** Null until this phone is one of the owner's devices. */
    var people by mutableStateOf<Sharing?>(null); private set
    /** Items of other people that were changed in vain. */
    var kept by mutableStateOf(emptySet<Bytes>()); private set
    /** To be compared with those that the other person sees. */
    var personDigits by mutableStateOf<String?>(null); private set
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
    /** The owner decided something. That may be no change in the vault, but has to be acted on. */
    private var decided = false
    /** Scanned before there was a vault, or while the camera's app was in front and the vault had to be opened again. */
    private var scanned by mutableStateOf<kotlin.Pair<String, Long>?>(null)
    val holds get() = scanned != null
    /** The Secret Key, scanned or typed. With the password it needs no other device. */
    var key by mutableStateOf<String?>(null); private set
    /** To go on with as soon as there is an empty vault. */
    private var password: String? = null
    private var entering = false
    /** What the Mac told of its password with that code. */
    val hint get() = scanned?.let { hint(it.first) }

    fun begin(vault: PhoneVault, session: Long) {
        stop()
        val typed = password
        password = null
        val o = Open(vault, session)
        open = o
        exchanging = scope.launch { exchange(o) }
        if (typed != null) enter(o, typed) else scanned?.let { (code, until) -> if (System.currentTimeMillis() < until) if (isPerson(code)) meet(code) else join(code) }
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
        nearlyFull = false
        people = null
        kept = emptySet()
        conflicts = 0
        left = 0
        last = null
        seen = null
    }
    /**
     * Gives the other devices what was just saved, if that takes no longer than somebody would wait. Otherwise the app does it
     * when it opens next.
     */
    suspend fun send(vault: PhoneVault, limit: Long = 6000) {
        begin(vault, vault.current())
        try { withTimeoutOrNull(limit) { while (last == null && trouble == null) delay(50) } } finally { stop() }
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
        if (entering) return SOON
        if (see(o).situation !in listOf(SyncState.Situation.On, SyncState.Situation.Waiting)) return EVERY
        know(o)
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
            if (came || decided || change != seen) {
                decided = false
                val p = Parts(o.ask(SYNC_STEP), 8)
                val brought = p.number()
                conflicts = p.count()
                left = p.count() + p.count()
                val vain = (p.next() as? List<*> ?: throw BadMessage()).map { Bytes(it as? ByteArray ?: throw BadMessage()) }.toSet()
                if (open === o) kept = vain
                sharing = p.number() != 0L
                val more = p.flag()
                nearlyFull = p.number() >= 80
                seen = change // what it brought is one more change, and is looked at once more
                came = false
                know(o) // someone may have come in without any item having changed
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
        val devices = p.each(4) { d -> SyncState.Device(Bytes(d.bytes()), d.run { number(); flag() }, d.flag()) }
        return SyncState(situation, devices, p.flag()).also { if (open === o) state = it }
    }

    private suspend fun know(o: Open) {
        val new = if (state?.situation == SyncState.Situation.On) Sharing.read(o.ask(SHARE_STATE), o.ask(SHARE_VAULTS)) else null
        if (open === o && new != people) people = new
    }

    // Without another device

    /** The vault that opens next is an empty one with this password, and is to come in with the key. */
    fun prepare(code: String, password: String): Boolean {
        cancel()
        if (!isKey(code)) { problem = R.string.key_wrong; return false }
        scanned = null
        key = code.trim()
        this.password = password
        return true
    }
    /** It did not come so far. */
    fun forgetPassword() { password = null }
    private fun enter(o: Open, password: String) {
        val code = key ?: return
        working = true
        entering = true
        problem = null
        meeting = scope.launch {
            try {
                try { o.ask(SPARE_ENTER, code, password, 2) } catch (e: Failure) { throw if (e.code == Failure.CODE_MISTYPED) Trouble(R.string.key_wrong) else e }
                comeIn(o)
                key = null
                entering = false
                see(o)
                hurry()
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                problem = said(e)
            }
            entering = false
            working = false
        }
    }
    private suspend fun comeIn(o: Open) {
        repeat(REQUESTS) {
            val q = Parts(o.ask(SPARE_REQUEST), 2).each(5) { KeyQuestion(it) }.firstOrNull() ?: throw BadMessage()
            val (status, body) = try { withContext(Dispatchers.IO) { server.ask(q) } } catch (_: IOException) { throw Trouble(R.string.sync_unreachable) }
            when (Parts(o.ask(SPARE_ANSWERED, status, body), 1).number()) {
                0L -> return@repeat
                1L -> return
                2L -> throw Trouble(if (status == 429) R.string.key_tries else R.string.sync_unreachable)
                3L -> throw Trouble(R.string.key_wrong)
                4L -> throw Trouble(R.string.key_old)
                5L -> throw Trouble(R.string.sync_full)
                else -> throw BadMessage()
            }
        }
        throw Trouble(R.string.sync_unreachable)
    }

    // Joining the Mac

    /** Whatever was read by the camera. */
    fun join(code: String) = look(code, false)
    /** Whatever was read by the camera or pasted, from another person. */
    fun meet(code: String) = look(code, true)
    private fun look(code: String, person: Boolean) {
        if (!person && isKey(code)) { cancel(); scanned = null; key = code.trim(); return }
        val (wrong, silent) = if (person) R.string.share_wrong_code to R.string.share_no_answer else R.string.sync_wrong_code to R.string.sync_no_answer
        val o = open ?: run {
            problem = if (read(code, person) == null) wrong else null
            scanned = if (problem == null) code to System.currentTimeMillis() + MEETING else null
            return
        }
        cancel()
        working = true
        meeting = scope.launch {
            var places = emptyList<String>()
            try {
                val bytes = read(code, person) ?: throw Trouble(wrong)
                val mine = try { Parts(o.ask(if (person) SHARE_ANSWER else SYNC_JOIN, bytes), 3) } catch (e: Failure) { throw if (e.code == Failure.SYNC_REFUSED) Trouble(wrong) else e }
                val letter = mine.bytes()
                if (!person) answering?.offer(code) // first, so that the Mac knows of it when it shows the digits
                places = listOf(mine.text(), mine.text())
                try { withContext(Dispatchers.IO) { box.put(letter, places[0]) } } catch (_: IOException) { throw Trouble(R.string.sync_unreachable) }
                val reply = withTimeoutOrNull(MEETING) { answer(places[1]) } ?: throw Trouble(silent)
                val new = Parts(o.ask(if (person) SHARE_ANSWERED else SYNC_JOINED, reply), 1).text()
                if (person) personDigits = new else digits = new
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
    fun confirm() { if (digits != null) act { it.ask(SYNC_CONFIRM); answering?.takeUp() } }
    /** The items stay. The other devices are not told. */
    fun leave() = act { it.ask(SYNC_LEAVE) }

    // Other people. What gives something to them is only for the owner: [proof] asks for a face or a finger, and throws if there is none.

    /** The owner has compared the digits, and calls them this. Nothing is shared by that. */
    fun keepPerson(name: String, proof: suspend () -> Unit) { if (personDigits != null && name.isNotBlank()) act { proof(); it.ask(SHARE_KEEP, name.trim()) } }
    fun forget(p: Sharing.Person) = act { it.ask(SHARE_FORGET, p.id.b) }
    fun share(item: Bytes, p: Sharing.Person, role: Sharing.Role, programs: Boolean, done: () -> Unit = {}, proof: suspend () -> Unit) =
        act(done) { proof(); it.ask(SHARE_ITEM, item.b, p.id.b, role.ordinal + if (programs) 4 else 0) }
    /** Must be easy, so nobody is asked. */
    fun takeBack(s: Sharing.Share) = act { it.ask(SHARE_ITEM, s.item.b, s.person.b, 0) }
    /** With all that is in it, also what comes into it later. */
    fun share(space: Space, p: Sharing.Person, role: Sharing.Role, programs: Boolean, done: () -> Unit = {}, proof: suspend () -> Unit) =
        act(done) { proof(); it.ask(SHARE_VAULT, space.id, p.id.b, role.ordinal + if (programs) 4 else 0) }
    fun takeBack(w: Sharing.Whole) = act { it.ask(SHARE_VAULT, w.space, w.person.b, 0) }
    /** Gives up what was changed here. */
    fun follow(item: Bytes, proof: suspend () -> Unit) = act { proof(); it.ask(SHARE_FOLLOW, item.b); arrived() }

    private fun act(done: () -> Unit = {}, what: suspend (Open) -> Unit) {
        val o = open ?: return
        if (working) return
        working = true
        problem = null
        meeting = scope.launch {
            try {
                what(o)
                digits = null
                personDigits = null
                decided = true
                see(o)
                know(o)
                hurry()
                done()
            } catch (e: Exception) {
                if (e is CancellationException) throw e
                if (e !is Declined) problem = said(e)
            }
            working = false
        }
    }
    fun cancel() {
        meeting?.cancel()
        entering = false
        answering?.withdraw()
        digits = null
        personDigits = null
        working = false
        problem = null
    }

    /** The owner went back. */
    fun giveUp() { cancel(); scanned = null; key = null; password = null }

    fun fail(@StringRes why: Int) { problem = why }
    /** The page that showed it is gone. */
    fun calm() { problem = null }

    private suspend fun Open.ask(op: Int, vararg values: Any): Any = vault.pass(session, op, *values)

    /** Only for looking at the screens. */
    fun show(s: SyncState, digits: String?) {
        state = s
        this.digits = digits
        last = 1_800_000_000_000
    }
    fun show(all: Sharing, digits: String?) {
        people = all
        personDigits = digits
    }

    companion object {
        private const val EVERY = 30_000L
        /** While another device is about to let this one in. */
        private const val SOON = 5_000L
        private const val LONGEST = 10 * 60_000L
        private const val MEETING = 5 * 60_000L
        private const val REQUESTS = 2000
        private const val DEVICE = "gluon-sync:1:"
        private const val SAME = "gluon-same:1:"
        private const val PERSON = "gluon-share:1:"

        const val SYNC_STATE = 51
        const val SYNC_REQUEST = 53
        const val SYNC_ANSWERED = 54
        const val SYNC_STEP = 55
        const val SYNC_JOIN = 59
        const val SYNC_JOINED = 60
        const val SYNC_CONFIRM = 61
        const val SYNC_LEAVE = 66
        const val SPARE_ENTER = 85
        const val SPARE_REQUEST = 86
        const val SPARE_ANSWERED = 87
        const val SHARE_STATE = 67
        const val SHARE_ANSWER = 70
        const val SHARE_ANSWERED = 71
        const val SHARE_KEEP = 72
        const val SHARE_ITEM = 73
        const val SHARE_FOLLOW = 74
        const val SHARE_FORGET = 75
        const val SHARE_VAULT = 105
        const val SHARE_VAULTS = 106

        /** Null if this build knows no sync server. */
        fun built(scope: CoroutineScope): PhoneSync? {
            if (BuildConfig.sync.isEmpty() || BuildConfig.relay.isEmpty()) return null
            return PhoneSync(scope, SyncServer(URI(BuildConfig.sync)), Relay(URI(BuildConfig.relay)))
        }

        /** Null if the Mac gave none, or this app is too old for it. */
        fun hint(code: String): ByteArray? {
            val h = code.trim().split(Regex("\\s+")).drop(1).find { it.startsWith(SAME) } ?: return null
            return try { Base64.getDecoder().decode(h.removePrefix(SAME)) } catch (_: IllegalArgumentException) { null }
        }

        fun isKey(code: String) = code.trim().startsWith("GSK0", ignoreCase = true)
        private fun isPerson(code: String) = read(code, true) != null

        /** The one that the Mac shows for adding a device, or the one for another person. */
        fun read(code: String, person: Boolean = false): ByteArray? {
            val start = if (person) PERSON else DEVICE
            val c = code.trim().split(Regex("\\s+")).first() // what lets this phone answer may follow
            if (!c.startsWith(start) || c.length >= 512) return null
            return try { Base64.getDecoder().decode(c.removePrefix(start)) } catch (_: IllegalArgumentException) { null }
        }
    }
}

/** Our small server, sync/worker.js. It keeps what is sealed. The vault checks all that it says. */
class SyncServer(private val at: URI) : SyncServing {
    override fun ask(q: SyncQuestion) = ask(
        if (q.send == null) "GET" else "POST", "/v1/${q.group}?at=${java.lang.Long.toUnsignedString(q.at)}${q.more}", q.pass, q.send?.access?.let { "X-Access" to it }, q.send?.body)
    override fun ask(q: KeyQuestion) = ask(q.method, q.path, q.pass, q.header, q.body.takeIf { it.isNotEmpty() })

    private fun ask(method: String, path: String, pass: String, header: kotlin.Pair<String, String>?, send: ByteArray?): kotlin.Pair<Int, ByteArray> {
        val c = at.resolve(path).toURL().openConnection() as HttpURLConnection
        try {
            c.connectTimeout = 30_000
            c.readTimeout = 30_000
            c.instanceFollowRedirects = false // what lets this phone in is for one server only
            c.useCaches = false
            c.setRequestProperty("Authorization", "Bearer $pass")
            c.setRequestProperty("User-Agent", "Gluon")
            c.requestMethod = method
            header?.let { (name, value) -> c.setRequestProperty(name, value) }
            if (send != null) {
                c.doOutput = true
                c.setRequestProperty("Content-Type", "application/octet-stream")
                c.setFixedLengthStreamingMode(send.size)
                c.outputStream.use { it.write(send) }
            }
            val status = c.responseCode
            val body = (if (status >= 400) c.errorStream else c.inputStream)?.use { it.readUpTo(MAX) } ?: ByteArray(0)
            return status to body
        } finally { c.disconnect() }
    }

    private companion object { const val MAX = 4 * 1024 * 1024 }
}
