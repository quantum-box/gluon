package com.quantumbox.gluon.dev

import android.app.PendingIntent
import android.app.assist.AssistStructure
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.CancellationSignal
import android.service.autofill.AutofillService
import android.service.autofill.Dataset
import android.service.autofill.FillCallback
import android.service.autofill.FillRequest
import android.service.autofill.FillResponse
import android.service.autofill.SaveCallback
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
        // Android adds the page to it, which is why it has to be one that can be changed.
        val open = PendingIntent.getActivity(this, 1, Intent(this, FillActivity::class.java), PendingIntent.FLAG_MUTABLE or PendingIntent.FLAG_CANCEL_CURRENT)
        callback.onSuccess(FillResponse.Builder().addDataset(dataset(form.fields.values.associateWith { null }).setAuthentication(open.intentSender).build()).build())
    }

    /** Not asked for, as no field is named that could be saved. */
    override fun onSaveRequest(request: SaveRequest, callback: SaveCallback) = callback.onSuccess()
}

@Suppress("DEPRECATION") // the new way is only for Android 13 and later
private fun Context.dataset(values: Map<AutofillId, String?>): Dataset.Builder {
    val row = RemoteViews(packageName, android.R.layout.simple_list_item_1).apply { setTextViewText(android.R.id.text1, getString(R.string.fill)) }
    return Dataset.Builder(row).apply { for ((id, v) in values) setValue(id, v?.let(AutofillValue::forText)) }
}

/**
 * Asks the owner, shows what fits the page, and gives back the one that was chosen. For an app it shows every login with a site.
 * Once one is chosen, its site has to say that the app belongs to it.
 */
class FillActivity : ChoosingActivity<Login>() {
    private lateinit var form: Form
    private var sites = emptyMap<Bytes, List<String>>()
    override val nothing get() = if (form.page == null) R.string.fill_app_nothing else R.string.fill_nothing
    override val hint get() = if (form.page == null) R.string.fill_app else null

    override fun read(): Boolean {
        val page = if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(AutofillManager.EXTRA_ASSIST_STRUCTURE, AssistStructure::class.java)
        else @Suppress("DEPRECATION") intent.getParcelableExtra(AutofillManager.EXTRA_ASSIST_STRUCTURE)
        form = page?.let { Form.read(this, it) } ?: return false
        return true
    }
    override suspend fun find(vault: PhoneVault): List<Login> {
        form.page?.let { return vault.logins(form.wanted, it) }
        val all = vault.items().filter { i -> i.kind == Item.LOGIN && !i.shelf.archived && (if (form.wanted == Wanted.Code) i.hasCode else i.hasSecret) && i.sites.any { AppLink.origin(it) != null } }
        sites = all.associate { i -> i.id to i.sites.mapNotNull(AppLink::origin).distinct() }
        return all.sortedWith(compareBy<Item> { i -> i.sites.none { AppLink.looksLike(it, form.app) } }.thenBy(Collator.getInstance()) { it.title }).map { Login(it.id, it.revision, it.title, it.user) }
    }
    override fun names(one: Login) = one.title to one.user
    override suspend fun give(vault: PhoneVault, one: Login): Intent {
        val page = form.page ?: sites[one.id].orEmpty().find { AppLink.has(this, it, form.app) } ?: throw Trouble(R.string.fill_app_unknown)
        // The vault has the last word, as for a page: an archived item is not used, for example.
        val fits = if (form.page != null) one else vault.logins(form.wanted, page).find { it.id == one.id } ?: throw Trouble(R.string.fill_app_unused)
        val (user, secret) = vault.fill(form.wanted, page, fits)
        val values = form.fields.entries.associate { (use, id) -> id to if (use == Use.User) user else secret }
        return Intent().putExtra(AutofillManager.EXTRA_AUTHENTICATION_RESULT, dataset(values).build())
    }
}
