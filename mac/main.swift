// Phone-O-Mac: native macOS app. The UI is index.html in a WKWebView; this file does
// everything else by driving adb. No local web server, no open ports.
import AVFoundation
import Cocoa
import WebKit

let fm = FileManager.default
let env = ProcessInfo.processInfo.environment
let supportDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Phone-O-Mac")
let cacheDir = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("phone-o-mac")
let platformToolsURL = env["POM_PLATFORM_TOOLS_URL"]
    ?? "https://dl.google.com/android/repository/platform-tools-latest-darwin.zip"
let termsURL = "https://developer.android.com/studio/releases/platform-tools"

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// MARK: - Processes

@discardableResult
func run(_ tool: String, _ args: [String], timeout: TimeInterval = 60) -> (code: Int32, out: Data, err: Data) {
    let process = Process()
    let outPipe = Pipe(), errPipe = Pipe()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = args
    process.standardOutput = outPipe
    process.standardError = errPipe
    do { try process.run() } catch { return (-1, Data(), Data("\(error.localizedDescription)".utf8)) }

    let killer = DispatchWorkItem { process.terminate() }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
    var err = Data()
    let group = DispatchGroup()
    DispatchQueue.global().async(group: group) { err = errPipe.fileHandleForReading.readDataToEndOfFile() }
    let out = outPipe.fileHandleForReading.readDataToEndOfFile()
    group.wait()
    process.waitUntilExit()
    killer.cancel()
    return (process.terminationStatus, out, err)
}

func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }
func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

// MARK: - adb

func findADB() -> String? {
    if env["POM_NO_ADB"] != nil && !fm.isExecutableFile(atPath: installedADB) { return nil }
    if let override = env["POM_ADB"] { return override }
    let home = fm.homeDirectoryForCurrentUser.path
    return [installedADB, home + "/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
        .first { fm.isExecutableFile(atPath: $0) }
}

var installedADB: String { supportDir.appendingPathComponent("platform-tools/adb").path }

var serverStarted = false
let serverLock = NSLock()

/// The adb daemon must not inherit our pipes, or reading them never ends.
func startServer(_ path: String) {
    serverLock.lock(); defer { serverLock.unlock() }
    if serverStarted { return }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = ["start-server"]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run(); process.waitUntilExit(); serverStarted = true } catch {}
}

@discardableResult
func adb(_ args: [String], timeout: TimeInterval = 60) -> (code: Int32, out: Data, err: Data) {
    guard let path = findADB() else { return (-1, Data(), Data("adb is not installed".utf8)) }
    startServer(path)
    // -d: only the USB device, so a running emulator is ignored.
    return run(path, ["-d"] + args, timeout: timeout)
}

/// Downloads Google's platform-tools and checks Google's signature before using it.
func installADB() throws {
    guard let url = URL(string: platformToolsURL) else { throw Failure("Bad download address") }
    let work = fm.temporaryDirectory.appendingPathComponent("phoneomac-" + UUID().uuidString)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: work) }

    let zip = work.appendingPathComponent("platform-tools.zip")
    try Data(contentsOf: url).write(to: zip)
    guard run("/usr/bin/ditto", ["-x", "-k", zip.path, work.path], timeout: 120).code == 0 else {
        throw Failure("Could not unpack the download")
    }
    let unpacked = work.appendingPathComponent("platform-tools")
    let requirement = "=anchor apple generic and certificate leaf[subject.OU] = \"EQHXZ8M8AV\""
    guard run("/usr/bin/codesign", ["--verify", "-R", requirement,
                                    unpacked.appendingPathComponent("adb").path]).code == 0 else {
        throw Failure("The downloaded adb is not signed by Google, so it was not installed")
    }
    try fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
    let destination = supportDir.appendingPathComponent("platform-tools")
    try? fm.removeItem(at: destination)
    try fm.moveItem(at: unpacked, to: destination)
}

// MARK: - Phone

