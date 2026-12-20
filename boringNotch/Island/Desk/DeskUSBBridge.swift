import Foundation
import Darwin
import IOKit
import IOKit.serial

/// Native macOS USB serial bridge for ESP32-CAM (`USB2` / `DSK2` protocol).
/// Replaces the external Python `挥掌` UDP relay so MacIsle talks directly to `/dev/cu.usbserial-*`.
final class DeskUSBBridge: @unchecked Sendable {
    private static let rates: [UInt32] = [115200, 230400, 460800, 921600]
    private static let targetBaud: UInt32 = 460800
    private static let ch340VID: Int = 0x1A86 // 6790
    private static let ch340PID: Int = 0x7523 // 29987
    private static let iossiospeed: UInt = 0x80045402 // _IOW('T', 2, speed_t)

    private static let crcTable: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    static func crc32(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFFFFFF
        for b in data {
            c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8)
        }
        return c ^ 0xFFFFFFFF
    }

    static func makePacket(body: Data) -> Data {
        var out = Data([0x55, 0x53, 0x42, 0x32]) // "USB2"
        var crc = crc32(body).littleEndian
        withUnsafeBytes(of: &crc) { out.append(contentsOf: $0) }
        out.append(body)
        return out
    }

    private let lock = NSLock()
    private var running = false
    private var worker: Thread?
    private var latestFrame: Data?
    private var videoWanted = false

    var onReply: ((Data) -> Void)?
    var onJPEG: ((Data) -> Void)?
    var onError: ((String) -> Void)?

    func start() {
        lock.lock()
        guard !running else { lock.unlock(); return }
        running = true
        let t = Thread { [weak self] in self?.loop() }
        t.name = "MacIsle.DeskUSBBridge"
        t.qualityOfService = .userInteractive
        worker = t
        lock.unlock()
        t.start()
    }

    func stop() {
        lock.lock()
        running = false
        latestFrame = nil
        videoWanted = false
        lock.unlock()
    }

    func sendFrame(_ payload191: Data, video: Bool) {
        guard payload191.count == 191 else { return }
        lock.lock()
        latestFrame = payload191
        videoWanted = video
        lock.unlock()
    }

    func setVideo(_ enabled: Bool) {
        lock.lock()
        videoWanted = enabled
        lock.unlock()
    }

    private func isRunning() -> Bool {
        lock.lock()
        let r = running
        lock.unlock()
        return r
    }

    private func takeState() -> (Data?, Bool) {
        lock.lock()
        let f = latestFrame
        latestFrame = nil
        let v = videoWanted
        lock.unlock()
        return (f, v)
    }

    private func loop() {
        while isRunning() {
            do {
                try runSession()
            } catch {
                onError?(error.localizedDescription)
                Thread.sleep(forTimeInterval: 0.6)
            }
        }
    }

    private func runSession() throws {
        let portPath = try findCH340Port()
        let fd = try openAndHandshake(path: portPath, baud: Self.targetBaud)
        defer { Darwin.close(fd) }

        var buffer = Data()
        buffer.reserveCapacity(32768)
        var readChunk = [UInt8](repeating: 0, count: 4096)
        var lastReceived = ProcessInfo.processInfo.systemUptime
        var lastSent = 0.0
        var lastPayload = Data(repeating: 0, count: 191)

        while isRunning() {
            let now = ProcessInfo.processInfo.systemUptime
            let (newFrame, video) = takeState()
            if let newFrame { lastPayload = newFrame }

            if now - lastReceived > 1.6 {
                throw NSError(domain: "DeskUSB", code: 4, userInfo: [NSLocalizedDescriptionKey: "USB 设备未响应"])
            }

            if newFrame != nil || now - lastSent >= 0.14 {
                var body = Data(capacity: 192)
                body.append(lastPayload)
                body.append(video ? 1 : 0)
                let pkt = Self.makePacket(body: body)
                try writeAll(fd: fd, data: pkt)
                lastSent = now
            }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, 6)
            if pr > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                let n = Darwin.read(fd, &readChunk, readChunk.count)
                if n > 0 {
                    buffer.append(contentsOf: readChunk.prefix(n))
                    for record in extractRecords(from: &buffer) {
                        lastReceived = ProcessInfo.processInfo.systemUptime
                        if record.count == 6 && record.starts(with: [77, 73, 1]) {
                            onReply?(record)
                        } else if record.count > 100 {
                            onJPEG?(record)
                        }
                    }
                } else if n < 0 && errno != EAGAIN && errno != EINTR {
                    throw NSError(domain: "DeskUSB", code: 5, userInfo: [NSLocalizedDescriptionKey: "USB 串口断开"])
                }
            } else if pr < 0 && errno != EINTR {
                throw NSError(domain: "DeskUSB", code: 6, userInfo: [NSLocalizedDescriptionKey: "USB 轮询失败"])
            }
        }
    }

    private func extractRecords(from buffer: inout Data) -> [Data] {
        var results: [Data] = []
        let magic = Data([0x44, 0x53, 0x4B, 0x32]) // "DSK2"
        while buffer.count >= 10 {
            guard let range = buffer.range(of: magic) else {
                if buffer.count > 3 { buffer.removeFirst(buffer.count - 3) }
                break
            }
            if range.lowerBound > buffer.startIndex {
                buffer.removeSubrange(buffer.startIndex..<range.lowerBound)
            }
            if buffer.count < 10 { break }
            let base = buffer.startIndex
            let size = Int(UInt16(buffer[base + 4]) | (UInt16(buffer[base + 5]) << 8))
            let expectedCRC =
                UInt32(buffer[base + 6]) |
                (UInt32(buffer[base + 7]) << 8) |
                (UInt32(buffer[base + 8]) << 16) |
                (UInt32(buffer[base + 9]) << 24)

            if size != 6 && !(size > 100 && size < 24000) {
                buffer.removeFirst(4)
                continue
            }
            if buffer.count < 10 + size { break }
            let payload = Data(buffer[(base + 10)..<(base + 10 + size)])
            if Self.crc32(payload) != expectedCRC {
                buffer.removeFirst(4)
                continue
            }
            buffer.removeFirst(10 + size)
            results.append(payload)
        }
        return results
    }

    private func openAndHandshake(path: String, baud: UInt32) throws -> Int32 {
        let fd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else {
            let err = String(cString: strerror(errno))
            throw NSError(domain: "DeskUSB", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法打开串口（请先退出「挥掌」）：\(err)"])
        }
        do {
            _ = ioctl(fd, TIOCEXCL)
            var tio = termios()
            guard tcgetattr(fd, &tio) == 0 else {
                throw NSError(domain: "DeskUSB", code: 2, userInfo: [NSLocalizedDescriptionKey: "串口参数读取失败"])
            }
            cfmakeraw(&tio)
            tio.c_cflag |= UInt(CLOCAL | CREAD)
            tio.c_cflag &= ~UInt(PARENB | CSTOPB | CRTSCTS)
            tio.c_cflag = (tio.c_cflag & ~UInt(CSIZE)) | UInt(CS8)
            cfsetspeed(&tio, speed_t(B115200))
            guard tcsetattr(fd, TCSANOW, &tio) == 0 else {
                throw NSError(domain: "DeskUSB", code: 2, userInfo: [NSLocalizedDescriptionKey: "串口初始化失败"])
            }

            // Reset ESP32-CAM-MB via RTS pulse (DTR=false, RTS=true -> 150ms -> RTS=false)
            setModemLines(fd: fd, dtr: false, rts: true)
            Thread.sleep(forTimeInterval: 0.15)
            setModemLines(fd: fd, dtr: false, rts: false)

            // Wait for "DESK USB2 ready" at 115200
            let deadline = ProcessInfo.processInfo.systemUptime + 3.2
            var bootLog = Data()
            let marker = Data("DESK USB2 ready".utf8)
            var chunk = [UInt8](repeating: 0, count: 512)
            var ready = false
            while ProcessInfo.processInfo.systemUptime < deadline && isRunning() {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                if Darwin.poll(&pfd, 1, 40) > 0 {
                    let n = Darwin.read(fd, &chunk, chunk.count)
                    if n > 0 {
                        bootLog.append(contentsOf: chunk.prefix(n))
                        if bootLog.range(of: marker) != nil {
                            ready = true
                            break
                        }
                    }
                }
            }
            guard ready else {
                throw NSError(domain: "DeskUSB", code: 3, userInfo: [NSLocalizedDescriptionKey: "未检测到 ESP32 USB2 固件"])
            }

            // Negotiate 460800 baud
            let rateIdx = UInt8(Self.rates.firstIndex(of: baud) ?? 2)
            var body = Data(repeating: 0, count: 192)
            body[0] = 66 // 'B'
            body[1] = rateIdx
            try writeAll(fd: fd, data: Self.makePacket(body: body))
            tcdrain(fd)
            Thread.sleep(forTimeInterval: 0.06)

            var speed = speed_t(baud)
            if ioctl(fd, Self.iossiospeed, &speed) != 0 {
                throw NSError(domain: "DeskUSB", code: 3, userInfo: [NSLocalizedDescriptionKey: "切换 460800 波特率失败"])
            }
            tcflush(fd, TCIFLUSH)
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    private func setModemLines(fd: Int32, dtr: Bool, rts: Bool) {
        var bits: Int32 = 0
        guard ioctl(fd, TIOCMGET, &bits) == 0 else { return }
        if dtr { bits |= TIOCM_DTR } else { bits &= ~TIOCM_DTR }
        if rts { bits |= TIOCM_RTS } else { bits &= ~TIOCM_RTS }
        _ = ioctl(fd, TIOCMSET, &bits)
    }

    private func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            var offset = 0
            let total = data.count
            let deadline = ProcessInfo.processInfo.systemUptime + 0.35
            while offset < total {
                let written = Darwin.write(fd, ptr.advanced(by: offset), total - offset)
                if written > 0 {
                    offset += written
                } else if errno == EAGAIN || errno == EINTR {
                    if ProcessInfo.processInfo.systemUptime > deadline {
                        throw NSError(domain: "DeskUSB", code: 7, userInfo: [NSLocalizedDescriptionKey: "USB 写入超时"])
                    }
                    Thread.sleep(forTimeInterval: 0.002)
                } else {
                    throw NSError(domain: "DeskUSB", code: 7, userInfo: [NSLocalizedDescriptionKey: "USB 写入失败"])
                }
            }
        }
    }

    private func findCH340Port() throws -> String {
        var matched: [String] = []
        if let matching = IOServiceMatching(kIOSerialBSDServiceValue) {
            var iterator: io_iterator_t = 0
            if IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS {
                defer { IOObjectRelease(iterator) }
                while case let service = IOIteratorNext(iterator), service != 0 {
                    defer { IOObjectRelease(service) }
                    guard let callout = IORegistryEntryCreateCFProperty(
                        service, kIOCalloutDeviceKey as CFString, kCFAllocatorDefault, 0
                    )?.takeRetainedValue() as? String else { continue }
                    if hasUSBVidPid(service: service, vid: Self.ch340VID, pid: Self.ch340PID) {
                        matched.append(callout)
                    }
                }
            }
        }
        if matched.count == 1 { return matched[0] }
        if matched.count > 1 {
            throw NSError(domain: "DeskUSB", code: 0, userInfo: [NSLocalizedDescriptionKey: "检测到多块 CH340 串口板，请仅连接一块"])
        }
        // Fallback: check /dev/cu.usbserial-* directly
        let devItems = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        let usbSerials = devItems.filter { $0.hasPrefix("cu.usbserial") }.map { "/dev/\($0)" }
        if usbSerials.count == 1 { return usbSerials[0] }
        throw NSError(domain: "DeskUSB", code: 0, userInfo: [NSLocalizedDescriptionKey: "未找到 ESP32-CAM USB 串口"])
    }

    private func hasUSBVidPid(service: io_object_t, vid: Int, pid: Int) -> Bool {
        let v = IORegistryEntrySearchCFProperty(
            service, kIOServicePlane, "idVendor" as CFString, kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        ) as? NSNumber
        let p = IORegistryEntrySearchCFProperty(
            service, kIOServicePlane, "idProduct" as CFString, kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        ) as? NSNumber
        return v?.intValue == vid && p?.intValue == pid
    }
}
