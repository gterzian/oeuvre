import CoreGraphics
import Foundation

struct Capture: @unchecked Sendable {
    var image: CGImage
    var png: Data
    var grid: GridDescriptor
    var viewport: CGSize
    var step: Int
    var caption: String
    var settlement: ObservationConfidence = .unavailable
}

enum SettlementKind: String, Codable, Sendable {
    case engineQuiescent
    case visibleChange
    case fixedWait
    case noComposition
    case deadline
}

struct ObservationConfidence: Codable, Sendable, Equatable {
    var settlement: SettlementKind
    var confidence: String
    var observedAt: Date
    var waitedSeconds: TimeInterval
    var compositionCount: Int
    var navigationCount: Int

    static var unavailable: ObservationConfidence {
        ObservationConfidence(
            settlement: .noComposition,
            confidence: "low",
            observedAt: Date(),
            waitedSeconds: 0,
            compositionCount: 0,
            navigationCount: 0
        )
    }

    var caption: String {
        let evidence: String
        switch settlement {
        case .engineQuiescent:
            evidence = "settled by engine quiescence, confidence=high"
        case .visibleChange:
            evidence = "settled after visible change, confidence=high"
        case .fixedWait:
            evidence = "capture after fixed wait, confidence=medium"
        case .noComposition:
            evidence = "no composition observed before deadline, confidence=low"
        case .deadline:
            evidence =
                "capture after settle deadline, confidence=low; page still active"
        }
        let age = max(0, Int(Date().timeIntervalSince(observedAt) * 1000))
        return "\(evidence), age=\(age)ms"
    }
}

/// Opt-in composition tracing. Set `AGENT_BROWSER_TRACE_LAYERS=1` to see each
/// composition's layer count in the app log.
private let traceComposition = ProcessInfo.processInfo.environment["AGENT_BROWSER_TRACE_LAYERS"] != nil

/// Whether captions carry the grid overlay. `AGENT_BROWSER_GRID=0` turns it
/// off so a run can compare the page alone against the gridded capture.
private let drawGrid = ProcessInfo.processInfo.environment["AGENT_BROWSER_GRID"] != "0"

/// Composes captures from the layer store, draws the grid, and owns the
/// capture points: after a batch, on a `capture` call and at the end of a
/// `wait`. It is the only place that grants rendering opportunities while a
/// task runs.
final class CaptureService: @unchecked Sendable {
    let store: LayerStore
    weak var engine: EngineBridge?
    private let lock = NSLock()
    private var lastBase: CGImage?
    private var lastBaseGeneration = -1
    private var baseGrid: GridDescriptor
    private var activeGrid: GridDescriptor
    private var lastCaptureMark = 0
    private var navigationMark = 0
    private var recent: [Capture] = []
    /// Whether captures draw the grid and pointer. The desktop protocol reads
    /// position from that overlay; the mobile protocol's prompt has no such
    /// vocabulary and sees the bare screenshot.
    private var overlayEnabled = true

    /// Where the pointer is. Every pointer action moves it and every capture
    /// draws it, so the model sees where its last batch landed.
    let pointer: Pointer

    init(store: LayerStore, engine: EngineBridge, grid: GridDescriptor) {
        self.store = store
        self.engine = engine
        self.baseGrid = grid
        self.activeGrid = grid
        self.lastCaptureMark = store.changeMark
        self.pointer = Pointer(position: Pointer.middle(of: grid))
    }

    var grid: GridDescriptor {
        lock.withLock { activeGrid }
    }

    var recentCaptures: [Capture] {
        lock.withLock { recent }
    }

    func noteNavigation() {
        lock.withLock { navigationMark += 1 }
    }

    func updateViewport(_ size: CGSize, grid: GridDescriptor) {
        store.setViewport(size)
        lock.withLock {
            baseGrid = grid
            activeGrid = grid
        }
    }

    func setOverlayEnabled(_ enabled: Bool) {
        lock.withLock { overlayEnabled = enabled }
    }

    /// Puts the pointer back on the middle cell. A task starts there, as the
    /// first capture after launch does, because the pointer survives between
    /// batches: a task that inherited the previous task's pointer would be
    /// measured against the previous run's last click instead of the page.
    func resetPointer() {
        let grid = self.grid
        pointer.move(to: Pointer.middle(of: grid), within: grid.origin)
    }

    // MARK: - Capture points

    /// After a batch of actions. The caller has already applied the batch; one
    /// opportunity starts the render, and the settling loop follows queued
    /// updates and animations to their quiet point.
    func captureAfterActions(step: Int, timeout: TimeInterval = 10) async -> Capture {
        let outcome = await settle(timeout: timeout)
        return await makeCapture(step: step, region: nil, evidence: outcome)
    }

