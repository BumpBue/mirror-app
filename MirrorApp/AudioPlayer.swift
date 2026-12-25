import AVFoundation
import Foundation

/// Real-time lossless stereo LPCM playback engine powered by `AVAudioEngine` and `AVAudioPlayerNode`.
///
/// Car-friendly audio behavior:
/// - Does not start `AVAudioEngine` or activate `AVAudioSession` while disabled, keeping iPad music untouched.
/// - Uses `.playback` with `[.mixWithOthers]` when enabled so iPhone stereo audio and iPad music play together cleanly.
/// - Always outputs a 2-channel stereo non-interleaved Float32 graph (upmixing 1ch mono to centered L+R if needed).
/// - Caps queued buffers (`pendingBuffers < 6`) to keep latency under ~80 ms without clock drift.
final class AudioPlayer {
    private static let maxPendingBuffers = 6

    private let audioQueue = DispatchQueue(label: "com.localmirror.receiver.audioengine", qos: .userInteractive)

    private let pendingLock = NSLock()
    private var pendingBuffers = 0
    private var scheduleGeneration: UInt64 = 0

    private var engine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()

    private var isEnabled = false
    private var hasActivatedAudioSession = false
    private var isGraphConnected = false

    private var activeConfig: MirrorAudioConfig?
    private var activeStereoFormat: AVAudioFormat?

    private var engineConfigObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var mediaResetObserver: NSObjectProtocol?

