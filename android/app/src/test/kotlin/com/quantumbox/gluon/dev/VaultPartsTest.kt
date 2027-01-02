package com.quantumbox.gluon.dev

import androidx.compose.foundation.text.input.setTextAndPlaceCursorAtEnd
import java.io.File
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import kotlinx.coroutines.runBlocking
import org.junit.Test

class VaultPartsTest {
    private fun hex(b: ByteArray) = b.joinToString("") { "%02x".format(it) }
    private fun bytes(s: String) = s.chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    @Test fun `messages are written in the one accepted form`() {
        for ((v, s) in listOf(
            0 to "00", 23 to "17", 24 to "1818", 255 to "18ff", 256 to "190100", 65536 to "1a00010000", 0x1_0000_0000 to "1b0000000100000000", -1L to "1bffffffffffffffff",
            true to "01", "aé" to "6361c3a9", byteArrayOf(1, 2) to "420102", listOf(1, listOf("x"), emptyList<Any>()) to "830181617880",
        )) assertEquals(s, hex(Cbor.write(v)))
        val p = Parts(Cbor.read(bytes("ff" + "8418ff6178420102" + "8101"), 1), 4)
        assertEquals(255L, p.number())
        assertEquals("x", p.text())
        assertArrayEquals(byteArrayOf(1, 2), p.bytes())
        assertEquals(listOf(1L), (p.next()))
        for (bad in listOf("", "18", "0000", "6261", "8201", "9affffffff", "bb", "5bffffffffffffffff", "81".repeat(40) + "00"))
            assertThrows(bad, BadMessage::class.java) { Cbor.read(bytes(bad)) }
    }

    @Test fun `operations and errors have the numbers of vault-service`() {
        val service = File("../../crates/vault-service/src/lib.rs").readText()
        fun numbers(of: String) = Regex("^    (\\w+) = (\\d+),$", RegexOption.MULTILINE).findAll(service.substringAfter("pub enum $of {").substringBefore("\n}")).associate { it.groupValues[1] to it.groupValues[2] }
        fun mine(text: String) = Regex("const val ([A-Z_]+) = (\\d+)\n").findAll(text).associate { it.groupValues[1].split('_').joinToString("") { w -> w.lowercase().replaceFirstChar(Char::uppercase) } to it.groupValues[2] }
        val code = File("src/main/kotlin/com/quantumbox/gluon/dev/PhoneVault.kt").readText()
        val (failures, ops) = mine(code.substringAfter("class Failure").substringBefore("class Bytes")) to mine(code.substringAfter("private val line"))
        val sync = mine(File("src/main/kotlin/com/quantumbox/gluon/dev/PhoneSync.kt").readText()).filterKeys { it.startsWith("Sync") || it.startsWith("Share") }
        assertEquals(41 to 17, ops.size to sync.size)
        for ((n, v) in ops + sync) assertEquals(n, numbers("Op")[n], v)
        for ((n, v) in failures) assertEquals(n, numbers("Code")[if (n == "Integrity") "IntegrityFailure" else if (n == "Rollback") "RollbackRejected" else n], v)
    }

    @Test fun `only what was touched is sent`() {
        val none = emptyList<Any>()
        val saved = Item(Bytes(byteArrayOf(1)), Item.LOGIN, "GitHub", "hanako", listOf("https://github.com"), true, true, true, listOf("PIN", "Hint"), listOf("a", "b"), whole = listOf(true), hidden = listOf(true, false))
        val e = Editing(saved)
        assertEquals(List(8) { none }, e.change())
        assertEquals(false, e.changed)
        e.title = "Work"
        e.extras[1].value.setTextAndPlaceCursorAtEnd("new")
        e.removesCode = true
        e.removedPasskeys += 1
        assertEquals(listOf(listOf("Work"), none, none, listOf(""), none, none, listOf(listOf(listOf("PIN", true, listOf(0), none), listOf("Hint", false, none, listOf("new")))), listOf(1)), e.change())
        e.show("a note")
        assertEquals("only read", none, e.change()[5])

        val new = Editing()
        assertEquals(false, new.changed || new.isComplete)
        new.sites[0].url = "shop.example.com/login"
        new.nameAfterSite()
        assertEquals("shop.example.com", new.title)
        new.title = "Shop"
        new.sites[0].url = "other.example.com"
        new.nameAfterSite()
        assertEquals("the owner's own name stays", "Shop", new.title)
        new.completeSites()
        assertEquals(listOf(listOf("Shop"), none, none, none, listOf(listOf(listOf("https://other.example.com", false))), none, none, none), new.change())
        for (n in 12..40) assertEquals(n, Editing.password(n, n % 2 == 0).length)
    }

