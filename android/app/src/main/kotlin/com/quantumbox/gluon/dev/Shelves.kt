package com.quantumbox.gluon.dev

import androidx.annotation.StringRes
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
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
    /** Since when it is in the trash, if it is. All times are Unix seconds, and 0 is one that nobody knows. */
    val trashed: Long? = null,
    /** The id of the [Space] that it is in. Empty is the one that everybody has. */
    val space: String = "",
    val created: Long = 0,
    val changed: Long = 0,
    /** What other parts said before, the latest first. */
    val replaced: List<Replaced> = emptyList(),
) {
    /** [name] is that of the field. */
    data class Replaced(val what: Int, val name: String, val hidden: Boolean, val until: Long) {
        companion object {
            const val USER = 1
            const val NOTES = 2
            const val FIELD = 3
        }
    }
    /** Filled in nowhere, and not among the others. */
    val isAway get() = archived || trashed != null

    companion object {
        /** As apple/Core: after that an item in the trash is gone. */
        const val DAYS_IN_TRASH = 30
        const val DAY = 86400L
    }
}

/** For how many more days the trash keeps it. */
fun Item.daysLeftInTrash(now: Long = System.currentTimeMillis() / 1000): Long? = shelf.trashed?.let { maxOf(1, (it + Shelf.DAYS_IN_TRASH * Shelf.DAY - now + Shelf.DAY - 1) / Shelf.DAY) }

/** One of the vaults that the owner sorts the items into, which is what the app calls it. On disk, and for the keys, they are all in one. */
data class Space(
    /** Stays the same when it gets another name. Empty is the one that everybody has. */
    val id: String = "",
    /** Empty if nobody gave it one. */
    val given: String = "",
) {
    val isFirst get() = id.isEmpty()
    /** It came from someone else, who may have ended that since. */
    val isTheirs get() = id.startsWith("@") && id.length == 33
}

/** A password that was made, and perhaps never saved. */
data class Made(val id: Bytes, val site: String, val at: Long)

enum class Order(@StringRes val label: Int) {
    Name(R.string.order_name), Created(R.string.order_created), Changed(R.string.order_changed);

    /** The latest first. Those without a date are last, and those that cannot be read after everything. */
    fun sorted(all: List<Item>): List<Item> = all.sortedWith(compareBy<Item> { it.damaged }.thenByDescending {
        when (this) { Name -> 0L; Created -> it.shelf.created; Changed -> it.shelf.changed }
    }.thenBy(Collator.getInstance()) { it.title })
}

/** What could be better about a password. Told by the vault, which says nothing else of it. */
data class Review(
    val isWeak: Boolean, /** How many other items have the same one. */ val others: Int,
    /** Its site takes one-time codes, and there is neither one nor a passkey here. */
    val lacksCode: Boolean = false,
    /** It is in a known leak. Only if the owner lets Gluon ask. */
    val isLeaked: Boolean = false,
) {
    /** A code is an offer, and nothing is wrong without it. */
    val needsAttention get() = isWeak || others > 0 || isLeaked
}

/** Which items the list shows. As apple/Core/Filter.swift. */
sealed interface Filter {
    data object All : Filter
    data object Favorites : Filter
    data object Attention : Filter
    data object Codes : Filter
    data object Archive : Filter
    data object Trash : Filter
    data class Kind(val kind: Int) : Filter
    data class Tag(val tag: String) : Filter
    data class In(val space: Space) : Filter

    fun lists(i: Item, review: Review?) = if (this == Trash) i.shelf.trashed != null else if (this == Archive) i.shelf.archived && i.shelf.trashed == null else !i.shelf.isAway && when (this) {
        All, Archive, Trash -> true
        Favorites -> i.shelf.favorite
        Attention -> i.needsAttention(review)
        Codes -> review?.lacksCode == true
        is Kind -> i.kind == kind
        is Tag -> tag in i.shelf.tags
        is In -> i.shelf.space == space.id
    }
}