    init() {
        engine.attach(playerNode)

        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleEngineConfigurationChange()
        }

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            self?.handleAudioSessionInterruption(notification)
        }

        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleMediaServicesReset()
        }
    }

    deinit {
        if let engineConfigObserver {
            NotificationCenter.default.removeObserver(engineConfigObserver)
        }
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let mediaResetObserver {
            NotificationCenter.default.removeObserver(mediaResetObserver)
        }
    }

    /// Enables or disables iPhone audio playback and manages `AVAudioSession` cleanly.
    func setEnabled(_ enabled: Bool, listenerActive: Bool) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.isEnabled = enabled

            if enabled && listenerActive {
                self.activateSharedPlaybackSessionIfNeeded()
                if let format = self.activeStereoFormat {
                    self.connectGraphIfNeededLocked(format: format)
                }
            } else {
                self.stopEngineAndPlayerLocked()
                self.deactivateAudioSessionIfNeeded()
            }
        }
    }

    /// Flushes queued buffers on foreground return or reconnect so playback starts fresh with minimal latency.
    func flushAndResync() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.resetPendingCount()
            if self.playerNode.engine != nil, self.engine.isRunning, self.playerNode.isPlaying {
                self.playerNode.stop()
            }
        }
    }

    /// Stops playback when a stream disconnects.
    func resetForStreamEnd(keepSessionIfEnabledAndListening: Bool) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.stopEngineAndPlayerLocked()
            self.activeConfig = nil
            self.activeStereoFormat = nil
            self.isGraphConnected = false
            if !keepSessionIfEnabledAndListening {
                self.deactivateAudioSessionIfNeeded()
            }
        }
    }

    /// Parses 12-byte big-endian `MirrorAudioConfig` from `audioConfig` (`type = 3`).
    @discardableResult
    func handleAudioConfigPayload(_ payload: Data) -> MirrorAudioConfig? {
        guard let config = MirrorAudioConfig.parse(from: payload) else {
            return nil
        }

        audioQueue.async { [weak self] in
            self?.applyAudioConfigLocked(config)
        }

        return config
    }

    /// Converts canonical Interleaved Int16 Little-Endian `audioPCM` (`type = 4`) into a 2-channel Float32
    /// non-interleaved `AVAudioPCMBuffer` and schedules it immediately on `AVAudioPlayerNode`.
    func handleAudioPCMPayload(_ payload: Data) {
        guard !payload.isEmpty else { return }

        pendingLock.lock()
        let currentPending = pendingBuffers
        pendingLock.unlock()

        // Drop incoming packet before allocation if >= 6 buffers are already queued (<80 ms latency cap).
        guard currentPending < Self.maxPendingBuffers else {
            return
        }

        audioQueue.async { [weak self] in
            guard let self, self.isEnabled else { return }

            // Fallback to default 48kHz stereo if a PCM packet ever arrives ahead of audioConfig.
            if self.activeConfig == nil || self.activeStereoFormat == nil {
                self.applyAudioConfigLocked(MirrorAudioConfig(sampleRate: 48_000, channels: 2, bitsPerChannel: 16))
            }

            guard let config = self.activeConfig,
                  let stereoFormat = self.activeStereoFormat else {
                return
            }

            let sourceChannels = Int(config.channels)
            let bytesPerSourceFrame = sourceChannels * 2
            guard bytesPerSourceFrame > 0 else { return }

            let frameCount = payload.count / bytesPerSourceFrame
            guard frameCount > 0 else { return }

            self.pendingLock.lock()
            if self.pendingBuffers >= Self.maxPendingBuffers {
                self.pendingLock.unlock()
                return
            }
            self.pendingLock.unlock()

            self.activateSharedPlaybackSessionIfNeeded()
            self.connectGraphIfNeededLocked(format: stereoFormat)
            guard self.ensureEngineAndPlayerRunningLocked(format: stereoFormat) else {
                return
            }

            guard let pcmBuffer = AVAudioPCMBuffer(
                pcmFormat: stereoFormat,
                frameCapacity: AVAudioFrameCount(frameCount)
            ),
            let floatChannels = pcmBuffer.floatChannelData else {
                return
            }

            pcmBuffer.frameLength = AVAudioFrameCount(frameCount)

            let leftDst = floatChannels[0]
            let rightDst = floatChannels[1]
            let scale: Float = 1.0 / 32768.0

            payload.withUnsafeBytes { rawBuf in
                guard let src = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }

                if sourceChannels >= 2 {
                    var offset = 0
                    for f in 0..<frameCount {
                        let lWord = UInt16(src[offset]) | (UInt16(src[offset + 1]) << 8)
                        let rWord = UInt16(src[offset + 2]) | (UInt16(src[offset + 3]) << 8)
                        leftDst[f] = Float(Int16(bitPattern: lWord)) * scale
                        rightDst[f] = Float(Int16(bitPattern: rWord)) * scale
                        offset += bytesPerSourceFrame
                    }
                } else {
                    // 1-channel mono -> duplicate cleanly across both Left and Right stereo channels.
                    var offset = 0
                    for f in 0..<frameCount {
                        let word = UInt16(src[offset]) | (UInt16(src[offset + 1]) << 8)
                        let sample = Float(Int16(bitPattern: word)) * scale
                        leftDst[f] = sample
                        rightDst[f] = sample
                        offset += 2
                    }
                }
            }

            self.pendingLock.lock()
            self.pendingBuffers += 1
            let generation = self.scheduleGeneration
            self.pendingLock.unlock()

            self.playerNode.scheduleBuffer(pcmBuffer, completionCallbackType: .dataConsumed) { [weak self] _ in
                self?.decrementPending(forGeneration: generation)
            }
        }
    }

    // MARK: - Private Engine & Session Management (exclusively on audioQueue)

    private func applyAudioConfigLocked(_ config: MirrorAudioConfig) {
        if activeConfig == config, activeStereoFormat != nil {
            return
        }

        // Always build a 2-channel stereo playback format so both 1ch and 2ch inputs render full stereo.
        guard let newStereoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(config.sampleRate),
            channels: 2,
            interleaved: false
        ) else {
            return
        }

        let sampleRateChanged = (activeConfig?.sampleRate != config.sampleRate)
        activeConfig = config
        activeStereoFormat = newStereoFormat

        if sampleRateChanged || !isGraphConnected {
            stopEngineAndPlayerLocked()
            isGraphConnected = false
            if isEnabled {
                activateSharedPlaybackSessionIfNeeded()
                connectGraphIfNeededLocked(format: newStereoFormat)
            }
        }
    }

    private func connectGraphIfNeededLocked(format: AVAudioFormat) {
        guard !isGraphConnected else { return }

        if engine.isRunning {
            playerNode.stop()
            engine.stop()
        }
        resetPendingCount()

        if playerNode.engine == nil {
            engine.attach(playerNode)
        }

        engine.connect(playerNode, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 1.0
        playerNode.volume = 1.0
        engine.prepare()
        isGraphConnected = true
    }

    private func ensureEngineAndPlayerRunningLocked(format: AVAudioFormat) -> Bool {
        if !engine.isRunning {
            if !isGraphConnected {
                connectGraphIfNeededLocked(format: format)
            }
            do {
                try engine.start()
            } catch {
                hasActivatedAudioSession = false
                isGraphConnected = false
                activateSharedPlaybackSessionIfNeeded()
                connectGraphIfNeededLocked(format: format)
                do {
                    try engine.start()
                } catch {
                    return false
                }
            }
        }

        if !playerNode.isPlaying {
            playerNode.play()
        }
        return true
    }

    private func stopEngineAndPlayerLocked() {
        resetPendingCount()
        if playerNode.engine != nil, engine.isRunning || playerNode.isPlaying {
            playerNode.stop()
        }
        if engine.isRunning {
            engine.stop()
        }
    }

    private func activateSharedPlaybackSessionIfNeeded() {
        guard !hasActivatedAudioSession else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            hasActivatedAudioSession = true
        } catch {
            // Retry cleanly on next audio packet if iOS audio system is momentarily transitioning.
        }
    }

    private func deactivateAudioSessionIfNeeded() {
        guard hasActivatedAudioSession else { return }
        hasActivatedAudioSession = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func resetPendingCount() {
        pendingLock.lock()
        scheduleGeneration &+= 1
        pendingBuffers = 0
        pendingLock.unlock()
    }

    private func decrementPending(forGeneration generation: UInt64) {
        pendingLock.lock()
        if scheduleGeneration == generation {
            pendingBuffers = max(0, pendingBuffers - 1)
        }
        pendingLock.unlock()
    }

    private func handleEngineConfigurationChange() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.resetPendingCount()
            self.isGraphConnected = false
            if self.isEnabled, let format = self.activeStereoFormat {
                self.activateSharedPlaybackSessionIfNeeded()
                self.connectGraphIfNeededLocked(format: format)
            }
        }
    }

    private func handleAudioSessionInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let rawType = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            return
        }

        audioQueue.async { [weak self] in
            guard let self else { return }
            switch type {
            case .began:
                self.stopEngineAndPlayerLocked()
                self.hasActivatedAudioSession = false
            case .ended:
                if self.isEnabled {
                    self.activateSharedPlaybackSessionIfNeeded()
                    self.isGraphConnected = false
                    if let format = self.activeStereoFormat {
                        self.connectGraphIfNeededLocked(format: format)
                    }
                }
            @unknown default:
                break
            }
        }
    }

    private func handleMediaServicesReset() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.resetPendingCount()
            self.hasActivatedAudioSession = false
            self.isGraphConnected = false

            let freshEngine = AVAudioEngine()
            let freshPlayer = AVAudioPlayerNode()
            freshEngine.attach(freshPlayer)
            self.engine = freshEngine
            self.playerNode = freshPlayer

            if self.isEnabled {
                self.activateSharedPlaybackSessionIfNeeded()
                if let format = self.activeStereoFormat {
                    self.connectGraphIfNeededLocked(format: format)
                }
            }
        }
    }
}