    /// A `capture` call. Reuses the last composition when no change is marked.
    func captureNow(step: Int, region: CGRect?, frames: Int, frameInterval: TimeInterval = 0.12) async -> [Capture] {
        let count = max(1, min(frames, 6))
        let regionalGrid = region.map { self.grid.refined(region: $0) }
        if count > 1 {
            var captures: [Capture] = []
            for index in 0..<count {
                let evidence = await settle(timeout: 2)
                captures.append(
                    await makeCapture(
                        step: step,
                        region: region,
                        evidence: evidence,
                        regionalGrid: regionalGrid
                    )
                )
                if index < count - 1 {
                    try? await Task.sleep(for: .seconds(frameInterval))
                }
            }
            return captures
        }
        var evidence: ObservationConfidence
        if store.changeMark > lastCaptureMark {
            evidence = await settle(timeout: 5)
        } else {
            evidence = ObservationConfidence(
                settlement: .engineQuiescent,
                confidence: "high",
                observedAt: Date(),
                waitedSeconds: 0,
                compositionCount: store.currentGeneration,
                navigationCount: lock.withLock { navigationMark }
            )
        }
        return [
            await makeCapture(
                step: step,
                region: region,
                evidence: evidence,
                regionalGrid: regionalGrid
            )
        ]
    }

    func wait(milliseconds: Int, step: Int) async -> Capture {
        if milliseconds > 0 {
            try? await Task.sleep(for: .milliseconds(milliseconds))
        }
        var evidence = await settle(timeout: 10)
        evidence.settlement =
            evidence.settlement == .engineQuiescent ? .fixedWait : evidence.settlement
        evidence.confidence =
            evidence.settlement == .fixedWait ? "medium" : evidence.confidence
        return await makeCapture(step: step, region: nil, evidence: evidence)
    }

