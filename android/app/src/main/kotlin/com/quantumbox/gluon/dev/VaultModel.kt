package com.quantumbox.gluon.dev

import android.app.Application
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.hardware.biometrics.BiometricPrompt
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.PersistableBundle
import android.os.SystemClock
import androidx.annotation.StringRes
import androidx.compose.foundation.text.input.setTextAndPlaceCursorAtEnd
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import java.io.File
import java.io.IOException
import java.security.GeneralSecurityException
import java.text.Normalizer
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Of this app itself, as Failure.fileTooLarge of the Mac. */
private const val FILE_TOO_LARGE = 131

/** The vault on this phone, for the screens. Open only while the app is on the screen. As apple/Phone/VaultModel.swift. */
class VaultModel(private val app: Application, private val vault: PhoneVault, asking: LeakAsking = PwnedPasswords) : AndroidViewModel(app) {
    constructor(app: Application) : this(app, PhoneVault(app))

    /** Null if this build knows no sync server. */
    var sync: PhoneSync? = PhoneSync.built(viewModelScope)?.also { it.arrived = ::reload }; private set
    /** The page for it is open. */
    var connecting by mutableStateOf(false)

    enum class Step { Looking, Empty, Locked, Open, Stuck }

    var step by mutableStateOf(Step.Looking); private set
    var items by mutableStateOf(emptyList<Item>()); private set
    /** Which of them the list shows. */
    var filter by mutableStateOf<Filter>(Filter.All)
    /** The vaults that the items are sorted into. */
    var spaces by mutableStateOf(listOf(Space())); private set
    private val list = app.getSharedPreferences("list", Context.MODE_PRIVATE)
    /** How the list is sorted. Kept for the next time. */
    var order by mutableStateOf(list.getString("order", null).let { s -> Order.entries.find { it.name == s } } ?: Order.Name); private set
    fun sortBy(o: Order) {
        order = o
        list.edit().putString("order", o.name).apply()
        items = o.sorted(items)
    }
    private val leaks = Leaks(asking, list.getStringSet("leaksKnown", null).orEmpty()) { list.edit().putStringSet("leaksKnown", it).apply() }
    /** For how long an open vault may be left alone. Never longer than [IDLE], which is also what a new phone has. */
    var idleMinutes: Int
        get() = idleKept
        set(n) { idleKept = n; list.edit().putInt("idleMinutes", n).apply() }
    private var idleKept by mutableIntStateOf(choice("idleMinutes", IDLE_CHOICES, 10))
    /** For how many seconds something that was copied stays. */
    var clearsAfter: Int
        get() = clearsKept
        set(n) { clearsKept = n; list.edit().putInt("clearsAfter", n).apply() }
    private var clearsKept by mutableIntStateOf(choice("clearsAfter", CLEAR_CHOICES, 60))
    private fun choice(key: String, all: List<Int>, usual: Int) = list.getInt(key, usual).takeIf { it in all } ?: usual
    /** Whether Gluon may ask on the internet about leaks. Off until the owner says so. */
    var findsLeaks by mutableStateOf(list.getBoolean("findsLeaks", false)); private set
    fun findLeaks(on: Boolean) {
        touched()
        findsLeaks = on
        list.edit().putBoolean("findsLeaks", on).also { if (!on) it.remove("leaksKnown") }.apply()
        if (step == Step.Open && !example) take(items, spaces)
    }
    /** The passwords that could be better. Worked out by the vault after each opening and change. */
    var reviews by mutableStateOf(emptyMap<Bytes, Review>()); private set
    var hasLatch by mutableStateOf(false); private set
    var working by mutableStateOf(false); private set
    /** A text to show, or null. */
    var problem by mutableStateOf<Int?>(null); private set
    /** The page that is open, so that locking also leaves it. */
    var shown by mutableStateOf<Item?>(null)
    /** The list of what could be better is open. */
    var checking by mutableStateOf(false)
    /** An item that the owner is adding or changing. It waits while the vault is locked, see [IDLE]. */
    var editing by mutableStateOf<Editing?>(null); private set
    /** Counts what was saved, to say so each time. */
    var saves by mutableIntStateOf(0); private set
    /** What to say then. */
    @get:StringRes var done by mutableIntStateOf(R.string.edit_saved); private set
    /** A backup that the owner chose, copied here because the place it came from may go away. */
    var backup by mutableStateOf<File?>(null); private set
    /** Counts copies, to say so each time. */
    var copies by mutableIntStateOf(0); private set

