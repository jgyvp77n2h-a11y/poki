import Foundation
import PokiCore

/// `file`: the owner's Documents folder, reachable from an MCP client.
///
/// Poki shares its Documents in Files (UIFileSharingEnabled), so a file put here shows up in
/// Files → On My iPhone → Poki and can be tapped, which is how a `.shortcut` file reaches
/// Shortcuts' add sheet. It is also the only way a computer can hand the phone a file without
/// the USB device stack, which one tool at a time may hold.
///
/// Everything stays inside Documents: a path with `..`, an absolute path or an empty one is
/// refused before anything is touched.
enum FileTools {
    /// A base64 payload is about 4/3 of the bytes; this keeps one call near 4.5 MB of file.
    static let maximumPayload = 6_000_000
    /// A read hands back text or base64 only up to this, so an answer stays sendable.
    static let maximumRead = 200_000
    static let maximumEntries = 200

    // MARK: MCP

    static var tools: [HostTool] {
        [HostTool(name: "file", description: description, schemaJSON: schemaJSON) { arguments, _, _ in
            answer(arguments: arguments)
        }]
    }

    static let description = "Put files into this iPhone's Poki Documents folder, list them and read them back. Put a file and the owner sees it in Files → On My iPhone → Poki (tap a .shortcut there to add it to Shortcuts). Actions: {action: \"put\", path: \"Shortcuts/Probe.shortcut\", content_base64: \"…\"} writes a file, making folders as needed and replacing one already there; {action: \"list\", path: \"Shortcuts\"} names what is there with sizes and dates; {action: \"get\", path: \"…\"} reads a file back as text, or as content_base64 when it is not text; {action: \"mkdir\", path: \"…\"} makes a folder; {action: \"rm\", path: \"…\"} deletes a file or folder. Paths are relative to Documents. The owner's private files are theirs: write under Documents/Shortcuts or a folder of your own rather than among the owner's, and delete only what you put there."

    static let schemaJSON = #"{"type":"object","properties":{"action":{"type":"string","enum":["put","get","list","mkdir","rm"],"description":"put writes a file, get reads one, list names a folder, mkdir makes one, rm deletes one."},"path":{"type":"string","description":"Relative to Documents, such as Shortcuts/Probe.shortcut. No leading slash and no ..."},"content_base64":{"type":"string","description":"The file's bytes, base64 encoded, for put. Up to 6000000 characters."},"content":{"type":"string","description":"The file's text, for put, instead of content_base64: written as UTF-8."}},"required":["action","path"],"additionalProperties":false}"#

    // MARK: Paths

    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// `Documents/<path>`, or nil when the path could leave the folder or names nothing.
    static func resolve(_ raw: String?) -> URL? {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let relative = trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
        let parts = relative.split(separator: "/", omittingEmptySubsequences: true)
        guard !parts.isEmpty else { return nil }
        guard !parts.contains(where: { $0 == ".." || $0 == "." }) else { return nil }
        return parts.reduce(documents) { url, part in url.appendingPathComponent(String(part)) }
    }

    /// "Documents/Shortcuts/Probe.shortcut", for answers.
    static func shown(_ url: URL) -> String {
        let root = documents.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(root) else { return url.lastPathComponent }
        return "Documents" + path.dropFirst(root.count)
    }

    static func size(_ bytes: Int) -> String {
        bytes < 1_024 ? "\(bytes) B"
            : bytes < 1_048_576 ? String(format: "%.1f KB", Double(bytes) / 1_024)
            : String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }

    // MARK: Actions

    static func answer(arguments: String) -> PokiCore.ToolAnswer {
        let args = (arguments.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] ?? [:]
        let action = (args["action"] as? String ?? "").lowercased()
        guard let url = resolve(args["path"] as? String) else {
            return fail("error: path must be relative to Documents, such as Shortcuts/Probe.shortcut; nothing was done.")
        }
        switch action {
        case "put":
            return put(url, args: args)
        case "get":
            return get(url)
        case "list":
            return list(url)
        case "mkdir":
            return mkdir(url)
        case "rm":
            return remove(url)
        default:
            return fail("error: action must be put, get, list, mkdir or rm; nothing was done.")
        }
    }

