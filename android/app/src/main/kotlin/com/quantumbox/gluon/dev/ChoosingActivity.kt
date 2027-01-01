package com.quantumbox.gluon.dev

import android.content.Intent
import android.hardware.biometrics.BiometricPrompt
import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ListItem
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch

/** Asks the owner, shows what of the vault fits, and gives back the one that was chosen. Or saves something, and asks only if it is not clear where. Over another app, so it opens the vault itself. */
abstract class ChoosingActivity<T> : ComponentActivity() {
    private sealed interface Step<out T> {
        data object Looking : Step<Nothing>
        /** It is on the disk. */
        data object Sending : Step<Nothing>
        data class Choices<T>(val all: List<T>) : Step<T>
        data class Stopped(val why: Int, val canRetry: Boolean = false) : Step<Nothing>
    }

    /** What was asked for. False if it is nothing that may be answered. */
    protected abstract fun read(): Boolean
    /** Null if nothing is left to choose. Then [answer] is given back. */
    protected abstract suspend fun find(vault: PhoneVault): List<T>?
    protected var answer = Intent()
    /** The title and the user name. */
    protected abstract fun names(one: T): kotlin.Pair<String, String>
    protected abstract suspend fun give(vault: PhoneVault, one: T): Intent
    /** Whether something is saved, not filled in. */
    protected open val saves = false
    /** Said by Android when it asks for the face or the finger. */
    protected open val prompt: String get() = getString(R.string.fill_prompt)
    /** Why there is no need to ask the owner, if so. */
    protected open fun refused(): Int? = null
    /** Said when nothing was found. */
    protected open val nothing get() = R.string.fill_nothing
    /** Said above a list that is not made of what fits, and so can be long. It can be searched then. */
    protected open val hint: String? get() = null
    /** Said above any list. */
    protected open val place: String? get() = null
    private val searches get() = hint != null && !saves

    private val vault by lazy { PhoneVault(this) }
    private var step by mutableStateOf<Step<T>>(Step.Looking)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        window.setHideOverlayWindows(true)
        enableEdgeToEdge()
        setResult(RESULT_CANCELED)
        if (!read()) return finish()
        setContent { Look { Screen() } }
        refused()?.let { step = Step.Stopped(it) } ?: look()
    }

    /** Nobody sees the open list any more, and the app may want the vault. */
    override fun onStop() {
        super.onStop()
        CoroutineScope(Dispatchers.IO).launch { vault.close() }
        if (!isFinishing) finish()
    }

    private fun look() {
        val latch = Latch.load(this) ?: return run { step = Step.Stopped(if (saves) R.string.save_open_app else R.string.fill_open_app) }
        step = Step.Looking
        lifecycleScope.launch {
            step = try {
                val kept = latch.open(this@ChoosingActivity, prompt)
                if (vault.look() != Situation.Ready) throw Failure(Failure.INTEGRITY)
                vault.unlock(kept)
                val all = try { find(vault) } catch (e: Failure) { if (e.code == Failure.BAD_SITE) emptyList() else throw e }
                if (all == null) return@launch finish(answer)
                if (all.isEmpty()) Step.Stopped(nothing) else Step.Choices(all)
            } catch (e: CancellationException) { throw e } catch (_: Latch.Over) {
                Latch.remove(this@ChoosingActivity)
                Step.Stopped(if (saves) R.string.save_open_app else R.string.fill_open_app)
            } catch (e: NotAnswered) {
                if (e.code !in listOf(BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED, BiometricPrompt.BIOMETRIC_ERROR_CANCELED)) latch.countFailure(this@ChoosingActivity)
                Step.Stopped(if (saves) R.string.save_not_owner else R.string.fill_not_owner, true)
            } catch (e: Exception) { Step.Stopped(said(e), true) }
            if (step is Step.Stopped) vault.close()
        }
    }

    private suspend fun finish(given: Intent) {
        vault.close()
        setResult(RESULT_OK, given)
        finish()
    }
    /** What was just saved goes to the owner's other devices. */
    protected suspend fun send(vault: PhoneVault) {
        step = Step.Sending
        PhoneSync.built(lifecycleScope)?.send(vault)
    }

    private fun choose(one: T) {
        step = Step.Looking
        lifecycleScope.launch {
            try {
                finish(give(vault, one))
            } catch (e: CancellationException) { throw e } catch (e: Exception) { step = Step.Stopped(said(e), true); vault.close() }
        }
    }

    @OptIn(ExperimentalMaterial3Api::class)
    @Composable
    private fun Screen() {
        var search by remember { mutableStateOf("") }
        Scaffold(topBar = {
            TopAppBar({ Text(stringResource(if (saves) R.string.save_title else R.string.fill)) }, actions = { TextButton(::finish) { Text(stringResource(R.string.cancel)) } })
        }) { inner ->
            when (val s = step) {
                Step.Looking -> CircularProgressIndicator(Modifier.padding(inner).padding(24.dp))
                Step.Sending -> Column(Modifier.padding(inner).padding(24.dp), verticalArrangement = Arrangement.spacedBy(20.dp)) {
                    CircularProgressIndicator()
                    Text(stringResource(R.string.save_sending))
                }
                is Step.Choices<T> -> LazyColumn(Modifier.padding(inner)) {
                    place?.let { item { Text(it, Modifier.padding(16.dp)) } }
                    hint?.let { h ->
                        item {
                            Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                                Text(h)
                                if (searches) OutlinedTextField(search, { search = it }, Modifier.fillMaxWidth(), singleLine = true, label = { Text(stringResource(R.string.fill_app_search)) }, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
                            }
                        }
                    }
                    items(s.all.filter { names(it).toList().joinToString("\n").has(search) }) { one ->
                        val (title, user) = names(one)
                        ListItem(
                            Modifier.clickable { choose(one) }, supportingContent = if (user.isBlank()) null else ({ Text(user.visible, maxLines = 1) }),
                        ) { Text(title.visible.ifBlank { stringResource(R.string.no_name) }, maxLines = 1) }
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
}
