package com.quantumbox.gluon.dev

import android.app.PendingIntent
import android.app.assist.AssistStructure
import android.content.Context
import android.content.Intent
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.Bundle
import android.os.CancellationSignal
import android.service.autofill.AutofillService
import android.service.autofill.Dataset
import android.service.autofill.FillCallback
import android.service.autofill.FillRequest
import android.service.autofill.FillResponse
import android.service.autofill.SaveCallback
import android.service.autofill.SaveRequest
import android.view.WindowManager
import android.view.autofill.AutofillId
import android.view.autofill.AutofillManager
import android.view.autofill.AutofillValue
import android.widget.RemoteViews
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ListItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch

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
class FillActivity : ComponentActivity() {
    private sealed interface Step {
        data object Looking : Step
        data class Choices(val all: List<Login>) : Step
        data class Stopped(val why: Int, val canRetry: Boolean = false) : Step
    }

    private val vault by lazy { PhoneVault(this) }
    private var step by mutableStateOf<Step>(Step.Looking)
    private var form: Form? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        window.setHideOverlayWindows(true)
        enableEdgeToEdge()
        setResult(RESULT_CANCELED)
        val page = if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(AutofillManager.EXTRA_ASSIST_STRUCTURE, AssistStructure::class.java)
        else @Suppress("DEPRECATION") intent.getParcelableExtra(AutofillManager.EXTRA_ASSIST_STRUCTURE)
        form = page?.let { Form.read(this, it) } ?: return finish()
        setContent { Look { FillScreen() } }
        look()
    }

    /** Nobody sees the open list any more, and the app may want the vault. */
    override fun onStop() {
        super.onStop()
        CoroutineScope(Dispatchers.IO).launch { vault.close() }
        if (!isFinishing) finish()
    }

    private fun look() {
        val form = form ?: return
        val latch = Latch.load(this) ?: return run { step = Step.Stopped(R.string.fill_open_app) }
        step = Step.Looking
        lifecycleScope.launch {
            step = try {
                val kept = latch.open(this@FillActivity, getString(R.string.fill_prompt))
                if (vault.look() != Situation.Ready) throw Failure(Failure.INTEGRITY)
                vault.unlock(kept)
                val all = try { vault.logins(form.wanted, form.page) } catch (e: Failure) { if (e.code == Failure.BAD_SITE) emptyList() else throw e }
                if (all.isEmpty()) Step.Stopped(R.string.fill_nothing) else Step.Choices(all)
            } catch (e: CancellationException) { throw e } catch (_: Latch.Over) {
                Latch.remove(this@FillActivity)
                Step.Stopped(R.string.fill_open_app)
            } catch (e: NotAnswered) {
                if (e.code !in listOf(BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED, BiometricPrompt.BIOMETRIC_ERROR_CANCELED)) latch.countFailure(this@FillActivity)
                Step.Stopped(R.string.fill_not_owner, true)
            } catch (e: Exception) { Step.Stopped(said(e), true) }
            if (step is Step.Stopped) vault.close()
        }
    }

    private fun choose(l: Login) {
        val form = form ?: return
        step = Step.Looking
        lifecycleScope.launch {
            try {
                val (user, secret) = vault.fill(form.wanted, form.page, l)
                vault.close()
                val values = form.fields.entries.associate { (use, id) -> id to if (use == Use.User) user else secret }
                setResult(RESULT_OK, Intent().putExtra(AutofillManager.EXTRA_AUTHENTICATION_RESULT, dataset(values).build()))
                finish()
            } catch (e: Failure) { step = Step.Stopped(said(e), true); vault.close() }
        }
    }

    @OptIn(ExperimentalMaterial3Api::class)
    @Composable
    private fun FillScreen() = Scaffold(topBar = {
        TopAppBar({ Text(stringResource(R.string.fill)) }, actions = { TextButton(::finish) { Text(stringResource(R.string.cancel)) } })
    }) { inner ->
        when (val s = step) {
            Step.Looking -> CircularProgressIndicator(Modifier.padding(inner).padding(24.dp))
            is Step.Choices -> LazyColumn(Modifier.padding(inner)) {
                items(s.all) { l ->
                    ListItem(
                        Modifier.clickable { choose(l) }, supportingContent = { Text(l.user.visible, maxLines = 1) },
                    ) { Text(l.title.visible.ifBlank { stringResource(R.string.no_name) }, maxLines = 1) }
                }
                item { Quiet(stringResource(R.string.trial), Modifier.padding(16.dp)) }
            }
            is Step.Stopped -> Column(Modifier.padding(inner).padding(20.dp), verticalArrangement = Arrangement.spacedBy(20.dp)) {
                Text(stringResource(s.why))
                if (s.canRetry) Button(::look) { Text(stringResource(R.string.again)) }
            }
        }
    }
}
