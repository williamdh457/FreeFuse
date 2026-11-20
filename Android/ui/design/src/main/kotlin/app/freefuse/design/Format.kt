package app.freefuse.design

import java.util.Locale

/** Same output as formatTime in Components.swift: "1:02:03" / "2:03". */
fun formatTime(seconds: Double): String {
    if (!seconds.isFinite() || seconds < 0) return "--:--"
    val s = seconds.toLong()
    val h = s / 3600; val m = (s % 3600) / 60; val sec = s % 60
    return if (h > 0) String.format(Locale.ROOT, "%d:%02d:%02d", h, m, sec) else String.format(Locale.ROOT, "%d:%02d", m, sec)
}

fun formatRuntime(minutes: Int?): String? {
    val m = minutes?.takeIf { it > 0 } ?: return null
    return if (m >= 60) "${m / 60} 小时 ${m % 60} 分钟" else "$m 分钟"
}

fun formatBytes(bytes: Long?): String {
    val b = bytes ?: return ""
    val units = listOf("字节", "KB", "MB", "GB", "TB")
    var v = b.toDouble(); var i = 0
    while (v >= 1000 && i < units.lastIndex) { v /= 1000; i++ }
    return if (i == 0) "$b 字节" else String.format(Locale.ROOT, "%.1f %s", v, units[i])
}

/** "剩余 42 分钟" style remaining label for resume buttons. */
fun formatRemaining(positionSeconds: Double?, progress: Double?): String? {
    val pos = positionSeconds ?: return null
    val p = progress?.takeIf { it > 0.0 } ?: return null
    val total = pos / p
    val left = ((total - pos) / 60).toInt()
    return if (left > 0) "剩余 $left 分钟" else null
}
