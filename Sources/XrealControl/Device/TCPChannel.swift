import Darwin
import Foundation
import IOKit

protocol ControlChannel {
    func exchange(_ request: Request) throws -> Property
}

/// One short-lived connection per refresh or user action. All I/O runs on
/// the device queue. Every request has a deadline, including partial reads.
final class TCPChannel: ControlChannel {
    private let descriptor: Int32
    private var sequence: UInt32 = 0
    private let timeout: UInt64
    private var deadline: UInt64 = 0

    static func glasses(port: UInt16 = 52999, timeoutMS: UInt64 = 1_300) throws -> TCPChannel {
        guard hasGlassesInterface() else { throw DeviceError.offline }
        return try TCPChannel(address: "169.254.2.1", port: port, timeoutMS: timeoutMS)
    }

    /// Don't send requests over unrelated interfaces while unplugged.
    static func hasGlassesInterface() -> Bool {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return false }
        defer { freeifaddrs(first) }
        return Swift.sequence(first: first, next: { $0.pointee.ifa_next }).contains {
            guard let address = $0.pointee.ifa_addr, address.pointee.sa_family == AF_INET else { return false }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            return UInt32(bigEndian: ip) >> 8 == 0xa9fe02
        }
    }

    static func product() -> (name: String, connection: String?) {
        var iterator: io_iterator_t = 0
        guard let match = IOServiceMatching("IOUSBHostDevice"),
              IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) == KERN_SUCCESS else { return ("XREAL", nil) }
        defer { IOObjectRelease(iterator) }
        while case let device = IOIteratorNext(iterator), device != 0 {
            defer { IOObjectRelease(device) }
            let vendor = IORegistryEntryCreateCFProperty(device, "idVendor" as CFString, nil, 0)?.takeRetainedValue()
            guard vendor as? Int == 0x3318,
                  let name = IORegistryEntryCreateCFProperty(device, "USB Product Name" as CFString, nil, 0)?
                    .takeRetainedValue() as? String,
                  name.uppercased().hasPrefix("XREAL") else { continue }
            // IOKit entry IDs last only for this connection. Combine with
            // the boot time so a reboot can't reuse another pair's state.
            var id: UInt64 = 0
            var boot = timeval()
            var size = MemoryLayout<timeval>.size
            guard IORegistryEntryGetRegistryEntryID(device, &id) == KERN_SUCCESS,
                  sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 else { return (name, nil) }
            return (name, "\(boot.tv_sec)-\(id)")
        }
        return ("XREAL", nil)
    }

    init(address: String, port: UInt16, timeoutMS: UInt64 = 1_300) throws {
        timeout = timeoutMS * 1_000_000
        descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw DeviceError.offline }
        var noSignal: Int32 = 1
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { throw DeviceError.offline }

        var endpoint = sockaddr_in()
        endpoint.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        endpoint.sin_family = sa_family_t(AF_INET)
        endpoint.sin_port = port.bigEndian
        guard inet_pton(AF_INET, address, &endpoint.sin_addr) == 1 else { throw DeviceError.offline }

        deadline = DispatchTime.now().uptimeNanoseconds + timeout
        let result = withUnsafePointer(to: &endpoint) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            guard errno == EINPROGRESS else { throw Self.failure(errno) }
            try wait(for: POLLOUT)
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0
            else { throw Self.failure(error) }
        }
    }

    deinit { if descriptor >= 0 { Darwin.close(descriptor) } }

    private static func failure(_ code: Int32) -> DeviceError {
        if code == EACCES || code == EPERM { return .networkPermission }
        if code == ETIMEDOUT { return .timeout }
        return .offline
    }

    private func wait(for events: Int32) throws {
        var fd = pollfd(fd: descriptor, events: Int16(events), revents: 0)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard deadline > now else { throw DeviceError.timeout }
            let result = poll(&fd, 1, Int32((deadline - now + 999_999) / 1_000_000))
            if result > 0 { return }
            if result == 0 { throw DeviceError.timeout }
            if errno != EINTR { throw Self.failure(errno) }
        }
    }

    private func transfer(_ count: Int, writing: Bool, operation: (Int) -> Int) throws {
        var offset = 0
        while offset < count {
            try wait(for: writing ? POLLOUT : POLLIN)
            let n = operation(offset)
            if n > 0 { offset += n }
            else if n == 0 { throw DeviceError.offline }
            else if errno != EINTR && errno != EAGAIN { throw Self.failure(errno) }
        }
    }

    private func receive(_ count: Int) throws -> [UInt8] {
        var data = [UInt8](repeating: 0, count: count)
        try data.withUnsafeMutableBytes { bytes in
            try transfer(count, writing: false) { offset in
                recv(descriptor, bytes.baseAddress! + offset, count - offset, 0)
            }
        }
        return data
    }

    func exchange(_ request: Request) throws -> Property {
        sequence = (sequence % 0x7fff_ffff) + 1
        deadline = DispatchTime.now().uptimeNanoseconds + timeout
        let packet = request.packet(transaction: sequence)
        try packet.withUnsafeBytes { bytes in
            try transfer(packet.count, writing: true) { offset in
                send(descriptor, bytes.baseAddress! + offset, packet.count - offset, 0)
            }
        }
        // Any number of events may be queued ahead of the reply after a long
        // recording. The deadline covers the whole exchange.
        while true {
            let (command, payload) = try message(limit: 65_536)
            if let property = try Property.decode(command: command, payload: payload,
                                                   matching: request, transaction: sequence) {
                return property
            }
        }
    }

    /// The next message of a one-way stream, with a fresh deadline.
    func nextMessage(limit: Int) throws -> (command: UInt16, payload: [UInt8]) {
        deadline = DispatchTime.now().uptimeNanoseconds + timeout
        return try message(limit: limit)
    }

    private func message(limit: Int) throws -> (command: UInt16, payload: [UInt8]) {
        let header = try receive(6)
        let size = Int(header.suffix(4).uint32BE)
        guard size <= limit else { throw DeviceError.invalidReply }
        return (UInt16(header[0]) << 8 | UInt16(header[1]), try receive(size))
    }
}
