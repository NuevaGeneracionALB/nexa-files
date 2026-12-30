package io.github.nexafiles.nexa_files

import android.app.Activity
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.activity.result.contract.ActivityResultContracts
import androidx.fragment.app.FragmentActivity
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors

/** Figurinhas: grava em WebP no limite do WhatsApp e pede a ele que adicione o pacote. */
class StickerBridge(private val activity: FragmentActivity) : MethodChannel.MethodCallHandler {
    private val io = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var pending: MethodChannel.Result? = null

    private val adder = activity.registerForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        val result = pending ?: return@registerForActivityResult
        pending = null
        val error = it.data?.getStringExtra("validation_error")
        if (error != null) result.error("sticker", error, null) else result.success(it.resultCode == Activity.RESULT_OK)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "encode" -> {
                val png = requireNotNull(call.argument<ByteArray>("png"))
                io.execute {
                    val out = runCatching { webp(png) }
                    main.post { out.fold({ result.success(it) }, { result.error("sticker", it.message, null) }) }
                }
            }
            "add" -> add(requireNotNull(call.argument("id")), requireNotNull(call.argument("name")), result)
            else -> result.notImplemented()
        }
    }

    private fun webp(png: ByteArray): ByteArray {
        val bitmap = requireNotNull(BitmapFactory.decodeByteArray(png, 0, png.size)) { "imagem inválida" }
        @Suppress("DEPRECATION")
        val format =
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) Bitmap.CompressFormat.WEBP_LOSSY else Bitmap.CompressFormat.WEBP
        try {
            for (quality in 90 downTo 10 step 10) {
                val out = ByteArrayOutputStream()
                bitmap.compress(format, quality, out)
                if (out.size() in 1..LIMIT) return out.toByteArray()
            }
            error("a figurinha não coube em 100 KB")
        } finally {
            bitmap.recycle()
        }
    }

    private fun add(id: String, name: String, result: MethodChannel.Result) {
        val intent = Intent("com.whatsapp.intent.action.ENABLE_STICKER_PACK")
            .putExtra("sticker_pack_id", id)
            .putExtra("sticker_pack_authority", StickerProvider.authority(activity))
            .putExtra("sticker_pack_name", name)
        // Só o WhatsApp comum e o Business: outro app que declare a mesma ação não entra.
        val found = PACKAGES.filter { activity.packageManager.resolveActivity(Intent(intent).setPackage(it), 0) != null }
        if (found.isEmpty()) return result.error("no_whatsapp", null, null)
        val first = Intent(intent).setPackage(found.first())
        val open = if (found.size == 1) first else Intent.createChooser(first, null)
            .putExtra(Intent.EXTRA_INITIAL_INTENTS, arrayOf(Intent(intent).setPackage(found[1])))
        pending?.success(false)
        pending = result
        runCatching { adder.launch(open) }.onFailure {
            pending = null
            result.error("sticker", it.message, null)
        }
    }

    fun dispose() = io.shutdown()

    private companion object {
        const val LIMIT = 100 * 1024
        val PACKAGES = listOf("com.whatsapp", "com.whatsapp.w4b")
    }
}
