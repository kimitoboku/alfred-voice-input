import Darwin
import Dispatch
import Foundation
import VoiceCore

public enum Socket {
    static let limit = 1_048_576

    /// The connection failed before any request bytes were sent, so starting
    /// the app and retrying cannot apply a command twice.
    public struct DaemonUnavailable: LocalizedError {
        public var errorDescription: String? { L10n.text("NOT_READY: AlfredVoiceInput.app に接続できません。", "NOT_READY: Could not connect to AlfredVoiceInput.app.") }
    }

    public static func path() throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0,
              let zero = buffer.firstIndex(of: 0), zero > 0 else {
            throw RPCError("NOT_READY", L10n.text("ユーザーの一時ディレクトリを取得できません。", "Could not access the user temporary directory."))
        }
        let root = String(decoding: buffer[..<zero].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return (root as NSString).appendingPathComponent("voice-input/control.sock")
    }

    public static func request(_ request: Request, path: String? = nil) throws -> JSON {
        let fd = try openSocket()
        defer { close(fd) }
        try address(path ?? self.path()) { address, size in
            if connect(fd, address, size) != 0 {
                if errno == ENOENT || errno == ECONNREFUSED { throw DaemonUnavailable() }
                throw transportError()
            }
        }
        do {
            try validatePeer(fd)
            try writeFrame(request, to: fd)
            let response = try JSONDecoder().decode(Response.self, from: readFrame(fd, seconds: 10))
            guard response.version == 1, response.request_id == request.request_id else {
                throw RPCError("VERSION_MISMATCH", L10n.text("対応する IPC 応答を受信できませんでした。", "Did not receive a matching IPC response."))
            }
            if let error = response.error { throw error }
            guard response.ok, let result = response.result else { throw transportError() }
            return result
        } catch let error as RPCError {
            throw error
        } catch {
            throw transportError()
        }
    }

    public static func serve(path: String? = nil, handler: @escaping @Sendable (Request) async -> Response) throws {
        let path = try path ?? self.path()
        let directory = (path as NSString).deletingLastPathComponent
        guard mkdir(directory, 0o700) == 0 || errno == EEXIST else { throw transportError() }
        var status = stat()
        guard lstat(directory, &status) == 0, status.st_uid == geteuid(),
              status.st_mode & S_IFMT == S_IFDIR, status.st_mode & 0o777 == 0o700 else {
            throw RPCError("PERMISSION_DENIED", L10n.text("IPC ディレクトリの所有者または権限が不正です。", "The IPC directory has an invalid owner or permissions."))
        }
        let lock = open(directory + "/daemon.lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw transportError() }
        var ready = false
        defer { if !ready { close(lock) } }
        guard fstat(lock, &status) == 0, status.st_uid == geteuid(),
              status.st_mode & S_IFMT == S_IFREG, status.st_mode & 0o777 == 0o600,
              flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw RPCError("BUSY", L10n.text("別の VoiceInput が実行中か、ロックファイルの権限が不正です。", "Another VoiceInput is running or the lock file has invalid permissions."))
        }
        if lstat(path, &status) == 0 {
            guard status.st_uid == geteuid(), status.st_mode & S_IFMT == S_IFSOCK, unlink(path) == 0 else {
                throw RPCError("PERMISSION_DENIED", L10n.text("IPC ソケットのパスが使用されています。", "The IPC socket path is already in use."))
            }
        } else if errno != ENOENT {
            throw transportError()
        }

        let listener = try openSocket()
        defer { if !ready { close(listener) } }
        try address(path) { address, size in
            guard bind(listener, address, size) == 0 else { throw transportError() }
        }
        guard chmod(path, 0o600) == 0, listen(listener, 8) == 0 else { throw transportError() }
        ready = true
        Thread.detachNewThread {
            let slots = DispatchSemaphore(value: 8)
            defer {
                _ = unlink(path)
                close(listener)
                close(lock)
            }
            while true {
                slots.wait()
                let client = accept(listener, nil, nil)
                guard client >= 0 else {
                    slots.signal()
                    if errno == EINTR { continue }
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try configure(client)
                        try validatePeer(client)
                    } catch {
                        close(client)
                        slots.signal()
                        return
                    }
                    let request: Request
                    do {
                        request = try JSONDecoder().decode(Request.self, from: readFrame(client, seconds: 3))
                    } catch {
                        try? writeFrame(Response(id: nil, error: RPCError("INVALID_ARGUMENT", L10n.text("不正な IPC リクエストです。", "Invalid IPC request."))), to: client)
                        close(client)
                        slots.signal()
                        return
                    }
                    Task {
                        defer {
                            close(client)
                            slots.signal()
                        }
                        let response = await handler(request)
                        do {
                            try writeFrame(response, to: client)
                        } catch {
                            try? writeFrame(Response(id: request.request_id, error: transportError()), to: client)
                        }
                    }
                }
            }
        }
    }

    static func openSocket() throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw transportError() }
        do {
            try configure(fd)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    static func configure(_ fd: Int32) throws {
        var one: Int32 = 1
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else {
            throw transportError()
        }
    }

    static func validatePeer(_ fd: Int32) throws {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else {
            throw RPCError("PERMISSION_DENIED", L10n.text("同一ユーザーの IPC 接続のみ許可されています。", "Only IPC connections from the same user are allowed."))
        }
    }

    static func address<T>(_ path: String, body: (UnsafePointer<sockaddr>, socklen_t) throws -> T) throws -> T {
        var sock = sockaddr_un()
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: sock.sun_path), !path.utf8.contains(0) else {
            throw RPCError("INVALID_ARGUMENT", L10n.text("IPC ソケットのパスが長すぎるか不正です。", "The IPC socket path is too long or invalid."))
        }
        sock.sun_family = sa_family_t(AF_UNIX)
        sock.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &sock.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        return try withUnsafePointer(to: &sock) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    static func readFrame(_ fd: Int32, seconds: Int) throws -> Data {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(seconds)
        var bytes: [UInt8] = Array(repeating: 0, count: 8192)
        var data = Data()
        while clock.now < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let wait = poll(&pfd, 1, 100)
            if wait == 0 || (wait < 0 && errno == EINTR) { continue }
            guard wait > 0 else { throw transportError() }
            let count = recv(fd, &bytes, bytes.count, 0)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw transportError() }
            let end = bytes[..<count].firstIndex(of: 10) ?? count
            guard data.count + end <= limit else { throw RPCError("INVALID_ARGUMENT", L10n.text("IPC メッセージが大きすぎます。", "The IPC message is too large.")) }
            data.append(contentsOf: bytes[..<end])
            if end < count { return data }
        }
        throw RPCError("TIMEOUT", L10n.text("IPC 応答の待機時間を超過しました。", "Timed out waiting for an IPC response."))
    }

    static func writeFrame<T: Encodable>(_ message: T, to fd: Int32) throws {
        var data = try JSONEncoder().encode(message)
        guard data.count <= limit else { throw RPCError("INVALID_ARGUMENT", L10n.text("IPC メッセージが大きすぎます。", "The IPC message is too large.")) }
        data.append(10)
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw transportError() }
            var offset = 0
            while offset < bytes.count {
                let count = send(fd, base.advanced(by: offset), bytes.count - offset, 0)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw transportError() }
                offset += count
            }
        }
    }

    static func transportError() -> RPCError {
        RPCError("INTERNAL_ERROR", L10n.text("IPC メッセージを送受信できませんでした。", "Could not send or receive the IPC message."))
    }
}
