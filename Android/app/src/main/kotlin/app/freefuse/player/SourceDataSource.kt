package app.freefuse.player

import android.net.Uri
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSourceException
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.common.PlaybackException
import android.content.Context
import app.freefuse.data.LibraryStore
import app.freefuse.model.PlayRequest
import app.freefuse.sources.Http
import app.freefuse.sources.SmbSource
import app.freefuse.sources.WebDavSource
import com.hierynomus.msdtyp.AccessMask
import com.hierynomus.mssmb2.SMB2CreateDisposition
import com.hierynomus.mssmb2.SMB2ShareAccess
import com.hierynomus.smbj.share.File
import kotlinx.coroutines.runBlocking
import java.net.URLDecoder
import java.util.EnumSet

/**
 * Picks how to read a [PlayRequest]: `smb-ff://` through smbj with random access, HTTP through OkHttp
 * (WebDAV sources reuse their client so Digest challenges are answered), anything else (file://) by the default source.
 */
@OptIn(UnstableApi::class)
fun dataSourceFactory(context: Context, req: PlayRequest, store: LibraryStore?): DataSource.Factory {
    val config = store?.let { s -> req.sourceId?.let { runBlocking { s.config(it) } } }
    val source = config?.let { store.factory.get(it) }
    if (req.url.startsWith("smb-ff://") && source is SmbSource) return DataSource.Factory { SmbDataSource(source) }
    val client = (source as? WebDavSource)?.client ?: Http.client
    val http = OkHttpDataSource.Factory(client).setDefaultRequestProperties(req.headers)
    return DefaultDataSource.Factory(context, http)
}

@OptIn(UnstableApi::class)
class SmbDataSource(private val smb: SmbSource) : BaseDataSource(true) {
    private var file: File? = null
    private var uri: Uri? = null
    private var position = 0L
    private var remaining = 0L
    private var opened = false

    override fun open(dataSpec: DataSpec): Long {
        uri = dataSpec.uri
        transferInitializing(dataSpec)
        val path = (dataSpec.uri.encodedPath ?: "/").split('/').filter { it.isNotEmpty() }
            .joinToString("/", prefix = "/") { URLDecoder.decode(it.replace("+", "%2B"), "UTF-8") }
        val f = try {
            smb.openShare().openFile(smb.smbPath(path), EnumSet.of(AccessMask.GENERIC_READ), null, SMB2ShareAccess.ALL, SMB2CreateDisposition.FILE_OPEN, null)
        } catch (e: Exception) {
            throw DataSourceException(e, PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED)
        }
        file = f
        val size = f.fileInformation.standardInformation.endOfFile
        if (dataSpec.position > size) throw DataSourceException(PlaybackException.ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE)
        position = dataSpec.position
        remaining = if (dataSpec.length != C.LENGTH_UNSET.toLong()) dataSpec.length else size - position
        opened = true
        transferStarted(dataSpec)
        return remaining
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        if (remaining == 0L) return C.RESULT_END_OF_INPUT
        val want = minOf(length.toLong(), remaining, 1L shl 20).toInt()
        val n = try { file!!.read(buffer, position, offset, want) } catch (e: Exception) {
            throw DataSourceException(e, PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED)
        }
        if (n <= 0) return C.RESULT_END_OF_INPUT
        position += n; remaining -= n
        bytesTransferred(n)
        return n
    }

    override fun getUri(): Uri? = uri

    override fun close() {
        runCatching { file?.close() }
        file = null; uri = null
        if (opened) { opened = false; transferEnded() }
    }
}