/** A page of its own that sends what is typed without encryption. The phone itself is no such thing. */
val Item.hasOpenSite get() = kind == Item.LOGIN && hasSecret && sites.any { s ->
    val u = try { URI(s) } catch (_: URISyntaxException) { null }
    val host = u?.host?.lowercase()
    u?.scheme.equals("http", true) && host != null && host != "localhost" && !host.endsWith(".localhost") && host != "127.0.0.1" && host != "[::1]"
}
fun Item.needsAttention(review: Review?) = !shelf.isAway && (review?.needsAttention == true || hasOpenSite)

/** The tags in use, in the order of the alphabet. */
val List<Item>.tags get() = filter { !it.shelf.isAway }.flatMap { it.shelf.tags }.distinct().sortedWith(Collator.getInstance())

/** What the vault takes: no line break or the like, and not too long. */
fun isTag(typed: String) = typed.isNotBlank() && typed.visible == typed && typed.codePointCount(0, typed.length) <= LONGEST_TAG
const val LONGEST_TAG = 60
const val MOST_TAGS = 32

@Composable
fun Space.name(): String = given.visible.ifEmpty { stringResource(if (isFirst) R.string.space_first else R.string.space_nameless) }

@Composable
fun Filter.name(): String = when (this) {
    Filter.All -> stringResource(R.string.filter_all)
    Filter.Favorites -> stringResource(R.string.filter_favorites)
    Filter.Attention -> stringResource(R.string.filter_attention)
    Filter.Codes -> stringResource(R.string.filter_codes)
    Filter.Archive -> stringResource(R.string.filter_archive)
    Filter.Trash -> stringResource(R.string.filter_trash)
    is Filter.Kind -> kindName(kind)
    is Filter.Tag -> stringResource(R.string.filter_tag, tag.visible)
    is Filter.In -> stringResource(R.string.filter_space, space.name())
}

@Composable
fun FilterMenu(model: VaultModel) {
    var open by remember { mutableStateOf(false) }
    var naming by remember { mutableStateOf(false) }
    var renaming by remember { mutableStateOf<Space?>(null) }
    var dropping by remember { mutableStateOf<Space?>(null) }
    var sharing by remember { mutableStateOf<Space?>(null) }
    val live = model.items.filter { !it.shelf.isAway }
    val kinds = listOf(Item.LOGIN, Item.CARD, Item.ADDRESS, Item.NOTE, Item.TOKEN, Item.SSH_KEY).filter { k -> live.any { it.kind == k } }.map { Filter.Kind(it) }
    val first = listOf(Filter.All, Filter.Favorites) + if (model.filter == Filter.Attention || live.any { it.needsAttention(model.reviews[it.id]) }) listOf(Filter.Attention) else emptyList()
    val codes = if (model.filter == Filter.Codes || live.any { model.reviews[it.id]?.lacksCode == true }) listOf(Filter.Codes) else emptyList()
    Row(Modifier.padding(horizontal = 8.dp)) { Column(Modifier.weight(1f)) {
        TextButton({ open = true }) { Text(stringResource(R.string.filter_shown, model.filter.name()), maxLines = 1, overflow = TextOverflow.Ellipsis) }
        DropdownMenu(open, { open = false }) {
            listOf(first + codes, if (model.spaces.size > 1) model.spaces.map { Filter.In(it) } else emptyList(), kinds, live.tags.map { Filter.Tag(it) }, listOf(Filter.Archive, Filter.Trash)).filter { it.isNotEmpty() }.forEachIndexed { i, group ->
                if (i > 0) HorizontalDivider()
                for (f in group) DropdownMenuItem({ Text(f.name()) }, { open = false; model.touched(); model.filter = f })
            }
            if (model.canEdit) {
                HorizontalDivider()
                DropdownMenuItem({ Text(stringResource(R.string.space_new)) }, { open = false; model.touched(); naming = true })
                (model.filter as? Filter.In)?.space?.let { s ->
                    if (!s.isTheirs) DropdownMenuItem({ Text(stringResource(R.string.space_rename)) }, { open = false; model.touched(); renaming = s })
                    if (model.canShare(s)) DropdownMenuItem({ Text(stringResource(R.string.space_share)) }, { open = false; model.touched(); sharing = s })
                    if (model.canDrop(s)) DropdownMenuItem({ Text(stringResource(R.string.space_drop)) }, { open = false; model.touched(); dropping = s })
                }
            }
        }
    }
    Column {
        var sorting by remember { mutableStateOf(false) }
        TextButton({ sorting = true }) { Text(stringResource(R.string.order_shown, stringResource(model.order.label)), maxLines = 1) }
        DropdownMenu(sorting, { sorting = false }) {
            for (o in Order.entries) DropdownMenuItem({ Text(stringResource(o.label)) }, { sorting = false; model.touched(); model.sortBy(o) })
        }
    } }
    if (naming) SpaceNameDialog(model, null) { naming = false }
    renaming?.let { SpaceNameDialog(model, it) { renaming = null } }
    dropping?.let { DropSpaceDialog(model, it) { dropping = null } }
    sharing?.let { s -> model.sync?.let { ShareSpaceDialog(model, it, s) { sharing = null } } }
    if (model.filter == Filter.Trash && model.canEdit && model.items.any { it.shelf.trashed != null }) {
        var asked by remember { mutableStateOf(false) }
        TextButton({ asked = true }, Modifier.padding(horizontal = 8.dp)) { Text(stringResource(R.string.trash_empty), color = MaterialTheme.colorScheme.error) }
        if (asked) AlertDialog(
            onDismissRequest = { asked = false },
            title = { Text(stringResource(R.string.trash_empty_title)) },
            text = { Text(stringResource(R.string.trash_empty_text)) },
            confirmButton = { TextButton({ asked = false; model.emptyTrash() }) { Text(stringResource(R.string.edit_delete_item), color = MaterialTheme.colorScheme.error) } },
            dismissButton = { TextButton({ asked = false }) { Text(stringResource(R.string.cancel)) } },
        )
    }
}

