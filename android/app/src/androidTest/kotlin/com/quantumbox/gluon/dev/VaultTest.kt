package com.quantumbox.gluon.dev

import android.content.Context
import androidx.test.core.app.ActivityScenario
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.math.BigInteger
import java.security.AlgorithmParameters
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith

/** The real vault on a phone, filled from a backup as from a Mac. Every secret is made up. Needs a finger: android/test-key.sh */
@RunWith(AndroidJUnit4::class)
class VaultTest {
    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val places = File(context.noBackupFilesDir, "test-${UUID.randomUUID()}")
    private val onMac = "correct horse battery staple"
    private val onPhone = "another long pass phrase 42"

    @After fun clean() {
        places.deleteRecursively()
        Latch.remove(context)
    }

    private fun call(handle: Long, op: Int, vararg v: Any) = PhoneVault.call(handle, op, v.asList())

    private fun backup(vararg titles: String, more: (mac: Long, session: Long) -> Unit = { _, _ -> }): File {
        val folder = File(places, UUID.randomUUID().toString()).apply { mkdirs() }
        val mac = Parts(call(0, PhoneVault.OPEN, folder.path, ""), 2).number()
        try {
            call(mac, 3, onMac, false)
            val session = Parts(call(mac, 4, 1, onMac), 2).number()
            for (t in titles) {
                val none = emptyList<Any>()
                call(mac, 10, session, UUID.randomUUID().toString().replace("-", "").chunked(2).map { it.toInt(16).toByte() }.toByteArray(), Item.LOGIN, listOf(
                    listOf(t), listOf("hanako"), listOf("dummy-$t"), listOf("JBSWY3DPEHPK3PXP"), listOf(listOf(listOf("https://github.com", false))), none, none, none))
            }
            more(mac, session)
            return File(places, "${UUID.randomUUID()}.gluonbackup").also { call(mac, 18, session, it.path, 1, onMac) }
        } finally { call(mac, PhoneVault.CLOSE) }
    }

    private fun refused(code: Int, act: suspend () -> Unit) = try {
        runBlocking { act() }
        fail("was not refused")
    } catch (e: Failure) { assertEquals(code, e.code) }

