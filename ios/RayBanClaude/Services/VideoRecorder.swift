import AVFoundation
import CoreMedia
import Foundation

/// Writes the glasses camera stream (plus the glasses microphone) to MP4 files on the iPhone.
///
/// - Recordings are split into segments of `segmentDuration`, so a dropped stream, low battery
///   or a crash only loses the current segment.
/// - Video and audio are both timed on the host clock when they arrive, so they line up even though
///   they come from different sources.
/// - Compressed frames (HEVC from the glasses) are written as they are; decoded frames are encoded
///   to HEVC on the phone.
/// - Finished segments go to `outputDirectory`; `onSegmentFinished` hands them to the uploader.
///
/// Thread safety: all writer work runs on one serial queue; the public methods may be called
/// from any thread (video frames arrive on the SDK's thread, audio on the audio thread).
final class VideoRecorder: @unchecked Sendable {

    /// Length of one file
    static let segmentDuration = CMTime(seconds: 300, preferredTimescale: 600)
    /// Bit rate for frames that have to be encoded on the phone (720p HEVC)
    private static let encodeBitRate = 6_000_000
    private static let audioBitRate = 64_000
    private static let fileExtension = "mp4"

    let outputDirectory: URL
    /// Called on the recorder queue with the finished file and its recording start (local time)
    var onSegmentFinished: ((URL, Date) -> Void)?

    private let queue = DispatchQueue(label: "raybanclaude.video-recorder")
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var segmentStart: CMTime?
    private var segmentStartDate = Date()
    private var isRecording = false
    /// Compressed frames keep their own timing, shifted onto the host clock once per recording
    private var timeOffset: CMTime?
    /// Result of the current recording, reported on stop
    private var finishedSegments = 0
    private var lastError: String?
    /// Mirror of `isRecording` for the frame callback, without waiting for the queue
    private let flagLock = NSLock()
    private var flag = false
    private var frameCounter = 0

    /// Frames that reached the recorder during the current recording (for the stop message)
    var framesReceived: Int {
        flagLock.lock(); defer { flagLock.unlock() }
        return frameCounter
    }
    /// Audio format of the current segment – a route change (glasses ↔ iPhone) starts a new segment
    private var audioFormat: AVAudioFormat?
    /// Latest microphone format seen – a new segment gets its audio track from it
    private var lastAudioFormat: AVAudioFormat?
    /// Format the open segment was set up for (nil = opened before any audio arrived)
    private var segmentAudioFormat: AVAudioFormat?

    init(outputDirectory: URL) {
        self.outputDirectory = outputDirectory
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
    }

    var recording: Bool {
        flagLock.lock(); defer { flagLock.unlock() }
        return flag
    }

    private func setFlag(_ value: Bool) {
        flagLock.lock()
        flag = value
        flagLock.unlock()
    }

    func start() {
        flagLock.lock()
        frameCounter = 0
        flagLock.unlock()
        setFlag(true)
        queue.async {
            self.isRecording = true
            self.timeOffset = nil
            self.finishedSegments = 0
            self.lastError = nil
        }
    }

    /// Stops and finishes the open segment. Waits until the file is complete and returns
    /// how many files this recording produced and the last writer error, if any.
    @discardableResult
    func stop() async -> (segments: Int, error: String?) {
        await withCheckedContinuation { (continuation: CheckedContinuation<(segments: Int, error: String?), Never>) in
            setFlag(false)
            queue.async {
                self.isRecording = false
                self.closeSegment {
                    self.queue.async { continuation.resume(returning: (self.finishedSegments, self.lastError)) }
                }
            }
        }
    }

    /// The stream dropped: finish the open file now; the next frame starts a new one.
    func breakSegment() {
        queue.async { self.closeSegment {} }
    }

    // MARK: Input

