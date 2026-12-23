import Darwin
import Foundation
import Testing
@testable import XrealControl

/// A single loopback peer exercises the real byte-stream transport. No
/// physical device is needed, and the listener only accepts local traffic.
struct TransportTests {
    private func withPeer(_ reply: @escaping @Sendable (Int32) -> Void,
                          test: (TCPChannel) throws -> Void) throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw DeviceError.offline }
        defer { close(listener) }
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = withUnsafeMutablePointer(to: &local) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                Darwin.bind(listener, address, length) == 0 && listen(listener, 1) == 0
                    && getsockname(listener, address, &length) == 0
            }
        }
        guard ready else { throw DeviceError.offline }
        let client = try TCPChannel(address: "127.0.0.1", port: UInt16(bigEndian: local.sin_port), timeoutMS: 350)
        let peer = accept(listener, nil, nil)
        guard peer >= 0 else { throw DeviceError.offline }
        let work = DispatchGroup()
        work.enter()
        DispatchQueue.global().async {
            defer { close(peer); work.leave() }
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            _ = setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var noSigPipe: Int32 = 1
            _ = setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var request = [UInt8](repeating: 0, count: 12)
            let count = recv(peer, &request, 12, MSG_WAITALL)
            #expect(count == 12)
            #expect(request == Request.read(.brightness).packet(transaction: 1))
            reply(peer)
        }
        defer { work.wait() }
        try test(client)
    }

    @Test func splitAndCoalescedFramesWithUnsolicitedEvents() throws {
        try withPeer { peer in
            let bytes: [UInt8] = [
                0x27, 0x12, 0, 0, 0, 2, 0x18, 1,
                0x27, 0x1b, 0, 0, 0, 6, 0, 0, 0, 5, 0x22, 0,
                0x27, 0x1b, 0, 0, 0, 8, 0, 0, 0, 1, 0x22, 2, 0x10, 8,
            ]
            bytes.withUnsafeBytes { source in
                for range in [0..<2, 2..<26, 26..<29, 29..<bytes.count] {
                    #expect(send(peer, source.baseAddress! + range.lowerBound, range.count, 0) == range.count)
                    usleep(800)
                }
            }
        } test: { (channel: TCPChannel) throws in
            #expect(try channel.exchange(.read(.brightness)) == .number(8))
        }
    }

    @Test func payloadTooLargeAndEarlyEOF() throws {
        try withPeer { peer in
            let bytes: [UInt8] = [0x27, 0x1b, 0xff, 0xff, 0xff, 0xff]
            _ = send(peer, bytes, bytes.count, 0)
        } test: { (channel: TCPChannel) throws in
            #expect(throws: DeviceError.invalidReply) { try channel.exchange(.read(.brightness)) }
        }
        try withPeer { peer in
            let bytes: [UInt8] = [0x27, 0x1b, 0, 0, 0, 8, 0, 0]
            _ = send(peer, bytes, bytes.count, 0)
        } test: { (channel: TCPChannel) throws in
            #expect(throws: DeviceError.offline) { try channel.exchange(.read(.brightness)) }
        }
    }

    @Test func deadlineAppliesToIncompleteFrames() throws {
        try withPeer { peer in
            let bytes: [UInt8] = [0x27, 0x1b, 0]
            _ = send(peer, bytes, bytes.count, 0)
            usleep(490_000)
        } test: { (channel: TCPChannel) throws in
            #expect(throws: DeviceError.timeout) { try channel.exchange(.read(.brightness)) }
        }
    }
}
