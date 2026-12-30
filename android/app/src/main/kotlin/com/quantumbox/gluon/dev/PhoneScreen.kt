package com.quantumbox.gluon.dev

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.delay

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PhoneScreen(model: PhoneModel, scan: () -> Unit, answer: (Boolean, Question) -> Unit) {
    val context = LocalContext.current
    var leaving by remember { mutableStateOf(false) }
    MaterialTheme(if (isSystemInDarkTheme()) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context)) {
        Scaffold(
            topBar = { TopAppBar({ Text("Gluon Dev") }, actions = { if (model.isPaired && model.asked == null) TextButton({ leaving = true }) { Text(stringResource(R.string.unpair)) } }) },
            bottomBar = { model.asked?.let { Buttons(!model.working, { answer(false, it) }, { answer(true, it) }) } },
        ) { inner ->
            Column(
                Modifier.padding(inner).verticalScroll(rememberScrollState()).padding(20.dp).widthIn(max = 560.dp),
                verticalArrangement = Arrangement.spacedBy(20.dp),
            ) {
                val q = model.asked
                if (q != null) Asked(q) else if (model.isPaired) Waiting(model.canNotify) else Start(!model.working, scan)
                when (val t = model.told) {
                    Told.Nothing -> {}
                    is Told.Good -> Text(stringResource(t.text), Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                    is Told.Bad -> Text(stringResource(t.text), Modifier.semantics { liveRegion = LiveRegionMode.Polite }, color = MaterialTheme.colorScheme.error)
                }
            }
        }
        if (leaving) AlertDialog(
            onDismissRequest = { leaving = false },
            title = { Text(stringResource(R.string.unpair_title)) },
            text = { Text(stringResource(R.string.unpair_text)) },
            confirmButton = { TextButton({ leaving = false; model.unpair() }) { Text(stringResource(R.string.unpair_yes), color = MaterialTheme.colorScheme.error) } },
            dismissButton = { TextButton({ leaving = false }) { Text(stringResource(R.string.cancel)) } },
        )
    }
}

@Composable
private fun Title(text: String) = Text(text, Modifier.semantics { heading() }, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold)

@Composable
private fun Quiet(text: String) = Text(text, color = MaterialTheme.colorScheme.onSurfaceVariant)

@Composable
private fun Asked(q: Question) {
    var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
    LaunchedEffect(q) { while (true) { now = System.currentTimeMillis(); delay(500) } }
    val left = (q.until - now / 1000.0).toLong().coerceAtLeast(0)
    Quiet(stringResource(R.string.asked_from))
    Title(stringResource(R.string.asked_title))
    Surface(Modifier.fillMaxWidth(), shape = MaterialTheme.shapes.medium, color = MaterialTheme.colorScheme.surfaceContainerHigh) { Text(q.text, Modifier.padding(16.dp)) }
    Quiet(stringResource(R.string.asked_care))
    Quiet(stringResource(R.string.asked_left, left / 60, left % 60))
}

@Composable
private fun Waiting(canNotify: Boolean) {
    Title(stringResource(R.string.paired_title))
    Quiet(stringResource(R.string.paired_text))
    if (!canNotify) Text(stringResource(R.string.paired_no_push), color = MaterialTheme.colorScheme.error)
}

@Composable
private fun Start(ready: Boolean, scan: () -> Unit) {
    Title(stringResource(R.string.start_title))
    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(stringResource(R.string.start_1))
        Text(stringResource(R.string.start_2))
        Text(stringResource(R.string.start_3))
    }
    Button(scan, Modifier.fillMaxWidth().heightIn(min = 52.dp), enabled = ready) { Text(stringResource(R.string.scan)) }
}

@Composable
private fun Buttons(ready: Boolean, no: () -> Unit, yes: () -> Unit) = Surface(tonalElevation = 3.dp) {
    Row(Modifier.fillMaxWidth().navigationBarsPadding().padding(20.dp), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        OutlinedButton(no, Modifier.weight(1f).heightIn(min = 52.dp), enabled = ready) { Text(stringResource(R.string.decline)) }
        Button(yes, Modifier.weight(1f).heightIn(min = 52.dp), enabled = ready) { Text(stringResource(R.string.allow)) }
    }
}
