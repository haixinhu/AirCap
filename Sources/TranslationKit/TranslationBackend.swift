import Foundation
@preconcurrency import Translation

public enum TranslationBackendAvailability: Sendable, Equatable {
    case installed(preferHighFidelity: Bool)
    case supported
    case unsupported
}

public struct TranslationBackendRequest: Sendable {
    public let offset: Int
    public let plainText: String
    public let attributedText: AttributedString?
    public let clientID: String

    public init(offset: Int, plainText: String, attributedText: AttributedString? = nil, clientID: String) {
        self.offset = offset
        self.plainText = plainText
        self.attributedText = attributedText
        self.clientID = clientID
    }
}

public struct TranslationBackendEvent: Sendable, Equatable {
    public let offset: Int
    public let text: String

    public init(offset: Int, text: String) {
        self.offset = offset
        self.text = text
    }
}

public protocol TranslationBackend: Sendable {
    func availability(from source: Locale.Language, to target: Locale.Language) async throws -> TranslationBackendAvailability
    func translateStreaming(
        requests: [TranslationBackendRequest],
        source: Locale.Language,
        target: Locale.Language,
        preferHighFidelity: Bool
    ) -> AsyncThrowingStream<TranslationBackendEvent, Error>
}

public struct AppleTranslationBackend: TranslationBackend {
    public init() {}

    public func availability(
        from source: Locale.Language,
        to target: Locale.Language
    ) async throws -> TranslationBackendAvailability {
        if await LanguageAvailability(preferredStrategy: .highFidelity).status(from: source, to: target) == .installed {
            return .installed(preferHighFidelity: true)
        }
        switch await LanguageAvailability().status(from: source, to: target) {
        case .installed:
            return .installed(preferHighFidelity: false)
        case .supported:
            return .supported
        case .unsupported:
            return .unsupported
        @unknown default:
            return .unsupported
        }
    }

    public func translateStreaming(
        requests: [TranslationBackendRequest],
        source: Locale.Language,
        target: Locale.Language,
        preferHighFidelity: Bool
    ) -> AsyncThrowingStream<TranslationBackendEvent, Error> {
        let session: TranslationSession = preferHighFidelity
            ? TranslationSession(installedSource: source, target: target, preferredStrategy: .highFidelity)
            : TranslationSession(installedSource: source, target: target)
        return AsyncThrowingStream { continuation in
            let task = Task {
                let nativeRequests = requests.map { req -> TranslationSession.Request in
                    if let attr = req.attributedText {
                        return TranslationSession.Request(sourceText: attr, clientIdentifier: req.clientID)
                    }
                    return TranslationSession.Request(sourceText: req.plainText, clientIdentifier: req.clientID)
                }
                do {
                    try await withTaskCancellationHandler {
                        for try await response in session.translate(batch: nativeRequests) {
                            try Task.checkCancellation()
                            guard let clientID = response.clientIdentifier, let offset = Int(clientID) else { continue }
                            continuation.yield(TranslationBackendEvent(offset: offset, text: response.targetText))
                        }
                    } onCancel: {
                        session.cancel()
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                session.cancel()
            }
        }
    }
}
