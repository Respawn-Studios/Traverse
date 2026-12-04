import Foundation

enum WebDAVXML {
    static func parse(_ data: Data, maximumBytes: Int, projecting projection: any XMLParserDelegate,
                      reportingPrefixes: Bool = false) throws -> Bool {
        guard data.count <= maximumBytes else { throw WebDAVFailure.responseLimit }
        // A UTF-8 DAV document needs no DTD. Refuse internal and external
        // entities before Foundation can expand either.
        guard !data.isEmpty, !data.contains(0), let document = String(data: data, encoding: .utf8),
              data.range(of: Data("<!DOCTYPE".utf8)) == nil else { throw WebDAVFailure.unexpectedReply }
        let prolog = document.drop(while: { $0 == "\u{feff}" || $0.isWhitespace }).prefix(256)
        if prolog.hasPrefix("<?xml ") {
            guard let end = prolog.range(of: "?>") else { throw WebDAVFailure.unexpectedReply }
            let declaration = prolog[..<end.lowerBound].lowercased()
            if let encoding = declaration.range(of: "encoding"),
               declaration[encoding.upperBound...].range(
                   of: #"^\s*=\s*(?:"utf-8"|'utf-8')"#, options: .regularExpression) == nil {
                throw WebDAVFailure.unexpectedReply
            }
        }
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = reportingPrefixes
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = projection
        let parsed = parser.parse()
        try Task.checkCancellation()
        return parsed
    }
}
