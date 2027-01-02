package com.quantumbox.gluon.dev

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.Base64
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/** This phone, and another device of the owner that does what a Mac does. The real vault, and servers in memory. Every secret is made up. */
@RunWith(AndroidJUnit4::class)
class PhoneSyncTest {
    private val places = File(ApplicationProvider.getApplicationContext<Context>().noBackupFilesDir, "test-${UUID.randomUUID()}")
    private val password = "correct horse battery staple"
    /** As the one of the screens. */
    private val thread = Executors.newSingleThreadExecutor().asCoroutineDispatcher()
    private val scope = CoroutineScope(thread)
    private val server = FakeServer()
    private val box = object : Mailbox {
        val letters = ConcurrentHashMap<String, ByteArray>()
        override fun put(letter: ByteArray, place: String) { letters[place] = letter }
        override fun take(place: String) = letters[place]
        override fun remove(place: String) { letters.remove(place) }
    }

    @After fun clean() {
        thread.close()
        places.deleteRecursively()
    }

    /** Behaves like sync/worker.js. */
    private class FakeServer : SyncServing {
        private class Group(val messages: MutableList<ByteArray> = mutableListOf(), var access: Set<String> = emptySet())
        private val groups = mutableMapOf<String, Group>()
        @Volatile var down = false

        @Synchronized override fun ask(q: SyncQuestion): kotlin.Pair<Int, ByteArray> {
            return group(q.group, q.at.toInt(), q.pass, q.send?.access, q.send?.body)
        }
        private class Box(val write: String, val fetch: String, val body: ByteArray)
        private val boxes = mutableMapOf<String, Box>()
        @Synchronized override fun ask(q: KeyQuestion): kotlin.Pair<Int, ByteArray> {
            if (!q.path.startsWith("/v1/box/")) {
                val (name, at) = q.path.removePrefix("/v1/").split("?at=")
                return group(name, at.substringBefore('&').toInt(), q.pass, q.header?.second, q.body.takeIf { q.method == "POST" })
            }
            if (down) throw IOException()
            val b = boxes[q.path]
            return when (q.method) {
                "GET" -> if (b?.fetch == digest(q.pass)) 200 to b.body else 404 to ByteArray(0)
                "PUT" -> { boxes[q.path] = Box(digest(q.pass), q.header!!.second, q.body); 200 to ByteArray(0) }
                else -> { boxes.remove(q.path); 200 to ByteArray(0) }
            }
        }
        private fun digest(pass: String) = MessageDigest.getInstance("SHA-256").digest(pass.chunked(2).map { it.toInt(16).toByte() }.toByteArray()).joinToString("") { "%02x".format(it) }
        private fun group(name: String, at: Int, with: String, access: String?, send: ByteArray?): kotlin.Pair<Int, ByteArray> {
            if (down) throw IOException()
            val g = groups.getOrPut(name) { Group() }
            val pass = digest(with)
            if (g.access.isNotEmpty() && pass !in g.access) return 403 to ByteArray(0)
            if (send == null) return 200 to ByteArrayOutputStream().also { all ->
                for (m in g.messages.drop(at)) { all.write(ByteBuffer.allocate(4).putInt(m.size).array()); all.write(m) }
            }.toByteArray()
            if (at != g.messages.size) return 409 to ByteArray(0)
            val rest = ByteBuffer.wrap(send)
            while (rest.hasRemaining()) g.messages += ByteArray(rest.getInt()).also { rest.get(it) }
            access?.let { list -> g.access = list.split(",").map { it.drop(2) }.toSet() }
            return 200 to ByteArray(0)
        }
    }

    private inner class Device(name: String) {
        val vault = PhoneVault(File(places, name))
        val sync = PhoneSync(scope, server, box, 5)
        var session = 0L
        suspend fun open() {
            vault.look()
            vault.startEmpty(password)
            vault.unlock(password)
            session = vault.current()
            withContext(thread) { sync.begin(vault, session) }
        }
        suspend fun ask(op: Int, vararg v: Any) = vault.pass(session, op, *v)
        suspend fun add(title: String) {
            val none = emptyList<Any>()
            ask(10, ByteBuffer.allocate(16).putLong(System.nanoTime()).array(), Item.LOGIN, listOf(listOf(title), listOf("hanako"), listOf("dummy-$title"), none, none, none, none, none))
        }
        suspend fun titles() = vault.items().map { it.title }.sorted()
    }

