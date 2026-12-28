import Foundation
import JSONFoundation
import JSONRPCPeer
import Testing
@testable import LSPKit

// The embedded-client API against a scripted fake server over an in-memory
// transport — no sourcekit-lsp needed. Each test scripts the server's replies and
// checks both what the client returns and what it put on the wire.

@Suite struct EmbeddedClientTests {
    // MARK: initialize

    @Test func initializeSendsOptionsAndMergedCapabilities() async throws {
        let (client, server) = await makeClient { message in
            message.method == "initialize" ? [reply(to: message, ["capabilities": ["hoverProvider": true]])] : []
        }
        let result = try await client.initialize(
            rootURI: "file:///tmp/project",
            initializationOptions: ["swiftPM": ["scratchPath": "/tmp/scratch"]],
            capabilities: LSPClient.pullDiagnosticsCapabilities)
        #expect(result.capabilityNames == ["hoverProvider"])

        let params = try #require(await server.received(method: "initialize").first?.params)
        #expect(params["initializationOptions"] == ["swiftPM": ["scratchPath": "/tmp/scratch"]])
        let textDocument = params["capabilities"]?["textDocument"]
        #expect(textDocument?["diagnostic"]?["dynamicRegistration"] == true)
        // The overlay merged into the defaults rather than replacing them.
        #expect(textDocument?["documentSymbol"]?["hierarchicalDocumentSymbolSupport"] == true)
        #expect(params["capabilities"]?["workspace"]?["diagnostics"]?["refreshSupport"] == true)
        #expect(params["capabilities"]?["workspace"]?["symbol"] != nil)
    }

    @Test func defaultInitializeIsUnchanged() async throws {
        let (client, server) = await makeClient { message in
            message.method == "initialize" ? [reply(to: message, ["capabilities": [:]])] : []
        }
        try await client.initialize(rootURI: nil)
        let params = try #require(await server.received(method: "initialize").first?.params)
        #expect(params["initializationOptions"] == nil)
        #expect(params["capabilities"]?["textDocument"]?["diagnostic"] == nil)
        #expect(params["capabilities"]?["window"]?["workDoneProgress"] == true)
    }

