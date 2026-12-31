package com.quantumbox.gluon.dev

import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import java.net.URI
import java.net.URISyntaxException
import java.security.SecureRandom

/**
 * What the owner is typing, for a new item or for changes of [item]. As apple/Core/Draft.swift: it holds no saved secret, and
 * turns into only the changes that were made. For whatever is saved already, empty means that it stays as it is.
 */
class Editing(val item: Item? = null) {
    class Address(url: String = "", whole: Boolean = false) {
        var url by mutableStateOf(url)
        var whole by mutableStateOf(whole)
    }
    /** [saved] is the position in the saved item, or null for a new one. */
    class Extra(name: String = "", val hidden: Boolean = true, val saved: Int? = null) {
        var name by mutableStateOf(name)
        val value = TextFieldState()
    }

    var kind by mutableStateOf(item?.kind ?: Item.LOGIN)
    var title by mutableStateOf(item?.title.orEmpty())
    var user by mutableStateOf(item?.user.orEmpty())
    val secret = TextFieldState()
    val code = TextFieldState()
    var notes by mutableStateOf("")
    val sites = mutableStateListOf<Address>().apply { if (item == null) add(Address()) else item.sites.forEachIndexed { i, s -> add(Address(s, item.whole[i])) } }
    val extras = mutableStateListOf<Extra>().apply { item?.fields?.forEachIndexed { i, name -> add(Extra(name, item.hidden[i], i)) } }
    val removedPasskeys = mutableStateListOf<Int>()
    var removesSecret by mutableStateOf(false)
    var removesCode by mutableStateOf(false)
    var removesNotes by mutableStateOf(false)

    /** What is being changed or added, and not only kept. */
    var opensSecret by mutableStateOf(false)
    var opensCode by mutableStateOf(false)
    var opensNotes by mutableStateOf(false)
    /** Null while saved notes have not been read. */
    private var notesBefore by mutableStateOf(if (item?.hasNotes == true) null else "")
    val notesAreHidden get() = notesBefore == null
    /** The password that was made here last. If something else stands there, the owner typed it. */
    var made by mutableStateOf<String?>(null)

    var problem by mutableStateOf<Int?>(null)
    /** Another device was first. */
    var conflict by mutableStateOf(false)
    var saving by mutableStateOf(false)
    /** When the vault was locked, if it is. */
    var left: Long? = null
    /** One for all tries, so that nothing is added twice. */
    val request = PhoneVault.number()
    /** What was put in as the name last. */
    private var siteName = ""
    private val start = change()

    val changed get() = change() != start
    val isComplete get() = title.isNotBlank()
    /** Allowed, as some sites ask for a password alone, but easily missed. */
    val lacksUser get() = kind == Item.LOGIN && user.isBlank() && !removesSecret && (secret.text.isNotEmpty() || item?.hasSecret == true)

    fun show(saved: String) { notes = saved; notesBefore = saved }

    /** As vault-service reads it: an empty list leaves that part as it is. */
    fun change(): List<Any> {
        fun new(now: String, before: String?) = if (now == before) emptyList() else listOf(now)
        fun secret(removed: Boolean, typed: String) = if (removed) listOf("") else if (typed.isEmpty()) emptyList() else listOf(typed)
        val addresses = sites.map { listOf(it.url.trim(), it.whole) }.filter { it[0] != "" }
        val fields = extras.filter { it.saved != null || it.name.isNotEmpty() || it.value.text.isNotEmpty() }.map { f ->
            val typed = f.value.text.toString()
            if (f.saved != null && typed.isEmpty()) listOf(f.name, f.hidden, listOf(f.saved), emptyList<Any>()) else listOf(f.name, f.hidden, emptyList<Any>(), listOf(typed))
        }
        return listOf(
            new(title, item?.title), new(user, item?.user.orEmpty()), secret(removesSecret, secret.text.toString()), secret(removesCode, code.text.toString().trim()),
            if (addresses == item?.sites.orEmpty().mapIndexed { i, s -> listOf(s, item!!.whole[i]) }) emptyList<Any>() else listOf(addresses),
            if (removesNotes) listOf("") else notesBefore?.let { new(notes, it) } ?: emptyList<Any>(),
            if (fields == item?.fields.orEmpty().mapIndexed { i, name -> listOf(name, item!!.hidden[i], listOf(i), emptyList<Any>()) }) emptyList<Any>() else listOf(fields),
            removedPasskeys.sorted())
    }

    /** Nobody types the beginning on a phone. */
    fun completeSites() = sites.forEach { it.url = complete(it.url) }
    private fun complete(typed: String): String {
        val t = typed.trim()
        return if (t.isEmpty() || "://" in t || ':' in t && '.' !in t) t else "https://$t"
    }
    /** Until the owner types a name, a new item is called like its site. */
    fun nameAfterSite() {
        if (item != null || title != siteName) return
        val host = try { URI(complete(sites.firstOrNull()?.url ?: return)).host } catch (_: URISyntaxException) { null }
        siteName = host ?: return
        title = host
    }

    companion object {
        private const val PLAIN = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789"
        private const val MARKS = "-_.!"

        /** For a site. The usual 20 characters are about 118 bits. No letters that look alike. */
        fun password(length: Int = 20, symbols: Boolean = true): String {
            val (all, random) = (if (symbols) PLAIN + MARKS else PLAIN) to SecureRandom()
            while (true) {
                val s = String(CharArray(maxOf(length, 12)) { all[random.nextInt(all.length)] })
                // What sites ask for. Trying again keeps every other password equally likely.
                if (s.any { it.isUpperCase() } && s.any { it.isLowerCase() } && s.any { it.isDigit() } && (!symbols || s.any { it in MARKS })) return s
            }
        }
    }
}