    private var used = 0L
    /** Counts openings and closings. What was asked for before the last one no longer matters. */
    private var turn = 0
    /** The owner said no to the face or the finger, so it is not asked again without a tap. */
    private var declined = false
    private var example = false
    private var onScreen = false
    /** The list of files is in front of the app. */
    private var choosing = false

    fun appear(activity: Context) {
        onScreen = true
        if (example || step == Step.Open || working) return
        viewModelScope.launch {
            look()
            if (step == Step.Locked && hasLatch && !declined && !choosing && backup == null) unlockByFace(activity)
        }
    }

    private suspend fun look() {
        val mine = ++turn
        try {
            val s = vault.look()
            if (mine != turn) return
            hasLatch = Latch.load(app) != null
            step = when (s) {
                Situation.NothingYet -> Step.Empty
                Situation.Ready -> Step.Locked
                else -> Step.Stuck
            }
            if (step == Step.Stuck) problem = if (s == Situation.Newer) R.string.vault_newer else R.string.vault_damaged
        } catch (e: Failure) { if (mine == turn) { step = Step.Stuck; problem = said(e) } }
    }

    fun unlock(password: String) {
        if (step != Step.Locked) return
        work { mine ->
            keep(vault.unlock(password))
            opened(mine)
        }
    }
    /** Without a face or a finger on this phone there is simply the password each time. */
    private suspend fun keep(k: PhoneVault.Kept) = withContext(Dispatchers.IO) {
        try { Latch.keep(app, k) } catch (_: GeneralSecurityException) { Latch.remove(app) } catch (_: IOException) { Latch.remove(app) } catch (_: IllegalStateException) { Latch.remove(app) }
    }

    fun unlockByFace(activity: Context) {
        val latch = Latch.load(app)
        if (step != Step.Locked || latch == null) { hasLatch = false; return }
        work { mine ->
            try {
                val kept = latch.open(activity, app.getString(R.string.vault_prompt))
                if (mine != turn) return@work
                try { vault.unlock(kept) } catch (e: Failure) { throw if (e.code == Failure.UNLOCK_FAILED) Latch.Over() else e }
                opened(mine)
            } catch (_: Latch.Over) {
                Latch.remove(app)
                hasLatch = false
                problem = R.string.vault_password_once
            } catch (e: NotAnswered) {
                declined = true
                if (e.code !in listOf(BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED, BiometricPrompt.BIOMETRIC_ERROR_CANCELED)) {
                    latch.countFailure(app)
                    problem = R.string.vault_not_owner
                }
            }
        }
    }

    /** That it is still the owner, while the vault is open. */
    suspend fun prove(activity: Context, @StringRes why: Int, vararg names: String) {
        touched()
        val latch = Latch.load(app) ?: throw Trouble(R.string.share_no_face)
        try { latch.open(activity, app.getString(why, *names)) } catch (_: Latch.Over) {
            Latch.remove(app)
            hasLatch = false
            throw Trouble(R.string.share_no_face)
        } catch (e: NotAnswered) {
            if (e.code in listOf(BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED, BiometricPrompt.BIOMETRIC_ERROR_CANCELED)) throw Declined()
            latch.countFailure(app)
            throw Trouble(R.string.share_not_owner)
        }
        touched()
    }

