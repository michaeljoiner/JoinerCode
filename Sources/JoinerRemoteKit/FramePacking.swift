import Compression
import Foundation

// A frame may travel deflated: 0x03, then the raw deflate of the whole inner frame (its type byte
// included). Only sent to a peer whose hello listed `RemoteHello.deflate`, so older builds never see
// one. State is JSON and terminal output is mostly escape codes, so both shrink several times over,
// which is most of the wait on a relayed or cellular link.

public extension RemoteFrame {
    static let packedType: UInt8 = 0x03
    /// Frames smaller than this go as they are: the saving isn't worth the work.
    static let packAbove = 2048

    /// The frame deflated, or the frame itself when it is small or doesn't shrink.
    static func packed(_ frame: Data) -> Data {
        guard frame.count > packAbove, frame.first != packedType,
              let body = try? (frame as NSData).compressed(using: .zlib) as Data, body.count + 1 < frame.count else { return frame }
        return Data([packedType]) + body
    }

    /// The inner frame of a packed one; any other frame unchanged. Throws when the data is damaged or
    /// would grow past `limit`.
    static func unpacked(_ data: Data, limit: Int = SecureChannel.maxMessage) throws -> Data {
        guard data.first == packedType else { return data }
        var rest = data.dropFirst()
        var out = Data()
        do {
            let filter = try InputFilter(.decompress, using: .zlib) { (n: Int) -> Data? in
                guard !rest.isEmpty else { return nil }
                let part = Data(rest.prefix(n))
                rest = rest.dropFirst(n)
                return part
            }
            while let part = try filter.readData(ofLength: 64 * 1024), !part.isEmpty {
                out.append(part)
                guard out.count <= limit else { throw RemoteError.frameTooLarge }
            }
        } catch let error as RemoteError { throw error } catch { throw RemoteError.badFrame }
        // One level only: a packed frame inside a packed frame is not something a Mac sends.
        guard let type = out.first, type != packedType else { throw RemoteError.badFrame }
        return out
    }
}