    func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        flagLock.lock()
        frameCounter += 1
        flagLock.unlock()
        queue.async {
            guard self.isRecording, let retimed = self.retimed(sampleBuffer, arrival: now) else { return }
            let time = CMSampleBufferGetPresentationTimeStamp(retimed)
            if let start = self.segmentStart, CMTimeSubtract(time, start) >= Self.segmentDuration, Self.isKeyFrame(retimed) {
                self.closeSegment {}
            }
            if self.writer == nil {
                // A compressed file has to start with a key frame, otherwise it cannot be decoded
                guard Self.isKeyFrame(retimed), self.openSegment(firstFrame: retimed, at: time) else { return }
            }
            guard let writer = self.writer, let input = self.videoInput, input.isReadyForMoreMediaData else { return } // drop when busy
            if !input.append(retimed) {
                self.lastError = writer.error?.localizedDescription ?? "Video frame rejected"
                print("[Video] Append failed: \(self.lastError ?? "")")
                self.closeSegment {}
            }
        }
    }

    /// Decoded frames get the arrival time. Compressed frames keep their own presentation and
    /// decode times (B-frame order), shifted once onto the host clock so audio lines up.
    private func retimed(_ buffer: CMSampleBuffer, arrival: CMTime) -> CMSampleBuffer? {
        guard CMSampleBufferGetImageBuffer(buffer) == nil else { return Self.retime(buffer, to: arrival) }
        let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
        guard pts.isValid else { return Self.retime(buffer, to: arrival) }
        let offset = timeOffset ?? CMTimeSubtract(arrival, pts)
        timeOffset = offset
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: max(count, 1))
        guard CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: timing.count, arrayToFill: &timing, entriesNeededOut: &count) == noErr else {
            return Self.retime(buffer, to: arrival)
        }
        timing = timing.map { entry in
            var shifted = entry
            shifted.presentationTimeStamp = CMTimeAdd(entry.presentationTimeStamp, offset)
            if entry.decodeTimeStamp.isValid { shifted.decodeTimeStamp = CMTimeAdd(entry.decodeTimeStamp, offset) }
            return shifted
        }
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault, sampleBuffer: buffer, sampleTimingEntryCount: timing.count,
            sampleTimingArray: &timing, sampleBufferOut: &copy
        )
        return status == noErr ? copy : nil
    }

    private static func isKeyFrame(_ buffer: CMSampleBuffer) -> Bool {
        guard CMSampleBufferGetImageBuffer(buffer) == nil,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else { return true }
        return (first[kCMSampleAttachmentKey_NotSync] as? Bool) != true
    }

    /// PCM buffer from the speech tap (glasses microphone when the glasses are the route)
    func appendAudio(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) {
        guard let copy = Self.copy(buffer) else { return }
        let time = CMClockMakeHostTimeFromSystemUnits(hostTime)
        queue.async {
            guard self.isRecording else { return }
            self.lastAudioFormat = copy.format
            guard self.writer != nil, let start = self.segmentStart, time >= start else { return }
            if self.segmentAudioFormat != copy.format {
                self.closeSegment {} // route changed or audio came late – the next frame opens a file with audio
                return
            }
            guard let input = self.audioInput, input.isReadyForMoreMediaData,
                  let sample = Self.sampleBuffer(from: copy, at: time) else { return }
            input.append(sample)
        }
    }

    // MARK: Segments (recorder queue only)

    private func openSegment(firstFrame: CMSampleBuffer, at time: CMTime) -> Bool {
        let date = Date()
        let url = outputDirectory.appendingPathComponent("\(UUID().uuidString).\(Self.fileExtension)")
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return false }
        let input = Self.videoInput(for: firstFrame)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        self.writer = writer
        audioInput = nil
        audioFormat = nil
        segmentAudioFormat = lastAudioFormat
        if let format = lastAudioFormat { addAudioInput(for: format) }
        guard writer.startWriting() else {
            self.writer = nil
            lastError = writer.error?.localizedDescription ?? "Cannot start writing"
            print("[Video] Cannot start writing: \(writer.error?.localizedDescription ?? "unknown")")
            return false
        }
        writer.startSession(atSourceTime: time)
        videoInput = input
        segmentStart = time
        segmentStartDate = date
        return true
    }

    /// AVAssetWriter only accepts inputs before writing starts, so the audio track is added
    /// when the segment opens, with the format of the microphone at that moment.
    private func addAudioInput(for format: AVAudioFormat) {
        guard let writer, writer.status == .unknown else { return }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: Int(format.channelCount),
            AVSampleRateKey: format.sampleRate,
            AVEncoderBitRateKey: Self.audioBitRate,
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { return }
        writer.add(input)
        audioInput = input
        audioFormat = format
    }

    private func closeSegment(_ done: @escaping () -> Void) {
        guard let writer else {
            done()
            return
        }
        let startDate = segmentStartDate
        self.writer = nil
        videoInput?.markAsFinished()
        audioInput?.markAsFinished()
        videoInput = nil
        audioInput = nil
        audioFormat = nil
        segmentStart = nil
        writer.finishWriting { [weak self] in
            if writer.status == .completed {
                self?.queue.async {
                    self?.finishedSegments += 1
                    self?.onSegmentFinished?(writer.outputURL, startDate)
                }
            } else {
                self?.queue.async { self?.lastError = writer.error?.localizedDescription ?? "Segment could not be finished" }
                print("[Video] Segment failed: \(writer.error?.localizedDescription ?? "unknown")")
                try? FileManager.default.removeItem(at: writer.outputURL)
            }
            done()
        }
    }

    // MARK: Helpers

    private static func videoInput(for frame: CMSampleBuffer) -> AVAssetWriterInput {
        let format = CMSampleBufferGetFormatDescription(frame)
        if let pixels = CMSampleBufferGetImageBuffer(frame) {
            // Decoded frame → encode on the phone
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: CVPixelBufferGetWidth(pixels),
                AVVideoHeightKey: CVPixelBufferGetHeight(pixels),
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: encodeBitRate],
            ]
            return AVAssetWriterInput(mediaType: .video, outputSettings: settings, sourceFormatHint: format)
        }
        // Already compressed by the glasses → write as it is
        return AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
    }

    private static func retime(_ buffer: CMSampleBuffer, to time: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault, sampleBuffer: buffer, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleBufferOut: &copy
        )
        return status == noErr ? copy : nil
    }

    /// The tap reuses its buffers – keep a private copy for the queue
    private static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        copy.frameLength = buffer.frameLength
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
        let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        zip(source, target).forEach { from, to in
            guard let src = from.mData, let dst = to.mData else { return }
            memcpy(dst, src, Int(min(from.mDataByteSize, to.mDataByteSize)))
        }
        return copy
    }

    private static func sampleBuffer(from buffer: AVAudioPCMBuffer, at time: CMTime) -> CMSampleBuffer? {
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: buffer.format.streamDescription, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format
        ) == noErr, let format else { return nil }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(buffer.format.sampleRate)),
            presentationTimeStamp: time, decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
            refcon: nil, formatDescription: format, sampleCount: CMItemCount(buffer.frameLength),
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
            sampleSizeArray: nil, sampleBufferOut: &sample
        ) == noErr, let sample else { return nil }
        guard CMSampleBufferSetDataBufferFromAudioBufferList(
            sample, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0, bufferList: buffer.audioBufferList
        ) == noErr else { return nil }
        return sample
    }
}
