package com.quantumbox.gluon.dev

import android.content.Context
import java.io.File
import java.security.SecureRandom
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext

/** The vault itself, crates/vault-ffi. Built by android/rust.sh. */
object Rust {
    init { System.loadLibrary("vault_ffi") }
    /** Four bytes with the number of an error, or 0 and then the reply. */
    @JvmStatic external fun call(handle: Long, op: Int, request: ByteArray): ByteArray?
}

/** The numbers are those of `Code` in vault-service. */
class Failure(val code: Int) : Exception("$code") {
    companion object {
        const val BAD_REQUEST = 1
        const val WEAK_PASSWORD = 2
        const val BAD_ONE_TIME_CODE = 3
        const val NOT_A_BACKUP = 5
        const val BAD_SITE = 6
        const val BAD_KEY = 7
        const val UNLOCK_FAILED = 10
        const val CODE_MISTYPED = 12
        const val UNSUPPORTED_FORMAT = 13
        const val INTEGRITY = 14
        const val REVISION_CONFLICT = 15
        const val ROLLBACK = 16
        const val ANCHOR_MISSING = 17
        const val NOT_COMMITTED = 21
        const val INDETERMINATE = 22
        const val RESOURCE_LIMIT = 23
        const val SESSION_EXPIRED = 24
        const val NOT_FOUND = 26
        const val ALREADY_EXISTS = 27
        const val BUSY = 28
        const val STORAGE = 30
        const val TRIAL_FORMAT = 32
        const val SYNC_REFUSED = 33
        const val SYNC_CONFLICTING = 34
    }
}

class Bytes(val b: ByteArray) {
    override fun equals(other: Any?) = other is Bytes && other.b.contentEquals(b)
    override fun hashCode() = b.contentHashCode()
}

data class Item(
    val id: Bytes, val kind: Int, val title: String, val user: String, val sites: List<String>, val hasSecret: Boolean, val hasNotes: Boolean,
    val hasCode: Boolean, val fields: List<String> = emptyList(), val passkeys: List<String> = emptyList(),
    /** Another one after each change, also where nothing else here tells of it. */
    val revision: Bytes = Bytes(ByteArray(0)),
    /** For each site, whether all of it is meant, and for each field, whether it is hidden. */
    val whole: List<Boolean> = sites.map { false }, val hidden: List<Boolean> = fields.map { true }, val hasRules: Boolean = false,
    val shelf: Shelf = Shelf(),
) {
    val damaged get() = kind == DAMAGED
    companion object {
        const val DAMAGED = 0
        const val LOGIN = 1
        const val NOTE = 2
        const val TOKEN = 3
        const val SSH_KEY = 4
        const val CARD = 5
        const val ADDRESS = 6
    }
}

data class Login(val id: Bytes, val revision: Bytes, val title: String, val user: String)
data class Passkey(val id: Bytes, val revision: Bytes, val title: String, val user: String, val credential: Bytes)
/** What a site asks for when it wants a passkey. Only the browser knows that the page belongs to that site. */
class SignIn(val site: String, val hash: ByteArray, val allowed: List<ByteArray>)
/** A site that wants a new passkey for an account. It takes no other beside one of [excluded]. [algorithms] are COSE's numbers. */
class NewPasskey(val site: String, val user: String, val handle: ByteArray, val excluded: List<ByteArray>, val algorithms: List<Int>) {
    val values: List<Any> get() = listOf(user, handle, excluded, algorithms.filter { it < 0 }.map { -it })
}
class MadePasskey(val credential: ByteArray, val attestation: ByteArray)
class Signed(val user: ByteArray, val authenticator: ByteArray, val signature: ByteArray)
data class Part(val kind: Int, val index: Int = 0) {
    companion object {
        val secret = Part(1)
        val notes = Part(2)
        fun field(i: Int) = Part(3, i)
        /** A password from before. */
        fun earlier(i: Int) = Part(6, i)
        /** See [Shelf.replaced]. */
        fun replaced(i: Int) = Part(7, i)
    }
}
enum class Wanted(val number: Int) { Password(1), Code(2), Card(3), Address(4) }
enum class Situation { NothingYet, Ready, NeedsRescue, Trial, Newer }

