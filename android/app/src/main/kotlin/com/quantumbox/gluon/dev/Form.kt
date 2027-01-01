package com.quantumbox.gluon.dev

import android.app.assist.AssistStructure
import android.app.assist.AssistStructure.ViewNode
import android.content.Context
import android.content.pm.PackageManager
import android.text.InputType
import android.view.View
import android.view.autofill.AutofillId

/** What Android says of one field, without the parts that only a phone has. */
data class Field(
    val hints: List<String> = emptyList(), val html: Map<String, String> = emptyMap(), val type: Int = 0,
    /** The page that the field itself is in. A frame of another site has its own. */
    val page: String? = null,
    val placeholder: String = "",
    /** How much it takes, as far as the page says. */
    val room: Int = Int.MAX_VALUE,
    /** Of a list to choose from. */
    val options: List<String>? = null,
    val isShown: Boolean = true,
)
enum class Use { User, Password, Code }

/**
 * Which fields of a login to fill. Only fields of one page, so that a frame of another site never gets anything, and
 * nothing where a new password is made up.
 */
object Fields {
    fun choose(all: List<Field>, focused: Int?): Map<Use, Int> {
        val uses = all.map(::use)
        val at = focused?.takeIf { it in all.indices } ?: uses.indexOfFirst { it == Use.Password || it == Use.Code }
        val page = all.getOrNull(at)?.page ?: return emptyMap()
        val here = all.indices.filter { all[it].page == page }
        if (uses[at] == Use.Code) return mapOf(Use.Code to at)
        // A page can have several forms. Each ends with its password, so what belongs together has no other one in between.
        val end = here.firstOrNull { it >= at && isSecret(all[it]) }
        if (end != null && uses[end] != Use.Password) return emptyMap()
        val start = here.lastOrNull { it < at && isSecret(all[it]) } ?: -1
        val before = here.filter { it > start && it < (end ?: Int.MAX_VALUE) }
        val user = at.takeIf { uses[it] == Use.User } ?: before.firstOrNull { uses[it] == Use.User } ?: end?.let { before.lastOrNull { uses[it] == null && isText(all[it]) } }
        val found = listOfNotNull(user?.let { Use.User to it }, end?.let { Use.Password to it }).toMap()
        // A search box beside a login is not part of it.
        return if (at in found.values) found else emptyMap()
    }

    /** [passwords]: all that belong together, as a new one is often typed twice, after the old one. */
    class Typed(val user: Int?, val passwords: List<Int>)

    /** What could be worth saving once it is typed. Also where a new password is made up. */
    fun typed(all: List<Field>, focused: Int?): Typed? {
        fun isPassword(f: Field) = isSecret(f) && use(f) != Use.Code && !Wallet.isCard(f)
        val at = focused?.takeIf { it in all.indices } ?: all.indexOfFirst(::isPassword)
        val page = all.getOrNull(at)?.page ?: return null
        val here = all.indices.filter { all[it].page == page }
        val next = here.indexOfFirst { it >= at && isPassword(all[it]) }.takeIf { it >= 0 } ?: return null
        var (first, last) = next to next
        while (first > 0 && isPassword(all[here[first - 1]])) first--
        while (last + 1 < here.size && isPassword(all[here[last + 1]])) last++
        val before = here.take(first).takeLastWhile { !isSecret(all[it]) }
        // What was touched is not part of it, such as a search.
        if (at !in before.filter { use(all[it]) == Use.User || isText(all[it]) } + here.subList(first, last + 1)) return null
        val user = before.lastOrNull { use(all[it]) == Use.User } ?: before.lastOrNull { use(all[it]) == null && isText(all[it]) && !Wallet.isCard(all[it]) }
        return Typed(user, here.subList(first, last + 1))
    }
    /** The one that counts from now on, of what was typed into [fields]. Null if that is not clear. */
    fun password(fields: List<Field>, typed: List<String>): String? {
        val there = fields.zip(typed).filter { it.second.isNotEmpty() }
        val new = there.filter { (f, _) -> names(f).any { it in listOf("new-password", "newpassword") } }.ifEmpty { there }.map { it.second }
        // The old one, then the new one, which may be there twice.
        return if (new.size == 1) new[0] else if (new.size >= 2 && new.last() == new[new.size - 2]) new.last() else if (new.size == 2 && there.size == 2) new[1] else null
    }