    private static func put(_ url: URL, args: [String: Any]) -> PokiCore.ToolAnswer {
        let data: Data
        if let encoded = args["content_base64"] as? String {
            guard encoded.count <= maximumPayload else {
                return fail("error: content_base64 is over \(maximumPayload) characters; nothing was written.")
            }
            guard let decoded = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) else {
                return fail("error: content_base64 is not base64; nothing was written.")
            }
            data = decoded
        } else if let text = args["content"] as? String {
            guard text.utf8.count <= maximumPayload else {
                return fail("error: content is over \(maximumPayload) bytes; nothing was written.")
            }
            data = Data(text.utf8)
        } else {
            return fail("error: put needs content_base64 or content; nothing was written.")
        }
        let existed = FileManager.default.fileExists(atPath: url.path)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            return fail("error: could not write \(shown(url)): \(error.localizedDescription)")
        }
        return ok("put \(shown(url)) (\(size(data.count))\(existed ? ", replaced the one there" : "")). It is in Files → On My iPhone → Poki.")
    }

    private static func get(_ url: URL) -> PokiCore.ToolAnswer {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return fail("no_file: nothing at \(shown(url)).")
        }
        if (attributes[.type] as? FileAttributeType) == .typeDirectory {
            return list(url)
        }
        let bytes = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard bytes <= maximumRead else {
            return fail("too_big: \(shown(url)) is \(size(bytes)); only files up to \(size(maximumRead)) are read back. Get it on the computer instead.")
        }
        guard let data = try? Data(contentsOf: url) else {
            return fail("error: could not read \(shown(url)).")
        }
        if let text = String(data: data, encoding: .utf8) {
            return ok("get \(shown(url)) (\(size(bytes))):\n\(text)")
        }
        return ok("get \(shown(url)) (\(size(bytes))), not text, base64:\n\(data.base64EncodedString())")
    }

    private static func list(_ url: URL) -> PokiCore.ToolAnswer {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys) else {
            return fail("no_folder: nothing at \(shown(url)). Put a file there first, or mkdir it.")
        }
        guard !entries.isEmpty else { return ok("list \(shown(url)): empty.") }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let sorted = entries.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        var lines: [String] = []
        for entry in sorted.prefix(maximumEntries) {
            let values = try? entry.resourceValues(forKeys: Set(keys))
            let isFolder = values?.isDirectory == true
            let bytes = values?.fileSize ?? 0
            let when = values?.contentModificationDate.map(formatter.string(from:)) ?? ""
            lines.append("- \(entry.lastPathComponent)\(isFolder ? "/" : "")  \(isFolder ? "folder" : size(bytes))  \(when)")
        }
        let more = sorted.count > maximumEntries ? "\n…and \(sorted.count - maximumEntries) more" : ""
        return ok("list \(shown(url)) (\(sorted.count)):\n" + lines.joined(separator: "\n") + more)
    }

    private static func mkdir(_ url: URL) -> PokiCore.ToolAnswer {
        let existed = FileManager.default.fileExists(atPath: url.path)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            return fail("error: could not make \(shown(url)): \(error.localizedDescription)")
        }
        return ok(existed ? "mkdir \(shown(url)): already there." : "mkdir \(shown(url)).")
    }

    private static func remove(_ url: URL) -> PokiCore.ToolAnswer {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return fail("no_file: nothing at \(shown(url)).")
        }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            return fail("error: could not delete \(shown(url)): \(error.localizedDescription)")
        }
        return ok("rm \(shown(url)).")
    }

    private static func ok(_ text: String) -> PokiCore.ToolAnswer {
        PokiCore.ToolAnswer(text: text, jpeg: nil, isError: false)
    }

    private static func fail(_ text: String) -> PokiCore.ToolAnswer {
        PokiCore.ToolAnswer(text: text, jpeg: nil, isError: true)
    }
}