    private suspend fun opened(mine: Int) {
        val all = vault.items()
        val spaces = vault.spaces()
        val session = vault.current()
        if (mine != turn) return vault.close() // it was locked in between
        editing?.let { if (System.currentTimeMillis() - (it.left ?: 0) > IDLE) editing = null else it.left = null }
        take(all, spaces)
        step = Step.Open
        declined = false
        touched()
        sync?.begin(vault, session)
        finishAttaching()
    }
    private fun take(all: List<Item>, spaces: List<Space>) {
        this.spaces = spaces
        items = order.sorted(all)
        looks++
        (filter as? Filter.Tag)?.let { if (it.tag !in all.tags) filter = Filter.All }
        // It may have got another name.
        (filter as? Filter.In)?.let { now -> filter = spaces.takeIf { it.size > 1 }?.find { it.id == now.space.id }?.let { Filter.In(it) } ?: Filter.All }
        val mine = turn
        // Only advice. If it cannot be had now, it comes the next time.
        viewModelScope.launch {
            try { vault.review().let { if (mine == turn) reviews = it } } catch (_: Failure) {}
            if (findsLeaks) try {
                val session = vault.current()
                val found = leaks.find { op, values -> vault.pass(session, op, *values) }
                if (mine == turn && findsLeaks) reviews = reviews + found.associateWith { (reviews[it] ?: Review(false, 0)).copy(isLeaked = true) }
            } catch (_: Failure) {} catch (_: IOException) {} catch (_: BadMessage) {}
            // What was put there so long ago that nobody will want it back.
            val end = System.currentTimeMillis() / 1000 - Shelf.DAYS_IN_TRASH * Shelf.DAY
            if (canEdit && mine == turn && items.any { i -> i.shelf.trashed?.let { it < end } == true }) try {
                vault.emptyTrash(end)
                if (mine == turn) { reload(); sync?.hurry() }
            } catch (_: Failure) {}
        }
    }
    /** Another device has changed something. */
    private suspend fun reload() {
        val mine = turn
        val all = vault.items()
        val spaces = vault.spaces()
        if (mine != turn || step != Step.Open) return
        take(all, spaces)
        shown = shown?.let { old -> all.find { it.id == old.id } }
    }

    /** At once on the screen. The file is let go of right after. */
    fun leave() {
        onScreen = false
        if (!example) lock()
    }
    private fun lock() {
        turn++
        sync?.stop()
        editing?.let { e ->
            if (e.left == null) {
                val now = System.currentTimeMillis()
                e.left = now
                viewModelScope.launch { delay(IDLE); if (editing === e && e.left == now) editing = null }
            }
        }
        items = emptyList()
        reviews = emptyMap()
        shown = null
        checking = false
        if (step == Step.Open || step == Step.Locked) step = Step.Looking
        viewModelScope.launch { vault.close() }
    }
    /** The button, and nobody was there for a while. */
    fun lockHere() {
        lock()
        editing = null
        connecting = false
        declined = true
        viewModelScope.launch { look() }
    }
    suspend fun watch() {
        while (true) {
            delay(5000)
            if (step == Step.Open && !example && System.currentTimeMillis() - used > idleMinutes * 60_000L) lockHere()
        }
    }
    fun touched() { used = System.currentTimeMillis() }

    fun startChoosing() { choosing = true }
    fun choose(from: Uri?) {
        choosing = false
        if (from == null) return
        viewModelScope.launch {
            dropBackup()
            try {
                backup = withContext(Dispatchers.IO) {
                    File(app.noBackupFilesDir, "${UUID.randomUUID()}.gluonbackup").also { to ->
                        (app.contentResolver.openInputStream(from) ?: throw IOException()).use { i -> to.outputStream().use { i.copyTo(it) } }
                    }
                }
            } catch (_: IOException) { problem = R.string.vault_no_file } catch (_: SecurityException) { problem = R.string.vault_no_file }
        }
    }
    fun dropBackup() {
        app.noBackupFilesDir.listFiles { f -> f.extension == "gluonbackup" }?.forEach { it.delete() }
        backup = null
        problem = null
    }

