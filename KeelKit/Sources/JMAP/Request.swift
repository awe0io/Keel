import Foundation

/// One method call or response: `[name, arguments, callId]`.
public struct Invocation: Sendable, Equatable {
    public var name: String
    public var arguments: JSONValue
    public var id: String

    public init(name: String, arguments: JSONValue, id: String) {
        self.name = name
        self.arguments = arguments
        self.id = id
    }
}

extension Invocation: Codable {
    public init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        name = try container.decode(String.self)
        arguments = try container.decode(JSONValue.self)
        id = try container.decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(name)
        try container.encode(arguments)
        try container.encode(id)
    }
}

/// A handle to a call added to a request, typed by the response it expects.
public struct MethodCall<R: Decodable>: Sendable {
    public let name: String
    public let id: String

    /// A result reference (RFC 8620 §3.7) to this call's result, for a later
    /// call's `#argument`.
    public func reference(_ path: String) -> JSONValue {
        ["resultOf": .string(id), "name": .string(name), "path": .string(path)]
    }
}

/// Builds one JMAP request out of several method calls.
public struct RequestBuilder: Sendable {
    public private(set) var using: [String]
    public private(set) var calls: [Invocation] = []

    public init(using capabilities: [String] = [Capability.core, Capability.mail]) {
        using = []
        for capability in [Capability.core] + capabilities where !using.contains(capability) {
            using.append(capability)
        }
    }

    /// Every call only reads, so sending the request twice does no harm.
    public var isReadOnly: Bool {
        !calls.isEmpty
            && calls.allSatisfy { call in
                ["/get", "/query", "/changes", "/queryChanges"].contains { call.name.hasSuffix($0) }
            }
    }

    public mutating func use(_ capability: String) {
        if !using.contains(capability) { using.append(capability) }
    }

    @discardableResult
    public mutating func call<R: Decodable>(
        _ name: String, _ arguments: [String: JSONValue], as response: R.Type
    ) -> MethodCall<R> {
        let id = "c\(calls.count)"
        calls.append(Invocation(name: name, arguments: .object(arguments), id: id))
        return MethodCall(name: name, id: id)
    }

    /// A call whose result is not needed in typed form.
    @discardableResult
    public mutating func call(_ name: String, _ arguments: [String: JSONValue]) -> MethodCall<JSONValue> {
        call(name, arguments, as: JSONValue.self)
    }

    public var isEmpty: Bool { calls.isEmpty }

    public func body() throws -> Data {
        let request: JSONValue = [
            "using": .strings(using),
            "methodCalls": .array(calls.map { [.string($0.name), $0.arguments, .string($0.id)] }),
        ]
        return try JMAPCoding.encoder.encode(request)
    }
}

/// The response to a request.
public struct Response: Decodable, Sendable {
    public var methodResponses: [Invocation]
    public var sessionState: String

    public init(methodResponses: [Invocation], sessionState: String) {
        self.methodResponses = methodResponses
        self.sessionState = sessionState
    }

    /// The typed result of `call`. Throws the method's error if it failed.
    ///
    /// Matches by call id and method name: with `onSuccessUpdateEmail` the
    /// server answers one call id with both `EmailSubmission/set` and an
    /// implicit `Email/set`.
    public func get<R: Decodable>(_ call: MethodCall<R>) throws -> R {
        guard
            let invocation = methodResponses.first(where: {
                $0.id == call.id && ($0.name == call.name || $0.name == "error")
            })
        else {
            throw JMAPError.missingResponse(call.name)
        }
        if invocation.name == "error" {
            throw JMAPError.method(try invocation.arguments.decode(MethodError.self))
        }
        do {
            return try invocation.arguments.decode(R.self)
        } catch {
            throw JMAPError.decoding("\(call.name): \(error)")
        }
    }

    /// The implicit response a call produced alongside its own, such as the
    /// `Email/set` that follows `EmailSubmission/set`.
    public func implicit<R: Decodable, C: Decodable>(_ name: String, of call: MethodCall<C>, as type: R.Type)
        throws -> R?
    {
        guard let invocation = methodResponses.first(where: { $0.id == call.id && $0.name == name }) else {
            return nil
        }
        return try invocation.arguments.decode(R.self)
    }
}

/// A method-level error (RFC 8620 §3.6.2).
public struct MethodError: Error, Decodable, Sendable, Equatable {
    public var type: String
    public var description: String?

    public init(type: String, description: String? = nil) {
        self.type = type
        self.description = description
    }
}

/// A request-level error, sent as `application/problem+json` (RFC 7807).
public struct ProblemDetails: Decodable, Sendable, Equatable {
    public var type: String
    public var status: Int?
    public var title: String?
    public var detail: String?
    public var limit: String?
}

public enum JMAPError: Error, Sendable, Equatable {
    /// Credentials missing or rejected. Do not retry with the same ones:
    /// Stalwart bans addresses that keep failing.
    case unauthorized
    case http(status: Int, problem: ProblemDetails?)
    case method(MethodError)
    case missingResponse(String)
    case decoding(String)
    case invalidSession(String)
    case transport(String)
    /// The request was dropped on our side: whoever waited for it went
    /// away (left the screen, a refresh was interrupted). Not a failure.
    case cancelled
}

extension JMAPError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unauthorized:
            return String(localized: "用户名或密码不对")
        case .http(let status, let problem):
            return problem?.detail ?? problem?.title ?? String(localized: "服务器返回了错误（\(status)）")
        case .method(let error):
            return error.description ?? String(localized: "服务器拒绝了这个操作（\(error.type)）")
        case .missingResponse(let name):
            return String(localized: "服务器没有回应 \(name)")
        case .decoding(let detail):
            return String(localized: "看不懂服务器的回应：\(detail)")
        case .invalidSession(let detail):
            return detail
        case .transport(let detail):
            return detail
        case .cancelled:
            return String(localized: "已取消")
        }
    }
}

extension Error {
    /// Stopped because nobody waits for the answer any more, not because
    /// the server or the network failed. Nothing to tell the user.
    public var isCancellation: Bool {
        switch self {
        case is CancellationError: return true
        case let error as JMAPError: return error == .cancelled
        case let error as URLError: return error.code == .cancelled
        default: return false
        }
    }
}