/**
 * A copy of the owner's vault, with keys and a password of its own. The same as apple/PhoneVault/PhoneVault.swift.
 * Whoever is done closes it. All of them share one line, so that the next one never finds the file still in use.
 */
class PhoneVault(private val folder: File) {
    constructor(c: Context) : this(File(c.noBackupFilesDir, "vault"))

    /** What an unlock with the password leaves behind for the next one with a face or a finger. */
    class Kept(val secret: ByteArray, val box: ByteArray)

    private var handle: Long? = null
    private var session = 0L

    suspend fun look(): Situation = alone {
        shut()
        folder.mkdirs()
        val p = Parts(call(0, OPEN, listOf(folder.path, "")), 2)
        val new = p.number()
        handle = new
        Situation.entries.getOrNull(p.number().toInt()) ?: throw BadMessage()
    }

    /** Also when the screen that asked is gone before its turn comes. Else the vault stays open as long as the program runs. */
    suspend fun close() = withContext(NonCancellable + line) { shut() }
    private fun shut() {
        handle?.let { try { call(it, CLOSE) } catch (_: Failure) {} }
        handle = null
        session = 0
    }

    /** What was here before is replaced only once the new one is complete. */
    suspend fun bring(backup: File, password: String, new: String): Int = alone {
        ask(LOCK)
        val items = Parts(ask(RESTORE, backup.path, 1, password, new, true), 2).number().toInt()
        dropOthers()
        items
    }
    /**
     * An empty vault, for one that is filled by sync. A backup would not do: its items get new numbers, and
     * then those that changed since would be there twice.
     */
    suspend fun startEmpty(password: String): Unit = alone {
        ask(LOCK)
        ask(CREATE, password, true)
        dropOthers()
    }
    /** Whether this is the password that the Mac meant with what it showed. Of the wrong ones, one in 1024 passes. */
    suspend fun fits(password: String, hint: ByteArray): Boolean = alone { Parts(call(0, PASSWORD_FITS, listOf(password, hint)), 1).flag() }
    /** A Mac keeps a vault that was replaced. Here it is only an older copy, and one more thing to steal. */
    private fun dropOthers() = try {
        for (r in (ask(LIST_RESCUABLE) as List<*>).map { Parts(it!!, 3) }) {
            val place = r.bytes()
            r.number()
            if (!r.flag() && place.size == 16) File(folder, "vaults/" + place.joinToString("") { "%02x".format(it) }).deleteRecursively()
        }
    } catch (_: Failure) {}

    suspend fun remove() = alone {
        shut()
        if (!folder.deleteRecursively() && folder.exists()) throw Failure(Failure.STORAGE)
    }

    suspend fun unlock(password: String): Kept = alone {
        val p = Parts(ask(UNLOCK_KEEPING, password), 4)
        session = p.number()
        p.number()
        Kept(p.bytes(), p.bytes())
    }
    suspend fun unlock(k: Kept): Unit = alone { session = Parts(ask(UNLOCK_KEPT, k.secret, k.box), 2).number() }

    /** 0 while it is locked. */
    suspend fun current(): Long = alone { session }
    /** For what goes on beside the screens. Only in the session that it began in. */
    suspend fun pass(s: Long, op: Int, vararg values: Any): Any = alone {
        if (s == 0L || s != session) throw Failure(Failure.SESSION_EXPIRED)
        ask(op, s, *values)
    }

