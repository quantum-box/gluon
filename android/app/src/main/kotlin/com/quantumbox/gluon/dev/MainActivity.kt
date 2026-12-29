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
    private val permission = registerForActivityResult(RequestPermission()) { model.register(it) }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val example = if (BuildConfig.DEBUG) intent.getStringExtra("example") else null
        // What is asked is nobody else's business: not in the list of apps, a screenshot or a shared screen.
        if (example == null) window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        window.setHideOverlayWindows(true) // nothing drawn by another app over what is being allowed
        enableEdgeToEdge()
        if (example != null) model.show(example)
        setContent {
            PhoneScreen(model, ::scan) { yes, q -> model.answer(yes, q, this) }
            LaunchedEffect(model.isPaired) { if (example == null && model.isPaired) askToNotify() }
        }
        lifecycleScope.launch { repeatOnLifecycle(Lifecycle.State.RESUMED) { model.watch() } }
    }

    private fun askToNotify() {
        if (Build.VERSION.SDK_INT < 33 || checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) model.register(true)
        else permission.launch(Manifest.permission.POST_NOTIFICATIONS)
    }

    private fun scan() {
        val options = GmsBarcodeScannerOptions.Builder().setBarcodeFormats(Barcode.FORMAT_QR_CODE).enableAutoZoom().build()
        GmsBarcodeScanning.getClient(this, options).startScan()
            .addOnSuccessListener { model.pair(it.rawValue.orEmpty()) }
            .addOnFailureListener { model.tell(Told.Bad("読み取りを始められません。Google Play開発者サービスを新しくしてから、もう一度試してください")) }
    }
}
