import Foundation

public enum ResearchURL {
    /// This mode reads public HTTPS pages. Reject credentials, custom ports,
    /// single-label hosts, literal addresses and local service names.
    public static func accepts(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased(),
              !host.contains(":"), host.contains("."), let tld = host.components(separatedBy: ".").last,
              tld.count >= 2, tld.allSatisfy(\.isLetter),
              !["localhost","local","internal","home","lan","arpa"].contains(tld) else { return false }
        return true
    }

    public static func search(_ question: String) -> URL {
        var url = URLComponents(string: "https://html.duckduckgo.com/html/")!
        url.queryItems = [URLQueryItem(name: "q", value: question)]
        return url.url!
    }

    public static func result(_ link: String) -> URL? {
        guard var url = URL(string: link) else { return nil }
        if url.host?.hasSuffix("duckduckgo.com") == true,
           let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "uddg" })?.value,
           let direct = URL(string: target) { url = direct }
        guard accepts(url), url.host?.hasSuffix("duckduckgo.com") != true else { return nil }
        return url
    }
}

/// Only the user's own search text can leave the desktop via the research tool.
/// A screenshot, model-generated URL or web result cannot supply new query words.
public struct ResearchScope {
    private var queries = Set<String>()
    public init() {}

    public mutating func authorize(_ query: String, requests: [String]) -> Bool {
        guard queries.count < 3, (2...400).contains(query.count),
              !query.contains(where: \.isNewline), !query.contains("@"),
              !query.contains("://") || query.split(whereSeparator: \.isWhitespace)
                .filter({ $0.contains("://") }).allSatisfy({ token in
                    guard let url = URL(string: String(token)), ResearchURL.accepts(url),
                          url.query == nil, url.fragment == nil else { return false }
                    return requests.contains { $0.split(whereSeparator: \.isWhitespace).contains(token) }
                }) else { return false }

        let blocked = #"\b(nicht|kein\w*|ohne|offline|lokal\w*|no|never|not|without|don't|don’t|private?|confidential|vertraulich\w*|passwort|password|token|api[ -]?key)\b"#
        let intent = #"\b(recherchier\w*|recherche|websuche|internetsuche|googl(e|en|e mal)|online|im (web|internet|netz)|web search|research|search the (web|internet)|on the web|look up)\b"#
        guard !requests.contains(where: { $0.range(of: blocked, options: [.regularExpression, .caseInsensitive]) != nil }),
              requests.contains(where: {
                  $0.contains(query) && ($0.range(of: intent, options: [.regularExpression, .caseInsensitive]) != nil
                      || query.contains("https://"))
              }) else { return false }
        return queries.insert(query.lowercased()).inserted
    }
}