/** What to do about the item, and where it is. */
@Composable
fun ShelfLines(item: Item, review: Review?, spaces: List<Space>) {
    val space = if (spaces.size > 1) spaces.find { it.id == item.shelf.space } else null
    val lines = listOfNotNull(
        if (space == null) null else stringResource(R.string.filter_space, space.name()),
        if (item.shelf.tags.isEmpty()) null else stringResource(R.string.tags_of, item.shelf.tags.joinToString(", ") { it.visible }),
        item.daysLeftInTrash()?.let { stringResource(R.string.trash_text, it) } ?: if (item.shelf.archived) stringResource(R.string.archive_text) else null,
        if (!item.shelf.isAway && review?.isLeaked == true) stringResource(R.string.advice_leaked) else null,
        if (!item.shelf.isAway && review?.isWeak == true) stringResource(R.string.advice_weak) else null,
        if (!item.shelf.isAway && review != null && review.others > 0) stringResource(R.string.advice_same, review.others) else null,
        if (!item.shelf.isAway && item.hasOpenSite) stringResource(R.string.advice_open) else null,
        if (!item.shelf.isAway && review?.lacksCode == true) stringResource(R.string.advice_code) else null)
    for (l in lines) Quiet(l, Modifier.padding(horizontal = 16.dp, vertical = 8.dp))
}

@Composable
fun ShelfButtons(model: VaultModel, item: Item) {
    if (!model.canEdit) return
    if (item.shelf.trashed != null) return if (model.canChange(item)) TextButton({ model.trash(item) }) { Text(stringResource(R.string.trash_out)) } else Unit
    var tagging by remember(item.id) { mutableStateOf(false) }
    var moving by remember(item.id) { mutableStateOf(false) }
    Column {
        TextButton({ model.arrange(item, item.shelf.copy(favorite = !item.shelf.favorite)) }) { Text(stringResource(if (item.shelf.favorite) R.string.favorite_remove else R.string.favorite_add)) }
        TextButton({ tagging = true }) { Text(stringResource(R.string.tags_choose)) }
        if (model.places(item).isNotEmpty()) TextButton({ moving = true }) { Text(stringResource(R.string.space_choose)) }
        TextButton({ model.arrange(item, item.shelf.copy(archived = !item.shelf.archived)) }) { Text(stringResource(if (item.shelf.archived) R.string.archive_out else R.string.archive_in)) }
        TextButton({ model.duplicate(item) }) { Text(stringResource(R.string.duplicate)) }
    }
    if (tagging) TagDialog(model, item) { tagging = false }
    if (moving) SpaceDialog(model, item) { moving = false }
}

