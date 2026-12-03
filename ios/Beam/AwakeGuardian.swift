import Foundation
import AVFoundation
import UIKit

/// Prevents iOS from throttling Wi‑Fi or suspending the app during a 78 GB
/// transfer — even if the user accidentally locks the screen or switches apps.
///
/// Uses two complementary mechanisms:
/// 1. `UIApplication.shared.isIdleTimerDisabled = true` while in foreground.
/// 2. A zero-amplitude (100% silent) PCM audio loop via `AVAudioEngine` under
///    `.playback` + `.mixWithOthers`, combined with `beginBackgroundTask`, so
///    the TCP sockets stay alive at full throughput without interrupting music.
@MainActor
public final class AwakeGuardian {
    public static let shared = AwakeGuardian()

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private(set) var isActive = false

    private init() {}

    public func activate() {
        guard !isActive else { return }
        isActive = true
        UIApplication.shared.isIdleTimerDisabled = true
        beginBackgroundAllowance()
        startSilentAudioEngine()
    }

    public func deactivate() {
        guard isActive else { return }
        isActive = false
        UIApplication.shared.isIdleTimerDisabled = false
        stopSilentAudioEngine()
        endBackgroundAllowance()
    }

    private func beginBackgroundAllowance() {
        guard bgTask == .invalid else { return }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "BeamBulkTransfer") { [weak self] in
            Task { @MainActor in
                self?.endBackgroundAllowance()
            }
        }
    }

    private func endBackgroundAllowance() {
        guard bgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTask)
        bgTask = .invalid
    }

    private func startSilentAudioEngine() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            let eng = AVAudioEngine()
            let node = AVAudioPlayerNode()
            eng.attach(node)

            guard let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000) else {
                return
            }
            buffer.frameLength = 8000
            if let ch = buffer.floatChannelData?[0] {
                for i in 0..<8000 { ch[i] = 0.0 }
            }

            eng.connect(node, to: eng.mainMixerNode, format: format)
            eng.mainMixerNode.outputVolume = 0.0
            try eng.start()
            node.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
            node.play()

            self.engine = eng
            self.player = node
        } catch {
            // Non-fatal: idleTimerDisabled still keeps foreground transfers awake.
        }
    }

    private func stopSilentAudioEngine() {
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