func usbSpeedMbps() -> Int? {
    let out = text(run("/usr/sbin/ioreg", ["-p", "IOUSB", "-l", "-w0"], timeout: 5).out)
    for block in out.components(separatedBy: "+-o ") where block.uppercased().contains("SAMSUNG") {
        if let range = block.range(of: #""UsbLinkSpeed" = \d+"#, options: .regularExpression),
           let bits = Int(block[range].split(separator: " ").last!) {
            return bits / 1_000_000
        }
    }
    return nil
}

func status() -> [String: Any] {
    guard findADB() != nil else { return ["state": "noadb"] }
    let r = adb(["get-state"], timeout: 10)
    var state = "none"
    if r.code == 0 && text(r.out).contains("device") { state = "ready" }
    else if text(r.out + r.err).contains("unauthorized") { state = "unauthorized" }
    var result: [String: Any] = ["state": state]
    if let speed = usbSpeedMbps() { result["usbMbps"] = speed }
    return result
}

struct Media {
    let id: Int
    let path: String
    let size: Int
    let mtime: Int
    let date: Int
    let video: Bool
    var handle: UInt32? = nil  // set in easy mode
    var name: String { String(path.split(separator: "/").last ?? "") }
    var relative: String {
        path.replacingOccurrences(of: #"^/storage/(emulated/\d+|[^/]+)/"#, with: "", options: .regularExpression)
    }
    var folder: String {
        let parts = relative.split(separator: "/").dropLast()
        return parts.isEmpty ? "(top level)" : parts.joined(separator: "/")
    }
}

/// Only files found by the last scan can be read or copied.
final class Library {
    private var files: [Int: Media] = [:]
    private let lock = NSLock()

    subscript(id: Int) -> Media? {
        lock.lock(); defer { lock.unlock() }
        return files[id]
    }

    /// Lists every photo and video with one query against Android's media index.
    func scan() throws -> [Media] {
        let query = "content query --uri content://media/external/file "
            + "--projection _id:_size:date_modified:media_type:datetaken:_data "
            + "--where " + quoted("media_type IN (1,3)")
        let r = adb(["shell", query], timeout: 180)
        let out = text(r.out)
        if r.code != 0 || (!out.hasPrefix("Row:") && !out.contains("No result")) {
            let message = text(r.err).isEmpty ? out : text(r.err)
            throw Failure(String(message.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500)))
        }
        let row = try NSRegularExpression(pattern:
            #"^Row: \d+ _id=(\d+), _size=(\d+|NULL), date_modified=(\d+|NULL), media_type=(\d+), datetaken=(\d+|NULL), _data=(.*)$"#)
        var found: [Int: Media] = [:]
        for line in out.split(whereSeparator: \.isNewline) {
            let s = String(line) as NSString
            guard let m = row.firstMatch(in: s as String, range: NSRange(location: 0, length: s.length)) else { continue }
            let g = (1...6).map { s.substring(with: m.range(at: $0)) }
            guard let id = Int(g[0]), let size = Int(g[1]), size > 0 else { continue }
            let mtime = Int(g[2]) ?? 0
            let taken = Int(g[4]) ?? 0
            found[id] = Media(id: id, path: g[5], size: size, mtime: mtime,
                              date: taken > 0 ? taken : mtime * 1000, video: g[3] == "3")
        }
        replace(found)
        return Array(found.values)
    }

    func replace(_ found: [Int: Media]) {
        lock.lock(); files = found; lock.unlock()
    }
}

let library = Library()

// MARK: - Mode

/// "fast" uses adb (USB debugging). "easy" uses file transfer, MTP (no setup).
var mode: String {
    get { UserDefaults.standard.string(forKey: "mode") ?? (findADB() != nil ? "fast" : "easy") }
    set { UserDefaults.standard.set(newValue, forKey: "mode") }
}

func phoneStatus() -> [String: Any] {
    var result: [String: Any]
    if mode == "fast" {
        result = status()
    } else {
        result = MTP.shared.status()
        if let speed = usbSpeedMbps() { result["usbMbps"] = speed }
    }
    result["mode"] = mode
    return result
}

// MARK: - Destination

func parseDest(_ raw: String?) throws -> URL {
    let value = (raw ?? "").isEmpty ? "~/Pictures/Phone-O-Mac" : raw!
    let path = (value as NSString).expandingTildeInPath
    guard path.hasPrefix("/") else { throw Failure("Destination must be a full path, such as ~/Pictures/Phone-O-Mac") }
    return URL(fileURLWithPath: path, isDirectory: true)
}

func fileSize(_ url: URL) -> Int? {
    (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int
}

/// Returns where a file should go. A different file is never overwritten.
func resolveTarget(_ dest: URL, _ media: Media) -> (url: URL, exists: Bool) {
    var base = dest
    for part in media.relative.split(separator: "/") where part != "." && part != ".." {
        base.appendPathComponent(String(part))
    }
    let ext = base.pathExtension
    let stem = base.deletingPathExtension().lastPathComponent
    var candidate = base
    var n = 1
    while fm.fileExists(atPath: candidate.path) {
        if fileSize(candidate) == media.size { return (candidate, true) }
        n += 1
        candidate = base.deletingLastPathComponent()
            .appendingPathComponent("\(stem) (\(n))" + (ext.isEmpty ? "" : "." + ext))
    }
    return (candidate, false)
}

// MARK: - Thumbnails

func isImage(_ data: Data) -> Bool {
    data.starts(with: [0xFF, 0xD8]) || data.starts(with: [0x89, 0x50, 0x4E, 0x47])
}

func thumbnail(_ media: Media) -> Data? {
    let key = media.handle == nil ? "\(media.id)" : "mtp-" + media.name
    let cached = cacheDir.appendingPathComponent("\(key)-\(media.size)-\(media.mtime).jpg")
    if let data = try? Data(contentsOf: cached) { return data }
    if media.handle != nil {
        guard let data = MTP.shared.thumbnail(media) else { return nil }
        try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try? data.write(to: cached)
        return data
    }
    // Android keeps the thumbnails its gallery has already made, which is the fast path.
    let ready = ["DCIM", "Pictures", "Movies"].map { "/sdcard/\($0)/.thumbnails/\(media.id).jpg" }
    var data = adb(["exec-out", "cat \(ready.joined(separator: " ")) 2>/dev/null"], timeout: 30).out
    if !isImage(data) {
        let kind = media.video ? "video" : "images"
        data = adb(["exec-out", "content read --uri content://media/external/\(kind)/media/\(media.id)/thumbnail"],
                   timeout: 30).out
    }
    if !isImage(data) { return nil }
    try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    try? data.write(to: cached)
    return data
}

// MARK: - Copying

final class CopyJob {
    private let lock = NSLock()
    private var state: [String: Any] = ["running": false]
    private var process: Process?
    var isCancelled: Bool { read { cancelled } }
    private var part: URL?
    private var cancelled = false

    var running: Bool { read { state["running"] as? Bool ?? false } }

    private func read<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    private func add(_ key: String, _ amount: Int) {
        read { state[key] = (state[key] as? Int ?? 0) + amount }
    }

    func start(_ items: [Media], dest: URL) throws {
        try read { () -> Result<Void, Error> in
            if state["running"] as? Bool == true { return .failure(Failure("A copy is already running")) }
            cancelled = false
            state = ["running": true, "total": items.count, "totalBytes": items.reduce(0) { $0 + $1.size },
                     "copied": 0, "skipped": 0, "doneBytes": 0, "movedBytes": 0, "current": "",
                     "errors": [String](), "copiedIds": [Int](), "started": Date().timeIntervalSince1970,
                     "cancelled": false]
            return .success(())
        }.get()
        DispatchQueue.global(qos: .userInitiated).async { self.copy(items, dest) }
    }

    private func copy(_ items: [Media], _ dest: URL) {
        for media in items {
            if read({ cancelled }) { break }
            read { state["current"] = media.name }
            do {
                let target = resolveTarget(dest, media)
                if target.exists {
                    add("skipped", 1)
                } else {
                    try pull(media, to: target.url)
                    add("copied", 1)
                    add("movedBytes", media.size)
                }
                read { state["copiedIds"] = (state["copiedIds"] as! [Int]) + [media.id] }
            } catch {  // one bad file must not stop the rest
                if read({ cancelled }) { break }
                var errors = ["\(media.name): \(error.localizedDescription)"]
                let lost = phoneStatus()["state"] as? String != "ready"
                if lost { errors.append("Phone disconnected. Reconnect and press Copy again.") }
                read { state["errors"] = (state["errors"] as! [String]) + errors }
                if lost { break }
            }
            add("doneBytes", media.size)
        }
        read {
            state["cancelled"] = cancelled
            state["finished"] = Date().timeIntervalSince1970
            state["current"] = ""
            state["running"] = false
        }
    }

    private func pullOverMTP(_ media: Media, to target: URL) throws {
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partial = target.appendingPathExtension("part")
        defer {
            read { self.part = nil }
            try? fm.removeItem(at: partial)
        }
        read { self.part = partial }
        try MTP.shared.download(media, to: partial) { self.isCancelled }
        if media.mtime > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(media.mtime))
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: partial.path)
        }
        try fm.moveItem(at: partial, to: target)
    }

    private func pull(_ media: Media, to target: URL) throws {
        if media.handle != nil { return try pullOverMTP(media, to: target) }
        guard let tool = findADB() else { throw Failure("adb is not installed") }
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partial = target.appendingPathExtension("part")
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["-d", "pull", "-a", media.path, partial.path]
        process.standardOutput = pipe
        process.standardError = pipe
        defer {
            read { self.process = nil; self.part = nil }
            try? fm.removeItem(at: partial)
        }
        try read { () -> Result<Void, Error> in
            if cancelled { return .failure(Failure("cancelled")) }
            self.process = process
            self.part = partial
            return Result { try process.run() }
        }.get()
        let output = text(pipe.fileHandleForReading.readDataToEndOfFile())
        process.waitUntilExit()
        guard process.terminationStatus == 0, let got = fileSize(partial) else {
            throw Failure(String(output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300)))
        }
        if got != media.size {  // the media index can be stale, so check the real file
            let real = text(adb(["shell", "stat -c %s \(quoted(media.path))"]).out)
            if real.trimmingCharacters(in: .whitespacesAndNewlines) != String(got) {
                throw Failure("size mismatch, copy discarded")
            }
        }
        if media.mtime > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(media.mtime))
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: partial.path)
        }
        try fm.moveItem(at: partial, to: target)
    }

    func stop() {
        read {
            cancelled = true
            if let process = process, process.isRunning { process.terminate() }
            if process == nil, let part = part { try? fm.removeItem(at: part) }
        }
    }

    func progress() -> [String: Any] {
        var snapshot = read { state }
        let partial = read { part }.flatMap(fileSize) ?? 0
        if let started = snapshot["started"] as? Double {
            let finished = snapshot["finished"] as? Double ?? Date().timeIntervalSince1970
            let elapsed = max(finished - started, 0.001)
            snapshot["doneBytes"] = (snapshot["doneBytes"] as! Int) + partial
            snapshot["bytesPerSec"] = Double((snapshot["movedBytes"] as! Int) + partial) / elapsed
            snapshot["elapsed"] = elapsed
        }
        return snapshot
    }
}

