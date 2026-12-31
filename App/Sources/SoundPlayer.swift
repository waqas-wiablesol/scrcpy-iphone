import AVFoundation
import ScrcpyCore

/// Plays the target's sound with a short buffer.
final class SoundPlayer {
    let buffer = SoundBuffer()
    private var engine: AVAudioEngine?
    private var observers: [NSObjectProtocol] = []

    /// Call on the main thread, as with `stop()`.
    func start() {
        guard engine == nil else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setPreferredSampleRate(Double(SoundBuffer.sampleRate))
        try? session.setPreferredIOBufferDuration(0.005)
        try? session.setActive(true)
        startEngine()

        let center = NotificationCenter.default
        // Headphones were connected or removed, or a call ended.
        for name in [Notification.Name.AVAudioEngineConfigurationChange, AVAudioSession.interruptionNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                if type == AVAudioSession.InterruptionType.began.rawValue { return }
                self?.restart()
            })
        }
    }

    private func restart() {
        guard engine != nil else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        engine?.stop()
        startEngine()
    }

    private func startEngine() {
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: Double(SoundBuffer.sampleRate), channels: 2
        ) else { return }
        let engine = AVAudioEngine()
        let source = AVAudioSourceNode(format: format) { [buffer] _, _, frames, output in
            let channels = UnsafeMutableAudioBufferListPointer(output)
            guard channels.count == 2,
                  let left = channels[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = channels[1].mData?.assumingMemoryBound(to: Float.self)
            else { return noErr }
            buffer.read(left: left, right: right, frames: Int(frames))
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        try? engine.start()
        self.engine = engine
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        guard let engine = engine else { return }
        engine.stop()
        self.engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
