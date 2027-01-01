package com.quantumbox.gluon.dev

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

/** What is saved of what was typed, and which fields a card or an address goes into. */
class WalletTest {
    private val page = "https://shop.example.com"
    private fun f(name: String = "", auto: String = "", type: String = "text", label: String = "", at: String = page, hint: String = "", room: Int = Int.MAX_VALUE, options: List<String>? = null, shown: Boolean = true) =
        Field(html = mapOf("name" to name, "autocomplete" to auto, "type" to type, "label" to label), page = at, placeholder = hint, room = room, options = options, isShown = shown)
    private val card = mapOf("cc-number" to "4111111111111111", "cc-name" to "HANAKO TEST", "cc-exp-month" to "05", "cc-exp-year" to "2030", "cc-csc" to "123")
    private val home = mapOf(
        "name" to "\u5c71\u7530 \u82b1\u5b50", "family-name" to "\u5c71\u7530", "given-name" to "\u82b1\u5b50", "name-kana" to "\u30e4\u30de\u30c0 \u30cf\u30ca\u30b3",
        "family-name-kana" to "\u30e4\u30de\u30c0", "given-name-kana" to "\u30cf\u30ca\u30b3", "postal-code" to "1000001", "address-level1" to "\u6771\u4eac\u90fd",
        "address-level2" to "\u5343\u4ee3\u7530\u533a", "address-line1" to "\u5343\u4ee3\u75301-1", "address-line2" to "101", "country" to "Japan", "tel" to "090-1234-5678", "email" to "hanako@example.com",
    )
    /** What each field gets, by its position. */
    private fun filled(all: List<Field>, at: Int, values: Map<String, String>): Map<Int, Any> = Wallet.choose(all, at)?.let { s ->
        s.spots.mapNotNull { spot -> Wallet.value(s, spot, values)?.let { spot.index to (if (it is Put.Text) it.text else (it as Put.Option).index) } }.toMap()
    }.orEmpty()

    @Test fun `a card goes into the fields that ask for one`() {
        val hinted = listOf(f(auto = "cc-number"), f(auto = "cc-name"), f(auto = "cc-exp", hint = "MM / YY"), f(auto = "cc-csc", type = "password"), f("coupon"))
        assertEquals(mapOf(0 to "4111111111111111", 1 to "HANAKO TEST", 2 to "05 / 30", 3 to "123"), filled(hinted, 2, card))
        assertNull("something else was touched", Wallet.choose(hinted, 4))
        assertNull(Wallet.choose(hinted, null))
        val named = listOf(f("cardNumber"), f("cardExpMonth", options = listOf("--", "1", "2", "3", "4", "5")), f("cardExpYear", options = listOf("2029", "2030")), f("cardCvc", type = "tel"))
        assertEquals(mapOf(0 to "4111111111111111", 1 to 5, 2 to 1, 3 to "123"), filled(named, 0, card))
        val split = List(4) { f(auto = "cc-number", room = 4) } + f(auto = "cc-exp", room = 4)
        assertEquals(mapOf(0 to "4111", 1 to "1111", 2 to "1111", 3 to "1111", 4 to "0530"), filled(split, 0, card))
        assertEquals("nothing is cut off", emptyMap<Int, Any>(), filled(listOf(f(auto = "cc-number", room = 10)), 0, card))
    }

    @Test fun `a card goes nowhere else`() {
        assertNull("that of a library", Wallet.choose(listOf(f("cardNumber"), f("name")), 0))
        assertNull(Wallet.choose(listOf(f("username"), f("password", type = "password")), 1))
        // The frame of a payment service, and the page around it, of which neither gets what is meant for the other.
        val pay = "https://pay.example.net"
        val both = listOf(f("email", type = "email"), f(auto = "cc-number", at = pay), f(auto = "cc-csc", at = pay), f(auto = "cc-name"))
        assertEquals(setOf(1, 2), filled(both, 1, card).keys)
        assertEquals(setOf(3), filled(both, 3, card).keys)
        assertEquals("what cannot be seen gets nothing", setOf(0, 1), filled(listOf(f(auto = "cc-number"), f(auto = "cc-exp"), f(auto = "cc-csc", shown = false)), 0, card).keys)
    }