    private fun names(f: Field) = (f.hints + f.html["autocomplete"].orEmpty().split(' ')).map { it.lowercase() }
    fun isPassword(f: Field) = isSecret(f)

    private fun use(f: Field): Use? {
        if (f.options != null) return null
        val hints = names(f)
        return when {
            hints.any { it in listOf("one-time-code", "smsotpcode", "2faappotpcode") } -> Use.Code
            hints.any { it in listOf("new-password", "newpassword") } -> null
            hints.any { it in listOf("password", "current-password") } || f.html["type"]?.lowercase() == "password" || isPassword(f.type) -> Use.Password
            hints.any { it in listOf("username", "email", "emailaddress") } || f.html["type"]?.lowercase() == "email" -> Use.User
            else -> null
        }
    }
    /** Also a new one. */
    private fun isSecret(f: Field) = f.options == null && (f.html["type"]?.lowercase() == "password" || isPassword(f.type) || use(f) == Use.Password || names(f).any { it in listOf("new-password", "newpassword") })
    private fun isText(f: Field) = f.options == null && f.html["type"]?.lowercase() in listOf(null, "", "text", "tel") && f.html["autocomplete"]?.contains("new-password") != true
    private fun isPassword(t: Int) = t and InputType.TYPE_MASK_CLASS == InputType.TYPE_CLASS_TEXT && t and InputType.TYPE_MASK_VARIATION in
        listOf(InputType.TYPE_TEXT_VARIATION_PASSWORD, InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD, InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD)
}

/** What is asked for on the page of a browser, or by another [app]. Then there is no page. */
class Form private constructor(
    val page: String?, val app: String, private val all: List<Field>, private val ids: List<AutofillId>, private val values: List<String>, focused: Int?,
    /** The page around, if the fields are in a frame of another site. */
    val around: String?,
) {
    /** Only on a page: nothing tells where else a card would go. */
    val wallet: Wallet.Section? = if (page == null) null else Wallet.choose(all, focused)
    private val chosen = if (wallet != null) emptyMap() else Fields.choose(all, focused)
    val fields: Map<Use, AutofillId> get() = chosen.mapValues { ids[it.value] }
    private val typed = if (page?.startsWith("https://") == false) null else Fields.typed(all, focused)

    val wanted get() = wallet?.wanted ?: if (Use.Code in chosen) Wanted.Code else Wanted.Password
    val toFill get() = wallet?.spots?.map { ids[it.index] } ?: fields.values.toList()
    /** The field for the user name, if there is one, and those for passwords. */
    val toSave get() = typed?.let { t -> t.user?.let(ids::get) to t.passwords.map(ids::get) }

    /** What goes where. [from] has the parts of a card or an address. */
    fun put(from: Map<String, String>): Map<AutofillId, Put> =
        wallet?.run { spots.mapNotNull { s -> Wallet.value(this, s, from)?.let { ids[s.index] to it } }.toMap() }.orEmpty()

    /** What the owner typed. Null if no password can be told from it. [before]: earlier steps of the same login. */
    fun login(before: List<Form>): Login? {
        val t = typed ?: return null
        val password = Fields.password(t.passwords.map(all::get), t.passwords.map(values::get)) ?: return null
        val earlier = before.filter { it.page == page && it.app == app }.asReversed().firstNotNullOfOrNull { f -> f.chosen[Use.User]?.let(f.values::get)?.ifEmpty { null } }
        return Login(t.user?.let(values::get)?.ifEmpty { null } ?: earlier.orEmpty(), password)
    }
    class Login(val user: String, val password: String)

    companion object {
        /** Null if there is nothing to fill and nothing to save. */
        fun read(c: Context, s: AssistStructure): Form? {
            val app = s.activityComponent.packageName
            if (app == c.packageName) return null
            // Any app can say that it shows some page. Only of these is it known to be true.
            val isBrowser = Browsers.has(c, app)
            // Whatever goes by the name of one, but is none.
            if (!isBrowser && app in Browsers.known) return null
            val (fields, ids, values) = Triple(mutableListOf<Field>(), mutableListOf<AutofillId>(), mutableListOf<String>())
            var focused: Int? = null
            var outer: String? = null
            fun walk(n: ViewNode, above: String?) {
                val page = n.webDomain?.takeIf { it.isNotEmpty() }?.let { (n.webScheme ?: "http") + "://" + it } ?: above
                if (outer == null) outer = page
                val id = n.autofillId
                // In a browser only what is on a page, and in an app only what is not: there nobody knows whose page it is.
                if (id != null && n.autofillType in listOf(View.AUTOFILL_TYPE_TEXT, View.AUTOFILL_TYPE_LIST) && (page != null) == isBrowser) {
                    if (n.isFocused) focused = fields.size
                    val options = if (n.autofillType == View.AUTOFILL_TYPE_LIST) n.autofillOptions?.map { it?.toString().orEmpty() }.orEmpty() else null
                    fields += Field(
                        n.autofillHints?.toList().orEmpty(), n.htmlInfo?.attributes.orEmpty().associate { it.first.lowercase() to it.second.orEmpty() }, n.inputType, page ?: app,
                        n.hint.orEmpty(), n.maxTextLength.takeIf { it > 0 } ?: Int.MAX_VALUE, options, n.visibility == View.VISIBLE)
                    ids += id
                    values += n.autofillValue?.takeIf { it.isText }?.textValue?.toString().orEmpty()
                }
                for (i in 0 until n.childCount) walk(n.getChildAt(i), page)
            }
            for (i in 0 until s.windowNodeCount) walk(s.getWindowNodeAt(i).rootViewNode, null)
            fun form(page: String?) = Form(page, app, fields, ids, values, focused, outer.takeIf { it != page })
            if (!isBrowser) return form(null).takeIf { it.isUseful }
            val first = focused ?: Fields.choose(fields, null).values.firstOrNull() ?: Fields.typed(fields, null)?.passwords?.first() ?: return null
            return form(fields[first].page).takeIf { it.isUseful }
        }
    }
    private val isUseful get() = toFill.isNotEmpty() || typed != null
}

