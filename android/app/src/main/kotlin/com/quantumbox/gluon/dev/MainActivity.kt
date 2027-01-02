package com.quantumbox.gluon.dev

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts.RequestPermission
import androidx.activity.viewModels
import androidx.compose.runtime.LaunchedEffect
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.codescanner.GmsBarcodeScannerOptions
import com.google.mlkit.vision.codescanner.GmsBarcodeScanning
import kotlinx.coroutines.launch

class MainActivity : ComponentActivity() {
    private val model: PhoneModel by viewModels()
    private val vault: VaultModel by viewModels()
    private val permission = registerForActivityResult(RequestPermission()) { model.register(it) }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val example = if (BuildConfig.DEBUG) intent.getStringExtra("example") else null
        // What is asked, and what is in the vault, is nobody else's business: not in the list of apps, a screenshot or a shared screen.
        if (example == null) window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        window.setHideOverlayWindows(true) // nothing drawn by another app over what is being allowed
        enableEdgeToEdge()
        vault.sync?.answering = model
        val items = example == null || vault.show(example)
        if (example != null && !items) model.show(example)
        val startAt = when (example) { "codes" -> Tab.Codes; "generator" -> Tab.Generator; "settings" -> Tab.Settings; else -> if (items) Tab.Items else Tab.Mac }
        setContent {
            RootScreen(vault, model, startAt, { scan({ model.pair(it) }) { model.tell(Told.Bad(R.string.told_no_scanner)) } }, { person -> scan({ if (person) vault.sync?.meet(it) else vault.sync?.join(it) }) { vault.sync?.fail(R.string.told_no_scanner) } }, { scan(vault::scanned) { vault.editing?.problem = R.string.told_no_scanner } }) { yes, q -> model.answer(yes, q, this) }
            LaunchedEffect(model.isPaired) { if (example == null && model.isPaired) askToNotify() }
        }
        lifecycleScope.launch { repeatOnLifecycle(Lifecycle.State.RESUMED) { model.watch() } }
        lifecycleScope.launch { repeatOnLifecycle(Lifecycle.State.RESUMED) { vault.watch() } }
    }

    // Not on resume: the question for the finger takes the screen for a moment too.
    override fun onStart() {
        super.onStart()
        vault.appear(this)
    }
    override fun onStop() {
        super.onStop()
        if (!isChangingConfigurations) vault.leave()
    }

    private fun askToNotify() {
        if (Build.VERSION.SDK_INT < 33 || checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) model.register(true)
        else permission.launch(Manifest.permission.POST_NOTIFICATIONS)
    }

    private fun scan(found: (String) -> Unit, failed: () -> Unit) {
        val options = GmsBarcodeScannerOptions.Builder().setBarcodeFormats(Barcode.FORMAT_QR_CODE).enableAutoZoom().build()
        GmsBarcodeScanning.getClient(this, options).startScan()
            .addOnSuccessListener { found(it.rawValue.orEmpty()) }
            .addOnFailureListener { failed() }
    }
}
