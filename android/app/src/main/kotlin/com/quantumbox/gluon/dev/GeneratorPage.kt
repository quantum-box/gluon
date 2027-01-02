package com.quantumbox.gluon.dev

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Checkbox
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Slider
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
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
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import java.security.SecureRandom
import kotlinx.coroutines.launch

/** Only for what takes nothing but digits. */
fun pin(length: Int): String = SecureRandom().let { random -> String(CharArray(length) { '0' + random.nextInt(10) }) }

/** Makes a password for anything, also where there is no item yet. Needs no open vault. */
@Composable
fun GeneratorPage(model: VaultModel, save: (String) -> Unit) = TabPage(R.string.tab_generator) {
    val scope = rememberCoroutineScope()
    // 0 for characters, 1 for words, 2 for digits.
    var form by remember { mutableIntStateOf(0) }
    var length by remember { mutableIntStateOf(20) }
    var digits by remember { mutableIntStateOf(6) }
    var symbols by remember { mutableStateOf(true) }
    var again by remember { mutableIntStateOf(0) }
    var text by remember { mutableStateOf("") }
    LaunchedEffect(form, length, digits, symbols, again) {
        model.touched()
        text = when (form) { 0 -> Editing.password(length, symbols); 1 -> model.words()?.joinToString("-").orEmpty(); else -> pin(digits) }
    }
    Page {
        Surface(Modifier.fillMaxWidth(), shape = MaterialTheme.shapes.medium, color = MaterialTheme.colorScheme.surfaceContainerHigh) {
            val spoken = text.characters().joinToString(" ")
            val (ofDigits, ofSymbols) = MaterialTheme.colorScheme.primary to MaterialTheme.colorScheme.tertiary
            SelectionContainer(Modifier.clearAndSetSemantics { contentDescription = spoken }) {
                Text(buildAnnotatedString {
                    for (c in text) if (c.isLetter()) append(c) else withStyle(SpanStyle(if (c.isDigit()) ofDigits else ofSymbols)) { append(c) }
                }, Modifier.fillMaxWidth().heightIn(min = 88.dp).padding(20.dp), fontFamily = FontFamily.Monospace, textAlign = TextAlign.Center, style = MaterialTheme.typography.headlineSmall)
            }
        }
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Big(stringResource(R.string.copy), text.isNotEmpty()) {
                model.put(text)
                val made = text
                // It may be used somewhere and never saved.
                scope.launch { model.keepMade(made, "") }
            }
            OutlinedButton({ again++ }, Modifier.fillMaxWidth().heightIn(min = 52.dp)) { Text(stringResource(R.string.make_again)) }
            if (model.canEdit) OutlinedButton({ save(text) }, Modifier.fillMaxWidth().heightIn(min = 52.dp), enabled = text.isNotEmpty()) { Text(stringResource(R.string.make_save)) }
        }
        Column {
            for ((i, name) in listOf(R.string.edit_characters, R.string.edit_words, R.string.make_digits).withIndex())
                Row(Modifier.fillMaxWidth().selectable(form == i, role = Role.RadioButton) { form = i }, verticalAlignment = Alignment.CenterVertically) {
                    RadioButton(form == i, null, Modifier.padding(12.dp))
                    Text(stringResource(name))
                }
        }
        if (form != 1) Column {
            Text(stringResource(R.string.edit_length, if (form == 0) length else digits))
            if (form == 0) Slider(length.toFloat(), { length = it.toInt() }, valueRange = 12f..40f)
            else Slider(digits.toFloat(), { digits = it.toInt() }, valueRange = 4f..12f)
        }
        if (form == 0) Row(Modifier.fillMaxWidth().toggleable(symbols, role = Role.Checkbox) { symbols = it }, verticalAlignment = Alignment.CenterVertically) {
            Checkbox(symbols, null, Modifier.padding(12.dp))
            Text(stringResource(R.string.edit_symbols))
        }
        Quiet(stringResource(when (form) { 0 -> R.string.make_why_characters; 1 -> R.string.make_why_words; else -> R.string.make_why_digits }))
    }
}
