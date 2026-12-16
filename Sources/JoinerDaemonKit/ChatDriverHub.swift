import Foundation
import Synchronization
import JoinerProtocol

/// Manages single-writer protocol drivers (`ClaudePipeDriver`, `CodexStdioDriver`, `ACPDriver`)
/// inside `joinerd`, bridging canonical `DriverEvent`s to streaming turns, live permission cards,
/// KV-cache usage tracking, and one-writer Chat <-> Terminal handoff.
public final class ChatDriverHub: @unchecked Sendable {
    public struct ActiveSession {
        public let driver: any ChatDriver
        public let task: Task<Void, Never>
        public var threadID: String?
        public var lastUsage = ChatStreamUsage()
        public var pendingPermissions: [String: ChatControlRequest] = [:]
    }

    public struct Callbacks: Sendable {
        public var onTurn: @Sendable (SessionID, ReadableTurn) -> Void
        public var onDelta: @Sendable (SessionID, String, Int, String, Bool) -> Void
        public var onPermissionRequest: @Sendable (SessionID, ChatControlRequest, RequestResponseCapability) -> Void
        public var onUsage: @Sendable (SessionID, ChatStreamUsage) -> Void
        public var onTurnCompleted: @Sendable (SessionID) -> Void
        public var onExit: @Sendable (SessionID, Int32) -> Void
        public var onStarted: @Sendable (SessionID, String) -> Void
        public var onError: @Sendable (SessionID, String, Date?) -> Void
        /// The driver gave up (`DriverEvent.failed`).
        public var onFailed: @Sendable (SessionID, ChatFailureKind, String) -> Void
        /// The driver's capabilities changed after start (`DriverEvent.capabilitiesChanged`).
        public var onCapabilitiesChanged: @Sendable (SessionID) -> Void
        /// The account's usage windows (`DriverEvent.rateLimits`).
        public var onRateLimits: @Sendable (SessionID, [UsageSnapshot]) -> Void
        /// An image payload emitted by a driver (`DriverEvent.image`).
        public var onImage: @Sendable (SessionID, String, ReadableImageData) -> Void
        /// The agent's background tasks changed (`DriverEvent.backgroundTasks`).
        public var onBackgroundTasks: @Sendable (SessionID, [TrackedBackgroundTask]) -> Void

        public init(
            onTurn: @escaping @Sendable (SessionID, ReadableTurn) -> Void = { _, _ in },
            onDelta: @escaping @Sendable (SessionID, String, Int, String, Bool) -> Void = { _, _, _, _, _ in },
            onPermissionRequest: @escaping @Sendable (SessionID, ChatControlRequest, RequestResponseCapability) -> Void = { _, _, _ in },
            onUsage: @escaping @Sendable (SessionID, ChatStreamUsage) -> Void = { _, _ in },
            onTurnCompleted: @escaping @Sendable (SessionID) -> Void = { _ in },
            onExit: @escaping @Sendable (SessionID, Int32) -> Void = { _, _ in },
            onStarted: @escaping @Sendable (SessionID, String) -> Void = { _, _ in },
            onError: @escaping @Sendable (SessionID, String, Date?) -> Void = { _, _, _ in },
            onFailed: @escaping @Sendable (SessionID, ChatFailureKind, String) -> Void = { _, _, _ in },
            onCapabilitiesChanged: @escaping @Sendable (SessionID) -> Void = { _ in },
            onRateLimits: @escaping @Sendable (SessionID, [UsageSnapshot]) -> Void = { _, _ in },
            onImage: @escaping @Sendable (SessionID, String, ReadableImageData) -> Void = { _, _, _ in },
            onBackgroundTasks: @escaping @Sendable (SessionID, [TrackedBackgroundTask]) -> Void = { _, _ in }
        ) {
            self.onBackgroundTasks = onBackgroundTasks
            self.onRateLimits = onRateLimits
            self.onImage = onImage
            self.onStarted = onStarted; self.onError = onError
            self.onFailed = onFailed; self.onCapabilitiesChanged = onCapabilitiesChanged
            self.onTurn = onTurn; self.onDelta = onDelta; self.onPermissionRequest = onPermissionRequest
            self.onUsage = onUsage; self.onTurnCompleted = onTurnCompleted; self.onExit = onExit
        }
    }

    private let lock = Mutex<[SessionID: ActiveSession]>([:])

    public init() {}

