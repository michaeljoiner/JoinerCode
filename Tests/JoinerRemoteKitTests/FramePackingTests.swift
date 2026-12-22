import Foundation
import Testing
@testable import JoinerRemoteKit

@Suite struct FramePackingTests {
    @Test func roundTripsAndShrinks() throws {
        let frame = Data([RemoteFrame.terminalType, 1, 0x73]) + Data(String(repeating: "\u{1b}[38;5;12mline of output\r\n", count: 9000).utf8)
        let packed = RemoteFrame.packed(frame)
        #expect(packed.first == RemoteFrame.packedType)
        #expect(packed.count * 5 < frame.count)
        #expect(try RemoteFrame.unpacked(packed) == frame)
        // A slice doesn't start at index 0.
        #expect(try RemoteFrame.unpacked((Data([9, 9]) + packed).dropFirst(2)) == frame)
    }

    @Test func smallAndRandomFramesStayPlain() throws {
        let small = Data([1]) + Data(repeating: 0x61, count: 100)
        #expect(RemoteFrame.packed(small) == small)
        #expect(try RemoteFrame.unpacked(small) == small)
        let noise = Data([2]) + Data((0..<5000).map { _ in UInt8.random(in: 0...255) })
        #expect(RemoteFrame.packed(noise) == noise)
    }

    @Test func refusesDamagedAndOversizedFrames() {
        let packed = RemoteFrame.packed(Data([1]) + Data(repeating: 0x61, count: 1_000_000))
        #expect(throws: RemoteError.frameTooLarge) { try RemoteFrame.unpacked(packed, limit: 100_000) }
        #expect(throws: RemoteError.self) { try RemoteFrame.unpacked(Data([3, 0xff, 0xff, 0xff])) }
        #expect(throws: RemoteError.self) { try RemoteFrame.unpacked(Data([3])) }
    }
}
