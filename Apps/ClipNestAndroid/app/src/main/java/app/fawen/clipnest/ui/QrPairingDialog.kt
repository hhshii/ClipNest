package app.fawen.clipnest.ui

import android.Manifest
import android.content.*
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.net.Uri
import android.provider.Settings
import android.util.Size
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts.*
import androidx.camera.core.*
import androidx.camera.core.resolutionselector.*
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.*
import androidx.compose.ui.graphics.*
import androidx.compose.ui.graphics.drawscope.*
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.*
import androidx.compose.ui.text.font.*
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.*
import androidx.core.content.ContextCompat
import androidx.core.graphics.createBitmap
import androidx.lifecycle.compose.LocalLifecycleOwner
import app.fawen.clipnest.system.ClipboardHelper
import com.google.zxing.*
import com.google.zxing.common.*
import com.google.zxing.qrcode.QRCodeWriter
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel
import kotlinx.coroutines.*
import java.util.concurrent.Executors
import java.util.concurrent.atomic.*

enum class QrPairingTab(val label: String) { SCAN("扫码配对"), SHOW("展示二维码") }

@Composable
fun QrPairingDialog(
    initialTab: QrPairingTab = QrPairingTab.SCAN, pairingUri: String, roomFingerprint: String,
    onScannedPayload: (String) -> Boolean, onCopyPairingUri: () -> Unit, onDismiss: () -> Unit
) {
    var selectedTab by remember { mutableStateOf(initialTab) }
    var scanHint by remember { mutableStateOf<String?>(null) }
    var lastErrorAtMs by remember { mutableLongStateOf(0L) }
    val haptic = LocalHapticFeedback.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    fun handleCandidateCode(raw: String) {
        if (onScannedPayload(raw)) { haptic.performHapticFeedback(HapticFeedbackType.LongPress); onDismiss() }
        else if (System.currentTimeMillis() - lastErrorAtMs > 1_500L) {
            lastErrorAtMs = System.currentTimeMillis()
            scanHint = "未识别为剪存配对二维码，请对准剪存设置中的配对码"
        }
    }

    val photoPicker = rememberLauncherForActivityResult(PickVisualMedia()) { uri ->
        if (uri == null) return@rememberLauncherForActivityResult
        scope.launch {
            val decoded = withContext(Dispatchers.IO) { decodeQrFromImageUri(context, uri) }
            if (decoded != null) handleCandidateCode(decoded) else scanHint = "所选图片中未识别到二维码"
        }
    }

    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(shape = RoundedCornerShape(24.dp), color = MaterialTheme.colorScheme.surface, tonalElevation = 6.dp, modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp)) {
            Column(Modifier.fillMaxWidth().padding(18.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Icon(if (selectedTab == QrPairingTab.SCAN) Icons.Outlined.QrCodeScanner else Icons.Outlined.QrCode2, null, tint = MaterialTheme.colorScheme.primary)
                        Text("二维码配对", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                    }
                    IconButton(onClick = onDismiss) { Icon(Icons.Outlined.Close, "关闭") }
                }
                SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
                    QrPairingTab.entries.forEachIndexed { idx, tab ->
                        SegmentedButton(selectedTab == tab, { selectedTab = tab; scanHint = null }, SegmentedButtonDefaults.itemShape(idx, QrPairingTab.entries.size)) { Text(tab.label) }
                    }
                }
                when (selectedTab) {
                    QrPairingTab.SCAN -> QrScanTabContent(scanHint, ::handleCandidateCode) { photoPicker.launch(PickVisualMediaRequest(PickVisualMedia.ImageOnly)) }
                    QrPairingTab.SHOW -> QrShowTabContent(pairingUri, roomFingerprint, onCopyPairingUri)
                }
            }
        }
    }
}

@Composable
private fun QrScanTabContent(scanHint: String?, onCodeDetected: (String) -> Unit, onPickFromGallery: () -> Unit) {
    val context = LocalContext.current
    var hasPermission by remember { mutableStateOf(ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) }
    var requested by remember { mutableStateOf(false) }
    val launcher = rememberLauncherForActivityResult(RequestPermission()) { hasPermission = it; requested = true }
    LaunchedEffect(Unit) { if (!hasPermission && !requested) { requested = true; launcher.launch(Manifest.permission.CAMERA) } }

    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
        if (hasPermission) {
            Box(Modifier.fillMaxWidth().aspectRatio(1f).clip(RoundedCornerShape(18.dp)).background(Color.Black)) {
                CameraQrScannerView(Modifier.fillMaxSize(), onCodeDetected)
                ScannerViewfinderOverlay(Modifier.fillMaxSize())
            }
            Text(
                scanHint ?: "将 Mac 或 iPhone 上的剪存配对二维码置于框内，自动导入密钥与中继地址",
                style = MaterialTheme.typography.bodySmall, textAlign = TextAlign.Center,
                color = if (scanHint != null) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant
            )
        } else {
            PillSurface(MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.5f), radius = 18.dp, modifier = Modifier.fillMaxWidth().padding(vertical = 8.dp)) {
                Column(Modifier.padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    Icon(Icons.Outlined.CameraAlt, null, tint = MaterialTheme.colorScheme.primary, modifier = Modifier.size(40.dp))
                    Text("需要相机权限以扫描配对二维码", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                    Text("仅在本地识别剪存配对二维码，不上传任何画面。", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center)
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Button(onClick = { launcher.launch(Manifest.permission.CAMERA) }) { Text("授权相机") }
                        OutlinedButton(onClick = { context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null))) }) { Text("系统设置") }
                    }
                }
            }
        }
        OutlinedButton(onClick = onPickFromGallery, modifier = Modifier.fillMaxWidth()) { IconLabel(Icons.Outlined.PhotoLibrary, "从相册选择二维码截图", 18.dp) }
    }
}

