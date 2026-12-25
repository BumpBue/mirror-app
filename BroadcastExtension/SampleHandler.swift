import ReplayKit

final class SampleHandler: RPBroadcastSampleHandler {
    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        // Phase 1 stub: no streaming logic yet.
    }

    override func broadcastPaused() {
        // Phase 1 stub.
    }

    override func broadcastResumed() {
        // Phase 1 stub.
    }

    override func broadcastFinished() {
        // Phase 1 stub.
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        // Phase 1 stub.
    }
}
