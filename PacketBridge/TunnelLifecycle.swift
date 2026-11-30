import Foundation

public enum TunnelLifecycleError: Error, LocalizedError {
    case superseded
    case cleanupFailed(operation: String?, cleanup: String)

    public var errorDescription: String? {
        switch self {
        case .superseded: return "The tunnel request was superseded."
        case .cleanupFailed(let operation, let cleanup):
            return [operation, "Tunnel settings cleanup failed: \(cleanup)"].compactMap { $0 }.joined(separator: "; ")
        }
    }
}

public final class TunnelLifecycle: @unchecked Sendable {
    public typealias Completion = @Sendable (Error?) -> Void
    public struct Activation: Sendable {
        public let revision: String
        public let configuration: Data
        public init(revision: String, configuration: Data) {
            self.revision = revision
            self.configuration = configuration
        }
    }
    public typealias PreparationCompletion = @Sendable (Result<Activation, Error>) -> Void
    public typealias Prepare = @Sendable (Activation, @escaping PreparationCompletion) -> (@Sendable () -> Void)

    /// Construct on the session queue. Cancellation can be requested from the lifecycle queue.
    public struct Construction<Session: Sendable>: Sendable {
        let cancel: @Sendable () -> Void
        let open: @Sendable () throws -> Session

        public init(cancel: @escaping @Sendable () -> Void = {}, open: @escaping @Sendable () throws -> Session) {
            self.cancel = cancel
            self.open = open
        }
    }

    private enum Settings {
        case absent, installed, awaitingRestore, cleanupFailed
    }

    private final class Request: @unchecked Sendable {
        let generation: UInt64
        let retainSettingsOnFailure: Bool
        var revision: String
        var configuration: Data
        var completion: Completion?

        init(generation: UInt64, revision: String, configuration: Data, retainSettingsOnFailure: Bool, completion: @escaping Completion) {
            self.retainSettingsOnFailure = retainSettingsOnFailure
            self.generation = generation
            self.revision = revision
            self.configuration = configuration
            self.completion = completion
        }

        func finish(_ error: Error?) {
            let callback = completion
            completion = nil
            callback?(error)
        }
    }

    private struct CreatedSession: Sendable {
        let session: PacketSession
        let startPackets: @Sendable (@escaping Completion) -> Void
    }

    private let queue = DispatchQueue(label: "FlClash.TunnelLifecycle")
    private let sessionQueue = DispatchQueue(label: "FlClash.TunnelLifecycle.session", qos: .userInitiated)
    private let prepare: Prepare
    private var cancelPreparation: (@Sendable () -> Void)?
    private let installSettings: @Sendable (Data, @escaping Completion) -> Void
    private let clearSettings: @Sendable (@escaping Completion) -> Void
    private let makeSession: @Sendable (Data) -> Construction<CreatedSession>
    private let stopPackets: @Sendable (@escaping @Sendable () -> Void) -> Void
    private let didStart: @Sendable (String) throws -> Void
    private let onFailure: Completion
    private var generation: UInt64 = 0
    private var desired: Request?
    private var running: Request?
    private var activeRevision: String?
    private var busy = false
    private var settings = Settings.absent
    private var stopCompletions: [Completion] = []
    private var failedStarts: [(Request, Error)] = []
    private var operationError: Error?

    public init<Session: PacketSession>(
        prepare: @escaping Prepare = { activation, completion in completion(.success(activation)); return {} },
        installSettings: @escaping @Sendable (Data, @escaping Completion) -> Void,
        clearSettings: @escaping @Sendable (@escaping Completion) -> Void,
        makeSession: @escaping @Sendable (Data) -> Construction<Session>,
        startPackets: @escaping @Sendable (Session, @escaping Completion) -> Void,
        stopPackets: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void,
        didStart: @escaping @Sendable (String) throws -> Void,
        onFailure: @escaping Completion
    ) {
        self.prepare = prepare
        self.installSettings = installSettings
        self.clearSettings = clearSettings
        self.makeSession = { configuration in
            let construction = makeSession(configuration)
            return Construction(cancel: construction.cancel) {
                let session = try construction.open()
                return CreatedSession(session: session) { failure in startPackets(session, failure) }
            }
        }
        self.stopPackets = stopPackets
        self.didStart = didStart
        self.onFailure = onFailure
    }

    public func start(revision: String, configuration: Data, retainSettingsOnFailure: Bool = false, completion: @escaping Completion) {
        queue.async {
            if self.settings == .awaitingRestore { self.settings = .installed }
            self.generation &+= 1
            self.desired?.finish(TunnelLifecycleError.superseded)
            self.desired = Request(generation: self.generation, revision: revision, configuration: configuration, retainSettingsOnFailure: retainSettingsOnFailure, completion: completion)
            self.cancelPreparing()
            self.reconcile()
        }
    }

