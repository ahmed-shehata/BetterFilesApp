import AVFoundation
import CoreLocation
import Foundation
import UIKit

/// How server transfers keep the app running off screen. Without one, they rely
/// on the background time iOS gives, which it can take back at any moment.
enum KeepRunningMethod: String, CaseIterable, Identifiable {
    case audio, location, off

    static let key = "keepRunningMethod"
    static var current: KeepRunningMethod {
        if let saved = UserDefaults.standard.string(forKey: key).flatMap(KeepRunningMethod.init) { return saved }
        // Before there was a choice, this was a switch.
        return UserDefaults.standard.object(forKey: "keepsRunningInBackground") as? Bool == false ? .off : .audio
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .audio: "Silent Audio"
        case .location: "Location"
        case .off: "Off"
        }
    }

    var detail: String {
        switch self {
        case .audio: "The Live Activity shows an estimate while you're away. Your music keeps playing."
        case .location: "The Live Activity stays up to date. iOS shows that location is in use. It's never saved or sent."
        case .off: "iOS can pause transfers at any time."
        }
    }
}

/// Keeps the app running with whichever method is chosen in Settings.
@MainActor
final class BackgroundKeeper {
    private let audio = SilentAudio()
    private let location = LocationUse()
    private(set) var method: KeepRunningMethod?

    /// iOS took it away, or it's back.
    var onChange: ((Bool) -> Void)? {
        didSet {
            audio.onChange = onChange
            location.onChange = onChange
        }
    }

    var isRunning: Bool { audio.isRunning || location.isRunning }
    /// iOS ignores changes to a Live Activity while the app plays audio off screen.
    var holdsBackLiveActivity: Bool { audio.isRunning }

    /// Audio filled in for location, which has been allowed since.
    var canSwitchToLocation: Bool {
        audio.isRunning && KeepRunningMethod.current == .location && location.permission == .allowed
    }

    /// False if it's off or iOS refuses.
    func start() -> Bool {
        if isRunning { return true }
        stop()
        let wanted = KeepRunningMethod.current
        if wanted == .location, location.start() {
            method = .location
        } else if wanted != .off, audio.start() {
            // Also when location isn't allowed: running with an estimate beats stopping.
            if wanted == .location { TransferLog.add("Location isn't available, so using silent audio") }
            method = .audio
        }
        return isRunning
    }

    func stop() {
        audio.stop()
        location.stop()
        method = nil
    }
}

/// Uses location so iOS keeps the app running. Where the device is doesn't
/// matter: the positions are thrown away.
@MainActor
final class LocationUse: NSObject, @preconcurrency CLLocationManagerDelegate {
    private(set) var isRunning = false
    var onChange: ((Bool) -> Void)?
    /// Told about every change of permission, also before starting.
    var onPermission: (() -> Void)?

    private let manager = CLLocationManager()
    private var session: CLBackgroundActivitySession?

    override init() {
        super.init()
        manager.delegate = self
        // What Apple asks for since iOS 16.4, or the app is suspended anyway.
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        manager.showsBackgroundLocationIndicator = true
    }

    enum Permission { case notAsked, denied, approximate, allowed }

    var permission: Permission {
        switch manager.authorizationStatus {
        case .notDetermined: .notAsked
        case .authorizedWhenInUse, .authorizedAlways:
            // With only an approximate location iOS can still suspend the app.
            manager.accuracyAuthorization == .fullAccuracy ? .allowed : .approximate
        default: .denied
        }
    }

    func askPermission() { manager.requestWhenInUseAuthorization() }

    /// Only works while the app is on screen.
    func start() -> Bool {
        if isRunning { return true }
        guard permission == .allowed, UIApplication.shared.applicationState != .background else { return false }
        manager.allowsBackgroundLocationUpdates = true
        session = CLBackgroundActivitySession()
        manager.startUpdatingLocation()
        isRunning = true
        return true
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        session?.invalidate()
        session = nil
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {}

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // It can't find a position right now, but keeps trying, which is enough.
        guard (error as? CLError)?.code == .denied else { return }
        lost()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        onPermission?()
        if permission != .allowed { lost() }
    }

    private func lost() {
        guard isRunning else { return }
        stop()
        TransferLog.add("Location was turned off")
        onChange?(false)
    }
}

/// Plays silence, which keeps the app running for as long as it plays. It mixes
/// with other audio, so music carries on.
@MainActor
final class SilentAudio {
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
