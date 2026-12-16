// SnipSnap: keeping the editor responsive while the preview renders
//
// What it is: the scheduling primitive between the main actor and the preview render queue.
// At most one frame renders at a time; at most one request waits behind it, and a newer
// request replaces the waiting one. Results that arrive after a cancel are dropped.
//
// Why it is interesting: scrubbing a 4K timeline produces requests far faster than Core Image
// can compose frames. A plain queue builds a backlog and the preview lags behind the mouse.
// "One running, one replaceable" bounds latency to roughly two frame renders. A second check
// on delivery (project revision, playhead, gesture state) throws away images that are
// correct for the moment they were requested but stale by the time they finish.
// The same FrameComposer runs here and in the offline exporter, so preview and export agree.
//
// Excerpt, trimmed for reading.

import Foundation
import CoreImage

final class LatestPreviewWork<Input, Output> {
    private let queue: DispatchQueue
    private let process: (Input) -> Output
    private let deliver: (Input, Output) -> Void
    private var pending: Input?
    private(set) var isRunning = false
    private var generation: UInt = 0
    private(set) var completed = 0
    private(set) var replaced = 0

    init(queue: DispatchQueue, process: @escaping (Input) -> Output, deliver: @escaping (Input, Output) -> Void) {
        self.queue = queue; self.process = process; self.deliver = deliver
    }
    func submit(_ input: Input) {
        if isRunning {
            if pending != nil { replaced += 1 }
            pending = input
        } else { start(input) }
    }
    func cancel() { generation &+= 1; pending = nil }
    private func start(_ input: Input) {
        isRunning = true
        let revision = generation, process = process
        queue.async { [weak self] in
            let output = autoreleasepool { process(input) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isRunning = false; self.completed += 1
                if self.generation == revision { self.deliver(input, output) }
                if let next = self.pending { self.pending = nil; self.start(next) }
            }
        }
    }
}

// PlaybackEngine (main actor) wires it to the worker that owns all AVPlayer and Core Image state:
//
//     private lazy var renderWork = LatestPreviewWork<PreviewFrameRequest, PreviewFrameResult?>(
//         queue: frameWorker.queue,
//         process: { [frameWorker] request in frameWorker.render(request) },
//         deliver: { [weak self] request, result in self?.present(result, for: request) })

extension PlaybackEngine {
    private func present(_ result: PreviewFrameResult?, for request: PreviewFrameRequest) {
        guard let result, !stopped else { return }
        lastRenderMs = result.elapsedMs
        // An obsolete image must never overwrite a newer seek/edit or a newly started gesture.
        guard request.revision == renderRevision, request.project.modifiedAt == doc.project.modifiedAt,
              request.inlineTextEditingID == doc.inlineTextEditingID,
              request.playing == doc.isPlaying, !doc.timelineEditInProgress, doc.pendingTimelineSeek == nil,
              doc.isPlaying || (abs(request.time - doc.previewTime) < 0.01 && CACurrentMediaTime() >= doc.timelineInteractionActiveUntil) else {
            discardedFrames += 1; needsRender = true; return
        }
        lastFrames = result.frames; cursorTrackCache = result.cursorTracks
        if lastInfo != result.info { lastInfo = result.info }
        view?.display(image: result.image, canvasSize: request.canvas)   // the view only swaps a CGImage into a CALayer
    }
}

// On the worker queue, at the end of PreviewFrameWorker.render(_:):
//
//     dispatchPrecondition(condition: .onQueue(queue))
//     …
//     let (composed, info) = FrameComposer.compose(input)        // same composer as the exporter
//     // Materialize the entire CI graph HERE. A deferred image would move the GPU wait back into AppKit.
//     guard let raster = context.createCGImage(composed, from: CGRect(origin: .zero, size: canvas),
//                                              format: .BGRA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
//                                              deferred: false) else { return nil }