    suspend fun items(): List<Item> = alone {
        val shelves = (ask(SHELVES, session) as List<*>).associate { one ->
            val i = Parts(one!!, 10)
            Bytes(i.bytes()) to Shelf(
                i.flag(), i.flag(), Parts(i.next()).rest { it.text() }, Parts(i.next()).rest { it.number() }, Parts(i.next()).rest { it.number() }.firstOrNull(),
                i.text(), i.number(), i.number(), i.each(4) { Shelf.Replaced(it.number().toInt(), it.text(), it.flag(), it.number()) })
        }
        (ask(LIST, session) as List<*>).map { one ->
            val i = Parts(one!!, 13)
            val id = Bytes(i.bytes())
            val revision = Bytes(i.bytes())
            val (kind, title, user) = Triple(i.number().toInt(), i.text(), i.text())
            val sites = i.each(2) { it.text() to it.flag() }
            val (secret, notes, code) = Triple(i.flag(), i.flag(), i.flag())
            val fields = i.each(2) { it.text() to it.flag() }
            val passkeys = i.each(2) { it.text() + "\n" + it.text() }.map { it.replace("\n", "  ").trim() }
            Item(
                id, kind, title, user, sites.map { it.first }, secret, notes, code, fields.map { it.first }, passkeys, revision,
                sites.map { it.second }, fields.map { it.second }, i.count() > 0, shelves[id] ?: Shelf())
        }
    }
    /** [change] is from [Editing]. With the same [request] again, it is added only once. */
    suspend fun add(kind: Int, change: List<Any>, request: ByteArray): Bytes = alone { Bytes(Parts(ask(ADD, session, request, kind, change), 3).bytes()) }
    /** Refused if the item is no longer the one that was looked at. */
    suspend fun edit(item: Item, change: List<Any>): Unit = alone { ask(EDIT, session, number(), item.id.b, item.revision.b, change) }
    /** The rules and the earlier passwords stay. */
    suspend fun arrange(item: Item, s: Shelf): Unit = alone { ask(ARRANGE, session, number(), item.id.b, item.revision.b, s.favorite, s.archived, s.tags, true, s.trashed != null, s.space) }
    /** The one that everybody has is always there, and the first. */
    suspend fun spaces(): List<Space> = alone { (ask(VAULTS, session) as List<*>).map { one -> Parts(one!!, 3).let { Space(it.text(), it.text()) } } }
    /** Null makes a new one. Returns its id. */
    suspend fun name(space: Space?, name: String): String = alone { Parts(ask(NAME_VAULT, session, listOfNotNull(space?.id), name), 1).text() }
    /** What is in it goes to the one that everybody has, or from there into the trash. */
    suspend fun drop(space: Space, trash: Boolean): Unit = alone { ask(DROP_VAULT, session, space.id, trash) }
    /** Without its passkeys, its rules and what was there before. */
    suspend fun duplicate(item: Item, title: String): Unit = alone { ask(DUPLICATE, session, number(), item.id.b, item.revision.b, title) }
    /** For good, what was put there before that time. */
    suspend fun emptyTrash(before: Long = Long.MAX_VALUE): Int = alone { Parts(ask(EMPTY_TRASH, session, before), 1).number().toInt() }
    suspend fun files(item: Item): List<ItemFile> = alone { (ask(FILES, session, item.id.b) as List<*>).map { one -> Parts(one!!, 4).let { ItemFile(Bytes(it.bytes()), it.text(), it.number(), it.flag()) } } }
    /** With the same [request] again, it is added only once. */
    suspend fun addFile(item: Item, from: File, name: String, request: ByteArray = number()): Unit = alone { ask(ADD_FILE, session, request, item.id.b, item.revision.b, name, from.path) }
    /** Nothing may be at [to] yet. What is written is not encrypted. */
    suspend fun saveFile(item: Item, file: ItemFile, to: File): Unit = alone { ask(SAVE_FILE, session, item.id.b, file.id.b, to.path) }
    suspend fun removeFile(item: Item, file: ItemFile): Unit = alone { ask(REMOVE_FILE, session, item.id.b, item.revision.b, file.id.b) }
    /** In case it is never saved. */
    suspend fun keepMade(password: String, site: String): Unit = alone { ask(KEEP_MADE, session, site, password) }
    /** The latest first. */
    suspend fun made(): List<Made> = alone { (ask(LIST_MADE, session) as List<*>).map { one -> Parts(one!!, 4).let { val id = Bytes(it.bytes()); it.bytes(); Made(id, it.text(), it.number()) } } }
    suspend fun words(): List<String> = alone { Parts(ask(SUGGEST_PASSWORD), 6).rest { it.text() } }
    /** Only of those that need something. */
    suspend fun review(): Map<Bytes, Review> = alone {
        val all = (ask(REVIEW, session) as List<*>).map { one -> Parts(one!!, 4).let { Triple(Bytes(it.bytes()), it.flag(), it.number()) to it.flag() } }
        all.associate { (r, code) -> r.first to Review(r.second, if (r.third == 0L) 0 else all.count { it.first.third == r.third } - 1, code) }
    }
    suspend fun delete(item: Item): Unit = alone { ask(DELETE, session, number(), item.id.b, item.revision.b) }
    suspend fun reveal(item: Bytes, part: Part): String = alone { Parts(ask(REVEAL, session, item.b, part.kind, part.index), 1).text() }
    /** The code, and for how many seconds. */
    suspend fun code(item: Bytes, now: Long = System.currentTimeMillis()): Code = alone {
        Parts(ask(ONE_TIME_CODE, session, item.b, now / 1000), 2).let { Code(it.text(), it.number().toInt()) }
    }