/** Moves one item into another vault, which can also be a new one. */
@Composable
private fun SpaceDialog(model: VaultModel, item: Item, close: () -> Unit) {
    val all = model.places(item)
    val names = all.map { it.name() }
    var chosen by remember { mutableStateOf(item.shelf.space) }
    var new by remember { mutableStateOf("") }
    val typed = new.trim()
    // One that is there already is taken by its name.
    val there = if (typed.isEmpty()) chosen else names.indexOf(typed).let { if (it < 0) null else all[it].id }
    AlertDialog(
        onDismissRequest = close,
        title = { Text(stringResource(R.string.space)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                for ((s, name) in all.zip(names)) Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).selectable(s.id == chosen && typed.isEmpty(), role = Role.RadioButton) { model.touched(); chosen = s.id; new = "" }, verticalAlignment = Alignment.CenterVertically) {
                    RadioButton(s.id == chosen && typed.isEmpty(), null, Modifier.padding(end = 12.dp))
                    Text(name)
                }
                OutlinedTextField(new, { model.touched(); new = it }, Modifier.fillMaxWidth(), singleLine = true, label = { Text(stringResource(R.string.space_new)) }, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
                if (typed.isNotEmpty() && !isTag(typed)) Quiet(stringResource(R.string.space_long, LONGEST_TAG)) else if (there == null) Quiet(stringResource(R.string.space_update))
            }
        },
        confirmButton = { TextButton({ close(); model.move(item, there, typed) }, enabled = typed.isEmpty() || isTag(typed)) { Text(stringResource(R.string.space_move)) } },
        dismissButton = { TextButton(close) { Text(stringResource(R.string.cancel)) } },
    )
}

/** Makes a vault, or gives one another name. */
@Composable
private fun SpaceNameDialog(model: VaultModel, space: Space?, close: () -> Unit) {
    val before = space?.name().orEmpty()
    val others = model.spaces.filter { it.id != space?.id && !it.isTheirs }.map { it.name() }
    var new by remember { mutableStateOf(before) }
    val typed = new.trim()
    AlertDialog(
        onDismissRequest = close,
        title = { Text(stringResource(if (space == null) R.string.space_new else R.string.space_rename)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                OutlinedTextField(new, { model.touched(); new = it }, Modifier.fillMaxWidth(), singleLine = true, label = { Text(stringResource(R.string.space_name)) }, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
                if (typed in others) Quiet(stringResource(R.string.space_taken))
                if (typed.isNotEmpty() && !isTag(typed)) Quiet(stringResource(R.string.space_long, LONGEST_TAG))
                if (space == null) {
                    Quiet(stringResource(R.string.space_text))
                    Quiet(stringResource(R.string.space_update))
                }
            }
        },
        confirmButton = { TextButton({ close(); model.name(space, typed) }, enabled = isTag(typed) && typed !in others) { Text(stringResource(R.string.edit_save)) } },
        dismissButton = { TextButton(close) { Text(stringResource(R.string.cancel)) } },
    )
}

/** Nothing is lost when a vault goes, so the choice is only where its items go. */
@Composable
private fun DropSpaceDialog(model: VaultModel, space: Space, close: () -> Unit) {
    val empty = model.items.none { it.shelf.space == space.id }
    val first = (model.spaces.firstOrNull() ?: Space()).name()
    AlertDialog(
        onDismissRequest = close,
        title = { Text(stringResource(R.string.space_drop_title, space.name())) },
        text = { Text(stringResource(if (empty) R.string.space_empty else R.string.space_drop_text)) },
        confirmButton = {
            Column(horizontalAlignment = Alignment.End) {
                if (empty) TextButton({ close(); model.drop(space, space.isTheirs) }) { Text(stringResource(R.string.edit_delete_item), color = MaterialTheme.colorScheme.error) } else {
                    if (!space.isTheirs) TextButton({ close(); model.drop(space, false) }) { Text(stringResource(R.string.space_drop_keep, first)) }
                    TextButton({ close(); model.drop(space, true) }) { Text(stringResource(R.string.space_drop_trash), color = MaterialTheme.colorScheme.error) }
                }
                TextButton(close) { Text(stringResource(R.string.cancel)) }
            }
        },
    )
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
