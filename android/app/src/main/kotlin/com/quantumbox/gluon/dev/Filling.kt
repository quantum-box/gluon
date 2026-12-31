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

/** Says under a login field that there is Gluon. It opens nothing and does not say whether anything fits. */
class FillService : AutofillService() {
    override fun onFillRequest(request: FillRequest, cancel: CancellationSignal, callback: FillCallback) {
        val form = request.fillContexts.lastOrNull()?.structure?.let { Form.read(this, it) } ?: return callback.onSuccess(null)
        // Android adds the page to it, which is why it has to be one that can be changed.
        val open = PendingIntent.getActivity(this, 1, Intent(this, FillActivity::class.java), PendingIntent.FLAG_MUTABLE or PendingIntent.FLAG_CANCEL_CURRENT)
        callback.onSuccess(FillResponse.Builder().addDataset(dataset(form.fields.values.associateWith { null }).setAuthentication(open.intentSender).build()).build())
    }

    /** Items are changed only on the Mac. */
    override fun onSaveRequest(request: SaveRequest, callback: SaveCallback) = callback.onSuccess()
}

@Suppress("DEPRECATION") // the new way is only for Android 13 and later
private fun Context.dataset(values: Map<AutofillId, String?>): Dataset.Builder {
    val row = RemoteViews(packageName, android.R.layout.simple_list_item_1).apply { setTextViewText(android.R.id.text1, getString(R.string.fill)) }
    return Dataset.Builder(row).apply { for ((id, v) in values) setValue(id, v?.let(AutofillValue::forText)) }
}

/** Asks the owner, shows what fits the page, and gives back the one that was chosen. */
class FillActivity : ChoosingActivity<Login>() {
    private lateinit var form: Form

    override fun read(): Boolean {
        val page = if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(AutofillManager.EXTRA_ASSIST_STRUCTURE, AssistStructure::class.java)
        else @Suppress("DEPRECATION") intent.getParcelableExtra(AutofillManager.EXTRA_ASSIST_STRUCTURE)
        form = page?.let { Form.read(this, it) } ?: return false
        return true
    }
    override suspend fun find(vault: PhoneVault) = vault.logins(form.wanted, form.page)
    override fun names(one: Login) = one.title to one.user
    override suspend fun give(vault: PhoneVault, one: Login): Intent {
        val (user, secret) = vault.fill(form.wanted, form.page, one)
        val values = form.fields.entries.associate { (use, id) -> id to if (use == Use.User) user else secret }
        return Intent().putExtra(AutofillManager.EXTRA_AUTHENTICATION_RESULT, dataset(values).build())
    }
}
