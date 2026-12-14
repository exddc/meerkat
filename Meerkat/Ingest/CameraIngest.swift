import AVFoundation
import os

@MainActor
protocol CameraIngest: AnyObject {
    func start()
    func stop()
    func attachDisplay(
        _ displayLayer: AVSampleBufferDisplayLayer,
        onStateChange: @escaping (PlaybackState) -> Void
    ) throws
    func detachDisplay(_ displayLayer: AVSampleBufferDisplayLayer?)
}

struct AVCGOPBuffer {
    let maximumBytes: Int

    private(set) var samples = [CMSampleBuffer]()
    private(set) var byteCount = 0

    init(maximumBytes: Int = 1024 * 1024) {
        self.maximumBytes = maximumBytes
    }

    @discardableResult
    mutating func append(_ sample: CMSampleBuffer) -> [CMSampleBuffer] {
        let size = CMSampleBufferGetTotalSampleSize(sample)
        if sample.isSyncSample {
            let evicted = samples
            guard size <= maximumBytes else {
                reset()
                return evicted
            }
            samples = [sample]
            byteCount = size
            return evicted
        }

        guard !samples.isEmpty else { return [] }
        guard byteCount + size <= maximumBytes else {
            let evicted = samples
            reset()
            return evicted
        }
        samples.append(sample)
        byteCount += size
        return []
    }

    mutating func reset() {
        samples.removeAll(keepingCapacity: false)
        byteCount = 0
    }
}

struct SendableSampleBatch: @unchecked Sendable {
    var samples: [CMSampleBuffer]
}

func makeStallWatchdog(
    queue: DispatchQueue,
    stallTimeout: TimeInterval,
    onTick: @escaping @Sendable () -> Void
) -> DispatchSourceTimer {
    let tick = min(1, max(stallTimeout / 5, 0.05))
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(
        deadline: .now() + tick,
        repeating: tick,
        leeway: .milliseconds(Int(min(tick * 100, 100)))
    )
    timer.setEventHandler(handler: onTick)
    timer.resume()
    return timer
}

@MainActor
final class SampleBufferDisplaySink {
    nonisolated static let maximumPendingBytes = 4 * 1024 * 1024
    nonisolated static let maximumGOPBytes = 1024 * 1024
    static let displayLead = CMTime(value: 50, timescale: 1000)

    private struct SharedState: @unchecked Sendable {
        var session: UInt64 = 0
        var gop = AVCGOPBuffer(maximumBytes: SampleBufferDisplaySink.maximumGOPBytes)
        var hasDisplay = false
        var reportedPlaying = false
        var incoming = [CMSampleBuffer]()
        var incomingBytes = 0
        var maximumPendingBytes = SampleBufferDisplaySink.maximumPendingBytes
        var overflowed = false
        var drainScheduled = false
    }

    var maximumPendingBytes = SampleBufferDisplaySink.maximumPendingBytes {
        didSet {
            let limit = maximumPendingBytes
            shared.withLock { $0.maximumPendingBytes = limit }
        }
    }
    private(set) var enqueuedSampleCount = 0
    var bufferedSampleCount: Int { shared.withLock { $0.gop.samples.count } }
    var bufferedByteCount: Int { shared.withLock { $0.gop.byteCount } }

    private let shared = OSAllocatedUnfairLock(initialState: SharedState())
    private var display: DisplayContext?
    private var rendererObservers = [NSObjectProtocol]()
    private var pendingSamples = [CMSampleBuffer]()
    private var pendingBytes = 0
    private var requestingMedia = false
    private var onStateChange: ((PlaybackState) -> Void)?
    private let onPlaying: () -> Void
    private let onFailure: (PlaybackState) -> Void

    init(
        onPlaying: @escaping () -> Void = {},
        onFailure: @escaping (PlaybackState) -> Void
    ) {
        self.onPlaying = onPlaying
        self.onFailure = onFailure
    }

    func beginSession() -> UInt64 {
        let evicted = shared.withLock { state -> SendableSampleBatch in
            state.session &+= 1
            state.reportedPlaying = false
            state.overflowed = false
            state.drainScheduled = false
            let oldIncoming = state.incoming
            state.incoming.removeAll(keepingCapacity: true)
            state.incomingBytes = 0
            return SendableSampleBatch(samples: oldIncoming)
        }
        withExtendedLifetime(evicted) {}
        return shared.withLock { $0.session }
    }

