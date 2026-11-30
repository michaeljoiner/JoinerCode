import Foundation
import Testing
@testable import JoinerRemoteKit

@Suite struct FileDescriptorStreamTests {
    @Test func roundTripOverSocketPair() async throws {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let a = FileDescriptorStream(fileDescriptor: fds[0])
        let b = FileDescriptorStream(fileDescriptor: fds[1])
        let payload = Data((0..<70_000).map { UInt8($0 % 251) })
        async let sent: Void = a.write(payload)
        let got = try await b.readExactly(payload.count)
        try await sent
        #expect(got == payload)
        a.cancel()
        await #expect(throws: (any Error).self) { _ = try await b.readExactly(1) }
    }
}