    @Test fun `the check names each thing once, the worst first`() {
        fun login(n: Byte, title: String, site: String = "https://$n.example.com", shelf: Shelf = Shelf()) = Item(Bytes(byteArrayOf(n)), Item.LOGIN, title, "", listOf(site), true, false, false, shelf = shelf)
        val all = listOf(login(1, "Leaked"), login(2, "Plain", "http://example.com"), login(3, "Away", shelf = Shelf(archived = true)), login(4, "Fine"))
        val reviews = mapOf(all[0].id to Review(true, 1, isLeaked = true), all[2].id to Review(true, 1), all[3].id to Review(false, 0, lacksCode = true))
        assertEquals(
            listOf(R.string.check_leaked to "Leaked", R.string.check_same to "Leaked", R.string.check_weak to "Leaked", R.string.check_open to "Plain", R.string.check_code to "Fine"),
            findings(all, reviews).map { it.name to it.items.single().title })
        assertEquals(emptyList<Finding>(), findings(all.drop(2).take(1), reviews))
    }

    @Test fun `a badge has the first letter, and always the same color`() {
        fun item(title: String, kind: Int = Item.LOGIN) = Item(Bytes(byteArrayOf(1)), kind, title, "", emptyList(), true, false, false)
        assertEquals(listOf("G", "3", null, null), listOf(item("「github"), item("3D"), item("…"), item("Visa", Item.CARD)).map { it.letter })
        assertEquals(hue("GitHub"), hue("github"))
        for (n in listOf("", "GitHub", "x".repeat(200))) assertEquals(true, hue(n) in 0f..330f)
        for (n in 4..12) assertEquals(true, Regex("[0-9]{$n}").matches(pin(n)))
    }

    @Test fun `a card and an address have a place for each of their parts`() {
        val none = emptyList<Any>()
        val new = Editing()
        new.title = "Visa"
        val before = new.change()
        new.turnInto(Item.CARD)
        assertEquals(listOf("cc-exp", "cc-csc"), new.extras.map { it.name })
        assertEquals("an empty place is nothing", before, new.change())
        new.extras[1].value.setTextAndPlaceCursorAtEnd("123")
        assertEquals(listOf(listOf(listOf("cc-csc", true, none, listOf("123")))), new.change()[6])
        new.turnInto(Item.ADDRESS)
        assertEquals("what was typed stays", "cc-csc", new.extras.last().name)
        new.extras.removeAt(new.extras.lastIndex)
        new.turnInto(Item.LOGIN)
        assertEquals(before, new.change())

        val e = Editing(Item(Bytes(byteArrayOf(1)), Item.ADDRESS, "Home", "Hanako", emptyList(), false, false, false, listOf("tel", "note", "postal-code"), emptyList(), whole = emptyList(), hidden = listOf(false, false, false)))
        assertEquals(false, e.changed)
        assertEquals(listOf("name-kana", "organization", "tel", "note", "postal-code", "address-level1"), e.extras.map { it.name }.take(6))
        e.remove(e.extras[2])
        assertEquals("tel", e.extras[2].name)
        assertEquals(listOf(listOf(listOf("note", false, listOf(1), none), listOf("postal-code", false, listOf(2), none))), e.change()[6])
    }

    private val page = "https://example.com"
    private fun input(type: String = "text", auto: String = "", at: String? = page) = Field(html = mapOf("type" to type, "autocomplete" to auto), page = at)