    /** The part that answers the Mac's questions. */
    private class Answers : Answering {
        val did = java.util.concurrent.CopyOnWriteArrayList<String>()
        override suspend fun offer(code: String) { did += "offer $code" }
        override fun takeUp() { did += "take up" }
        override fun withdraw() { if (did.lastOrNull()?.startsWith("offer") == true) did += "withdraw" }
    }

    private suspend fun eventually(what: String, vararg all: Device, yes: suspend () -> Boolean) = try {
        withTimeout(60_000) {
            while (!yes()) {
                all.forEach { it.sync.hurry() }
                delay(25)
            }
        }
    } catch (e: kotlinx.coroutines.TimeoutCancellationException) { throw AssertionError("still not: $what", e) }

    /** What the Mac's agent does, up to the owner's yes there. Returns the code, and then the digits. */
    private suspend fun invite(mac: Device, person: Boolean = false): kotlin.Pair<String, suspend () -> String> {
        val p = Parts(mac.ask(if (person) 68 else 56), 3)
        val code = (if (person) "gluon-share:1:" else "gluon-sync:1:") + Base64.getEncoder().encodeToString(p.bytes())
        val (request, reply) = p.text() to p.text()
        return code to suspend {
            eventually("a letter") { box.take(request) != null }
            val a = Parts(mac.ask(if (person) 69 else 57, box.take(request)!!), 2)
            a.text().also { box.put(a.bytes(), reply) }
        }
    }

    /** The Mac is lost. There are only the paper and the password. */
    @Test fun theSecretKeyAloneStartsThisPhone() = runBlocking {
        val (mac, phone) = Device("mac") to Device("phone")
        mac.open()
        mac.ask(52)
        mac.add("GitHub")
        eventually("the item is sent", mac) { withContext(thread) { mac.sync.last != null } }
        val code = Parts(mac.ask(82), 1).text()
        mac.ask(83, code, password)
        // What the agent of the Mac does after each exchange.
        eventually("the box", mac) {
            Parts(mac.ask(86), 2).each(5) { KeyQuestion(it) }.firstOrNull()?.let { q -> server.ask(q).let { (status, body) -> mac.ask(87, status, body) } }
            Parts(mac.ask(81), 1).number() == 2L
        }
        withContext(thread) { mac.sync.stop() }

        phone.vault.look()
        phone.vault.startEmpty(password)
        phone.vault.unlock(password)
        phone.session = phone.vault.current()
        suspend fun start(password: String) = withContext(thread) {
            assertTrue(phone.sync.prepare(code, password))
            phone.sync.begin(phone.vault, phone.session)
        }
        start("another good password")
        eventually("no") { withContext(thread) { phone.sync.problem != null } }
        assertEquals(R.string.key_wrong, phone.sync.problem)
        assertEquals("nobody has to scan again for that", code, phone.sync.key)
        start(password)
        eventually("the item", phone) { phone.titles() == listOf("GitHub") }
        withContext(thread) {
            assertNull(phone.sync.problem)
            assertNull(phone.sync.key)
            assertEquals(listOf(true), phone.sync.state!!.devices.filter { it.byKey }.map { it.isThis })
            assertFalse(phone.sync.prepare("something else", password))
        }
    }

