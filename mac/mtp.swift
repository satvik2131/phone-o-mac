// Easy mode: no USB debugging. The phone is set to "Transferring files" (MTP)
// and we speak the protocol to it directly over USB. No external libraries.
import Foundation
import IOKit
import IOUSBHost
import ImageIO

private enum Op {
    static let openSession: UInt16 = 0x1002, closeSession: UInt16 = 0x1003, getStorageIDs: UInt16 = 0x1004
    static let getThumb: UInt16 = 0x100A, getPropList: UInt16 = 0x9805
    static let getPartialObject64: UInt16 = 0x95C1  // Android extension
}
private enum Prop {
    static let format: UInt16 = 0xDC02, size: UInt16 = 0xDC04, name: UInt16 = 0xDC07, modified: UInt16 = 0xDC09
}
private let ok: UInt16 = 0x2001, sessionAlreadyOpen: UInt16 = 0x201E, folderFormat: UInt64 = 0x3001
private let chunkSize = 8 << 20

private func number<T: FixedWidthInteger>(_ data: Data, _ offset: Int, _: T.Type) throws -> T {
    guard offset >= 0, offset + MemoryLayout<T>.size <= data.count else { throw Failure("Bad reply from the phone") }
    var value: T = 0
    _ = withUnsafeMutableBytes(of: &value) {
        data.copyBytes(to: $0, from: data.startIndex + offset ..< data.startIndex + offset + MemoryLayout<T>.size)
    }
    return T(littleEndian: value)
}

/// One open USB connection. Every method must run under MTP's lock.
private final class Connection {
    private let usb: IOUSBHostInterface
    private let input: IOUSBHostPipe, output: IOUSBHostPipe
    private let buffer = NSMutableData(length: 1 << 20)!
    private var transaction: UInt32 = 0

    init(service: io_service_t) throws {
        usb = try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil)
        var inAddress = 0, outAddress = 0
        var next = IOUSBGetNextEndpointDescriptor(usb.configurationDescriptor, usb.interfaceDescriptor, nil)
        while let endpoint = next {
            if endpoint.pointee.bmAttributes & 3 == 2 {  // bulk
                let address = Int(endpoint.pointee.bEndpointAddress)
                if address & 0x80 != 0 { inAddress = address } else { outAddress = address }
            }
            next = IOUSBGetNextEndpointDescriptor(usb.configurationDescriptor, usb.interfaceDescriptor,
                UnsafeRawPointer(endpoint).assumingMemoryBound(to: IOUSBDescriptorHeader.self))
        }
        input = try usb.copyPipe(withAddress: inAddress)
        output = try usb.copyPipe(withAddress: outAddress)
    }

    func close() {
        _ = try? call(Op.closeSession)
        usb.destroy()
    }

    private func receive() throws -> Int {
        var count = 0
        try input.__sendIORequest(with: buffer, bytesTransferred: &count, completionTimeout: 60)
        return count
    }

    /// Sends one command and returns the response code with whatever data came first.
    func call(_ code: UInt16, _ params: [UInt32] = []) throws -> (code: UInt16, data: Data) {
        transaction &+= 1
        var command = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { command.append(contentsOf: $0) } }
        put(UInt32(12 + 4 * params.count)); put(UInt16(1)); put(code); put(transaction)
        params.forEach { put($0) }
        var sent = 0
        try output.__sendIORequest(with: NSMutableData(data: command), bytesTransferred: &sent, completionTimeout: 10)

        var data = Data()
        while true {
            var count = try receive()
            if count == 0 { continue }
            let header = Data(bytes: buffer.bytes, count: min(count, 12))
            let length = Int(try number(header, 0, UInt32.self))
            let type = try number(header, 4, UInt16.self)
            if type == 3 { return (try number(header, 6, UInt16.self), data) }
            data.append(Data(bytes: buffer.bytes + 12, count: max(count - 12, 0)))
            var got = count
            while got < length {
                count = try receive()
                if count == 0 { break }
                got += count
                data.append(Data(bytes: buffer.bytes, count: count))
            }
        }
    }
}

final class MTP {
    static let shared = MTP()
    private var connection: Connection?
    private let lock = NSLock()