    @Test fun `the fields of a login are found`() {
        assertEquals(mapOf(Use.User to 1, Use.Password to 2), Fields.choose(listOf(input("search"), input(), input("password")), 1))
        assertEquals(mapOf(Use.User to 0, Use.Password to 1), Fields.choose(listOf(input(auto = "username"), input("password", "current-password")), null))
        assertEquals("the first of two steps", mapOf(Use.User to 0), Fields.choose(listOf(input("email")), 0))
        assertEquals(mapOf(Use.Code to 1), Fields.choose(listOf(input(), input(auto = "one-time-code")), 1))
        assertEquals(mapOf(Use.Password to 0), Fields.choose(listOf(Field(type = 0x81, page = page)), 0))
    }

    @Test fun `of several forms it is the one that was touched`() {
        val two = listOf(input("email"), input("password"), input("email"), input("password"))
        for (at in 0..1) assertEquals(mapOf(Use.User to 0, Use.Password to 1), Fields.choose(two, at))
        for (at in 2..3) assertEquals(mapOf(Use.User to 2, Use.Password to 3), Fields.choose(two, at))
        val account = listOf(input("email"), input("password", "new-password"), input(), input("password"))
        for (at in 0..1) assertEquals(emptyMap<Use, Int>(), Fields.choose(account, at))
        for (at in 2..3) assertEquals(mapOf(Use.User to 2, Use.Password to 3), Fields.choose(account, at))
        assertEquals("no name of another form", mapOf(Use.Password to 2), Fields.choose(listOf(input("email"), input("password", "new-password"), input("password")), 2))
        assertEquals("a password asked for alone, then the news", mapOf(Use.User to 1), Fields.choose(listOf(input("password"), input("email")), 1))
    }

    @Test fun `nothing else is`() {
        assertEquals("a search", emptyMap<Use, Int>(), Fields.choose(listOf(input("search"), input(), input("password")), 0))
        assertEquals("a new account", emptyMap<Use, Int>(), Fields.choose(listOf(input(), input("password", "new-password")), 1))
        assertEquals("no page", emptyMap<Use, Int>(), Fields.choose(listOf(input("password", at = null)), 0))
        // The page around a frame of another site, and the frame itself.
        val both = listOf(input("email", at = "https://evil.example"), input("password"), input("password", at = "https://evil.example"))
        assertEquals(mapOf(Use.Password to 1), Fields.choose(both, 1))
        assertEquals(mapOf(Use.User to 0, Use.Password to 2), Fields.choose(both, 2))
    }

    @Test fun `a site names the app that its logins are for`() {
        val key = List(32) { "%02X".format(it) }.joinToString(":")
        fun said(app: String = "com.example.app", relation: String = "delegate_permission/common.get_login_creds", space: String = "android_app", keys: String = key) =
            """[{"relation":["x"]}, 7, {"relation":["$relation"],"target":{"namespace":"$space","package_name":"$app","sha256_cert_fingerprints":["$keys"]}}]"""
        assertArrayEquals(ByteArray(32) { it.toByte() }, AppLink.keys(said(), "com.example.app").single())
        for (other in listOf(said(app = "com.example.app2"), said(relation = "delegate_permission/common.handle_all_urls"), said(space = "web"), said(keys = key.drop(3)), "{}", "[", "", "[{\"target\":7}]"))
            assertEquals(other, 0, AppLink.keys(other, "com.example.app").size)

        assertEquals("https://example.com", AppLink.origin("https://Example.com/login?x=1"))
        assertEquals("https://example.com:8443", AppLink.origin("https://example.com:8443"))
        for (bad in listOf("http://example.com", "https://a@example.com", "example.com", "https://", "a b")) assertEquals(bad, null, AppLink.origin(bad))
        assertEquals(true, AppLink.looksLike("https://github.com/login", "com.github.android"))
        assertEquals(false, AppLink.looksLike("https://www.example.com", "com.github.www"))
    }

    @Test fun `every browser can be seen`() {
        val named = Regex("<package android:name=\"([\\w.]+)\"").findAll(File("src/main/AndroidManifest.xml").readText()).map { it.groupValues[1] }.toSet()
        assertEquals(Browsers.known.keys, named)
        for (c in Browsers.known.values.flatten()) assertEquals(true, Regex("[0-9a-f]{64}").matches(c))
    }

