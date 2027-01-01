package com.quantumbox.gluon.dev

import android.content.Intent
import android.provider.Settings
import android.view.autofill.AutofillManager
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts.OpenDocument
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.TextObfuscationMode
import androidx.compose.foundation.text.input.clearText
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.Button
import androidx.compose.material3.Checkbox
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedSecureTextField
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import java.io.File
import java.text.DateFormat
import java.util.Date
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

@Composable
fun Look(inside: @Composable () -> Unit) {
    val context = LocalContext.current
    MaterialTheme(if (isSystemInDarkTheme()) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context), content = inside)
}

/** The owner's items, and the questions of the Mac. */
@Composable
fun RootScreen(vault: VaultModel, phone: PhoneModel, startAt: Int, scan: () -> Unit, scanSync: (Boolean) -> Unit, scanCode: () -> Unit, answer: (Boolean, Question) -> Unit) = Look {
    var tab by remember { mutableIntStateOf(startAt) }
    // Somebody waits for the answer.
    LaunchedEffect(phone.asked) { if (phone.asked != null) tab = 1 }
    Scaffold(bottomBar = {
        // Nothing beside the two buttons while something is being allowed.
        if (tab == 0 || phone.asked == null) NavigationBar {
            NavigationBarItem(tab == 0, { tab = 0 }, { Icon(painterResource(R.drawable.ic_key), null) }, label = { Text(stringResource(R.string.tab_items)) })
            NavigationBarItem(
                tab == 1, { tab = 1 }, { BadgedBox({ if (phone.asked != null) Badge() }) { Icon(painterResource(R.drawable.ic_mac), null) } },
                label = { Text(stringResource(R.string.tab_mac)) })
        }
    }) { inner ->
        val below = PaddingValues(bottom = inner.calculateBottomPadding())
        Box(Modifier.padding(below).consumeWindowInsets(below)) { if (tab == 0) VaultScreen(vault, scanSync, scanCode) else PhoneScreen(phone, scan, answer) }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun VaultScreen(model: VaultModel, scanSync: (Boolean) -> Unit, scanCode: () -> Unit) {
    val context = LocalContext.current
    val said = remember { SnackbarHostState() }
    var menu by remember { mutableStateOf(false) }
    var removing by remember { mutableStateOf(false) }
    val choose = rememberLauncherForActivityResult(OpenDocument()) { model.choose(it) }
    FileChoosers(model)
    val pick = { model.startChoosing(); choose.launch(arrayOf("*/*")) }
    val copied = stringResource(R.string.copied)
    LaunchedEffect(model.copies) { if (model.copies > 0) said.showSnackbar(copied) }
    val saved = stringResource(model.done)
    var allowing by remember(model.step) { mutableStateOf(false) }
    var listing by remember(model.step) { mutableStateOf(false) }
    LaunchedEffect(model.saves) { if (model.saves > 0) said.showSnackbar(saved) }
    // Not over the lock: the camera is another app, so the vault may have to be opened again after it.
    val sync = model.sync?.takeIf { model.connecting && model.backup == null && model.step in listOf(VaultModel.Step.Open, VaultModel.Step.Empty) }
    var backups by remember { mutableStateOf(false) }
    var byKey by remember { mutableStateOf(false) }
    val leave = { model.connecting = false; byKey = false; sync?.giveUp(); Unit }
    BackHandler(model.shown != null) { model.shown = null }
    // While the vault is locked it is out of sight, and what was typed waits.
    val e = model.editing?.takeIf { model.step == VaultModel.Step.Open && sync == null && model.backup == null }
    var discarding by remember(e) { mutableStateOf(false) }
    val giveUp = { if (e?.changed == true) discarding = true else model.dropEditing() }
    BackHandler(e != null) { giveUp() }
    BackHandler(sync != null) { if (!model.working) leave() }
    Scaffold(
        snackbarHost = { SnackbarHost(said) },
        topBar = {
            TopAppBar(
                { Text(if (sync != null) stringResource(R.string.sync_title) else if (e != null) stringResource(if (e.item == null) R.string.edit_new else R.string.edit_title) else model.shown?.name() ?: stringResource(R.string.tab_items), maxLines = 1, overflow = TextOverflow.Ellipsis) },
                navigationIcon = { if (sync != null) TextButton(leave, enabled = !model.working) { Text(stringResource(R.string.back)) } else if (e != null) TextButton(giveUp, enabled = !e.saving) { Text(stringResource(R.string.cancel)) } else if (model.shown != null) TextButton({ model.shown = null }) { Text(stringResource(R.string.back)) } },
                actions = {
                    val item = model.shown
                    if (e != null) TextButton(model::save, enabled = e.isComplete && !e.saving && !e.conflict && model.canEdit) { Text(stringResource(R.string.edit_save)) }
                    else if (sync == null && model.canEdit) {
                        if (item == null) TextButton(model::add) { Text(stringResource(R.string.edit_add)) }
                        else if (!item.damaged) TextButton({ model.edit(item) }) { Text(stringResource(R.string.edit_edit)) }
                    }
                    if (sync == null && e == null && item == null && model.step in listOf(VaultModel.Step.Open, VaultModel.Step.Locked)) {
                        TextButton({ menu = true }) { Text(stringResource(R.string.menu)) }
                        DropdownMenu(menu, { menu = false }) {
                            if (model.step == VaultModel.Step.Open) DropdownMenuItem({ Text(stringResource(R.string.lock)) }, { menu = false; model.lockHere() })
                            if (model.sync != null && model.step == VaultModel.Step.Open) DropdownMenuItem({ Text(stringResource(R.string.sync_title)) }, { menu = false; model.connecting = true })
                            if (model.step == VaultModel.Step.Open) DropdownMenuItem({ Text(stringResource(R.string.made_title)) }, { menu = false; listing = true })
                            if (model.step == VaultModel.Step.Open) DropdownMenuItem({ Text(stringResource(if (model.findsLeaks) R.string.leaks_off else R.string.leaks_on)) }, { menu = false; if (model.findsLeaks) model.findLeaks(false) else allowing = true })
                            // It would replace what is kept in step with the Mac.
                            if (model.sync?.isOn != true) DropdownMenuItem({ Text(stringResource(R.string.update)) }, { menu = false; pick() })
                            DropdownMenuItem({ Text(stringResource(R.string.autofill_on)) }, {
                                menu = false
                                if (context.getSystemService(AutofillManager::class.java)?.hasEnabledAutofillServices() != true)
                                    context.startActivity(Intent(Settings.ACTION_REQUEST_SET_AUTOFILL_SERVICE).setData(android.net.Uri.parse("package:" + context.packageName)))
                            })
                            DropdownMenuItem({ Text(stringResource(R.string.remove)) }, { menu = false; removing = true })
                        }
                    }
                })
        },
    ) { inner ->
        Box(Modifier.padding(inner).consumeWindowInsets(inner).imePadding().fillMaxSize()) {
            val b = model.backup
            when {
                b != null -> Bring(model, b)
                sync != null -> SyncPage(model, sync, byKey, scanSync)
                model.step == VaultModel.Step.Looking -> CircularProgressIndicator(Modifier.align(Alignment.Center))
                model.step == VaultModel.Step.Empty -> Page {
                    Title(stringResource(R.string.empty_title))
                    if (model.sync != null) {
                        Text(stringResource(R.string.sync_why))
                        Big(stringResource(R.string.sync_scan), true) { model.connecting = true }
                        OutlinedButton({ byKey = true; model.connecting = true }, Modifier.fillMaxWidth().heightIn(min = 52.dp)) { Text(stringResource(R.string.key_start)) }
                        if (!backups) TextButton({ backups = true }) { Text(stringResource(R.string.sync_or)) }
                    }
                    if (model.sync == null || backups) {
                        Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            Text(stringResource(R.string.empty_1))
                            Text(stringResource(R.string.empty_2))
                            Text(stringResource(R.string.empty_3))
                        }
                        if (model.sync == null) Big(stringResource(R.string.choose), true, pick)
                        else OutlinedButton(pick, Modifier.fillMaxWidth().heightIn(min = 52.dp)) { Text(stringResource(R.string.choose)) }
                    }
                    Problem(model.problem)
                    Quiet(stringResource(R.string.trial))
                }
                model.step == VaultModel.Step.Locked -> Locked(model)
                model.step == VaultModel.Step.Stuck -> Page {
                    Problem(model.problem)
                    OutlinedButton({ removing = true }) { Text(stringResource(R.string.remove)) }
                }
                e != null -> EditorPage(model, e, scanCode)
                else -> model.shown?.let { ItemPage(model, it) } ?: Items(model)
            }
        }
    }
    if (listing && model.step == VaultModel.Step.Open) MadeDialog(model) { listing = false }
    if (allowing) AlertDialog(
        onDismissRequest = { allowing = false },
        title = { Text(stringResource(R.string.leaks_title)) },
        text = { Text(stringResource(R.string.leaks_text)) },
        confirmButton = { TextButton({ allowing = false; model.findLeaks(true) }) { Text(stringResource(R.string.leaks_yes)) } },
        dismissButton = { TextButton({ allowing = false }) { Text(stringResource(R.string.cancel)) } },
    )
    if (discarding) AlertDialog(
        onDismissRequest = { discarding = false },
        title = { Text(stringResource(R.string.edit_discard_title)) },
        confirmButton = { TextButton({ discarding = false; model.dropEditing() }) { Text(stringResource(R.string.edit_discard), color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton({ discarding = false }) { Text(stringResource(R.string.edit_go_on)) } },
    )
    if (removing) AlertDialog(
        onDismissRequest = { removing = false },
        title = { Text(stringResource(R.string.remove_title)) },
        text = { Text(stringResource(R.string.remove_text)) },
        confirmButton = { TextButton({ removing = false; model.remove() }) { Text(stringResource(R.string.remove_yes), color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton({ removing = false }) { Text(stringResource(R.string.cancel)) } },
    )
}

@Composable
fun Page(inside: @Composable ColumnScope.() -> Unit) =
    Column(Modifier.verticalScroll(rememberScrollState()).padding(20.dp).widthIn(max = 560.dp), verticalArrangement = Arrangement.spacedBy(20.dp), content = inside)
@Composable
fun Title(text: String) = Text(text, Modifier.semantics { heading() }, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold)
@Composable
fun Quiet(text: String, more: Modifier = Modifier) = Text(text, more, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
@Composable
fun Big(text: String, ready: Boolean, act: () -> Unit) = Button(act, Modifier.fillMaxWidth().heightIn(min = 52.dp), enabled = ready) { Text(text) }
@Composable
fun Problem(text: Int?) {
    if (text != null) Text(stringResource(text), Modifier.semantics { liveRegion = LiveRegionMode.Polite }, color = MaterialTheme.colorScheme.error)
}

@Composable
fun Secret(label: String, text: TextFieldState, done: () -> Unit = {}) {
    var shown by remember { mutableStateOf(false) }
    OutlinedSecureTextField(
        text, Modifier.fillMaxWidth(), label = { Text(label) },
        textObfuscationMode = if (shown) TextObfuscationMode.Visible else TextObfuscationMode.Hidden,
        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false, imeAction = ImeAction.Done),
        onKeyboardAction = { if (text.text.isNotEmpty()) done() },
        trailingIcon = { TextButton({ shown = !shown }) { Text(stringResource(if (shown) R.string.hide else R.string.show)) } })
}

@Composable
private fun Locked(model: VaultModel) = Page {
    val context = LocalContext.current
    val password = remember { TextFieldState() }
    val open = { model.unlock(password.text.toString()); password.clearText() }
    Title(stringResource(R.string.locked_title))
    Secret(stringResource(R.string.locked_password), password, open)
    Problem(model.problem)
    Big(stringResource(R.string.open), password.text.isNotEmpty() && !model.working, open)
    if (model.hasLatch) OutlinedButton({ model.unlockByFace(context) }, Modifier.fillMaxWidth().heightIn(min = 52.dp), enabled = !model.working) { Text(stringResource(R.string.locked_face)) }
}

@Composable
private fun Bring(model: VaultModel, b: File) = Page {
    val password = remember { TextFieldState() }
    val new = remember { TextFieldState() }
    var same by remember { mutableStateOf(true) }
    BackHandler { if (!model.working) model.dropBackup() }
    Title(stringResource(R.string.bring_title))
    Secret(stringResource(R.string.bring_password), password)
    Row(Modifier.fillMaxWidth().toggleable(same, role = Role.Checkbox) { same = it }, verticalAlignment = Alignment.CenterVertically) {
        Checkbox(same, null, Modifier.padding(12.dp))
        Text(stringResource(R.string.bring_same))
    }
    if (!same) Secret(stringResource(R.string.bring_new), new)
    Quiet(stringResource(R.string.bring_days))
    Problem(model.problem)
    if (model.working) CircularProgressIndicator()
    Big(stringResource(R.string.bring), password.text.isNotEmpty() && (same || new.text.isNotEmpty()) && !model.working) {
        model.bring(b, password.text.toString(), (if (same) password else new).text.toString())
    }
    OutlinedButton({ model.dropBackup() }, Modifier.fillMaxWidth().heightIn(min = 52.dp), enabled = !model.working) { Text(stringResource(R.string.cancel)) }
    Quiet(stringResource(R.string.bring_copy))
}

@Composable
fun Item.name(): String = stringResource(R.string.damaged).takeIf { damaged } ?: title.visible.ifBlank { stringResource(R.string.no_name) }
@Composable
private fun Item.kindName() = kindName(kind)
@Composable
fun kindName(kind: Int) = stringResource(
    when (kind) {
        Item.LOGIN -> R.string.kind_login
        Item.TOKEN -> R.string.kind_token
        Item.SSH_KEY -> R.string.kind_ssh
        Item.CARD -> R.string.kind_card
        Item.ADDRESS -> R.string.kind_address
        else -> R.string.kind_note
    })

@Composable
private fun Heading(text: String) = Text(text, Modifier.padding(horizontal = 16.dp, vertical = 8.dp).semantics { heading() }, color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.titleSmall)

@Composable
private fun Items(model: VaultModel) = Column {
    var search by remember { mutableStateOf("") }
    val found = remember(model.items, model.filter, model.reviews, search) { model.items.filter { model.filter.lists(it, model.reviews[it.id]) }.found(search) }
    val first = if (model.filter == Filter.All && search.isBlank()) found.filter { it.shelf.favorite } else emptyList()
    OutlinedTextField(
        search, { search = it; model.touched() }, Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), singleLine = true,
        placeholder = { Text(stringResource(R.string.search)) }, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
    if (model.items.isNotEmpty()) FilterMenu(model)
    LazyColumn {
        if (first.isNotEmpty()) item { Heading(stringResource(R.string.filter_favorites)) }
        items(first + (found - first.toSet())) { i ->
            if (first.isNotEmpty() && i == found.find { !it.shelf.favorite }) Heading(stringResource(R.string.items_other))
            ListItem(
                Modifier.clickable { model.touched(); model.shown = i },
                supportingContent = { Text(i.user.visible.ifBlank { i.sites.firstOrNull()?.removePrefix("https://") ?: i.kindName() }, maxLines = 1, overflow = TextOverflow.Ellipsis) }) { Text(i.name(), maxLines = 1, overflow = TextOverflow.Ellipsis) }
        }
        item { Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) { if (found.isEmpty()) Text(stringResource(R.string.none)); Quiet(stringResource(R.string.trial)) } }
    }
}

@Composable
private fun ItemPage(model: VaultModel, item: Item) {
    val web = LocalUriHandler.current
    val until = remember { DateFormat.getDateInstance(DateFormat.MEDIUM) }
    if (item.damaged) return Page { Text(stringResource(R.string.damaged_text)); Problem(model.problem); Deleting(model, item) }
    Column(Modifier.verticalScroll(rememberScrollState())) {
        Problem(model.problem)
        ShelfLines(item, model.reviews[item.id])
        if (item.user.isNotEmpty()) Line(stringResource(KnownPart.user(item.kind)), { Text(item.user.visible) }) { TextButton({ model.put(item.user) }) { Text(stringResource(R.string.copy)) } }
        if (item.hasSecret) SecretLine(model, item, Part.secret, if (item.kind == Item.LOGIN || item.kind == Item.CARD) stringResource(KnownPart.secret(item.kind)) else item.kindName())
        if (item.hasCode) CodeLine(model, item)
        for (s in item.sites) {
            val safe = Regex("https?://[A-Za-z0-9.-]+(:[0-9]+)?([/?#][!-\\[\\]-~]*)?").matches(s)
            Line(stringResource(R.string.site), { Text(s.visible) }) { if (safe) TextButton({ web.openUri(s) }) { Text(stringResource(R.string.open)) } }
        }
        for (k in item.passkeys) Line(stringResource(R.string.passkey), { Text(k.visible) }) {}
        item.fields.forEachIndexed { i, name -> SecretLine(model, item, Part.field(i), KnownPart.of(item.kind, name)?.let { stringResource(it.label) } ?: name.visible.ifBlank { stringResource(R.string.extra) }) }
        if (item.hasNotes) SecretLine(model, item, Part.notes, stringResource(R.string.notes))
        FileLines(model, item)
        val before = item.shelf.earlier.size + item.shelf.replaced.size
        if (before > 0) {
            var open by remember(item.id) { mutableStateOf(false) }
            TextButton({ open = !open }, Modifier.padding(horizontal = 4.dp)) { Text(stringResource(if (open) R.string.earlier_hide else R.string.earlier_show, before)) }
            if (open) item.shelf.earlier.forEachIndexed { i, at -> SecretLine(model, item, Part.earlier(i), stringResource(R.string.earlier_until, until.format(Date(at * 1000)))) }
            if (open) item.shelf.replaced.forEachIndexed { i, r ->
                val name = when (r.what) {
                    Shelf.Replaced.USER -> stringResource(KnownPart.user(item.kind))
                    Shelf.Replaced.NOTES -> stringResource(R.string.notes)
                    else -> KnownPart.of(item.kind, r.name)?.let { stringResource(it.label) } ?: r.name.visible.ifBlank { stringResource(R.string.extra) }
                }
                SecretLine(model, item, Part.replaced(i), name + " · " + stringResource(R.string.earlier_until, until.format(Date(r.until * 1000))))
            }
        }
        if (item.shelf.trashed == null) model.sync?.let { s -> s.people?.let { SharingPart(model, s, it, item) } }
        Column(Modifier.padding(horizontal = 4.dp, vertical = 16.dp)) { ShelfButtons(model, item); Deleting(model, item) }
        if (item.shelf.created > 0) Quiet(stringResource(R.string.date_created, until.format(Date(item.shelf.created * 1000))), Modifier.padding(horizontal = 16.dp, vertical = 4.dp))
        if (item.shelf.changed > item.shelf.created) Quiet(stringResource(R.string.date_changed, until.format(Date(item.shelf.changed * 1000))), Modifier.padding(horizontal = 16.dp, vertical = 4.dp))
    }
}

@Composable
private fun Deleting(model: VaultModel, item: Item) {
    var asked by remember(item.id) { mutableStateOf(false) }
    if (!model.canEdit) return
    if (!item.damaged && item.shelf.trashed == null) return Column {
        TextButton({ model.trash(item) }) { Text(stringResource(R.string.trash_in), color = MaterialTheme.colorScheme.error) }
        Quiet(stringResource(R.string.trash_days, Shelf.DAYS_IN_TRASH), Modifier.padding(horizontal = 12.dp))
    }
    TextButton({ asked = true }) { Text(stringResource(R.string.edit_delete_item), color = MaterialTheme.colorScheme.error) }
    if (asked) AlertDialog(
        onDismissRequest = { asked = false },
        title = { Text(stringResource(R.string.edit_delete_title, item.name())) },
        text = { Text(stringResource(if (item.passkeys.isEmpty()) R.string.edit_delete_text else R.string.edit_delete_passkeys)) },
        confirmButton = { TextButton({ asked = false; model.delete(item) }) { Text(stringResource(R.string.edit_delete), color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton({ asked = false }) { Text(stringResource(R.string.cancel)) } },
    )
}

@Composable
internal fun Line(name: String, value: @Composable () -> Unit, actions: @Composable () -> Unit) {
    ListItem(overlineContent = { Text(name) }, trailingContent = { Row { actions() } }, content = value)
    HorizontalDivider()
}

@Composable
private fun SecretLine(model: VaultModel, item: Item, part: Part, name: String) {
    val scope = rememberCoroutineScope()
    var shown by remember(item) { mutableStateOf<String?>(null) }
    var large by remember(item) { mutableStateOf<String?>(null) }
    large?.let { LargeDialog(name, it) { large = null } }
    Line(name, {
        Column {
            Text(shown ?: "••••••••••", fontFamily = if (part == Part.notes) null else FontFamily.Monospace)
            if (part == Part.secret && item.kind != Item.SSH_KEY) TextButton({ model.touched(); scope.launch { large = model.reveal(item, part) } }, contentPadding = PaddingValues(0.dp)) { Text(stringResource(R.string.large)) }
        }
    }) {
        TextButton({ model.touched(); if (shown != null) shown = null else scope.launch { shown = model.reveal(item, part) } }) { Text(stringResource(if (shown == null) R.string.show else R.string.hide)) }
        TextButton({ scope.launch { model.reveal(item, part)?.let(model::put) } }) { Text(stringResource(R.string.copy)) }
    }
}

/** The code changes by itself while it is looked at. */
@Composable
private fun CodeLine(model: VaultModel, item: Item) {
    val scope = rememberCoroutineScope()
    var code by remember(item) { mutableStateOf<PhoneVault.Code?>(null) }
    LaunchedEffect(item) {
        while (true) {
            code = model.code(item) ?: break
            delay(1000)
        }
    }
    Line(stringResource(R.string.code), { Text(code?.let { it.code.chunked(3).joinToString(" ") + "   " + it.left }.orEmpty(), fontFamily = FontFamily.Monospace) }) {
        TextButton({ scope.launch { model.code(item)?.let { model.put(it.code) } } }) { Text(stringResource(R.string.copy)) }
    }
}
