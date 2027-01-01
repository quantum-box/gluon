package com.quantumbox.gluon.dev

import android.text.format.DateUtils
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.clearText
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp

/** Joins this phone to the owner's Mac, and shows how it stands. As apple/Phone/SyncPage.swift. */
@Composable
fun SyncPage(model: VaultModel, sync: PhoneSync, byKey: Boolean = false, scanFor: (Boolean) -> Unit) = Page {
    val scan = { scanFor(false) }
    val state = sync.state
    val digits = sync.digits
    var typing by remember { mutableStateOf(byKey) }
    val keyed = model.mayUseKey && (typing || sync.key != null)
    val byHand = { typing = true }.takeIf { model.mayUseKey }
    when {
        model.working -> Waiting(R.string.sync_moment)
        model.step != VaultModel.Step.Open -> if (keyed) WithKey(model, sync, scan) { typing = false; sync.giveUp() } else if (sync.holds) Start(model, sync.hint != null) else ScanMac(scan, byHand)
        state == null -> Waiting(R.string.sync_moment)
        state.situation == SyncState.Situation.Off -> when {
            // Joined with items of its own, the Mac would get some of them a second time.
            // The code is only scanned after that here, so the password can't be compared.
            model.items.isNotEmpty() -> Start(model, false)
            digits != null -> {
                Text(stringResource(R.string.sync_same))
                Text(digits.chunked(3).joinToString(" "), fontFamily = FontFamily.Monospace, fontWeight = FontWeight.Bold, style = MaterialTheme.typography.displaySmall)
                Quiet(stringResource(R.string.sync_between))
                Big(stringResource(R.string.sync_yes), !sync.working) { sync.confirm() }
                OutlinedButton({ sync.cancel() }, Modifier.fillMaxWidth().heightIn(min = 52.dp)) { Text(stringResource(R.string.cancel)) }
            }
            sync.working -> Waiting(if (sync.key != null) R.string.key_working else R.string.sync_waiting)
            keyed -> WithKey(model, sync, scan) { typing = false; sync.giveUp() }
            else -> ScanMac(scan, byHand)
        }
        state.situation == SyncState.Situation.Waiting -> {
            Waiting(R.string.sync_waiting)
            Text(stringResource(R.string.sync_waiting_text))
            Stop(sync)
        }
        state.situation == SyncState.Situation.Outdated -> {
            Text(stringResource(R.string.sync_outdated))
            Stop(sync)
        }
        sync.personDigits != null -> Meet(model, sync, sync.personDigits!!)
        else -> {
            val context = LocalContext.current
            val last = sync.last?.let { DateUtils.formatDateTime(context, it, DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_SHOW_TIME or DateUtils.FORMAT_ABBREV_MONTH) }
            Between(stringResource(R.string.sync_last), last ?: stringResource(R.string.sync_not_yet))
            Problem(sync.trouble)
            if (sync.nearlyFull) Problem(R.string.sync_nearly_full)
            if (sync.sharing) Problem(R.string.sync_sharing)
            if (sync.left > 0) Text(stringResource(R.string.sync_left))
            if (sync.conflicts > 0) Text(stringResource(R.string.sync_conflicts))
            Quiet(stringResource(R.string.sync_when))
            Text(stringResource(R.string.sync_devices), fontWeight = FontWeight.Bold)
            for (d in state.devices) Between(d.number, listOfNotNull(if (d.isThis) stringResource(R.string.sync_this) else null, if (d.byKey) stringResource(R.string.key_came) else null).joinToString("\n"))
            sync.people?.let { People(sync, it) { scanFor(true) } }
            Stop(sync)
        }
    }
    Problem(sync.problem ?: model.problem)
    Quiet(stringResource(R.string.sync_trial))
}

@Composable
private fun ScanMac(scan: () -> Unit, byHand: (() -> Unit)?) {
    Text(stringResource(R.string.sync_1))
    Text(stringResource(R.string.sync_2))
    Text(stringResource(R.string.sync_3))
    Big(stringResource(R.string.scan), true, scan)
    if (byHand != null) {
        OutlinedButton(byHand, Modifier.fillMaxWidth().heightIn(min = 52.dp)) { Text(stringResource(R.string.key_start)) }
        Quiet(stringResource(R.string.key_when))
    }
}

@Composable
private fun WithKey(model: VaultModel, sync: PhoneSync, scan: () -> Unit, back: () -> Unit) {
    val code = remember { TextFieldState() }
    val password = remember { TextFieldState() }
    val go = { model.startByKey(sync.key ?: code.text.toString(), password.text.toString()); password.clearText() }
    if (sync.key != null) Text(stringResource(R.string.key_read)) else {
        Quiet(stringResource(R.string.key_where))
        OutlinedButton(scan, Modifier.fillMaxWidth().heightIn(min = 52.dp)) { Text(stringResource(R.string.key_scan)) }
        OutlinedTextField(
            code, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.key_field)) },
            keyboardOptions = KeyboardOptions(KeyboardCapitalization.Characters, autoCorrectEnabled = false, imeAction = ImeAction.Next))
    }
    Secret(stringResource(R.string.sync_password), password, go)
    Quiet(stringResource(R.string.key_password))
    Big(stringResource(R.string.sync_next), password.text.isNotEmpty() && (sync.key != null || code.text.isNotEmpty()), go)
    TextButton(back) { Text(stringResource(R.string.key_back)) }
}

@Composable
private fun Start(model: VaultModel, compared: Boolean) {
    val password = remember { TextFieldState() }
    val go = { model.startEmpty(password.text.toString()); password.clearText() }
    Secret(stringResource(R.string.sync_password), password, go)
    Quiet(stringResource(if (compared) R.string.sync_compared else R.string.sync_same_password))
    Quiet(stringResource(R.string.sync_changed_password))
    Quiet(stringResource(R.string.bring_days))
    if (model.step == VaultModel.Step.Open) Text(stringResource(R.string.sync_replaces))
    Big(stringResource(R.string.sync_next), password.text.isNotEmpty(), go)
}

@Composable
private fun Stop(sync: PhoneSync) {
    var asking by remember { mutableStateOf(false) }
    OutlinedButton({ asking = true }, Modifier.fillMaxWidth().heightIn(min = 52.dp), enabled = !sync.working) { Text(stringResource(R.string.sync_stop)) }
    if (asking) AlertDialog(
        onDismissRequest = { asking = false },
        title = { Text(stringResource(R.string.sync_stop_title)) },
        text = { Text(stringResource(R.string.sync_stop_text)) },
        confirmButton = { TextButton({ asking = false; sync.leave() }) { Text(stringResource(R.string.sync_stop), color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton({ asking = false }) { Text(stringResource(R.string.cancel)) } },
    )
}

@Composable
fun Waiting(text: Int) = Row(verticalAlignment = Alignment.CenterVertically) {
    CircularProgressIndicator()
    Text(stringResource(text), Modifier.padding(start = 16.dp))
}
@Composable
private fun Between(left: String, right: String) = Row(Modifier.fillMaxWidth(), Arrangement.SpaceBetween) {
    Text(left)
    Text(right)
}