    public func stop(completion: @escaping Completion) {
        queue.async {
            if self.settings == .awaitingRestore { self.settings = .installed }
            self.generation &+= 1
            self.desired?.finish(TunnelLifecycleError.superseded)
            self.desired = nil
            self.stopCompletions.append(completion)
            self.cancelPreparing()
            self.reconcile()
        }
    }

    public func readActiveRevision(_ completion: @escaping @Sendable (String?) -> Void) {
        queue.async { completion(self.activeRevision) }
    }

    private func reconcile() {
        guard !busy else { return }
        if let running {
            guard desired?.generation != running.generation else { return }
            busy = true
            stopPackets {
                self.queue.async {
                    self.running = nil
                    self.activeRevision = nil
                    self.busy = false
                    self.reconcile()
                }
            }
            return
        }
        if settings == .cleanupFailed || (desired == nil && settings == .installed) {
            clear()
            return
        }
        completeRollback()
        guard let desired else { return }
        prepareActivation(desired)
    }

    private func cancelPreparing() {
        let cancel = cancelPreparation
        cancelPreparation = nil
        cancel?()
    }

    private func prepareActivation(_ request: Request) {
        busy = true
        cancelPreparation = prepare(.init(revision: request.revision, configuration: request.configuration)) { result in
            self.queue.async {
                self.cancelPreparation = nil
                self.busy = false
                guard self.desired?.generation == request.generation else {
                    self.reconcile()
                    return
                }
                switch result {
                case .success(let activation):
                    request.revision = activation.revision
                    request.configuration = activation.configuration
                    self.createSession(request)
                case .failure(let error):
                    self.fail(request, error: error)
                }
            }
        }
    }

    private func createSession(_ request: Request) {
        busy = true
        let construction = makeSession(request.configuration)
        cancelPreparation = construction.cancel
        sessionQueue.async {
            let result = Result { try construction.open() }
            self.queue.async {
                self.cancelPreparation = nil
                switch result {
                case let .success(created):
                    if self.desired?.generation == request.generation {
                        self.install(request, created: created)
                    } else {
                        self.discard(created)
                    }
                case let .failure(error):
                    self.busy = false
                    if self.desired?.generation == request.generation { self.fail(request, error: error) }
                    else { self.reconcile() }
                }
            }
        }
    }

    private func install(_ request: Request, created: CreatedSession) {
        settings = .installed
        installSettings(request.configuration) { error in
            self.queue.async {
                guard self.desired?.generation == request.generation else {
                    self.discard(created)
                    return
                }
                if let error {
                    self.discard(created, failure: (request, error))
                    return
                }
                self.busy = false
                self.beginPackets(request, created: created)
            }
        }
    }

    private func discard(_ created: CreatedSession, failure: (Request, Error)? = nil) {
        sessionQueue.async {
            try? created.session.close()
            self.queue.async {
                self.busy = false
                if let (request, error) = failure, self.desired?.generation == request.generation {
                    self.fail(request, error: error)
                } else { self.reconcile() }
            }
        }
    }

    private func beginPackets(_ request: Request, created: CreatedSession) {
        do {
            running = request
            created.startPackets { [weak self] error in
                guard let self, let error else { return }
                self.queue.async {
                    guard self.running?.generation == request.generation else { return }
                    self.fail(request, error: error)
                }
            }
            try didStart(request.revision)
            activeRevision = request.revision
            request.finish(nil)
        } catch {
            fail(request, error: error)
        }
    }

    private func fail(_ request: Request, error: Error) {
        let isDesired = desired?.generation == request.generation
        if isDesired { desired = nil }
        if request.completion != nil {
            if isDesired, request.retainSettingsOnFailure, settings == .installed {
                settings = .awaitingRestore
            }
            failedStarts.append((request, error))
        } else if isDesired {
            onFailure(error)
        }
        operationError = operationError ?? error
        reconcile()
    }

    private func clear() {
        busy = true
        clearSettings { error in
            self.queue.async {
                self.busy = false
                if let error {
                    self.settings = .cleanupFailed
                    let failure = TunnelLifecycleError.cleanupFailed(
                        operation: self.operationError?.localizedDescription,
                        cleanup: error.localizedDescription
                    )
                    self.desired?.finish(failure)
                    self.desired = nil
                    self.completeRollback(cleanupError: failure)
                    self.onFailure(failure)
                    return
                }
                self.settings = .absent
                self.reconcile()
            }
        }
    }

    private func completeRollback(cleanupError: Error? = nil) {
        let starts = failedStarts
        failedStarts.removeAll()
        starts.forEach { $0.0.finish(cleanupError ?? $0.1) }
        let completions = stopCompletions
        stopCompletions.removeAll()
        operationError = nil
        completions.forEach { $0(cleanupError) }
    }
}