let job = CopyJob()
var scanned = 0  // files found so far by the running scan (main thread)

// MARK: - API used by the page

func handle(path: String, body: [String: Any]) throws -> Any {
    let url = URLComponents(string: "app://local" + path)
    switch url?.path {
    case "/api/status":
        return phoneStatus()
    case "/api/mode":
        if job.running { throw Failure("Wait for the copy to finish before switching") }
        mode = body["mode"] as? String == "easy" ? "easy" : "fast"
        MTP.shared.close()
        library.replace([:])
        return ["mode": mode]
    case "/api/files":
        let dest = try parseDest(url?.queryItems?.first { $0.name == "dest" }?.value)
        let started = Date()
        var items: [Media]
        if mode == "fast" {
            items = try library.scan()
        } else {
            DispatchQueue.main.sync { scanned = 0 }
            items = try MTP.shared.files { count in DispatchQueue.main.async { scanned = count } }
            library.replace(Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }))
        }
        let files = items.sorted { $0.date > $1.date }.map { m -> [String: Any] in
            ["id": m.id, "name": m.name, "folder": m.folder, "size": m.size, "date": m.date,
             "video": m.video, "done": resolveTarget(dest, m).exists]
        }
        return ["files": files, "seconds": Date().timeIntervalSince(started)]
    case "/api/scanned":
        return DispatchQueue.main.sync { ["found": scanned] }
    case "/api/progress":
        return job.progress()
    case "/api/copy":
        let items = (body["ids"] as? [Int] ?? []).compactMap { library[$0] }
        if items.isEmpty { throw Failure("Nothing selected. Press Rescan and try again.") }
        let dest = try parseDest(body["dest"] as? String)
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        let needed = items.filter { !resolveTarget(dest, $0).exists }.reduce(0) { $0 + $1.size }
        let free = (try? fm.attributesOfFileSystem(forPath: dest.path))?[.systemFreeSize] as? Int
        if let free = free, needed > free { throw Failure("Not enough free space for this selection") }
        try job.start(items, dest: dest)
        return ["ok": true]
    case "/api/cancel":
        job.stop()
        return ["ok": true]
    case "/api/reveal":
        let dest = try parseDest(body["dest"] as? String)
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        DispatchQueue.main.async { NSWorkspace.shared.open(dest) }
        return ["ok": true]
    case "/api/drive/places":
        return drivePlaces()
    case "/api/drive/list":
        let query = url?.queryItems
        return try driveList(path: query?.first { $0.name == "path" }?.value ?? "",
                             showHidden: query?.first { $0.name == "hidden" }?.value == "1")
    case "/api/drive/open":  // a photo or video, in the app the Mac uses for it
        guard let file = (body["id"] as? Int).flatMap({ driveFiles[$0] }), file.kind != "other" else {
            throw Failure("That file is no longer listed. Press Refresh.")
        }
        DispatchQueue.main.async { NSWorkspace.shared.open(file.url) }
        return ["ok": true]
    case "/api/drive/reveal":  // shows a file or folder in Finder, never opens it
        if let file = (body["id"] as? Int).flatMap({ driveFiles[$0] }) {
            DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
            return ["ok": true]
        }
        let folder = URL(fileURLWithPath: body["path"] as? String ?? "", isDirectory: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            throw Failure("That folder is no longer there.")
        }
        DispatchQueue.main.async { NSWorkspace.shared.open(folder) }
        return ["ok": true]
    case "/api/drive/settings":  // opens the macOS page where Files and Folders access is granted
        DispatchQueue.main.async {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
                NSWorkspace.shared.open(url)
            }
        }
        return ["ok": true]
    case "/api/fullscreen":  // the viewer asks for the window to go full screen, or back
        let want = body["on"] as? Bool ?? false
        DispatchQueue.main.async {
            if want != delegate.isFullScreen { delegate.window.toggleFullScreen(nil) }
        }
        return ["ok": true]
    case "/api/player/load":  // plays a video from a drive with the native player; ok=false means use the page's own
        guard let file = (body["id"] as? Int).flatMap({ driveFiles[$0] }), file.kind == "video" else {
            throw Failure("That file is no longer listed. Press Refresh.")
        }
        let asset = AVURLAsset(url: file.url)
        let loaded = DispatchSemaphore(value: 0)
        asset.loadValuesAsynchronously(forKeys: ["playable", "tracks"]) { loaded.signal() }
        _ = loaded.wait(timeout: .now() + 15)
        guard asset.isPlayable, !asset.tracks(withMediaType: .video).isEmpty else { return ["ok": false] }
        var accepted = false
        DispatchQueue.main.sync {
            accepted = delegate.player.load(asset, seq: body["seq"] as? Int ?? 0,
                                            volume: body["volume"] as? Double ?? 1, muted: body["muted"] as? Bool ?? false)
        }
        return ["ok": true, "current": accepted]
    case "/api/player/stop":
        DispatchQueue.main.sync { delegate.player.stop(seq: body["seq"] as? Int ?? 0) }
        return ["ok": true]
    case "/api/player/cmd":
        let name = body["cmd"] as? String ?? "", value = body["value"] as? Double ?? 0
        DispatchQueue.main.async { delegate.player.command(name, value) }
        return ["ok": true]
    case "/api/player/state":
        var out: [String: Any] = [:]
        DispatchQueue.main.sync { out = delegate.player.state() }
        return out
    case "/api/player/place":
        let x = body["x"] as? Double ?? 0, y = body["y"] as? Double ?? 0
        let w = body["w"] as? Double ?? 1, h = body["h"] as? Double ?? 1
        DispatchQueue.main.async {
            if let bounds = delegate.window.contentView?.bounds { delegate.player.place(x: x, y: y, w: w, h: h, in: bounds) }
        }
        return ["ok": true]
    case "/api/terms":
        DispatchQueue.main.async { NSWorkspace.shared.open(URL(string: termsURL)!) }
        return ["ok": true]
    case "/api/install-adb":
        try installADB()
        return ["ok": true]
    default:
        throw Failure("not found")
    }
}

