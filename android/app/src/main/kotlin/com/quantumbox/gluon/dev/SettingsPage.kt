package com.quantumbox.gluon.dev

import android.annotation.SuppressLint
import android.app.PendingIntent
import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.view.autofill.AutofillManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts.OpenDocument
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import androidx.credentials.CredentialManager
import androidx.lifecycle.compose.LifecycleResumeEffect

/** Everything about the app itself, and not about one item. [toItems] goes to where a backup that was chosen is opened, [connect] to the page for sync. */
@Composable
fun SettingsPage(model: VaultModel, toItems: () -> Unit, connect: () -> Unit) = TabPage(R.string.tab_settings) {
    val context = LocalContext.current
    val open = model.step == VaultModel.Step.Open
    var listing by remember { mutableStateOf(false) }
    var allowing by remember { mutableStateOf(false) }
    var removing by remember { mutableStateOf(false) }
    val choose = rememberLauncherForActivityResult(OpenDocument()) { if (it != null) toItems(); model.choose(it) }
    // The owner changes these in Android's own settings, and comes back.
    var fills by remember { mutableStateOf(false) }
    var signsIn by remember { mutableStateOf(false) }
    LifecycleResumeEffect(Unit) {
        fills = context.getSystemService(AutofillManager::class.java)?.hasEnabledAutofillServices() == true
        signsIn = signsInWithPasskeys(context)
        onPauseOrDispose {}
    }
    Column(Modifier.verticalScroll(rememberScrollState())) {
        if (model.sync != null) {
            Row(stringResource(R.string.sync_title), if (open) stringResource(if (model.sync?.isOn == true) R.string.on else R.string.off) else stringResource(R.string.settings_locked), open, act = connect)
        }
        Heading(stringResource(R.string.settings_filling))
        Row(stringResource(R.string.settings_fill), stringResource(if (fills) R.string.on else R.string.settings_turn_on), !fills) {
            try { context.startActivity(Intent(Settings.ACTION_REQUEST_SET_AUTOFILL_SERVICE).setData(Uri.parse("package:" + context.packageName))) } catch (_: ActivityNotFoundException) {}
        }
        if (Build.VERSION.SDK_INT >= 34) Row(stringResource(R.string.settings_passkeys), stringResource(if (signsIn) R.string.on else R.string.settings_turn_on), !signsIn) {
            try { CredentialManager.create(context).createSettingsPendingIntent().send() } catch (_: PendingIntent.CanceledException) {}
        }
        Heading(stringResource(R.string.settings_safety))
        Choice(stringResource(R.string.settings_idle), VaultModel.IDLE_CHOICES, model.idleMinutes, { stringResource(R.string.settings_minutes, it) }) { model.idleMinutes = it }
        Choice(stringResource(R.string.settings_clear), VaultModel.CLEAR_CHOICES, model.clearsAfter, { stringResource(R.string.settings_seconds, it) }) { model.clearsAfter = it }
        ListItem(
            Modifier.toggleable(model.findsLeaks, role = Role.Switch) { if (it) allowing = true else model.findLeaks(false) },
            trailingContent = { Switch(model.findsLeaks, null) }) { Text(stringResource(R.string.leaks_on)) }
        if (open) Row(stringResource(R.string.settings_lock)) { model.lockHere() }
        Quiet(stringResource(R.string.settings_leaving), Modifier.padding(horizontal = 16.dp, vertical = 8.dp))
        if (open || model.step == VaultModel.Step.Locked) {
            Heading(stringResource(R.string.sync_this))
            if (open) Row(stringResource(R.string.made_title)) { listing = true }
            // It would replace what is kept in step with the Mac.
            if (model.sync?.isOn != true) Row(stringResource(R.string.update)) { model.startChoosing(); choose.launch(arrayOf("*/*")) }
            Row(stringResource(R.string.remove), color = MaterialTheme.colorScheme.error) { removing = true }
        }
        ListItem(supportingContent = { Text(BuildConfig.VERSION_NAME) }) { Text(stringResource(R.string.settings_version)) }
        Quiet(stringResource(R.string.trial), Modifier.padding(16.dp))
    }
    if (listing && open) MadeDialog(model) { listing = false }
    if (allowing) AlertDialog(
        onDismissRequest = { allowing = false },
        title = { Text(stringResource(R.string.leaks_title)) },
        text = { Text(stringResource(R.string.leaks_text)) },
        confirmButton = { TextButton({ allowing = false; model.findLeaks(true) }) { Text(stringResource(R.string.leaks_yes)) } },
        dismissButton = { TextButton({ allowing = false }) { Text(stringResource(R.string.cancel)) } },
    )
    if (removing) RemoveDialog(model) { removing = false }
}

@Composable
private fun Row(name: String, more: String? = null, ready: Boolean = true, color: Color = Color.Unspecified, act: () -> Unit) =
    ListItem(Modifier.clickable(ready, onClick = act), supportingContent = more?.let { { Text(it) } }) { Text(name, color = color) }

@Composable
private fun Choice(name: String, all: List<Int>, chosen: Int, said: @Composable (Int) -> String, choose: (Int) -> Unit) = Box {
    var open by remember { mutableStateOf(false) }
    Row(name, said(chosen)) { open = true }
    DropdownMenu(open, { open = false }) { for (n in all) DropdownMenuItem({ Text(said(n)) }, { open = false; choose(n) }) }
}

@SuppressLint("NewApi") // asked for before
private fun signsInWithPasskeys(context: Context): Boolean = Build.VERSION.SDK_INT >= 34 &&
    context.getSystemService(android.credentials.CredentialManager::class.java)?.isEnabledCredentialProviderService(ComponentName(context, PasskeyService::class.java)) == true
