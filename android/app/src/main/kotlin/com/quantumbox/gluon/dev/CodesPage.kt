package com.quantumbox.gluon.dev

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch

/** All one-time codes at once. A tap copies one. */
@Composable
fun CodesPage(model: VaultModel) = TabPage(R.string.tab_codes) {
    if (model.step != VaultModel.Step.Open) return@TabPage Closed(model)
    val all = model.items.filter { it.hasCode && !it.damaged && !it.shelf.isAway }
    if (all.isEmpty()) return@TabPage Page { Title(stringResource(R.string.codes_none)); Text(stringResource(R.string.codes_how)) }
    var search by remember { mutableStateOf("") }
    val found = all.found(search)
    Column {
        OutlinedTextField(
            search, { search = it; model.touched() }, Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), singleLine = true,
            placeholder = { Text(stringResource(R.string.search)) }, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
        LazyColumn {
            items(found, { it.id.b.contentToString() }) { CodeRow(model, it) }
            item { Quiet(stringResource(if (found.isEmpty()) R.string.none else R.string.codes_tap), Modifier.padding(16.dp)) }
        }
    }
}

@Composable
private fun CodeRow(model: VaultModel, item: Item) {
    val scope = rememberCoroutineScope()
    ListItem(
        Modifier.clickable { scope.launch { model.code(item)?.let { model.put(it.code) } } },
        leadingContent = { ItemBadge(item) },
        supportingContent = if (item.user.isBlank()) null else { { Text(item.user.visible, maxLines = 1, overflow = TextOverflow.Ellipsis) } },
        trailingContent = { CodeText(model, item) }) { Text(item.name(), maxLines = 1, overflow = TextOverflow.Ellipsis) }
}

/** The digits, and for how long they still work. They change by themselves while they are looked at. */
@Composable
fun CodeText(model: VaultModel, item: Item) {
    var code by remember(item) { mutableStateOf<PhoneVault.Code?>(null) }
    LaunchedEffect(item) { model.follow(item) { code = it } }
    code?.let {
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(it.code.chunked(3).joinToString(" "), color = MaterialTheme.colorScheme.onSurface, fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.titleLarge)
            Text("${it.left}", color = if (it.left <= 5) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant, fontFamily = FontFamily.Monospace)
        }
    }
}
