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

    public private(set) var restricted = false
    public mutating func lookupFailed() { restricted = true }
    public mutating func userSteered() { restricted = false }
    public func permits(_ action: DesktopAction) -> Bool {
        guard restricted else { return true }
        switch action {
        case .research, .status, .done, .stop, .release, .releaseKey: return true
        default: return false
        }
    }

    public mutating func authorize(_ query: String, requests: [String], memoryFacts: [String] = []) -> Bool {
        approvedQuery(query, requests: requests, memoryFacts: memoryFacts) != nil
    }

    private static let piiMemoryLine = #"(?i)(@|\b(hrb|mandant\w*|gesellschafter\w*|location|wohnort|adresse|address|home|password|passwort|token|secret|api[ -]?key|linear|ticket\w*|client\w*|customer\w*|iban|konto\w*)\b|pr\s*#|\b\d{5}\b)"#

    private static func allowedMemoryWords(from memoryFacts: [String]) -> Set<String> {
        var result = Set<String>()
        for line in memoryFacts {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.range(of: piiMemoryLine, options: .regularExpression) == nil else { continue }
            for token in trimmed.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
                let lower = token.lowercased()
                if lower.count >= 2 { result.insert(lower) }
            }
        }
        return result
    }

    public mutating func approvedQuery(_ query: String, requests: [String], memoryFacts: [String] = []) -> String? {
        restricted = true
        guard queries.count < 3, (2...400).contains(query.count),
              !query.contains(where: \.isNewline), !query.contains("@") else { return nil }
        let blocked = #"\b(nicht|kein\w*|ohne|offline|lokal\w*|no|never|not|without|don't|don’t|private?|confidential|vertraulich\w*|passwort|password|token|api[ -]?key)\b"#
        let intent = #"\b(recherchier\w*|recherche|websuche|internetsuche|googl(e|en)|online|im (web|internet|netz)|web search|research|search the (web|internet)|on the web|look up)\b"#
        let possessive = #"\b(mein\w*|my)\b"#
        let options: String.CompareOptions = [.regularExpression, .caseInsensitive]
        guard !requests.contains(where: { $0.range(of: blocked, options: options) != nil }) else { return nil }
        func words(_ text: String) -> [String] {
            text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        for request in requests.reversed() {
            if query.contains("://") {
                let links = query.split(whereSeparator: \.isWhitespace).filter { $0.contains("://") }
                guard request.contains(query), links.allSatisfy({ token in
                    guard let url = URL(string: String(token)), ResearchURL.accepts(url),
                          url.query == nil, url.fragment == nil else { return false }
                    return request.split(whereSeparator: \.isWhitespace).contains(token)
                }) else { continue }
                return accept(query)
            }
            let explicit = request.range(of: intent, options: options) != nil
            let comparison = request.range(of: #"\b(günstig\w*|preis\w*|billig\w*|kaufberatung|angebote?|cheap\w*|prices?|deals?|affordable)\b"#, options: options) != nil &&
                request.range(of: #"\b(schau\w*|such\w*|vergleich\w*|find\w*|welche\w*|beste\w*|aktuell\w*|best|compare|which|search)\b"#, options: options) != nil &&
                request.range(of: #"\b(slack|mail|e-mail|finder|datei\w*|nachricht\w*|dokument\w*|clipboard|internal|intern\w*|inbox|meine\w*|our|my)\b"#, options: options) == nil
            guard explicit || comparison else { continue }
            if request.contains(query) { return accept(query) }
            if explicit {
                let requestWords = Set(words(request).map { $0.lowercased() }.filter { $0.count >= 2 })
                let usesPossessive = request.range(of: possessive, options: options) != nil
                let memoryWords = usesPossessive ? Self.allowedMemoryWords(from: memoryFacts) : []
                let grounded = requestWords.union(memoryWords)
                let queryTokens = words(query).map { $0.lowercased() }.filter { $0.count >= 2 }
                if !queryTokens.isEmpty,
                   queryTokens.allSatisfy({ token in
                       grounded.contains(token) || (token.count >= 4 && grounded.contains(where: { $0.contains(token) || (token.contains($0) && $0.count >= 4) }))
                   })
                {
                    return accept(query)
                }
            }
            guard comparison else { continue }
            // A rewritten product query may add a region, date or private
            // context. Only transmit the longest shared span of USER words.
            let source = words(request)
            let proposed = words(query.lowercased())
            var best = [String]()
            for i in source.indices {
                for j in proposed.indices where proposed[j] == source[i].lowercased() {
                    var n = 0
                    while i+n < source.count, j+n < proposed.count,
                          source[i+n].lowercased() == proposed[j+n] { n += 1 }
                    if n > best.count { best = Array(source[i..<(i+n)]) }
                }
            }
            if best.count >= 2, best.contains(where: { $0.count >= 4 }) { return accept(best.joined(separator: " ")) }
        }
        return nil
    }

    private mutating func accept(_ query: String) -> String? {
        guard queries.insert(query.lowercased()).inserted else { return nil }
        restricted = false
        return query
    }
}