    @Test func silentInitializeReportsBlockedAndCancels() async throws {
        let (client, server) = await makeClient { _ in [] }
        await #expect(throws: LSPClientError.self) {
            try await client.initialize(rootURI: nil, timeout: .milliseconds(100))
        }
        let initializeID = try #require(await server.received(method: "initialize").first?.id)
        #expect(await eventually { await server.cancelledIDs() == [initializeID] })
    }

    @Test func typedSourceKitInitialization() async throws {
        let (client, server) = await makeClient { message in
            [reply(to: message, ["capabilities": [:]])]
        }
        try await client.initialize(rootURI: nil, sourceKitOptions: .init(
            swiftPM: .init(scratchPath: "/tmp/isolated"), backgroundIndexing: false,
            buildSettingsTimeout: 750, experimentalFeatures: ["sourcekit-options-request"]))
        let params = try #require(await server.received(method: "initialize").first?.params)
        #expect(params["initializationOptions"] == [
            "swiftPM": ["scratchPath": "/tmp/isolated"], "backgroundIndexing": false,
            "buildSettingsTimeout": 750, "experimentalFeatures": ["sourcekit-options-request"]
        ])
        #expect(LSPSourceKitInitializationOptions().jsonValue == .object([:]))
    }

    @Test(arguments: ["normal", "fallback"], [true, false])
    func sourceKitSettingsPreserveEvidence(kind: String, prepared: Bool) async throws {
        let (client, server) = await makeInitializedClient { message in
            guard message.method == "sourcekit/workspace/sourceKitOptions" else { return [] }
            return [reply(to: message, [
                "compilerArguments": ["-module-name", "Demo"], "workingDirectory": "/tmp",
                "kind": .string(kind), "didPrepareTarget": .bool(prepared), "data": ["opaque": 1]
            ])]
        }
        let outcome = await client.sourceKitOptions(path: "/tmp/A B.swift", target: "bsp://demo")
        let settings = try #require(outcome.value)
        #expect(settings.kind.rawValue == kind)
        #expect(settings.didPrepareTarget == prepared)
        #expect(settings.compilerArguments == ["-module-name", "Demo"])
        #expect(settings.workingDirectory == "/tmp")
        #expect(settings.data == ["opaque": 1])
        let params = try #require(await server.received(method: "sourcekit/workspace/sourceKitOptions").first?.params)
        #expect(params == [
            "textDocument": ["uri": .string(LSPURI.file("/tmp/A B.swift"))],
            "target": "bsp://demo", "prepareTarget": true, "allowFallbackSettings": true
        ])
        #expect(await server.received(method: "workspace/_sourceKitOptions").isEmpty)
    }

    @Test func sourceKitLegacyAndMissingPreparation() async throws {
        let (client, server) = await makeInitializedClient { message in
            switch message.method {
            case "sourcekit/workspace/sourceKitOptions":
                return [.errorResponse(id: message.id ?? 0, error: .methodNotFound(message.method ?? ""))]
            case "workspace/_sourceKitOptions":
                return [reply(to: message, ["compilerArguments": [], "kind": "normal"])]
            default: return []
            }
        }
        let settings = try #require(await client.sourceKitOptions(
            path: "/tmp/A.swift", prepareTarget: false, allowFallbackSettings: false).value)
        #expect(settings.didPrepareTarget == nil)
        let params = try #require(await server.received(method: "workspace/_sourceKitOptions").first?.params)
        #expect(params["target"] == nil)
        #expect(params["prepareTarget"] == false)
        #expect(params["allowFallbackSettings"] == false)
    }

    @Test func sourceKitUnsupportedToolchain() async {
        let (client, server) = await makeInitializedClient { message in
            [.errorResponse(id: message.id ?? 0, error: .methodNotFound(message.method ?? ""))]
        }
        let outcome = await client.sourceKitOptions(path: "/tmp/A.swift")
        guard case .unsupported = outcome else { Issue.record("expected unsupported"); return }
        #expect(await server.received(method: "workspace/_sourceKitOptions").count == 1)
    }

    @Test func sourceKitTimeoutCancelsWithoutLegacyRetry() async throws {
        let (client, server) = await makeInitializedClient { _ in [] }
        let outcome = await client.sourceKitOptions(path: "/tmp/A.swift", timeout: .milliseconds(50))
        guard case .timedOut = outcome else { Issue.record("expected timeout"); return }
        let id = try #require(await server.received(method: "sourcekit/workspace/sourceKitOptions").first?.id)
        #expect(await eventually { await server.cancelledIDs().contains(id) })
        #expect(await server.received(method: "workspace/_sourceKitOptions").isEmpty)
    }

    @Test(arguments: [-32800, -32801, -32802, -32603])
    func sourceKitErrorsDoNotRetryLegacy(code: Int) async {
        let (client, server) = await makeInitializedClient { message in
            [.errorResponse(id: message.id ?? 0, error: .init(code: code, message: "error"))]
        }
        let outcome = await client.sourceKitOptions(path: "/tmp/A.swift")
        switch (code, outcome) {
        case (-32800, .cancelled), (-32801, .contentModified), (-32802, .serverCancelled): break
        case (-32603, .failed(let error)): #expect(error.code == code)
        default: Issue.record("unexpected outcome: \(outcome)")
        }
        #expect(await server.received(method: "workspace/_sourceKitOptions").isEmpty)
    }

    @Test func sourceKitCallerCancellation() async {
        let (client, server) = await makeInitializedClient { _ in [] }
        let task = Task { await client.sourceKitOptions(path: "/tmp/A.swift") }
        #expect(await eventually { await client.pendingRequestIDs.count == 1 })
        task.cancel()
        guard case .cancelled = await task.value else { Issue.record("expected cancelled"); return }
        #expect(await eventually { await server.cancelledIDs().count == 1 })
        #expect(await server.received(method: "workspace/_sourceKitOptions").isEmpty)
    }

    @Test(arguments: [JSONValue.null, ["compilerArguments": [], "kind": "future"], ["kind": "normal"]])
    func sourceKitMalformedRepliesStayUnknown(response: JSONValue) async {
        let (client, server) = await makeInitializedClient { message in [reply(to: message, response)] }
        let outcome = await client.sourceKitOptions(path: "/tmp/A.swift")
        guard case .failed = outcome else { Issue.record("expected malformed reply failure"); return }
        #expect(await server.received(method: "workspace/_sourceKitOptions").isEmpty)
    }

    // MARK: Pull diagnostics

    @Test func pullIsUnsupportedWithoutRegistration() async throws {
        let (client, server) = await makeInitializedClient { _ in [] }
        #expect(await client.waitForPullDiagnostics(timeout: .milliseconds(50)) == false)
        let outcome = await client.pullDiagnostics(path: "/tmp/A.swift")
        guard case .unsupported = outcome else { Issue.record("expected .unsupported, got \(outcome)"); return }
        #expect(await server.received(method: "textDocument/diagnostic").isEmpty)
    }

    @Test func pullReturnsFullReportAfterDynamicRegistration() async throws {
        let related = LSPURI.file("/tmp/B.swift")
        let (client, server) = await makeInitializedClient { message in
            guard message.method == "textDocument/diagnostic" else { return [] }
            return [reply(to: message, [
                "kind": "full", "resultId": "r2",
                "items": [diagnosticJSON("cannot convert value", severity: 1)],
                "relatedDocuments": .object([related: ["kind": "unchanged", "resultId": "r1"]])
            ])]
        }
        try await register(server, client)

        let outcome = await client.pullDiagnostics(path: "/tmp/A.swift", previousResultId: "r1")
        let report = try #require(outcome.value)
        #expect(report.kind == .full)
        #expect(report.resultId == "r2")
        #expect(report.items.map(\.message) == ["cannot convert value"])
        #expect(report.relatedDocuments[related]?.kind == .unchanged)
        #expect(report.relatedDocuments[related]?.resultId == "r1")

        let params = try #require(await server.received(method: "textDocument/diagnostic").first?.params)
        #expect(params["identifier"] == "swift")
        #expect(params["previousResultId"] == "r1")
        #expect(params["textDocument"]?["uri"] == .string(LSPURI.file("/tmp/A.swift")))
        // The registration request was acknowledged.
        #expect(await server.replies().contains { $0.id == 1 && $0.isResponse })
    }

    @Test func staticDiagnosticProviderNeedsNoRegistration() async throws {
        let (client, server) = await makeClient { message in
            switch message.method {
            case "initialize":
                let provider: JSONValue = ["identifier": "swift", "interFileDependencies": true]
                return [reply(to: message, ["capabilities": ["diagnosticProvider": provider]])]
            case "textDocument/diagnostic": return [reply(to: message, ["kind": "full", "items": []])]
            default: return []
            }
        }
        try await client.initialize(rootURI: nil, capabilities: LSPClient.pullDiagnosticsCapabilities)
        #expect(await client.waitForPullDiagnostics(timeout: .milliseconds(10)))
        #expect(await client.registrations.isEmpty)
        #expect(await client.pullDiagnostics(path: "/tmp/A.swift").value?.kind == .full)
        // The static provider's identifier selects it, as a registered one would.
        let params = try #require(await server.received(method: "textDocument/diagnostic").first?.params)
        #expect(params["identifier"] == "swift")
    }

    @Test func cleanReportIsTheOnlyEmptySuccess() async throws {
        let (client, server) = await makeInitializedClient { message in
            message.method == "textDocument/diagnostic" ? [reply(to: message, ["kind": "full", "items": []])] : []
        }
        try await register(server, client)
        let report = try #require(await client.pullDiagnostics(path: "/tmp/A.swift").value)
        #expect(report.kind == .full)
        #expect(report.items.isEmpty)
    }

    @Test func pullDistinguishesErrorReplies() async throws {
        let errors: [String: JSONRPCError] = [
            "/tmp/serverCancelled.swift": JSONRPCError(
                code: -32802, message: "cancelled", data: ["retriggerRequest": true]),
            "/tmp/modified.swift": JSONRPCError(code: -32801, message: "modified"),
            "/tmp/requestCancelled.swift": JSONRPCError(code: -32800, message: "cancelled"),
            "/tmp/internal.swift": JSONRPCError(code: -32603, message: "boom")
        ]
        let (client, server) = await makeInitializedClient { message in
            guard message.method == "textDocument/diagnostic", let id = message.id,
                  let path = message.params?["textDocument"]?["uri"]?.stringValue.flatMap(LSPURI.path),
                  let error = errors[path] else { return [] }
            return [.errorResponse(id: id, error: error)]
        }
        try await register(server, client)

        guard case .serverCancelled(let retrigger) = await client.pullDiagnostics(path: "/tmp/serverCancelled.swift")
        else { Issue.record("expected .serverCancelled"); return }
        #expect(retrigger)
        guard case .contentModified = await client.pullDiagnostics(path: "/tmp/modified.swift")
        else { Issue.record("expected .contentModified"); return }
        guard case .cancelled = await client.pullDiagnostics(path: "/tmp/requestCancelled.swift")
        else { Issue.record("expected .cancelled"); return }
        guard case .failed(let error) = await client.pullDiagnostics(path: "/tmp/internal.swift")
        else { Issue.record("expected .failed"); return }
        #expect(error.code == -32603)
        // Error replies are answers: nothing to cancel.
        #expect(await server.cancelledIDs().isEmpty)
    }

    @Test(arguments: [
        ["kind": "unchanged"],                  // unchanged without resultId
        ["kind": "full"],                       // full without items
        ["kind": "full", "items": .null]        // full with null items
    ] as [JSONValue])
    func malformedReportFails(_ report: JSONValue) async throws {
        let (client, server) = await makeInitializedClient { message in
            message.method == "textDocument/diagnostic" ? [reply(to: message, report)] : []
        }
        try await register(server, client)
        guard case .failed = await client.pullDiagnostics(path: "/tmp/A.swift")
        else { Issue.record("expected .failed for malformed report \(report)"); return }
    }

    @Test func silentPullTimesOutAndSendsCancelRequest() async throws {
        let (client, server) = await makeInitializedClient { _ in [] }
        try await register(server, client)
        let outcome = await client.pullDiagnostics(path: "/tmp/A.swift", timeout: .milliseconds(100))
        guard case .timedOut = outcome else { Issue.record("expected .timedOut, got \(outcome)"); return }
        let pullID = try #require(await server.received(method: "textDocument/diagnostic").first?.id)
        #expect(await eventually { await server.cancelledIDs() == [pullID] })
        #expect(await client.pendingRequestIDs.isEmpty)
    }

    @Test func taskCancellationSendsCancelRequest() async throws {
        let (client, server) = await makeInitializedClient { _ in [] }
        try await register(server, client)
        let pull = Task { await client.pullDiagnostics(path: "/tmp/A.swift", timeout: nil) }
        #expect(await eventually { await !server.received(method: "textDocument/diagnostic").isEmpty })
        pull.cancel()
        guard case .cancelled = await pull.value else { Issue.record("expected .cancelled"); return }
        let pullID = try #require(await server.received(method: "textDocument/diagnostic").first?.id)
        #expect(await eventually { await server.cancelledIDs() == [pullID] })
    }

    @Test func connectionCloseIsNotAnEmptyReport() async throws {
        let (client, server) = await makeInitializedClient { _ in [] }
        try await register(server, client)
        let pull = Task { await client.pullDiagnostics(path: "/tmp/A.swift", timeout: nil) }
        #expect(await eventually { await !server.received(method: "textDocument/diagnostic").isEmpty })
        await server.close()
        guard case .connectionClosed = await pull.value else { Issue.record("expected .connectionClosed"); return }
    }

    @Test func unregisterRemovesRegistration() async throws {
        let (client, server) = await makeInitializedClient { _ in [] }
        try await register(server, client)
        try await server.send(.request(id: 2, method: "client/unregisterCapability", params: [
            "unregisterations": [["id": "diag", "method": "textDocument/diagnostic"]]
        ]))
        #expect(await eventually { await client.registrations.isEmpty })
        guard case .unsupported = await client.pullDiagnostics(path: "/tmp/A.swift")
        else { Issue.record("expected .unsupported after unregistration"); return }
    }

    // MARK: Owned requests

    @Test func cancelRequestOnlyCancelsOwnedPendingIDs() async throws {
        let (client, server) = await makeInitializedClient { _ in [] }
        let id = try await client.sendOwnedRequest("workspace/synchronize", params: ["index": true])
        #expect(await client.pendingRequestIDs == [id])
        #expect(await client.cancelRequest(id))
        #expect(await client.cancelRequest(id) == false)
        guard case .cancelled = await client.response(to: id, timeout: nil)
        else { Issue.record("expected .cancelled"); return }
        // A late reply for the cancelled id is dropped, not misrouted.
        try await server.send(.response(id: .string(id.rawValue), result: .null))
        #expect(await eventually { await !server.received(method: "workspace/synchronize").isEmpty })
        let sent = try #require(await server.received(method: "workspace/synchronize").first?.id)
        #expect(await eventually { await server.cancelledIDs() == [sent] })
        #expect(sent == .string(id.rawValue))
    }

    @Test func boundedIndexWaitCancelsTheSynchronize() async throws {
        let (client, server) = await makeInitializedClient { _ in [] }
        guard case .timedOut = await client.waitForIndex(timeout: .milliseconds(100))
        else { Issue.record("expected .timedOut"); return }
        let sent = try #require(await server.received(method: "workspace/synchronize").first?.id)
        #expect(await eventually { await server.cancelledIDs() == [sent] })
    }

    // MARK: Watched files and refresh

    @Test func didChangeWatchedFilesSendsTypedEvents() async throws {
        let (client, server) = await makeInitializedClient { _ in [] }
        try await client.didChangeWatchedFiles([
            LSPFileEvent(path: "/tmp/A.swift", type: .changed),
            LSPFileEvent(path: "/tmp/New.swift", type: .created)
        ])
        #expect(await eventually { await !server.received(method: "workspace/didChangeWatchedFiles").isEmpty })
        let params = try #require(await server.received(method: "workspace/didChangeWatchedFiles").first?.params)
        #expect(params["changes"] == [
            ["uri": .string(LSPURI.file("/tmp/A.swift")), "type": 2],
            ["uri": .string(LSPURI.file("/tmp/New.swift")), "type": 1]
        ])
    }

    @Test func diagnosticRefreshIsAcknowledgedAndWaitable() async throws {
        let (client, server) = await makeInitializedClient { _ in [] }
        let mark = await client.diagnosticRefreshCount
        #expect(await client.waitForDiagnosticRefresh(after: mark, timeout: .milliseconds(50)) == false)

        let waiter = Task { await client.waitForDiagnosticRefresh(after: mark, timeout: .seconds(10)) }
        try await server.send(.request(id: 7, method: "workspace/diagnostic/refresh", params: nil))
        #expect(await waiter.value)
        #expect(await client.diagnosticRefreshCount == mark + 1)
        #expect(await eventually { await server.replies().contains { $0.id == 7 && $0.isResponse } })
    }

    // MARK: Progress

    @Test func progressStreamCarriesTokensAndTitles() async throws {
        let (client, server) = await makeInitializedClient { _ in [] }
        let events = await client.progressEvents()
        let collected = Task {
            var result: [LSPProgressEvent] = []
            for await event in events {
                result.append(event)
                if case .progress(let progress) = event, progress.stage == .end { break }
            }
            return result
        }
        try await server.send(.request(id: 3, method: "window/workDoneProgress/create", params: ["token": 42]))
        try await server.send(progressNotification(token: 42, ["kind": "begin", "title": "Preparing current file"]))
        try await server.send(progressNotification(token: 42, ["kind": "report", "percentage": 50]))
        #expect(await eventually { await client.activeProgress["42"]?.percentage == 50 })
        #expect(await client.activeProgress["42"]?.title == "Preparing current file")
        try await server.send(progressNotification(token: 42, ["kind": "end"]))

        let received = await collected.value
        #expect(received.count == 4)
        guard case .created(let token) = received.first else { Issue.record("expected .created first"); return }
        #expect(token == "42")
        guard case .progress(let end) = received.last else { Issue.record("expected .end last"); return }
        #expect(end.stage == .end)
        #expect(end.title == "Preparing current file")
        #expect(await client.activeProgress.isEmpty)
    }

    // MARK: Teardown

    @Test func shutdownIsBoundedForASilentServer() async throws {
        let (client, server) = await makeInitializedClient { _ in [] }
        let started = ContinuousClock.now
        await client.shutdownAndExit(timeout: .milliseconds(100))
        #expect(ContinuousClock.now - started < .seconds(5))
        let shutdownID = try #require(await server.received(method: "shutdown").first?.id)
        #expect(await eventually { await server.cancelledIDs() == [shutdownID] })
    }

    @Test func shutdownTerminatesDescendants() async throws {
        // A "server" that never answers and keeps a child running.
        let client = try LSPClient(launch: LSPServer.command("/bin/sh", ["-c", "/bin/sleep 300 & /bin/sleep 301"]))
        await client.start()
        let serverPID = await client.processIdentifier
        #expect(await eventually { LSPProcessTree.descendants(of: serverPID).count == 2 })
        let tree = LSPProcessTree.descendants(of: serverPID)
        await client.shutdownAndExit(timeout: .milliseconds(200))
        #expect(await eventually { LSPProcessTree.alive(tree).isEmpty })
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/perl"), "perl not installed"))
    func shutdownTerminatesDescendantInItsOwnProcessGroup() async throws {
        // Like `swift-package experimental-build-server`: the child leaves the
        // server's process group, so killing the server's group would miss it.
        let script = "if (fork() == 0) { setpgrp(0, 0); sleep 300; exit } sleep 300"
        let client = try LSPClient(launch: LSPServer.command("/usr/bin/perl", ["-e", script]))
        await client.start()
        let serverPID = await client.processIdentifier
        #expect(await eventually {
            LSPProcessTree.descendants(of: serverPID).contains { $0.group == $0.pid }
        })
        let tree = LSPProcessTree.descendants(of: serverPID)
        #expect(tree.allSatisfy { $0.group != getpgid(serverPID) })
        await client.shutdownAndExit(timeout: .milliseconds(200))
        #expect(await eventually { LSPProcessTree.alive(tree).isEmpty })
    }
}

