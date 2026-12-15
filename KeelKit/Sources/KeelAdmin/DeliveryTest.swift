import Foundation
import JMAP

/// One stage of Stalwart's delivery test (`/api/live/delivery/<target>`):
/// `{"type": "mxLookupSuccess", "elapsed": 11, …}`. Fields vary by type;
/// the ones shown are pulled out, unknown types still come through.
public struct DeliveryStage: Decodable, Sendable, Equatable {
    public var type: String
    public var elapsed: Int?
    public var reason: String?
    public var domain: String?
    public var hostname: String?
    public var remoteIp: String?
    public var remoteIps: [String]?
    public var mxs: [MX]?
    public var policyMode: String?
    public var reportTo: [String]?

    public struct MX: Decodable, Sendable, Equatable {
        public var exchanges: [String]
        public var preference: Int
    }

    public init(type: String, elapsed: Int? = nil, reason: String? = nil, hostname: String? = nil) {
        self.type = type
        self.elapsed = elapsed
        self.reason = reason
        self.hostname = hostname
    }

    private enum CodingKeys: String, CodingKey {
        case type, elapsed, reason, domain, hostname, remoteIp, remoteIps, mxs, policy, rua
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decode(String.self, forKey: .type)
        elapsed = try? c.decodeIfPresent(Int.self, forKey: .elapsed)
        reason = try? c.decodeIfPresent(String.self, forKey: .reason)
        domain = try? c.decodeIfPresent(String.self, forKey: .domain)
        hostname = try? c.decodeIfPresent(String.self, forKey: .hostname)
        remoteIp = try? c.decodeIfPresent(String.self, forKey: .remoteIp)
        remoteIps = try? c.decodeIfPresent([String].self, forKey: .remoteIps)
        mxs = try? c.decodeIfPresent([MX].self, forKey: .mxs)
        policyMode = (try? c.decodeIfPresent(JSONValue.self, forKey: .policy))?["mode"]?.stringValue
        reportTo = (try? c.decodeIfPresent([JSONValue].self, forKey: .rua))?.compactMap {
            $0["email"]?.stringValue ?? $0["url"]?.stringValue
        }
    }

    /// The frames' payload: `data: [{…}]`, one stage in an array.
    public static func decode(_ event: ServerSentEvent) -> [DeliveryStage] {
        (try? JSONDecoder().decode([DeliveryStage].self, from: Data(event.data.utf8))) ?? []
    }
}

