package com.quantumbox.gluon.dev

import android.app.PendingIntent
import android.app.assist.AssistStructure
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.icu.text.ListFormatter
import android.os.Build
import android.os.CancellationSignal
import android.service.autofill.AutofillService
import android.service.autofill.Dataset
import android.service.autofill.FillCallback
import android.service.autofill.FillRequest
import android.service.autofill.FillResponse
import android.service.autofill.SaveCallback
import android.service.autofill.SaveInfo
import android.service.autofill.SaveRequest
import android.view.autofill.AutofillId
import android.view.autofill.AutofillManager
import android.view.autofill.AutofillValue
import android.widget.RemoteViews
import java.text.Collator

/** Says under a login field that there is Gluon. It opens nothing and does not say whether anything fits. */
class FillService : AutofillService() {
    override fun onFillRequest(request: FillRequest, cancel: CancellationSignal, callback: FillCallback) {
        val form = request.fillContexts.lastOrNull()?.structure?.let { Form.read(this, it) } ?: return callback.onSuccess(null)
        val answer = FillResponse.Builder()
        // Android adds the page to it, which is why it has to be one that can be changed.
        val open = PendingIntent.getActivity(this, 1, Intent(this, FillActivity::class.java), PendingIntent.FLAG_MUTABLE or PendingIntent.FLAG_CANCEL_CURRENT)
        if (form.toFill.isNotEmpty()) answer.addDataset(dataset(form.toFill.associateWith { null }).setAuthentication(open.intentSender).build())
        form.toSave?.let { (user, passwords) ->
            // The last one is there in every kind of form. Android asks the owner once it was typed and the form is gone.
            val save = SaveInfo.Builder(SaveInfo.SAVE_DATA_TYPE_PASSWORD or if (user != null) SaveInfo.SAVE_DATA_TYPE_USERNAME else 0, arrayOf(passwords.last()))
            val others = (passwords.dropLast(1) + listOfNotNull(user)).toTypedArray()
            if (others.isNotEmpty()) save.setOptionalIds(others)
            answer.setSaveInfo(save.setFlags(SaveInfo.FLAG_SAVE_ON_ALL_VIEWS_INVISIBLE).build())
        }
        callback.onSuccess(answer.build())
    }

    /** The owner has agreed to save it. Here nothing is open, so [SaveActivity] goes on. */
    override fun onSaveRequest(request: SaveRequest, callback: SaveCallback) {
        val steps = request.fillContexts.mapNotNull { Form.read(this, it.structure) }
        val form = steps.lastOrNull()
        val login = form?.login(steps.dropLast(1)) ?: return callback.onFailure(getString(R.string.save_unclear))
        val name = form.page?.substringAfter("://") ?: try { packageManager.run { getApplicationLabel(getApplicationInfo(form.app, 0)).toString() } } catch (_: PackageManager.NameNotFoundException) { form.app }
        val go = Intent(this, SaveActivity::class.java).putExtra(SaveActivity.NUMBER, Typed.hold(Typed(form.page, name, login.user, login.password)))
        callback.onSuccess(PendingIntent.getActivity(this, 3, go, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_CANCEL_CURRENT or PendingIntent.FLAG_ONE_SHOT).intentSender)
    }
}

@Suppress("DEPRECATION") // the new way is only for Android 13 and later
private fun Context.dataset(values: Map<AutofillId, AutofillValue?>): Dataset.Builder {
    val row = RemoteViews(packageName, android.R.layout.simple_list_item_1).apply { setTextViewText(android.R.id.text1, getString(R.string.fill)) }
    return Dataset.Builder(row).apply { for ((id, v) in values) setValue(id, v) }
}

/**
 * Asks the owner, shows what fits the page, and gives back the one that was chosen. For an app it shows every login with a site.
 * Once one is chosen, its site has to say that the app belongs to it.
 */
class FillActivity : ChoosingActivity<Login>() {
    private lateinit var form: Form
    private var sites = emptyMap<Bytes, List<String>>()
    override val nothing get() = when (form.wanted) {
        Wanted.Card -> R.string.fill_no_card
        Wanted.Address -> R.string.fill_no_address
        else -> if (form.page == null) R.string.fill_app_nothing else R.string.fill_nothing
    }
    override val hint get() = if (form.page == null) getString(R.string.fill_app) else null
    /** Every card fits every page, so the owner has to see which one it is, and what it gets. */
    override val place get() = form.wallet?.let { w ->
        fun host(page: String?) = page.orEmpty().removePrefix("https://").visible
        val parts = w.spots.mapNotNull { Wallet.label(it.part) }.distinct().map(::getString)
        getString(R.string.fill_parts, host(form.page), ListFormatter.getInstance().format(parts)) + form.around?.let { "\n" + getString(R.string.fill_around, host(it)) }.orEmpty()
    }

    override fun read(): Boolean {
        val page = if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(AutofillManager.EXTRA_ASSIST_STRUCTURE, AssistStructure::class.java)
        else @Suppress("DEPRECATION") intent.getParcelableExtra(AutofillManager.EXTRA_ASSIST_STRUCTURE)
        form = page?.let { Form.read(this, it) }?.takeIf { it.toFill.isNotEmpty() } ?: return false
        return true
    }
    override suspend fun find(vault: PhoneVault): List<Login> {
        form.page?.let { return vault.logins(form.wanted, it) }
        val all = vault.items().filter { i -> i.kind == Item.LOGIN && !i.shelf.isAway && (if (form.wanted == Wanted.Code) i.hasCode else i.hasSecret) && i.sites.any { AppLink.origin(it) != null } }
        sites = all.associate { i -> i.id to i.sites.mapNotNull(AppLink::origin).distinct() }
        return all.sortedWith(compareBy<Item> { i -> i.sites.none { AppLink.looksLike(it, form.app) } }.thenBy(Collator.getInstance()) { it.title }).map { Login(it.id, it.revision, it.title, it.user) }
    }
    override fun names(one: Login) = one.title to one.user
    override suspend fun give(vault: PhoneVault, one: Login): Intent {
        val page = form.page ?: sites[one.id].orEmpty().find { AppLink.has(this, it, form.app) } ?: throw Trouble(R.string.fill_app_unknown)
        // The vault has the last word, as for a page: an archived item is not used, for example.
        val fits = if (form.page != null) one else vault.logins(form.wanted, page).find { it.id == one.id } ?: throw Trouble(R.string.fill_app_unused)
        val values = if (form.wallet != null) form.put(vault.parts(form.wanted, page, fits)).mapValues { (_, v) ->
            when (v) { is Put.Text -> AutofillValue.forText(v.text); is Put.Option -> AutofillValue.forList(v.index) }
        }.ifEmpty { throw Trouble(R.string.fill_lacks) } else {
            val (user, secret) = vault.fill(form.wanted, page, fits)
            form.fields.entries.associate { (use, id) -> id to AutofillValue.forText(if (use == Use.User) user else secret) }
        }
        return Intent().putExtra(AutofillManager.EXTRA_AUTHENTICATION_RESULT, dataset(values).build())
    }
}
