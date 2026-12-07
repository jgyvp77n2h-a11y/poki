import Foundation
import PokiCore
import SwiftUI
import UIKit

/// `shortcut`: the owner's own iOS Shortcuts, run by name from an MCP client or the app.
///
/// iOS gives an app no list of the owner's shortcuts and no way to run one in the background. The
/// only documented path is to open `shortcuts://x-callback-url/run-shortcut` while the app is in
/// front; Shortcuts runs the shortcut and opens the app again at `x-success` with its text output.
/// That is the same call Poki already makes for its Loopback shortcut, with a per-run token so two
/// runs cannot be confused and a run that never comes back ends as outcome_unknown rather than
/// being retried.
@MainActor
final class ShortcutRunner: ObservableObject {
    static let shared = ShortcutRunner()

    /// The most a run waits for Shortcuts. The tool's own timeout can be shorter.
    static let defaultTimeout: TimeInterval = 120
    static let maximumTimeout: TimeInterval = 300
    static let minimumTimeout: TimeInterval = 5
    static let maximumOutput = 8_000
    static let maximumNames = 50
    static let maximumNameLength = 100

    private static let allowedKey = "shortcuts.allowed.names"

    @Published private(set) var allowed: [String]

    private final class Pending {
        private var outcome: Outcome?
        private var continuation: CheckedContinuation<Outcome, Never>?

        func finish(_ outcome: Outcome) {
            if let continuation {
                self.continuation = nil
                continuation.resume(returning: outcome)
            } else {
                self.outcome = outcome
            }
        }

        func wait() async -> Outcome {
            await withCheckedContinuation { continuation in
                if let outcome {
                    continuation.resume(returning: outcome)
                } else {
                    self.continuation = continuation
                }
            }
        }
    }

    enum Outcome {
        case done(String?)
        case cancelled
        case failed(String)
        case timeout
    }

    private var waiting: [String: Pending] = [:]

    private init() {
        allowed = Self.clean(UserDefaults.standard.stringArray(forKey: Self.allowedKey) ?? [])
    }

    // MARK: Allowlist

