import Foundation
import JSONFoundation

// Types for embedding a language server in-process: owned requests with an
// explicit outcome, pull diagnostics, dynamic registrations, watched-file events
// and the work-done progress stream. Everything here is additive — the push
// diagnostics API (`diagnostics(forPath:)`) keeps its own behavior.

/// The id of a request ``LSPClient`` sent and still owns. Only an owned id can be
/// cancelled with `$/cancelRequest` (``LSPClient/cancelRequest(_:)``).
public struct LSPRequestID: Hashable, Sendable, CustomStringConvertible {
    /// The id as it went on the wire (a JSON-RPC string id).
    public let rawValue: String

    init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

/// How an owned request ended. Each non-success case is a distinct state, so a
/// caller can never mistake silence, a deadline, a cancellation or a server error
/// for an empty (clean) answer.
public enum LSPRequestOutcome<Value: Sendable>: Sendable {
    /// The server answered.
    case success(Value)
    /// The server neither advertised nor dynamically registered the method, so the
    /// request was not sent. SourceKit extension probes also return this when
    /// both modern and legacy method names receive MethodNotFound.
    case unsupported
    /// No reply arrived before the deadline. The client sent `$/cancelRequest`
    /// and released the request; a late reply is dropped.
    case timedOut
    /// The caller cancelled (task cancellation or ``LSPClient/cancelRequest(_:)``,
    /// both of which send `$/cancelRequest`), or the server answered
    /// `RequestCancelled` (-32800).
    case cancelled
    /// The server answered `ContentModified` (-32801): the document changed while
    /// the request ran, so any answer would have been stale.
    case contentModified
    /// The server answered `ServerCancelled` (-32802). `retriggerRequest` is the
    /// server's hint (from `DiagnosticServerCancellationData`) that asking again
    /// will succeed.
    case serverCancelled(retriggerRequest: Bool)
    /// Any other error response, or a reply that did not decode.
    case failed(JSONRPCError)
    /// The connection closed (server exited) before a reply arrived.
    case connectionClosed

    /// The answer, or `nil` for every non-success state.
    public var value: Value? {
        if case .success(let value) = self { return value }
        return nil
    }

    /// Transform a successful answer, keeping every other state as it is.
    public func map<Other: Sendable>(_ transform: (Value) throws -> Other) -> LSPRequestOutcome<Other> {
        switch self {
        case .success(let value):
            do {
                return .success(try transform(value))
            } catch {
                return .failed(.internalError("Malformed reply: \(error.localizedDescription)"))
            }
        case .unsupported: return .unsupported
        case .timedOut: return .timedOut
        case .cancelled: return .cancelled
        case .contentModified: return .contentModified
        case .serverCancelled(let retrigger): return .serverCancelled(retriggerRequest: retrigger)
        case .failed(let error): return .failed(error)
        case .connectionClosed: return .connectionClosed
        }
    }

    /// Classify an error reply by the LSP-reserved codes.
    static func failure(_ error: JSONRPCError) -> LSPRequestOutcome {
        switch error.code {
        case -32800: return .cancelled
        case -32801: return .contentModified
        case -32802: return .serverCancelled(retriggerRequest: error.data?["retriggerRequest"]?.boolValue ?? false)
        default: return .failed(error)
        }
    }
}

/// Errors ``LSPClient`` throws from its lifecycle methods.
public enum LSPClientError: Error, LocalizedError, Sendable {
    /// `method` got no reply within `timeout`. During startup this is how a server
    /// that is stuck (for example, waiting on a build-server lock another session
    /// holds) reports instead of hanging. The client sent `$/cancelRequest`; the
    /// server process is still running, so tear it down.
    case blocked(method: String, timeout: Duration)