    /** [page] is an address like `https://example.com`. The vault compares it itself, also with the item that was chosen. */
    suspend fun logins(wanted: Wanted, page: String): List<Login> = alone {
        (ask(MATCH, session, wanted.number, 1, page) as List<*>).map { one -> Parts(one!!, 5).let { Login(Bytes(it.bytes()), Bytes(it.bytes()), it.text(), it.text()) } }
    }
    /** The user name and the password, or the code. */
    suspend fun fill(wanted: Wanted, page: String, l: Login): kotlin.Pair<String, String> = alone {
        val p = Parts(ask(FILL, session, wanted.number, 1, page, l.id.b, l.revision.b, System.currentTimeMillis() / 1000), 2)
        if (wanted == Wanted.Password) p.text() to p.text() else "" to p.text()
    }

    /** The parts of a card or an address, by the names of HTML's autocomplete. */
    suspend fun parts(wanted: Wanted, page: String, l: Login): Map<String, String> = alone {
        (ask(FILL, session, wanted.number, 1, page, l.id.b, l.revision.b, System.currentTimeMillis() / 1000) as List<*>).associate { one -> Parts(one!!, 2).let { it.text() to it.text() } }
    }
    /** Only then may something be changed here: it would be lost with the next backup from the Mac. */
    suspend fun syncs(): Boolean = alone { Parts(ask(PhoneSync.SYNC_STATE, session), 3).number() == SyncState.Situation.On.ordinal.toLong() }

    /** Those of exactly this site. */
    suspend fun passkeys(s: SignIn): List<Passkey> = alone {
        (ask(PASSKEY_MATCH, session, s.site, s.allowed) as List<*>).map { one ->
            Parts(one!!, 6).let { Passkey(Bytes(it.bytes()), Bytes(it.bytes()), it.text(), it.text(), Bytes(it.bytes())) }
        }
    }
    /** States that the owner was verified, so only right after that. The vault compares the site itself. */
    suspend fun sign(s: SignIn, k: Passkey): Signed = alone {
        val p = Parts(ask(PASSKEY_SIGN, session, s.site, s.hash, s.allowed, k.id.b, k.revision.b, k.credential.b), 3)
        Signed(p.bytes(), p.bytes(), p.bytes())
    }