@Composable
private fun QrShowTabContent(pairingUri: String, roomFingerprint: String, onCopyPairingUri: () -> Unit) {
    val qrBitmap = remember(pairingUri) { renderQrBitmap(pairingUri, 640) }
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
        PillSurface(Color.White, borderColor = MaterialTheme.colorScheme.outlineVariant, radius = 20.dp) {
            Box(Modifier.size(240.dp).padding(14.dp), contentAlignment = Alignment.Center) {
                if (qrBitmap != null) Image(qrBitmap.asImageBitmap(), "剪存设备配对二维码", contentScale = ContentScale.Fit, modifier = Modifier.fillMaxSize())
                else Text("二维码生成失败", color = Color.DarkGray)
            }
        }
        Text("房间指纹 #$roomFingerprint", style = MaterialTheme.typography.titleSmall, fontFamily = FontFamily.Monospace, fontWeight = FontWeight.Bold)
        Text("用其他设备的剪存扫码即可加入同一加密房间（含中继配置）。切勿公开分享此二维码。", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center)
        FilledTonalButton(onClick = onCopyPairingUri, modifier = Modifier.fillMaxWidth()) { IconLabel(Icons.Outlined.ContentCopy, "复制配对链接") }
    }
}

@Composable
private fun CameraQrScannerView(modifier: Modifier = Modifier, onQrCodeScanned: (String) -> Unit) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val previewView = remember {
        PreviewView(context).apply { scaleType = PreviewView.ScaleType.FILL_CENTER; implementationMode = PreviewView.ImplementationMode.COMPATIBLE }
    }
    val executor = remember { Executors.newSingleThreadExecutor { Thread(it, "clipnest-qr-analyzer").apply { isDaemon = true } } }
    val delivered = remember { AtomicBoolean(false) }

    DisposableEffect(lifecycleOwner) {
        val providerFuture = ProcessCameraProvider.getInstance(context)
        val mainExecutor = ContextCompat.getMainExecutor(context)
        var boundProvider: ProcessCameraProvider? = null
        providerFuture.addListener({
            val cameraProvider = runCatching { providerFuture.get() }.getOrNull() ?: return@addListener
            boundProvider = cameraProvider
            val preview = Preview.Builder().build().also { it.surfaceProvider = previewView.surfaceProvider }
            val resolution = ResolutionSelector.Builder()
                .setResolutionStrategy(ResolutionStrategy(Size(1280, 720), ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER)).build()
            val analysis = ImageAnalysis.Builder().setResolutionSelector(resolution)
                .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST).build()
            val decoder = QrFrameDecoder()
            val lastRejectedAt = AtomicLong(0L)
            analysis.setAnalyzer(executor) { imageProxy ->
                try {
                    if (delivered.get()) return@setAnalyzer
                    val decoded = decoder.decode(imageProxy) ?: return@setAnalyzer
                    if (System.currentTimeMillis() - lastRejectedAt.get() > 600L) {
                        mainExecutor.execute { if (!delivered.get()) { onQrCodeScanned(decoded); lastRejectedAt.set(System.currentTimeMillis()) } }
                    }
                } finally { imageProxy.close() }
            }
            runCatching { cameraProvider.unbindAll(); cameraProvider.bindToLifecycle(lifecycleOwner, CameraSelector.DEFAULT_BACK_CAMERA, preview, analysis) }
        }, mainExecutor)
        onDispose { delivered.set(true); runCatching { boundProvider?.unbindAll() }; executor.shutdownNow() }
    }
    AndroidView(factory = { previewView }, modifier = modifier)
}