    /** [password] opens the backup, [new] the vault on this phone. */
    fun bring(b: File, password: String, new: String) = replace(new) {
        // Only one that is complete replaces what is here.
        vault.bring(b, password, new)
        dropBackup()
    }
    /** An empty vault on this phone, to be filled by sync. What was here is gone, but the Mac has it. */
    fun startEmpty(password: String) {
        val hint = sync?.hint
        replace(password, check = { if (hint != null && !vault.fits(password, hint)) throw Trouble(R.string.sync_other_password) }) { vault.startEmpty(password) }
    }
    /** Items here would be gone before it is known whether the password is right. */
    val mayUseKey get() = step == Step.Empty || step == Step.Open && items.isEmpty()
    /** The same, for a phone that comes in with the Secret Key. */
    fun startByKey(code: String, password: String) {
        val s = sync ?: return
        if (!mayUseKey || working || !s.prepare(code, password)) return
        replace(password, check = {}) { try { vault.startEmpty(password) } catch (e: Exception) { s.forgetPassword(); throw e } }
    }
    /** Nothing is touched unless [check] lets it. */
    private fun replace(new: String, check: suspend () -> Unit = {}, fill: suspend () -> Unit) = work { mine ->
        check()
        if (mine != turn) return@work
        sync?.stop()
        editing = null
        if (step == Step.Open) { items = emptyList(); shown = null; step = Step.Locked }
        vault.look()
        fill()
        // The old way in opens nothing any more.
        Latch.remove(app)
        keep(vault.unlock(new))
        opened(mine)
    }

    /** Only this copy. The vault on the Mac stays. */
    fun remove() {
        lock()
        editing = null
        viewModelScope.launch {
            try {
                Latch.remove(app)
                vault.remove()
                problem = null
                look()
            } catch (e: Failure) { step = Step.Stuck; problem = said(e) }
        }
    }

    // Changing items

    /** Only once it is in step with the owner's other devices. Else the next backup from the Mac would undo it. */
    val canEdit get() = step == Step.Open && sync?.state?.situation == SyncState.Situation.On

    private val sharing get() = sync?.people ?: Sharing()
    /** Not what someone else lets the owner only read. The vault would refuse it. */
    fun canChange(item: Item) = canEdit && sharing.mayChange(item)
    /** Not while only a vault is in view that takes nothing from the owner. */
    val canAdd get() = canEdit && (filter as? Filter.In)?.space.let { it == null || sharing.takes(it) }
    /** What is in a vault of someone else stays there. */
    fun places(item: Item) = sharing.places(item, spaces)
    /** The first one is where everything goes that nobody has thought about. */
    fun canShare(s: Space) = canEdit && !s.isFirst && !s.isTheirs
    /** One of someone else only once they have ended it. */
    fun canDrop(s: Space) = canEdit && !s.isFirst && sharing.received(s) == null

    /** [secret] is one that was made before there was an item for it. */
    fun add(secret: String = "") {
        if (canEdit && editing == null) { problem = null; editing = Editing() }
        val e = editing ?: return
        if (secret.isEmpty() || e.item != null || e.secret.text.isNotEmpty()) return
        e.made = secret
        e.secret.setTextAndPlaceCursorAtEnd(secret)
    }
    fun edit(item: Item) { if (canChange(item) && editing == null && !item.damaged) { problem = null; editing = Editing(item) } }
    /** Gives up what was typed. */
    fun dropEditing() { if (editing?.saving != true) editing = null }