    @Test fun `the list shows what was asked for`() {
        fun item(title: String, kind: Int = Item.LOGIN, site: String = "https://example.com", shelf: Shelf = Shelf()) = Item(Bytes(title.toByteArray()), kind, title, "", listOf(site), true, false, false, shelf = shelf)
        val all = listOf(
            item("GitHub", shelf = Shelf(favorite = true, tags = listOf("Work"), space = "Home")), item("Old", site = "http://example.com", shelf = Shelf(favorite = true, archived = true, tags = listOf("Past"), space = "Old job")),
            item("Shop", site = "http://shop.example.com"), item("Router", site = "http://localhost:8080"), item("Token", Item.TOKEN), item("Bank"),
            item("Gone", shelf = Shelf(favorite = true, archived = true, trashed = 1)))
        val reviews = mapOf(all[5].id to Review(true, 0), all[0].id to Review(false, 0, lacksCode = true))
        fun names(f: Filter) = all.filter { f.lists(it, reviews[it.id]) }.map { it.title }
        assertEquals(listOf("GitHub", "Shop", "Router", "Token", "Bank"), names(Filter.All))
        assertEquals(listOf("GitHub"), names(Filter.Favorites))
        assertEquals(listOf("GitHub"), names(Filter.Tag("Work")))
        assertEquals(listOf("GitHub"), names(Filter.In(Space("Home", "At home"))))
        assertEquals(listOf("Shop", "Router", "Token", "Bank"), names(Filter.In(Space())))
        assertEquals(listOf("Token"), names(Filter.Kind(Item.TOKEN)))
        assertEquals(listOf("Shop", "Bank"), names(Filter.Attention))
        assertEquals(listOf("Old"), names(Filter.Archive))
        assertEquals(listOf("Gone"), names(Filter.Trash))
        assertEquals(listOf("GitHub"), names(Filter.Codes))
        assertEquals("not those of the archive", listOf("Work"), all.tags)
        assertEquals(listOf("GitHub"), all.found("work").map { it.title })
        for ((tag, fits) in listOf("Work" to true, "仕事" to true, " " to false, "a\nb" to false, "\uD83D\uDE00".repeat(60) to true, "a".repeat(61) to false)) assertEquals(tag, fits, isTag(tag))
    }

    @Test fun `a vault of someone else takes only what its owner allows`() {
        val (yuki, ken) = Sharing.Person(Bytes(byteArrayOf(1)), "Yuki", true) to Sharing.Person(Bytes(byteArrayOf(2)), "Ken", false)
        fun theirs(c: Char) = Space("@" + c.toString().repeat(32))
        val (read, write, ended, work) = listOf(theirs('a'), theirs('b'), theirs('c'), Space("Work"))
        val spaces = listOf(Space(), work, read, write, ended)
        fun item(n: Int, space: Space) = Item(Bytes(byteArrayOf(n.toByte())), Item.LOGIN, "Dummy", "", emptyList(), true, false, false, shelf = Shelf(space = space.id))
        val (single, own) = item(9, Space()) to item(8, work)
        val all = Sharing.read(
            listOf(listOf(listOf(yuki.id.b, "Yuki", 1L), listOf(ken.id.b, "Ken", 0L)), emptyList<Any>(), listOf(listOf(single.id.b, yuki.id.b, 1L)), emptyList<Any>()),
            listOf(listOf(listOf(work.id, yuki.id.b, 6L)), listOf(listOf(read.id, yuki.id.b, 1L), listOf(write.id, yuki.id.b, 2L))))
        assertEquals(listOf(Sharing.Whole(work.id, yuki.id, Sharing.Role.Changes, true)), all.given(work))
        assertEquals(listOf(false, false, true, true, true), spaces.map { it.isTheirs })
        assertEquals(listOf(true, true, false, true, false), spaces.map(all::takes))
        assertEquals("an ended one is a copy", listOf(true, true, false, true, true), spaces.map { all.mayChange(item(1, it)) })
        assertEquals(listOf(Space(), work, write), all.places(own, spaces))
        assertEquals("what came by itself is not passed on", listOf(Space(), work), all.places(single, spaces))
        for (s in listOf(read, write, ended)) assertEquals(emptyList<Space>(), all.places(item(1, s), spaces))
        assertEquals("who has confirmed", listOf(yuki), all.possible(Space("Home")))
        val full = all.copy(givenSpaces = (0 until 10).map { Sharing.Whole("$it", yuki.id, Sharing.Role.Reads) })
        assertEquals(emptyList<Sharing.Person>(), full.possible(work))
        assertEquals("they can be changed", listOf(yuki), full.possible(Space("3")))
        assertFalse(all.copy(given = emptyList(), received = emptyList(), receivedSpaces = emptyList()).hasNothing(yuki))
        assertTrue(all.hasNothing(ken))
    }