    @Test fun theMacsItemsComeByThemselves() = runBlocking {
        val (mac, phone) = Device("mac") to Device("phone")
        mac.open()
        mac.ask(52)
        mac.add("GitHub")
        phone.open()
        var arrivals = 0
        phone.sync.arrived = { arrivals++ }
        eventually("a look") { phone.sync.state?.situation == SyncState.Situation.Off }

        withContext(thread) { phone.sync.join("something else") }
        eventually("a refusal") { !phone.sync.working }
        assertEquals(R.string.sync_wrong_code, phone.sync.problem)

        eventually("the group", mac) { mac.sync.last != null }
        val answers = Answers()
        phone.sync.answering = answers
        val (first, digits) = invite(mac)
        val code = "$first gluon-phone:1:x"
        withContext(thread) { phone.sync.join(code) }
        val there = digits()
        eventually("the digits") { phone.sync.digits != null }
        assertEquals(there, phone.sync.digits)
        assertEquals(6, there.length)
        assertEquals("the Mac knows of it before the digits are there", listOf("offer $code"), answers.did.toList())
        withContext(thread) { phone.sync.confirm() }
        eventually("the wait") { phone.sync.state?.situation == SyncState.Situation.Waiting && !phone.sync.working }
        assertEquals(listOf("offer $code", "take up"), answers.did.toList())
        assertNull(phone.sync.digits)
        assertTrue("the Mac has not said yes", phone.titles().isEmpty())
        mac.ask(58, 3)

        eventually("the item", mac, phone) { phone.titles() == listOf("GitHub") }
        assertEquals("dummy-GitHub", phone.vault.reveal(phone.vault.items()[0].id, Part.secret))
        assertEquals(SyncState.Situation.On, phone.sync.state?.situation)
        assertEquals(2, phone.sync.state?.devices?.size)
        eventually("the news") { arrivals > 0 }

        mac.add("Work")
        eventually("the next item", mac, phone) { phone.titles() == listOf("GitHub", "Work") }

        // Only the password is another one. The screen has to notice, or it would go on showing the old one.
        val before = phone.vault.items().first { it.title == "Work" }
        val onMac = mac.vault.items().first { it.title == "Work" }
        val none = emptyList<Any>()
        mac.ask(11, ByteArray(16) { 7 }, onMac.id.b, onMac.revision.b, listOf(none, none, listOf("dummy-changed"), none, none, none, none, none))
        eventually("the new password", mac, phone) { phone.vault.reveal(before.id, Part.secret) == "dummy-changed" }
        val after = phone.vault.items().first { it.title == "Work" }
        assertFalse(before == after)
        assertEquals(before, after.copy(revision = before.revision, shelf = before.shelf))
        assertEquals(1, after.shelf.earlier.size)
        assertEquals("dummy-Work", phone.vault.reveal(after.id, Part.earlier(0)))

        // And the other way round. What nobody touched stays.
        val mine = phone.vault.items().first { it.title == "GitHub" }
        val changes = Editing(mine).apply { title = "GitHub at work" }
        phone.vault.edit(mine, changes.change())
        val new = Editing().apply { title = "Shop"; sites[0].url = "https://shop.example.com" }
        repeat(2) { phone.vault.add(new.kind, new.change(), new.request) }
        eventually("the changes of the phone", mac, phone) { mac.titles() == listOf("GitHub at work", "Shop", "Work") }
        assertEquals("dummy-GitHub", mac.vault.reveal(mine.id, Part.secret))
        try { phone.vault.edit(mine, changes.change()); throw AssertionError("an old copy was taken") } catch (e: Failure) { assertEquals(Failure.REVISION_CONFLICT, e.code) }
        phone.vault.delete(phone.vault.items().first { it.title == "Shop" })
        val renamed = phone.vault.items().first { it.title == "GitHub at work" }
        phone.vault.edit(renamed, Editing(renamed).apply { title = "GitHub" }.change())
        eventually("the deletion", mac, phone) { mac.titles() == listOf("GitHub", "Work") }

        // How it is kept goes along, and the password from before stays.
        phone.vault.arrange(phone.vault.items().first { it.title == "Work" }, Shelf(favorite = true, archived = true, tags = listOf("Job")))
        eventually("the archive", mac, phone) { mac.vault.items().first { it.title == "Work" }.shelf.let { it.favorite && it.archived && it.tags == listOf("Job") && it.earlier.size == 1 } }

        // What is saved over another app, without the screens of this one.
        assertTrue(phone.vault.syncs())
        fun typed(password: String, user: String = "hanako") = Typed("https://shop.example.com/join?a=b", "shop.example.com", user, password)
        repeat(2) { assertNull("the same is no second item", typed("dummy-shop").save(phone.vault)) }
        withContext(thread) { PhoneSync(scope, server, box, 5).send(phone.vault) }
        eventually("what was saved", mac, phone) { mac.titles() == listOf("GitHub", "Work", "shop.example.com") }
        val shop = mac.vault.items().first { it.title == "shop.example.com" }
        assertEquals(listOf("https://shop.example.com") to "hanako", shop.sites to shop.user)
        assertEquals("dummy-shop", mac.vault.reveal(shop.id, Part.secret))
        val other = typed("dummy-shop-2", "Hanako")
        val whose = other.save(phone.vault)!!
        assertEquals("up to the owner", listOf("shop.example.com"), whose.map { it.title })
        other.keep(phone.vault, whose[0])
        eventually("the other password", mac, phone) { mac.vault.reveal(shop.id, Part.secret) == "dummy-shop-2" }
        assertEquals("dummy-shop", mac.vault.reveal(shop.id, Part.earlier(0)))
        repeat(2) { assertNull(Typed(null, "Example App", "hanako", "dummy-app").save(phone.vault)) }
        try { Typed("http://shop.example.com", "x", "hanako", "dummy").save(phone.vault); throw AssertionError("without TLS") } catch (e: Failure) { assertEquals(Failure.BAD_SITE, e.code) }

        fun wanted(excluded: List<ByteArray> = emptyList(), algorithm: Int = -7) = NewPasskey("example.org", "hanako", byteArrayOf(9), excluded, listOf(algorithm))
        assertTrue(PhoneVault.canMake(wanted()))
        assertFalse(PhoneVault.canMake(wanted(algorithm = -257)))
        val made = phone.vault.make(wanted())!!
        assertEquals(-7, org.json.JSONObject(Passkeys.write(made)).getJSONObject("response").getInt("publicKeyAlgorithm"))
        assertNull("the site knows it already", phone.vault.make(wanted(listOf(made.credential))))
        eventually("the passkey", mac, phone) { mac.vault.passkeys(SignIn("example.org", ByteArray(32), listOf(made.credential))).map { it.user } == listOf("hanako") }
        val all = phone.titles()
        assertEquals(5, all.size)

        server.down = true
        eventually("trouble", phone) { phone.sync.trouble == R.string.sync_unreachable }
        assertEquals(all, phone.titles())
        server.down = false
        eventually("no trouble", phone) { phone.sync.trouble == null }

        withContext(thread) { phone.sync.leave() }
        eventually("the end") { phone.sync.state?.situation == SyncState.Situation.Off }
        assertEquals(all, phone.titles())
        for (d in listOf(mac, phone)) { withContext(thread) { d.sync.stop() }; d.vault.close() }
    }