    nonisolated func enqueueFromBackground(
        _ batch: SendableSampleBatch,
        session: UInt64
    ) {
        let (shouldReportPlaying, shouldScheduleDrain) = bufferFromBackground(batch, session: session)
        guard shouldReportPlaying || shouldScheduleDrain else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.deliverBackgroundUpdate(
                    session: session,
                    reportPlaying: shouldReportPlaying,
                    shouldDrain: shouldScheduleDrain
                )
            }
        }
    }

    nonisolated func bufferFromBackground(
        _ batch: SendableSampleBatch,
        session: UInt64
    ) -> (reportPlaying: Bool, shouldDrain: Bool) {
        guard !batch.samples.isEmpty else { return (false, false) }
        let (shouldReportPlaying, shouldScheduleDrain, evicted) = shared.withLock {
            state -> (Bool, Bool, SendableSampleBatch) in
            guard state.session == session else {
                return (false, false, SendableSampleBatch(samples: []))
            }
            var evicted = [CMSampleBuffer]()
            for sample in batch.samples {
                let replaced = state.gop.append(sample)
                if !replaced.isEmpty {
                    evicted.append(contentsOf: replaced)
                }
                if state.hasDisplay, !state.overflowed {
                    let size = CMSampleBufferGetTotalSampleSize(sample)
                    if state.incomingBytes + size > state.maximumPendingBytes {
                        evicted.append(contentsOf: state.incoming)
                        state.incoming.removeAll(keepingCapacity: false)
                        state.incomingBytes = 0
                        state.overflowed = true
                    } else {
                        state.incoming.append(sample)
                        state.incomingBytes += size
                    }
                }
            }
            let reportPlaying = !state.reportedPlaying && !state.gop.samples.isEmpty
            if reportPlaying {
                state.reportedPlaying = true
            }
            let needsDrain = state.hasDisplay && (!state.incoming.isEmpty || state.overflowed)
            let scheduleDrain = needsDrain && !state.drainScheduled
            if scheduleDrain {
                state.drainScheduled = true
            }
            return (reportPlaying, scheduleDrain, SendableSampleBatch(samples: evicted))
        }
        withExtendedLifetime(evicted) {}
        return (shouldReportPlaying, shouldScheduleDrain)
    }

    func drainIncoming(session: UInt64) throws {
        let (batch, overflowed, evicted) = shared.withLock {
            state -> (SendableSampleBatch, Bool, SendableSampleBatch) in
            guard state.session == session else {
                return (SendableSampleBatch(samples: []), false, SendableSampleBatch(samples: []))
            }
            state.drainScheduled = false
            guard state.hasDisplay else {
                let stale = state.incoming
                state.incoming.removeAll(keepingCapacity: true)
                state.incomingBytes = 0
                state.overflowed = false
                return (SendableSampleBatch(samples: []), false, SendableSampleBatch(samples: stale))
            }
            let didOverflow = state.overflowed
            state.overflowed = false
            let items = state.incoming
            state.incoming.removeAll(keepingCapacity: true)
            state.incomingBytes = 0
            return (SendableSampleBatch(samples: items), didOverflow, SendableSampleBatch(samples: []))
        }
        withExtendedLifetime(evicted) {}
        if overflowed {
            onFailure(.reconnecting)
            return
        }
        for sample in batch.samples {
            guard display != nil, shared.withLock({ $0.session == session }) else { return }
            try queue(sample)
        }
    }

    private func deliverBackgroundUpdate(session: UInt64, reportPlaying: Bool, shouldDrain: Bool) {
        guard shared.withLock({ $0.session == session }) else { return }
        if shouldDrain {
            if rendererFailed {
                onFailure(.reconnecting)
                return
            }
            do {
                try drainIncoming(session: session)
            } catch {
                onFailure(.reconnecting)
                return
            }
            guard shared.withLock({ $0.session == session }) else { return }
        }
        if reportPlaying {
            onPlaying()
        }
    }

    func attach(
        _ displayLayer: AVSampleBufferDisplayLayer,
        state: PlaybackState,
        onStateChange: @escaping (PlaybackState) -> Void
    ) throws {
        detach()
        let timebase = try CMTimebase(sourceClock: CMClock.hostTimeClock)
        displayLayer.controlTimebase = timebase
        let renderer = displayLayer.sampleBufferRenderer
        display = DisplayContext(
            layer: displayLayer,
            renderer: renderer,
            timebase: timebase
        )
        self.onStateChange = onStateChange
        installRendererObservers(for: renderer)
        onStateChange(state)

        do {
            try replayBufferedGOP()
        } catch {
            detach(displayLayer)
            throw error
        }
    }

    private func replayBufferedGOP() throws {
        let (session, snapshot, evicted) = shared.withLock {
            sharedState -> (UInt64, SendableSampleBatch, SendableSampleBatch) in
            sharedState.hasDisplay = true
            let stale = sharedState.incoming
            sharedState.incoming.removeAll(keepingCapacity: true)
            sharedState.incomingBytes = 0
            sharedState.overflowed = false
            sharedState.drainScheduled = false
            return (
                sharedState.session,
                SendableSampleBatch(samples: sharedState.gop.samples),
                SendableSampleBatch(samples: stale)
            )
        }
        withExtendedLifetime(evicted) {}

        if let latestSample = snapshot.samples.last, var display {
            try display.timeline.anchor(
                latestSample,
                now: CMClockGetTime(CMClock.hostTimeClock),
                lead: Self.displayLead
            )
            self.display = display
        }
        for (index, sample) in snapshot.samples.enumerated() {
            guard display != nil, shared.withLock({ $0.session == session }) else { return }
            try queue(sample, displayImmediately: index == snapshot.samples.indices.last)
        }
    }

    private func flushDisplayAndReplayGOP() {
        guard var display else { return }
        display.renderer.stopRequestingMediaData()
        requestingMedia = false
        pendingSamples.removeAll(keepingCapacity: false)
        pendingBytes = 0
        display.timeline.reset()
        self.display = display
        CMTimebaseSetRate(display.timebase, rate: 0)
        display.renderer.flush()
        do {
            try replayBufferedGOP()
        } catch {
            onFailure(.reconnecting)
        }
    }

    func detach(_ displayLayer: AVSampleBufferDisplayLayer? = nil) {
        guard let display else { return }
        guard displayLayer == nil || display.layer === displayLayer else { return }
        removeRendererObservers()
        let evicted = shared.withLock { state -> SendableSampleBatch in
            state.hasDisplay = false
            let stale = state.incoming
            state.incoming.removeAll(keepingCapacity: false)
            state.incomingBytes = 0
            state.overflowed = false
            state.drainScheduled = false
            return SendableSampleBatch(samples: stale)
        }
        withExtendedLifetime(evicted) {}
        display.renderer.stopRequestingMediaData()
        requestingMedia = false
        pendingSamples.removeAll(keepingCapacity: false)
        pendingBytes = 0
        CMTimebaseSetRate(display.timebase, rate: 0)
        display.renderer.flush(removingDisplayedImage: true)
        self.display = nil
        onStateChange = nil
    }

    func report(_ state: PlaybackState) {
        onStateChange?(state)
    }

    func reset() {
        let evicted = shared.withLock { state -> SendableSampleBatch in
            state.session &+= 1
            var dropped = state.gop.samples
            state.gop.reset()
            dropped.append(contentsOf: state.incoming)
            state.reportedPlaying = false
            state.incoming.removeAll(keepingCapacity: false)
            state.incomingBytes = 0
            state.overflowed = false
            state.drainScheduled = false
            return SendableSampleBatch(samples: dropped)
        }
        withExtendedLifetime(evicted) {}
        guard var display else { return }
        display.renderer.stopRequestingMediaData()
        requestingMedia = false
        pendingSamples.removeAll(keepingCapacity: false)
        pendingBytes = 0
        display.timeline.reset()
        self.display = display
        CMTimebaseSetRate(display.timebase, rate: 0)
        display.renderer.flush(removingDisplayedImage: true)
    }

    private func installRendererObservers(for renderer: AVSampleBufferVideoRenderer) {
        let center = NotificationCenter.default
        let names: [NSNotification.Name] = [
            AVSampleBufferVideoRenderer.didFailToDecodeNotification,
            AVSampleBufferVideoRenderer.requiresFlushToResumeDecodingDidChangeNotification,
        ]
        let rendererID = ObjectIdentifier(renderer)
        rendererObservers = names.map { name in
            center.addObserver(forName: name, object: renderer, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let display = self.display,
                          ObjectIdentifier(display.renderer) == rendererID else { return }
                    if display.renderer.status == .failed {
                        self.onFailure(.reconnecting)
                    } else if display.renderer.requiresFlushToResumeDecoding {
                        self.flushDisplayAndReplayGOP()
                    }
                }
            }
        }
    }

    private func removeRendererObservers() {
        let center = NotificationCenter.default
        rendererObservers.forEach(center.removeObserver)
        rendererObservers.removeAll()
    }

    var rendererFailed: Bool {
        display?.renderer.status == .failed
    }

    private func queue(_ sample: CMSampleBuffer, displayImmediately: Bool = false) throws {
        guard var display else { return }
        let size = CMSampleBufferGetTotalSampleSize(sample)
        guard pendingBytes + size <= maximumPendingBytes else {
            onFailure(.reconnecting)
            return
        }
        let retimed = try display.timeline.retime(
            sample,
            now: CMClockGetTime(CMClock.hostTimeClock),
            lead: Self.displayLead
        )
        if displayImmediately {
            retimed.displayImmediately = true
        }
        self.display = display
        pendingSamples.append(retimed)
        pendingBytes += size
        drain()
    }

    private func drain() {
        guard let display else { return }
        guard display.renderer.status != .failed else {
            onFailure(.reconnecting)
            return
        }
        while display.renderer.isReadyForMoreMediaData, let sample = pendingSamples.first {
            pendingSamples.removeFirst()
            pendingBytes -= CMSampleBufferGetTotalSampleSize(sample)
            if CMTimebaseGetRate(display.timebase) == 0 {
                CMTimebaseSetTime(display.timebase, time: CMClockGetTime(CMClock.hostTimeClock))
                CMTimebaseSetRate(display.timebase, rate: 1)
            }
            display.renderer.enqueue(sample)
            enqueuedSampleCount += 1
        }
        if pendingSamples.isEmpty {
            guard requestingMedia else { return }
            display.renderer.stopRequestingMediaData()
            requestingMedia = false
        } else if !requestingMedia {
            requestingMedia = true
            display.renderer.requestMediaDataWhenReady(on: .main) { [weak self] in
                MainActor.assumeIsolated { self?.drain() }
            }
        }
    }
}