    /// Names are exact (Shortcuts matches them as typed), so only spaces and new lines at the ends go.
    @discardableResult
    func allow(_ raw: String) -> Bool {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= Self.maximumNameLength else { return false }
        guard !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return false }
        guard !allowed.contains(name), allowed.count < Self.maximumNames else { return false }
        allowed.append(name)
        save()
        return true
    }

    func forget(_ name: String) {
        allowed.removeAll { $0 == name }
        save()
    }

    func forget(at offsets: IndexSet) {
        allowed.remove(atOffsets: offsets)
        save()
    }

    private func save() {
        UserDefaults.standard.set(allowed, forKey: Self.allowedKey)
    }

    private static func clean(_ stored: [String]) -> [String] {
        var seen = Set<String>()
        var names: [String] = []
        for raw in stored {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.count <= maximumNameLength,
                  !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  seen.insert(name).inserted else { continue }
            names.append(name)
            if names.count == maximumNames { break }
        }
        return names
    }

    // MARK: MCP

    /// The tool an MCP client sees. It is merged into whatever host tools the app already has.
    static var tools: [HostTool] {
        [HostTool(name: "shortcut", description: description, schemaJSON: schemaJSON) { arguments, _, timeLeft in
            await ShortcutRunner.shared.answer(arguments: arguments, timeLeft: timeLeft)
        }]
    }

    static let description = "Run one of the owner's iOS Shortcuts by its exact name and return its text output. Actions: {action: \"list\"} names the shortcuts the owner allowed; {action: \"run\", name: \"…\", input: \"…\", timeout_ms: 120000} opens Shortcuts, runs it and waits for the text it gives back. Only the names the owner allowed in Poki's settings run. The phone must be unlocked and Poki in front: iOS runs a shortcut only from the app that opens it, so the phone shows Shortcuts for the run and comes back to Poki when it ends. Output is text only; images and files cannot come back. A run that does not answer in time is outcome_unknown: check the phone before running it again."

    static let schemaJSON = #"{"type":"object","properties":{"action":{"type":"string","enum":["list","run"],"description":"list: the shortcuts the owner allowed. run: run one of them by name."},"name":{"type":"string","description":"The shortcut's exact name in the Shortcuts app."},"input":{"type":"string","description":"Optional text passed to the shortcut as its input."},"timeout_ms":{"type":"integer","minimum":5000,"maximum":300000,"description":"How long to wait for the shortcut, in milliseconds. Default 120000, maximum 300000."}},"required":["action"],"additionalProperties":false}"#

    func answer(arguments: String, timeLeft: Double?) async -> PokiCore.ToolAnswer {
        let args = (arguments.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] ?? [:]
        let action = (args["action"] as? String ?? "").lowercased()
        switch action {
        case "list":
            guard !allowed.isEmpty else {
                return PokiCore.ToolAnswer(
                    text: "no shortcuts are allowed yet. The owner adds them in Poki → Settings → External Connections → Shortcuts.",
                    jpeg: nil, isError: false)
            }
            return PokiCore.ToolAnswer(
                text: "allowed shortcuts (\(allowed.count)):\n" + allowed.map { "- \($0)" }.joined(separator: "\n"),
                jpeg: nil, isError: false)
        case "run":
            guard let raw = args["name"] as? String else {
                return PokiCore.ToolAnswer(text: "error: name is required; nothing was run.", jpeg: nil, isError: true)
            }
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                return PokiCore.ToolAnswer(text: "error: name is empty; nothing was run.", jpeg: nil, isError: true)
            }
            guard allowed.contains(name) else {
                return PokiCore.ToolAnswer(
                    text: "not_allowed: “\(name)” is not one of the shortcuts the owner allowed. \(allowed.isEmpty ? "The owner has not allowed any yet." : "Allowed: \(allowed.joined(separator: ", ")).")",
                    jpeg: nil, isError: true)
            }
            let input = (args["input"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            var timeout = Self.defaultTimeout
            if let number = args["timeout_ms"] as? NSNumber {
                timeout = number.doubleValue / 1000
            }
            timeout = min(max(timeout, Self.minimumTimeout), Self.maximumTimeout)
            if let timeLeft {
                // Leave a moment for the answer to travel back to the client.
                timeout = min(timeout, max(Self.minimumTimeout, timeLeft - 3))
            }
            let outcome = await run(name: name, input: input, timeout: timeout)
            return Self.answer(name: name, outcome: outcome, timeout: timeout)
        default:
            return PokiCore.ToolAnswer(
                text: "error: action must be list or run; nothing was run.", jpeg: nil, isError: true)
        }
    }

    private static func answer(name: String, outcome: Outcome, timeout: TimeInterval) -> PokiCore.ToolAnswer {
        switch outcome {
        case .done(let output):
            let text = output?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if text.isEmpty {
                return PokiCore.ToolAnswer(text: "done: “\(name)” finished and returned no text.", jpeg: nil, isError: false)
            }
            let clipped = text.count > maximumOutput ? String(text.prefix(maximumOutput)) + "\n[output cut at \(maximumOutput) characters]" : text
            return PokiCore.ToolAnswer(text: "done: “\(name)” returned:\n\(clipped)", jpeg: nil, isError: false)
        case .cancelled:
            return PokiCore.ToolAnswer(text: "cancelled: “\(name)” was stopped in Shortcuts; nothing else was run.", jpeg: nil, isError: true)
        case .failed(let message):
            return PokiCore.ToolAnswer(text: "error: “\(name)” failed: \(message)", jpeg: nil, isError: true)
        case .timeout:
            return PokiCore.ToolAnswer(
                text: "outcome_unknown: no answer from “\(name)” within \(Int(timeout)) s. It may still be running or may have stopped; check the phone before running it again.",
                jpeg: nil, isError: true)
        }
    }

    // MARK: Running

    /// Runs one shortcut and waits for Shortcuts to come back. Only while Poki is in front: iOS
    /// ignores an app's request to open another app from the background.
    func run(name: String, input: String?, timeout: TimeInterval) async -> Outcome {
        guard UIApplication.shared.applicationState == .active else {
            return .failed("not_in_front. Open Poki on the iPhone and keep it in front; iOS runs a shortcut only from the app that opens it.")
        }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        guard let url = Self.runURL(name: name, input: input, token: token) else {
            return .failed("could not build the Shortcuts link for “\(name)”.")
        }
        let pending = Pending()
        waiting[token] = pending
        guard await UIApplication.shared.open(url) else {
            waiting[token] = nil
            return .failed("iOS did not open Shortcuts. Check that the Shortcuts app is installed and Poki is in front.")
        }
        let clock = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.finish(token: token, with: .timeout) }
        }
        let outcome = await pending.wait()
        clock.cancel()
        waiting[token] = nil
        return outcome
    }

    /// The Shortcuts app's answer, taken off the main actor. `open(link:)` in the app is not
    /// main-actor isolated, and naming `shared` from there made the release build's type-check of
    /// the app's `body` give up; this only reads the URL and hops back for the waiting run.
    /// True when `url` was this app's shortcut-result callback.
    @discardableResult
    nonisolated static func handleLink(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "poki",
              url.host()?.lowercased() == "shortcut-result" else { return false }
        Task { @MainActor in shared.handle(url) }
        return true
    }

    /// The Shortcuts app's answer. True when `url` was one, whether or not a run still waits for it.
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "poki",
              url.host()?.lowercased() == "shortcut-result" else { return false }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let token = value("token") else { return true }
        switch url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
        case "done":
            finish(token: token, with: .done(value("result")))
        case "cancelled":
            finish(token: token, with: .cancelled)
        case "failed":
            finish(token: token, with: .failed(value("errorMessage") ?? "the shortcut stopped with an error."))
        default:
            break
        }
        return true
    }

    private func finish(token: String, with outcome: Outcome) {
        waiting.removeValue(forKey: token)?.finish(outcome)
    }

    /// `shortcuts://x-callback-url/run-shortcut?name=…&input=text&text=…&x-success=…&x-cancel=…&x-error=…`
    /// Every value is percent-encoded to unreserved characters, so a callback's own `?`, `&` and `=`
    /// reach Shortcuts whole instead of splitting the outer query.
    nonisolated static func runURL(name: String, input: String?, token: String) -> URL? {
        func callback(_ outcome: String) -> String { "poki://shortcut-result/\(outcome)?token=\(token)" }
        var pairs: [(String, String)] = [("name", name)]
        if let input, !input.isEmpty { pairs += [("input", "text"), ("text", input)] }
        pairs += [("x-success", callback("done")), ("x-cancel", callback("cancelled")), ("x-error", callback("failed"))]
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let query = pairs.map { key, value in
            let encoded = value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
            return "\(key)=\(encoded)"
        }.joined(separator: "&")
        guard var components = URLComponents(string: "shortcuts://x-callback-url/run-shortcut") else { return nil }
        components.percentEncodedQuery = query
        return components.url
    }
}