    @Test fun aPhoneTellsWhetherItIsTheMacsPassword() = runBlocking {
        val mac = Device("mac")
        mac.open()
        val hint = Parts((mac.ask(79) as List<*>)[0]!!, 1).bytes()
        val phone = PhoneVault(File(places, "phone")) // nothing is there yet
        assertTrue(phone.fits(password, hint))
        // One in 1024 passes by chance.
        assertTrue(listOf("$password ", "another password", "x").any { !phone.fits(it, hint) })
        withContext(thread) { mac.sync.stop() }
        mac.vault.close()
    }

    /** The camera is another app, and the vault locks behind it. */
    @Test fun aCodeThatWasScannedWhileLockedIsUsedAfterOpening() = runBlocking {
        val (mac, phone) = Device("mac") to Device("phone")
        mac.open()
        mac.ask(52)
        eventually("the group", mac) { mac.sync.last != null }
        val answers = Answers()
        phone.sync.answering = answers
        val (code, digits) = invite(mac)
        withContext(thread) { phone.sync.join(code) }
        assertFalse(phone.sync.working)
        phone.open()
        val there = digits()
        eventually("the digits") { phone.sync.digits != null }
        assertEquals(there, phone.sync.digits)
        withContext(thread) { phone.sync.cancel() }
        assertNull(phone.sync.digits)
        assertEquals(listOf("offer $code", "withdraw"), answers.did.toList())
        for (d in listOf(mac, phone)) { withContext(thread) { d.sync.stop() }; d.vault.close() }
        assertNull(phone.sync.state)
    }