    /// Attaches and starts a single-writer driver for `sessionID`. Any prior driver on `sessionID` is stopped first.
    public func attach(sessionID: SessionID, driver: any ChatDriver, callbacks: Callbacks) throws {
        detach(sessionID: sessionID)
        // Registered before the driver starts, so a permission request in its first events is kept.
        let task = Task { [weak self] in
            for await event in driver.events {
                guard let self else { break }
                switch event {
                case .started(let tid):
                    guard let tid else { break }
                    self.lock.withLock { $0[sessionID]?.threadID = tid }
                    callbacks.onStarted(sessionID, tid)
                case .turn(let t):
                    callbacks.onTurn(sessionID, t)
                case .textDelta(let id, let offset, let delta):
                    callbacks.onDelta(sessionID, id, offset, delta, false)
                case .thinkingDelta(let id, let offset, let delta):
                    callbacks.onDelta(sessionID, id, offset, delta, true)
                case .permissionRequest(let req, let cap):
                    self.lock.withLock { $0[sessionID]?.pendingPermissions[req.requestID] = req }
                    callbacks.onPermissionRequest(sessionID, req, cap)
                case .usage(let u):
                    self.lock.withLock { $0[sessionID]?.lastUsage = u }
                    callbacks.onUsage(sessionID, u)
                case .turnCompleted:
                    callbacks.onTurnCompleted(sessionID)
                case .error(let message, let retryAfter):
                    callbacks.onError(sessionID, message, retryAfter)
                case .failed(let kind, let message):
                    callbacks.onFailed(sessionID, kind, message)
                case .capabilitiesChanged:
                    callbacks.onCapabilitiesChanged(sessionID)
                case .rateLimits(let windows):
                    callbacks.onRateLimits(sessionID, windows)
                case .image(let id, let data):
                    callbacks.onImage(sessionID, id, data)
                case .backgroundTasks(let tasks):
                    callbacks.onBackgroundTasks(sessionID, tasks)
                case .exited(let code):
                    // Only when this driver is still the session's (a handoff detaches it first).
                    let mine = self.lock.withLock { map -> Bool in
                        guard let a = map[sessionID], a.driver === driver else { return false }
                        map[sessionID] = nil
                        return true
                    }
                    if mine { callbacks.onExit(sessionID, code) }
                }
            }
        }
        lock.withLock { $0[sessionID] = ActiveSession(driver: driver, task: task) }
        do { try driver.start() } catch {
            detach(sessionID: sessionID)
            throw error
        }
    }

    /// Requests the driver raised that nobody answered yet.
    public func pendingRequestIDs(_ sessionID: SessionID) -> [String] {
        lock.withLock { Array($0[sessionID]?.pendingPermissions.keys ?? [:].keys) }
    }

    public func threadID(for sessionID: SessionID) -> String? {
        lock.withLock { $0[sessionID]?.threadID }
    }

    public func isActive(_ sessionID: SessionID) -> Bool {
        lock.withLock { $0[sessionID] != nil }
    }

    public func capabilities(for sessionID: SessionID) -> DriverCapabilities? {
        lock.withLock { $0[sessionID]?.driver.capabilities }
    }

    public func sendUserMessage(_ text: String, to sessionID: SessionID) throws {
        guard let driver = lock.withLock({ $0[sessionID]?.driver }) else { return }
        try driver.sendUserMessage(text)
    }

    /// Resolves a live permission request on the driver's control channel.
    @discardableResult
    public func replyPermission(sessionID: SessionID, requestID: String, allow: Bool,
                                updatedInputJSON: String? = nil, message: String? = nil,
                                updatedPermissionsJSON: String? = nil) throws -> Bool {
        guard let driver = lock.withLock({ map -> (any ChatDriver)? in
            guard map[sessionID]?.pendingPermissions.removeValue(forKey: requestID) != nil else { return nil }
            return map[sessionID]?.driver
        }) else { return false }
        try driver.replyPermission(requestID: requestID, allow: allow, updatedInputJSON: updatedInputJSON,
                                   message: message, updatedPermissionsJSON: updatedPermissionsJSON)
        return true
    }

    public func permissionModes(for sessionID: SessionID) -> [String] {
        lock.withLock { $0[sessionID]?.driver.permissionModes ?? [] }
    }

    public func setPermissionMode(_ mode: String, for sessionID: SessionID) throws {
        guard let driver = lock.withLock({ $0[sessionID]?.driver }) else {
            throw ChatDriverError.unsupported("The session is not running.")
        }
        try driver.setPermissionMode(mode)
    }

    public func compact(_ sessionID: SessionID) throws {
        guard let driver = lock.withLock({ $0[sessionID]?.driver }) else {
            throw ChatDriverError.unsupported("The session is not running.")
        }
        try driver.compact()
    }

    /// Changes the model of a running agent. Throws `ChatDriverError.unsupported` when the driver can't
    /// (the caller restarts the session instead) or the session has no driver.
    public func setModel(for sessionID: SessionID, model: String?, effort: String?) throws {
        guard let driver = lock.withLock({ $0[sessionID]?.driver }) else {
            throw ChatDriverError.unsupported("The session is not running.")
        }
        try driver.setModel(model, effort: effort)
    }

    /// The driver's stderr tail, for a failure card. Empty when the session has no driver.
    public func stderrTail(for sessionID: SessionID) -> String {
        lock.withLock { $0[sessionID]?.driver }?.stderrTail ?? ""
    }

    public func steer(_ text: String, to sessionID: SessionID) throws {
        guard let driver = lock.withLock({ $0[sessionID]?.driver }) else { return }
        try driver.steer(text)
    }

    public func interrupt(_ sessionID: SessionID) throws {
        guard let driver = lock.withLock({ $0[sessionID]?.driver }) else { return }
        try driver.interrupt()
    }

    /// One-writer handoff: stops the chat driver and returns the thread/conversation ID to resume in a Ghostty PTY.
    @discardableResult
    public func handoffToTerminal(sessionID: SessionID) -> String? {
        let active = lock.withLock { $0.removeValue(forKey: sessionID) }
        guard let active else { return nil }
        active.driver.stop()
        active.task.cancel()
        return active.threadID
    }

    /// Like `handoffToTerminal`, and returns only once the process has exited.
    public func handoffToTerminalAndWait(sessionID: SessionID, grace: TimeInterval = 4) async -> String? {
        let active = lock.withLock { $0.removeValue(forKey: sessionID) }
        guard let active else { return nil }
        active.task.cancel()
        await active.driver.stopAndWait(grace: grace)
        return active.threadID
    }

    public func detach(sessionID: SessionID) {
        if let active = lock.withLock({ $0.removeValue(forKey: sessionID) }) {
            active.driver.stop()
            active.task.cancel()
        }
    }
}