    @Test fun aBackupFromTheMacOpensHereAndFillsOnlyItsPages() = runBlocking {
        val vault = PhoneVault(File(places, "phone"))
        assertEquals(Situation.NothingYet, vault.look())
        val file = backup("GitHub", "Work")
        refused(Failure.UNLOCK_FAILED) { vault.bring(file, "not this one, surely", onPhone) }
        refused(Failure.WEAK_PASSWORD) { vault.bring(file, onMac, "short") }
        assertEquals(2, vault.bring(file, onMac, onPhone))
        refused(Failure.UNLOCK_FAILED) { vault.unlock(onMac) }
        vault.unlock(onPhone)
        val one = vault.items().first { it.title == "GitHub" }
        assertEquals(Item(one.id, Item.LOGIN, "GitHub", "hanako", listOf("https://github.com"), true, false, true, revision = one.revision, shelf = one.shelf), one)
        assertEquals("dummy-GitHub", vault.reveal(one.id, Part.secret))
        assertEquals(6, vault.code(one.id).code.length)

        val fits = vault.logins(Wanted.Password, "https://github.com/login")
        assertEquals(setOf("GitHub", "Work"), fits.map { it.title }.toSet())
        assertEquals("hanako" to "dummy-Work", vault.fill(Wanted.Password, "https://github.com/login", fits.first { it.title == "Work" }))
        assertEquals(6, vault.fill(Wanted.Code, "https://github.com", fits[0]).second.length)
        for (page in listOf("https://github.com.example.net", "https://example.net")) {
            assertTrue(page, vault.logins(Wanted.Password, page).isEmpty())
            refused(Failure.NOT_FOUND) { vault.fill(Wanted.Password, page, fits[0]) }
        }
        // Anyone on the way can read and change a page without TLS.
        refused(Failure.BAD_SITE) { vault.logins(Wanted.Password, "http://github.com") }
        refused(Failure.BAD_SITE) { vault.fill(Wanted.Password, "http://github.com", fits[0]) }

        // Two with the same password, until one of them is out of the way.
        val same = backup("GitHub") { mac, s ->
            val none = emptyList<Any>()
            call(mac, 10, s, PhoneVault.number(), Item.CARD, listOf(listOf("Travel"), listOf("HANAKO TEST"), listOf("4111 1111 1111 1111"), none, none, none, listOf(listOf(listOf("cc-exp", false, none, listOf("05/30")), listOf("PIN", true, none, listOf("0000")))), none))
            call(mac, 10, s, PhoneVault.number(), Item.LOGIN, listOf(listOf("Work"), none, listOf("dummy-GitHub"), none, listOf(listOf(listOf("https://github.com", false))), none, none, none))
        }
        vault.bring(same, onMac, onPhone)
        vault.unlock(onPhone)
        // A card fits every page with TLS, and never gives what no page asks for.
        val travel = vault.logins(Wanted.Card, "https://shop.example.com").single()
        assertEquals(mapOf("cc-number" to "4111111111111111", "cc-name" to "HANAKO TEST", "cc-exp-month" to "05", "cc-exp-year" to "2030"), vault.parts(Wanted.Card, "https://shop.example.com", travel))
        refused(Failure.BAD_SITE) { vault.logins(Wanted.Card, "http://shop.example.com") }
        assertTrue(vault.logins(Wanted.Address, "https://shop.example.com").isEmpty())
        assertEquals("the next backup would undo it", false, vault.syncs())

        val work = vault.items().first { it.title == "Work" }
        assertEquals(1, vault.review()[work.id]?.others)
        vault.arrange(work, Shelf(archived = true, tags = listOf("Past")))
        refused(Failure.REVISION_CONFLICT) { vault.arrange(work, Shelf()) }
        vault.items().first { it.title == "Work" }.shelf.let { assertEquals(Shelf(archived = true, tags = listOf("Past"), created = it.created, changed = it.changed), it) }
        assertEquals(listOf("GitHub"), vault.logins(Wanted.Password, "https://github.com/login").map { it.title })
        assertNull(vault.review()[work.id])

        // Into the trash and out of it, another one like it, and what was made and never saved.
        val (job, name) = vault.name(null, "Job").let { it to Space(it, "Job") }
        assertEquals(listOf(Space(), name), vault.spaces())
        refused(Failure.ALREADY_EXISTS) { vault.name(null, "Job") }
        vault.items().first { it.title == "Work" }.let { vault.arrange(it, it.shelf.copy(space = job)) }
        assertEquals(job, vault.name(name, "Jobs"))
        assertEquals(listOf(Space(), Space(job, "Jobs")), vault.spaces())
        vault.drop(name, false)
        assertEquals(listOf(Space()), vault.spaces())
        assertEquals("", vault.items().first { it.title == "Work" }.shelf.space)
        vault.arrange(vault.items().first { it.title == "GitHub" }, Shelf(trashed = 1))
        assertTrue(vault.logins(Wanted.Password, "https://github.com/login").isEmpty())
        val gone = vault.items().first { it.title == "GitHub" }
        assertTrue(gone.shelf.trashed!! > 1_700_000_000)
        assertEquals("nothing is that old", 0, vault.emptyTrash(1_700_000_000))
        vault.arrange(gone, gone.shelf.copy(trashed = null))
        vault.duplicate(vault.items().first { it.title == "GitHub" }, "Copy")
        val copy = vault.items().first { it.title == "Copy" }
        assertEquals("dummy-GitHub", vault.reveal(copy.id, Part.secret))
        vault.arrange(copy, copy.shelf.copy(trashed = 1))
        assertEquals(1, vault.emptyTrash())
        assertEquals(setOf("GitHub", "Work", "Travel"), vault.items().map { it.title }.toSet())

        // A file goes in and comes out as it was.
        val (from, to) = File(places, "from") to File(places, "to")
        from.writeBytes(ByteArray(700_000) { (it % 251).toByte() })
        vault.addFile(vault.items().first { it.title == "GitHub" }, from, "scan.pdf")
        val holder = vault.items().first { it.title == "GitHub" }
        val scan = vault.files(holder).single()
        assertEquals(ItemFile(scan.id, "scan.pdf", 700_000, true), scan)
        vault.saveFile(holder, scan, to)
        assertTrue(from.readBytes().contentEquals(to.readBytes()))
        vault.removeFile(holder, scan)
        assertTrue(vault.files(holder).isEmpty())
        refused(Failure.NOT_FOUND) { vault.saveFile(holder, scan, File(places, "again")) }
        vault.keepMade("made-on-the-phone", "example.com")
        val made = vault.made().single()
        assertEquals("example.com", made.site)
        assertEquals("made-on-the-phone", vault.reveal(made.id, Part.secret))
        assertEquals(6, vault.words().size)

        // A newer backup replaces everything.
        vault.bring(backup("Only one"), onMac, onPhone)
        vault.unlock(onPhone)
        assertEquals(listOf("Only one"), vault.items().map { it.title })
        assertEquals(1, File(places, "phone/vaults").list()!!.size)
        vault.close()
        refused(Failure.SESSION_EXPIRED) { vault.items() }
    }

