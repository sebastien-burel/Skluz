import Foundation

/// Why a request is refused before anyone looks at what it asks.
enum HTTPFailure: Error, Equatable {
    case malformed
    case tooLarge
}

/// One HTTP/1.1 request, as much of it as the MCP server needs.
struct HTTPRequest: Equatable, Sendable {
    var method: String
    /// The target without its query.
    var path: String
    /// Names in lower case. A repeated field is joined with commas: two
    /// `Host` or two `Authorization` then match nothing.
    var headers: [String: String]
    var body = Data()
}

/// Puts a request back together from its bytes as they arrive.
struct HTTPRequestReader {
    static let maxHead = 16 * 1024
    static let maxBody = 64 * 1024

    private var buffer = Data()
    private var head: HTTPRequest?
    private var bodyLength = 0

    /// The request once whole, `nil` while bytes are missing.
    mutating func append(_ data: Data) throws -> HTTPRequest? {
        buffer.append(data)
        if head == nil {
            guard let end = buffer.firstRange(of: Data("\r\n\r\n".utf8)) else {
                guard buffer.count <= Self.maxHead else { throw HTTPFailure.tooLarge }
                return nil
            }
            guard end.lowerBound <= Self.maxHead else { throw HTTPFailure.tooLarge }
            let request = try Self.parseHead(buffer[..<end.lowerBound])
            bodyLength = try Self.bodyLength(of: request)
            head = request
            buffer = Data(buffer[end.upperBound...])
        }
        guard var request = head, buffer.count >= bodyLength else { return nil }
        request.body = Data(buffer.prefix(bodyLength))
        return request
    }

    private static func parseHead(_ bytes: Data) throws -> HTTPRequest {
        guard let text = String(data: bytes, encoding: .utf8) else { throw HTTPFailure.malformed }
        var lines = text.components(separatedBy: "\r\n")
        let start = lines.removeFirst().components(separatedBy: " ")
        guard start.count == 3, !start[0].isEmpty, start[1].hasPrefix("/"), start[2].hasPrefix("HTTP/1.") else {
            throw HTTPFailure.malformed
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { throw HTTPFailure.malformed }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            // No space in a name, no lone line feed in a value: nothing here
            // may be read differently by someone else.
            guard !name.isEmpty, name.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }),
                  !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw HTTPFailure.malformed
            }
            headers[name] = headers[name].map { "\($0), \(value)" } ?? value
        }
        let path = start[1].prefix { $0 != "?" }
        return HTTPRequest(method: start[0], path: String(path), headers: headers)
    }

    private static func bodyLength(of request: HTTPRequest) throws -> Int {
        // A chunked body says its size too late; no client needs one here.
        guard request.headers["transfer-encoding"] == nil else { throw HTTPFailure.malformed }
        guard let field = request.headers["content-length"] else { return 0 }
        guard !field.isEmpty, field.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else {
            throw HTTPFailure.malformed
        }
        // More digits than an `Int` holds: too large as well.
        guard let length = Int(field), length <= maxBody else { throw HTTPFailure.tooLarge }
        return length
    }
}

struct HTTPResponse: Equatable, Sendable {
    var status: Int
    var headers: [String: String] = [:]
    var body = Data()

    /// As sent. The connection never serves a second request.
    var encoded: Data {
        let fields = headers.merging(["Content-Length": String(body.count), "Cache-Control": "no-store",
                                      "Connection": "close"]) { $1 }
        let head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
            + fields.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)\r\n" }.joined()
        return Data((head + "\r\n").utf8) + body
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 202: "Accepted"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 413: "Content Too Large"
        default:  "Error"
        }
    }
}
