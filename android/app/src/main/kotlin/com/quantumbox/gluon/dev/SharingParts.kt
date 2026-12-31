package com.quantumbox.gluon.dev

import android.content.ClipboardManager
import androidx.annotation.StringRes
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp

/**
 * The people whom the owner has met, below the devices. As apple/Phone/SharingViews.swift, but without a code of its
 * own: a Mac or an iPhone shows one, and this phone reads it.
 */
@Composable
fun People(sync: PhoneSync, all: Sharing, scan: () -> Unit) {
    val context = LocalContext.current
    Heading(R.string.share_people)
    for (p in all.people) Row(Modifier.fillMaxWidth(), Arrangement.SpaceBetween, Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text(p.name.visible)
            if (!p.isIn) Quiet(stringResource(R.string.share_not_in))
        }
        if (all.hasNothing(p)) TextButton({ sync.forget(p) }, enabled = !sync.working) { Text(stringResource(R.string.share_forget)) }
    }
    if (sync.working) Waiting(R.string.sync_moment) else if (all.people.size < Sharing.PEOPLE) {
        Quiet(stringResource(R.string.share_how))
        Other(R.string.share_scan, true, scan)
        Other(R.string.share_paste, true) {
            sync.meet(context.getSystemService(ClipboardManager::class.java).primaryClip?.getItemAt(0)?.coerceToText(context)?.toString().orEmpty())
        }
    }
}

/** Both compare the digits, and each gives the other a name. */
@Composable
fun Meet(model: VaultModel, sync: PhoneSync, digits: String) {
    val context = LocalContext.current
    var name by remember { mutableStateOf("") }
    Text(stringResource(R.string.share_same))
    Text(digits.chunked(3).joinToString(" "), fontFamily = FontFamily.Monospace, fontWeight = FontWeight.Bold, style = MaterialTheme.typography.displaySmall)
    Quiet(stringResource(R.string.share_aloud))
    OutlinedTextField(name, { name = it; model.touched() }, Modifier.fillMaxWidth(), singleLine = true, label = { Text(stringResource(R.string.share_name)) }, supportingText = { Text(stringResource(R.string.share_name_text)) })
    Big(stringResource(R.string.sync_yes), !sync.working && name.isNotBlank()) { sync.keepPerson(name) { model.prove(context, R.string.share_prove_add, name.trim().visible) } }
    Other(R.string.cancel, true) { sync.cancel() }
}

