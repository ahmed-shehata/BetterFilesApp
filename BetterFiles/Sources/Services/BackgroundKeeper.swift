import AVFoundation
import Foundation

/// Keeps the app running off screen during server transfers by playing silence,
/// which iOS allows for as long as the audio plays. It mixes with other audio, so
/// music carries on. Can be turned off in Settings; transfers then rely on the
/// background time iOS gives, which it can take back at any moment.
@MainActor
final class BackgroundKeeper {
    static let key = "keepsRunningInBackground"
    static var isEnabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
    /// The gallery plays through the same audio session, so it's left alone while open.
    static var isGalleryOpen = false
    /// Whether the audio session is in use, so the gallery mustn't silence other apps.
    private(set) static var isPlaying = false

    /// Wanted, and really playing.
    private(set) var isRunning = false { didSet { Self.isPlaying = isRunning } }
    /// Something else took over the audio, e.g. a phone call, or it's back.
    var onChange: ((Bool) -> Void)?

    private var player: AVAudioPlayer?
    private var watch: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    /// Starts, or starts again after an interruption. False if iOS refuses.
    func start() -> Bool {
        if watch != nil, isRunning, player?.isPlaying == true { return true }
        isRunning = play()
        guard isRunning else {
            if watch == nil { stop() }
            return false
        }
        watchOver()
        return true
    }

    func stop() {
        guard watch != nil || player != nil else { return }
        watch?.cancel()
        watch = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        player?.stop()
        player = nil
        isRunning = false
        Self.releaseAudio()
    }

    /// Once neither the silence nor the gallery needs it.
    static func releaseAudio() {
        guard !isGalleryOpen, !isPlaying else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func play() -> Bool {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, options: .mixWithOthers)
            try session.setActive(true)
            let player = try self.player ?? AVAudioPlayer(data: Self.silence)
            player.numberOfLoops = -1
            self.player = player
            if player.play() { return true }
            note("Silent audio didn't start")
        } catch {
            note("iOS refused silent audio: \((error as NSError).domain) \((error as NSError).code)")
        }
        player = nil
        return false
    }

    /// Only the first failure: it's tried again every few seconds.
    private func note(_ text: String) {
        if watch == nil || isRunning { TransferLog.add(text) }
    }

    private func watchOver() {
        guard watch == nil else { return }
        let center = NotificationCenter.default
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let isReset = note.name == AVAudioSession.mediaServicesWereResetNotification
                MainActor.assumeIsolated {
                    if isReset { self?.player = nil }
                    self?.check()
                }
            })
        }
        watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                self?.check()
            }
        }
    }

    private func check() {
        guard watch != nil, player?.isPlaying != true || !isRunning else { return }
        let was = isRunning
        let now = play()
        guard now != was else { return }
        isRunning = now
        TransferLog.add(now ? "Silent audio is back" : "Silent audio was interrupted")
        onChange?(now)
    }

    /// One second of silence as a WAV file.
    private static let silence: Data = {
        let rate: UInt32 = 8000
        var data = Data()
        func add(_ text: String) { data.append(contentsOf: text.utf8) }
        func add<T: FixedWidthInteger>(_ number: T) { withUnsafeBytes(of: number.littleEndian) { data.append(contentsOf: $0) } }
        add("RIFF"); add(36 + rate * 2); add("WAVEfmt ")
        add(UInt32(16)); add(UInt16(1)); add(UInt16(1)); add(rate); add(rate * 2); add(UInt16(2)); add(UInt16(16))
        add("data"); add(rate * 2)
        data.append(Data(count: Int(rate) * 2))
        return data
    }()
}
