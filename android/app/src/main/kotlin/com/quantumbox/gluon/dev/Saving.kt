package com.quantumbox.gluon.dev

import android.content.Intent

/** What the owner typed somewhere. [page] is null for an app. [name] is what a new item is called. */
class Typed(val page: String?, val name: String, val user: String, val password: String) {
    /** Also after a second try, it is added only once. */
    private val request = PhoneVault.number()

    /** Null once it is saved. Else whose password it may be, which is up to the owner. */
    suspend fun save(vault: PhoneVault): List<Login>? {
        val all = if (page != null) vault.logins(Wanted.Password, page) else vault.items().filter { it.kind == Item.LOGIN && !it.shelf.isAway && it.sites.isEmpty() && it.title == name }.map { Login(it.id, it.revision, it.title, it.user) }
        val meant = all.filter { it.user.isEmpty() || user.isEmpty() || it.user.equals(user, true) }
        for (l in meant) if (vault.reveal(l.id, Part.secret) == password) {
            // It is there. Made for the form before the name was typed, it may still lack that.
            if (l.user.isEmpty() && user.isNotEmpty()) change(vault, l, user = user)
            return null
        }
        val others = if (user.isEmpty()) meant else meant.filter { it.user.isNotEmpty() }
        if (others.isEmpty()) add(vault)
        return others.ifEmpty { null }
    }
    /** The one that was chosen gets the new password, and keeps the old one as an earlier one. Null is for a new item. */
    suspend fun keep(vault: PhoneVault, one: Login?) = if (one == null) add(vault) else change(vault, one, password = password)

    private suspend fun add(vault: PhoneVault) {
        val site = page?.let { PhoneVault.origin(it) ?: throw Failure(Failure.BAD_SITE) }
        vault.add(Item.LOGIN, changes(name, user, password, site), request)
    }
    private suspend fun change(vault: PhoneVault, l: Login, user: String? = null, password: String? = null) {
        val item = vault.items().find { it.id == l.id && it.revision == l.revision } ?: throw Failure(Failure.REVISION_CONFLICT)
        vault.edit(item, changes(user = user, password = password))
    }
    /** As [Editing.change]: an empty list leaves that part as it is. */
    private fun changes(title: String? = null, user: String? = null, password: String? = null, site: String? = null): List<Any> {
        val none = emptyList<Any>()
        return listOf(listOfNotNull(title), listOfNotNull(user), listOfNotNull(password), none, if (site == null) none else listOf(listOf(listOf(site, false))), none, none, none)
    }

    /** From the service to the screen, in memory only. An intent would carry it through other programs. */
    companion object {
        private var held: kotlin.Pair<Bytes, Typed>? = null
        @Synchronized fun hold(t: Typed): ByteArray = PhoneVault.number().also { held = Bytes(it) to t }
        @Synchronized fun take(number: ByteArray): Typed? = held?.takeIf { it.first == Bytes(number) }?.second.also { held = null }
    }
}

/** Asks the owner, and saves what was typed in another app. Null stands for a new item. */
class SaveActivity : ChoosingActivity<Login?>() {
    private lateinit var typed: Typed
    override val saves = true
    override val prompt get() = getString(R.string.save_prompt, typed.name.visible)
    override val hint get() = getString(R.string.save_replace)
    override val nothing = R.string.save_bad_site

    override fun read(): Boolean {
        typed = intent.getByteArrayExtra(NUMBER)?.let(Typed::take) ?: return false
        return true
    }
    override suspend fun find(vault: PhoneVault): List<Login?>? {
        if (!vault.syncs()) throw Trouble(R.string.save_copy)
        return typed.save(vault)?.let { it + null } ?: null.also { send(vault) }
    }
    override fun names(one: Login?) = if (one == null) getString(R.string.save_new) to "" else one.title to one.user
    override suspend fun give(vault: PhoneVault, one: Login?): Intent {
        typed.keep(vault, one)
        send(vault)
        return Intent()
    }
    companion object { const val NUMBER = "number" }
}
