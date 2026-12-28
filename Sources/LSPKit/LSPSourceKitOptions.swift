import JSONFoundation

/// A focused subset of SourceKit-LSP's server-specific initialization options.
/// Unset fields are omitted so the toolchain retains its defaults. Use the raw
/// `initializationOptions` API for options this type does not model.
public struct LSPSourceKitInitializationOptions: Sendable {
    public struct SwiftPM: Sendable {
        /// An absolute scratch path, preferably isolated from other LSP sessions.
        public var scratchPath: String?

        public init(scratchPath: String? = nil) {
            self.scratchPath = scratchPath
        }
    }

    public var swiftPM: SwiftPM?
    public var backgroundIndexing: Bool?
    /// SourceKit-LSP's build-settings timeout, in milliseconds.
    public var buildSettingsTimeout: Int?
    /// Server feature names, for example `sourcekit-options-request`. Enabling a
    /// feature does not establish that the installed toolchain supports it.
    public var experimentalFeatures: [String]?

    public init(
        swiftPM: SwiftPM? = nil, backgroundIndexing: Bool? = nil,
        buildSettingsTimeout: Int? = nil, experimentalFeatures: [String]? = nil
    ) {
        self.swiftPM = swiftPM
        self.backgroundIndexing = backgroundIndexing
        self.buildSettingsTimeout = buildSettingsTimeout
        self.experimentalFeatures = experimentalFeatures
    }

    public var jsonValue: JSONValue {
        var options: [String: JSONValue] = [:]
        if let swiftPM {
            var fields: [String: JSONValue] = [:]
            if let scratchPath = swiftPM.scratchPath { fields["scratchPath"] = .string(scratchPath) }
            options["swiftPM"] = .object(fields)
        }
        if let backgroundIndexing { options["backgroundIndexing"] = .bool(backgroundIndexing) }
        if let buildSettingsTimeout { options["buildSettingsTimeout"] = .integer(buildSettingsTimeout) }
        if let experimentalFeatures {
            options["experimentalFeatures"] = .array(experimentalFeatures.map { .string($0) })
        }
        return .object(options)
    }
}

/// Per-document evidence returned by SourceKit-LSP's experimental
/// `sourcekit/workspace/sourceKitOptions` request. This describes the requested
/// file/target at the time of the response, not workspace-wide readiness.
public struct LSPSourceKitOptions: Decodable, Sendable {
    public enum Kind: String, Decodable, Sendable {
        case normal
        case fallback
    }

    public var compilerArguments: [String]
    public var workingDirectory: String?
    public var kind: Kind
    /// `true`: prepared now; `false`: already up to date; `nil`: preparation was
    /// not requested or could not be performed. Only the first two are evidence
    /// of preparation, and fallback settings still do not establish readiness.
    public var didPrepareTarget: Bool?
    /// Uninterpreted build-server data.
    public var data: JSONValue?
}
