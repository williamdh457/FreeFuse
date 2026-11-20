package app.freefuse.sources

import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Callback
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.io.IOException
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resumeWithException

/** Shared client: bounded timeouts, no global proxy changes (respects the system's settings). */
object Http {
    val client: OkHttpClient by lazy {
        OkHttpClient.Builder()
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(30, TimeUnit.SECONDS)
            .retryOnConnectionFailure(true)
            .build()
    }
}

/** Cancellable await: cancelling the coroutine cancels the HTTP call. */
suspend fun Call.await(): Response = suspendCancellableCoroutine { cont ->
    enqueue(object : Callback {
        override fun onResponse(call: Call, response: Response) = cont.resume(response) { response.close() }
        override fun onFailure(call: Call, e: IOException) { if (!cont.isCancelled) cont.resumeWithException(SourceError.Unreachable(e.message ?: e.javaClass.simpleName, e)) }
    })
    cont.invokeOnCancellation { runCatching { cancel() } }
}

suspend fun OkHttpClient.send(req: Request): Response = newCall(req).await()

/** Reads at most [max] bytes of the body; larger bodies are rejected rather than buffered. */
fun Response.bytesCapped(max: Int): ByteArray {
    val body = body ?: return ByteArray(0)
    val len = body.contentLength()
    if (len > max) throw SourceError.Invalid("响应过大（$len 字节）")
    val src = body.source()
    src.request(max.toLong() + 1)
    if (src.buffer.size > max) throw SourceError.Invalid("响应过大")
    return src.readByteArray()
}

fun Response.checkOk(): Response {
    if (code == 401 || code == 403) { close(); throw SourceError.AuthenticationFailed() }
    if (code == 404) { close(); throw SourceError.NotFound(request.url.encodedPath) }
    if (!isSuccessful && code != 207) { close(); throw SourceError.Http(code, request.url.redact()) }
    return this
}

/** URL without query (tokens) for error messages and logs. */
fun okhttp3.HttpUrl.redact(): String = newBuilder().query(null).build().toString()
