import Foundation
import Testing
@testable import SkluzMCP

struct HTTPMessageTests {

    private func read(_ text: String) throws -> HTTPRequest? {
        var reader = HTTPRequestReader()
        return try reader.append(Data(text.utf8))
    }

    @Test func aRequestIsReadWhole() throws {
        let request = try #require(try read("POST /mcp?x=1 HTTP/1.1\r\nHost: 127.0.0.1:8820\r\n"
                                            + "X-Name:\t valeur \r\nContent-Length: 4\r\n\r\nabcdREST"))
        #expect(request == HTTPRequest(method: "POST", path: "/mcp",
                                       headers: ["host": "127.0.0.1:8820", "x-name": "valeur", "content-length": "4"],
                                       body: Data("abcd".utf8)))
    }

    /// The network cuts where it wants: every byte may come on its own.
    @Test func aRequestIsReadByteByByte() throws {
        let bytes = Data("POST /mcp HTTP/1.1\r\nContent-Length: 5\r\n\r\nété".utf8)
        var reader = HTTPRequestReader()
        for (index, byte) in bytes.enumerated() {
            let request = try reader.append(Data([byte]))
            #expect((request != nil) == (index == bytes.count - 1))
            if let request { #expect(request.body == Data("été".utf8)) }
        }
    }

    @Test func aRepeatedFieldNeverPassesForOne() throws {
        let request = try #require(try read("GET / HTTP/1.1\r\nHost: localhost\r\nhost: localhost\r\n\r\n"))
        #expect(request.headers["host"] == "localhost, localhost")
    }

    @Test(arguments: [
        "\r\n\r\n", "POST /mcp\r\n\r\n", "POST  /mcp HTTP/1.1\r\n\r\n", "POST http://127.0.0.1/mcp HTTP/1.1\r\n\r\n",
        "POST /mcp SPDY/3\r\n\r\n", "POST /mcp HTTP/1.1\r\nHost\r\n\r\n", "POST /mcp HTTP/1.1\r\n: vide\r\n\r\n",
        "POST /mcp HTTP/1.1\r\nHost : localhost\r\n\r\n", "POST /mcp HTTP/1.1\r\nHost: a\r\n suite: b\r\n\r\n",
        "POST /mcp HTTP/1.1\r\nX: a\nAuthorization: b\r\n\r\n", "POST /mcp HTTP/1.1\r\nX: a\u{0}b\r\n\r\n",
        "POST /mcp HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", "POST /mcp HTTP/1.1\r\nContent-Length: -1\r\n\r\n",
        "POST /mcp HTTP/1.1\r\nContent-Length: +5\r\n\r\n", "POST /mcp HTTP/1.1\r\nContent-Length: 5, 5\r\n\r\n",
        "POST /mcp HTTP/1.1\r\nContent-Length: \r\n\r\n"
    ])
    func whatIsNotClearlyARequestIsRefused(text: String) {
        #expect(throws: HTTPFailure.malformed) { try read(text) }
    }

    @Test func aTextThatIsNotUTF8IsRefused() {
        var reader = HTTPRequestReader()
        #expect(throws: HTTPFailure.malformed) {
            try reader.append(Data("GET / HTTP/1.1\r\nX: ".utf8) + Data([0xFF, 0xFE]) + Data("\r\n\r\n".utf8))
        }
    }

    @Test func sizesAreBounded() throws {
        let head = "POST /mcp HTTP/1.1\r\n"
        // Headers without an end, then headers that end too far.
        #expect(throws: HTTPFailure.tooLarge) { try read(head + "X: " + String(repeating: "a", count: 16_384)) }
        #expect(throws: HTTPFailure.tooLarge) { try read(head + "X: " + String(repeating: "a", count: 16_384) + "\r\n\r\n") }
        // A body is refused on its announced size, before it comes.
        #expect(throws: HTTPFailure.tooLarge) { try read(head + "Content-Length: 65537\r\n\r\n") }
        #expect(throws: HTTPFailure.tooLarge) { try read(head + "Content-Length: 99999999999999999999\r\n\r\n") }
        #expect(try read(head + "Content-Length: 65536\r\n\r\n") == nil)
        #expect(try read(head + "Content-Length: 65536\r\n\r\n" + String(repeating: "a", count: 65_536))?.body.count == 65_536)
    }

    @Test func aResponseSaysItsSizeAndCloses() {
        let response = HTTPResponse(status: 401, headers: ["WWW-Authenticate": "Bearer"])
        #expect(String(decoding: response.encoded, as: UTF8.self)
                == "HTTP/1.1 401 Unauthorized\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: 0\r\n"
                + "WWW-Authenticate: Bearer\r\n\r\n")
        #expect(HTTPResponse(status: 200, body: Data("été".utf8)).encoded.suffix(9) == Data("\r\n\r\nété".utf8))
    }
}