    @Test fun `an address is written as the page wants it`() {
        val japanese = listOf(
            f("sei", label = "\u59d3"), f("mei", label = "\u540d"), f("sei_kana", label = "\u305b\u3044"), f("zip1", room = 3), f("zip2", room = 4),
            f("pref", options = listOf("", "\u5317\u6d77\u9053", "\u6771\u4eac")), f("addr1", label = "\u4f4f\u6240"), f("tel1"), f("tel2"), f("tel3"), f("mail", type = "email"),
        )
        val got = filled(japanese, 3, home)
        assertEquals(listOf("\u5c71\u7530", "\u82b1\u5b50", "\u3084\u307e\u3060", "100", "0001", 2), (0..5).map(got::get))
        assertEquals("with what has no field of its own", "\u5343\u4ee3\u7530\u533a\u5343\u4ee3\u75301-1 101", got[6])
        assertEquals(listOf("090", "1234", "5678", "hanako@example.com"), (7..10).map(got::get))
        val english = listOf(f(auto = "shipping name"), f(auto = "shipping street-address"), f(auto = "shipping postal-code"), f(auto = "shipping country", options = listOf("France", "Japan")), f(auto = "billing name"), f(auto = "billing postal-code"))
        val abroad = mapOf("name" to "Hanako", "address-line1" to "1 Main St", "address-level2" to "Springfield", "address-level1" to "IL", "postal-code" to "62701", "country" to "JP")
        assertEquals(mapOf(0 to "Hanako", 1 to "1 Main St, Springfield, IL", 2 to "62701", 3 to 1), filled(english, 1, abroad))
        assertNull("a newsletter", Wallet.choose(listOf(f("name"), f("email", type = "email")), 1))
        // The login above it is a form of its own.
        val guest = listOf(f("email", type = "email"), f("password", type = "password"), f("name"), f("zip"), f("address"))
        assertNull(Wallet.choose(guest, 0))
        assertEquals(setOf(2, 3, 4), filled(guest, 3, home).keys)
    }

    private fun typed(all: List<Field>, at: Int?) = Fields.typed(all, at)?.let { it.user to it.passwords }

    @Test fun `a login can be saved, also a new one`() {
        assertEquals(1 to listOf(2), typed(listOf(f("q", type = "search"), f("email", type = "email"), f("pw", type = "password")), 2))
        assertEquals(0 to listOf(1, 2), typed(listOf(f("user"), f("new", "new-password", "password"), f("again", type = "password")), 0))
        assertEquals(null to listOf(0, 1, 2), typed(List(3) { f("pw$it", type = "password") }, 1))
        assertEquals("of two forms the one that was touched", 2 to listOf(3), typed(listOf(f("email", type = "email"), f("pw", type = "password"), f("email", type = "email"), f("pw", type = "password")), 3))
        assertNull("no password", typed(listOf(f("email", type = "email")), 0))
        assertNull("a search", typed(listOf(f("q", type = "search"), f("user"), f("pw", type = "password")), 0))
        assertNull("a card", typed(listOf(f(auto = "cc-number"), f("cvc", type = "password")), 0))
        assertNull("a code", typed(listOf(f(auto = "one-time-code", type = "password")), 0))
        assertEquals("not that of another site's frame", null to listOf(1), typed(listOf(f("user"), f("pw", type = "password", at = "https://pay.example.net")), 1))
    }

    @Test fun `the new password is the one that counts`() {
        val (any, new) = f(type = "password") to f(auto = "new-password", type = "password")
        assertEquals("a", Fields.password(listOf(any), listOf("a")))
        assertEquals("b", Fields.password(listOf(any, any), listOf("a", "b")))
        assertEquals("b", Fields.password(listOf(any, any, any), listOf("a", "b", "b")))
        assertEquals("b", Fields.password(listOf(any, new), listOf("a", "b")))
        assertEquals("b", Fields.password(listOf(any, new, new), listOf("a", "b", "")))
        assertNull("typed differently", Fields.password(listOf(any, any, any), listOf("a", "b", "c")))
        assertNull(Fields.password(listOf(any, new, new), listOf("a", "b", "c")))
        assertNull(Fields.password(listOf(any), listOf("")))
    }

    @Test fun `what was typed is handed on once`() {
        val one = Typed.hold(Typed(page, "shop.example.com", "hanako", "dummy"))
        assertNull(Typed.take(ByteArray(16)))
        val two = Typed.hold(Typed(page, "shop.example.com", "hanako", "dummy-2"))
        assertNull("only the last one is kept", Typed.take(one))
        val three = Typed.hold(Typed(page, "shop.example.com", "hanako", "dummy-3"))
        assertNotNull(Typed.take(three))
        assertNull(Typed.take(three))
        assertNull(Typed.take(two))
    }
}
