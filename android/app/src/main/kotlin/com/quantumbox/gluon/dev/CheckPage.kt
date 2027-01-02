package com.quantumbox.gluon.dev

import androidx.annotation.StringRes
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp

/** One thing that could be better, and the items it is about. */
data class Finding(@StringRes val name: Int, @StringRes val why: Int, val items: List<Item>)

/** What is worst comes first. An item may be there more than once. */
fun findings(items: List<Item>, reviews: Map<Bytes, Review>): List<Finding> {
    fun those(fits: (Item, Review?) -> Boolean) = items.filter { !it.damaged && !it.shelf.isAway && fits(it, reviews[it.id]) }
    return listOf(
        Finding(R.string.check_leaked, R.string.check_leaked_why, those { _, r -> r?.isLeaked == true }),
        Finding(R.string.check_same, R.string.check_same_why, those { _, r -> r != null && r.others > 0 }),
        Finding(R.string.check_weak, R.string.check_weak_why, those { _, r -> r?.isWeak == true }),
        Finding(R.string.check_open, R.string.check_open_why, those { i, _ -> i.hasOpenSite }),
        Finding(R.string.check_code, R.string.check_code_why, those { _, r -> r?.lacksCode == true }),
    ).filter { it.items.isNotEmpty() }
}

@Composable
fun CheckPage(model: VaultModel) = LazyColumn {
    val all = findings(model.items, model.reviews)
    if (all.isEmpty()) item { Page { Title(stringResource(R.string.check_none)) } }
    for (f in all) {
        item { Heading(stringResource(f.name) + " · ${f.items.size}"); Quiet(stringResource(f.why), Modifier.padding(horizontal = 16.dp)) }
        items(f.items) { ItemRow(model, it) }
    }
    if (!model.findsLeaks) item { Quiet(stringResource(R.string.check_no_leaks), Modifier.padding(16.dp)) }
}
