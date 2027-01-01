package com.quantumbox.gluon.dev

import androidx.annotation.StringRes
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.clearText
import androidx.compose.foundation.text.input.setTextAndPlaceCursorAtEnd
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Checkbox
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** Adds an item, or changes one. Shows no saved secret: what is not touched stays as it is. */
@Composable
fun EditorPage(model: VaultModel, e: Editing, scan: () -> Unit) = Page {
    val item = e.item
    val scope = rememberCoroutineScope()
    LaunchedEffect(e) { snapshotFlow { e.change() }.collect { model.touched() } }
    if (e.conflict) Problem(R.string.edit_conflict)
    Problem(e.problem)
    if (item?.hasRules == true) Text(stringResource(R.string.edit_rules))

    if (item == null) Column {
        for ((kind, name) in listOf(Item.LOGIN to R.string.kind_login, Item.CARD to R.string.kind_card, Item.ADDRESS to R.string.kind_address, Item.TOKEN to R.string.kind_token, Item.NOTE to R.string.kind_note))
            Row(Modifier.fillMaxWidth().selectable(e.kind == kind, role = Role.RadioButton) { e.turnInto(kind) }, verticalAlignment = Alignment.CenterVertically) {
                RadioButton(e.kind == kind, null, Modifier.padding(12.dp))
                Text(stringResource(name))
            }
    }
    Entry(R.string.edit_name, e.title) { e.title = it }
    val ofNoSite = e.kind == Item.CARD || e.kind == Item.ADDRESS
    if (ofNoSite) Entry(KnownPart.user(e.kind), e.user) { e.user = it }
    else if (e.kind == Item.LOGIN || e.kind == Item.SSH_KEY || e.user.isNotEmpty() || !item?.user.isNullOrEmpty()) Entry(R.string.user, e.user, KeyboardType.Email) { e.user = it }
    if (e.lacksUser) Quiet(stringResource(R.string.edit_no_user))

    if (e.kind != Item.NOTE && e.kind != Item.ADDRESS || e.secret.text.isNotEmpty() || item?.hasSecret == true) Group(KnownPart.secret(e.kind)) {
        if (item?.hasSecret == true && (!e.opensSecret || e.removesSecret)) Kept(e.removesSecret, { e.opensSecret = true }, { e.removesSecret = true; e.secret.clearText() }) { e.removesSecret = false }
        else {
            Secret(stringResource(if (item != null) R.string.edit_new_value else if (e.kind == Item.LOGIN) R.string.password else R.string.edit_contents), e.secret)
            if (e.kind == Item.LOGIN) Maker(model, e)
        }
    }

    if (item?.hasCode == true && (!e.opensCode || e.removesCode)) Group(R.string.code) {
        Kept(e.removesCode, { e.opensCode = true }, { e.removesCode = true; e.code.clearText() }) { e.removesCode = false }
    } else if (e.opensCode || e.code.text.isNotEmpty()) Group(R.string.code) {
        Secret(stringResource(R.string.edit_setup_key), e.code)
        TextButton(scan) { Text(stringResource(R.string.edit_scan)) }
    }

    if (e.kind == Item.LOGIN || !item?.sites.isNullOrEmpty() || e.sites.any { it.url.isNotEmpty() }) Group(R.string.edit_sites) {
        for (s in e.sites) key(s) {
            Entry(R.string.site, s.url, KeyboardType.Uri) { s.url = it; if (s === e.sites.first()) e.nameAfterSite() }
            if (e.kind == Item.LOGIN) Check(R.string.edit_whole, s.whole) { s.whole = it }
            TextButton({ e.sites.remove(s) }) { Text(stringResource(R.string.edit_drop_site), color = MaterialTheme.colorScheme.error) }
        }
        TextButton({ e.sites += Editing.Address() }) { Text(stringResource(R.string.edit_add_site)) }
    }

    if (!item?.passkeys.isNullOrEmpty()) Group(R.string.passkey) {
        item.passkeys.forEachIndexed { i, k ->
            Text(k.visible)
            val removed = i in e.removedPasskeys
            if (removed) Text(stringResource(R.string.edit_passkey), color = MaterialTheme.colorScheme.error)
            Kept(removed, null, { e.removedPasskeys += i }) { e.removedPasskeys.remove(i) }
        }
    }

    if (ofNoSite) for (f in e.extras) f.part?.let { p -> key(f) {
        val label = stringResource(p.label)
        if (p.hidden) Secret(if (f.saved == null) label else "$label (${stringResource(R.string.edit_kept)})", f.value)
        else OutlinedTextField(f.value, Modifier.fillMaxWidth(), lineLimits = TextFieldLineLimits.SingleLine, label = { Text(label) },
            placeholder = { Text(if (f.saved != null) stringResource(R.string.edit_kept) else if (p.name == "cc-exp") "MM/YY" else "") },
            supportingText = if (f.saved == null) null else { { Text(stringResource(R.string.edit_kept)) } },
            keyboardOptions = KeyboardOptions(keyboardType = p.keyboard, autoCorrectEnabled = false))
        if (f.saved != null) TextButton({ e.remove(f) }) { Text(stringResource(R.string.edit_drop_field), color = MaterialTheme.colorScheme.error) }
    } }
    if (e.extras.any { it.part == null }) Group(R.string.extra) {
        for (f in e.extras) if (f.part == null) key(f) {
            Entry(R.string.edit_field_name, f.name) { f.name = it }
            Secret(stringResource(if (f.saved == null) R.string.edit_contents else R.string.edit_kept), f.value)
            TextButton({ e.remove(f) }) { Text(stringResource(R.string.edit_drop_field), color = MaterialTheme.colorScheme.error) }
        }
    }

    if (item?.hasNotes == true && (e.notesAreHidden || e.removesNotes)) Group(R.string.notes) {
        Kept(e.removesNotes, { scope.launch { model.reveal(item, Part.notes)?.let(e::show) } }, { e.removesNotes = true }) { e.removesNotes = false }
    } else if (e.kind == Item.NOTE || item?.hasNotes == true || e.opensNotes || e.notes.isNotEmpty())
        OutlinedTextField(e.notes, { e.notes = it }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.notes)) }, minLines = 3)

    Column {
        if (e.kind == Item.LOGIN && item?.hasCode != true && !e.opensCode) TextButton({ e.opensCode = true }) { Text(stringResource(R.string.edit_add_code)) }
        if (e.kind != Item.NOTE && item?.hasNotes != true && !e.opensNotes) TextButton({ e.opensNotes = true }) { Text(stringResource(R.string.edit_add_notes)) }
        TextButton({ e.extras += Editing.Extra() }) { Text(stringResource(R.string.edit_add_field)) }
    }
    Quiet(stringResource(R.string.trial))
}

