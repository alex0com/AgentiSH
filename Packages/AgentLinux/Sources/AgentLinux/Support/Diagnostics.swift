// Adapted from Swipterm (https://github.com/swipt-automation/Swipterm, Shared/ErrorMessage.swift and
// Shared/HTTPStatusError.swift), copyright (C) 2026 nekohasekai, GPLv3.

import Foundation

/// A server answered with a status other than 2xx.
struct HTTPStatusError: LocalizedError {
    let url: URL?
    let statusCode: Int

    var errorDescription: String? {
        let status = "HTTP \(statusCode) \(HTTPURLResponse.localizedString(forStatusCode: statusCode))"
        guard let url else { return status }
        return "\(url.diagnosticLocation): \(status)"
    }
}

extension HTTPURLResponse {
    func requireSuccess() throws {
        guard (200 ..< 300).contains(statusCode) else {
            throw HTTPStatusError(url: url, statusCode: statusCode)
        }
    }
}

/// A plain message, for failures that have no better error type.
struct LinuxSetupError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

extension POSIXError {
    static func message(_ code: Int32) -> String {
        "\(String(cString: strerror(code))) (errno \(code))"
    }

    init(_ code: Int32, operation: String, path: String? = nil) {
        var info = [NSLocalizedDescriptionKey: "\(operation): \(Self.message(code))"]
        info[NSFilePathErrorKey] = path
        self.init(POSIXErrorCode(rawValue: code)!, userInfo: info)
    }
}

extension Error {
    /// Every detail the error and its underlying errors have, one per line, for showing a failure.
    public var diagnosticMessage: String {
        var details: [String] = []
        var failingURL: URL?
        func append(_ value: String?) {
            guard var text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
            if let failingURL, !failingURL.isFileURL {
                text = text.replacingOccurrences(of: failingURL.absoluteString, with: failingURL.diagnosticLocation)
            }
            guard !details.contains(where: { $0.contains(text) }) else { return }
            details.append(text)
        }

        var current: (any Error)? = self
        var seen: [NSError] = []
        while let error = current {
            let nsError = error as NSError
            guard !seen.contains(where: { $0 === nsError }) else { break }
            seen.append(nsError)
            failingURL = nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL
            if let decoding = error as? DecodingError {
                let context: DecodingError.Context
                switch decoding {
                case let .dataCorrupted(value), let .typeMismatch(_, value),
                     let .valueNotFound(_, value), let .keyNotFound(_, value):
                    context = value
                @unknown default:
                    append(String(describing: decoding))
                    return details.joined(separator: "\n")
                }
                let path = context.codingPath.reduce(into: "") { path, key in
                    if let index = key.intValue {
                        path += "[\(index)]"
                    } else {
                        path += path.isEmpty ? key.stringValue : ".\(key.stringValue)"
                    }
                }
                append(path.isEmpty ? context.debugDescription : "\(path): \(context.debugDescription)")
                current = context.underlyingError
            } else {
                let debug = nsError.userInfo[NSDebugDescriptionErrorKey] as? String
                let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? any Error
                let posixCode = nsError.domain == NSPOSIXErrorDomain ? Int32(exactly: nsError.code) : nil
                let formatError = nsError.domain == NSCocoaErrorDomain
                    && [CocoaError.Code.coderReadCorrupt, .propertyListReadCorrupt].contains(CocoaError.Code(rawValue: nsError.code))
                if posixCode != nil || (formatError && (debug?.isEmpty == false || underlying != nil)) {
                    append(nsError.userInfo[NSLocalizedDescriptionKey] as? String)
                    append(nsError.userInfo[NSLocalizedFailureReasonErrorKey] as? String)
                } else if nsError.domain == String(reflecting: type(of: error)), !(error is any LocalizedError) {
                    append("\(type(of: error)): \(error)")
                } else {
                    append(nsError.localizedDescription)
                    append(nsError.localizedFailureReason)
                }
                append(nsError.localizedRecoverySuggestion)
                append(debug)
                if let posixCode { append(POSIXError.message(posixCode)) }
                if nsError.domain == NSURLErrorDomain { append("\(nsError.domain) \(nsError.code)") }
                if let path = nsError.userInfo[NSFilePathErrorKey] as? String {
                    append(path)
                }
                append(failingURL?.diagnosticLocation)
                current = underlying
            }
        }
        return details.isEmpty ? String(describing: self) : details.joined(separator: "\n")
    }
}

extension URL {
    /// The URL without credentials, query or fragment, for messages.
    var diagnosticLocation: String {
        if isFileURL { return path }
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: true) else { return host ?? path }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string ?? path
    }
}