    /// A phone in file-transfer mode: a still-image (6/1/1) or vendor MTP interface.
    private func findService() -> io_service_t? {
        var iterator: io_iterator_t = 0
        IOServiceGetMatchingServices(0, IOServiceMatching("IOUSBHostInterface"), &iterator)
        defer { IOObjectRelease(iterator) }
        func value(_ service: io_service_t, _ key: String) -> Int? {
            (IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString, nil,
                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? NSNumber)?.intValue
        }
        while case let service = IOIteratorNext(iterator), service != 0 {
            let kind = (value(service, "bInterfaceClass"), value(service, "bInterfaceSubClass"),
                        value(service, "bInterfaceProtocol"))
            let still = kind.0 == 6 && kind.1 == 1 && kind.2 == 1
            var name = [CChar](repeating: 0, count: 128)
            IORegistryEntryGetName(service, &name)
            let vendorMTP = kind.0 == 255 && kind.1 == 255 && String(cString: name).contains("MTP")
            if (still || vendorMTP) && value(service, "idVendor") != 0x05AC { return service }
            IOObjectRelease(service)
        }
        return nil
    }

    /// Runs `body` on an open session, reconnecting if needed and dropping it on any USB error.
    private func withConnection<T>(_ body: (Connection) throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        if connection == nil {
            guard let service = findService() else { throw Failure("none") }
            defer { IOObjectRelease(service) }
            var opened: Connection
            do {
                opened = try Connection(service: service)
            } catch {
                // macOS's camera daemon may be holding the phone; it restarts by itself.
                run("/usr/bin/killall", ["ptpcamerad"])
                Thread.sleep(forTimeInterval: 0.3)
                do { opened = try Connection(service: service) } catch { throw Failure("busy") }
            }
            let reply = try opened.call(Op.openSession, [1])
            guard reply.code == ok || reply.code == sessionAlreadyOpen else { throw Failure("busy") }
            connection = opened
        }
        do {
            return try body(connection!)
        } catch {
            connection?.close()
            connection = nil
            throw error
        }
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        connection?.close()
        connection = nil
    }

    func status() -> [String: Any] {
        do {
            let storages = try withConnection { c -> UInt32 in
                let reply = try c.call(Op.getStorageIDs)
                return reply.code == ok ? try number(reply.data, 0, UInt32.self) : 0
            }
            // The phone shows no storage until it is unlocked and access is allowed.
            return ["state": storages > 0 ? "ready" : "locked"]
        } catch {
            let reason = error.localizedDescription
            return ["state": reason == "none" || reason == "busy" ? reason : "busy"]
        }
    }

    // MARK: listing

    private func parse(_ data: Data) throws -> [UInt32: [UInt16: Any]] {
        var result: [UInt32: [UInt16: Any]] = [:]
        var o = 4
        for _ in 0..<Int(try number(data, 0, UInt32.self)) {
            let handle = try number(data, o, UInt32.self)
            let property = try number(data, o + 4, UInt16.self)
            let type = try number(data, o + 6, UInt16.self)
            o += 8
            var value: Any = 0
            switch type {
            case 1, 2: o += 1
            case 3, 4: value = UInt64(try number(data, o, UInt16.self)); o += 2
            case 5, 6: value = UInt64(try number(data, o, UInt32.self)); o += 4
            case 7, 8: value = try number(data, o, UInt64.self); o += 8
            case 9, 10: o += 16
            case 0xFFFF:
                let length = Int(try number(data, o, UInt8.self)); o += 1
                let units = try (0..<max(length - 1, 0)).map { try number(data, o + 2 * $0, UInt16.self) }
                value = String(decoding: units, as: UTF16.self); o += 2 * length
            default: throw Failure("Bad reply from the phone")
            }
            result[handle, default: [:]][property] = value
        }
        return result
    }

