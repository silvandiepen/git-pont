import Foundation
import Testing
@testable import GitPontCore

/// A stand-in server at the network edge: answers 304 when the request carries the
/// current ETag, 200 with a body otherwise, and records what it was sent.
private actor ETagServer: HTTPClient {
    private(set) var requests: [HTTPRequest] = []
    private var bodies: [String: (etag: String, body: String)] = [:]

    func set(_ url: URL, etag: String, body: String) { bodies[url.absoluteString] = (etag, body) }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        guard let entry = bodies[request.url.absoluteString] else { return HTTPResponse(statusCode: 404) }
        if request.headers["If-None-Match"] == entry.etag { return HTTPResponse(statusCode: 304, headers: ["ETag": entry.etag]) }
        return HTTPResponse(statusCode: 200, headers: ["ETag": entry.etag], body: Data(entry.body.utf8))
    }
}

@Suite("Conditional HTTP client")
struct ConditionalHTTPClientTests {
    let a = URL(string: "https://api.example.com/a")!
    let b = URL(string: "https://api.example.com/b")!

    @Test func revalidatesWithTheETagAndReturnsTheCachedBodyOn304() async throws {
        let server = ETagServer()
        await server.set(a, etag: "\"1\"", body: "one")
        let client = ConditionalHTTPClient(base: server)

        _ = try await client.send(HTTPRequest(method: "GET", url: a))
        let second = try await client.send(HTTPRequest(method: "GET", url: a))

        #expect(second.statusCode == 200)
        #expect(String(decoding: second.body, as: UTF8.self) == "one")
        #expect(await server.requests.last?.headers["If-None-Match"] == "\"1\"")
    }

    @Test func aChangedResourceComesBackFresh() async throws {
        let server = ETagServer()
        await server.set(a, etag: "\"1\"", body: "one")
        let client = ConditionalHTTPClient(base: server)
        _ = try await client.send(HTTPRequest(method: "GET", url: a))

        await server.set(a, etag: "\"2\"", body: "two")
        let fresh = try await client.send(HTTPRequest(method: "GET", url: a))
        #expect(String(decoding: fresh.body, as: UTF8.self) == "two")
    }

    @Test func writesAreNeverConditional() async throws {
        let server = ETagServer()
        await server.set(a, etag: "\"1\"", body: "one")
        let client = ConditionalHTTPClient(base: server)
        _ = try await client.send(HTTPRequest(method: "GET", url: a))
        _ = try await client.send(HTTPRequest(method: "PUT", url: a, body: Data("x".utf8)))
        #expect(await server.requests.last?.headers["If-None-Match"] == nil)
    }

    @Test func theCacheStaysWithinItsCapacityDroppingTheOldest() async throws {
        let server = ETagServer()
        await server.set(a, etag: "\"a\"", body: "a")
        await server.set(b, etag: "\"b\"", body: "b")
        let client = ConditionalHTTPClient(base: server, capacity: 1)

        _ = try await client.send(HTTPRequest(method: "GET", url: a))
        _ = try await client.send(HTTPRequest(method: "GET", url: b))
        #expect(await client.cachedCount == 1)

        // `a` was evicted, so it is fetched without a validator.
        _ = try await client.send(HTTPRequest(method: "GET", url: a))
        #expect(await server.requests.last?.headers["If-None-Match"] == nil)
    }
}
