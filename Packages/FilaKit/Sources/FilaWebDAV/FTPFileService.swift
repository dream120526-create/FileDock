import FilaBackendKit
import Foundation

/// One FTP starting directory as a FileService. Paths are relative to the
/// server's root (or the configured prefix); the connection is opened on
/// first use and dropped on any error, so the next call reconnects.
public final class FTPFileService: FileService, @unchecked Sendable {
    private let configuration: FTPControlConnection.Configuration
    private let prefix: String
    private let lock = NSLock()
    private var session: FTPControlConnection?

    public init(configuration: FTPControlConnection.Configuration) {
        self.configuration = configuration
        let trimmed = configuration.initialDirectory
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.prefix = trimmed
    }

    private func connection() async throws -> FTPControlConnection {
        lock.lock()
        let existing = session
        lock.unlock()
        if let existing { return existing }
        let fresh = FTPControlConnection(configuration: configuration)
        do {
            try await fresh.connect()
        } catch {
            await fresh.close()
            throw error
        }
        lock.lock()
        session = fresh
        lock.unlock()
        return fresh
    }

    private func drop() {
        lock.lock()
        let old = session
        session = nil
        lock.unlock()
        if let old {
            Task { await old.close() }
        }
    }

    /// Server-side path for a service path, always absolute.
    private func remote(_ path: ServicePath) -> String {
        var parts: [String] = []
        if !prefix.isEmpty { parts.append(prefix) }
        parts.append(contentsOf: path.components)
        return "/" + parts.joined(separator: "/")
    }

    public func list(_ directory: ServicePath) async throws -> FileListing {
        let target = remote(directory)
        return FileListing {
            let box = FTPListingBox()
            return FileListing.Source(
                next: { [weak self] in
                    guard let self else { return nil }
                    if box.served { return nil }
                    box.served = true
                    do {
                        let control = try await self.connection()
                        let entries = try await control.list(target)
                        return entries.isEmpty ? [] : entries
                    } catch {
                        self.drop()
                        throw error
                    }
                },
                close: {},
            )
        }
    }

    public func details(_ path: ServicePath) async throws -> FileEntry {
        let target = remote(path)
        let control = try await connection()
        do {
            let size = try await control.size(of: target)
            let modified = try await control.modificationDate(of: target)
            let directory = try await control.isDirectory(target)
            let name = path.name ?? (prefix.isEmpty ? "/" : prefix)
            return FileEntry(
                name: name,
                kind: directory ? .directory : .file,
                size: directory ? nil : size,
                modified: modified,
                isHidden: name.hasPrefix("."),
            )
        } catch {
            drop()
            throw error
        }
    }

    public func copyContents(
        of path: ServicePath,
        to descriptor: Int32,
        progress: @escaping @Sendable (TransferProgress) -> Void,
    ) async throws {
        let target = remote(path)
        let control = try await connection()
        let expected = try? await control.size(of: target)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        var written: Int64 = 0
        do {
            try await control.retrieve(target, into: { chunk in
                try handle.write(contentsOf: chunk)
                written += Int64(chunk.count)
                progress(TransferProgress(completed: written, expected: expected))
            })
        } catch {
            drop()
            throw error
        }
    }

    public func changes(in directory: ServicePath) async throws -> AsyncThrowingStream<Void, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(())
            continuation.onTermination = { _ in }
        }
    }
}

/// One-shot flag so a listing yields exactly one batch per iteration.
private final class FTPListingBox: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    var served: Bool {
        get { lock.lock(); defer { lock.unlock() }; return done }
        set { lock.lock(); done = newValue; lock.unlock() }
    }
}
