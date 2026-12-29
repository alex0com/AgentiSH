import AgentCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// fetch_url: downloads with URLSession on the device (faster than the emulated Linux, and with the
/// device's proxy and VPN settings).
struct FetchTool: Sendable {
    /// Body, content type and HTTP status for a URL. Replaced in tests.
    typealias Fetch = @Sendable (URL) async throws -> (data: Data, contentType: String, status: Int, finalURL: URL)

    let fetch: Fetch
    let outputLimit: Int

    static let live: Fetch = { url in
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("LocalAgentShell/1.0 (fetch_url)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as? HTTPURLResponse
        return (data, http?.value(forHTTPHeaderField: "Content-Type") ?? "", http?.statusCode ?? 200, response.url ?? url)
    }

    func run(url raw: String) async -> ToolResult {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host != nil else {
            return .text("\(raw) is not a web address. Example: https://example.com/page", isError: true)
        }
        do {
            let response = try await fetch(url)
            let type = response.contentType.lowercased()
            let header = "HTTP \(response.status) \(response.finalURL.absoluteString)" + (type.isEmpty ? "" : " (\(type))")
            let isText = type.isEmpty || type.hasPrefix("text/") || type.contains("json") || type.contains("xml") || type.contains("javascript")
            guard isText, !FileTools.isBinary(response.data) else {
                return .text("\(header)\n\(FileTools.bytes(response.data.count)) of binary data, not shown. To save it, use run_command: wget -O file '\(url.absoluteString)'", isError: response.status >= 400)
            }
            var body = String(decoding: response.data, as: UTF8.self)
            if type.contains("html") || (type.isEmpty && body.range(of: "<html", options: .caseInsensitive) != nil) {
                body = HTMLText.plain(body)
            }
            return .text(header + "\n\n" + OutputCap.apply(body, limit: outputLimit), isError: response.status >= 400)
        } catch {
            return .text("Couldn't fetch \(url.absoluteString): \(error.localizedDescription)", isError: true)
        }
    }
}

/// Turns HTML into readable plain text: no scripts, styles or tags, block elements on their own
/// lines. From harness's web_fetch.
enum HTMLText {
    static func plain(_ html: String) -> String {
        var text = html
        for tag in ["script", "style", "noscript", "svg", "head"] {
            text = text.replacingOccurrences(of: "<\(tag)\\b[^>]*>[\\s\\S]*?</\(tag)>", with: " ", options: [.regularExpression, .caseInsensitive])
        }
        text = text.replacingOccurrences(of: "<!--[\\s\\S]*?-->", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: "<li\\b[^>]*>", with: "\n- ", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: "<(br|/p|/div|/h[1-6]|/li|/tr|/section|/article|/header|/footer|/pre|/blockquote)\\b[^>]*>", with: "\n", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: "<h[1-6]\\b[^>]*>", with: "\n\n## ", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let entities = ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'"]
        for (entity, value) in entities { text = text.replacingOccurrences(of: entity, with: value) }
        text = text.replacingOccurrences(of: "&#(\\d+);", with: " ", options: .regularExpression)
        let lines = text.components(separatedBy: .newlines)
            .map { $0.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces) }
        var output: [String] = []
        for line in lines where !(line.isEmpty && (output.last?.isEmpty ?? true)) { output.append(line) }
        return output.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
