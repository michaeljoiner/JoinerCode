import Foundation
import Synchronization

/// Windows hosts report the command's exit code in the output, because sshd's default shell often turns
/// every non-zero exit of what it launched into 1 (PowerShell as the default shell does). The `run` script
/// ends stdout with `\u{1}JC-EXIT:<code>\u{1}` and a newline; this passes everything before it on and keeps
/// the code. Bytes that could still turn out to be the start of the marker are held back until more
/// arrives or the command ends.
final class ExitMarker: Sendable {
    static let start = Data([1]) + Data("JC-EXIT:".utf8)

    private struct State { var held = Data(); var code: Int32? }
    private let state = Mutex(State())

    /// A drop-in for the output callback: stderr passes straight through, stdout minus the marker.
    func wrap(_ output: @escaping @Sendable (Data, Bool) -> Void) -> @Sendable (Data, Bool) -> Void {
        { chunk, isStdout in
            guard isStdout else { output(chunk, false); return }
            let pass: Data = self.state.withLock { s in
                var all = s.held + chunk
                s.held = Data()
                if let r = all.range(of: Self.start) {
                    // The marker and what follows it is the end of the stream; keep it for `finish`.
                    s.held = all.subdata(in: r.lowerBound..<all.endIndex)
                    all = all.subdata(in: all.startIndex..<r.lowerBound)
                    return all
                }
                // A tail that is a prefix of the marker may still become one.
                let n = min(all.count, Self.start.count - 1)
                var keep = 0
                if n > 0 {
                    for k in stride(from: n, through: 1, by: -1) where all.suffix(k) == Self.start.prefix(k) { keep = k; break }
                }
                s.held = all.suffix(keep)
                return all.prefix(all.count - keep)
            }
            if !pass.isEmpty { output(pass, true) }
        }
    }

    /// Reads the code from what was held and returns it (nil when the marker never came). Anything held
    /// that isn't a marker goes to `output`.
    func finish(_ output: @Sendable (Data, Bool) -> Void) -> Int32? {
        let held = state.withLock { s -> Data in let h = s.held; s.held = Data(); return h }
        guard !held.isEmpty else { return nil }
        if held.starts(with: Self.start) {
            let text = String(decoding: held.dropFirst(Self.start.count), as: UTF8.self)
            let digits = text.prefix { $0.isNumber || $0 == "-" }
            if let code = Int32(digits) { return code }
        }
        output(held, true)
        return nil
    }
}
