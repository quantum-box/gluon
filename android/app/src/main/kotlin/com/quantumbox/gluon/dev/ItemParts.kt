package com.quantumbox.gluon.dev

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch

/** What stands for an item in its badge: the first letter or digit of its name, or null for the picture of its kind. */
val Item.letter: String? get() = if (damaged || kind != Item.LOGIN) null else title.visible.characters().firstOrNull { Character.isLetterOrDigit(it.codePointAt(0)) }?.uppercase()
/** The same for the same name each time, and as on the iPhone. */
fun hue(name: String): Float = (name.lowercase().codePoints().toArray().fold(5381u) { h, c -> h * 33u + c.toUInt() } % 12u).toInt() * 30f

/** Tells items apart at a glance. Drawn here: fetching the picture of a site would tell others what the owner has. */
@Composable
fun ItemBadge(item: Item) {
    val (letter, shape) = item.letter to RoundedCornerShape(10.dp)
    Box(Modifier.size(40.dp).background(if (letter != null) Color.hsv(hue(item.title.visible), 0.6f, 0.5f) else MaterialTheme.colorScheme.secondaryContainer, shape).clearAndSetSemantics {}, Alignment.Center) {
        if (letter != null) Text(letter, color = Color.White, fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
        else Icon(painterResource(when (item.kind) {
            Item.CARD -> R.drawable.ic_card
            Item.ADDRESS -> R.drawable.ic_place
            Item.NOTE -> R.drawable.ic_note
            Item.TOKEN -> R.drawable.ic_token
            else -> R.drawable.ic_key
        }), null, tint = MaterialTheme.colorScheme.onSecondaryContainer)
    }
}

/** An address that a browser may be sent to. */
val String.isLink get() = Regex("https?://[A-Za-z0-9.-]+(:[0-9]+)?([/?#][!-\\[\\]-~]*)?").matches(this)

/** What is done most often with an item, without opening it. */
@Composable
fun ItemActions(model: VaultModel, item: Item) = Box {
    val (web, scope) = LocalUriHandler.current to rememberCoroutineScope()
    var open by remember { mutableStateOf(false) }
    @Composable
    fun Act(name: String, act: () -> Unit) = DropdownMenuItem({ Text(name) }, { open = false; model.touched(); act() })
    IconButton({ model.touched(); open = true }) { Icon(painterResource(R.drawable.ic_more), stringResource(R.string.actions, item.name())) }
    DropdownMenu(open, { open = false }) {
        if (item.user.isNotEmpty()) Act(stringResource(R.string.copy_part, stringResource(KnownPart.user(item.kind)))) { model.put(item.user) }
        if (item.hasSecret) Act(stringResource(R.string.copy_part, item.secretName())) { scope.launch { model.reveal(item, Part.secret)?.let(model::put) } }
        if (item.hasCode) Act(stringResource(R.string.copy_part, stringResource(R.string.code))) { scope.launch { model.code(item)?.let { model.put(it.code) } } }
        item.sites.firstOrNull { it.isLink }?.let { s -> Act(stringResource(R.string.open_site)) { web.openUri(s) } }
        if (model.canEdit && item.shelf.trashed == null) {
            HorizontalDivider()
            Act(stringResource(if (item.shelf.favorite) R.string.favorite_remove else R.string.favorite_add)) { model.arrange(item, item.shelf.copy(favorite = !item.shelf.favorite)) }
            if (model.canChange(item)) Act(stringResource(R.string.edit_edit)) { model.edit(item) }
        }
    }
}
@Composable
fun Item.secretName() = if (kind == Item.LOGIN || kind == Item.CARD) stringResource(KnownPart.secret(kind)) else kindName(kind)