private struct DisplayContext {
    let layer: AVSampleBufferDisplayLayer
    let renderer: AVSampleBufferVideoRenderer
    let timebase: CMTimebase
    var timeline = DisplayTimeline()
}

private struct DisplayTimeline {
    private var offset: CMTime?

    mutating func anchor(_ sample: CMSampleBuffer, now: CMTime, lead: CMTime) throws {
        offset = now + lead - (try sourceAnchor(for: sample))
    }

    mutating func retime(_ sample: CMSampleBuffer, now: CMTime, lead: CMTime) throws -> CMSampleBuffer {
        var timing = CMSampleTimingInfo()
        let status = CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing)
        guard status == noErr else { throw SampleBufferDisplayError.coreMedia(status) }
        if offset == nil {
            offset = now + lead - (try sourceAnchor(for: sample))
        }
        guard let offset else { throw SampleBufferDisplayError.missingTimestamp }
        if timing.decodeTimeStamp.isValid {
            timing.decodeTimeStamp = timing.decodeTimeStamp + offset
        }
        if timing.presentationTimeStamp.isValid {
            timing.presentationTimeStamp = timing.presentationTimeStamp + offset
        }
        var copy: CMSampleBuffer?
        let copyStatus = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sample,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleBufferOut: &copy
        )
        guard copyStatus == noErr, let copy else {
            throw SampleBufferDisplayError.coreMedia(copyStatus)
        }
        return copy
    }

    mutating func reset() {
        offset = nil
    }

    private func sourceAnchor(for sample: CMSampleBuffer) throws -> CMTime {
        let decodeTime = CMSampleBufferGetDecodeTimeStamp(sample)
        if decodeTime.isValid {
            return decodeTime
        }
        let presentationTime = CMSampleBufferGetPresentationTimeStamp(sample)
        guard presentationTime.isValid else { throw SampleBufferDisplayError.missingTimestamp }
        return presentationTime
    }
}

