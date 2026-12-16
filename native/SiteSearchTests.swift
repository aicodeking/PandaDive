import Foundation

@main
struct SiteSearchTests {
    static let site = "https://www.example.org/"
    static let link = "meta/search.xml?lang=en&amp;region=us"
    static let template = "find?q={searchTerms}&amp;page={startPage?}&amp;src=web"
    static let terms = "a +&=#%20/é"

    static func html(_ href: String) -> String {
        """
        <html><head><!-- <link rel="search" href="/ignored"> -->
        <link href="\(href)" type='application/opensearchdescription+xml' rel="alternate SEARCH">
        </head><body></body></html>
        """
    }

    static func xml(_ route: String, method: String = "GET") -> String {
        """
        <?xml version="1.0"?>
        <OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/">
        <Url type="application/json" template="/ignore?q={searchTerms}"/>
        <Url type="text/html" method="\(method)" template="\(route)"/>
        </OpenSearchDescription>
        """
    }

    struct Failure: Error { let name: String }

    static func main() async {
        do { try await run() }
        catch {
            print("FAIL \(error)")
            exit(1)
        }
    }

    static func run() async throws {
        if CommandLine.arguments.contains("--live") {
            let result = try await SiteSearch.resultsURL(homepage: URL(string: "https://www.youtube.com/")!,
                                                         terms: "aicodeking")
            guard result?.absoluteString == "https://www.youtube.com/results?search_query=aicodeking" else {
                throw Failure(name: "live metadata returned \(String(describing: result))")
            }
            print("1 live metadata test passed (results URL constructed locally)")
            return
        }

        var count = 0
        func check(_ name: String, home: String = site, page: String = html(link),
                   description: String = xml(template), calls: Int = 2, expected: String? = nil) async throws {
            var requests = [String]()
            let result = try await SiteSearch.resultsURL(homepage: URL(string: home)!, terms: terms) { url, _ in
                requests.append(url.absoluteString)
                return Data((requests.count == 1 ? page : description).utf8)
            }
            let allowed = [site, site + "meta/search.xml?lang=en&region=us"]
            guard requests == Array(allowed.prefix(calls)), result?.absoluteString == expected else {
                throw Failure(name: "\(name) requests=\(requests) result=\(String(describing: result))")
            }
            count += 1
        }

        let encoded = "a%20%2B%26%3D%23%2520%2F%C3%A9"
        try await check("relative links and encoding", expected: site + "meta/find?q=" + encoded)
        try await check("absolute", description: xml(site + "lookup?term={searchTerms}"), expected: site + "lookup?term=" + encoded)
        try await check("same path", description: xml("?s={searchTerms}"), expected: site + "meta/search.xml?s=" + encoded)
        try await check("duplicate key", description: xml("/search?q=foo&amp;q={searchTerms}"))
        try await check("external doctype", page: "<!DOCTYPE html SYSTEM 'file:///invalid'>" + html(link), calls: 1)
        for home in ["http://www.example.org/", "https://user@www.example.org/", "https://localhost/",
                     "https://device.local/", "https://127.1/", "https://[::1]/", "https://2130706433/",
                     site + "?q=test", "https://example.org:444/"] {
            try await check(home, home: home, calls: 0)
        }
        for bad in ["//other.org/x", "http://www.example.org/x", "https://a@www.example.org/x",
                    "https://www.example.org:81/x", "../find", "/%2E%2e/x", "javascript:alert(1)", "/x#foo"] {
            try await check("descriptor \(bad)", page: html(bad), calls: 1)
            try await check("endpoint \(bad)", description: xml(bad + "?q={searchTerms}"))
        }
        for route in ["/{searchTerms}", "/x?q=prefix{searchTerms}", "/x?q={searchTerms}&amp;s={searchTerms}",
                      "/x?q={searchTerms}&amp;other={required}", "/x?x=constant", "/x?={searchTerms}"] {
            try await check(route, description: xml(route))
        }
        try await check("POST", description: xml(template, method: "POST"))
        try await check("malformed", description: xml(template) + "<broken")
        try await check("DTD", description: "<!DOCTYPE a [<!ENTITY test SYSTEM 'file:///invalid'>]>" + xml(template).drop(while: { $0 != "\n" }))
        try await check("no metadata", page: "<html><head></head></html>", calls: 1)
        try await check("page limit", page: html(link) + String(repeating: " ", count: 2097152), calls: 1)
        try await check("descriptor limit", description: xml(template) + String(repeating: " ", count: 65536))
        let unavailable = try await SiteSearch.resultsURL(homepage: URL(string: site)!, terms: terms) { _, _ in
            throw URLError(.timedOut)
        }
        guard unavailable == nil else { throw Failure(name: "timeout") }
        count += 1
        do {
            _ = try await SiteSearch.resultsURL(homepage: URL(string: site)!, terms: terms) { _, _ in
                throw URLError(.cancelled)
            }
            throw Failure(name: "cancellation swallowed")
        } catch is CancellationError { count += 1 }
        print("\(count) offline site search tests passed")
    }
}