// MARK: - Fake server

/// A scripted language server on the far end of a loopback transport: it records
/// every inbound message and answers with whatever the script returns for it.
private actor FakeLSPServer {
    typealias Script = @Sendable (JSONRPCMessage) -> [JSONRPCMessage]

    private let transport: LoopbackTransport
    private let script: Script
    private var inbound: [JSONRPCMessage] = []

    init(transport: LoopbackTransport, script: @escaping Script) {
        self.transport = transport
        self.script = script
    }

    func start() {
        let stream = transport.makeInboundStream()
        Task {
            do {
                for try await message in stream { self.receive(message) }
            } catch {
                // The loopback stream does not throw; EOF ends the loop.
            }
        }
    }

    private func receive(_ message: JSONRPCMessage) {
        inbound.append(message)
        for reply in script(message) { try? transport.send(reply) }
    }

    func send(_ message: JSONRPCMessage) throws {
        try transport.send(message)
    }

    func close() {
        transport.close()
    }

    func received(method: String) -> [JSONRPCMessage] {
        inbound.filter { $0.method == method }
    }

    func replies() -> [JSONRPCMessage] {
        inbound.filter(\.isReply)
    }

    /// The ids named by every `$/cancelRequest` received, in order.
    func cancelledIDs() -> [JSONRPCID] {
        received(method: "$/cancelRequest").compactMap { message in
            guard let id = message.params?["id"] else { return nil }
            if let text = id.stringValue { return .string(text) }
            return id.intValue.map { .integer($0) }
        }
    }
}