private enum SampleBufferDisplayError: Error {
    case coreMedia(OSStatus)
    case missingTimestamp
}

extension CMSampleBuffer {
    var isSyncSample: Bool {
        booleanAttachment(forKey: kCMSampleAttachmentKey_NotSync) != true
    }

    var displayImmediately: Bool {
        get {
            booleanAttachment(forKey: kCMSampleAttachmentKey_DisplayImmediately) == true
        }
        set {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
                self,
                createIfNecessary: true
            ), CFArrayGetCount(attachments) > 0,
                  let rawDictionary = CFArrayGetValueAtIndex(attachments, 0) else { return }
            let dictionary = Unmanaged<CFMutableDictionary>.fromOpaque(rawDictionary).takeUnretainedValue()
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(newValue ? kCFBooleanTrue : kCFBooleanFalse).toOpaque()
            )
        }
    }

    @inline(__always)
    private func booleanAttachment(forKey key: CFString) -> Bool? {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            self,
            createIfNecessary: false
        ), CFArrayGetCount(attachments) > 0,
              let rawDictionary = CFArrayGetValueAtIndex(attachments, 0) else {
            return nil
        }
        let dictionary = Unmanaged<CFDictionary>.fromOpaque(rawDictionary).takeUnretainedValue()
        guard let rawValue = CFDictionaryGetValue(dictionary, Unmanaged.passUnretained(key).toOpaque()) else {
            return nil
        }
        let cfObject = Unmanaged<CFTypeRef>.fromOpaque(rawValue).takeUnretainedValue()
        if CFGetTypeID(cfObject) == CFBooleanGetTypeID() {
            return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(rawValue).takeUnretainedValue())
        }
        return (cfObject as? NSNumber)?.boolValue
    }
}
