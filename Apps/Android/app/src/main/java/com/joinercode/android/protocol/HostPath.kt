package com.joinercode.android.protocol

/**
 * Paths as a computer sends them: "/Users/me/App" from a Mac or Linux, "C:\Users\me\App" (or
 * "\\server\share\App") from Windows. The phone never opens these, it only names, shortens, compares and
 * joins them, so both separators are read everywhere and a Windows computer gets Windows separators back.
 */
object HostPath {
    private val drive = Regex("^[A-Za-z]:([\\\\/]|$)")

    /** A drive-letter or UNC path. */
    fun isWindows(path: String): Boolean = drive.containsMatchIn(path) || path.startsWith("\\\\")

    /** Windows separators for a Windows computer, or for a path that already looks like one. */
    fun windows(path: String?, hostOS: String?): Boolean = hostOS == "windows" || (path != null && isWindows(path))

    private fun isSep(c: Char) = c == '/' || c == '\\'

    /** The path without trailing separators, keeping a root ("/", "C:\"). */
    fun trimTrailing(path: String): String {
        var end = path.length
        while (end > 1 && isSep(path[end - 1])) end--
        val t = path.substring(0, end)
        // "C:" alone is the drive's current folder; keep the root's separator.
        if (Regex("^[A-Za-z]:$").matches(t) && path.length > t.length) return t + path[t.length]
        return t
    }

    /** The last part: "App" from "/Users/me/App/" or "C:\Users\me\App", "C:" for a drive root. */
    fun name(path: String): String {
        val t = trimTrailing(path)
        if (t == "/" ) return "/"
        if (Regex("^[A-Za-z]:[\\\\/]?$").matches(t)) return t.take(2)
        val i = t.indexOfLast(::isSep)
        return if (i < 0) t else t.substring(i + 1)
    }

    /** The folder holding it, or null at a root. */
    fun parent(path: String): String? {
        val t = trimTrailing(path)
        val i = t.indexOfLast(::isSep)
        if (i < 0 || t.length <= 1 || Regex("^[A-Za-z]:[\\\\/]?$").matches(t)) return null
        val head = t.substring(0, i)
        return when {
            head.isEmpty() -> "/"
            Regex("^[A-Za-z]:$").matches(head) -> head + t[i]
            else -> head
        }
    }

    /** `name` inside `folder`, with the folder's own separator (or the host's when the folder has none). */
    fun join(folder: String, name: String, hostOS: String? = null): String {
        val sep = when {
            folder.contains('\\') -> '\\'
            folder.contains('/') -> '/'
            windows(folder, hostOS) -> '\\'
            else -> '/'
        }
        val base = trimTrailing(folder)
        return if (base.isNotEmpty() && isSep(base.last())) base + name else "$base$sep$name"
    }

    /** One spelling for comparing: Windows paths ignore case and separator style. */
    private fun key(path: String): String {
        val t = trimTrailing(path)
        return if (isWindows(t)) t.replace('/', '\\').lowercase() else t
    }

    fun same(a: String, b: String): Boolean = key(a) == key(b)

    /** "/Users/me/x/y.swift" as "~/x/y.swift", "C:\Users\me\x\y.cs" as "~\x\y.cs". */
    fun abbreviate(path: String): String {
        Regex("^/Users/[^/]+(?=/|$)").find(path)?.let { return "~" + path.substring(it.range.last + 1) }
        Regex("^/home/[^/]+(?=/|$)").find(path)?.let { return "~" + path.substring(it.range.last + 1) }
        Regex("^[A-Za-z]:[\\\\/]Users[\\\\/][^\\\\/]+(?=[\\\\/]|$)", RegexOption.IGNORE_CASE).find(path)?.let {
            return "~" + path.substring(it.range.last + 1)
        }
        return path
    }

    /** "png" from "C:\x\shot.PNG"; empty when the name has no dot. */
    fun extension(path: String): String {
        val n = name(path)
        val i = n.lastIndexOf('.')
        return if (i <= 0) "" else n.substring(i + 1).lowercase()
    }

    private const val SHELL_SPECIALS = " ()[]{}<>\"'`!#$&;|*?\\\t~"

    /**
     * A path ready to put in a message for an agent's shell: escaped with backslashes the way a file dropped
     * on a Mac terminal is, or on Windows, where a backslash is the separator, in double quotes when it needs them.
     */
    fun forShell(path: String, hostOS: String?): String {
        if (windows(path, hostOS)) return if (path.any { it == ' ' || it in "&()[]{}^=;!'+,`~" }) "\"$path\"" else path
        val out = StringBuilder()
        for (ch in path) {
            if (ch in SHELL_SPECIALS) out.append('\\')
            out.append(ch)
        }
        return out.toString()
    }
}
