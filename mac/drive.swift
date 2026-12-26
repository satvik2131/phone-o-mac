// Drives & folders: read-only browsing of the Mac and any plugged-in drive, with
// thumbnails and file serving for the viewer. Nothing here writes, moves or deletes files.
import Cocoa
import AVFoundation
import ImageIO
import QuickLookThumbnailing
import UniformTypeIdentifiers
import CryptoKit

// MARK: - File kinds

private let extraVideo: Set<String> = ["mkv", "avi", "wmv", "flv", "webm", "3gp", "3g2", "mts", "m2ts",
                                       "mpg", "mpeg", "vob", "ogv"]

/// "photo", "video", or nil for anything else.
func driveKind(_ url: URL) -> String? {
    let ext = url.pathExtension.lowercased()
    if ext.isEmpty || ext == "ts" { return nil }  // .ts is far more often TypeScript than video
    if extraVideo.contains(ext) { return "video" }
    guard let type = UTType(filenameExtension: ext) else { return nil }
    if type.conforms(to: .image) { return "photo" }
    if type.conforms(to: .movie) { return "video" }
    return nil
}

func driveMime(_ url: URL) -> String {
    UTType(filenameExtension: url.pathExtension.lowercased())?.preferredMIMEType ?? "application/octet-stream"
}

// MARK: - Listed files

struct DriveFile {
    let url: URL
    let kind: String  // photo, video or other
}

/// Only files returned by the last listing can be read, opened or revealed.
final class DriveFiles {
    private var files: [Int: DriveFile] = [:]
    private var next = 1  // never reset, so a late request from an old listing cannot hit another file
    private let lock = NSLock()

    subscript(id: Int) -> DriveFile? {
        lock.lock(); defer { lock.unlock() }
        return files[id]
    }

    func replace(_ items: [DriveFile]) -> [Int] {
        lock.lock(); defer { lock.unlock() }
        files = [:]
        return items.map { item in
            let id = next
            next += 1
            files[id] = item
            return id
        }
    }
}

let driveFiles = DriveFiles()

// MARK: - Places and listing

private func volumeRoot(of dir: URL) -> (path: String, name: String) {
    let volumes = fm.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeNameKey], options: []) ?? []
    var best: (path: String, name: String) = ("/", "Macintosh HD")
    for volume in volumes {
        let base = volume.path
        let inside = base == "/" || dir.path == base || dir.path.hasPrefix(base + "/")
        if inside && base.count >= best.path.count {
            best = (base, (try? volume.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? volume.lastPathComponent)
        }
    }
    return best
}

func drivePlaces() -> [String: Any] {
    let keys: [URLResourceKey] = [.volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                                  .volumeIsInternalKey, .volumeIsLocalKey]
    let volumes = fm.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
    let drives = volumes.compactMap { url -> [String: Any]? in
        if url.path == "/" { return nil }  // the Mac's own disk is under "This Mac"
        let v = try? url.resourceValues(forKeys: Set(keys))
        return ["name": v?.volumeName ?? url.lastPathComponent, "path": url.path,
                "total": v?.volumeTotalCapacity ?? 0, "free": v?.volumeAvailableCapacity ?? 0,
                "external": !(v?.volumeIsInternal ?? false), "network": !(v?.volumeIsLocal ?? true)]
    }
    let home = fm.homeDirectoryForCurrentUser
    let spots: [(String, URL?)] = [
        ("Home", home),
        ("Pictures", fm.urls(for: .picturesDirectory, in: .userDomainMask).first),
        ("Movies", fm.urls(for: .moviesDirectory, in: .userDomainMask).first),
        ("Downloads", fm.urls(for: .downloadsDirectory, in: .userDomainMask).first),
        ("Desktop", fm.urls(for: .desktopDirectory, in: .userDomainMask).first),
        ("Documents", fm.urls(for: .documentDirectory, in: .userDomainMask).first),
        ("Music", fm.urls(for: .musicDirectory, in: .userDomainMask).first),
    ]
    let folders = spots.compactMap { name, url -> [String: Any]? in
        guard let url = url, fm.fileExists(atPath: url.path) else { return nil }
        return ["name": name, "path": url.path]
    }
    return ["drives": drives, "folders": folders]
}

