package app.freefuse.data

import app.freefuse.sources.FileSource
import app.freefuse.sources.SourceEntry
import java.io.File
import java.security.MessageDigest

/** Small, disposable artwork cache. Paths are hashes; source credentials never enter the cache. */
class MetadataArtworkCache(private val directory: File) {
    suspend fun image(source: FileSource, entry: SourceEntry): String? {
        if ((entry.size ?: 0) > MAX_IMAGE) return null
        directory.mkdirs()
        val hash = MessageDigest.getInstance("SHA-256").digest("${source.config.id}:${entry.path}:${entry.size}:${entry.modified}".toByteArray())
            .joinToString("") { "%02x".format(it) }
        val target = File(directory, "$hash.img")
        if (target.exists()) { target.setLastModified(System.currentTimeMillis()); return target.toURI().toString() }
        val bytes = source.read(entry.path, MAX_IMAGE)
        val bounds = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
        android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        if (bounds.outWidth !in 1..16000 || bounds.outHeight !in 1..16000) return null
        directory.listFiles()?.filter { it.isFile }?.sortedBy { it.lastModified() }?.let { files ->
            var total = files.sumOf { it.length() }
            for (f in files) { if (total + bytes.size <= MAX_CACHE) break; val size = f.length(); if (f.delete()) total -= size }
        }
        val partial = File(directory, "$hash.part")
        try { partial.writeBytes(bytes); if (!partial.renameTo(target)) return null }
        finally { partial.delete() }
        return target.toURI().toString()
    }
    companion object { const val MAX_IMAGE = 8 shl 20; const val MAX_CACHE = 64 shl 20 }
}
