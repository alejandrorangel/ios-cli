import Foundation

public struct PreviewRequest: Sendable {
    public let container: Container
    public let file: String
    public let index: Int
    public let locale: String?
    /// Variant group → value, e.g. ["Color Scheme": "Dark"]; names come from a previous render.
    public let variants: [String: String]
    public let timeout: Int
    /// Scheme to make active first: Xcode hosts the preview in the active scheme's product.
    public var scheme: String?

    public init(container: Container, file: String, index: Int, locale: String?, variants: [String: String], timeout: Int) {
        self.container = container
        self.file = file
        self.index = index
        self.locale = locale
        self.variants = variants
        self.timeout = timeout
    }
}

public struct PreviewResult: Codable, Sendable {
    public let image: String
    public let displayName: String?
    public let sourceFile: String
    public let line: Int?
    public let destination: String?
    /// What can be passed back as --locale / --variant.
    public let supportedLocales: [String]
    public let supportedVariants: [String: [String]]
}

/// A preview declared in a Swift file, in the order Xcode numbers them.
public struct PreviewDefinition: Codable, Equatable, Sendable {
    /// Position among the file's previews (RenderPreview's previewDefinitionIndexInFile).
    public let index: Int
    /// `#Preview("Name")`'s name, or the PreviewProvider type's name; nil for an unnamed #Preview.
    public let name: String?
    public let line: Int
    /// "macro" (#Preview) or "provider" (PreviewProvider).
    public let kind: String
}

public enum Previews {
    /// The `#Preview` macros and `PreviewProvider` types in a Swift source, top to bottom, ignoring
    /// comments. Xcode counts both kinds together when it numbers a file's previews.
    public static func definitions(inSource source: String) -> [PreviewDefinition] {
        var found: [(line: Int, column: Int, name: String?, kind: String)] = []
        var inBlockComment = false
        for (offset, rawLine) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let code = stripComments(String(rawLine), inBlockComment: &inBlockComment)
            for match in code.matches(of: /#Preview\b(\s*\(\s*"((?:[^"\\]|\\.)*)")?/) {
                let column = code.distance(from: code.startIndex, to: match.range.lowerBound)
                found.append((offset + 1, column, match.output.2.map(String.init), "macro"))
            }
            for match in code.matches(of: /\b(?:struct|class|enum)\s+(\w+)\s*:[^{]*\bPreviewProvider\b/) {
                let column = code.distance(from: code.startIndex, to: match.range.lowerBound)
                found.append((offset + 1, column, String(match.output.1), "provider"))
            }
        }
        return found.sorted { ($0.line, $0.column) < ($1.line, $1.column) }.enumerated().map { index, item in
            PreviewDefinition(index: index, name: item.name, line: item.line, kind: item.kind)
        }
    }

    /// The code part of a line: drops `//` comments and `/* */` blocks (tracked across lines),
    /// leaving string literals alone.
    static func stripComments(_ line: String, inBlockComment: inout Bool) -> String {
        var out = ""
        var inString = false
        var chars = Array(line)
        var i = 0
        while i < chars.count {
            let c = chars[i], next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if inBlockComment {
                if c == "*", next == "/" { inBlockComment = false; i += 2 } else { i += 1 }
                continue
            }
            if inString {
                out.append(c)
                if c == "\\", let next { out.append(next); i += 2; continue }
                if c == "\"" { inString = false }
                i += 1
                continue
            }
            if c == "/", next == "/" { break }
            if c == "/", next == "*" { inBlockComment = true; i += 2; continue }
            if c == "\"" { inString = true }
            out.append(c)
            i += 1
        }
        chars.removeAll()
        return out
    }

    /// The position of the preview called `name`: exact (case-insensitive) match first, then the one
    /// whose name contains it. Throws with the available names if none or several match.
    public static func index(named name: String, in definitions: [PreviewDefinition]) throws -> Int {
        let named = definitions.filter { $0.name != nil }
        let exact = named.filter { $0.name!.caseInsensitiveCompare(name) == .orderedSame }
        let matches = exact.isEmpty ? named.filter { $0.name!.localizedCaseInsensitiveContains(name) } : exact
        guard matches.count == 1 else {
            throw IOSError.previewNotFound(name: name, available: definitions.map(describe), ambiguous: matches.count > 1)
        }
        return matches[0].index
    }

