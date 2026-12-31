package com.quantumbox.gluon.dev

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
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
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import java.net.URI
import java.net.URISyntaxException
import java.text.Collator

/** How the owner keeps an item. Nobody it is shared with sees any of this. */
data class Shelf(
    val favorite: Boolean = false,
    /** Out of the way: still to be read here, but filled in nowhere. */
    val archived: Boolean = false,
    val tags: List<String> = emptyList(),
    /** Until when each earlier password was in use, in Unix seconds, the latest first. */
    val earlier: List<Long> = emptyList(),
)

/** What could be better about a password. Told by the vault, which says nothing else of it. */
data class Review(val isWeak: Boolean, /** How many other items have the same one. */ val others: Int)

/** Which items the list shows. As apple/Core/Filter.swift. */
sealed interface Filter {
    data object All : Filter
    data object Favorites : Filter
    data object Attention : Filter
    data object Archive : Filter
    data class Kind(val kind: Int) : Filter
    data class Tag(val tag: String) : Filter

    fun lists(i: Item, review: Review?) = if (this == Archive) i.shelf.archived else !i.shelf.archived && when (this) {
        All, Archive -> true
        Favorites -> i.shelf.favorite
        Attention -> i.needsAttention(review)
        is Kind -> i.kind == kind
        is Tag -> tag in i.shelf.tags
    }
}

/** A page of its own that sends what is typed without encryption. The phone itself is no such thing. */
val Item.hasOpenSite get() = kind == Item.LOGIN && hasSecret && sites.any { s ->
    val u = try { URI(s) } catch (_: URISyntaxException) { null }
    val host = u?.host?.lowercase()
    u?.scheme.equals("http", true) && host != null && host != "localhost" && !host.endsWith(".localhost") && host != "127.0.0.1" && host != "[::1]"
}
fun Item.needsAttention(review: Review?) = !shelf.archived && (review != null || hasOpenSite)

/** The tags in use, in the order of the alphabet. */
val List<Item>.tags get() = filter { !it.shelf.archived }.flatMap { it.shelf.tags }.distinct().sortedWith(Collator.getInstance())

/** What the vault takes: no line break or the like, and not too long. */
fun isTag(typed: String) = typed.isNotBlank() && typed.visible == typed && typed.codePointCount(0, typed.length) <= LONGEST_TAG
const val LONGEST_TAG = 60
const val MOST_TAGS = 32

@Composable
fun Filter.name(): String = when (this) {
    Filter.All -> stringResource(R.string.filter_all)
    Filter.Favorites -> stringResource(R.string.filter_favorites)
    Filter.Attention -> stringResource(R.string.filter_attention)
    Filter.Archive -> stringResource(R.string.filter_archive)
    is Filter.Kind -> kindName(kind)
    is Filter.Tag -> stringResource(R.string.filter_tag, tag.visible)
}

@Composable
fun FilterMenu(model: VaultModel) {
    var open by remember { mutableStateOf(false) }
    val live = model.items.filter { !it.shelf.archived }
    val kinds = listOf(Item.LOGIN, Item.CARD, Item.ADDRESS, Item.NOTE, Item.TOKEN, Item.SSH_KEY).filter { k -> live.any { it.kind == k } }.map { Filter.Kind(it) }
    val first = listOf(Filter.All, Filter.Favorites) + if (model.filter == Filter.Attention || live.any { it.needsAttention(model.reviews[it.id]) }) listOf(Filter.Attention) else emptyList()
    Column(Modifier.padding(horizontal = 8.dp)) {
        TextButton({ open = true }) { Text(stringResource(R.string.filter_shown, model.filter.name()), maxLines = 1, overflow = TextOverflow.Ellipsis) }
        DropdownMenu(open, { open = false }) {
            listOf(first, kinds, live.tags.map { Filter.Tag(it) }, listOf(Filter.Archive)).filter { it.isNotEmpty() }.forEachIndexed { i, group ->
                if (i > 0) HorizontalDivider()
                for (f in group) DropdownMenuItem({ Text(f.name()) }, { open = false; model.touched(); model.filter = f })
            }
        }
    }
}

/** What to do about the item, and where it is. */
@Composable
fun ShelfLines(item: Item, review: Review?) {
    val lines = listOfNotNull(
        if (item.shelf.tags.isEmpty()) null else stringResource(R.string.tags_of, item.shelf.tags.joinToString(", ") { it.visible }),
        if (item.shelf.archived) stringResource(R.string.archive_text) else null,
        if (!item.shelf.archived && review?.isWeak == true) stringResource(R.string.advice_weak) else null,
        if (!item.shelf.archived && review != null && review.others > 0) stringResource(R.string.advice_same, review.others) else null,
        if (!item.shelf.archived && item.hasOpenSite) stringResource(R.string.advice_open) else null)
    for (l in lines) Quiet(l, Modifier.padding(horizontal = 16.dp, vertical = 8.dp))
}

@Composable
fun ShelfButtons(model: VaultModel, item: Item) {
    if (!model.canEdit) return
    var tagging by remember(item.id) { mutableStateOf(false) }
    Column {
        TextButton({ model.arrange(item, item.shelf.copy(favorite = !item.shelf.favorite)) }) { Text(stringResource(if (item.shelf.favorite) R.string.favorite_remove else R.string.favorite_add)) }
        TextButton({ tagging = true }) { Text(stringResource(R.string.tags_choose)) }
        TextButton({ model.arrange(item, item.shelf.copy(archived = !item.shelf.archived)) }) { Text(stringResource(if (item.shelf.archived) R.string.archive_out else R.string.archive_in)) }
    }
    if (tagging) TagDialog(model, item) { tagging = false }
}

/** Chooses among the tags in use, or makes a new one. */
@Composable
private fun TagDialog(model: VaultModel, item: Item, close: () -> Unit) {
    var all by remember { mutableStateOf((model.items.tags + item.shelf.tags).distinct()) }
    var chosen by remember { mutableStateOf(item.shelf.tags) }
    var new by remember { mutableStateOf("") }
    val typed = new.trim()
    // With the one that was typed and not added yet.
    val result = if (isTag(typed)) (chosen + typed).distinct() else chosen
    AlertDialog(
        onDismissRequest = close,
        title = { Text(stringResource(R.string.tags)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                for (t in all) Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).toggleable(t in chosen, role = Role.Checkbox) { on -> model.touched(); chosen = if (on) chosen + t else chosen - t }, verticalAlignment = Alignment.CenterVertically) {
                    Checkbox(t in chosen, null, Modifier.padding(end = 12.dp))
                    Text(t.visible)
                }
                OutlinedTextField(
                    new, { model.touched(); new = it }, Modifier.fillMaxWidth(), singleLine = true, label = { Text(stringResource(R.string.tags_new)) }, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false),
                    trailingIcon = { TextButton({ all = (all + typed).distinct(); chosen = result; new = "" }, enabled = isTag(typed)) { Text(stringResource(R.string.edit_add)) } })
                if (typed.isNotEmpty() && !isTag(typed)) Quiet(stringResource(R.string.tags_long, LONGEST_TAG))
                if (result.size > MOST_TAGS) Quiet(stringResource(R.string.tags_many, MOST_TAGS))
            }
        },
        confirmButton = { TextButton({ close(); model.arrange(item, item.shelf.copy(tags = result)) }, enabled = (typed.isEmpty() || isTag(typed)) && result.size <= MOST_TAGS) { Text(stringResource(R.string.edit_save)) } },
        dismissButton = { TextButton(close) { Text(stringResource(R.string.cancel)) } },
    )
}