    fun save() {
        val e = editing ?: return
        if (!canEdit || e.saving || e.conflict || !e.isComplete) return
        touched()
        e.completeSites()
        val (mine, change) = turn to e.change()
        e.saving = true
        e.problem = null
        viewModelScope.launch {
            try {
                if (e.item == null) {
                    val id = vault.add(e.kind, change, e.request)
                    // It was added while only this vault was in view, so it belongs there.
                    val space = (filter as? Filter.In)?.space?.id
                    if (space != null && mine == turn) try { vault.items().find { it.id == id }?.let { vault.arrange(it, it.shelf.copy(space = space)) } } catch (_: Failure) {}
                } else if (e.changed) vault.edit(e.item, change)
                // Also if it was locked meanwhile: the vault finishes what it has begun.
                if (editing === e) editing = null
                changed(mine)
            } catch (f: Failure) {
                // After a lock it is all still there for the next try.
                if (f.code == Failure.REVISION_CONFLICT) e.conflict = true else if (mine == turn) e.problem = said(f)
            } finally { e.saving = false }
        }
    }
    fun delete(item: Item) {
        if (!canEdit) return
        touched()
        problem = null
        val mine = turn
        viewModelScope.launch { if (value { vault.delete(item) } != null) changed(mine) }
    }
    /** Changes only how the owner keeps it, so a tap is enough. */
    fun arrange(item: Item, shelf: Shelf) { if (shelf != item.shelf) change { vault.arrange(item, shelf) } }
    /** [space] is null for a new one, which then comes into view, so that what is added next belongs there. */
    fun name(space: Space?, name: String) = change {
        val id = vault.name(space, name)
        if (space == null) filter = Filter.In(Space(id, name))
    }
    /** [to] is null for a new one that is called [name]. */
    fun move(item: Item, to: String?, name: String) {
        if (to != item.shelf.space) change { vault.arrange(item, item.shelf.copy(space = to ?: vault.name(null, name))) }
    }
    /** Nothing in it is lost. */
    fun drop(space: Space, trash: Boolean) = change(R.string.space_dropped) { vault.drop(space, trash) }
    /** Into the trash or out of it. It can be taken out again, so nothing is asked. */
    fun trash(item: Item) {
        val away = item.shelf.trashed == null
        change(if (away) R.string.trash_done else R.string.trash_back) { vault.arrange(item, item.shelf.copy(trashed = if (away) System.currentTimeMillis() / 1000 else null)) }
    }
    /** Goes up with each look at the vault. */
    var looks by mutableStateOf(0); private set
    suspend fun files(item: Item): List<ItemFile> = if (example || item.damaged) emptyList() else value { vault.files(item) }.orEmpty()
    fun removeFile(item: Item, file: ItemFile) = change(R.string.file_deleted) { vault.removeFile(item, file) }

    /** For which item a file is being chosen, and our copy of it once it is there. */
    data class Attaching(val item: Bytes, val chosen: Boolean = false, val name: String = "", val copy: File? = null)
    var attaching by mutableStateOf<Attaching?>(null); private set
    /** The name for a file that waits to be put where the owner wants it. */
    var takenOut by mutableStateOf<String?>(null); private set

    fun startAttaching(item: Item) { if (canChange(item)) { touched(); problem = null; dropFiles(); attaching = Attaching(item.id) } }
    /** The vault is locked by now, so the file waits for it. */
    fun attach(from: Uri?) {
        val now = attaching?.copy(chosen = true)
        attaching = null
        if (now == null || from == null) return
        viewModelScope.launch {
            try {
                val copy = withContext(Dispatchers.IO) {
                    newFile().also { to ->
                        (app.contentResolver.openInputStream(from) ?: throw IOException()).use { i ->
                            to.outputStream().use { o ->
                                val piece = ByteArray(1 shl 16)
                                var size = 0
                                while (true) {
                                    val n = i.read(piece)
                                    if (n < 0) break
                                    size += n
                                    if (size > ItemFile.MOST) throw Trouble(R.string.file_too_large)
                                    o.write(piece, 0, n)
                                }
                            }
                        }
                    }
                }
                attaching = now.copy(name = withContext(Dispatchers.IO) { nameOf(app, from) }?.ifBlank { null }?.take(200) ?: "file", copy = copy)
                finishAttaching()
            } catch (e: Trouble) { dropFiles(); problem = e.text } catch (_: IOException) { dropFiles(); problem = R.string.vault_no_file } catch (_: SecurityException) { dropFiles(); problem = R.string.vault_no_file }
        }
    }
    private fun finishAttaching() {
        val a = attaching ?: return
        val copy = a.copy ?: return
        if (step != Step.Open) return
        attaching = null
        val item = items.find { it.id == a.item }
        if (item == null || !canEdit) { dropFiles(); return }
        shown = item
        change(R.string.file_added) {
            try { vault.addFile(item, copy, a.name) } catch (e: Failure) { if (e.code == Failure.RESOURCE_LIMIT) throw Failure(FILE_TOO_LARGE) else throw e } finally { dropFiles() }
        }
    }
    /** Not encrypted from here on. First among our own files, because the vault locks while the owner chooses the place. */
    fun takeOut(item: Item, file: ItemFile) {
        touched()
        problem = null
        viewModelScope.launch {
            val to = withContext(Dispatchers.IO) { dropFiles(); newFile() }
            if (value { vault.saveFile(item, file, to) } != null) takenOut = file.safeName else dropFiles()
        }
    }
    fun putOut(to: Uri?) {
        takenOut = null
        viewModelScope.launch {
            try {
                if (to != null) withContext(Dispatchers.IO) { (app.contentResolver.openOutputStream(to) ?: throw IOException()).use { o -> files().single().inputStream().use { it.copyTo(o) } } }
            } catch (_: IOException) { problem = R.string.file_not_saved } catch (_: SecurityException) { problem = R.string.file_not_saved } catch (_: NoSuchElementException) { problem = R.string.file_not_saved } finally { dropFiles() }
        }
    }
    private fun newFile() = File(app.noBackupFilesDir, "${UUID.randomUUID()}.open")
    private fun files() = app.noBackupFilesDir.listFiles { f -> f.extension == "open" }.orEmpty()
    private fun dropFiles() { files().forEach { it.delete() } }
    /** What the last run may have left, if Android ended it while the owner chose a place. */
    init { dropFiles() }

