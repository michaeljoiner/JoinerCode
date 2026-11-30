import Foundation
import JoinerProtocol

// Mac app commands about remote devices, forwarded to the gateway seam. Phones never reach these:
// the gateway's allow list refuses them before they are forwarded.

extension Daemon {
    func handleRemoteCommand(_ c: Connection, _ rid: String, _ command: Command) {
        let remote = self.remote
        switch command {
        case .createPairingOffer:
            Task { [self] in
                do {
                    let offer = try await remote.createPairingOffer()
                    let json = String(decoding: try JoinerWire.encoder.encode(offer), as: UTF8.self)
                    queue.async { self.reply(c, rid, true, payload: json) }
                } catch {
                    queue.async { self.reply(c, rid, false, "\(error)") }
                }
            }
        case .confirmPairing(let id, let accept):
            Task { [self] in
                do {
                    try await remote.confirmPairing(requestID: id, accept: accept)
                    queue.async { self.reply(c, rid, true) }
                } catch {
                    queue.async { self.reply(c, rid, false, "\(error)") }
                }
            }
        case .listDevices:
            Task { [self] in
                let list = await remote.devices()
                let json = (try? JoinerWire.encoder.encode(list)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
                queue.async { self.reply(c, rid, true, payload: json) }
            }
        case .revokeDevice(let id):
            Task { [self] in
                await remote.revoke(deviceID: id)
                queue.async { self.reply(c, rid, true) }
            }
        case .setDeviceReadOnly(let id, let readOnly):
            Task { [self] in
                do {
                    try await remote.setReadOnly(deviceID: id, readOnly: readOnly)
                    queue.async { self.reply(c, rid, true) }
                } catch {
                    queue.async { self.reply(c, rid, false, "\(error)") }
                }
            }
        case .remoteNetworkStatus:
            Task { [self] in
                let status = await remote.networkStatus()
                let json = (try? JoinerWire.encoder.encode(status)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                queue.async { self.reply(c, rid, true, payload: json) }
            }
        default:
            reply(c, rid, false, "not a remote command")
        }
    }

    /// The gateway reports device changes and pairing requests through this; they go to every
    /// local client (the gateway filters them out of what phones receive).
    public func publishRemote(_ event: ServerEvent) {
        queue.async { self.broadcast(event) }
    }
}
