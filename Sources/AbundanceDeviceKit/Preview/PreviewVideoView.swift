#if canImport(UIKit)
import UIKit
import SwiftUI
import AVFoundation
import CoreMedia

/// UIView hosting an `AVSampleBufferDisplayLayer`, driven through its
/// `sampleBufferRenderer` (the non-deprecated path on iOS 17+). Enqueue
/// imperatively from the main actor; SwiftUI users get `PreviewVideoView`.
@MainActor
public final class SampleBufferVideoView: UIView {
    public enum EnqueueResult {
        case enqueued
        /// Frame not displayable right now (decoder needs a flush, or the
        /// render queue is saturated): resync the assembler to the next
        /// keyframe.
        case needsKeyframe
        case failed(Error?)
    }

    /// When the stream is a side-by-side stereo pair (firmware 1.0.x, the
    /// 3840x1200 recorder frame), show only the left eye: the display layer
    /// is laid out at twice the view's width (left half visible, right eye
    /// clipped) instead of letterboxing the full ~3.2:1 strip.
    ///
    /// Whether a stream is a pair is read from each enqueued sample's format
    /// description (aspect ratio above 2.5). The 1.1.x stream is already the
    /// left eye alone (1920x1200, 1.6:1) and is shown whole regardless of
    /// this flag.
    public var cropsToLeftEye = false {
        didSet { if cropsToLeftEye != oldValue { setNeedsLayout() } }
    }

    private let displayLayer = AVSampleBufferDisplayLayer()
    /// Format dimensions of the last enqueued sample; nil before the first.
    private var lastDimensions: CMVideoDimensions?
    /// Whether `lastDimensions` is a side-by-side pair; drives the 2x layout.
    private var isSideBySidePair = false

    private var renderer: AVSampleBufferVideoRenderer {
        displayLayer.sampleBufferRenderer
    }

    override public init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        displayLayer.videoGravity = .resizeAspect
        layer.addSublayer(displayLayer)
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        // Sublayer frame changes implicitly animate; a viewfinder resize must
        // track the view exactly or frames smear during rotation/crop toggles.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if cropsToLeftEye && isSideBySidePair {
            displayLayer.frame = CGRect(x: 0, y: 0, width: bounds.width * 2, height: bounds.height)
        } else {
            displayLayer.frame = bounds
        }
        CATransaction.commit()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SampleBufferVideoView is code-constructed only")
    }

    public func enqueue(_ sample: CMSampleBuffer) -> EnqueueResult {
        // Set after backgrounding invalidates the decode session; enqueueing
        // before flushing would fail.
        if renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            return .needsKeyframe
        }
        // DisplayImmediately keeps the queue drained; a saturated queue means
        // the renderer stalled: drop non-key frames until the next keyframe
        // instead of queueing latency.
        guard renderer.isReadyForMoreMediaData else {
            return .needsKeyframe
        }
        noteDimensions(of: sample)
        renderer.enqueue(sample)
        if renderer.status == .failed {
            let error = renderer.error
            renderer.flush()
            return .failed(error)
        }
        return .enqueued
    }

    public func flush(clearingImage: Bool) {
        if clearingImage {
            renderer.flush(removingDisplayedImage: true, completionHandler: nil)
        } else {
            renderer.flush()
        }
    }

    /// Trigger: every enqueued sample.
    /// Why: the same view may see a 3840x1200 pair from a 1.0.x device and a
    /// 1920x1200 left eye from a 1.1.x one; only the pair needs the 2x crop.
    /// Outcome: relayout when the pair-or-not decision flips.
    private func noteDimensions(of sample: CMSampleBuffer) {
        guard let format = CMSampleBufferGetFormatDescription(sample) else { return }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        if let last = lastDimensions, last.width == dimensions.width, last.height == dimensions.height {
            return
        }
        lastDimensions = dimensions
        let pair = Self.isSideBySide(dimensions)
        if pair != isSideBySidePair {
            isSideBySidePair = pair
            setNeedsLayout()
        }
    }

    /// 3840x1200 is 3.2:1, a single 1920x1200 eye is 1.6:1; 2.5 splits them.
    private static func isSideBySide(_ dimensions: CMVideoDimensions) -> Bool {
        dimensions.height > 0 && Double(dimensions.width) / Double(dimensions.height) > 2.5
    }
}

/// Drop-in SwiftUI viewfinder: connects on appear, disconnects on disappear,
/// reconnects after transport gaps (recording start/stop stalls, camera
/// replug), and stops for good on a protocol violation.
public struct PreviewVideoView: View {
    private let preview: PreviewStream
    private let cropsToLeftEye: Bool
    private let quality: PreviewQuality

    public init(
        preview: PreviewStream,
        cropsToLeftEye: Bool = true,
        quality: PreviewQuality = .high
    ) {
        self.preview = preview
        self.cropsToLeftEye = cropsToLeftEye
        self.quality = quality
    }

    public var body: some View {
        PreviewMount(preview: preview, cropsToLeftEye: cropsToLeftEye, quality: quality)
    }
}

private struct PreviewMount: UIViewRepresentable {
    let preview: PreviewStream
    let cropsToLeftEye: Bool
    let quality: PreviewQuality

    func makeUIView(context: Context) -> SampleBufferVideoView {
        let view = SampleBufferVideoView()
        view.cropsToLeftEye = cropsToLeftEye
        context.coordinator.start(preview: preview, quality: quality, view: view)
        return view
    }

    func updateUIView(_ view: SampleBufferVideoView, context: Context) {
        view.cropsToLeftEye = cropsToLeftEye
    }

    static func dismantleUIView(_ view: SampleBufferVideoView, coordinator: Coordinator) {
        coordinator.stop()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        private var task: Task<Void, Never>?

        func start(
            preview: PreviewStream,
            quality: PreviewQuality,
            view: SampleBufferVideoView
        ) {
            guard task == nil else { return }
            task = Task { [weak view] in
                let assembler = PreviewSampleBufferAssembler()
                while !Task.isCancelled {
                    do {
                        for try await nal in preview.nalUnits(quality: quality) {
                            guard let view else { return }
                            let frame: PreviewSampleBufferAssembler.Frame?
                            do {
                                frame = try assembler.consume(nal)
                            } catch {
                                // Mid-join slice or a torn parameter set: the
                                // device resends its parameter sets before
                                // every keyframe, so resync there instead of
                                // tearing down.
                                assembler.resetToNextKeyframe()
                                continue
                            }
                            guard let frame else { continue }
                            if frame.formatChanged {
                                view.flush(clearingImage: false)
                            }
                            switch view.enqueue(frame.sampleBuffer) {
                            case .enqueued:
                                break
                            case .needsKeyframe:
                                assembler.resetToNextKeyframe()
                            case .failed:
                                assembler.resetToNextKeyframe()
                                view.flush(clearingImage: false)
                            }
                        }
                    } catch let error as AbundanceError {
                        if case .previewProtocolViolation = error {
                            return // reconnecting cannot fix a protocol mismatch
                        }
                    } catch {}
                    if Task.isCancelled { return }
                    // Recording start/stop stalls the pipeline 1–2 s; camera
                    // or card absence clears when the operator fixes it.
                    try? await Task.sleep(for: .seconds(1))
                    assembler.resetToNextKeyframe()
                }
            }
        }

        func stop() {
            task?.cancel()
            task = nil
        }
    }
}
#endif
