import AVFoundation
import AudioToolbox
import CoreMedia
import Foundation

/// Low-latency lossless stereo LPCM playback engine backed by `AVSampleBufferAudioRenderer`
/// and `AVSampleBufferRenderSynchronizer`.
///
/// Designed for car use:
/// - Never activates or touches `AVAudioSession` while disabled so iPad music apps play undisturbed.
/// - Uses `.playback` with `[.mixWithOthers]` (never `.voiceChat` or `.duckOthers`) when enabled.
/// - Converts ReplayKit 16-bit Big-Endian (and optional planar) LPCM to native Little-Endian packed LPCM.
/// - Automatically flushes and resyncs if buffered latency exceeds 150 ms or after a silence gap.
final class AudioPlayer {
    private static let initialJitterBufferSeconds: Double = 0.035 // 35 ms cushion
    private static let maxBufferedLatencySeconds: Double = 0.150  // 150 ms drift ceiling
    private static let underrunThresholdSeconds: Double = -0.020  // Resync after silence gap

    private let audioQueue = DispatchQueue(label: "com.localmirror.receiver.audioplayer", qos: .userInteractive)

    private var synchronizer: AVSampleBufferRenderSynchronizer
    private var audioRenderer: AVSampleBufferAudioRenderer

    private var isEnabled = false
    private var hasActivatedAudioSession = false

    private var rawIncomingASBDData: Data?
    private var audioFormatDescription: CMAudioFormatDescription?
    private var playbackASBD = AudioStreamBasicDescription()
    private var sourceIsBigEndian16 = false
    private var sourceIsNonInterleaved = false
    private var sourceBitsPerChannel: UInt32 = 16
    private var sourceChannels: UInt32 = 2

    private var isClockRunning = false
    private var sampleCursor: Int64 = 0
    private var scratchPCM: [UInt8] = []

    private var routeChangeObserver: NSObjectProtocol?
    private var mediaResetObserver: NSObjectProtocol?

