import Foundation
@testable import JMAP

struct FixtureMissing: Error { let name: String }

enum Fixture {
    static func data(_ name: String) throws -> Data {
        guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures") else {
            throw FixtureMissing(name: name)
        }
        return try Data(contentsOf: url)
    }

    static func text(_ name: String) throws -> String {
        String(decoding: try data(name), as: UTF8.self)
    }

    static func response(_ name: String) throws -> Response {
        try JMAPCoding.decoder.decode(Response.self, from: data(name))
    }

    /// The arguments of the first response named `method` in a fixture.
    static func arguments(_ name: String, _ method: String) throws -> JSONValue {
        let response = try response(name)
        guard let invocation = response.methodResponses.first(where: { $0.name == method }) else {
            throw FixtureMissing(name: "\(name) → \(method)")
        }
        return invocation.arguments
    }
}

/// Answers requests from a handler and records them.
final class MockTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, Data)
    /// Also sets response headers (a redirect's `Location`).
    typealias HeaderHandler = @Sendable (URLRequest) throws -> (Int, Data, [String: String])

    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private let handler: HeaderHandler

    init(_ handler: @escaping Handler) {
        self.handler = { request in
            let (status, data) = try handler(request)
            return (status, data, [:])
        }
    }

    init(headers handler: @escaping HeaderHandler) {
        self.handler = handler
    }

    var requests: [URLRequest] { lock.withLock { recorded } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { recorded.append(request) }
        let (status, data, headers) = try handler(request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"].merging(headers) { _, new in new })!
        return (data, response)
    }

    func lines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
        let (data, response) = try await self.data(for: request)
        var splitter = EventSourceLineSplitter()
        let lines = splitter.feed(Array(data)) + splitter.finish()
        let stream = AsyncThrowingStream<String, Error> { continuation in
            for line in lines { continuation.yield(line) }
            continuation.finish()
        }
        return (stream, response)
    }
}

/// The method calls in a JMAP request body.
struct SentRequest {
    let using: [String]
    let calls: [Invocation]

    init?(_ request: URLRequest) {
        guard let body = request.httpBody,
            let json = try? JMAPCoding.decoder.decode(JSONValue.self, from: body),
            let using = json["using"]?.arrayValue?.compactMap(\.stringValue),
            let calls = json["methodCalls"]?.arrayValue
        else { return nil }
        self.using = using
        self.calls = calls.compactMap { call in
            guard let parts = call.arrayValue, parts.count == 3, let name = parts[0].stringValue,
                let id = parts[2].stringValue
            else { return nil }
            return Invocation(name: name, arguments: parts[1], id: id)
        }
    }

    var methodNames: [String] { calls.map(\.name) }

    func call(_ name: String) -> Invocation? { calls.first { $0.name == name } }
}

/// A server made of fixtures: the session for GET, and for POST whatever the
/// `answer` closure returns for the method names in the request.
func fixtureServer(answer: @escaping @Sendable (SentRequest) throws -> Data) -> MockTransport {
    MockTransport { request in
        if request.httpMethod == "POST", let sent = SentRequest(request) {
            return (200, try answer(sent))
        }
        if request.url?.path == "/jmap/session" {
            return (200, try Fixture.data("session.json"))
        }
        return (404, Data())
    }
}

/// Rewrites the call ids of a fixture response so they match the ids a
/// request built by `RequestBuilder` uses (c0, c1, ...), in order.
func renumbered(_ name: String) throws -> Data {
    let response = try Fixture.response(name)
    var ids: [String: String] = [:]
    var next = 0
    let calls: [JSONValue] = response.methodResponses.map { invocation in
        if ids[invocation.id] == nil {
            ids[invocation.id] = "c\(next)"
            next += 1
        }
        return [.string(invocation.name), invocation.arguments, .string(ids[invocation.id]!)]
    }
    let json: JSONValue = ["methodResponses": .array(calls), "sessionState": .string(response.sessionState)]
    return try JMAPCoding.encoder.encode(json)
}

let fixtureSessionURL = URL(string: "http://127.0.0.1:18890/jmap/session")!
