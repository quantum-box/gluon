package com.quantumbox.gluon.dev

import java.text.Normalizer
import java.util.Locale

/** What goes into one field: a text, or one of its options. */
sealed interface Put {
    data class Text(val text: String) : Put
    data class Option(val index: Int) : Put
}

/**
 * Which fields of a page ask for a card or an address, and what to put into each. As chrome/extension/forms.js, without what
 * Android does not tell: where a form ends, and how large a field is. The same words are there in Japanese to be read.
 */
object Wallet {
    /** [at] and [of]: fields of the same part that stand beside each other share it. */
    class Spot(val index: Int, val field: Field, val part: String, val at: Int, val of: List<Field>)
    class Section(val wanted: Wanted, val spots: List<Spot>)

    /** Of a page that asks for the same twice, such as where to send it and where to send the bill, only the part around [focused]. */
    fun choose(all: List<Field>, focused: Int?): Section? {
        val at = all.getOrNull(focused ?: return null) ?: return null
        return listOf(Wanted.Card, Wanted.Address).firstNotNullOfOrNull { wanted -> spots(all, focused, at.page, wanted)?.let { Section(wanted, it) } }
    }

    /** Also a field that hides what is typed, such as the security code. That is no password. */
    fun isCard(f: Field) = part(f, Wanted.Card) != null

    private fun spots(all: List<Field>, focused: Int, page: String?, wanted: Wanted): List<Spot>? {
        class Found(val index: Int, val part: String, val scope: String)
        val sections = mutableListOf<MutableList<Found>>()
        var ended = true
        for (i in all.indices.filter { all[it].page == page && all[it].isShown }) {
            val f = all[i]
            val part = part(f, wanted)
            if (part == null) {
                // The login beside it is a form of its own.
                if (Fields.isPassword(f) && !isCard(f)) ended = true
                continue
            }
            val found = Found(i, part, hints(f).filter { it !in HINTS && it !in listOf("on", "off") }.joinToString(" "))
            val now = sections.lastOrNull()
            if (now == null || ended || now.last().scope != found.scope || now.last().part != part && now.any { it.part == part }) sections += mutableListOf(found) else now += found
            ended = false
        }
        val section = sections.find { s -> s.any { it.index == focused } } ?: return null
        val parts = section.map { it.part }.toSet()
        // A "card number" may be that of a library or a bank, whose card is no credit card. A store's list of prefectures or a
        // newsletter is no address. In a frame of a payment service there can be one field of the card alone.
        val fits = if (wanted == Wanted.Card) {
            section.any { "cc-number" in hints(all[it.index]) } || all.any { it.page != page } && section.any { s -> hints(all[s.index]).any { it.startsWith("cc-") } } ||
                "cc-number" in parts && parts.any { it.startsWith("cc-exp") }
        } else parts.count { it == "postal-code" || it in LINES } >= 2
        if (!fits) return null
        return section.mapIndexed { i, f ->
            var (from, to) = i to i
            while (from > 0 && section[from - 1].part == f.part) from--
            while (to < section.size && section[to].part == f.part) to++
            Spot(f.index, all[f.index], f.part, i - from, section.subList(from, to).map { all[it.index] })
        }
    }

