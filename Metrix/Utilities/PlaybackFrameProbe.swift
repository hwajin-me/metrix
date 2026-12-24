#if DEBUG && (os(macOS) || targetEnvironment(simulator))
import AVFoundation
import QuartzCore

/// Diagnostic only. Counts actual callbacks delivered on the main run loop
/// and distinct video buffers available at those callbacks, not GPU presents.
@MainActor
final class PlaybackFrameProbe: NSObject {
    private let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
    private let item: AVPlayerItem
    private var link: CADisplayLink?
    private var start = CACurrentMediaTime()
    private var last = CACurrentMediaTime()
    private var gaps = [Double]()
    private var frames = 0
    private var lastPTS = CMTime.invalid
    private var timer: DispatchSourceTimer?
    private var lastPulse = CACurrentMediaTime()
    private var maxPulseGap = 0.0

    init(item: AVPlayerItem) {
        self.item = item
        super.init()
        item.add(output)
    }

    func startSampling(_ makeLink: (AnyObject, Selector) -> CADisplayLink) {
        let link = makeLink(self, #selector(sample(_:)))
        self.link = link
        reset()
        link.add(to: .main, forMode: .common)
        // Independent of display-link throttling or video frame availability.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(16))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = CACurrentMediaTime()
            maxPulseGap = max(maxPulseGap, now - lastPulse)
            lastPulse = now
        }
        self.timer = timer
        timer.resume()
    }

    private func reset() {
        start = CACurrentMediaTime()
        last = start
        lastPulse = start
        maxPulseGap = 0
        gaps.removeAll(keepingCapacity: true)
        frames = 0
    }

    @objc private func sample(_ sender: CADisplayLink) {
        let now = CACurrentMediaTime()
        gaps.append((now - last) * 1000)
        last = now
        let time = output.itemTime(forHostTime: now)
        guard time.isNumeric, output.hasNewPixelBuffer(forItemTime: time) else { return }
        var pts = CMTime.invalid
        guard output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &pts) != nil,
              pts.isNumeric, !lastPTS.isValid || pts != lastPTS else { return }
        lastPTS = pts
        frames += 1
    }

    func report(_ phase: String) -> String {
        let now = CACurrentMediaTime()
        let seconds = max(0.001, now - start)
        let intervals = (gaps + [(now - last) * 1000]).sorted()
        let p95 = intervals[Int(Double(intervals.count - 1) * 0.95)]
        let line = "FPS \(phase) seconds=\(seconds) callbacks=\(gaps.count) uiHz=\(Double(gaps.count)/seconds) videoFrames=\(frames) sampledFPS=\(Double(frames)/seconds) p95ms=\(p95) maxMs=\(intervals.last ?? 0)"
        let queueGap = max(maxPulseGap, now - lastPulse) * 1000
        reset()
        return line + " queueGapMs=\(queueGap)"
    }

    func stop() {
        timer?.cancel()
        timer = nil
        link?.invalidate()
        link = nil
        item.remove(output)
    }
}
#endif