    /**
     * On disk before the site hears of it. Always an item of its own: unlike on the Mac, nothing here remembers the one from a
     * moment ago whose answer the site has lost. States that the owner was verified, as [sign]. Null if there is one already that the site excludes.
     */
    suspend fun make(n: NewPasskey): MadePasskey? = alone {
        // Any clock that only goes forward will do.
        val asked = arrayOf<Any>(session, System.nanoTime() / 1_000_000_000, n.site, *n.values.toTypedArray())
        val plan = Parts(ask(PASSKEY_PLAN, *asked), 2)
        val kind = plan.number()
        val there = plan.each(4) { listOf(it.bytes(), it.bytes()) }
        if (kind == 2L) null else Parts(ask(PASSKEY_CREATE, *asked, there), 2).let { MadePasskey(it.bytes(), it.bytes()) }
    }

    private fun ask(op: Int, vararg values: Any): Any = call(handle ?: throw Failure(Failure.SESSION_EXPIRED), op, values.asList())

    private suspend fun <T> alone(act: () -> T): T = withContext(line) { act() }

    data class Code(val code: String, val left: Int)

    companion object {
        private val line: CoroutineDispatcher = Dispatchers.IO.limitedParallelism(1)

        const val OPEN = 1
        const val CLOSE = 2
        const val CREATE = 3
        const val LOCK = 5
        const val STATE = 6
        const val LIST = 7
        const val REVEAL = 8
        const val ONE_TIME_CODE = 9
        const val ADD = 10
        const val EDIT = 11
        const val DELETE = 12
        const val RESTORE = 20
        const val SUGGEST_PASSWORD = 24
        const val LIST_RESCUABLE = 25
        const val MATCH = 33
        const val FILL = 34
        const val PAGE_ORIGIN = 32
        const val PASSKEY_CHECK = 35
        const val PASSKEY_MATCH = 36
        const val PASSKEY_SIGN = 37
        const val PASSKEY_PLAN = 38
        const val PASSKEY_CREATE = 39
        const val UNLOCK_KEEPING = 49
        const val UNLOCK_KEPT = 50
        const val SHELVES = 76
        const val ARRANGE = 77
        const val REVIEW = 78
        const val PASSWORD_FITS = 80
        const val DUPLICATE = 88
        const val EMPTY_TRASH = 89
        const val KEEP_MADE = 90
        const val LIST_MADE = 91
        const val LEAK_PREFIXES = 92
        const val LEAK_COUNT = 93
        const val FILES = 94
        const val ADD_FILE = 95
        const val SAVE_FILE = 96
        const val REMOVE_FILE = 97
        const val VAULTS = 102
        const val NAME_VAULT = 103
        const val DROP_VAULT = 104

        /** Another one for each thing that is asked for. */
        fun number() = ByteArray(16).also { SecureRandom().nextBytes(it) }

        /** Whether it could be made at all. Needs no open vault, so nobody is asked in vain. */
        fun canMake(n: NewPasskey) = try { call(0, PASSKEY_CHECK, listOf(n.site, listOf(n.values))); true } catch (_: Failure) { false }
        /** The page as it is saved with an item. Null if nothing may be filled in there. */
        fun origin(page: String): String? = Parts(Parts(call(0, PAGE_ORIGIN, listOf(1, page)), 2).next()).rest { it.text() }.firstOrNull()

        fun call(handle: Long, op: Int, values: List<Any> = emptyList()): Any {
            val request = Cbor.write(values)
            val answer = try { Rust.call(handle, op, request) } finally { request.fill(0) } ?: throw Failure(Failure.RESOURCE_LIMIT)
            try {
                val code = answer.take(4).fold(0) { n, b -> n shl 8 or (b.toInt() and 255) }
                if (code != 0) throw Failure(code)
                return Cbor.read(answer, 4)
            } finally { answer.fill(0) }
        }
    }
}