    public var errorDescription: String? {
        switch self {
        case .blocked(let method, let timeout):
            return "The language server did not answer \(method) within \(timeout); it looks blocked"
        }
    }
}

/// A capability the server registered dynamically via `client/registerCapability`.
public struct LSPRegistration: Sendable, Decodable {
    /// The registration id (used again by `client/unregisterCapability`).
    public var id: String
    /// The method the registration enables (e.g. `textDocument/diagnostic`).
    public var method: String
    /// Method-specific options (for diagnostics: `identifier`,
    /// `interFileDependencies`, `workspaceDiagnostics`).
    public var registerOptions: JSONValue?

    public init(id: String, method: String, registerOptions: JSONValue? = nil) {
        self.id = id
        self.method = method
        self.registerOptions = registerOptions
    }
}

/// A `textDocument/diagnostic` (pull diagnostics) report for one document.
///
/// A `.full` report lists every current diagnostic, so empty ``items`` mean the
/// server found nothing. An `.unchanged` report carries no items: it says the
/// diagnostics for ``resultId`` (the id the caller passed as `previousResultId`)
/// still hold.
public struct LSPDocumentDiagnosticReport: Sendable {
    public enum Kind: String, Sendable, Codable {
        case full
        case unchanged
    }

    public var kind: Kind
    /// The id to pass as `previousResultId` on the next pull. Always present for
    /// `.unchanged`; optional for `.full`.
    public var resultId: String?
    /// The diagnostics of a `.full` report; empty for `.unchanged`.
    public var items: [LSPDiagnostic]
    /// Reports for other documents the server re-checked alongside this one
    /// (keyed by `file://` URI). Related reports never nest further.
    public var relatedDocuments: [String: LSPDocumentDiagnosticReport]

    public init(
        kind: Kind, resultId: String? = nil, items: [LSPDiagnostic] = [],
        relatedDocuments: [String: LSPDocumentDiagnosticReport] = [:]
    ) {
        self.kind = kind
        self.resultId = resultId
        self.items = items
        self.relatedDocuments = relatedDocuments
    }
}

extension LSPDocumentDiagnosticReport: Decodable {
    private enum CodingKeys: String, CodingKey { case kind, resultId, items, relatedDocuments }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = try container.decode(Kind.self, forKey: .kind)
        self.resultId = try container.decodeIfPresent(String.self, forKey: .resultId)
        // A full report must list its items (an empty array is the clean answer);
        // a missing or null array is malformed, not "no diagnostics".
        if kind == .full {
            self.items = try container.decode([LSPDiagnostic].self, forKey: .items)
        } else {
            self.items = try container.decodeIfPresent([LSPDiagnostic].self, forKey: .items) ?? []
        }
        self.relatedDocuments = try container.decodeIfPresent(
            [String: LSPDocumentDiagnosticReport].self, forKey: .relatedDocuments) ?? [:]
        if kind == .unchanged && resultId == nil {
            throw DecodingError.dataCorruptedError(
                forKey: .resultId, in: container, debugDescription: "unchanged report without resultId")
        }
    }
}

/// One `workspace/didChangeWatchedFiles` event.
public struct LSPFileEvent: Sendable, Hashable {
    public enum ChangeType: Int, Sendable {
        case created = 1
        case changed = 2
        case deleted = 3
    }

    /// The `file://` URI of the changed file.
    public var uri: String
    public var type: ChangeType

    public init(uri: String, type: ChangeType) {
        self.uri = uri
        self.type = type
    }

    /// An event for a filesystem path.
    public init(path: String, type: ChangeType) {
        self.init(uri: LSPURI.file(path), type: type)
    }
}

/// One event of the work-done progress stream (``LSPClient/progressEvents()``).
public enum LSPProgressEvent: Sendable {
    /// The server created `token` via `window/workDoneProgress/create`; its
    /// `begin` follows.
    case created(token: String)
    /// A `$/progress` `begin`, `report` or `end` for a token. `report` and `end`
    /// carry the title of their `begin`, so a consumer can match on it.
    case progress(LSPProgress)
}
