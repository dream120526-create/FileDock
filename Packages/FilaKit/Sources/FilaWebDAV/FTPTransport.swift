import FilaBackendKit
import Foundation
import Network

/// The line-level FTP control connection: connect, log in, and run one
/// command at a time. Passive mode only - the server listens, we dial, so
/// there is no inbound port to open and no EPSV negotiation to guess at.
///
/// Deliberately small: it speaks the commands the file service needs and
/// nothing else. FTPS (implicit or explicit) is not here yet; a server that
/// requires TLS refuses at login and says so through FTPError.
public actor FTPControlConnection {
    public struct Configuration: Sendable, Equatable {
        public var host: String
        public var port: UInt16
        public var username: String
        public var password: String
        /// Prefix every path is resolved against, "" for the login directory.
        public var initialDirectory: String

        public init(host: String, port: UInt16 = 21, username: String, password: String, initialDirectory: String = "") {
            self.host = host
            self.port = port
            self.username = username
            self.password = password
            self.initialDirectory = initialDirectory
        }
    }

    private let configuration: Configuration
    private let queue = DispatchQueue(label: "com.filedock.app.ftp.control")
    private var connection: NWConnection?
    private var buffer = Data()

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    deinit {
        connection?.cancel()
    }

    // MARK: - Lifecycle

    public func connect() async throws {
        guard connection == nil else { return }
        let host = NWEndpoint.Host(configuration.host)
        guard let port = NWEndpoint.Port(rawValue: configuration.port) else {
            throw FTPError.badAddress(configuration.host)
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let connection = NWConnection(host: host, port: port, using: parameters)
        self.connection = connection
        connection.start(queue: queue)
        let reply = try await readReply()
        guard reply.code == 220 || reply.code == 120 else {
            throw FTPError.unexpected(reply.text)
        }
        let user = try await command("USER " + configuration.username, expecting: [230, 331])
        if user.code == 331 {
            let pass = try await command("PASS " + configuration.password, expecting: [230, 202])
            guard pass.code == 230 || pass.code == 202 else {
                throw FTPError.authenticationRefused(pass.text)
            }
        }
        _ = try await command("TYPE I", expecting: [200])
        if !configuration.initialDirectory.isEmpty,
           configuration.initialDirectory != "/" {
            _ = try await command("CWD " + configuration.initialDirectory, expecting: [250, 200])
        }
    }

    public func close() async {
        if connection != nil {
            _ = try? await command("QUIT", expecting: [221])
        }
        connection?.cancel()
        connection = nil
        buffer.removeAll(keepingCapacity: false)
    }

    // MARK: - Directory

    /// Lists one directory through MLSD when the server answers it, and the
    /// classical LIST otherwise. Both return plain entries; the caller never
    /// sees which one ran.
    public func list(_ directory: String) async throws -> [FileEntry] {
        if let machine = try? await machineList(directory) {
            return machine
        }
        return try await classicalList(directory)
    }

    private func machineList(_ directory: String) async throws -> [FileEntry] {
        let session = try await openDataConnection("MLSD " + directory)
        let payload = try await drain(session)
        _ = try await readReply()

        var entries: [FileEntry] = []
        let text = String(decoding: payload, as: UTF8.self)
        for line in text.split(separator: Character("\n")) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let space = trimmed.firstIndex(of: " ") else { continue }
            let facts = trimmed[trimmed.startIndex..<space]
            let name = String(trimmed[trimmed.index(after: space)...])
            guard name != ".", name != ".." else { continue }
            var kind: FileEntry.Kind = .file
            var size: Int64?
            var modified: Date?
            for fact in facts.split(separator: Character(";")) {
                let pair = fact.split(separator: Character("="), maxSplits: 1)
                guard pair.count == 2 else { continue }
                let key = pair[0].lowercased()
                let value = String(pair[1])
                if key == "type" {
                    if value.lowercased() == "dir" { kind = .directory }
                } else if key == "size" {
                    size = Int64(value)
                } else if key == "modify" {
                    modified = FTPTime.parseMachine(value)
                }
            }
            entries.append(FileEntry(name: name, kind: kind, size: size, modified: modified, isHidden: name.hasPrefix(".")))
        }
        return entries
    }

    private func classicalList(_ directory: String) async throws -> [FileEntry] {
        let session = try await openDataConnection("LIST -a " + directory)
        let payload = try await drain(session)
        _ = try await readReply()
        var entries: [FileEntry] = []
        let text = String(decoding: payload, as: UTF8.self)
        for line in text.split(separator: Character("\n")) {
            if let entry = FTPTime.parseClassical(String(line)) {
                entries.append(entry)
            }
        }
        return entries
    }

    // MARK: - Files

    /// Streams one file into sink, in arrival order.
    public func retrieve(_ path: String, into sink: @escaping @Sendable (Data) async throws -> Void) async throws {
        let session = try await openDataConnection("RETR " + path)
        defer { session.connection.cancel() }
        while true {
            let chunk = try await receive(from: session.connection)
            if chunk.isEmpty { break }
            try await sink(chunk)
        }
        _ = try await readReply()
    }

    public func size(of path: String) async throws -> Int64? {
        guard let reply = try? await command("SIZE " + path, expecting: [213]) else { return nil }
        return Int64(reply.text.split(separator: Character(" ")).last.map(String.init) ?? "")
    }

    public func modificationDate(of path: String) async throws -> Date? {
        guard let reply = try? await command("MDTM " + path, expecting: [213]) else { return nil }
        let stamp = reply.text.split(separator: Character(" ")).last.map(String.init) ?? ""
        return FTPTime.parseMachine(stamp)
    }

    /// Whether path names a directory. Uses CWD and puts the session back.
    public func isDirectory(_ path: String) async throws -> Bool {
        let previous = try? await command("PWD", expecting: [257])
        let changed = try? await command("CWD " + path, expecting: [250, 200])
        if let previous, let quoted = previous.text.split(separator: Character("\"")).dropFirst().first {
            _ = try? await command("CWD " + String(quoted), expecting: [250, 200])
        }
        return changed != nil
    }

    // MARK: - Data connections

    private struct DataSession {
        let connection: NWConnection
        let port: UInt16
    }

    private func openDataConnection(_ commandLine: String) async throws -> DataSession {
        let reply = try await command("PASV", expecting: [227])
        guard let endpoint = FTPTime.parsePassive(reply.text) else {
            throw FTPError.badPassiveReply(reply.text)
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let host = NWEndpoint.Host(endpoint.host)
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else {
            throw FTPError.badAddress(endpoint.host)
        }
        let data = NWConnection(host: host, port: port, using: parameters)
        data.start(queue: queue)
        let opened = try await command(commandLine, expecting: [125, 150])
        guard opened.code == 125 || opened.code == 150 else {
            data.cancel()
            throw FTPError.transferRefused(opened.text)
        }
        return DataSession(connection: data, port: endpoint.port)
    }

    private func drain(_ session: DataSession) async throws -> Data {
        defer { session.connection.cancel() }
        var result = Data()
        while true {
            let chunk = try await receive(from: session.connection)
            if chunk.isEmpty { return result }
            result.append(chunk)
        }
    }

    // MARK: - Wire

    private struct Reply {
        let code: Int
        let text: String
    }

    private func command(_ line: String, expecting codes: Set<Int>) async throws -> Reply {
        guard let connection else { throw FTPError.notConnected }
        let payload = Data((line + "\r\n").utf8)
        try await send(payload, on: connection)
        let reply = try await readReply()
        guard codes.contains(reply.code) else {
            throw FTPError.unexpected(reply.text)
        }
        return reply
    }

    private func send(_ data: Data, on connection: NWConnection) async throws {
        guard !data.isEmpty else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private func receive(from connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    private func readReply() async throws -> Reply {
        guard let connection else { throw FTPError.notConnected }
        while true {
            if let parsed = takeReply() { return parsed }
            let chunk = try await receive(from: connection)
            if chunk.isEmpty {
                if let parsed = takeReply() { return parsed }
                throw FTPError.connectionClosed
            }
            buffer.append(chunk)
        }
    }

    private func takeReply() -> Reply? {
        while true {
            guard let crlf = buffer.firstRange(of: Data([13, 10])) else { return nil }
            let lineData = buffer.subdata(in: buffer.startIndex..<crlf.lowerBound)
            guard let line = String(data: lineData, encoding: .utf8), line.count >= 3,
                  let code = Int(line.prefix(3)) else {
                buffer.removeSubrange(buffer.startIndex..<crlf.upperBound)
                continue
            }
            if line.count >= 4, line[line.index(line.startIndex, offsetBy: 3)] == "-" {
                let closer = String(code) + " "
                var collected = [line]
                var cursor = crlf.upperBound
                var finished = false
                while true {
                    guard let next = buffer.firstRange(of: Data([13, 10]), in: cursor..<buffer.endIndex) else { return nil }
                    let nextData = buffer.subdata(in: cursor..<next.lowerBound)
                    guard let text = String(data: nextData, encoding: .utf8) else {
                        cursor = next.upperBound; continue
                    }
                    collected.append(text)
                    cursor = next.upperBound
                    if text.hasPrefix(closer) { finished = true; break }
                }
                if !finished { return nil }
                buffer.removeSubrange(buffer.startIndex..<cursor)
                return Reply(code: code, text: collected.joined(separator: "\n"))
            }
            buffer.removeSubrange(buffer.startIndex..<crlf.upperBound)
            return Reply(code: code, text: line)
        }
    }
}

public enum FTPError: Error, Equatable, CustomStringConvertible {
    case notConnected
    case connectionClosed
    case badAddress(String)
    case badPassiveReply(String)
    case authenticationRefused(String)
    case transferRefused(String)
    case unexpected(String)

    public var description: String {
        switch self {
        case .notConnected: "not connected"
        case .connectionClosed: "connection closed by the server"
        case let .badAddress(host): "cannot resolve " + host
        case let .badPassiveReply(text): "passive reply not understood: " + text
        case let .authenticationRefused(text): "login refused: " + text
        case let .transferRefused(text): "transfer refused: " + text
        case let .unexpected(text): "unexpected reply: " + text
        }
    }
}

enum FTPTime {
    static func parseMachine(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for pattern in ["yyyyMMddHHmmss", "yyyyMMddHHmm"] {
            formatter.dateFormat = pattern
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }

    /// 227 Entering Passive Mode (h1,h2,h3,h4,p1,p2).
    static func parsePassive(_ text: String) -> (host: String, port: UInt16)? {
        guard let open = text.firstIndex(of: Character("(")),
              let close = text.firstIndex(of: Character(")")) else { return nil }
        let inner = text[text.index(after: open)..<close]
        let parts = inner.split(separator: Character(",")).compactMap {
            Int($0.trimmingCharacters(in: .whitespaces))
        }
        guard parts.count == 6 else { return nil }
        let host = parts[0...3].map(String.init).joined(separator: ".")
        let port = UInt16(parts[4] * 256 + parts[5])
        return (host, port)
    }

    /// One line of a UNIX-style LIST reply.
    static func parseClassical(_ line: String) -> FileEntry? {
        let fields = line.split(separator: Character(" "), omittingEmptySubsequences: true)
        guard fields.count >= 9 else { return nil }
        let permissions = String(fields[0])
        guard let first = permissions.first, "dlpsbc-".contains(first) else { return nil }
        let size = Int64(fields[4])
        let nameJoin = fields[8...].joined(separator: " ")
        let name = nameJoin.components(separatedBy: " -> ").first ?? nameJoin
        guard name != ".", name != ".." else { return nil }
        let kind: FileEntry.Kind = first == "d" ? .directory : (first == "l" ? .symbolicLink(resolved: nil) : .file)
        var modified: Date?
        let stampFormatter = DateFormatter()
        stampFormatter.locale = Locale(identifier: "en_US_POSIX")
        let stamp = String(fields[5]) + " " + String(fields[6]) + " " + String(fields[7])
        for pattern in ["MMM d HH:mm yyyy", "MMM d yyyy", "MMM d HH:mm"] {
            stampFormatter.dateFormat = pattern
            if let date = stampFormatter.date(from: stamp) { modified = date; break }
        }
        return FileEntry(name: name, kind: kind, size: size, modified: modified, isHidden: name.hasPrefix("."))
    }
}
