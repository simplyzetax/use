import Foundation

/// Resolve only a unique installed variant (e.g. "Editor (Beta)").
/// An exact name always wins. Never use a substring of an arbitrary app name.
public enum AppDestination {
    public static func resolve(_ request: String, installed: [URL]) -> URL? {
        let name = request.lowercased().replacingOccurrences(of: #"\.app$"#, with: "", options: .regularExpression)
        guard !name.isEmpty, !name.contains("/") else { return nil }
        let apps = installed.filter { $0.pathExtension.lowercased() == "app" }
        func stem(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent.lowercased() }
        if let exact = apps.first(where: { stem($0) == name }) { return exact }
        let variants = apps.filter { url in
            [" (beta)", " (alpha)", " (preview)"].contains { stem(url) == name + $0 }
        }
        return variants.count == 1 ? variants.first : nil
    }
}

/// Compare live AX document URLs, never a window title, screenshot or model claim.
public struct NavigationTarget: Sendable {
    private let target: URLComponents

    public init?(_ url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
        target = parts
    }

    public func matches(_ raw: String?) -> Bool {
        guard let raw, let page = URLComponents(string: raw),
              page.user == nil, page.password == nil, let scheme = page.scheme?.lowercased(),
              scheme == target.scheme?.lowercased() || (scheme == "https" && target.scheme?.lowercased() == "http"),
              let host = page.host?.lowercased(), let wanted = target.host?.lowercased(),
              host == wanted || host == "www." + wanted || "www." + host == wanted else { return false }
        func port(_ parts: URLComponents) -> Int? {
            parts.port == (parts.scheme?.lowercased() == "https" ? 443 : 80) ? nil : parts.port
        }
        func path(_ parts: URLComponents) -> String {
            let path = parts.percentEncodedPath
            return path.hasSuffix("/") ? String(path.dropLast()) : path
        }
        return port(page) == port(target) && path(page) == path(target)
            && (target.percentEncodedQuery == nil || page.percentEncodedQuery == target.percentEncodedQuery)
            && (target.percentEncodedFragment == nil || page.percentEncodedFragment == target.percentEncodedFragment)
    }
}
