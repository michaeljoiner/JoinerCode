import Foundation

/// POSIX shell quoting for command lines sent to a build Mac.
///
/// sshd runs the command it is given as one string through the remote user's login shell (`$SHELL -c`),
/// so every argument JoinerCode sends crosses a shell parser. Each one is wrapped in single quotes, the
/// only quoting where nothing is special inside, and a single quote is written as `'\''`. That holds in
/// sh, bash and zsh alike, so the build Mac's login shell doesn't matter.
public enum ShellQuote {
    /// One argument, safe to paste into any POSIX shell command line.
    public static func quote(_ s: String) -> String {
        if !s.isEmpty, s.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "@%+:,./_-".contains($0)) }) {
            return s
        }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Several arguments as one command line that the shell splits back into exactly these words.
    public static func join(_ argv: [String]) -> String { argv.map(quote).joined(separator: " ") }

    /// Arguments that can't travel through a remote shell intact (NUL ends a C string there).
    public static func unsendable(_ argv: [String]) -> String? {
        argv.first { $0.contains("\0") }
    }
}
