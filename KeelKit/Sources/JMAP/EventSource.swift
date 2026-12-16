import Foundation

/// One server-sent event.
public struct ServerSentEvent: Sendable, Equatable {
    public var event: String
    public var data: String
    public var id: String?

    public init(event: String = "message", data: String, id: String? = nil) {
        self.event = event
        self.data = data
        self.id = id
    }
}

/// Parses a `text/event-stream` line by line (WHATWG HTML §9.2.6).
///
/// Fed one line at a time, without its terminator; an empty line ends the
/// event. `URLSession.AsyncBytes.lines` drops empty lines, so the stream is
/// split with `EventSourceLineSplitter` instead.
public struct EventSourceParser: Sendable {
    private var event = ""
    private var data: [String] = []
    private var lastId: String?

    public init() {}

    public mutating func feed(_ line: String) -> ServerSentEvent? {
        if line.isEmpty {
            defer {
                event = ""
                data = []
            }
            guard !data.isEmpty else { return nil }
            return ServerSentEvent(event: event.isEmpty ? "message" : event, data: data.joined(separator: "\n"), id: lastId)
        }
        if line.hasPrefix(":") { return nil }

        let field: Substring
        var value: Substring
        if let colon = line.firstIndex(of: ":") {
            field = line[..<colon]
            value = line[line.index(after: colon)...]
            if value.hasPrefix(" ") { value = value.dropFirst() }
        } else {
            field = Substring(line)
            value = ""
        }
        switch field {
        case "event": event = String(value)
        case "data": data.append(String(value))
        case "id": lastId = String(value)
        default: break
        }
        return nil
    }

    /// Parses a whole captured stream, for tests.
    public static func parse(_ text: String) -> [ServerSentEvent] {
        var parser = EventSourceParser()
        var events: [ServerSentEvent] = []
        var splitter = EventSourceLineSplitter()
        for line in splitter.feed(Array(text.utf8)) + splitter.finish() {
            if let event = parser.feed(line) { events.append(event) }
        }
        return events
    }
}

/// Splits bytes into lines on `\n`, `\r\n` or `\r`, keeping empty lines.
/// A byte order mark at the very start is dropped (as the standard says),
/// and a line longer than `maxLine` is cut there, so a server that never
/// ends one can't fill the memory.
public struct EventSourceLineSplitter: Sendable {
    public static let maxLine = 1 << 20
    private var buffer: [UInt8] = []
    private var lastWasCR = false
    /// Bytes of a byte order mark seen at the start, until it is ruled out.
    private var start: [UInt8]? = []

    public init() {}

    public mutating func feed(_ bytes: [UInt8]) -> [String] {
        var lines: [String] = []
        for byte in bytes {
            if let line = feed(byte) { lines.append(line) }
        }
        return lines
    }

    public mutating func feed(_ byte: UInt8) -> String? {
        if var seen = start {
            let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
            if byte == bom[seen.count] {
                seen.append(byte)
                start = seen.count == bom.count ? nil : seen
                return nil
            }
            // Not a byte order mark after all: what was held back is text.
            start = nil
            buffer.append(contentsOf: seen)
        }
        switch byte {
        case 0x0A:  // \n
            if lastWasCR {
                lastWasCR = false
                return nil
            }
            return flush()
        case 0x0D:  // \r
            lastWasCR = true
            return flush()
        default:
            lastWasCR = false
            if buffer.count < Self.maxLine { buffer.append(byte) }
            return nil
        }
    }

    public mutating func finish() -> [String] {
        if let seen = start {
            buffer.append(contentsOf: seen)
            start = nil
        }
        return buffer.isEmpty ? [] : [flush()]
    }

    private mutating func flush() -> String {
        defer { buffer.removeAll(keepingCapacity: true) }
        return String(decoding: buffer, as: UTF8.self)
    }
}
