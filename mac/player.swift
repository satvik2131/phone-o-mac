import AVKit
import Cocoa

/// Plays a video with Apple's own player. WebKit shows iPhone HDR clips too dark; this shows
/// them like QuickTime and Photos do. The page draws its buttons on top of this view.
final class NativePlayer {
    let view = AVPlayerView()
    private var player: AVPlayer?
    private var item: AVPlayerItem?
    private var endObserver: NSObjectProtocol?
    private(set) var ended = false
    private var area = NSRect(x: 0, y: 0, width: 1, height: 1)  // as fractions of the window
    private var latest = 0  // newest request from the page; older ones are dropped

    init() {
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        view.isHidden = true
    }

    /// Main thread. Returns false if a newer request has already replaced this one.
    func load(_ asset: AVAsset, seq: Int, volume: Double, muted: Bool) -> Bool {
        guard seq >= latest else { return false }
        latest = seq
        stopPlayback()
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.volume = Float(volume)
        player.isMuted = muted
        self.item = item
        self.player = player
        ended = false
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in self?.ended = true }
        view.player = player
        view.isHidden = false
        player.play()
        return true
    }

    func stop(seq: Int) {
        guard seq >= latest else { return }
        latest = seq
        stopPlayback()
        view.isHidden = true
    }

    private func stopPlayback() {
        player?.pause()
        view.player = nil
        player = nil
        item = nil
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        endObserver = nil
    }

    func command(_ name: String, _ value: Double) {
        guard let player = player else { return }
        switch name {
        case "play":
            if ended { player.seek(to: .zero); ended = false }
            player.play()
        case "pause": player.pause()
        case "seek":
            ended = false
            // exact, so a clip with few keyframes does not jump back to its start
            player.seek(to: CMTime(seconds: value, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        case "volume": player.volume = Float(value)
        case "mute": player.isMuted = value > 0
        default: break
        }
    }

    func state() -> [String: Any] {
        guard let player = player, let item = item else { return ["open": false] }
        let duration = item.duration.seconds
        let t = player.currentTime().seconds
        return ["open": true,
                "t": t.isFinite ? t : 0,
                "d": duration.isFinite ? duration : 0,
                "paused": player.timeControlStatus == .paused,
                "ended": ended,
                "failed": item.status == .failed,
                "volume": Double(player.volume),
                "muted": player.isMuted]
    }

    /// x, y, w, h are fractions of the window's content (y counted from the top, like the page).
    func place(x: Double, y: Double, w: Double, h: Double, in bounds: NSRect) {
        area = NSRect(x: x, y: y, width: w, height: h)
        layout(in: bounds)
    }

    func layout(in bounds: NSRect) {
        view.frame = NSRect(x: bounds.width * area.minX,
                            y: bounds.height * (1 - area.minY - area.height),
                            width: bounds.width * area.width,
                            height: bounds.height * area.height)
    }
}
