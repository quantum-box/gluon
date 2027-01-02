package com.quantumbox.gluon.dev

import android.provider.OpenableColumns
import android.text.format.Formatter
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts.CreateDocument
import androidx.activity.result.contract.ActivityResultContracts.OpenDocument
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp

/** One that belongs to an item. [size] is in bytes. Not [whole] while another device is still sending it. */
data class ItemFile(val id: Bytes, val name: String, val size: Long, val whole: Boolean) {
    /** What may have a place in a folder. */
    val safeName: String get() = name.visible.replace(Regex("[/\\\\:*?\"<>|]"), "-").let { if (it.startsWith(".") || it.isBlank()) "file$it" else it }

    companion object {
        /** As in the vault. */
        const val MOST = 10 shl 20
    }
}

/** The files of the item. To choose one, or a place for one, Android shows another app, and the vault locks meanwhile. */
@Composable
internal fun FileLines(model: VaultModel, item: Item) {
    val context = LocalContext.current
    var files by remember(item.id) { mutableStateOf(emptyList<ItemFile>()) }
    var deleting by remember(item.id) { mutableStateOf<ItemFile?>(null) }
    LaunchedEffect(item.id, model.looks) { files = model.files(item) }
    for (f in files) Line(stringResource(R.string.file), {
        Column {
            Text(f.name.visible)
            Quiet(if (f.whole) Formatter.formatShortFileSize(context, f.size) else stringResource(R.string.file_coming))
        }
    }) {
        if (f.whole) TextButton({ model.takeOut(item, f) }) { Text(stringResource(R.string.file_save)) }
        if (model.canChange(item)) TextButton({ deleting = f }) { Text(stringResource(R.string.edit_delete), color = MaterialTheme.colorScheme.error) }
    }
    if (model.canChange(item) && item.shelf.trashed == null) TextButton({ model.startAttaching(item) }, Modifier.padding(horizontal = 4.dp)) { Text(stringResource(R.string.file_add)) }
    deleting?.let { f ->
        AlertDialog(
            onDismissRequest = { deleting = null },
            title = { Text(stringResource(R.string.file_delete_title, f.name.visible)) },
            text = { Text(stringResource(R.string.file_delete_text)) },
            confirmButton = { TextButton({ deleting = null; model.removeFile(item, f) }) { Text(stringResource(R.string.edit_delete), color = MaterialTheme.colorScheme.error) } },
            dismissButton = { TextButton({ deleting = null }) { Text(stringResource(R.string.cancel)) } },
        )
    }
}

/** Stays while the vault is locked, unlike the page of the item, or nobody would be there for the answer. */
@Composable
internal fun FileChoosers(model: VaultModel) {
    val choose = rememberLauncherForActivityResult(OpenDocument()) { model.attach(it) }
    val save = rememberLauncherForActivityResult(CreateDocument("application/octet-stream")) { model.putOut(it) }
    LaunchedEffect(model.attaching) { if (model.attaching?.chosen == false) choose.launch(arrayOf("*/*")) }
    LaunchedEffect(model.takenOut) { model.takenOut?.let { save.launch(it) } }
}

/** What the other app calls it. */
internal fun nameOf(context: android.content.Context, file: android.net.Uri): String? = try {
    context.contentResolver.query(file, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null }
} catch (_: RuntimeException) { null } // another app answers, and may do so with any mistake of its own
