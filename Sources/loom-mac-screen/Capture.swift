import CoreMedia
import Foundation
import IOKit.pwr_mgt
import ScreenCaptureKit

/// The main display through ScreenCaptureKit, into the encoder. ScreenCaptureKit
/// sends a frame only when something on screen changed, so an idle screen
/// costs nearly nothing; the last frame is kept to answer a keyframe request
/// while nothing moves.
final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
    let queue = DispatchQueue(label: "capture", qos: .userInteractive)
    private(set) var displayID = CGMainDisplayID()
    private var stream: SCStream?
    private var display: SCDisplay?
    /// What the line to the viewer carries, as the viewer tells it (Wire.swift):
    /// each a ladder of fixed rates, begun part of the way up. When frames
    /// queue on the way they are dropped first, whole and before the encoder,
    /// so the picture stays sharp and only its rate falls (`stream`); a step
    /// down comes when that leaves too few, a step up when none were dropped
    /// for a while (`pace`). Sharp is the viewer's own pixels (2× for one that
    /// doesn't say), otherwise a pixel a point.
    enum Line: String {
        /// The Mac's own network.
        case lan
        /// Straight across the internet, or through a TURN relay.
        case wan
        /// Round by the Loom, or a viewer that never says.
        case narrow

        /// Best first.
        var steps: [Step] {
            let wide = [Step(20_000_000, 60, sharp: true), Step(12_000_000, 60, sharp: true), Step(6_000_000, 30, sharp: true), Step(3_000_000, 30, sharp: true)]
            switch self {
            case .lan: return wide + [Step(1_500_000, 30, sharp: true)]
            case .wan: return wide + [Step(1_500_000, 30, sharp: false)]
            case .narrow: return [Step(1_500_000, 30, sharp: false)]
            }
        }

        /// The step to begin on.
        var first: Int {
            switch self {
            case .lan: 1
            case .wan: 3
            case .narrow: 0
            }
        }
    }

    struct Step: Equatable {
        let rate: Int
        let fps: Int32
        let sharp: Bool
        init(_ rate: Int, _ fps: Int32, sharp: Bool) {
            self.rate = rate
            self.fps = fps
            self.sharp = sharp
        }

        /// The most a still screen's sharpening frame may quantise: finer
        /// at a higher rate, where its extra bytes cost a few milliseconds,
        /// coarser at the lowest, where a frame much over a third of a
        /// second's worth would hold up the next one behind it.
        var stillQP: Int {
            switch rate {
            case 12_000_000...: 16
            case 6_000_000...: 19
            case 3_000_000...: 22
            default: 28
            }
        }
    }

    /// Which display to show: the main one, one the viewer picked from the
    /// list, or one made for it, beside the Mac's others (so what runs on
    /// those is left as it is).
    enum Choice: Equatable {
        case auto
        case id(CGDirectDisplayID)
        case own
    }

    private var choice = Choice.auto
    /// Only this part of the display, in its points, at its own pixels; and no pointer drawn.
    private var region: CGRect?
    /// Told when the display shown, or the list, may have changed.
    var onDisplays: () -> Void = {}
    /// Whether a display of ours exists: it goes with the process, so the
    /// process stays a while longer for a viewer who comes back (main.swift).
    private(set) var holdsDisplay = false

    private var line = Line.narrow
    private var level = 0
    private var step: Step { line.steps[level] }
    private var lastStep = Date.distantPast
    /// When the viewer last fell behind without it counting yet: a step down
    /// takes a second fall, so a single stall (the line moving from a relay
    /// to a direct path as ICE finds a better one) costs nothing for good.
    private var lastFall: Date?
    /// Whether a frame would go out without queueing, and whether that is
    /// known from the viewer's acks (Server.swift).
    var clear: () -> Bool = { true }
    var acked: () -> Bool = { false }
    /// The latest picture was dropped, and is due once the line is clear.
    private var owed = false
    /// The last few seconds' frames: from the display, and those dropped.
    private var window: (since: Date, frames: Int, dropped: Int)?
    /// Windows in a row with enough frames and none dropped.
    private var good = 0
    /// No step up before this, and how long the next fall puts it off.
    private var climbAt = Date.distantPast
    private var patience: TimeInterval = 10
    /// The last step up.
    private var climbed = Date.distantPast
    /// The viewer's pixels for the virtual display, and the points it is
    /// laid out in: 1.5 pixels a point, so the Mac lays out about as on a
    /// laptop rather than a tablet (on the Duo's upper half 1252×889 points,
    /// not 939×667, at which pages took their narrow layouts).
    private var asked: (width: Int, height: Int)?
    private var wanted: (width: Int, height: Int)?
    /// Whether a viewer has sent its settings: one that says no size wants none.
    private var told = false
    private var last: CVPixelBuffer?
    /// The sharpening frame waiting for the screen to stay still; see `still()`.
    private var sharpen: DispatchWorkItem?
    /// Which start is the current one: a stop, or a start begun again,
    /// supersedes it, and a stream it still brings up is stopped at once.
    private var generation = 0
    /// The start each stream was made for: a frame from one whose start is
    /// no longer current stops it (a stop that missed it, or a stream
    /// that came up after it).
    private var made: [ObjectIdentifier: Int] = [:]
    /// What came out of the display lately, logged every few seconds.
    private var tally = (frames: 0, dropped: 0, luma: 0, since: Date())
    // While the Mac has no display of its own to show; see Virtual.swift.
    // One for the life of the process, which ends five seconds after the
    // last viewer (main.swift), taking it with it: one dropped and made
    // again in the same process lists no modes, however long after. macOS
    // takes it away in its own time, and one made while it is still
    // listed gets none either, so a new process waits for it to go: never
    // two of ours at once.
    private var virtual: VirtualDisplay?
    // Held while capturing: see `awake()`.
    private var assertion: IOPMAssertionID = 0
    private var activity: IOPMAssertionID = 0
    private let encoder: Encoder
    /// What the server did with the frames, for the log.
    var report: () -> String = { "" }
    private let onError: (String) -> Void

    init(encoder: Encoder, onError: @escaping (String) -> Void) {
        self.encoder = encoder
        self.onError = onError
    }

    /// Tried again, a second apart, up to three times: just after the Mac
    /// wakes, the display it shows can be listed yet refuse a stream.
    func start(attempt: Int = 1) {
        awake()
        let mine = queue.sync { generation += 1; return generation }
        Task {
            do {
                guard let display = try await self.display() else {
                    onError("this Mac has no display to show, and making one failed")
                    return
                }
                let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: configuration(display), delegate: self)
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                queue.sync { self.made[ObjectIdentifier(stream)] = mine }
                try await stream.startCapture()
                // A viewer that came and went at once, its start overtaken by the next one's.
                guard queue.sync(execute: { self.generation == mine }) else {
                    try? await stream.stopCapture()
                    log("dropped a stream started for a viewer since gone")
                    return
                }
                queue.async {
                    self.display = display
                    self.displayID = display.displayID
                    self.stream = stream
                    // A size asked for while this start was under way, for a display
                    // made before it (by a viewer that left at once), applies now.
                    if let a = self.asked, self.choice != .own { self.setSize(width: a.width, height: a.height) }
                    self.onDisplays()
                }
                log("capturing display \(display.displayID) (vendor \(String(CGDisplayVendorNumber(display.displayID), radix: 16))), \(display.width)x\(display.height) points")
            } catch {
                log("cannot capture: \(error)")
                if attempt < 3, queue.sync(execute: { self.generation == mine }) {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if queue.sync(execute: { self.generation == mine }) { self.start(attempt: attempt + 1) }
                    return
                }
                onError("Screen Recording is not allowed for LoomMacScreen: on the Mac, System Settings → Privacy & Security → Screen & System Audio Recording (\(error.localizedDescription))")
            }
        }
    }

    func stop() {
        queue.async {
            self.generation += 1
            self.told = false
            self.choice = .auto
            self.line = .narrow
            self.level = self.line.first
            self.window = nil
            self.good = 0
            self.patience = 10
            self.climbed = .distantPast
            self.lastStep = Date()
            self.climbAt = .distantPast
            self.lastFall = nil
            self.encoder.setBitrate(self.step.rate)
            let stream = self.stream
            self.stream = nil
            self.last = nil
            self.owed = false
            self.sharpen?.cancel()
            self.sharpen = nil
            self.encoder.stop()
            for id in [self.assertion, self.activity] where id != 0 { IOPMAssertionRelease(id) }
            self.assertion = 0
            self.activity = 0
            Task { try? await stream?.stopCapture() }
        }
    }

    /// The Mac drawing its screen while someone watches. With the lid shut on
    /// AC it sits in a dark wake: awake, but with every display off and
    /// nothing composited, so there is no frame to capture. Declaring user
    /// activity brings it to a full wake, as a key press would; the display
    /// is then kept from sleeping until the last viewer goes.
    private func awake() {
        queue.async {
            // Declared again for each viewer, under the same id, so they do
            // not pile up; released with the other when the last one goes.
            IOPMAssertionDeclareUserActivity("Loom: someone is watching the screen" as CFString, kIOPMUserActiveLocal, &self.activity)
            guard self.assertion == 0 else { return }
            IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Loom: someone is watching the screen" as CFString, &self.assertion)
        }
    }

    /// The main display, or, with none to show (the lid shut), a virtual one
    /// made for the purpose, once WindowServer lists it. A display macOS
    /// made itself for a screen-sharing session on a headless Mac (vendor
    /// "unkn", product "virt", 1920×1080 at 1×) is not one to show: ours is
    /// made all the same, and that one set to mirror it, so the desktop and
    /// its windows are on ours, at the size a viewer asked for.
    private func display() async throws -> SCDisplay? {
        // A viewer says its size and line just after it connects: a display
        // made that size, and a stream begun as it should be, rather than
        // either changed at once (a still screen sends nothing after a
        // change, so the viewer would wait for a frame that never comes).
        for _ in 0..<15 where queue.sync(execute: { !self.told }) {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let choice = queue.sync { self.choice }
        if case .id(let want) = choice, let d = content.displays.first(where: { $0.displayID == want }) { return d }
        if choice == .own {
            let want = queue.sync { self.wanted } ?? VirtualDisplay.defaultSize
            if try await hold(width: want.width, height: want.height) {
                for _ in 0..<60 {
                    try await Task.sleep(nanoseconds: 100_000_000)
                    let now = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                    // Listed, and in its 2× mode: before that it says twice the points.
                    if let d = now.displays.first(where: { Self.madeByUs($0.displayID) }), d.width == want.width { return d }
                }
                let now = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                if let d = now.displays.first(where: { Self.madeByUs($0.displayID) }) { return d }
            }
            log("no display of the viewer's own; showing the Mac's")
        }
        let ours = await MainActor.run { self.virtual?.id }
        // A display macOS has only just made can say vendor 0 for a moment.
        let real = content.displays.filter {
            $0.displayID != ours && !Self.madeByMacOS($0.displayID) && !Self.madeByUs($0.displayID) && !Self.madeForPhone($0.displayID)
                && (CGDisplayIsBuiltin($0.displayID) != 0 || CGDisplayVendorNumber($0.displayID) != 0)
        }
        if let d = real.first(where: { $0.displayID == CGMainDisplayID() }) ?? real.first {
            return d
        }
        if await MainActor.run(body: { self.virtual == nil }) {
            for i in 0..<50 where Self.anyOfOurs() {
                if i == 0 { log("waiting for the last virtual display to go") }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        let made: VirtualDisplay? = await MainActor.run {
            if self.virtual == nil {
                self.virtual = self.wanted.flatMap { VirtualDisplay(width: $0.width, height: $0.height) } ?? VirtualDisplay()
            }
            return self.virtual
        }
        guard let made else { return nil }
        queue.sync { self.holdsDisplay = true }
        for _ in 0..<30 {
            try await Task.sleep(nanoseconds: 100_000_000)
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            if let d = content.displays.first(where: { $0.displayID == made.id }) {
                await MainActor.run { made.mirror(content.displays.map(\.displayID).filter(Self.madeByMacOS)) }
                return d
            }
        }
        return nil
    }

    /// Whether macOS still lists a display of ours.
    private static func anyOfOurs() -> Bool {
        var n: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &n)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        CGGetOnlineDisplayList(n, &ids, &n)
        return ids.prefix(Int(n)).contains(where: madeByUs)
    }

    /// One of ours, the current one or one going away.
    private static func madeByUs(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(id) == VirtualDisplay.vendor && CGDisplayModelNumber(id) == VirtualDisplay.product
    }

    private static func madeForPhone(_ id: CGDirectDisplayID) -> Bool {
        VirtualDisplay.product != VirtualDisplay.phones && CGDisplayVendorNumber(id) == VirtualDisplay.vendor && CGDisplayModelNumber(id) == VirtualDisplay.phones
    }

    private static func madeByMacOS(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(id) == 0x756e_6b6e && CGDisplayModelNumber(id) == 0x7669_7274  // "unkn", "virt"
    }

    func keyframe() {
        queue.async {
            self.encoder.requestKeyframe()
            if let last = self.last {
                self.encoder.encode(last, pts: CMClockGetTime(CMClockGetHostTimeClock()))
                self.still()
            }
        }
    }

    /// The viewer's line; see `Line`.
    func setLine(_ l: Line) {
        queue.async {
            self.told = true
            guard l != self.line else { return }
            self.line = l
            self.level = self.line.first
            self.window = nil
            self.good = 0
            self.patience = 10
            self.climbed = .distantPast
            self.lastStep = Date()
            self.climbAt = .distantPast
            self.lastFall = nil
            self.encoder.setBitrate(self.step.rate)
            log("line \(l): \(self.describe(self.step))")
            self.refit()
        }
    }

    private func describe(_ s: Step) -> String {
        "\(Double(s.rate) / 1e6) Mbps, \(s.fps) frames/s, \(s.sharp ? "sharp" : "a pixel a point")"
    }

    /// A viewer's own size for the virtual display, in its pixels. Only a
    /// display made for the purpose changes; a real one stays as it is.
    func setSize(width: Int, height: Int) {
        queue.async {
            let points = (width: width * 2 / 3, height: height * 2 / 3)
            guard points.width > 0, points.height > 0 else { return }
            self.asked = (width, height)
            self.wanted = points
            Task { @MainActor in
                guard let virtual = self.virtual, self.displayID == virtual.id, virtual.size != points else { return }
                // Refused, it stays as it is (never a second one beside it), and the next size tries again.
                guard virtual.resize(width: points.width, height: points.height) else {
                    log("virtual display \(virtual.id) stays \(virtual.size.width)x\(virtual.size.height)")
                    return
                }
                self.restart()
            }
        }
    }

    /// Which display to show; for `.own`, its size in points (shown at 2×).
    func choose(_ c: Choice, points: (width: Int, height: Int)? = nil) {
        queue.async {
            let changed = c != self.choice
            self.choice = c
            var resized = false
            if c == .own, let p = points, p.width > 0, p.height > 0 {
                resized = self.holding.map { $0 != p } ?? false
                self.wanted = p
                self.asked = (p.width * 2, p.height * 2)
            }
            if changed || resized { self.restartIfRunning() }
        }
    }

    /// A viewer's own display, held by a process of its own (this program
    /// with `--hold-display`, main.swift): one made in this process once it
    /// has been capturing lists no modes, while a fresh process's always
    /// does. Another size is another process, after the last has gone; it
    /// goes when this one does, its stdin closing.
    private var holder: Process?
    private var holding: (width: Int, height: Int)?

    private func hold(width: Int, height: Int) async throws -> Bool {
        if let holder, holder.isRunning, let holding, holding == (width, height) { return true }
        if let holder, holder.isRunning {
            holder.terminate()
            for _ in 0..<50 where Self.anyOfOurs() { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        p.arguments = ["--hold-display", String(width), String(height)] + (VirtualDisplay.product == VirtualDisplay.phones ? ["phone"] : [])
        p.standardInput = Pipe()
        p.standardError = FileHandle.standardError
        do { try p.run() } catch {
            log("cannot start the display's holder: \(error)")
            return false
        }
        queue.sync {
            self.holder = p
            self.holding = (width, height)
            self.holdsDisplay = true
        }
        return true
    }

    /// Before the first start there is nothing to begin again: the start
    /// under way reads the choice itself.
    private func restartIfRunning() {
        queue.async { if self.stream != nil { self.restart() } }
    }

    /// The Mac's displays, for a viewer to pick from.
    func list() -> [[String: Any]] {
        var n: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &n)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        CGGetOnlineDisplayList(n, &ids, &n)
        let current = displayID
        return ids.prefix(Int(n)).filter { (!Self.madeByMacOS($0) || n == 1) && !Self.madeForPhone($0) }.map { id in
            let b = CGDisplayBounds(id)
            let name = Self.madeByUs(id) ? "own" : CGDisplayIsBuiltin(id) != 0 ? "built-in" : CGDisplayIsMain(id) != 0 ? "main" : "display"
            return ["id": Int(id), "name": name, "width": Int(b.width), "height": Int(b.height), "current": id == current]
        }
    }

    /// The stream again, on the display as it now is.
    private func restart() {
        queue.async {
            let stream = self.stream
            self.stream = nil
            Task {
                try? await stream?.stopCapture()
                self.start()
            }
        }
    }

    /// A viewer fell behind: the line's next step down, if it has one, on the
    /// second fall within half a minute (each at least four seconds after the
    /// one before and after the last step, while what was queued drains).
    func behind() {
        queue.async {
            let now = Date()
            guard self.level < self.line.steps.count - 1, now.timeIntervalSince(self.lastStep) >= 4 else { return }
            guard let fall = self.lastFall, (4...30).contains(now.timeIntervalSince(fall)) else {
                if self.lastFall.map({ now.timeIntervalSince($0) >= 4 }) ?? true { self.lastFall = now }
                log("viewer fell behind; the next fall within 30 s steps down")
                return
            }
            self.lastFall = nil
            self.move(to: self.level + 1)
        }
    }

    /// Another step of the line's ladder. On the queue.
    private func move(to next: Int) {
        guard next != level, line.steps.indices.contains(next) else { return }
        let was = step
        let now = Date()
        if next > level {
            // A step up that did not hold: longer before the next try each
            // time, to five minutes. A line that got worse by itself: soon.
            patience = now.timeIntervalSince(climbed) < 20 ? min(patience * 2, 300) : 10
            climbAt = now.addingTimeInterval(patience)
            climbed = .distantPast
        } else {
            climbed = now
        }
        level = next
        lastStep = now
        good = 0
        window = nil
        encoder.setBitrate(step.rate)
        log("encoder now \(describe(step))")
        if step.fps != was.fps || step.sharp != was.sharp { refit() }
    }

    /// Counts a frame from the display, and every three seconds of them says
    /// whether the step still fits: down when dropping left under 15 frames a
    /// second and under six in ten of what the screen gave, up after two windows without a
    /// drop. A screen that barely changes says nothing either way. On the queue.
    private func pace(dropped: Bool) {
        let now = Date()
        // The keyframe a start or a new size begins with is a burst of its own.
        guard now.timeIntervalSince(lastStep) >= 2 else { return }
        var w = window ?? (since: now, frames: 0, dropped: 0)
        w.frames += 1
        if dropped { w.dropped += 1 }
        window = w
        let elapsed = now.timeIntervalSince(w.since)
        guard elapsed >= 3 else { return }
        window = nil
        guard acked() else { return }
        let offered = Double(w.frames) / elapsed, sent = Double(w.frames - w.dropped) / elapsed
        if w.dropped > 0 {
            good = 0
            if offered >= 8, sent < min(15, offered * 0.6) { move(to: level + 1) }
        } else if offered >= 5 {
            good += 1
            if good >= 2, now >= climbAt { move(to: level - 1) }
        }
    }

    /// The line may be clear again: the picture dropped last goes out, if no
    /// newer one has.
    func cleared() {
        queue.async {
            guard self.owed, self.stream != nil, let last = self.last, self.clear() else { return }
            self.owed = false
            self.encoder.encode(last, pts: CMClockGetTime(CMClockGetHostTimeClock()))
            self.still()
        }
    }

    /// The stream's size and frame rate as they now should be. On the queue.
    /// Another part of the display. A still screen may send nothing after the
    /// change, so with no frame of the new size soon the stream is begun again.
    func show(_ r: CGRect) {
        queue.async {
            guard r != self.region else { return }
            self.region = r
            self.last = nil
            self.sharpen?.cancel()
            self.refit()
            self.queue.asyncAfter(deadline: .now() + 0.35) {
                if self.last == nil, self.region == r, self.stream != nil { self.restart() }
            }
        }
    }

    /// The display being shown, once it is.
    var showing: CGDirectDisplayID? { queue.sync { stream == nil ? nil : displayID } }

    private func refit() {
        guard let stream, let display else { return }
        stream.updateConfiguration(configuration(display)) { error in
            if let error { log("cannot change the stream: \(error)") }
        }
    }

    private func configuration(_ display: SCDisplay) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        // Sharp, ours at the viewer's own pixels (macOS draws it at 2× and
        // scales down), any other at 2×; otherwise a pixel a point. Even, as
        // H.264 wants.
        let step = self.step
        // Its own pixels are what its mode says: a display at 1× (a dummy
        // plug, a software one) has no more than its points, and doubling
        // them only costs. A pixel a point stops at 1920 across: through the
        // Loom, more than that is bytes the line hasn't got.
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        var size = step.sharp
            ? (mode?.pixelWidth ?? display.width * 2, mode?.pixelHeight ?? display.height * 2)
            : (display.width, display.height)
        if step.sharp, let asked, Self.madeByUs(display.displayID) { size = asked }
        if !step.sharp, size.0 > 1920 { size = (1920, size.1 * 1920 / size.0) }
        if let region {
            let k = step.sharp ? 2.0 : 1.25
            size = (Int(region.width * k), Int(region.height * k))
            c.sourceRect = region
        }
        c.width = size.0 / 2 * 2
        c.height = size.1 / 2 * 2
        c.minimumFrameInterval = CMTime(value: 1, timescale: step.fps)
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.showsCursor = region == nil
        c.queueDepth = 4
        return c
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        if let g = made[ObjectIdentifier(stream)], g != generation {
            made[ObjectIdentifier(stream)] = nil
            log("stopping a stream left running")
            Task { try? await stream.stopCapture() }
            return
        }
        guard type == .screen, sample.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = info.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = sample.imageBuffer else { return }
        // A frame that says nothing in it changed is not encoded.
        if let dirty = info.first?[.dirtyRects] as? [Any], dirty.isEmpty, last != nil { return }
        // Of the part shown before.
        if let region, abs(Double(CVPixelBufferGetWidth(pixels)) / Double(CVPixelBufferGetHeight(pixels)) - region.width / region.height) > 0.02 { return }
        last = pixels
        count(pixels)
        owed = !clear()
        pace(dropped: owed)
        if owed {
            tally.dropped += 1
            return
        }
        encoder.encode(pixels, pts: sample.presentationTimeStamp)
        still()
    }

    /// The screen sharpened once it stops moving. A moving screen is coded
    /// for the line, and text in it goes soft; 300 ms after the last change
    /// the same picture is coded once more, as a P-frame under a fine QP
    /// ceiling, which carries only what the soft one lost. Any change
    /// before then puts it off again, so it costs nothing while things move.
    ///
    /// Right after a keyframe that spent more than a frame's share of the
    /// line (the first one, on wan and narrow) the low-latency rate control
    /// drops it, and goes on dropping any frame of the same picture, keyframe
    /// or not, however long after: its budget comes back with frames, not
    /// time (seen 2026-12-10). The first change, a cursor moved, mends it.
    /// On the queue.
    private func still() {
        sharpen?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, let last = self.last, self.stream != nil else { return }
            self.sharpen = nil
            // Sent once clear, and sharpened after that.
            guard self.clear() else { return self.owed = true }
            self.encoder.encode(last, pts: CMClockGetTime(CMClockGetHostTimeClock()), finest: self.step.stillQP)
        }
        sharpen = item
        queue.asyncAfter(deadline: .now() + 0.3, execute: item)
    }

    /// Frames a second and their mean brightness (0–255, from a grid of the
    /// luma plane), every five seconds: a black screen tells on itself here.
    private func count(_ pixels: CVPixelBuffer) {
        tally.frames += 1
        if tally.frames % 10 == 1 {
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            if let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) {
                let w = CVPixelBufferGetWidthOfPlane(pixels, 0), h = CVPixelBufferGetHeightOfPlane(pixels, 0)
                let row = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
                let y = base.assumingMemoryBound(to: UInt8.self)
                var sum = 0
                for i in 1...16 { for j in 1...16 { sum += Int(y[h * i / 17 * row + w * j / 17]) } }
                tally.luma = sum / 256
            }
            CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
        }
        let elapsed = Date().timeIntervalSince(tally.since)
        guard elapsed >= 5 else { return }
        log("display \(displayID): \(Int(Double(tally.frames) / elapsed)) frames/s, \(tally.dropped) dropped, luma \(tally.luma), \(CVPixelBufferGetWidth(pixels))x\(CVPixelBufferGetHeight(pixels)); encoder \(encoder.tally()) at \(Double(encoder.bitrate) / 1e6) Mbps; \(report())")
        tally = (0, 0, tally.luma, Date())
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("capture stopped: \(error)")
        queue.async { if self.stream === stream { self.stream = nil } }
        onError("the capture stopped: \(error.localizedDescription)")
    }
}