    /// `wait` with `until: change`: no opportunity is granted while waiting.
    /// A `request_next_frame` callback settles the tab; a visible difference
    /// from the last capture ends the wait.
    func waitUntilChange(maxMilliseconds: Int, step: Int) async -> (Capture, Bool) {
        let baseline = ImageSupport.hash(currentBaseImage())
        let deadline = Date().addingTimeInterval(Double(maxMilliseconds) / 1000)
        var seenMark = store.changeMark
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
            guard store.changeMark > seenMark else { continue }
            seenMark = store.changeMark
            _ = await settle(timeout: 3)
            let image = currentBaseImage()
            if ImageSupport.hash(image) != baseline {
                let evidence = ObservationConfidence(
                    settlement: .visibleChange,
                    confidence: "high",
                    observedAt: Date(),
                    waitedSeconds: Date().timeIntervalSince(deadline.addingTimeInterval(
                        -Double(maxMilliseconds) / 1000
                    )),
                    compositionCount: store.currentGeneration,
                    navigationCount: lock.withLock { navigationMark }
                )
                return (
                    await makeCapture(step: step, region: nil, evidence: evidence),
                    true
                )
            }
        }
        let evidence = ObservationConfidence(
            settlement: .deadline,
            confidence: "low",
            observedAt: Date(),
            waitedSeconds: Double(maxMilliseconds) / 1000,
            compositionCount: store.currentGeneration,
            navigationCount: lock.withLock { navigationMark }
        )
        return (
            await makeCapture(step: step, region: nil, evidence: evidence),
            false
        )
    }

    // MARK: - Settling

    func settle(timeout: TimeInterval = 10) async -> ObservationConfidence {
        guard let engine else {
            return ObservationConfidence(
                settlement: .noComposition,
                confidence: "low",
                observedAt: Date(),
                waitedSeconds: 0,
                compositionCount: store.currentGeneration,
                navigationCount: lock.withLock { navigationMark }
            )
        }
        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        var lastGeneration = store.currentGeneration
        var grantedMark = store.changeMark
        var sawComposition = store.currentGeneration > 0
        var quietStart = Date()
        var lastActivity = Date()
        var lastNavigationMark = navigationMark
        engine.frameNeeded()
        while Date() < deadline {
            let generation = store.currentGeneration
            if generation != lastGeneration {
                lastGeneration = generation
                sawComposition = true
                quietStart = Date()
                lastActivity = Date()
            }
            let mark = store.changeMark
            if mark > grantedMark {
                grantedMark = mark
                engine.frameNeeded()
                quietStart = Date()
                lastActivity = Date()
            }
            let navigation = navigationMark
            if navigation != lastNavigationMark {
                lastNavigationMark = navigation
                quietStart = Date()
                lastActivity = Date()
            }
            let elapsed = Date().timeIntervalSince(start)
            if sawComposition, elapsed > 0.2, Date().timeIntervalSince(quietStart) > 0.16 {
                return ObservationConfidence(
                    settlement: .engineQuiescent,
                    confidence: "high",
                    observedAt: Date(),
                    waitedSeconds: elapsed,
                    compositionCount: store.currentGeneration,
                    navigationCount: navigationMark
                )
            }
            if !sawComposition, Date().timeIntervalSince(lastActivity) > 1.0 {
                return ObservationConfidence(
                    settlement: .noComposition,
                    confidence: "low",
                    observedAt: Date(),
                    waitedSeconds: Date().timeIntervalSince(start),
                    compositionCount: store.currentGeneration,
                    navigationCount: navigationMark
                )
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return ObservationConfidence(
            settlement: .deadline,
            confidence: "low",
            observedAt: Date(),
            waitedSeconds: Date().timeIntervalSince(start),
            compositionCount: store.currentGeneration,
            navigationCount: lock.withLock { navigationMark }
        )
    }

    // MARK: - Composition

    func currentBaseImage() -> CGImage {
        lock.lock()
        let generation = store.currentGeneration
        if lastBaseGeneration == generation, let lastBase {
            lock.unlock()
            return lastBase
        }
        lock.unlock()
        let layers = store.snapshot()
        let viewport = store.viewportSize
        if traceComposition {
            let withImages = layers.filter { $0.image != nil }.count
            AgentLog.write(
                "compose generation=\(generation) layers=\(layers.count) with-images=\(withImages) viewport=\(Int(viewport.width))x\(Int(viewport.height))"
            )
        }
        let image = Compositor.compose(layers: layers, viewport: viewport)
            ?? emptyImage(size: viewport)
        lock.lock()
        lastBase = image
        lastBaseGeneration = generation
        lock.unlock()
        return image
    }

    func screenshotPNG() -> Data? {
        guard let image = currentBaseImage() as CGImage? else { return nil }
        return ImageSupport.pngData(image)
    }

    private func makeCapture(
        step: Int,
        region: CGRect?,
        evidence: ObservationConfidence,
        regionalGrid: GridDescriptor? = nil
    ) async -> Capture {
        let viewport = store.viewportSize
        let base = currentBaseImage()
        let descriptor: GridDescriptor
        let image: CGImage
        if let region {
            let refined = regionalGrid ?? lock.withLock { activeGrid.refined(region: region) }
            descriptor = refined
            image = cropAndScale(base, region: refined.origin, scale: 2, grid: refined, viewport: viewport)
        } else {
            descriptor = lock.withLock { baseGrid }
            let mark = pointer.position
            let drawsOverlay = lock.withLock { overlayEnabled }
            image = drawsOverlay
                ? overlay(base, grid: descriptor, viewport: viewport, pointer: mark)
                : base
        }
        let png = ImageSupport.pngData(image) ?? Data()
        let coordinateContract: String
        if let region {
            coordinateContract =
                "regional capture: refined action grid maps region x=\(Int(region.minX)), y=\(Int(region.minY)), w=\(Int(region.width)), h=\(Int(region.height)) into the viewport; this descriptor is authoritative for the next action batch"
        } else {
            coordinateContract =
                "viewport action grid is authoritative for the next action batch"
        }
        let caption =
            "Step \(step), \(descriptor.caption), viewport \(Int(viewport.width)) by \(Int(viewport.height)) points; \(coordinateContract); \(evidence.caption)"
        let capture = Capture(
            image: image,
            png: png,
            grid: descriptor,
            viewport: viewport,
            step: step,
            caption: caption,
            settlement: evidence
        )
        lock.withLock {
            activeGrid = descriptor
            lastCaptureMark = store.changeMark
            recent.append(capture)
            if recent.count > 8 { recent.removeFirst(recent.count - 8) }
        }
        return capture
    }

    private func overlay(
        _ image: CGImage,
        grid: GridDescriptor,
        viewport: CGSize,
        pointer: CGPoint?
    ) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        )
        guard let context = CGContext(
            data: nil,
            width: Int(viewport.width.rounded()),
            height: Int(viewport.height.rounded()),
            bitsPerComponent: 8,
            bytesPerRow: Int(viewport.width.rounded()) * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else { return image }
        context.draw(image, in: CGRect(origin: .zero, size: viewport))
        GridOverlay.draw(
            on: context,
            image: image,
            grid: grid,
            viewport: viewport,
            pointer: pointer
        )
        return context.makeImage() ?? image
    }

    private func cropAndScale(
        _ image: CGImage,
        region: CGRect,
        scale: CGFloat,
        grid: GridDescriptor,
        viewport: CGSize
    ) -> CGImage {
        let clipped = region.intersection(CGRect(origin: .zero, size: viewport))
        let width = max(1, Int((clipped.width * scale).rounded()))
        let height = max(1, Int((clipped.height * scale).rounded()))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        )
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else { return image }
        // The composed image uses a bottom-left CoreGraphics origin. Crop in
        // top-left points and convert the y edge for the CG draw.
        let source = clipped
        if let cropped = image.cropping(to: source) {
            context.interpolationQuality = .high
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        if drawGrid {
            let local = GridDescriptor(
                origin: CGRect(x: 0, y: 0, width: width, height: height),
                columns: grid.columns,
                rows: grid.rows
            )            // The crop is drawn at `scale`, so the pointer moves with it.
            let mark = pointer.position
            let localPointer = clipped.contains(mark)
                ? CGPoint(x: (mark.x - clipped.minX) * scale, y: (mark.y - clipped.minY) * scale)
                : nil
            GridOverlay.draw(
                on: context,
                image: context.makeImage() ?? image,
                grid: local,
                viewport: CGSize(width: width, height: height),
                pointer: localPointer
            )
        }
        return context.makeImage() ?? image
    }

    private func emptyImage(size: CGSize) -> CGImage {
        let width = max(1, Int(size.width))
        let height = max(1, Int(size.height))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        )
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        )!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }
}