    /** [values] is from the vault, by the names of HTML's autocomplete. Null for what does not go into this field: cut off, it would be something else. */
    fun value(section: Section, s: Spot, values: Map<String, String>): Put? {
        val f = s.field
        val text = values[s.part].orEmpty()
        val (m, y) = values["cc-exp-month"] to values["cc-exp-year"]
        if (f.options != null) {
            val i = when (s.part) {
                "cc-exp-month" -> m?.let { month(f.options, it.toInt()) }
                "cc-exp-year" -> y?.let { year(f.options, it) }
                "cc-exp" -> if (m == null || y == null) null else if (s.of.size == 2) (if (s.at == 1) year(f.options, y) else month(f.options, m.toInt())) else null
                "country" -> option(f.options, countries(text))
                else -> option(f.options, listOf(text))
            }
            return i?.let { Put.Option(it) }
        }
        val about = about(f)
        val put = when (s.part) {
            "cc-number" -> if (s.of.size > 2) share(text, s) else text
            "cc-given-name" -> values["cc-name"].orEmpty().substringBeforeLast(' ', "")
            "cc-family-name" -> values["cc-name"].orEmpty().substringAfterLast(' ')
            "cc-exp-month" -> m.orEmpty()
            "cc-exp-year" -> shortYear(f, about, y.orEmpty())
            "cc-exp" -> if (m == null || y == null) "" else if (s.of.size == 2) (if (s.at == 1) shortYear(f, about, y) else m) else expiry(f, about, m, y)
            "name", "name-kana" -> {
                val kana = s.part.removePrefix("name")
                hiragana(if (s.of.size == 2) values[(if (s.at == 1) "given-name" else "family-name") + kana].orEmpty() else text, kana != "" && "\u30ab\u30ca" !in about && SMALL.containsMatchIn(about))
            }
            "family-name-kana", "given-name-kana" -> hiragana(text, !r("\u30bb\u30a4|\u30e1\u30a4|\u30ab\u30ca").containsMatchIn(about) && SMALL.containsMatchIn(about))
            "postal-code" -> postalCode(text, s, about)
            "tel" -> {
                val parts = phone(text)
                if (text.isEmpty()) "" else if (s.of.size == 3) parts[s.at] else if (text.length > f.room || NO_HYPHEN.containsMatchIn(about) || r("(^|[^0-9])[0-9]{10,11}([^0-9]|$)").containsMatchIn(about)) parts.joinToString("") else text
            }
            "address-level1", "address-level2", "address-line2" -> lines(section, s, values, false)
            "address-line1" -> if (s.of.size == 1) lines(section, s, values, false) else when (s.at) { 0 -> lines(section, s, values, true); 1 -> values["address-line2"].orEmpty(); else -> "" }
            else -> text
        }
        return if (put.isEmpty() || put.length > f.room) null else Put.Text(put)
    }

    /** What the owner calls it. */
    fun label(part: String): Int? = when {
        part == "cc-number" -> R.string.part_number
        part == "cc-csc" -> R.string.part_security_code
        part.startsWith("cc-exp") -> R.string.part_expiry
        part.startsWith("cc-") -> R.string.part_card_name
        part == "name" -> R.string.part_full_name
        part.endsWith("-kana") -> R.string.part_kana
        else -> KnownPart.of(Item.ADDRESS, part)?.label
    }

    // Which field is for what

    private val HINTS = mapOf(
        "cc-given-name" to "cc-given-name", "cc-family-name" to "cc-family-name", "country-name" to "country", "tel-national" to "tel",
        "tel-area-code" to "tel", "tel-local" to "tel", "tel-local-prefix" to "tel", "tel-local-suffix" to "tel", "street-address" to "address-line1",
    ) + listOf(
        "cc-number", "cc-name", "cc-exp", "cc-exp-month", "cc-exp-year", "cc-csc", "name", "given-name", "family-name", "organization",
        "postal-code", "address-level1", "address-level2", "address-line1", "address-line2", "country", "tel", "email",
    ).associateWith { it }
    /** What HTML has a name for, but we have nothing to put in. */
    private val OTHER = Regex("username|nickname|one-time-code|(new|current)-password|cc-.*|transaction-.*|language|bday.*|sex|url|photo|impp|tel-.*|address-l.*|additional-name|honorific-.*|organization-title")
    private val LINES = listOf("address-level1", "address-level2", "address-line1", "address-line2")