/** On the page of an item: who else has it, or whose it is. */
@Composable
fun SharingPart(model: VaultModel, sync: PhoneSync, all: Sharing, item: Item) = Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
    val context = LocalContext.current
    val title = item.name()
    var giving by remember(item.id) { mutableStateOf(false) }
    var following by remember(item.id) { mutableStateOf(false) }
    DisposableEffect(item.id) { onDispose { sync.calm() } }
    @Composable fun name(s: Sharing.Share) = all.person(s.person)?.name?.visible ?: stringResource(R.string.share_unknown)
    Heading(R.string.share_title)
    val theirs = all.received(item.id)
    if (theirs != null) {
        Text(stringResource(if (theirs.role == Sharing.Role.Changes) R.string.share_theirs_change else R.string.share_theirs_read, name(theirs)))
        if (item.id in sync.kept) {
            Text(stringResource(R.string.share_kept, name(theirs)), color = MaterialTheme.colorScheme.error)
            Other(R.string.share_follow, !sync.working) { following = true }
        }
    } else {
        val given = all.given(item.id)
        if (given.isEmpty()) Quiet(stringResource(R.string.share_only_you))
        for (s in given) Row(Modifier.fillMaxWidth(), Arrangement.SpaceBetween, Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text(name(s))
                Quiet(stringResource(s.says))
            }
            if (s.role != Sharing.Role.None) TextButton({ sync.takeBack(s) }, enabled = !sync.working) { Text(stringResource(R.string.share_take_back)) }
        }
        if (giving) Give(model, sync, all, item) { giving = false } else Other(R.string.share_give, !sync.working) { giving = true }
    }
    Problem(sync.problem)
    if (following) AlertDialog(
        onDismissRequest = { following = false },
        title = { Text(stringResource(R.string.share_follow_title)) },
        text = { Text(stringResource(R.string.share_follow_text)) },
        confirmButton = { TextButton({ following = false; sync.follow(item.id) { model.prove(context, R.string.share_prove_follow, title) } }) { Text(stringResource(R.string.share_follow), color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton({ following = false }) { Text(stringResource(R.string.cancel)) } },
    )
}

@Composable
private fun Give(model: VaultModel, sync: PhoneSync, all: Sharing, item: Item, done: () -> Unit) {
    val context = LocalContext.current
    val title = item.name()
    val people = all.possible(item.id)
    var chosen by remember { mutableStateOf(people.firstOrNull()?.id) }
    val person = people.find { it.id == chosen }
    if (person == null) {
        Text(stringResource(R.string.share_nobody))
        return Other(R.string.cancel, true, done)
    }
    // What they have now, to begin with.
    val now = all.given(item.id).find { it.person == person.id && it.role != Sharing.Role.None }
    var changes by remember(person.id) { mutableStateOf(now?.role == Sharing.Role.Changes) }
    var programs by remember(person.id) { mutableStateOf(now?.programs == true) }
    Text(stringResource(R.string.share_with), fontWeight = FontWeight.Bold)
    for (p in people) Choice(p.name.visible, p.id == person.id) { chosen = p.id }
    Text(stringResource(R.string.share_can), fontWeight = FontWeight.Bold)
    Choice(stringResource(R.string.share_read), !changes) { changes = false }
    Choice(stringResource(R.string.share_change), changes) { changes = true }
    if (item.kind != Item.NOTE) {
        Row(Modifier.fillMaxWidth().toggleable(programs, role = Role.Checkbox) { programs = it }, verticalAlignment = Alignment.CenterVertically) {
            Checkbox(programs, null, Modifier.padding(12.dp))
            Text(stringResource(R.string.share_programs))
        }
        if (programs) Quiet(stringResource(R.string.share_programs_text))
    }
    Text(stringResource(if (item.passkeys.isEmpty()) R.string.share_all else R.string.share_all_passkeys))
    Quiet(stringResource(R.string.share_later))
    Quiet(stringResource(R.string.share_trial))
    Big(stringResource(R.string.share_yes), !sync.working) {
        sync.share(item.id, person, if (changes) Sharing.Role.Changes else Sharing.Role.Reads, programs, done) { model.prove(context, R.string.share_prove_give, title, person.name.visible) }
    }
    Other(R.string.cancel, !sync.working, done)
}

private val Sharing.Share.says @StringRes get() = when (role) {
    Sharing.Role.None -> R.string.share_ending
    Sharing.Role.Reads -> if (programs) R.string.share_reads_programs else R.string.share_reads
    Sharing.Role.Changes -> if (programs) R.string.share_changes_programs else R.string.share_changes
}

@Composable
private fun Heading(@StringRes text: Int) = Text(stringResource(text), Modifier.semantics { heading() }, fontWeight = FontWeight.Bold)
@Composable
private fun Other(@StringRes text: Int, ready: Boolean, act: () -> Unit) = OutlinedButton(act, Modifier.fillMaxWidth().heightIn(min = 52.dp), enabled = ready) { Text(stringResource(text)) }
@Composable
private fun Choice(text: String, chosen: Boolean, choose: () -> Unit) = Row(Modifier.fillMaxWidth().selectable(chosen, role = Role.RadioButton, onClick = choose), verticalAlignment = Alignment.CenterVertically) {
    RadioButton(chosen, null, Modifier.padding(12.dp))
    Text(text)
}