// MARK: - Settings

/// The exact names an agent may run. iOS gives no list to pick from, so the owner types them.
struct ShortcutAllowlistView: View {
    @ObservedObject private var runner = ShortcutRunner.shared
    @State private var draft = ""
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                TextField("Shortcut name", text: $draft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(add)
                Button("Add", action: add)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if let message {
                    Text(message).font(.footnote).foregroundStyle(.red)
                }
            } header: {
                Text("Add a Shortcut")
            } footer: {
                Text("Type the name exactly as it appears in the Shortcuts app. An agent can run only the shortcuts in this list.")
            }

            Section {
                if runner.allowed.isEmpty {
                    Text("No shortcuts yet. An agent can run none.")
                        .foregroundStyle(.secondary)
                }
                ForEach(runner.allowed, id: \.self) { name in
                    Text(name)
                }
                .onDelete { runner.forget(at: $0) }
            } header: {
                Text("Allowed")
            } footer: {
                Text("The phone must be unlocked and Poki in front. iOS opens Shortcuts for the run and comes back to Poki when it ends; output comes back as text only.")
            }
        }
        .navigationTitle("Shortcuts")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func add() {
        if runner.allow(draft) {
            draft = ""
            message = nil
        } else {
            message = "That name is empty, too long, already listed, or the list is full."
        }
    }
}