    /** The edge of a word, which for Android's own sign includes Japanese, so that it finds none between "TEL" and what follows. */
    private fun r(pattern: String) = Regex(pattern.replace("\\b", "(?:(?<![A-Za-z0-9_])(?=[A-Za-z0-9_])|(?<=[A-Za-z0-9_])(?![A-Za-z0-9_]))"), RegexOption.IGNORE_CASE)
    private val EXPIRY = r("\\bexp|\\bvalid (thru|until|to)\\b|\u6709\u52b9\u671f\u9650")
    private val CSC = r("\\b(cvc|cvv|csc|cvn)[0-9]?\\b|security ?code|\u30bb\u30ad\u30e5\u30ea\u30c6\u30a3 ?(\u30b3\u30fc\u30c9|\u756a\u53f7)")
    private val MONTH = r("month|\\bmm?\\b|\u6708")
    private val YEAR = r("year|\\by{1,4}\\b|\u5e74")
    private val NUMBER = r("\\b(card|cc|credit card) ?(no|num|number)\\b|\u30ab\u30fc\u30c9 ?\u756a\u53f7")
    private val HOLDER = r("card ?holder|name on (the )?card|\\b(card|cc) ?name\\b|\u30ab\u30fc\u30c9.*\u540d|\u540d\u7fa9")
    /** In this order: "address email" is an email, and "city name" is no name. */
    private val ADDRESS = listOf(
        "email" to r("e.?mail|\u30e1\u30fc\u30eb"),
        "tel" to r("\\btel[0-9]?\\b|telephone|\\b(mobile|cell)\\b|phone|\u96fb\u8a71|\u643a\u5e2f"),
        "postal-code" to r("\\b(zip|postal|post ?code)|\u90f5\u4fbf"),
        "address-level1" to r("\\bpref|\\b(state|province)\\b|\u90fd\u9053\u5e9c\u770c"),
        "address-level2" to r("\\b(city|town|municipality)\\b|\u5e02\u533a|\u5e02\u753a\u6751"),
        "country" to r("\\bcountry\\b|(^|\\s)\u56fd(\u540d|\u7c4d|\u30fb|$|\\s)"),
        "organization" to r("\\b(company|organi[sz]ation)\\b|\u4f1a\u793e|\u6cd5\u4eba|\u52e4\u52d9\u5148"),
        "address-line2" to r("\\b(address|addr|street)( ?line)? ?2\\b|building|apartment|\\bapt\\b|\\bsuite\\b|\u5efa\u7269|\u30de\u30f3\u30b7\u30e7\u30f3|\u90e8\u5c4b|\u4f4f\u6240 ?2"),
        "address-line1" to r("\\b(address|addr|street)|\u756a\u5730|\u4e01\u76ee|\u753a\u540d|\u4f4f\u6240"),
    )
    private val KANA = r("kana|\\bruby\\b|\u304b\u306a|\u30ab\u30ca|\u30d5\u30ea|\u3075\u308a")
    private val FAMILY = r("\\b(last|family|sur) ?name|\\bsei\\b|\u59d3|\u82d7\u5b57|\u540d\u5b57|\u30bb\u30a4|\u305b\u3044")
    private val GIVEN = r("\\b(first|given|fore) ?name|\\bmei\\b|(^|[\\s(])\u540d([\\s)]|$)|\u30e1\u30a4|\u3081\u3044")
    private val NAME = r("\u6c0f\u540d|\u540d\u524d|\\b(full|your|contact|recipient) ?name\\b|^name\\b")

    private fun hints(f: Field) = (f.html["autocomplete"].orEmpty().split(' ') + f.hints).map { it.lowercase() }.filter { it.isNotEmpty() && it != "webauthn" }.distinct()
    private fun plain(s: String) = Normalizer.normalize(s, Normalizer.Form.NFKC).replace(Regex("\\s+"), " ").trim()
    /** "cardExpMonth_1" becomes "card Exp Month 1". */
    private fun words(f: Field) = plain(listOf("name", "id", "placeholder", "aria-label").mapNotNull(f.html::get).joinToString(" ").plus(" " + f.placeholder)
        .replace(Regex("([a-z0-9])(?=[A-Z])|([A-Z])(?=[A-Z][a-z])"), "$0 ").replace(Regex("[_-]"), " "))
    private fun label(f: Field) = plain(f.html["label"].orEmpty()).take(80)
    private fun about(f: Field) = plain(listOf(f.placeholder, f.html["placeholder"].orEmpty(), label(f), f.html["title"].orEmpty()).joinToString(" "))