func driveList(path: String, showHidden: Bool) throws -> [String: Any] {
    let dir = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
        throw Failure("This folder is not there any more. Is the drive still plugged in?")
    }
    let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .fileSizeKey,
                                  .contentModificationDateKey]
    let urls: [URL]
    do {
        urls = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys,
                                          options: showHidden ? [] : [.skipsHiddenFiles])
    } catch let error as NSError {
        let posix = (error.userInfo[NSUnderlyingErrorKey] as? NSError)?.code
        if error.code == NSFileReadNoPermissionError || posix == 1 || posix == 13 {
            throw Failure("macOS did not let Phone-O-Mac read this folder. Open System Settings, then "
                + "Privacy & Security, and allow Phone-O-Mac under Files and Folders (or Full Disk Access). "
                + "Then press Refresh.")
        }
        throw Failure(error.localizedDescription)
    }

    var folders: [[String: Any]] = []
    var pending: [(file: DriveFile, info: [String: Any])] = []
    for url in urls {
        let v = try? url.resourceValues(forKeys: Set(keys))
        var isDirectory = v?.isDirectory ?? false
        if v?.isSymbolicLink == true {
            var flag: ObjCBool = false
            isDirectory = fm.fileExists(atPath: url.path, isDirectory: &flag) && flag.boolValue
        }
        let date = Int((v?.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
        let name = url.lastPathComponent
        if isDirectory && v?.isPackage != true {
            folders.append(["name": name, "path": url.path, "date": date])
            continue
        }
        let kind = isDirectory ? "other" : (driveKind(url) ?? "other")
        pending.append((DriveFile(url: url, kind: kind),
                        ["name": name, "kind": kind, "size": v?.fileSize ?? 0, "date": date]))
    }
    let ids = driveFiles.replace(pending.map { $0.file })
    let files = zip(ids, pending).map { id, item -> [String: Any] in
        var info = item.info
        info["id"] = id
        return info
    }
    let root = volumeRoot(of: dir)
    return ["path": dir.path, "root": ["path": root.path, "name": root.name], "folders": folders, "files": files]
}

// MARK: - Thumbnails

private func imageThumbnail(_ url: URL) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                                    kCGImageSourceCreateThumbnailWithTransform: true,
                                    kCGImageSourceThumbnailMaxPixelSize: 360,
                                    kCGImageSourceShouldCacheImmediately: true]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
}

private func videoThumbnail(_ url: URL) -> CGImage? {
    let asset = AVURLAsset(url: url)
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 360, height: 360)
    generator.requestedTimeToleranceBefore = .positiveInfinity  // nearest keyframe is much faster
    generator.requestedTimeToleranceAfter = .positiveInfinity
    let seconds = CMTimeGetSeconds(asset.duration)
    let at = CMTime(seconds: seconds.isFinite && seconds > 2 ? 1 : 0, preferredTimescale: 600)
    return try? generator.copyCGImage(at: at, actualTime: nil)
}

private final class Box {
    private let lock = NSLock()
    private var stored: CGImage?
    var image: CGImage? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// Fallback for formats the two faster routes cannot read.
private func quickLookThumbnail(_ url: URL) -> CGImage? {
    let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 180, height: 180), scale: 2,
                                               representationTypes: .thumbnail)
    let box = Box()
    let done = DispatchSemaphore(value: 0)
    QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
        box.image = representation?.cgImage
        done.signal()
    }
    _ = done.wait(timeout: .now() + 15)
    return box.image
}

private func jpegData(_ image: CGImage) -> Data? {
    // JPEG has no transparency, so put transparent pictures on white instead of black.
    var flat = image
    if image.alphaInfo != .none && image.alphaInfo != .noneSkipFirst && image.alphaInfo != .noneSkipLast,
       let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                               bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) {
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(rect)
        context.draw(image, in: rect)
        if let drawn = context.makeImage() { flat = drawn }
    }
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(destination, flat,
                               [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
    return CGImageDestinationFinalize(destination) ? data as Data : nil
}

func driveThumbnail(_ file: DriveFile) -> Data? {
    let attributes = try? fm.attributesOfItem(atPath: file.url.path)
    let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    let mtime = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
    let key = SHA256.hash(data: Data("\(file.url.path)|\(size)|\(mtime)".utf8))
        .prefix(12).map { String(format: "%02x", $0) }.joined()
    let folder = cacheDir.appendingPathComponent("drive")
    let cached = folder.appendingPathComponent(key + ".jpg")
    if let data = try? Data(contentsOf: cached) { return data }

    var image = file.kind == "video" ? videoThumbnail(file.url) : imageThumbnail(file.url)
    if image == nil { image = quickLookThumbnail(file.url) }
    guard let picture = image, let data = jpegData(picture) else { return nil }
    try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
    try? data.write(to: cached)
    return data
}

// MARK: - Serving files to the viewer

private let chunk: Int64 = 4 << 20

/// Answers the viewer's request for a file. A Range request gets at most 4 MB, which is what lets a
/// video start quickly and seek anywhere without loading the whole file.
func driveRead(_ file: URL, range header: String?) -> (status: Int, headers: [String: String], body: Data)? {
    guard let total = ((try? fm.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value,
          let handle = try? FileHandle(forReadingFrom: file) else { return nil }
    defer { try? handle.close() }
    var headers = ["Content-Type": driveMime(file), "Accept-Ranges": "bytes"]

    guard let header = header, header.hasPrefix("bytes=") else {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        headers["Content-Length"] = String(data.count)
        return (200, headers, data)
    }
    let spec = header.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
    let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
    var start: Int64 = -1, end: Int64 = total - 1
    if bounds.count == 2, let first = Int64(bounds[0]) {
        start = first
        if let last = Int64(bounds[1]) { end = last }
    } else if bounds.count == 2, bounds[0].isEmpty, let count = Int64(bounds[1]) {
        start = max(0, total - count)
    }
    end = min(end, total - 1, start + chunk - 1)
    guard start >= 0, start < total, start <= end else {
        headers["Content-Range"] = "bytes */\(total)"
        headers["Content-Length"] = "0"
        return (416, headers, Data())
    }
    guard (try? handle.seek(toOffset: UInt64(start))) != nil,
          let data = try? handle.read(upToCount: Int(end - start + 1)) else { return nil }
    headers["Content-Range"] = "bytes \(start)-\(start + Int64(data.count) - 1)/\(total)"
    headers["Content-Length"] = String(data.count)
    return (206, headers, data)
}