    fun emptyTrash() = change(R.string.trash_emptied) { vault.emptyTrash() }
    fun duplicate(item: Item) {
        val title = app.getString(R.string.duplicate_name, item.title)
        change(R.string.duplicate_done) { vault.duplicate(item, if (title.toByteArray().size > 200) item.title else title) }
    }
    private fun change(@StringRes said: Int = R.string.edit_saved, act: suspend () -> Unit) {
        if (!canEdit) return
        touched()
        problem = null
        val mine = turn
        viewModelScope.launch { if (value(act) != null) changed(mine, said) }
    }

    /** In case it is never saved. Nobody waits for it. */
    suspend fun keepMade(password: String, site: String) {
        if (!canEdit || example) return
        try { vault.keepMade(password, site); sync?.hurry() } catch (_: Failure) {}
    }
    suspend fun made(): List<Made>? = if (example) listOf(Made(Bytes(byteArrayOf(9)), "shop.example.com", 1798700000), Made(Bytes(byteArrayOf(8)), "", 1798600000)) else value { vault.made() }
    /** Needs no open vault. */
    suspend fun words(): List<String>? = try { vault.words() } catch (_: Failure) { null }
    suspend fun reveal(m: Made): String? {
        touched()
        return value { vault.reveal(m.id, Part.secret) }
    }
    /** The other devices should have it before the owner leaves the app. */
    private suspend fun changed(mine: Int, @StringRes said: Int = R.string.edit_saved) {
        if (mine != turn) return
        value { reload() }
        sync?.hurry()
        done = said
        saves++
    }
    /** The QR code that a site shows for its one-time codes. The camera is another app, so the vault may be locked now. */
    fun scanned(code: String) {
        val e = editing ?: return
        if (code.startsWith("otpauth://", ignoreCase = true)) { e.code.setTextAndPlaceCursorAtEnd(code); e.problem = null } else e.problem = R.string.edit_no_code
    }

    suspend fun reveal(item: Item, part: Part): String? = value { vault.reveal(item.id, part) }
    suspend fun code(item: Item): PhoneVault.Code? = value { if (example) PhoneVault.Code("123456", 24) else vault.code(item.id) }
    /** The code of now, and then each one that follows, for as long as it is looked at. */
    suspend fun follow(item: Item, show: (PhoneVault.Code) -> Unit) {
        while (true) {
            val c = code(item) ?: break
            val end = SystemClock.elapsedRealtime() + c.left * 1000L
            do {
                show(c.copy(left = ((end - SystemClock.elapsedRealtime() + 999) / 1000).toInt().coerceAtLeast(0)))
                delay(1000)
            } while (SystemClock.elapsedRealtime() < end)
        }
    }