    @Test fun `about a leak each password is asked once a day, and only by five digits`() = runBlocking<Unit> {
        val asked = java.util.Collections.synchronizedList(mutableListOf<String>())
        var down = false
        var written = emptySet<String>()
        val service = LeakAsking { asked += it; if (down) throw java.io.IOException(); "answer for $it" }
        fun id(n: Int) = ByteArray(16) { n.toByte() }
        var logins = listOf(listOf(id(1), id(11), "5BAA6"), listOf(id(2), id(12), "5BAA6"), listOf(id(3), id(13), "00000"))
        val vault: suspend (Int, Array<Any>) -> Any = { op, v ->
            if (op == PhoneVault.LEAK_PREFIXES) logins else listOf(if (v[2] == "answer for 5BAA6") 7L else 0L)
        }
        val leaks = Leaks(service) { written = it }
        assertEquals(setOf(Bytes(id(1)), Bytes(id(2))), leaks.find(1000, vault))
        assertEquals(listOf("00000", "5BAA6"), asked.sorted())
        leaks.find(1000 + Leaks.GOOD - 1, vault)
        // Also after the app was ended.
        assertEquals(setOf(Bytes(id(1)), Bytes(id(2))), Leaks(service, written).find(2000, vault))
        assertEquals(2, asked.size)
        logins = listOf(listOf(id(1), id(21), "11111"))
        assertEquals("with another password", emptySet<Bytes>(), leaks.find(2000, vault))
        assertEquals("11111", asked.last())
        down = true
        assertThrows(java.io.IOException::class.java) { runBlocking { leaks.find(2000 + Leaks.GOOD, vault) } }
    }

    @Test fun `the trash keeps an item for 30 days, and the list can be sorted by date`() {
        fun item(title: String, kind: Int = Item.LOGIN, shelf: Shelf = Shelf()) = Item(Bytes(title.toByteArray()), kind, title, "", emptyList(), true, false, false, shelf = shelf)
        assertEquals(null, item("a").daysLeftInTrash(0))
        for ((now, left) in listOf(1000L to 30L, 1001L to 30L, 1000 + Shelf.DAY to 29L, 1000 + 29 * Shelf.DAY to 1L, 1000 + 99 * Shelf.DAY to 1L)) assertEquals(left, item("a", shelf = Shelf(trashed = 1000)).daysLeftInTrash(now))
        val all = listOf(item("x", Item.DAMAGED), item("b", shelf = Shelf(created = 1, changed = 9)), item("c", shelf = Shelf(created = 2, changed = 2)), item("a"))
        assertEquals(listOf("a", "b", "c", "x"), Order.Name.sorted(all).map { it.title })
        assertEquals(listOf("c", "b", "a", "x"), Order.Created.sorted(all).map { it.title })
        assertEquals(listOf("b", "c", "a", "x"), Order.Changed.sorted(all).map { it.title })
        assertEquals(listOf("a", "\uD83D\uDE00", "1"), "a\uD83D\uDE001".characters())
    }

    @Test fun `items are found whatever the case, width or kana`() {
        fun item(title: String, user: String = "", site: String = "") = Item(Bytes(byteArrayOf()), Item.LOGIN, title, user, listOf(site), true, false, false)
        val all = listOf(item("My GitHub"), item("GitHub", "hanako"), item("ぎんこう", site = "https://bank.example.com"), item("Café"))
        fun names(s: String) = all.found(s).map { it.title }
        assertEquals(listOf("GitHub", "My GitHub"), names("ｇｉｔ"))
        assertEquals(listOf("GitHub"), names("git hana"))
        assertEquals(listOf("ぎんこう"), names("ギンコウ"))
        assertEquals(listOf("ぎんこう"), names("bank.example"))
        assertEquals(listOf("Café"), names("cafe"))
        assertEquals(all.map { it.title }, names(" "))
    }
}