private func makeClient(
    _ script: @escaping FakeLSPServer.Script
) async -> (LSPClient, FakeLSPServer) {
    let (clientEnd, serverEnd) = LoopbackTransport.pair()
    let server = FakeLSPServer(transport: serverEnd, script: script)
    await server.start()
    let client = LSPClient(transport: clientEnd)
    await client.start()
    return (client, server)
}

/// A client past the handshake; the script also answers `initialize`.
private func makeInitializedClient(
    _ script: @escaping FakeLSPServer.Script
) async -> (LSPClient, FakeLSPServer) {
    let (client, server) = await makeClient { message in
        message.method == "initialize" ? [reply(to: message, ["capabilities": [:]])] : script(message)
    }
    _ = try? await client.initialize(rootURI: nil, capabilities: LSPClient.pullDiagnosticsCapabilities)
    try? await client.initialized()
    return (client, server)
}

/// Have the server register pull diagnostics the way `sourcekit-lsp` does.
private func register(_ server: FakeLSPServer, _ client: LSPClient) async throws {
    try await server.send(.request(id: 1, method: "client/registerCapability", params: [
        "registrations": [[
            "id": "diag", "method": "textDocument/diagnostic",
            "registerOptions": ["identifier": "swift", "interFileDependencies": true]
        ]]
    ]))
    #expect(await client.waitForRegistration(method: "textDocument/diagnostic", timeout: .seconds(10)))
    #expect(await client.supportsPullDiagnostics)
}

private func reply(to message: JSONRPCMessage, _ result: JSONValue) -> JSONRPCMessage {
    .response(id: message.id ?? .integer(0), result: result)
}

private func diagnosticJSON(_ message: String, severity: Int) -> JSONValue {
    [
        "range": ["start": ["line": 0, "character": 0], "end": ["line": 0, "character": 4]],
        "severity": .integer(severity),
        "message": .string(message)
    ]
}

private func progressNotification(token: Int, _ value: JSONValue) -> JSONRPCMessage {
    .notification(method: "$/progress", params: ["token": .integer(token), "value": value])
}

/// Poll `condition` until it holds or `timeout` passes.
private func eventually(
    timeout: Duration = .seconds(10), _ condition: () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}
