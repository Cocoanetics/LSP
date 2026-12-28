import Foundation
import JSONFoundation
import JSONRPCPeer
import JSONRPCStdio
import JSONRPCWire

/// A typed LSP client over a launched language server.
///
/// ## What's reused vs. what's here
///
/// The entire JSON-RPC machinery is JSONFoundation's unified runtime — the same
/// stack SwiftACP and SwiftMCP use:
///
/// - **Transport**: ``JSONRPCStdio/ProcessTransport`` spawns the server and pumps
///   its stdio, framing each message as `Content-Length: <n>\r\n\r\n<json>` via
///   ``JSONRPCWire/ContentLengthFraming``. LSP's *only* wire difference from ACP
///   (newline framing) is that one value.
/// - **Peer**: ``JSONRPCPeer/JSONRPCPeer`` correlates requests with responses by
///   `id`, dispatches server-initiated requests, and routes notifications —
///   skipping the unsolicited `window/logMessage`/`$/progress` traffic that would
///   otherwise be mistaken for a reply (the gotcha `probe.py` works around by
///   hand).
///
/// So this type is just LSP *semantics*: the lifecycle handshake and the typed
/// interrogation methods. It mirrors SwiftACP's `ACPAgentConnection`. The client
/// owns the read loop (the peer runs in push mode) so that requests it must be
/// able to cancel — pull diagnostics, bounded `initialize`/`shutdown`, anything
/// sent through ``request(_:params:timeout:)`` — carry ids it allocated, which
/// `$/cancelRequest` can name.
///
/// For an embedded client (pull diagnostics instead of push):
///
/// ```swift
/// _ = try await client.initialize(
///     rootURI: LSPURI.file(projectDir),
///     initializationOptions: ["backgroundIndexing": true],
///     capabilities: LSPClient.pullDiagnosticsCapabilities,
///     timeout: .seconds(60))
/// try await client.initialized()
/// guard await client.waitForPullDiagnostics(timeout: .seconds(30))
/// else { ... }
/// try await client.syncDocument(path: file)
/// switch await client.pullDiagnostics(path: file) { case .success(let report): ... }
/// ```
///
/// ```swift
/// let client = try LSPClient(launch: LSPServer.sourceKit())
/// await client.start()
/// _ = try await client.initialize(rootURI: LSPURI.file(projectDir))
/// try await client.initialized()
/// try await client.didOpen(path: file)
/// let symbols = try await client.documentSymbol(path: file)
/// await client.shutdownAndExit()
/// ```
public actor LSPClient {
    private let rpc: JSONRPCPeer
    private let transport: any JSONRPCMessageTransport
    /// The server process, when this client launched one (nil for an injected
    /// transport).
    private let process: ProcessTransport<ContentLengthFraming>?
    private var readTask: Task<Void, Never>?
    private var logHandler: (@Sendable (LSPLogMessage) -> Void)?
    private var diagnosticsHandler: (@Sendable (LSPPublishDiagnostics) -> Void)?
    private var progressHandler: (@Sendable (LSPProgress) -> Void)?

    /// Open documents, keyed by normalized path → current version (for `didChange`).
    private var openDocuments: [String: Int] = [:]
    /// The most recent diagnostics the server pushed per normalized path.
    private var latestDiagnostics: [String: [LSPDiagnostic]] = [:]
    /// Count of `publishDiagnostics` notifications received per path — lets
    /// `diagnostics(forPath:)` tell a fresh publish from a stale one and wait for the
    /// stream to settle (the semantic pass refines the syntactic one).
    private var diagnosticsPublishCount: [String: Int] = [:]

    /// Requests whose ids this client allocated (string ids, so they never collide
    /// with the peer's integer ids). A reply is matched here before the peer sees it.
    private var ownedRequests: [String: OwnedRequest] = [:]
    private var nextOwnedID = 0
    /// Capability names from the `initialize` result (static registrations).
    private var serverCapabilityNames: Set<String> = []
    /// The static `diagnosticProvider` options from `initialize` (its `identifier`).
    private var staticDiagnosticOptions: JSONValue?
    /// Dynamic registrations from `client/registerCapability`, by registration id.
    private var dynamicRegistrations: [String: LSPRegistration] = [:]
    private var refreshCount = 0
    /// Live progress per token: its `begin` (title) updated by later `report`s.
    private var liveProgress: [String: LSPProgress] = [:]
    private var progressSubscribers: [UUID: AsyncStream<LSPProgressEvent>.Continuation] = [:]
    private var conditionWaiters: [Int: ConditionWaiter] = [:]
    private var nextWaiterID = 0
    private var processExit: ProcessExit?
    private var isConnectionClosed = false

    private struct OwnedRequest {
        var method: String
        var outcome: LSPRequestOutcome<JSONValue>?
        var continuation: CheckedContinuation<LSPRequestOutcome<JSONValue>, Never>?
    }

    private struct ConditionWaiter {
        var isSatisfied: () -> Bool
        /// Keep waiting after the connection closes (waits on process exit).
        var outlivesConnection: Bool
        var continuation: CheckedContinuation<Bool, Never>
    }

    /// Spawn `launch` and build the peer over a `Content-Length`-framed stdio
    /// transport. Throws if the server process can't be launched.
    public init(launch: ProcessLaunch) throws {
        let process = try ProcessTransport(launch: launch, framing: ContentLengthFraming())
        self.process = process
        self.transport = process
        self.rpc = JSONRPCPeer(sink: process)
    }

    /// Drive a server over an already-connected transport — an in-process server,
    /// a socket, or a scripted fake in tests. The client launches nothing, so
    /// ``processIdentifier`` is 0 and teardown only closes the transport.
    public init(transport: any JSONRPCMessageTransport) {
        self.process = nil
        self.transport = transport
        self.rpc = JSONRPCPeer(sink: transport)
    }

    /// The server's process id (for diagnostics / killing), or 0 when the client
    /// was built over an injected transport.
    public var processIdentifier: Int32 { process?.processIdentifier ?? 0 }

    /// Observe the server's `window/logMessage` notifications (its diagnostics about
    /// itself, distinct from source diagnostics). Install before ``start()`` to catch
    /// the earliest messages; later installs only see what arrives after. Pass `nil`
    /// to stop.
    public func setLogHandler(_ handler: (@Sendable (LSPLogMessage) -> Void)?) {
        logHandler = handler
    }

    /// Observe `textDocument/publishDiagnostics` — the source warnings/errors the
    /// server pushes for open documents. Install before ``start()`` to catch the
    /// first publish; later installs only see what arrives after. Pass `nil` to stop.
    public func setDiagnosticsHandler(_ handler: (@Sendable (LSPPublishDiagnostics) -> Void)?) {
        diagnosticsHandler = handler
    }

    /// Observe `$/progress` work-done progress — `sourcekit-lsp` streams these for
    /// background indexing (begin → report* → end), with a percentage when it knows
    /// one. Drive a progress bar from this. Install before ``start()`` so the `begin`
    /// isn't missed. Pass `nil` to stop.
    public func setProgressHandler(_ handler: (@Sendable (LSPProgress) -> Void)?) {
        progressHandler = handler
    }

    /// Begin reading inbound messages. Call once, before `initialize`.
    ///
    /// Every server-initiated request is acknowledged with a null success, as the
    /// spec allows for these. Along the way the client records what the requests
    /// carry: `client/registerCapability` / `unregisterCapability` (see
    /// ``registrations``), `window/workDoneProgress/create` (see
    /// ``progressEvents()``) and `workspace/diagnostic/refresh` (see
    /// ``waitForDiagnosticRefresh(after:timeout:)``).
    public func start() async {
        guard readTask == nil else { return }
        await rpc.setHandlers(
            // Server requests are recorded in the read loop below, in arrival order;
            // the peer only acknowledges them.
            request: { _, _ in .success(.null) },
            notification: { [weak self] method, params in
                await self?.handleNotification(method: method, params: params)
            })
        if let process {
            Task { [weak self] in
                let exit = await process.waitForExit()
                await self?.recordExit(exit)
            }
        }
        // The client owns the read loop (the peer runs in push mode) so replies to
        // its own string-id requests are correlated here, and everything else goes
        // to the peer in arrival order.
        let stream = transport.makeInboundStream()
        let rpc = self.rpc
        readTask = Task { [weak self] in
            do {
                for try await message in stream {
                    if message.isReply, case .string(let key)? = message.id,
                       let outcome = message.replyOutcome {
                        await self?.resolveOwnedReply(key: key, outcome: outcome)
                    } else {
                        if case .request(let request) = message {
                            await self?.handleServerRequest(method: request.method, params: request.params)
                        }
                        await rpc.ingest(message)
                    }
                }
            } catch {
                // A read error ends the connection like EOF does.
            }
            await self?.handleStreamEnd()
        }
    }

    // MARK: - Lifecycle

    /// Capabilities to merge into `initialize` (its `capabilities:` argument) for
    /// pull diagnostics: `textDocument/diagnostic` with dynamic registration and
    /// related documents, `workspace/diagnostic/refresh`, and dynamically
    /// registered watched files. `sourcekit-lsp` registers pull diagnostics via
    /// `client/registerCapability` rather than advertising `diagnosticProvider`.
    ///
    /// Opt-in because a server that is told the client pulls may stop pushing
    /// `publishDiagnostics` — which ``diagnostics(forPath:text:prepareIndex:firstPublish:quiet:cap:)``
    /// relies on.
    public static let pullDiagnosticsCapabilities: JSONValue = [
        "textDocument": [
            "diagnostic": ["dynamicRegistration": true, "relatedDocumentSupport": true]
        ],
        "workspace": [
            "diagnostics": ["refreshSupport": true],
            "didChangeWatchedFiles": ["dynamicRegistration": true]
        ]
    ]

    /// `initialize` request → the server's capabilities. `rootURI` should be a real
    /// `file://` URI to the project so the server indexes it (see
    /// ``enclosingProjectRoot(for:)``).
    ///
    /// - Parameters:
    ///   - initializationOptions: Sent as-is as the server-specific
    ///     `initializationOptions` (for `sourcekit-lsp`: e.g. `swiftPM` scratch
    ///     path or `backgroundIndexing`). Omitted when `nil`. Note that current
    ///     `sourcekit-lsp` ignores `index.indexStorePath`/`indexDatabasePath` here —
    ///     those come from the build server.
    ///   - capabilities: Client capabilities deep-merged over LSPKit's defaults
    ///     (objects merge key by key; anything else replaces). See
    ///     ``pullDiagnosticsCapabilities``.
    ///   - timeout: When set, a server that doesn't answer within it throws
    ///     ``LSPClientError/blocked(method:timeout:)`` instead of hanging.
    @discardableResult
    public func initialize(
        rootURI: String?,
        clientName: String = "lspkit",
        clientVersion: String = LSPKit.version,
        initializationOptions: JSONValue? = nil,
        capabilities: JSONValue? = nil,
        timeout: Duration? = nil
    ) async throws -> LSPInitializeResult {
        // Advertise every `SymbolKind` we understand (the full spec set, 1…26).
        // Without this a strict server assumes the legacy default (1…18) and
        // downgrades newer kinds like `Struct`/`EnumMember`/`Operator` to `File` —
        // so declaring the value set keeps kinds faithful across servers, not just
        // `sourcekit-lsp`. Derived from the enum so the two never drift.
        let symbolKind: JSONValue = [
            "valueSet": .array(LSPSymbolKind.allCases.map { .integer($0.rawValue) })
        ]
        let defaultCapabilities: JSONValue = [
            "textDocument": [
                "documentSymbol": [
                    "hierarchicalDocumentSymbolSupport": true,
                    "symbolKind": symbolKind
                ],
                "hover": ["contentFormat": ["markdown", "plaintext"]],
                "definition": ["linkSupport": true],
                "publishDiagnostics": ["relatedInformation": true]
            ],
            "workspace": ["symbol": ["symbolKind": symbolKind]],
            // Opt in to server-initiated work-done progress so `sourcekit-lsp`
            // creates an indexing token and streams `$/progress` we can render.
            "window": ["workDoneProgress": true]
        ]
        var params: [String: JSONValue] = [
            "processId": .integer(Int(ProcessInfo.processInfo.processIdentifier)),
            "rootUri": rootURI.map { JSONValue.string($0) } ?? .null,
            "clientInfo": ["name": .string(clientName), "version": .string(clientVersion)],
            "capabilities": capabilities.map { Self.deepMerge(defaultCapabilities, $0) } ?? defaultCapabilities
        ]
        if let initializationOptions {
            params["initializationOptions"] = initializationOptions
        }
        let raw = try await lifecycleRequest("initialize", .object(params), timeout: timeout)
        let result = try raw.decoded(LSPInitializeResult.self)
        serverCapabilityNames = Set(result.capabilityNames)
        staticDiagnosticOptions = raw["capabilities"]?["diagnosticProvider"]
        return result
    }

    /// Initialize SourceKit-LSP with typed server options. The raw JSON overload
    /// remains available for other servers and additional SourceKit options.
    @discardableResult
    public func initialize(
        rootURI: String?, sourceKitOptions: LSPSourceKitInitializationOptions,
        clientName: String = "lspkit", clientVersion: String = LSPKit.version,
        capabilities: JSONValue? = nil, timeout: Duration? = nil
    ) async throws -> LSPInitializeResult {
        try await initialize(
            rootURI: rootURI, clientName: clientName, clientVersion: clientVersion,
            initializationOptions: sourceKitOptions.jsonValue, capabilities: capabilities, timeout: timeout)
    }

    /// Retrieve per-document compiler settings, optionally ensuring the target
    /// is prepared. The document need not be open. Requires SourceKit-LSP's
    /// experimental `sourcekit-options-request` feature (opt in at initialization).
    /// This explicit call probes support; no progress or diagnostic report is
    /// used to infer readiness. Unsupported, fallback, missing preparation and
    /// all failure outcomes leave readiness unknown.
    ///
    /// The modern method is tried first; only MethodNotFound retries the legacy
    /// `workspace/_sourceKitOptions` spelling. Both share one timeout budget.
    public func sourceKitOptions(
        path: String, target: String? = nil, prepareTarget: Bool = true,
        allowFallbackSettings: Bool = true, timeout: Duration? = .seconds(60)
    ) async -> LSPRequestOutcome<LSPSourceKitOptions> {
        var params: [String: JSONValue] = [
            "textDocument": ["uri": .string(LSPURI.file(path))],
            "prepareTarget": .bool(prepareTarget),
            "allowFallbackSettings": .bool(allowFallbackSettings)
        ]
        if let target { params["target"] = .string(target) }
        let deadline = timeout.map { ContinuousClock.now + $0 }
        var outcome = await request(
            "sourcekit/workspace/sourceKitOptions", params: .object(params), timeout: timeout)
        if case .failed(let error) = outcome, error.code == -32601 {
            if Task.isCancelled { return .cancelled }
            let remaining = deadline.map { ContinuousClock.now.duration(to: $0) }
            if let remaining, remaining <= .zero { return .timedOut }
            outcome = await request("workspace/_sourceKitOptions", params: .object(params), timeout: remaining)
        }
        if case .failed(let error) = outcome, error.code == -32601 { return .unsupported }
        return outcome.map { try $0.decoded(LSPSourceKitOptions.self) }
    }

    /// Objects merge key by key (recursively); any other `overlay` value replaces
    /// `base`.
    static func deepMerge(_ base: JSONValue, _ overlay: JSONValue) -> JSONValue {
        guard case .object(var merged) = base, case .object(let overlayObject) = overlay else {
            return overlay
        }
        for (key, value) in overlayObject {
            merged[key] = merged[key].map { deepMerge($0, value) } ?? value
        }
        return .object(merged)
    }

    /// A lifecycle request that throws like the peer did (the server's
    /// ``JSONFoundation/JSONRPCError``, ``JSONRPCPeer/JSONRPCPeerError/closed``,
    /// `CancellationError`), plus ``LSPClientError/blocked(method:timeout:)`` when
    /// `timeout` passes without a reply.
    private func lifecycleRequest(_ method: String, _ params: JSONValue?, timeout: Duration?) async throws -> JSONValue {
        switch await request(method, params: params, timeout: timeout) {
        case .success(let value): return value
        case .timedOut: throw LSPClientError.blocked(method: method, timeout: timeout ?? .zero)
        case .cancelled: throw CancellationError()
        case .connectionClosed: throw JSONRPCPeerError.closed
        case .contentModified: throw JSONRPCError(code: -32801, message: "Content modified")
        case .serverCancelled: throw JSONRPCError(code: -32802, message: "Server cancelled")
        case .unsupported: throw JSONRPCError.methodNotFound(method)
        case .failed(let error): throw error
        }
    }

    /// `initialized` notification — completes the handshake. Required before any
    /// normal request.
    public func initialized() async throws {
        try await notify("initialized", [:])
    }

    /// `workspace/synchronize` with `index: true` — `sourcekit-lsp`'s request to wait
    /// until its build graph is current *and* background indexing has finished before
    /// returning. A deterministic "the index is ready" signal: no polling, no timers
    /// — you `await` it and it returns when indexing has drained (immediately if the
    /// index is already up to date). Supersedes the older `workspace/_pollIndex`; not
    /// LSP spec, but it's the hook `sourcekit-lsp`'s own tests use.
    public func waitForIndex() async throws {
        _ = try await request("workspace/synchronize", ["index": .bool(true)])
    }

    /// ``waitForIndex()`` with a deadline: on timeout (or task cancellation) the
    /// client sends `$/cancelRequest` for the `workspace/synchronize` it owns, so
    /// the server can stop the work rather than only the local wait ending.
    public func waitForIndex(timeout: Duration) async -> LSPRequestOutcome<Void> {
        await request("workspace/synchronize", params: ["index": .bool(true)], timeout: timeout).map { _ in }
    }

    /// `shutdown` request then `exit` notification — the orderly teardown — and
    /// close the transport (terminating the process).
    ///
    /// Bounded: `shutdown` gets `timeout` to answer and the process as long again
    /// to exit, after which it is terminated. With `terminateProcessTree`, the
    /// server's descendants found at the start of teardown (such as `sourcekit-lsp`'s
    /// `swift-package experimental-build-server`, which runs in its own process
    /// group) are then terminated too, group by group, if they outlived it.
    public func shutdownAndExit(timeout: Duration = .seconds(5), terminateProcessTree: Bool = true) async {
        let serverPID = processIdentifier
        let tree = terminateProcessTree && serverPID > 0 ? LSPProcessTree.descendants(of: serverPID) : []
        if !isConnectionClosed {
            _ = await request("shutdown", params: nil, timeout: timeout)
            try? await notify("exit", nil)
        }
        if process != nil, processExit == nil {
            _ = await waitUntil(timeout: timeout, outlivesConnection: true) { self.processExit != nil }
        }
        transport.close()
        await rpc.close()
        if process != nil, processExit == nil, !(await waitUntil(timeout: .seconds(1), outlivesConnection: true) { self.processExit != nil }) {
            LSPProcessTree.forceKill(serverPID)
        }
        await LSPProcessTree.terminate(tree)
    }

    /// Suspend until the server process exits. With an injected transport, returns
    /// a zero exit once the connection closes.
    @discardableResult
    public func waitForExit() async -> ProcessExit {
        if let process { return await process.waitForExit() }
        await readTask?.value
        return ProcessExit(code: 0, reason: .exit)
    }

    // MARK: - Documents

    /// `textDocument/didOpen` — hand the server the file's text so it can answer
    /// queries against the in-memory copy (the server does *not* read disk for
    /// open documents). `text` defaults to the file's current contents on disk.
    /// Records the document as open (so ``syncDocument(path:text:)`` can version
    /// later edits) and invalidates any previously published diagnostics for it.
    public func didOpen(
        path: String, languageId: String? = nil, version: Int = 1, text: String? = nil
    ) async throws {
        let source = try text ?? String(contentsOfFile: path, encoding: .utf8)
        let params: JSONValue = [
            "textDocument": [
                "uri": .string(LSPURI.file(path)),
                "languageId": .string(languageId ?? lspLanguageId(forPath: path)),
                "version": .integer(version),
                "text": .string(source)
            ]
        ]
        try await notify("textDocument/didOpen", params)
        let key = Self.documentKey(path)
        openDocuments[key] = version
        latestDiagnostics[key] = nil
    }

    /// `textDocument/didChange` with a full-document replacement — push new `text`
    /// (default: the file's current disk contents) so the server re-checks against
    /// the edited content. `version` must increase across edits to the same document.
    /// Updates the version bookkeeping and invalidates the previously published
    /// diagnostics, which described the old content.
    public func didChange(path: String, version: Int, text: String? = nil) async throws {
        let source = try text ?? String(contentsOfFile: path, encoding: .utf8)
        let params: JSONValue = [
            "textDocument": ["uri": .string(LSPURI.file(path)), "version": .integer(version)],
            "contentChanges": [["text": .string(source)]]
        ]
        try await notify("textDocument/didChange", params)
        let key = Self.documentKey(path)
        openDocuments[key] = version
        latestDiagnostics[key] = nil
    }

    /// `textDocument/didClose` — and drop the document's local bookkeeping.
    public func didClose(path: String) async throws {
        let key = Self.documentKey(path)
        openDocuments[key] = nil
        latestDiagnostics[key] = nil
        diagnosticsPublishCount[key] = nil
        let params: JSONValue = ["textDocument": ["uri": .string(LSPURI.file(path))]]
        try await notify("textDocument/didClose", params)
    }

    /// Open `path` if new, or `didChange` it to the current disk contents if already
    /// open (bumping the version) — leaving the server's in-memory copy in sync with
    /// disk. Returns the normalized document key.
    @discardableResult
    public func syncDocument(path: String, text: String? = nil) async throws -> String {
        let key = Self.documentKey(path)
        if let version = openDocuments[key] {
            try await didChange(path: path, version: version + 1, text: text)
        } else {
            try await didOpen(path: path, text: text)
        }
        return key
    }

    /// `workspace/didChangeWatchedFiles` — tell the server that files changed on
    /// disk outside the open documents (a saved edit in another module, a new
    /// file). Without it, dependents of a saved API change keep their old view.
    public func didChangeWatchedFiles(_ changes: [LSPFileEvent]) async throws {
        let events: [JSONValue] = changes.map { ["uri": .string($0.uri), "type": .integer($0.type.rawValue)] }
        try await notify("workspace/didChangeWatchedFiles", ["changes": .array(events)])
    }

    // MARK: - Interrogation

    /// `textDocument/documentSymbol` — the file's hierarchical symbol tree.
    public func documentSymbol(path: String) async throws -> [LSPDocumentSymbol] {
        let params: JSONValue = ["textDocument": ["uri": .string(LSPURI.file(path))]]
        let result = try await request("textDocument/documentSymbol", params)
        if case .null = result { return [] }
        return try result.decoded([LSPDocumentSymbol].self)
    }

    /// `workspace/symbol` — a project-wide, index-backed fuzzy search by name,
    /// returning every matching symbol as `{ name, kind, location }`. Unlike the
    /// `textDocument/*` queries it needs no `didOpen` and no position: it reads the
    /// background index, so it's the natural *name → location* entry point.
    ///
    /// The index builds asynchronously after `initialize`, so an early call on a
    /// cold project can return fewer results (or none) before indexing settles —
    /// retry, or drive it through a readiness wait at the call site.
    public func workspaceSymbol(_ query: String) async throws -> [LSPSymbolInformation] {
        let params: JSONValue = ["query": .string(query)]
        let result = try await request("workspace/symbol", params)
        if case .null = result { return [] }
        return try result.decoded([LSPSymbolInformation].self)
    }

    /// `textDocument/hover` at a 0-based `(line, character)` (UTF-16 column).
    public func hover(path: String, line: Int, character: Int) async throws -> LSPHover? {
        let result = try await request(
            "textDocument/hover", positionParams(path: path, line: line, character: character))
        if case .null = result { return nil }
        return try result.decoded(LSPHover.self)
    }

    /// `textDocument/definition` — where the symbol at the 0-based `(line,
    /// character)` (UTF-16 column) is defined. Servers may answer with `Location`,
    /// `Location[]`, or `LocationLink[]`; all three are normalized to ``LSPLocation``.
    public func definition(path: String, line: Int, character: Int) async throws -> [LSPLocation] {
        let result = try await request(
            "textDocument/definition", positionParams(path: path, line: line, character: character))
        return Self.locations(from: result)
    }

    /// `textDocument/references` — uses of the symbol at the 0-based `(line,
    /// character)` (UTF-16 column). Cross-file results depend on the background
    /// index being ready, so early calls may return fewer than expected.
    public func references(
        path: String, line: Int, character: Int, includeDeclaration: Bool = true
    ) async throws -> [LSPLocation] {
        var params = positionParams(path: path, line: line, character: character)
        if case .object(var object) = params {
            object["context"] = ["includeDeclaration": .bool(includeDeclaration)]
            params = .object(object)
        }
        let result = try await request("textDocument/references", params)
        return Self.locations(from: result)
    }

    // MARK: - Diagnostics

    /// Open (or update) `path` and return the diagnostics the server publishes for
    /// it — the syntax *and* semantic errors of an in-memory type-check, no build
    /// required. sourcekit-lsp prepares the file's target on demand and pushes
    /// `publishDiagnostics` (a syntactic pass, then a refined semantic one); this
    /// waits until that stream settles (`quiet` with no new publish), capped at
    /// `cap`. A server that publishes *nothing* for the document (it can't associate
    /// the file with a target) is given up on after `firstPublish` — silence is
    /// then reported as no diagnostics, not proof the file is clean.
    ///
    /// `prepareIndex` additionally blocks on a full `workspace/synchronize` first —
    /// only worth it when cross-module resolution matters and you can pay the index
    /// cost; for a quick "did my edit break this file" check, leave it off.
    public func diagnostics(
        forPath path: String, text: String? = nil, prepareIndex: Bool = false,
        firstPublish: Duration = .seconds(3),
        quiet: Duration = .milliseconds(700), cap: Duration = .seconds(30)
    ) async throws -> [LSPDiagnostic] {
        let key = try await syncDocument(path: path, text: text)
        if prepareIndex { try await waitForIndex() }
        return await diagnosticsAfterSettling(key: key, firstPublish: firstPublish, quiet: quiet, cap: cap)
    }

    /// Poll for `publishDiagnostics` activity on `key` until it goes quiet (no new
    /// publish for `quiet`) after at least one has arrived, or `cap` is hit. Push
    /// diagnostics have no "final" signal, so a settle is the honest wait. If no
    /// publish arrives at all within `firstPublish`, give up early — the server is
    /// staying silent for this document.
    private func diagnosticsAfterSettling(
        key: String, firstPublish: Duration, quiet: Duration, cap: Duration
    ) async -> [LSPDiagnostic] {
        let step: Duration = .milliseconds(200)
        var elapsed: Duration = .zero
        var quietFor: Duration = .zero
        var lastCount = diagnosticsPublishCount[key] ?? 0
        var sawPublish = latestDiagnostics[key] != nil
        while elapsed < cap {
            try? await Task.sleep(for: step)
            elapsed += step
            let count = diagnosticsPublishCount[key] ?? 0
            if count != lastCount {
                lastCount = count
                sawPublish = true
                quietFor = .zero
            } else if sawPublish {
                quietFor += step
                if quietFor >= quiet { break }
            } else if elapsed >= firstPublish {
                break
            }
        }
        return latestDiagnostics[key] ?? []
    }

    // MARK: - Pull diagnostics

    /// `textDocument/diagnostic` — ask for the diagnostics of an open document
    /// (open it first with ``syncDocument(path:text:)``). Needs the server to
    /// support pull diagnostics: initialize with ``pullDiagnosticsCapabilities``
    /// and await ``waitForPullDiagnostics(timeout:)`` first. Without support this
    /// returns `.unsupported` and sends nothing.
    ///
    /// Only `.success` with a `.full` report and no items means "no diagnostics".
    /// A deadline, cancellation, a server cancellation or error are separate
    /// outcomes. A server may still answer from state that is not yet current —
    /// before the file's target is prepared (see ``sourceKitOptions(path:target:prepareTarget:allowFallbackSettings:timeout:)``) or before a
    /// pending ``waitForDiagnosticRefresh(after:timeout:)``.
    ///
    /// - Parameters:
    ///   - previousResultId: The `resultId` of the last report for this document;
    ///     the server may answer `.unchanged` when nothing changed since.
    ///   - identifier: The provider's `identifier`; defaults to the one the server
    ///     registered dynamically, else the one in its static `diagnosticProvider`.
    ///   - timeout: When it passes, `$/cancelRequest` is sent and `.timedOut` returned.
    public func pullDiagnostics(
        path: String, previousResultId: String? = nil, identifier: String? = nil,
        timeout: Duration? = .seconds(60)
    ) async -> LSPRequestOutcome<LSPDocumentDiagnosticReport> {
        let method = "textDocument/diagnostic"
        guard supportsPullDiagnostics else { return .unsupported }
        let registration = registrations.first { $0.method == method }
        var params: [String: JSONValue] = ["textDocument": ["uri": .string(LSPURI.file(path))]]
        if let previousResultId { params["previousResultId"] = .string(previousResultId) }
        let registeredIdentifier = registration?.registerOptions?["identifier"]?.stringValue
            ?? staticDiagnosticOptions?["identifier"]?.stringValue
        if let identifier = identifier ?? registeredIdentifier {
            params["identifier"] = .string(identifier)
        }
        return await request(method, params: .object(params), timeout: timeout)
            .map { try $0.decoded(LSPDocumentDiagnosticReport.self) }
    }

    // MARK: - Registrations, refresh, progress

    /// The capabilities the server has registered dynamically and not yet
    /// unregistered.
    public var registrations: [LSPRegistration] {
        dynamicRegistrations.values.sorted { $0.id < $1.id }
    }

    /// Wait until the server has registered `method` via `client/registerCapability`
    /// (static capabilities from `initialize` don't count). Returns `false` if
    /// `timeout` passes first.
    public func waitForRegistration(method: String, timeout: Duration?) async -> Bool {
        await waitUntil(timeout: timeout) {
            self.dynamicRegistrations.values.contains { $0.method == method }
        }
    }

    /// Whether the server takes `textDocument/diagnostic`: it advertised
    /// `diagnosticProvider` in `initialize` or registered the method dynamically.
    public var supportsPullDiagnostics: Bool {
        serverCapabilityNames.contains("diagnosticProvider")
            || dynamicRegistrations.values.contains { $0.method == "textDocument/diagnostic" }
    }

    /// Wait until ``supportsPullDiagnostics`` holds. Servers differ: some
    /// advertise pull diagnostics statically, `sourcekit-lsp` may register them
    /// via `client/registerCapability` after `initialized`. Returns `false` if
    /// `timeout` passes first.
    public func waitForPullDiagnostics(timeout: Duration?) async -> Bool {
        await waitUntil(timeout: timeout) { self.supportsPullDiagnostics }
    }

    /// How many `workspace/diagnostic/refresh` requests the server has sent so far.
    /// Read it before a change, then pass it to
    /// ``waitForDiagnosticRefresh(after:timeout:)``.
    public var diagnosticRefreshCount: Int { refreshCount }

    /// Wait until the server sends `workspace/diagnostic/refresh` — its signal that
    /// earlier pull results are stale and the next pull reflects the change —
    /// more than `count` times in total. Returns `false` if `timeout` passes first.
    public func waitForDiagnosticRefresh(after count: Int, timeout: Duration?) async -> Bool {
        await waitUntil(timeout: timeout) { self.refreshCount > count }
    }

    /// Work-done progress in flight, by token: the `begin` (with its title),
    /// updated by later `report`s. A token leaves on `end`.
    public var activeProgress: [String: LSPProgress] { liveProgress }

    /// A stream of `window/workDoneProgress/create` tokens and `$/progress`
    /// events from now on. Each call returns an independent stream; it finishes
    /// when the connection closes or the consumer stops iterating. Combine with
    /// ``activeProgress`` for what began before subscribing.
    public func progressEvents() -> AsyncStream<LSPProgressEvent> {
        let (stream, continuation) = AsyncStream<LSPProgressEvent>.makeStream()
        if isConnectionClosed {
            continuation.finish()
            return stream
        }
        let id = UUID()
        progressSubscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeProgressSubscriber(id) }
        }
        return stream
    }

    private func removeProgressSubscriber(_ id: UUID) {
        progressSubscribers[id] = nil
    }

    private func publishProgress(_ event: LSPProgressEvent) {
        for continuation in progressSubscribers.values { continuation.yield(event) }
    }

    // MARK: - Owned requests

    /// Send `method` with an id this client owns and wait for its outcome. On
    /// `timeout` or task cancellation the client sends `$/cancelRequest` for the id
    /// and returns `.timedOut` / `.cancelled`; a reply that arrives later is
    /// dropped. Never throws: every way the request can end is an outcome.
    public func request(
        _ method: String, params: JSONValue?, timeout: Duration?
    ) async -> LSPRequestOutcome<JSONValue> {
        let id: LSPRequestID
        do {
            id = try sendOwnedRequest(method, params: params)
        } catch {
            return .connectionClosed
        }
        return await response(to: id, timeout: timeout)
    }

    /// Send `method` and return its id without waiting, for a caller that wants to
    /// cancel it explicitly (``cancelRequest(_:)``). Collect the outcome with
    /// ``response(to:timeout:)``.
    public func sendOwnedRequest(_ method: String, params: JSONValue?) throws -> LSPRequestID {
        guard !isConnectionClosed else { throw JSONRPCPeerError.closed }
        nextOwnedID += 1
        let key = "lspkit-\(nextOwnedID)"
        ownedRequests[key] = OwnedRequest(method: method)
        do {
            try transport.send(.request(id: .string(key), method: method, params: params))
        } catch {
            ownedRequests[key] = nil
            throw error
        }
        return LSPRequestID(key)
    }

    /// Wait for the outcome of a request sent with ``sendOwnedRequest(_:params:)``.
    /// Each id's outcome can be collected once; an unknown or already-collected id
    /// yields `.failed`.
    public func response(to id: LSPRequestID, timeout: Duration?) async -> LSPRequestOutcome<JSONValue> {
        let key = id.rawValue
        guard let entry = ownedRequests[key], entry.continuation == nil else {
            return .failed(.invalidRequest("Not a pending owned request: \(key)"))
        }
        if let outcome = entry.outcome {
            ownedRequests[key] = nil
            return outcome
        }
        if let timeout {
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.finishOwned(key: key, with: .timedOut, sendCancel: true)
            }
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Cancelled before the continuation was registered: onCancel found
                // nothing to finish, so finish (and cancel remotely) here.
                if Task.isCancelled { finishOwned(key: key, with: .cancelled, sendCancel: true) }
                if let outcome = ownedRequests[key]?.outcome {
                    ownedRequests[key] = nil
                    continuation.resume(returning: outcome)
                    return
                }
                guard ownedRequests[key] != nil else {
                    continuation.resume(returning: .connectionClosed)
                    return
                }
                ownedRequests[key]?.continuation = continuation
            }
        } onCancel: {
            Task { await self.finishOwned(key: key, with: .cancelled, sendCancel: true) }
        }
    }

    /// The ids of owned requests that have not been answered yet.
    public var pendingRequestIDs: [LSPRequestID] {
        ownedRequests.filter { $0.value.outcome == nil }.keys.sorted().map(LSPRequestID.init)
    }

    /// Send `$/cancelRequest` for an owned request that is still pending, and
    /// complete it as `.cancelled`. Returns `false` (and sends nothing) for an id
    /// this client does not own or that already completed.
    @discardableResult
    public func cancelRequest(_ id: LSPRequestID) -> Bool {
        finishOwned(key: id.rawValue, with: .cancelled, sendCancel: true)
    }

    /// Complete a pending owned request, unless it already completed.
    @discardableResult
    private func finishOwned(key: String, with outcome: LSPRequestOutcome<JSONValue>, sendCancel: Bool) -> Bool {
        guard var entry = ownedRequests[key], entry.outcome == nil else { return false }
        if sendCancel {
            try? transport.send(.notification(method: "$/cancelRequest", params: ["id": .string(key)]))
        }
        if let continuation = entry.continuation {
            ownedRequests[key] = nil
            continuation.resume(returning: outcome)
        } else {
            entry.outcome = outcome
            ownedRequests[key] = entry
        }
        return true
    }

    private func resolveOwnedReply(key: String, outcome: Result<JSONValue?, JSONRPCError>) {
        switch outcome {
        case .success(let value):
            finishOwned(key: key, with: .success(value ?? .null), sendCancel: false)
        case .failure(let error):
            finishOwned(key: key, with: .failure(error), sendCancel: false)
        }
    }

    // MARK: - Waiting

    /// Suspend until `isSatisfied` holds (re-checked whenever server-driven state
    /// changes), `timeout` passes, the connection closes (unless
    /// `outlivesConnection`), or the task is cancelled. Returns whether it held.
    private func waitUntil(
        timeout: Duration?, outlivesConnection: Bool = false, _ isSatisfied: @escaping () -> Bool
    ) async -> Bool {
        if isSatisfied() { return true }
        if isConnectionClosed && !outlivesConnection { return false }
        nextWaiterID += 1
        let id = nextWaiterID
        if let timeout {
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.resolveWaiter(id, false)
            }
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                conditionWaiters[id] = ConditionWaiter(
                    isSatisfied: isSatisfied, outlivesConnection: outlivesConnection, continuation: continuation)
            }
        } onCancel: {
            Task { await self.resolveWaiter(id, false) }
        }
    }

    private func resolveWaiter(_ id: Int, _ result: Bool) {
        conditionWaiters.removeValue(forKey: id)?.continuation.resume(returning: result)
    }

    /// Re-check every waiter after a state change.
    private func signalWaiters() {
        for (id, waiter) in conditionWaiters where waiter.isSatisfied() {
            resolveWaiter(id, true)
        }
    }

    /// A normalized filesystem-path key so `file://` URIs and plain paths that point
    /// at the same file collapse to one document identity.
    static func documentKey(_ pathOrURI: String) -> String {
        let path = LSPURI.path(pathOrURI) ?? pathOrURI
        return (path as NSString).standardizingPath
    }

    // MARK: - Plumbing

    private func positionParams(path: String, line: Int, character: Int) -> JSONValue {
        [
            "textDocument": ["uri": .string(LSPURI.file(path))],
            "position": ["line": .integer(line), "character": .integer(character)]
        ]
    }

    private func request(_ method: String, _ params: JSONValue?) async throws -> JSONValue {
        try await rpc.sendRequest(method: method, params: params)
    }

    private func notify(_ method: String, _ params: JSONValue?) async throws {
        try await rpc.sendNotification(method: method, params: params)
    }

    /// Normalize a `definition`/`references` result (`Location` | `Location[]` |
    /// `LocationLink[]` | `null`) into a flat `[LSPLocation]`.
    static func locations(from result: JSONValue) -> [LSPLocation] {
        if case .null = result { return [] }
        if let single = try? result.decoded(LSPLocation.self) { return [single] }
        if let many = try? result.decoded([LSPLocation].self) { return many }
        if let links = try? result.decoded([LSPLocationLink].self) { return links.map(\.asLocation) }
        return []
    }

    private func handleNotification(method: String, params: JSONValue?) async {
        switch method {
        case "window/logMessage":
            if let params, let message = try? params.decoded(LSPLogMessage.self) {
                logHandler?(message)
            }
        case "textDocument/publishDiagnostics":
            if let params, let published = try? params.decoded(LSPPublishDiagnostics.self) {
                let key = Self.documentKey(published.uri)
                latestDiagnostics[key] = published.diagnostics
                diagnosticsPublishCount[key, default: 0] += 1
                diagnosticsHandler?(published)
            }
        case "$/progress":
            if let params, let progress = try? params.decoded(LSPProgress.self) {
                progressHandler?(progress)
                trackProgress(progress)
            }
        default:
            break // telemetry, etc. — ignored.
        }
    }

    private func trackProgress(_ progress: LSPProgress) {
        var event = progress
        if event.title == nil { event.title = liveProgress[progress.token]?.title }
        switch progress.stage {
        case .begin, .report:
            liveProgress[progress.token] = event
        case .end:
            liveProgress[progress.token] = nil
        }
        publishProgress(.progress(event))
        signalWaiters()
    }

    /// Record what a server-initiated request carries, before later messages are
    /// processed (so a token's `created` precedes its `begin`); the peer
    /// acknowledges it with a null success either way.
    private func handleServerRequest(method: String, params: JSONValue?) {
        switch method {
        case "client/registerCapability":
            let registrations = (try? params?["registrations"]?.decoded([LSPRegistration].self)) ?? []
            for registration in registrations { dynamicRegistrations[registration.id] = registration }
        case "client/unregisterCapability":
            // The spec's field name is misspelled (`unregisterations`); accept both.
            let list = params?["unregisterations"] ?? params?["unregistrations"]
            for item in list?.arrayValue ?? [] {
                if let id = item["id"]?.stringValue { dynamicRegistrations[id] = nil }
            }
        case "window/workDoneProgress/create":
            if let token = params?["token"] {
                let text = token.stringValue ?? token.intValue.map(String.init) ?? "\(token)"
                publishProgress(.created(token: text))
            }
        case "workspace/diagnostic/refresh":
            refreshCount += 1
        default:
            break
        }
        signalWaiters()
    }

    private func recordExit(_ exit: ProcessExit) {
        processExit = exit
        signalWaiters()
    }

    /// The server's output ended (EOF / exit / read error): fail everything still
    /// waiting on it.
    private func handleStreamEnd() async {
        isConnectionClosed = true
        transport.close()
        await rpc.close()
        for key in Array(ownedRequests.keys) {
            finishOwned(key: key, with: .connectionClosed, sendCancel: false)
        }
        for continuation in progressSubscribers.values { continuation.finish() }
        progressSubscribers = [:]
        signalWaiters()
        for (id, waiter) in conditionWaiters where !waiter.outlivesConnection {
            resolveWaiter(id, false)
        }
    }
}

/// `window/logMessage` payload — the server talking about itself.
public struct LSPLogMessage: Codable, Sendable {
    /// 1 = error, 2 = warning, 3 = info, 4 = log.
    public var type: Int
    public var message: String
}

/// `textDocument/publishDiagnostics` payload — source warnings/errors for one URI.
public struct LSPPublishDiagnostics: Codable, Sendable {
    public var uri: String
    public var diagnostics: [LSPDiagnostic]
}

/// One diagnostic (warning/error) at a range in a document.
public struct LSPDiagnostic: Codable, Sendable {
    public var range: LSPRange
    /// 1 = error, 2 = warning, 3 = information, 4 = hint.
    public var severity: Int?
    public var message: String
}