/** Makes a password only when asked: the site may already know another one. */
@Composable
private fun Maker(model: VaultModel, e: Editing) {
    val scope = rememberCoroutineScope()
    var words by remember { mutableStateOf(false) }
    var length by remember { mutableFloatStateOf(20f) }
    var symbols by remember { mutableStateOf(true) }
    val take = { new: String -> e.made = new; e.secret.setTextAndPlaceCursorAtEnd(new) }
    val make: () -> Unit = { if (words) scope.launch { model.words()?.let { if (words) take(it.joinToString("-")) } } else take(Editing.password(length.toInt(), symbols)) }
    // It may be copied from here and never saved. Not each one on the way to the right length.
    LaunchedEffect(e.made) {
        val made = e.made ?: return@LaunchedEffect
        delay(1500)
        model.keepMade(made, e.siteHost() ?: e.title)
    }
    if (e.made != null && e.secret.text.contentEquals(e.made)) {
        SelectionContainer { Text(e.made!!, fontFamily = FontFamily.Monospace) }
        Row {
            for (w in listOf(false, true)) Row(Modifier.selectable(words == w, role = Role.RadioButton) { if (words != w) { words = w; make() } }, verticalAlignment = Alignment.CenterVertically) {
                RadioButton(words == w, null, Modifier.padding(12.dp))
                Text(stringResource(if (w) R.string.edit_words else R.string.edit_characters), Modifier.padding(end = 12.dp))
            }
        }
        if (!words) Text(stringResource(R.string.edit_length, length.toInt()))
        if (!words) Slider(length, { if (it.toInt() != length.toInt()) { length = it; make() } }, valueRange = 12f..40f)
        if (!words) Check(R.string.edit_symbols, symbols) { symbols = it; make() }
        Quiet(stringResource(R.string.edit_made))
    }
    TextButton(make) { Text(stringResource(R.string.edit_make)) }
}

@Composable
private fun Group(@StringRes name: Int, inside: @Composable () -> Unit) = Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
    Text(stringResource(name), Modifier.semantics { heading() }, fontWeight = FontWeight.Bold)
    inside()
}
/** Typed as it is, without help from the keyboard. */
@Composable
private fun Entry(@StringRes name: Int, text: String, keyboard: KeyboardType = KeyboardType.Text, type: (String) -> Unit) = OutlinedTextField(
    text, type, Modifier.fillMaxWidth(), singleLine = true, label = { Text(stringResource(name)) }, keyboardOptions = KeyboardOptions(keyboardType = keyboard, autoCorrectEnabled = false))
@Composable
private fun Check(@StringRes name: Int, on: Boolean, set: (Boolean) -> Unit) = Row(Modifier.fillMaxWidth().toggleable(on, role = Role.Checkbox, onValueChange = set), verticalAlignment = Alignment.CenterVertically) {
    Checkbox(on, null, Modifier.padding(12.dp))
    Text(stringResource(name))
}
/** Something saved that nobody has read here. */
@Composable
private fun Kept(removed: Boolean, change: (() -> Unit)?, remove: () -> Unit, back: () -> Unit) = Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
    if (removed) {
        Text(stringResource(R.string.edit_gone), Modifier.weight(1f), color = MaterialTheme.colorScheme.error)
        TextButton(back) { Text(stringResource(R.string.edit_undo)) }
    } else {
        Text(stringResource(R.string.edit_kept), Modifier.weight(1f), color = MaterialTheme.colorScheme.onSurfaceVariant)
        if (change != null) TextButton(change) { Text(stringResource(R.string.edit_change)) }
        TextButton(remove) { Text(stringResource(R.string.edit_delete), color = MaterialTheme.colorScheme.error) }
    }
}