// MARK: - Window

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate, WKScriptMessageHandlerWithReply,
                 WKURLSchemeHandler, WKNavigationDelegate {
    var window: NSWindow!
    var web: WKWebView!
    let player = NativePlayer()
    let thumbQueue = OperationQueue()
    var liveTasks = Set<ObjectIdentifier>()

    // MARK: Zoom (Cmd +, Cmd -, Cmd 0). Remembered between launches.
    static let zoomSteps: [Double] = [0.6, 0.7, 0.8, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0]

    func setZoom(_ value: Double, announce: Bool = true) {
        let z = min(max(value, App.zoomSteps.first!), App.zoomSteps.last!)
        web.pageZoom = CGFloat(z)
        UserDefaults.standard.set(z, forKey: "zoom")
        if announce {
            web.evaluateJavaScript("window.showZoom && window.showZoom(\(Int((z * 100).rounded())))", completionHandler: nil)
        }
    }
    @objc func zoomIn(_ sender: Any?) {
        let z = web.pageZoom
        setZoom(App.zoomSteps.first { Double($0) > Double(z) + 0.001 } ?? App.zoomSteps.last!)
    }
    @objc func zoomOut(_ sender: Any?) {
        let z = web.pageZoom
        setZoom(App.zoomSteps.last { Double($0) < Double(z) - 0.001 } ?? App.zoomSteps.first!)
    }
    @objc func zoomReset(_ sender: Any?) { setZoom(1.0) }

    // MARK: Full screen (used by the photo and video viewer)
    var isFullScreen: Bool { window.styleMask.contains(.fullScreen) }
    func windowDidResize(_ notification: Notification) {
        if let bounds = window.contentView?.bounds { player.layout(in: bounds) }
    }
    func windowDidEnterFullScreen(_ notification: Notification) {
        web.evaluateJavaScript("window.nativeFull && window.nativeFull(true)", completionHandler: nil)
    }
    func windowDidExitFullScreen(_ notification: Notification) {
        web.evaluateJavaScript("window.nativeFull && window.nativeFull(false)", completionHandler: nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        thumbQueue.maxConcurrentOperationCount = 4
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(self, forURLScheme: "app")
        config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "api")
        config.mediaTypesRequiringUserActionForPlayback = []
        if #available(macOS 12.3, *) { config.preferences.isElementFullscreenEnabled = true }
        web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")  // lets a playing video show through the page
        let container = NSView()
        player.view.frame = container.bounds
        container.addSubview(player.view)
        web.frame = container.bounds
        web.autoresizingMask = [.width, .height]
        container.addSubview(web)
        let saved = UserDefaults.standard.double(forKey: "zoom")
        if saved > 0 { setZoom(saved, announce: false) }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                    .subtracting([.shift, .numericPad, .function]) == .command else { return event }
            switch event.charactersIgnoringModifiers {
            case "=", "+": self.zoomIn(nil); return nil
            case "-", "_": self.zoomOut(nil); return nil
            case "0": self.zoomReset(nil); return nil
            default: return event
            }
        }

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 750),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.backgroundColor = NSColor(calibratedWhite: 0.05, alpha: 1)  // what shows around a playing video
        window.title = "Phone-O-Mac"
        window.contentView = container
        window.contentMinSize = NSSize(width: 700, height: 450)
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("main")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        web.load(URLRequest(url: URL(string: "app://local/")!))
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url?.scheme == "app" ? .allow : .cancel)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        let request = message.body as? [String: Any] ?? [:]
        let path = request["path"] as? String ?? ""
        let body = request["body"] as? [String: Any] ?? [:]
        if path == "/api/choose" {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.beginSheetModal(for: window) { answer in
                let chosen = answer == .OK ? (panel.url!.path as NSString).abbreviatingWithTildeInPath : ""
                replyHandler(["dest": chosen], nil)
            }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try handle(path: path, body: body) }
            DispatchQueue.main.async {
                switch result {
                case .success(let value): replyHandler(value, nil)
                case .failure(let error): replyHandler(nil, error.localizedDescription)
                }
            }
        }
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let key = ObjectIdentifier(task)
        liveTasks.insert(key)
        let url = task.request.url!
        // WebKit raises an exception if a stopped task gets a reply.
        func reply(_ data: Data?, _ type: String) {
            guard liveTasks.remove(key) != nil else { return }
            let response = HTTPURLResponse(url: url, statusCode: data == nil ? 404 : 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": type])!
            task.didReceive(response)
            task.didReceive(data ?? Data())
            task.didFinish()
        }
        func id() -> Int? {
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "id" }?.value.flatMap { Int($0) }
        }
        if url.path == "/dthumb" {
            let file = id().flatMap { driveFiles[$0] }
            thumbQueue.addOperation {
                let data = file.flatMap(driveThumbnail)
                DispatchQueue.main.async { reply(data, "image/jpeg") }
            }
        } else if url.path == "/dfile" {
            let file = id().flatMap { driveFiles[$0] }
            let range = task.request.value(forHTTPHeaderField: "Range")
            DispatchQueue.global(qos: .userInitiated).async {
                let answer = file.flatMap { driveRead($0.url, range: range) }
                DispatchQueue.main.async {
                    guard self.liveTasks.remove(key) != nil else { return }
                    let response = HTTPURLResponse(url: url, statusCode: answer?.status ?? 404, httpVersion: "HTTP/1.1",
                                                   headerFields: answer?.headers ?? ["Content-Type": "text/plain"])!
                    task.didReceive(response)
                    task.didReceive(answer?.body ?? Data())
                    task.didFinish()
                }
            }
        } else if url.path == "/thumb" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            let media = items?.first { $0.name == "id" }?.value.flatMap { Int($0) }.flatMap { library[$0] }
            thumbQueue.addOperation {
                let data = media.flatMap(thumbnail)
                DispatchQueue.main.async { reply(data, "image/jpeg") }
            }
        } else {
            let page = Bundle.main.url(forResource: "index", withExtension: "html")
                .flatMap { try? String(contentsOf: $0, encoding: .utf8) }?
                .replacingOccurrences(of: "__DEST__", with: "~/Pictures/Phone-O-Mac")
            reply(page.map { Data($0.utf8) }, "text/html; charset=utf-8")
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        liveTasks.remove(ObjectIdentifier(task))
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.terminate(nil)
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        MTP.shared.close()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard job.running else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "A copy is still running"
        alert.informativeText = "Files already copied are kept. You can copy the rest next time."
        alert.addButton(withTitle: "Keep Copying")
        alert.addButton(withTitle: "Quit")
        if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        job.stop()
        // Give the worker a moment to remove its unfinished file.
        let deadline = Date().addingTimeInterval(3)
        while job.running && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        return .terminateNow
    }
}

func buildMenu() -> NSMenu {
    let main = NSMenu()
    func submenu(_ title: String, _ items: [(String, Selector, String)]) {
        let menu = NSMenu(title: title)
        for (name, action, key) in items { menu.addItem(withTitle: name, action: action, keyEquivalent: key) }
        let item = NSMenuItem()
        item.submenu = menu
        main.addItem(item)
    }
    submenu("Phone-O-Mac", [("Hide Phone-O-Mac", #selector(NSApplication.hide(_:)), "h"),
                         ("Quit Phone-O-Mac", #selector(NSApplication.terminate(_:)), "q")])
    submenu("Edit", [("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
                     ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")])
    submenu("View", [("Actual Size", #selector(App.zoomReset(_:)), "0"),
                     ("Zoom In", #selector(App.zoomIn(_:)), "+"),
                     ("Zoom Out", #selector(App.zoomOut(_:)), "-")])
    submenu("Window", [("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")])
    return main
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.mainMenu = buildMenu()
app.setActivationPolicy(.regular)
app.run()