    init() {
        let sync = AVSampleBufferRenderSynchronizer()
        let renderer = AVSampleBufferAudioRenderer()
        renderer.volume = 1.0
        renderer.isMuted = false
        sync.addRenderer(renderer)

        self.synchronizer = sync
        self.audioRenderer = renderer

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.flushAndResync()
        }

        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.rebuildRendererAfterMediaReset()
        }
    }

    deinit {
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }
        if let mediaResetObserver {
            NotificationCenter.default.removeObserver(mediaResetObserver)
        }
    }

    /// Updates audio playback enablement and manages `AVAudioSession` cleanly without interrupting iPad music.
    func setEnabled(_ enabled: Bool, listenerActive: Bool) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.isEnabled = enabled

            if enabled && listenerActive {
                self.activateSharedPlaybackSessionIfNeeded()
            } else {
                self.stopAndFlushLocked(clearFormat: false)
                self.deactivateAudioSessionIfNeeded()
            }
        }
    }

    /// Flushes queued samples so returning from background or stream reconnect starts with fresh <35 ms latency.
    func flushAndResync() {
        audioQueue.async { [weak self] in
            self?.stopAndFlushLocked(clearFormat: false)
        }
    }

    /// Stops playback and clears format state when a stream ends.
    func resetForStreamEnd(keepSessionIfEnabledAndListening: Bool) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.stopAndFlushLocked(clearFormat: true)
            if !keepSessionIfEnabledAndListening {
                self.deactivateAudioSessionIfNeeded()
            }
        }
    }

    /// Parses 40-byte `AudioStreamBasicDescription` from `audioConfig` (`type = 3`).
    func handleAudioConfigPayload(_ payload: Data) {
        let expectedSize = MemoryLayout<AudioStreamBasicDescription>.size
        guard payload.count >= expectedSize else { return }
        let asbdSlice = Data(payload.prefix(expectedSize))

        audioQueue.async { [weak self] in
            guard let self else { return }
            if self.rawIncomingASBDData == asbdSlice, self.audioFormatDescription != nil {
                return
            }

            var incoming = AudioStreamBasicDescription()
            _ = withUnsafeMutableBytes(of: &incoming) { dst in
                asbdSlice.copyBytes(to: dst)
            }

            guard incoming.mFormatID == kAudioFormatLinearPCM,
                  incoming.mSampleRate > 0,
                  incoming.mChannelsPerFrame >= 1,
                  incoming.mChannelsPerFrame <= 8,
                  (incoming.mBitsPerChannel == 16 || incoming.mBitsPerChannel == 32) else {
                return
            }

            let isBE16 = (incoming.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0 && incoming.mBitsPerChannel == 16
            let isPlanar = (incoming.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0 && incoming.mChannelsPerFrame > 1

            var normalized = incoming
            if isBE16 {
                normalized.mFormatFlags &= ~kAudioFormatFlagIsBigEndian
            }
            if isPlanar {
                normalized.mFormatFlags &= ~kAudioFormatFlagIsNonInterleaved
            }
            normalized.mFormatFlags |= kAudioFormatFlagIsPacked

            let bytesPerSample = normalized.mBitsPerChannel / 8
            normalized.mFramesPerPacket = 1
            normalized.mBytesPerFrame = bytesPerSample * normalized.mChannelsPerFrame
            normalized.mBytesPerPacket = normalized.mBytesPerFrame

            var newDesc: CMAudioFormatDescription?
            let status = CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &normalized,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &newDesc
            )

            guard status == noErr, let validDesc = newDesc else {
                return
            }

            self.stopAndFlushLocked(clearFormat: false)
            self.rawIncomingASBDData = asbdSlice
            self.playbackASBD = normalized
            self.audioFormatDescription = validDesc
            self.sourceIsBigEndian16 = isBE16
            self.sourceIsNonInterleaved = isPlanar
            self.sourceBitsPerChannel = incoming.mBitsPerChannel
            self.sourceChannels = incoming.mChannelsPerFrame
        }
    }

    /// Converts and enqueues raw LPCM audio bytes from `audioPCM` (`type = 4`).
    func handleAudioPCMPayload(_ payload: Data) {
        guard !payload.isEmpty else { return }

        audioQueue.async { [weak self] in
            guard let self,
                  self.isEnabled,
                  let formatDesc = self.audioFormatDescription else {
                return
            }

            self.activateSharedPlaybackSessionIfNeeded()

            let bytesPerFrame = Int(self.playbackASBD.mBytesPerFrame)
            guard bytesPerFrame > 0 else { return }

            let frameCount = payload.count / bytesPerFrame
            let usableByteCount = frameCount * bytesPerFrame
            guard frameCount > 0, usableByteCount > 0 else { return }

            if self.audioRenderer.status == .failed {
                self.stopAndFlushLocked(clearFormat: false)
            }

            let sampleRate = self.playbackASBD.mSampleRate
            let timescale = Int32(sampleRate.rounded())
            guard timescale > 0 else { return }

            // Check for latency drift (>150 ms) or post-silence gap underrun (< -20 ms).
            if self.isClockRunning {
                let currentSyncSeconds = CMTimeGetSeconds(self.synchronizer.currentTime())
                let scheduledEndSeconds = Double(self.sampleCursor) / sampleRate
                if currentSyncSeconds.isFinite {
                    let bufferedSeconds = scheduledEndSeconds - currentSyncSeconds
                    if bufferedSeconds > Self.maxBufferedLatencySeconds || bufferedSeconds < Self.underrunThresholdSeconds {
                        self.audioRenderer.flush()
                        self.isClockRunning = false
                        self.sampleCursor = 0
                    }
                }
            }

            guard let blockBuffer = self.makeNormalizedBlockBuffer(from: payload, usableByteCount: usableByteCount, frameCount: frameCount) else {
                return
            }

            let pts = CMTime(value: self.sampleCursor, timescale: timescale)
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: timescale),
                presentationTimeStamp: pts,
                decodeTimeStamp: .invalid
            )
            var sampleSize = bytesPerFrame
            var sampleBuffer: CMSampleBuffer?

            let sbStatus = CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuffer,
                formatDescription: formatDesc,
                sampleCount: frameCount,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 1,
                sampleSizeArray: &sampleSize,
                sampleBufferOut: &sampleBuffer
            )

            guard sbStatus == noErr, let sampleBuffer else {
                return
            }

            self.audioRenderer.enqueue(sampleBuffer)
            self.sampleCursor += Int64(frameCount)

            if !self.isClockRunning {
                self.isClockRunning = true
                let startTime = CMTime(seconds: -Self.initialJitterBufferSeconds, preferredTimescale: timescale)
                self.synchronizer.setRate(1.0, time: startTime)
            }
        }
    }

    // MARK: - Private Helpers (exclusively on audioQueue)

    private func makeNormalizedBlockBuffer(from payload: Data, usableByteCount: Int, frameCount: Int) -> CMBlockBuffer? {
        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: usableByteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: usableByteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else {
            return nil
        }

        if !sourceIsBigEndian16 && !sourceIsNonInterleaved {
            let copyStatus: OSStatus = payload.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return -1 }
                return CMBlockBufferReplaceDataBytes(
                    with: base,
                    blockBuffer: blockBuffer,
                    offsetIntoDestination: 0,
                    dataLength: usableByteCount
                )
            }
            return copyStatus == kCMBlockBufferNoErr ? blockBuffer : nil
        }

        if scratchPCM.count < usableByteCount {
            scratchPCM = [UInt8](repeating: 0, count: usableByteCount)
        }

        let channels = Int(sourceChannels)

        payload.withUnsafeBytes { srcRaw in
            guard let src = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }

            scratchPCM.withUnsafeMutableBufferPointer { dstBuf in
                guard let dst = dstBuf.baseAddress else { return }

                if !sourceIsNonInterleaved && sourceIsBigEndian16 {
                    // Fast interleaved 16-bit Big-Endian -> Little-Endian swap
                    var i = 0
                    while i + 1 < usableByteCount {
                        dst[i] = src[i + 1]
                        dst[i + 1] = src[i]
                        i += 2
                    }
                } else if sourceIsNonInterleaved && sourceBitsPerChannel == 16 {
                    // Planar 16-bit (optional Big-Endian) -> Interleaved Little-Endian
                    let channelStride = frameCount * 2
                    for f in 0..<frameCount {
                        for ch in 0..<channels {
                            let srcOffset = ch * channelStride + f * 2
                            let dstOffset = (f * channels + ch) * 2
                            if sourceIsBigEndian16 {
                                dst[dstOffset] = src[srcOffset + 1]
                                dst[dstOffset + 1] = src[srcOffset]
                            } else {
                                dst[dstOffset] = src[srcOffset]
                                dst[dstOffset + 1] = src[srcOffset + 1]
                            }
                        }
                    }
                } else if sourceIsNonInterleaved && sourceBitsPerChannel == 32 {
                    // Planar 32-bit -> Interleaved 32-bit
                    let channelStride = frameCount * 4
                    for f in 0..<frameCount {
                        for ch in 0..<channels {
                            let srcOffset = ch * channelStride + f * 4
                            let dstOffset = (f * channels + ch) * 4
                            dst[dstOffset] = src[srcOffset]
                            dst[dstOffset + 1] = src[srcOffset + 1]
                            dst[dstOffset + 2] = src[srcOffset + 2]
                            dst[dstOffset + 3] = src[srcOffset + 3]
                        }
                    }
                }
            }
        }

        let replaceStatus: OSStatus = scratchPCM.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: usableByteCount
            )
        }

        return replaceStatus == kCMBlockBufferNoErr ? blockBuffer : nil
    }

    private func activateSharedPlaybackSessionIfNeeded() {
        guard !hasActivatedAudioSession else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            hasActivatedAudioSession = true
        } catch {
            // Keep trying cleanly on next audio state update if temporarily busy.
        }
    }

    private func deactivateAudioSessionIfNeeded() {
        guard hasActivatedAudioSession else { return }
        hasActivatedAudioSession = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func stopAndFlushLocked(clearFormat: Bool) {
        if isClockRunning || synchronizer.rate != 0 {
            synchronizer.setRate(0.0, time: .zero)
        }
        audioRenderer.flush()
        isClockRunning = false
        sampleCursor = 0

        if clearFormat {
            rawIncomingASBDData = nil
            audioFormatDescription = nil
        }
    }

    private func rebuildRendererAfterMediaReset() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.stopAndFlushLocked(clearFormat: false)
            self.hasActivatedAudioSession = false

            let newSync = AVSampleBufferRenderSynchronizer()
            let newRenderer = AVSampleBufferAudioRenderer()
            newRenderer.volume = 1.0
            newRenderer.isMuted = false
            newSync.addRenderer(newRenderer)

            self.synchronizer = newSync
            self.audioRenderer = newRenderer

            if self.isEnabled {
                self.activateSharedPlaybackSessionIfNeeded()
            }
        }
    }
}