    /** Null for a field that is for something else. */
    private fun part(f: Field, wanted: Wanted): String? {
        if (f.html["type"]?.lowercase() !in listOf(null, "", "text", "email", "tel", "number", "search", "password", "month", "select-one")) return null
        val card = wanted == Wanted.Card
        hints(f).find { it in HINTS || OTHER.matches(it) }?.let { hint ->
            val part = HINTS[hint]?.takeIf { it.startsWith("cc-") == card } ?: return null
            return if (part.endsWith("name") && !card && KANA.containsMatchIn(words(f) + " " + label(f))) "$part-kana" else part
        }
        if (card) {
            val part = cardPart(words(f)) ?: cardPart(label(f) + " " + words(f))
            // "Expires" over two lists: the one for the months has twelve.
            return if (part == "cc-exp" && f.options != null) { if (f.options.count { it.isNotBlank() } <= 13 && month(f.options, 1) != null) "cc-exp-month" else "cc-exp-year" } else part
        }
        if (Fields.isPassword(f) || cardPart(label(f) + " " + words(f)) != null) return null
        val (seen, own) = addressPart(label(f)) to addressPart(words(f))
        // A heading can stand for all of a name or an address, whose fields then say more.
        val part = if (seen in listOf("name", "name-kana", "address-line1") && own != null && !(seen == "name-kana" && !own.endsWith("-kana")) || own != null && own == "$seen-kana") own else seen ?: own
        return part ?: "email".takeIf { f.html["type"]?.lowercase() == "email" }
    }
    private fun cardPart(text: String): String? = when {
        CSC.containsMatchIn(text) -> "cc-csc"
        EXPIRY.containsMatchIn(text) -> {
            val (month, year) = MONTH.containsMatchIn(text) to YEAR.containsMatchIn(text)
            if (month == year) "cc-exp" else if (month) "cc-exp-month" else "cc-exp-year"
        }
        NUMBER.containsMatchIn(text) -> "cc-number"
        else -> "cc-name".takeIf { HOLDER.containsMatchIn(text) }
    }
    private fun addressPart(text: String): String? {
        ADDRESS.find { (_, pattern) -> pattern.containsMatchIn(text) }?.let { return it.first }
        val kana = if (KANA.containsMatchIn(text)) "-kana" else ""
        val (family, given) = FAMILY.containsMatchIn(text) to GIVEN.containsMatchIn(text)
        return if (family != given) (if (family) "family-name" else "given-name") + kana else if (kana != "") "name-kana" else "name".takeIf { NAME.containsMatchIn(text) }
    }

    // What goes in

    private val NO_HYPHEN = r("\u30cf\u30a4\u30d5\u30f3(\u306a\u3057|\u7121\u3057|\u4e0d\u8981|\u3092?(\u5165\u308c\u305a|\u9664))")
    private val SMALL = Regex("[\u3041-\u3093]{2}")
    private fun hiragana(s: String, really: Boolean) = if (really) s.map { if (it in '\u30a1'..'\u30f6') it - 0x60 else it }.joinToString("") else s
    private fun number(s: String) = Regex("[0-9]+").find(plain(s))?.value