    @Test fun aPasskeyFromTheMacSignsInOnlyAtItsSite() = runBlocking {
        val vault = PhoneVault(File(places, "phone"))
        vault.look()
        val none = emptyList<Any>()
        var made = ByteArray(0)
        val file = backup { mac, session -> // 39 makes a passkey, 7 is ES256
            made = Parts(call(mac, 39, session, 0, "example.com", "hanako", "handle".toByteArray(), none, listOf(7), none), 2).run { bytes(); bytes() }
        }
        vault.bring(file, onMac, onPhone)
        vault.unlock(onPhone)
        val hash = ByteArray(32) { 7 }
        val here = SignIn("example.com", hash, emptyList())
        val key = vault.passkeys(here).single()
        assertEquals("hanako", key.user)
        assertEquals(listOf(key), vault.passkeys(SignIn("example.com", hash, listOf(ByteArray(16), key.credential.b))))
        assertTrue(vault.passkeys(SignIn("example.com", hash, listOf(ByteArray(16)))).isEmpty())
        assertTrue(vault.passkeys(SignIn("login.example.com", hash, emptyList())).isEmpty())
        refused(Failure.NOT_FOUND) { vault.sign(SignIn("example.net", hash, emptyList()), key) }

        val signed = vault.sign(here, key)
        assertEquals("handle", String(signed.user))
        assertArrayEquals(MessageDigest.getInstance("SHA-256").digest("example.com".toByteArray()), signed.authenticator.copyOf(32))
        // The two halves of the public key, after their names in what the site was given.
        fun half(name: Int): BigInteger {
            val at = (0..made.size - 35).last { made[it] == name.toByte() && made[it + 1] == 0x58.toByte() && made[it + 2] == 32.toByte() }
            return BigInteger(1, made.copyOfRange(at + 3, at + 35))
        }
        val curve = AlgorithmParameters.getInstance("EC").run { init(ECGenParameterSpec("secp256r1")); getParameterSpec(ECParameterSpec::class.java) }
        val public = KeyFactory.getInstance("EC").generatePublic(ECPublicKeySpec(ECPoint(half(0x21), half(0x22)), curve))
        assertTrue(Signature.getInstance("SHA256withECDSA").run { initVerify(public); update(signed.authenticator); update(hash); verify(signed.signature) })
        vault.close()
    }

    /** As when Android ends a screen while the slow work on a password still goes on. */
    @Test fun itClosesAlsoWhenTheScreenIsGone() {
        val folder = File(places, "phone")
        val vault = PhoneVault(folder)
        runBlocking {
            vault.look()
            vault.bring(backup("GitHub"), onMac, onPhone)
        }
        val screen = CoroutineScope(Dispatchers.Main.immediate)
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            screen.launch { vault.unlock(onPhone) }
            screen.launch { vault.close() }
            screen.cancel()
        }
        val next = PhoneVault(folder)
        runBlocking {
            assertEquals(Situation.Ready, next.look()) // else it is in use
            next.close()
        }
    }

    @Test fun aFingerOpensItInANewProgram() {
        val folder = File(places, "phone")
        runBlocking {
            val first = PhoneVault(folder)
            first.look()
            first.bring(backup("GitHub"), onMac, onPhone)
            Latch.keep(context, first.unlock(onPhone))
            first.close()
        }
        ActivityScenario.launch(MainActivity::class.java).use { s ->
            var activity: MainActivity? = null
            s.onActivity { activity = it }
            val latch = Latch.load(context)!!
            val kept = runBlocking { withContext(Dispatchers.Main) { latch.open(activity!!, "test") } }
            runBlocking {
                val next = PhoneVault(folder)
                assertEquals(Situation.Ready, next.look())
                next.unlock(kept)
                assertEquals(1, next.items().size)
                next.close()
            }
        }
    }

    @Test fun theWayInEnds() {
        val now = System.currentTimeMillis()
        val kept = PhoneVault.Kept(ByteArray(32), byteArrayOf(1))
        val latch = Latch.keep(context, kept, now)
        assertTrue(!latch.isOver(now + Latch.LIFE - 1) && latch.isOver(now + Latch.LIFE + 1) && latch.isOver(now - 1))
        repeat(Latch.FAILURES - 1) { Latch.load(context)!!.countFailure(context) }
        assertNotNull(Latch.load(context))
        Latch.load(context)!!.countFailure(context)
        assertNull(Latch.load(context))
    }
}
