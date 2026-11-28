import FilaBackendKit
import Foundation

/// One saved FTP server: address, account and the starting directory.
///
/// The address is split into host and port on purpose — unlike WebDAV, an
/// FTP server is reached by a host and a port the user was told separately,
/// and the starting directory is a path, not a URL.
public struct FTPProfile: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var host: String
    public var port: Int
    public var username: String
    public var rootPath: String

    public init(
        id: UUID = UUID(),
        name: String = "",
        host: String,
        port: Int = 21,
        username: String = "",
        rootPath: String = "",
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.rootPath = rootPath
    }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { return trimmed }
        return host
    }

    public var detail: String {
        var parts = [host]
        if port != 21 { parts[0] += ":" + String(port) }
        parts.append(username.isEmpty ? "anonymous" : username)
        if !rootPath.isEmpty { parts.append(rootPath) }
        return parts.joined(separator: " \u{00B7} ")
    }

    public var backendID: BackendID {
        BackendID("ftp:" + id.uuidString)
    }

    public var credentialKey: String {
        "com.filedock.app.ftp." + id.uuidString
    }

    public var preferencesKey: String {
        "com.filedock.app.ftp." + id.uuidString + ".preferences"
    }

    public func namesSameServer(as other: FTPProfile) -> Bool {
        host.lowercased() == other.host.lowercased()
            && port == other.port
            && rootPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                == other.rootPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    public var validationFailure: ValidationFailure? {
        let trimmedHost = host.trimmingCharacters(in: .whitespaces)
        if trimmedHost.isEmpty { return .hostMissing }
        if trimmedHost.contains(" ") || trimmedHost.contains("/") { return .hostInvalid }
        if port < 1 || port > 65535 { return .portInvalid }
        return nil
    }

    public enum ValidationFailure: Equatable, Sendable {
        case hostMissing
        case hostInvalid
        case portInvalid
    }
}

public struct FTPProfileList: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var profiles: [FTPProfile]

    public init(profiles: [FTPProfile] = []) {
        version = Self.currentVersion
        self.profiles = profiles
    }

    public static let storageKey = "com.filedock.app.ftp.profiles"
}
