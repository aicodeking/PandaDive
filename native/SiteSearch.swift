import Foundation

enum SiteSearch {
    typealias Fetch = (URL, Int) async throws -> Data

    static func resultsURL(homepage: URL, terms: String) async throws -> URL? {
        try await resultsURL(homepage: homepage, terms: terms, fetch: download)
    }

    static func resultsURL(homepage: URL, terms: String, fetch: Fetch) async throws -> URL? {
        try Task.checkCancellation()
        guard !terms.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              homepage.baseURL == nil, homepage.query == nil,
              ["", "/"].contains(homepage.path(percentEncoded: true)),
              let host = homepage.host?.lowercased(), publicName(host),
              let home = resolve(homepage.absoluteString, against: homepage) else { return nil }

        do {
            let htmlLimit = 2 * 1024 * 1024
            let page = try await fetch(home, htmlLimit)
            try Task.checkCancellation()
            guard page.count <= htmlLimit, let href = advertisedLink(page),
                  let descriptor = resolve(href, against: home) else { return nil }
            try Task.checkCancellation()
            let limit = 64 * 1024
            let data = try await fetch(descriptor, limit)
            try Task.checkCancellation()
            guard data.count <= limit, let template = Description.read(data) else { return nil }
            return result(template, against: descriptor, terms: terms)
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            return nil
        }
    }

    private static func publicName(_ host: String) -> Bool {
        guard host.utf8.count <= 253,
              host.range(of: #"\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}\z"#,
                         options: .regularExpression) != nil else { return false }
        return !["localhost", "local", "internal", "lan", "home", "private", "arpa", "onion"]
            .contains(String(host.split(separator: ".").last!))
    }

    // Check the original path before Foundation normalizes relative dot segments.
    private static func resolve(_ raw: String, against base: URL) -> URL? {
        let path = raw.prefix { $0 != "?" }
        guard !raw.isEmpty, raw.utf8.count <= 8192, !raw.contains("#"),
              !raw.contains("\\"), !path.contains("%"), !path.contains("@"), !path.hasPrefix("///"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              let reference = URL(string: raw, encodingInvalidCharacters: false),
              let url = URL(string: reference.absoluteString, relativeTo: base)?.absoluteURL,
              url.scheme?.lowercased() == "https", url.host?.lowercased() == base.host?.lowercased(),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              let host = url.host?.lowercased(),
              let authority = url.absoluteString.dropFirst(8).split(whereSeparator: { "/?".contains($0) }).first,
              [host, host + ":443"].contains(authority.lowercased()) else { return nil }
        return url
    }

    private static func advertisedLink(_ data: Data) -> String? {
        guard let html = String(data: data, encoding: .utf8), !html.contains("\0") else { return nil }
        let end = html.range(of: "</head>", options: .caseInsensitive)?.upperBound ?? html.endIndex
        let head = String(html[..<end])
        guard head.range(of: "<!ENTITY", options: .caseInsensitive) == nil,
              head.range(of: #"(?i)<!doctype\s+(?!html\s*>)"#, options: .regularExpression) == nil,
              let document = try? XMLDocument(xmlString: head, options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]),
              let links = try? document.nodes(forXPath: "//head/link") as? [XMLElement] else { return nil }
        for link in links {
            let rel = link.attribute(forName: "rel")?.stringValue?.lowercased()
            let type = link.attribute(forName: "type")?.stringValue?.lowercased()
            if rel?.split(whereSeparator: { $0.isWhitespace }).contains("search") == true,
               type == "application/opensearchdescription+xml" {
                return link.attribute(forName: "href")?.stringValue
            }
        }
        return nil
    }

    // Retain only the published query field. Never substitute terms into a path or another parameter.
    private static func result(_ template: String, against base: URL, terms: String) -> URL? {
        guard let mark = template.firstIndex(of: "?"), !template.contains("#"),
              let endpoint = mark == template.startIndex ? base : resolve(String(template[..<mark]), against: base),
              var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { return nil }
        var seen = Set<Substring>()
        var key: Substring?
        for field in template[template.index(after: mark)...].split(separator: "&", omittingEmptySubsequences: false) {
            let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, seen.insert(pair[0]).inserted,
                  pair[0].range(of: #"\A[A-Za-z0-9._~-]+\z"#, options: .regularExpression) != nil else { return nil }
            if pair[1] == "{searchTerms}" {
                guard key == nil else { return nil }
                key = pair[0]
            } else if pair[1].range(of: #"\A(?:\{[\w:.-]+\?\}|[a-zA-Z0-9._~-]|%[0-9a-fA-F]{2})*\z"#,
                                    options: .regularExpression) == nil { return nil }
        }
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        guard let key, let value = terms.addingPercentEncoding(withAllowedCharacters: safe) else { return nil }
        parts.percentEncodedQuery = "\(key)=\(value)"
        return parts.url
    }

    private final class Description: NSObject, XMLParserDelegate {
        private var depth = 0
        private var template: String?

        static func read(_ data: Data) -> String? {
            guard let xml = String(data: data, encoding: .utf8), !xml.contains("\0"),
                  !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { return nil }
            let parser = XMLParser(data: data)
            let delegate = Description()
            parser.delegate = delegate
            parser.shouldProcessNamespaces = true
            parser.externalEntityResolvingPolicy = .never
            guard parser.parse(), parser.parserError == nil, delegate.depth == 0 else { return nil }
            return delegate.template
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI namespace: String?,
                    qualifiedName: String?, attributes attrs: [String: String]) {
            depth += 1
            let standard = namespace == "http://a9.com/-/spec/opensearch/1.1/"
            if depth == 1 && (!standard || name != "OpenSearchDescription") { parser.abortParsing() }
            if depth == 2, standard, name == "Url", attrs["type"]?.lowercased() == "text/html",
               (attrs["method"] ?? "GET").uppercased() == "GET",
               (attrs["rel"] ?? "results").split(separator: " ").contains("results"), template == nil {
                template = attrs["template"]
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            depth -= 1
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let trust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            completionHandler(trust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func download(_ url: URL, limit: Int) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        // Request desktop metadata to avoid redirects to alternate mobile origins.
        config.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0 (Macintosh; Mac OS X) AppleWebKit/605.1.15 Safari/605.1.15"]
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 6
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == url,
              response.expectedContentLength <= limit else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            if data.count.isMultiple(of: 4096) { try Task.checkCancellation() }
            data.append(byte)
        }
        return data
    }
}
