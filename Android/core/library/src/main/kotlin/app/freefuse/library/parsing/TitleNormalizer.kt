package app.freefuse.library.parsing

import java.text.Normalizer

/** Port of MediaLibrary.TitleNormalizer. */
object TitleNormalizer {
    private val marks = Regex("\\p{Mn}+")

    /** Lowercased, accent/width-folded, punctuation-free key. `"The Matrix" (1999)` → `"the matrix|1999"`. */
    fun matchKey(title: String, year: Int?): String {
        val widthFolded = Normalizer.normalize(title, Normalizer.Form.NFKC)
        val folded = marks.replace(Normalizer.normalize(widthFolded, Normalizer.Form.NFD), "").lowercase()
        val out = StringBuilder()
        var lastWasSpace = true
        var i = 0
        while (i < folded.length) {
            val cp = folded.codePointAt(i)
            if (Character.isLetterOrDigit(cp)) {
                out.appendCodePoint(cp); lastWasSpace = false
            } else if (!lastWasSpace && cp != '\''.code && cp != '’'.code) {
                out.append(' '); lastWasSpace = true
            }
            i += Character.charCount(cp)
        }
        val trimmed = out.toString().trim()
        return if (year != null) "$trimmed|$year" else trimmed
    }

    /** Sort title with leading English articles moved out of the way. */
    fun sortTitle(title: String): String {
        val lower = title.lowercase()
        for (article in listOf("the ", "a ", "an ")) {
            if (lower.startsWith(article) && title.length > article.length) return title.drop(article.length)
        }
        return title
    }

    fun isCJK(cp: Int): Boolean = cp in 0x3040..0x30FF || cp in 0x3400..0x4DBF || cp in 0x4E00..0x9FFF ||
        cp in 0xAC00..0xD7AF || cp in 0xF900..0xFAFF || cp in 0x20000..0x2FA1F

    fun containsCJK(text: String): Boolean = text.codePoints().anyMatch(::isCJK)
}