    /** Android 13 and later show no preview of it. Gone after [clearsAfter], unless Android ends the app before. */
    fun put(text: String) {
        touched()
        val clip = ClipData.newPlainText("", text)
        clip.description.extras = PersistableBundle().apply { putBoolean("android.content.extra.IS_SENSITIVE", true) }
        val board = app.getSystemService(ClipboardManager::class.java)
        board.setPrimaryClip(clip)
        clearing.removeCallbacksAndMessages(null)
        clearing.postDelayed({ board.clearPrimaryClip() }, clearsAfter * 1000L)
        copies++
    }

    private suspend fun <T> value(ask: suspend () -> T): T? {
        if (step != Step.Open) return null
        val mine = turn
        return try { ask().takeIf { mine == turn } } catch (e: Failure) { if (mine == turn) problem = said(e); null }
    }

    private fun work(act: suspend (Int) -> Unit) {
        if (working) return
        working = true
        problem = null
        val mine = ++turn
        viewModelScope.launch {
            try { act(mine) } catch (e: CancellationException) { throw e } catch (e: Exception) { if (mine == turn) problem = said(e) } finally { working = false }
            // The app left the screen meanwhile. If it is back already, nobody else looks.
            if (mine != turn && onScreen) look()
        }
    }

    /** Only for looking at the screens, and only called in a debug build. */
    fun show(example: String): Boolean {
        this.example = true
        items = listOf(
            Item(Bytes(byteArrayOf(1)), Item.TOKEN, "Deploy Token", "", emptyList(), true, false, false),
            Item(Bytes(byteArrayOf(2)), Item.LOGIN, "Example Bank", "hanako", listOf("https://bank.example.com/login"), true, false, false),
            Item(Bytes(byteArrayOf(3)), Item.LOGIN, "GitHub", "hanako@example.com", listOf("https://github.com"), true, true, true, passkeys = listOf("github.com  hanako"), shelf = Shelf(true, false, listOf("Work", "Shared"), listOf(1790000000))),
            Item(Bytes(byteArrayOf(4)), Item.NOTE, "Wi-Fi", "", emptyList(), true, false, false))
        reviews = mapOf(items[2].id to Review(true, 1))
        step = when (example) {
            "empty" -> Step.Empty
            "locked" -> Step.Locked
            "items", "item", "sync", "digits", "shared", "person", "edit", "new", "check", "codes", "generator", "settings" -> Step.Open
            else -> return false
        }
        if (example == "item") shown = items[2]
        checking = example == "check"
        if (example == "sync" || example == "digits") {
            val devices = listOf(SyncState.Device(Bytes(byteArrayOf(0x3f, 0x22, 0x71, 0x0c)), false), SyncState.Device(Bytes(byteArrayOf(0x57, 0x15, 0x4e, 0x58)), true))
            val on = example == "sync"
            if (!on) items = emptyList()
            sync = PhoneSync(viewModelScope, NoServer, Relay(java.net.URI("https://relay.invalid"))).also {
                it.show(SyncState(if (on) SyncState.Situation.On else SyncState.Situation.Off, devices, false), if (on) null else "482913")
            }
            connecting = true
        }
        if (example in listOf("items", "item", "edit", "new", "generator", "settings")) sync = PhoneSync(viewModelScope, NoServer, Relay(java.net.URI("https://relay.invalid"))).also { it.show(SyncState(SyncState.Situation.On, emptyList(), false), null) }
        if (example == "shared" || example == "person") {
            val (yuki, ken) = Sharing.Person(Bytes(byteArrayOf(1)), "Yuki", true) to Sharing.Person(Bytes(byteArrayOf(2)), "Ken", false)
            sync = PhoneSync(viewModelScope, NoServer, Relay(java.net.URI("https://relay.invalid"))).also {
                it.show(SyncState(SyncState.Situation.On, listOf(SyncState.Device(Bytes(byteArrayOf(0x57, 0x15, 0x4e, 0x58)), true)), false), null)
                it.show(Sharing(listOf(yuki, ken), listOf(Sharing.Share(items[2].id, yuki.id, Sharing.Role.Reads))), if (example == "person") "482913" else null)
            }
            if (example == "shared") shown = items[2] else connecting = true
        }
        if (example == "edit") editing = Editing(items[2])
        if (example == "new") editing = Editing().apply { title = "Example Shop"; user = "hanako@example.com" }
        hasLatch = true
        return true
    }