    @Test fun oneItemGoesToSomeoneElseAndComesBack() = runBlocking {
        val (mac, other, phone) = Triple(Device("mac"), Device("other"), Device("phone"))
        for (d in listOf(mac, other)) { d.open(); d.ask(52) }
        mac.add("GitHub")
        phone.open()
        eventually("the groups", mac, other) { mac.sync.last != null && other.sync.last != null }
        val (code, digits) = invite(mac)
        withContext(thread) { phone.sync.join(code) }
        digits()
        eventually("the digits") { phone.sync.digits != null }
        withContext(thread) { phone.sync.confirm() }
        eventually("the wait") { phone.sync.state?.situation == SyncState.Situation.Waiting && !phone.sync.working }
        assertNull(phone.sync.people)
        mac.ask(58, 3)
        eventually("the item", mac, phone) { phone.titles() == listOf("GitHub") && phone.sync.people == Sharing() }

        // A code for a device is none for a person, nor the other way round.
        val (theirCode, theirDigits) = invite(other, true)
        for ((wrong, person) in listOf(code to true, theirCode to false)) {
            withContext(thread) { if (person) phone.sync.meet(wrong) else phone.sync.join(wrong) }
            eventually("a refusal") { !phone.sync.working }
            assertEquals(if (person) R.string.share_wrong_code else R.string.sync_wrong_code, phone.sync.problem)
        }
        withContext(thread) { phone.sync.meet(theirCode) }
        val there = theirDigits()
        eventually("the digits of both") { phone.sync.personDigits != null }
        assertEquals(there, phone.sync.personDigits)
        assertNull("this is no device", phone.sync.digits)

        // Nothing without the owner.
        withContext(thread) { phone.sync.keepPerson("Yuki") { throw Declined() } }
        eventually("a no") { !phone.sync.working }
        assertNull("they know that they said no", phone.sync.problem)
        assertEquals("and can try again", there, phone.sync.personDigits)
        assertEquals(Sharing(), phone.sync.people)
        withContext(thread) { phone.sync.keepPerson(" Yuki ") {} }
        eventually("a yes") { !phone.sync.working }
        assertNull(phone.sync.personDigits)
        assertEquals(listOf("Yuki"), phone.sync.people?.people?.map { it.name })
        other.ask(72, "Hanako")
        eventually("both have confirmed", mac, other, phone) { phone.sync.people?.people?.single()?.isIn == true }

        val item = phone.vault.items().single()
        val yuki = phone.sync.people!!.people.single()
        assertEquals(listOf(yuki), phone.sync.people!!.possible(item.id))
        withContext(thread) { phone.sync.share(item.id, yuki, Sharing.Role.Reads, false) { throw Trouble(R.string.share_not_owner) } }
        eventually("another no") { !phone.sync.working }
        assertEquals(R.string.share_not_owner, phone.sync.problem)
        assertTrue(phone.sync.people!!.given.isEmpty())
        var done = 0
        withContext(thread) { phone.sync.share(item.id, yuki, Sharing.Role.Reads, true, { done++ }) {} }
        eventually("it is shared") { !phone.sync.working }
        assertEquals(1, done)
        assertNull(phone.sync.problem)
        assertEquals(listOf(Sharing.Share(item.id, yuki.id, Sharing.Role.Reads, true)), phone.sync.people!!.given(item.id))
        assertFalse(phone.sync.people!!.hasNothing(yuki))
        eventually("it arrives", other, phone) { other.titles() == listOf("GitHub") }
        assertEquals("dummy-GitHub", other.vault.reveal(other.vault.items()[0].id, Part.secret))
        eventually("they see whose it is", other) { other.sync.people?.received?.singleOrNull()?.role == Sharing.Role.Reads }

        withContext(thread) { phone.sync.takeBack(phone.sync.people!!.given.single()) }
        eventually("it is taken back", mac, other, phone) { phone.sync.people?.given?.isEmpty() == true }
        eventually("nothing is under way") { !phone.sync.working }

        // A vault goes with what comes into it later.
        val work = Space(phone.vault.name(null, "Work"), "Work")
        withContext(thread) { phone.sync.share(work, yuki, Sharing.Role.Reads, false) {} }
        eventually("the vault is shared") { !phone.sync.working }
        assertNull(phone.sync.problem)
        assertEquals(listOf(Sharing.Whole(work.id, yuki.id, Sharing.Role.Reads)), phone.sync.people!!.given(work))
        assertFalse(phone.sync.people!!.hasNothing(yuki))
        val git = phone.vault.items().single()
        phone.vault.arrange(git, git.shelf.copy(space = work.id))
        eventually("it is there", other, phone) { other.vault.spaces().lastOrNull()?.let { s -> s.isTheirs && s.given == "Work" && other.vault.items().any { it.shelf.space == s.id } } == true }
        eventually("they see whose vault it is", other) { other.sync.people?.receivedSpaces?.singleOrNull()?.role == Sharing.Role.Reads }
        withContext(thread) { phone.sync.takeBack(phone.sync.people!!.given(work).single()) }
        eventually("the vault is taken back", mac, other, phone) { phone.sync.people?.givenSpaces?.isEmpty() == true }
        eventually("nothing more is under way") { !phone.sync.working }
        withContext(thread) { phone.sync.forget(yuki) }
        eventually("they are forgotten") { !phone.sync.working }
        assertNull(phone.sync.problem)
        assertEquals(Sharing(), phone.sync.people)
        assertEquals(listOf("GitHub"), phone.titles())
        for (d in listOf(mac, other, phone)) { withContext(thread) { d.sync.stop() }; d.vault.close() }
        assertNull(phone.sync.people)
    }
}