    public static func describe(_ definition: PreviewDefinition) -> String {
        "\(definition.index): \(definition.name.map { "\"\($0)\"" } ?? "(unnamed #Preview)") — line \(definition.line)"
    }

    /// Renders a SwiftUI preview through Xcode and copies the snapshot to `output`.
    public static func render(_ request: PreviewRequest, output: String,
                              progress report: (String) -> Void = { _ in }) throws -> PreviewResult {
        let bridge = try XcodeBridge()
        let workspace = try bridge.openWorkspace(request.container.path)
        let navigatorPath = try projectPath(of: request.file, in: workspace, bridge: bridge)
        if let scheme = request.scheme {
            // Persists, like picking the scheme in Xcode's toolbar.
            do {
                try bridge.call("XcodeSwitchScheme", ["workspaceIdentifier": workspace, "schemeName": scheme])
            } catch let IOSError.bridgeFailed(tool, message) where message.contains("No scheme named") {
                // xcodebuild -list shows a local package's autogenerated schemes, but Xcode's tool service only
                // switches to shared ones.
                throw IOSError.bridgeFailed(tool: tool, message: message + "\nIf '\(scheme)' is a local Swift package's "
                    + "scheme, Xcode can only switch to it once it's shared: in Xcode, Product › Scheme › Manage Schemes, "
                    + "tick Shared (it's saved under the package's .swiftpm/xcode/xcshareddata/xcschemes).")
            }
        }

        var arguments: [String: Any] = [
            "workspaceIdentifier": workspace, "sourceFilePath": navigatorPath,
            "previewDefinitionIndexInFile": request.index, "timeout": request.timeout,
        ]
        if let locale = request.locale { arguments["previewLocalizationOverride"] = locale }
        if !request.variants.isEmpty { arguments["previewVariantOverrides"] = request.variants }
        var waited = false
        let (result, snapshot) = try untilPackagesLoad(onWait: {
            if !waited { report("Xcode is still loading the project's packages; waiting…"); waited = true }
        }) {
            try renderOnce(bridge, arguments)
        }
        let destination = URL(fileURLWithPath: output).standardizedFileURL
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: snapshot), to: destination)

        let rendered = result["renderedDestination"] as? [String: Any]
        let destinationText = [rendered?["deviceModelName"], rendered?["platformName"], rendered?["systemVersion"]]
            .compactMap { $0 as? String }.joined(separator: ", ")
        return PreviewResult(
            image: destination.path, displayName: result["displayName"] as? String, sourceFile: navigatorPath,
            line: result["sourceLineNumber"] as? Int, destination: destinationText.isEmpty ? nil : destinationText,
            supportedLocales: supportedLocales(result),
            supportedVariants: variants(supportedOverrides(result)?["previewVariants"] ?? result["supportedPreviewVariantOverrides"])
        )
    }

    /// One RenderPreview call: the result and its snapshot path, or the error Xcode reported.
    static func renderOnce(_ bridge: XcodeBridge, _ arguments: [String: Any]) throws -> ([String: Any], String) {
        let result = try bridge.call("RenderPreview", arguments)
        return (result, try snapshot(in: result))
    }

    /// The snapshot's path in a RenderPreview result, or the error Xcode reported. Xcode 27 returns
    /// `snapshot.path`; earlier versions returned `previewSnapshotPath`.
    static func snapshot(in result: [String: Any]) throws -> String {
        let errors = (result["errors"] as? [[String: Any]] ?? []).compactMap { $0["message"] as? String }
        let path = (result["snapshot"] as? [String: Any])?["path"] as? String ?? result["previewSnapshotPath"] as? String
        guard let path, errors.isEmpty else {
            // With no error to pass on, say what Xcode did return so a new result shape is easy to spot.
            var message = errors.isEmpty
                ? "no snapshot in Xcode's result (it returned: \(result.keys.sorted().joined(separator: ", ")))"
                : errors.joined(separator: "\n")
            if message.contains("DebugDylibNotEnabled") || message.contains("ENABLE_DEBUG_DYLIB") {
                // Xcode hosts a preview in the active scheme's product; an executable that depends on the
                // file's library is the wrong host unless it has debug dylibs on.
                message += "\nXcode hosted the preview in the active scheme's executable. Pass --scheme with the scheme "
                    + "that builds this file's library or app (`ios describe` lists them), or set ENABLE_DEBUG_DYLIB = YES on that target."
            }
            throw IOSError.bridgeFailed(tool: "RenderPreview", message: message)
        }
        return path
    }

    /// Xcode 27 groups what a preview supports under `supportedOverrides`.
    static func supportedOverrides(_ result: [String: Any]) -> [String: Any]? {
        result["supportedOverrides"] as? [String: Any]
    }

    static func supportedLocales(_ result: [String: Any]) -> [String] {
        supportedOverrides(result)?["localizations"] as? [String] ?? result["supportedLocalizations"] as? [String] ?? []
    }

    /// Xcode won't render while it resolves the workspace's packages ("PreviewBlockedReason: Waiting for
    /// packages to load"), which a freshly started tool service is often still doing on the first call.
    static func isWaitingForPackages(_ message: String) -> Bool {
        message.contains("Waiting for packages to load")
    }

    /// Runs `body`, trying again every `interval` seconds while it fails only because packages are still
    /// loading, for up to `limit` seconds; any other error, or the last one past the limit, is thrown.
    static func untilPackagesLoad<T>(limit: TimeInterval = 180, interval: TimeInterval = 3,
                                     now: () -> Date = Date.init,
                                     sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                                     onWait: () -> Void = {}, _ body: () throws -> T) throws -> T {
        let deadline = now().addingTimeInterval(limit)
        while true {
            do {
                return try body()
            } catch let IOSError.bridgeFailed(_, message) where isWaitingForPackages(message) && now() < deadline {
                onWait()
                sleep(interval)
            }
        }
    }

    /// RenderPreview takes the file's path in the project navigator ("App/Views/Home.swift"),
    /// not on disk; find it by file name and pick the match whose folders fit the given path.
    static func projectPath(of file: String, in workspace: String, bridge: XcodeBridge) throws -> String {
        let name = (file as NSString).lastPathComponent
        let result = try bridge.call("XcodeGlob", ["workspaceIdentifier": workspace, "pattern": "**/\(name)"])
        let matches = result["matches"] as? [String] ?? []
        guard let best = bestMatch(for: file, among: matches) else {
            throw IOSError.bridgeFailed(tool: "XcodeGlob", message: "\(name) isn't part of the project")
        }
        return best
    }

    /// The candidate sharing the longest run of trailing path components with `file`.
    static func bestMatch(for file: String, among candidates: [String]) -> String? {
        let wanted = Array(URL(fileURLWithPath: file).standardizedFileURL.pathComponents.reversed())
        func score(_ candidate: String) -> Int {
            zip(wanted, candidate.split(separator: "/").reversed()).prefix { $0 == String($1) }.count
        }
        return candidates.max { score($0) < score($1) }.flatMap { score($0) > 0 ? $0 : nil }
    }

    /// Accepts the variant overrides in either shape Xcode may return: a dictionary of
    /// group → values, or a list of {name, values}.
    static func variants(_ value: Any?) -> [String: [String]] {
        if let dict = value as? [String: [String]] { return dict }
        if let dict = value as? [String: Any] {
            return dict.compactMapValues { ($0 as? [String]) ?? ($0 as? [[String: Any]])?.compactMap { $0["name"] as? String } }
        }
        if let list = value as? [[String: Any]] {
            var out: [String: [String]] = [:]
            for group in list {
                guard let name = group["name"] as? String ?? group["group"] as? String else { continue }
                out[name] = (group["values"] as? [String]) ?? (group["variants"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
            }
            return out
        }
        return [:]
    }
}