    companion object {
        const val IDLE = 10 * 60 * 1000L
        val IDLE_CHOICES = listOf(1, 2, 5, 10)
        val CLEAR_CHOICES = listOf(30, 60, 90)
        private val clearing = Handler(Looper.getMainLooper())
    }
}

/** What went wrong, for the owner of a phone. */
@StringRes fun said(e: Exception): Int = if (e is Trouble) e.text else when ((e as? Failure)?.code) {
    Failure.SYNC_REFUSED -> R.string.sync_refused
    Failure.SYNC_CONFLICTING -> R.string.sync_conflicting
    Failure.BAD_SITE -> R.string.edit_bad_site
    Failure.BAD_ONE_TIME_CODE -> R.string.edit_bad_code
    Failure.BAD_KEY -> R.string.edit_bad_key
    Failure.REVISION_CONFLICT -> R.string.edit_changed_first
    Failure.INDETERMINATE -> R.string.edit_uncertain
    Failure.UNLOCK_FAILED -> R.string.vault_wrong_password
    Failure.NOT_A_BACKUP -> R.string.vault_not_a_backup
    Failure.UNSUPPORTED_FORMAT -> R.string.vault_newer
    Failure.WEAK_PASSWORD -> R.string.vault_weak
    Failure.RESOURCE_LIMIT -> R.string.vault_too_large
    FILE_TOO_LARGE -> R.string.file_too_large
    Failure.SESSION_EXPIRED -> R.string.vault_was_locked
    Failure.BUSY -> R.string.vault_busy
    Failure.NOT_FOUND -> R.string.vault_not_found
    Failure.STORAGE, Failure.NOT_COMMITTED -> R.string.vault_storage
    Failure.INTEGRITY, Failure.ROLLBACK, Failure.ANCHOR_MISSING, Failure.TRIAL_FORMAT -> R.string.vault_damaged
    else -> R.string.vault_failed
}

/** By name, user name, site and tag, whatever the case, width or kana. What starts with it comes first. */
fun List<Item>.found(search: String): List<Item> {
    val words = plain(search).split(' ').filter { it.isNotEmpty() }
    if (words.isEmpty()) return this
    return filter { i -> plain((listOf(i.title, i.user) + i.sites + i.shelf.tags).joinToString("\n")).let { all -> words.all { it in all } } }
        .sortedBy { !plain(it.title).startsWith(words[0]) }
}
private fun plain(s: String): String = Normalizer.normalize(s, Normalizer.Form.NFKD).filter { Character.getType(it) != Character.NON_SPACING_MARK.toInt() || it in '\u3099'..'\u309a' }
    .lowercase().map { if (it in '\u3041'..'\u3096') it + 0x60 else it }.joinToString("")

/** Every word of [search]. */
fun String.has(search: String): Boolean = plain(this).let { all -> plain(search).split(' ').all { it in all } }

/** Without characters that show nothing or turn the text around. */
val String.visible: String get() = filter { Character.getType(it).toByte() !in listOf(Character.CONTROL, Character.FORMAT, Character.LINE_SEPARATOR, Character.PARAGRAPH_SEPARATOR, Character.PRIVATE_USE) }

/** For looking at the screens. */
private object NoServer : SyncServing {
    override fun ask(q: SyncQuestion): kotlin.Pair<Int, ByteArray> = throw IOException()
    override fun ask(q: KeyQuestion): kotlin.Pair<Int, ByteArray> = throw IOException()
}
