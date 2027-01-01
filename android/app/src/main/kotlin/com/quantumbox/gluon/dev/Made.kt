package com.quantumbox.gluon.dev

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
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
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import java.text.DateFormat
import java.util.Date
import kotlinx.coroutines.launch

/** What a person sees as one character each. */
fun String.characters(): List<String> = codePoints().toArray().map { String(Character.toChars(it)) }

/** One value in letters that can be read from afar, each with its number. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
fun LargeDialog(name: String, text: String, close: () -> Unit) = AlertDialog(
    onDismissRequest = close,
    title = { Text(name) },
    text = {
        val spoken = text.characters().joinToString(" ")
        FlowRow(Modifier.verticalScroll(rememberScrollState()).clearAndSetSemantics { contentDescription = spoken }, Arrangement.spacedBy(4.dp), Arrangement.spacedBy(12.dp)) {
            text.characters().forEachIndexed { i, c ->
                Column(Modifier.widthIn(min = 32.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                    val first = c.codePointAt(0)
                    Text(
                        if (Character.isWhitespace(first)) "␣" else c, fontSize = 32.sp, fontFamily = FontFamily.Monospace,
                        color = if (Character.isDigit(first)) MaterialTheme.colorScheme.primary else if (Character.isLetter(first)) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.tertiary)
                    Text("${i + 1}", color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.labelSmall)
                }
            }
        }
    },
    confirmButton = { TextButton(close) { Text(stringResource(R.string.close)) } },
)

/** The passwords that were made lately, for one that was used somewhere and never saved. */
@Composable
fun MadeDialog(model: VaultModel, close: () -> Unit) {
    val scope = rememberCoroutineScope()
    val day = remember { DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT) }
    var all by remember { mutableStateOf<List<Made>?>(null) }
    var shown by remember { mutableStateOf<kotlin.Pair<Bytes, String>?>(null) }
    LaunchedEffect(Unit) { all = model.made() }
    AlertDialog(
        onDismissRequest = close,
        title = { Text(stringResource(R.string.made_title)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), Arrangement.spacedBy(12.dp)) {
                for (m in all.orEmpty()) Column {
                    val text = shown?.takeIf { it.first == m.id }?.second
                    Quiet(day.format(Date(m.at * 1000)) + if (m.site.isBlank()) "" else " · " + m.site.visible)
                    Text(text ?: "••••••••••", fontFamily = FontFamily.Monospace)
                    Row {
                        TextButton({ if (text != null) shown = null else scope.launch { model.reveal(m)?.let { shown = m.id to it } } }) { Text(stringResource(if (text == null) R.string.show else R.string.hide)) }
                        TextButton({ scope.launch { model.reveal(m)?.let(model::put) } }) { Text(stringResource(R.string.copy)) }
                    }
                }
                if (all != null) Quiet(stringResource(if (all!!.isEmpty()) R.string.made_none else R.string.made_days))
            }
        },
        confirmButton = { TextButton(close) { Text(stringResource(R.string.close)) } },
    )
}
