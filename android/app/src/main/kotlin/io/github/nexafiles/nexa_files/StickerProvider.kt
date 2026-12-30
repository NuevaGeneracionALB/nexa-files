package io.github.nexafiles.nexa_files

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.content.UriMatcher
import android.content.res.AssetFileDescriptor
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import org.json.JSONObject
import java.io.File
import java.io.FileNotFoundException

/**
 * Entrega ao WhatsApp os pacotes de figurinhas criados aqui, no formato que ele define
 * (https://github.com/WhatsApp/stickers). Só leitura, e só para quem tem a permissão do WhatsApp (manifesto).
 */
class StickerProvider : ContentProvider() {
    private val authority by lazy { authority(context!!) }
    private val matcher by lazy {
        UriMatcher(UriMatcher.NO_MATCH).apply {
            addURI(authority, "metadata", ALL)
            addURI(authority, "metadata/*", ONE)
            addURI(authority, "stickers/*", STICKERS)
            addURI(authority, "stickers_asset/*/*", FILE)
        }
    }

    override fun onCreate() = true

    private fun packs(): List<JSONObject> {
        val index = File(root(context!!), "packs.json")
        if (!index.exists()) return emptyList()
        val list = JSONObject(index.readText()).getJSONArray("packs")
        return List(list.length()) { list.getJSONObject(it) }
    }

    private fun JSONObject.files() = getJSONArray("files").let { f -> List(f.length()) { f.getString(it) } }

    override fun query(uri: Uri, p: Array<String>?, s: String?, a: Array<String>?, o: String?): Cursor {
        val match = matcher.match(uri)
        val id = if (match == ALL) null else uri.pathSegments.getOrNull(1)
        val chosen = packs().filter { id == null || it.getString("id") == id }
        val out = when (match) {
            ALL, ONE -> MatrixCursor(PACK_COLUMNS).apply {
                for (k in chosen) {
                    addRow(
                        arrayOf<Any>(
                            k.getString("id"), k.getString("name"), "Nexa Files", TRAY, "", "", "", "", "", "",
                            k.getInt("version").toString(), 0, 0,
                        ),
                    )
                }
            }
            STICKERS -> MatrixCursor(STICKER_COLUMNS).apply {
                chosen.firstOrNull()?.files()?.forEach { addRow(arrayOf(it, "🙂", "")) }
            }
            else -> throw IllegalArgumentException("URI desconhecida: $uri")
        }
        out.setNotificationUri(context!!.contentResolver, uri)
        return out
    }

    override fun openAssetFile(uri: Uri, mode: String): AssetFileDescriptor {
        if (matcher.match(uri) != FILE || mode != "r") throw FileNotFoundException(uri.toString())
        val (_, id, name) = uri.pathSegments
        // Só o que está no índice: o nome vem de fora e não pode apontar para outra pasta.
        val pack = packs().firstOrNull { it.getString("id") == id } ?: throw FileNotFoundException(uri.toString())
        if (name != TRAY && name !in pack.files()) throw FileNotFoundException(uri.toString())
        val file = File(File(root(context!!), id), name)
        return AssetFileDescriptor(ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY), 0, file.length())
    }

    override fun getType(uri: Uri): String = when (matcher.match(uri)) {
        ALL -> "vnd.android.cursor.dir/vnd.$authority.metadata"
        ONE -> "vnd.android.cursor.item/vnd.$authority.metadata"
        STICKERS -> "vnd.android.cursor.dir/vnd.$authority.stickers"
        FILE -> if (uri.lastPathSegment == TRAY) "image/png" else "image/webp"
        else -> throw IllegalArgumentException("URI desconhecida: $uri")
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? = throw UnsupportedOperationException()
    override fun delete(uri: Uri, s: String?, a: Array<String>?): Int = throw UnsupportedOperationException()
    override fun update(uri: Uri, v: ContentValues?, s: String?, a: Array<String>?): Int =
        throw UnsupportedOperationException()

    companion object {
        private const val ALL = 1
        private const val ONE = 2
        private const val STICKERS = 3
        private const val FILE = 4
        private const val TRAY = "tray.png"
        private val PACK_COLUMNS = arrayOf(
            "sticker_pack_identifier", "sticker_pack_name", "sticker_pack_publisher", "sticker_pack_icon",
            "android_play_store_link", "ios_app_download_link", "sticker_pack_publisher_email",
            "sticker_pack_publisher_website", "sticker_pack_privacy_policy_website",
            "sticker_pack_license_agreement_website", "image_data_version", "whatsapp_will_not_cache_stickers",
            "animated_sticker_pack",
        )
        private val STICKER_COLUMNS = arrayOf("sticker_file_name", "sticker_emoji", "sticker_accessibility_text")

        fun authority(context: Context) = "${context.packageName}.stickers"

        /** A mesma pasta de getApplicationSupportDirectory(), onde o Dart grava. */
        fun root(context: Context) = File(context.filesDir, "stickers")
    }
}