/// The delivery test as steps to show: each `…Start` opens a step, the
/// `…Success` / `…Error` / `…NotFound` after it settles it.
public struct DeliveryReport: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case running, succeeded, failed
        /// Looked for and not there (no MTA-STS policy): not a failure.
        case absent
        /// Still going when the test was stopped or cut off.
        case stopped
    }

    public struct Step: Sendable, Equatable, Identifiable {
        public var id: Int
        /// What it does: `mxLookup`, `connection`, … (the type without its
        /// Start / Success suffix).
        public var kind: String
        public var state: State
        public var detail: String?
        public var elapsed: Int?
    }

    /// The general lookups, then one group a mail server tried.
    public struct Group: Sendable, Equatable, Identifiable {
        public var id: Int
        /// Nil for the lookups before any server is tried.
        public var hostname: String?
        public var steps: [Step]
    }

    public private(set) var groups: [Group] = [Group(id: 0, hostname: nil, steps: [])]
    public private(set) var finished = false
    private var nextId = 0

    public init() {}

    public init(_ stages: [DeliveryStage]) {
        for stage in stages { add(stage) }
    }

    /// The mail server that would take the mail: for an address, one that
    /// accepted it as a recipient (RCPT TO); for a domain, one that answered
    /// EHLO. Either with no check on the way failing (STARTTLS, DANE,
    /// MTA-STS). An address the IPv4 connection timed out on and IPv6 got
    /// through still counts.
    public func deliveredTo(address: Bool) -> String? {
        let blocking: Set<String> = ["startTls", "daneVerify", "mtaStsVerify", "mailFrom", "rcptTo"]
        return groups.first { group in
            // The first group is the lookups before any server.
            guard group.id != 0 else { return false }
            // EHLO goes again after STARTTLS: the last one counts.
            let reached =
                address
                ? group.steps.contains { $0.kind == "rcptTo" && $0.state == .succeeded }
                : group.steps.last { $0.kind == "ehlo" }?.state == .succeeded
            return reached && !group.steps.contains { blocking.contains($0.kind) && $0.state == .failed }
        }.map { $0.hostname ?? "" }
    }

    /// What went wrong, when nothing got through: the step that says most
    /// (a refused recipient over a timed-out connection).
    public func failure(address: Bool) -> Step? {
        guard deliveredTo(address: address) == nil else { return nil }
        let failed = groups.flatMap(\.steps).filter { $0.state == .failed && $0.kind != "quit" }
        let order = [
            "rcptTo", "mailFrom", "startTls", "daneVerify", "mtaStsVerify", "mxLookup", "ehlo", "readGreeting",
            "ipLookup", "connection",
        ]
        for kind in order {
            if let step = failed.last(where: { $0.kind == kind }) { return step }
        }
        return failed.last
    }

    /// Stopped, or the stream ended early: what was still going is not.
    public mutating func halt() {
        for g in groups.indices {
            for s in groups[g].steps.indices where groups[g].steps[s].state == .running {
                groups[g].steps[s].state = .stopped
            }
        }
    }

    /// The test is underway, at this step.
    public var current: Step? {
        finished ? nil : groups.last?.steps.last { $0.state == .running }
    }

    public mutating func add(_ stage: DeliveryStage) {
        let type = stage.type
        if type == "completed" {
            finished = true
            // Whatever never answered is not still going.
            for g in groups.indices {
                for s in groups[g].steps.indices where groups[g].steps[s].state == .running {
                    groups[g].steps[s].state = .failed
                }
            }
            return
        }
        if type == "deliveryAttemptStart" {
            groups.append(Group(id: groups.count, hostname: stage.hostname, steps: []))
            return
        }
        for (suffix, state) in Self.outcomes where type.hasSuffix(suffix) {
            let stem = String(type.dropLast(suffix.count))
            let kind = Self.lookups[stem] ?? stem
            settle(kind, state: state, stage: stage)
            return
        }
        let kind = type.hasSuffix("Start") ? String(type.dropLast(5)) : type
        var step = Step(id: nextId, kind: kind, state: .running)
        nextId += 1
        if kind == "mxLookup" { step.detail = stage.domain }
        if kind == "connection" { step.detail = stage.remoteIp }
        groups[groups.count - 1].steps.append(step)
    }

    /// "Not found" drops the step's verb: `tlsaNotFound` answers
    /// `tlsaLookupStart`.
    private static let lookups = ["tlsa": "tlsaLookup", "mtaSts": "mtaStsFetch", "tlsRpt": "tlsRptLookup"]

    private static let outcomes: [(String, State)] = [
        ("Success", .succeeded), ("Completed", .succeeded), ("Error", .failed), ("NotFound", .absent),
    ]

    private mutating func settle(_ kind: String, state: State, stage: DeliveryStage) {
        let g = groups.count - 1
        var detail = stage.reason
        switch kind {
        case "mxLookup" where state == .succeeded:
            detail = stage.mxs?.sorted { $0.preference < $1.preference }
                .map { "\($0.preference) \($0.exchanges.map(Self.trimDot).joined(separator: ", "))" }
                .joined(separator: "\n")
        case "mtaStsFetch" where state == .succeeded:
            detail = stage.policyMode
        case "tlsRptLookup" where state == .succeeded:
            detail = stage.reportTo?.joined(separator: "\n")
        case "ipLookup" where state == .succeeded:
            detail = stage.remoteIps?.joined(separator: "\n")
        case "connection":
            // The address tried stays; a failure adds why.
            let ip = groups[g].steps.last { $0.kind == kind && $0.state == .running }?.detail
            detail = [ip, stage.reason].compactMap { $0 }.joined(separator: "\n")
        default: break
        }
        if let s = groups[g].steps.lastIndex(where: { $0.kind == kind && $0.state == .running }) {
            groups[g].steps[s].state = state
            groups[g].steps[s].elapsed = stage.elapsed
            if let detail, !detail.isEmpty { groups[g].steps[s].detail = detail }
        } else {
            // A verdict with no step before it (MTA-STS and DANE checks).
            groups[g].steps.append(Step(id: nextId, kind: kind, state: state, detail: detail, elapsed: stage.elapsed))
            nextId += 1
        }
    }

    private static func trimDot(_ name: String) -> String {
        name.hasSuffix(".") ? String(name.dropLast()) : name
    }

    /// What the test can be given: a domain or an email address.
    public static func isTarget(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespaces)
        let domain = text.split(separator: "@", omittingEmptySubsequences: false)
        guard domain.count <= 2, let host = domain.last, !text.contains(" ") else { return false }
        if domain.count == 2 && domain[0].isEmpty { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.allSatisfy { !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasSuffix("-") }
            && labels.last!.count >= 2
    }
}

extension AdminService {
    /// Runs Stalwart's delivery test to a domain or address: each stage as
    /// it happens, until `completed`. `timeout` is each connection's, in
    /// seconds. Needs `liveDeliveryTest`.
    public func deliveryTest(to target: String, timeout: Int = 30) async throws
        -> AsyncThrowingStream<DeliveryStage, Error>
    {
        let target = target.trimmingCharacters(in: .whitespaces)
        let encoded = target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? target
        let events = try await client.events(
            path: "/api/live/delivery/\(encoded)?timeout=\(timeout)", idleTimeout: TimeInterval(timeout + 30))
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in events {
                        for stage in DeliveryStage.decode(event) {
                            continuation.yield(stage)
                            if stage.type == "completed" {
                                continuation.finish()
                                return
                            }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