/**
 * Browsers that tell the truth about the page, with the SHA-256 of the certificates that they are signed with. From
 * Google's list for passkeys, https://www.gstatic.com/gpm-passkeys-privileged-apps/apps.json.
 */
object Browsers {
    fun has(c: Context, app: String): Boolean = known[app].orEmpty().any {
        c.packageManager.hasSigningCertificate(app, it.chunked(2).map { b -> b.toInt(16).toByte() }.toByteArray(), PackageManager.CERT_INPUT_SHA256)
    }

    /** Each is in AndroidManifest.xml too, or Android would not show it to us. */
    val known = mapOf(
    "com.android.chrome" to listOf("f0fd6c5b410f25cb25c3b53346c8972fae30f8ee7411df910480ad6b2d60db83"),
    "com.chrome.beta" to listOf("da633d34b69e63ae2103b49d53ce052fc5f7f3c53aab94fdc2a208bdfd14249c",
            "3d7a1223019aa39d9ea0e3436ab7c0896bfb4fb679f4de5fe7c23f326c8f994a"),
    "org.mozilla.firefox" to listOf("a78b62a5165b4494b2fead9e76a280d22d937fee6251aece599446b2ea319b04"),
    "org.mozilla.firefox_beta" to listOf("a78b62a5165b4494b2fead9e76a280d22d937fee6251aece599446b2ea319b04"),
    "com.microsoft.emmx" to listOf("01e1999710a82c2749b4d50c445dc85d670b6136089d0a766a73827c82a1eac9"),
    "com.brave.browser" to listOf("9c2db70513515fdbfbbc585b3edf3d7123d4dc67c94ffd306361c1d79bbf18ac"),
    "com.vivaldi.browser" to listOf("e8a78544655ba8c09817f732768f5689b1662ec4b2bc5a0bc0ec138d33ca3d1e"),
    "com.sec.android.app.sbrowser" to listOf("34df0e7a9f1cf1892e45c056b4973cd81ccf148a4050d11aea4ac5a65f900a42"),
    "com.duckduckgo.mobile.android" to listOf("bb7bb31c573c46a1da7fc5c528a6acf432108456feec50810c7f33694eb3d2d4"),
    "com.opera.browser" to listOf("5d6afbf87f652af04647ada0df634cf22370900b164b09d50bd23aa2cb5285b8"),
    )
}