@Composable
private fun ScannerViewfinderOverlay(modifier: Modifier = Modifier) {
    val accent = MaterialTheme.colorScheme.primary
    Canvas(modifier) {
        val box = size.minDimension * 0.68f
        val left = (size.width - box) / 2f; val top = (size.height - box) / 2f
        val right = left + box; val bottom = top + box
        val radius = CornerRadius(24.dp.toPx())
        clipPath(Path().apply { addRoundRect(RoundRect(Rect(left, top, right, bottom), radius)) }, ClipOp.Difference) { drawRect(Color.Black.copy(alpha = 0.45f)) }
        val strokeWidth = 3.5.dp.toPx(); val arm = 26.dp.toPx()
        for ((x, y, dx, dy) in listOf(arrayOf(left, top, 1f, 1f), arrayOf(right, top, -1f, 1f), arrayOf(left, bottom, 1f, -1f), arrayOf(right, bottom, -1f, -1f))) {
            drawLine(accent, Offset(x, y + dy * arm), Offset(x, y), strokeWidth, StrokeCap.Round)
            drawLine(accent, Offset(x, y), Offset(x + dx * arm, y), strokeWidth, StrokeCap.Round)
        }
        drawRoundRect(Color.White.copy(alpha = 0.35f), Offset(left, top), androidx.compose.ui.geometry.Size(box, box), radius, Stroke(strokeWidth, cap = StrokeCap.Round))
    }
}

private val QR_DECODE_HINTS = mapOf(DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE), DecodeHintType.TRY_HARDER to true, DecodeHintType.CHARACTER_SET to "UTF-8")
private fun newQrReader() = MultiFormatReader().apply { setHints(QR_DECODE_HINTS) }

private fun MultiFormatReader.decodeWithFallback(source: LuminanceSource, globalFirst: Boolean = false): String? {
    val bins = if (globalFirst) arrayOf(GlobalHistogramBinarizer(source), HybridBinarizer(source)) else arrayOf(HybridBinarizer(source), GlobalHistogramBinarizer(source))
    for (bin in bins) {
        val text = runCatching { decodeWithState(BinaryBitmap(bin)).text }.getOrNull()
        reset()
        if (!text.isNullOrBlank()) return text
    }
    return null
}

private class QrFrameDecoder {
    private val reader = newQrReader()
    private var yPlane = ByteArray(0)
    private var rowBuffer = ByteArray(0)
    private var frameCounter = 0

    fun decode(image: ImageProxy): String? {
        val plane = image.planes.firstOrNull() ?: return null
        val w = image.width; val h = image.height; val rowStride = plane.rowStride; val pixelStride = plane.pixelStride
        val buffer = plane.buffer.apply { rewind() }
        if (yPlane.size < w * h) yPlane = ByteArray(w * h)
        if (pixelStride == 1 && rowStride == w) {
            buffer.get(yPlane, 0, w * h)
        } else {
            if (rowBuffer.size < rowStride) rowBuffer = ByteArray(rowStride)
            for (row in 0 until h) {
                val toRead = minOf(rowStride, buffer.remaining()).takeIf { it > 0 } ?: break
                buffer.get(rowBuffer, 0, toRead)
                val dest = row * w
                if (pixelStride == 1) System.arraycopy(rowBuffer, 0, yPlane, dest, minOf(w, toRead))
                else for (col in 0 until w) { val s = col * pixelStride; if (s < toRead) yPlane[dest + col] = rowBuffer[s] }
            }
        }
        return reader.decodeWithFallback(PlanarYUVLuminanceSource(yPlane, w, h, 0, 0, w, h, false), (frameCounter++ % 3) == 2)
    }
}

private fun decodeQrFromImageUri(context: Context, uri: Uri): String? {
    val bytes = context.contentResolver.openInputStream(uri)?.use { it.readBytes() } ?: return null
    val bitmap = ClipboardHelper.decodeSampledBitmap(bytes, 1600) ?: return null
    return try {
        val pixels = IntArray(bitmap.width * bitmap.height)
        bitmap.getPixels(pixels, 0, bitmap.width, 0, 0, bitmap.width, bitmap.height)
        newQrReader().decodeWithFallback(RGBLuminanceSource(bitmap.width, bitmap.height, pixels))
    } finally { bitmap.recycle() }
}

internal fun renderQrBitmap(content: String, sizePx: Int = 640): Bitmap? {
    if (content.isBlank() || sizePx <= 0) return null
    return runCatching {
        val hints = mapOf(EncodeHintType.CHARACTER_SET to "UTF-8", EncodeHintType.ERROR_CORRECTION to ErrorCorrectionLevel.M, EncodeHintType.MARGIN to 2)
        val matrix = QRCodeWriter().encode(content, BarcodeFormat.QR_CODE, sizePx, sizePx, hints)
        val w = matrix.width; val h = matrix.height
        val pixels = IntArray(w * h) { i -> if (matrix.get(i % w, i / w)) android.graphics.Color.BLACK else android.graphics.Color.WHITE }
        createBitmap(w, h).apply { setPixels(pixels, 0, w, 0, 0, w, h) }
    }.getOrNull()
}