    /// Walks the folders. Android answers one property per request far more reliably than all at once.
    func files(progress: (Int) -> Void = { _ in }) throws -> [Media] {
        let dates = DateFormatter()
        dates.locale = Locale(identifier: "en_US_POSIX")
        dates.dateFormat = "yyyyMMdd'T'HHmmss"
        let videos: Set = ["mp4", "mov", "3gp", "mkv", "webm", "m4v"]
        let images: Set = ["jpg", "jpeg", "png", "heic", "gif", "webp", "bmp", "dng"]

        var found: [Media] = []
        var queue: [(handle: UInt32, path: String)] = [(0, "")]
        var next = 0
        while next < queue.count {
            let (folder, path) = queue[next]; next += 1
            // The lock is released between folders so thumbnails and status stay responsive.
            let children = try withConnection { c -> [UInt32: [UInt16: Any]] in
                var merged: [UInt32: [UInt16: Any]] = [:]
                for property in [Prop.name, Prop.format, Prop.size, Prop.modified] {
                    let reply = try c.call(Op.getPropList, [folder, 0, UInt32(property), 0, 1])
                    if reply.code != ok { continue }
                    for (handle, values) in try self.parse(reply.data) where handle != folder {
                        merged[handle, default: [:]].merge(values) { a, _ in a }
                    }
                }
                return merged
            }
            for (handle, values) in children {
                guard let name = values[Prop.name] as? String, !name.hasPrefix("."), !name.contains("/") else { continue }
                let full = path.isEmpty ? name : path + "/" + name
                if values[Prop.format] as? UInt64 == folderFormat {
                    if full != "Android/data" && full != "Android/obb" { queue.append((handle, full)) }
                    continue
                }
                let ext = (name as NSString).pathExtension.lowercased()
                let size = Int(values[Prop.size] as? UInt64 ?? 0)
                guard size > 0, videos.contains(ext) || images.contains(ext) else { continue }
                let stamp = String((values[Prop.modified] as? String ?? "").prefix(15))
                let time = Int(dates.date(from: stamp)?.timeIntervalSince1970 ?? 0)
                found.append(Media(id: Int(handle), path: full, size: size, mtime: time, date: time * 1000,
                                   video: videos.contains(ext), handle: handle))
            }
            progress(found.count)
        }
        return found
    }

    // MARK: contents

    private func read(_ handle: UInt32, offset: Int, length: Int) throws -> Data {
        try withConnection { c in
            let reply = try c.call(Op.getPartialObject64, [handle, UInt32(truncatingIfNeeded: offset),
                                                           UInt32(truncatingIfNeeded: offset >> 32), UInt32(length)])
            guard reply.code == ok else { throw Failure("The phone could not read this file") }
            return reply.data
        }
    }

    func thumbnail(_ media: Media) -> Data? {
        guard let handle = media.handle,
              let reply = try? withConnection({ try $0.call(Op.getThumb, [handle]) }),
              reply.code == ok, !reply.data.isEmpty else { return nil }
        let ext = (media.name as NSString).pathExtension.lowercased()
        guard ext == "jpg" || ext == "jpeg" else { return reply.data }
        return oriented(reply.data, like: (try? read(handle, offset: 0, length: min(media.size, 1 << 16))))
    }

    /// A JPEG's embedded preview lacks the rotation tag of the photo, so copy it across.
    private func oriented(_ thumb: Data, like head: Data?) -> Data {
        func properties(_ data: Data) -> [CFString: Any] {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return [:] }
            return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        }
        guard let head = head, thumb.starts(with: [0xFF, 0xD8]),
              let turn = properties(head)[kCGImagePropertyOrientation] as? Int, turn > 1, turn <= 8 else { return thumb }
        let own = properties(thumb)
        let width = own[kCGImagePropertyPixelWidth] as? Int ?? 0, height = own[kCGImagePropertyPixelHeight] as? Int ?? 0
        // Already tagged, or already turned upright by the phone.
        if own[kCGImagePropertyOrientation] != nil || (turn >= 5 && height > width) { return thumb }
        let exif: [UInt8] = [0xFF, 0xE1, 0x00, 0x22, 0x45, 0x78, 0x69, 0x66, 0, 0,  // APP1 "Exif"
                             0x4D, 0x4D, 0x00, 0x2A, 0, 0, 0, 8,                    // TIFF, big endian
                             0x00, 0x01, 0x01, 0x12, 0x00, 0x03, 0, 0, 0, 1,        // one tag: Orientation
                             0x00, UInt8(turn), 0, 0, 0, 0, 0, 0]
        return thumb.prefix(2) + Data(exif) + thumb.dropFirst(2)
    }

    /// Copies in chunks, which allows cancelling, files over 4 GB, and thumbnails in between.
    func download(_ media: Media, to url: URL, cancelled: () -> Bool) throws {
        guard let handle = media.handle else { throw Failure("Not an MTP file") }
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw Failure("Cannot write to the destination folder")
        }
        let file = try FileHandle(forWritingTo: url)
        defer { file.closeFile() }
        var offset = 0
        while offset < media.size {
            if cancelled() { throw Failure("cancelled") }
            try autoreleasepool {
                let data = try read(handle, offset: offset, length: min(chunkSize, media.size - offset))
                if data.isEmpty { throw Failure("The phone stopped sending the file") }
                if #available(macOS 10.15.4, *) { try file.write(contentsOf: data) } else { file.write(data) }
                offset += data.count
            }
        }
    }
}