    private fun month(options: List<String>, n: Int): Int? {
        fun first(yes: (String) -> Boolean) = options.indexOfFirst(yes).takeIf { it >= 0 }
        return first { number(it)?.toIntOrNull() == n } ?: first { plain(it).lowercase().startsWith("jan feb mar apr may jun jul aug sep oct nov dec".split(' ').getOrElse(n - 1) { "?" }) }
    }
    private fun year(options: List<String>, y: String) = options.indexOfFirst { number(it) in listOf(y, y.drop(2)) }.takeIf { it >= 0 }
    private fun shortYear(f: Field, about: String, y: String) = if (f.room < 4 || r("(^|[^y])yy([^y]|$)|\u4e0b2\u6841").containsMatchIn(about)) y.drop(2) else y
    private fun expiry(f: Field, about: String, m: String, y: String): String {
        if (f.html["type"]?.lowercase() == "month") return "$y-$m"
        val shape = r("(m{1,2}|\u6708)(\\s*[/\\-.]?\\s*)(y{4}|y{2}|\u5e74)|(y{4}|y{2}|\u5e74)(\\s*[/\\-.]?\\s*)(m{1,2}|\u6708)").find(about)?.groupValues
        if (shape != null) {
            val year = if ((shape[3] + shape[4]).length == 4) y else y.drop(2)
            val text = if (shape[1] != "") m + shape[2] + year else year + shape[5] + m
            if (text.length <= f.room) return text
        }
        return when {
            f.room == 4 -> m + y.drop(2)
            f.room == 6 -> m + y
            f.room == 7 && shape == null -> "$m/$y"
            else -> m + "/" + y.drop(2)
        }
    }
    private fun postalCode(text: String, s: Spot, about: String): String {
        val code = plain(text).filter { it in '0'..'9' }
        if (s.of.size == 2) return if (code.length == 7) (if (s.at == 1) code.drop(3) else code.take(3)) else if (s.at == 1) "" else text
        if (!Regex("[0-9]{3}-?[0-9]{4}").matches(plain(text))) return text
        if (s.field.room == 7 || s.field.html["type"]?.lowercase() == "number" || NO_HYPHEN.containsMatchIn(about) || r("(^|[^0-9])[0-9]{7}([^0-9]|$)").containsMatchIn(about)) return code
        return if (Regex("[0-9]{3}-[0-9]{4}").containsMatchIn(about)) code.take(3) + "-" + code.drop(3) else plain(text)
    }
    /** A phone number in the three parts it is written in. Without any, those of Japan. */
    private fun phone(tel: String): List<String> {
        val own = plain(tel).replace(Regex("^\\+81[-\\s]*(\\(0\\))?"), "0").split(Regex("[^0-9]+")).filter { it.isNotEmpty() }
        if (own.size == 3) return own
        val all = own.joinToString("")
        val (a, b) = if (all.length == 11) 3 to 4 else if (Regex("^0[36]").containsMatchIn(all)) 2 to 4 else 3 to 3
        return listOf(all.take(a), all.drop(a).take(b), all.drop(a + b))
    }
    private fun share(text: String, s: Spot): String {
        val sizes = s.of.map { if (it.room < Int.MAX_VALUE) it.room else (text.length + s.of.size - 1) / s.of.size }
        return text.drop(sizes.take(s.at).sum()).take(sizes[s.at])
    }
    private val REGION = Regex("(?<=^(\u6771\u4eac|\u5927\u962a|\u4eac\u90fd|.{2,3}))[\u90fd\u5e9c\u770c]$")
    private fun option(options: List<String>, wanted: List<String>): Int? {
        fun same(s: String) = plain(s).lowercase().replace(REGION, "")
        val all = wanted.filter { it.isNotBlank() }.map(::same)
        return options.indexOfFirst { same(it) in all }.takeIf { it >= 0 }
    }
    /** A region of the world by any of its names, in the languages that our users write them in. */
    private fun countries(text: String): List<String> = Locale.getISOCountries().firstNotNullOfOrNull { code ->
        val region = Locale.Builder().setRegion(code).build()
        listOf(code, region.getDisplayCountry(Locale.ENGLISH), region.getDisplayCountry(Locale.JAPANESE)).takeIf { all -> all.any { it.equals(plain(text), true) } }
    } ?: listOf(text)

    /** Where a form has no field for some part of the address, that part goes into the next field that takes one. */
    private fun lines(section: Section, s: Spot, values: Map<String, String>, secondFollows: Boolean): String {
        val there = LINES.filter { p -> section.spots.any { it.part == p } || secondFollows && p == "address-line2" }
        val own = there.indexOf(s.part)
        val from = if (own > 0) LINES.indexOf(there[own - 1]) + 1 else 0
        val to = if (own == there.size - 1) LINES.size else LINES.indexOf(s.part) + 1
        // Some pages find the beginning by the postal code, and show it as plain text.
        val about = about(s.field)
        val only = if (s.part == "address-line1" && r("\u756a\u5730|\u4e01\u76ee").containsMatchIn(about) && "\u4f4f\u6240" !in about) LINES.indexOf(s.part) else from
        val mine = LINES.subList(only, to).filter { !values[it].isNullOrEmpty() }
        if (mine.any { p -> values.getValue(p).any { it in '\u3040'..'\u30ff' || it in '\u4e00'..'\u9fff' } })
            return mine.mapIndexed { i, p -> (if (p == "address-line2" && i > 0) " " else "") + values[p] }.joinToString("")
        return (mine.filter { "line" in it } + mine.filter { "level" in it }.reversed()).joinToString(", ") { values.getValue(it) }
    }
}
