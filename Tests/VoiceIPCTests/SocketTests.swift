import Darwin
import Foundation
import Testing
import VoiceCore
@testable import VoiceIPC

@Test func jsonLineRoundTrip() throws {
    var fds = [Int32](repeating: -1, count: 2)
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    defer { fds.forEach { _ = close($0) } }
    let request = Request("dictionary.upsert", params: ["word": "日本語\ntext"])
    try Socket.writeFrame(request, to: fds[0])
    let decoded = try JSONDecoder().decode(Request.self, from: Socket.readFrame(fds[1], seconds: 1))
    #expect(decoded == request)
}

@Test func messageSizeAndPeer() throws {
    var fds = [Int32](repeating: -1, count: 2)
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    defer { fds.forEach { _ = close($0) } }
    try Socket.validatePeer(fds[0])
    #expect(throws: RPCError.self) {
        try Socket.writeFrame(String(repeating: "x", count: Socket.limit), to: fds[0])
    }
}

@Test func protocolVersionIsDecoded() throws {
    let data = Data(#"{"version":42,"ok":true}"#.utf8)
    let response = try JSONDecoder().decode(Response.self, from: data)
    #expect(response.version == 42)
}

@Test func servesSingleLocalInstance() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vi-\(UUID().uuidString.prefix(8))")
    let path = directory.appendingPathComponent("control.sock").path
    defer { try? FileManager.default.removeItem(at: directory) }
    try Socket.serve(path: path) { request in
        Response(id: request.request_id, result: .object(["method": .string(request.method)]))
    }
    let result = try Socket.request(Request("health"), path: path)
    #expect(result["method"].string == "health")
    #expect(throws: RPCError.self) {
        try Socket.serve(path: path) { request in Response(id: request.request_id, result: .null) }
    }
    let attributes = try FileManager.default.attributesOfItem(atPath: path)
    #expect(attributes[.posixPermissions] as? Int == 0o600)
}
