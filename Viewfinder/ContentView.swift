import SwiftUI
import AVFoundation
import CoreMotion
import Vision
import CoreImage.CIFilterBuiltins

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var isAuthorized = false
    @State private var isDenied = false
    @State private var camera = Camera()
    @State private var motion = Motion()
    @State private var shot: Shot?
    @State private var isCapturing = false
    @State private var isModelReady = false

    // What the user sees and what the shutter takes: always replaced together.
    @State private var shown: LiveResult?
    @State private var candidate: LiveResult?   // newest result that did not match `shown` (while still)
    @State private var unmatched = 0            // updates in a row that did not match `shown`
    @State private var hold = 0.0               // 0...1, how long the phone has held still on the object
    @State private var stillSince: Double?      // start of the current still period, nil while moving

    var body: some View {
        Group {
            if isAuthorized {
                ZStack {
                    if let shot {
                        WhiteningView(photo: shot.photo, selection: shot.selection, tintOpacity: shot.tintOpacity) {
                            self.shot = nil
                        }
                    } else {
                        CameraPreview(camera: camera)
                            .ignoresSafeArea()

                        GeometryReader { geometry in
                            ZStack {
                                if let tint = shown?.mask?.tint {
                                    // Same scaledToFill + clip layout as the preview.
                                    Color.clear
                                        .overlay {
                                            Image(uiImage: tint)
                                                .resizable()
                                                .scaledToFill()
                                        }
                                        .clipped()
                                        .opacity(tintOpacity)
                                }

                                CrosshairIcon()
                                    .position(crosshairCenter(in: geometry.size))
                                    .opacity(isCapturing ? 0 : 1)
                            }
                            .task(id: scenePhase == .active) {
                                await runFrameLoop(viewSize: geometry.size)
                            }
                            .task(id: scenePhase == .active) {
                                await runMotion()
                            }
                        }
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)

                        VStack {
                            Spacer()
                            Button(action: shoot) {
                                ShutterButton()
                            }
                            .buttonStyle(.plain)
                            .disabled(shown == nil || isCapturing)
                            .accessibilityLabel("Take photo")
                            .padding(.bottom, 24)
                        }
                    }
                }
                // Once per launch: kept out of the camera branch so the photo screen doesn't cancel it.
                .task {
                    switch await InstanceTinter.modelStatus() {
                    case .ready:
                        isModelReady = true
                    case .unavailable:
                        break
                    case .needsDownload:
                        isModelReady = await InstanceTinter.downloadModel()
                    }
                }
            } else if isDenied {
                Text("Camera access denied")
            } else {
                Color.black.ignoresSafeArea()
            }
        }
        .task {
            await requestAccessIfNeeded()
        }
    }

    /// Live tint opacity, on top of the tint's own 50% red.
    private var tintOpacity: Double {
        Live.tintBaseOpacity + Live.tintHoldOpacity * hold
    }

    // MARK: - Live mask

    private func clearLive() {
        shown = nil
        candidate = nil
        unmatched = 0
        hold = 0
    }

    /// One segmentation at a time on the newest frame, at most `Live.maxUpdatesPerSecond`.
    /// Runs without the model too (frames without a mask), so the shutter always works.
    /// Cancelled when the camera screen goes away or the app is not active.
    private func runFrameLoop(viewSize: CGSize) async {
        clearLive()
        guard scenePhase == .active else { return }

        let crosshair = crosshairCenter(in: viewSize)
        let minInterval = Duration.seconds(1 / Live.maxUpdatesPerSecond)
        var nextStart = ContinuousClock.now
        for await frame in camera.frames() {
            let start = ContinuousClock.now
            if start < nextStart { continue }   // drop frames until the next slot
            nextStart = start + minInterval

            let update = await InstanceTinter.live(
                frame: frame, viewSize: viewSize, crosshair: crosshair, useModel: isModelReady,
                shown: shown?.mask?.thumb, candidate: candidate?.mask?.thumb)
            if Task.isCancelled { return }
            if isCapturing { continue }   // the shutter froze what is shown
            accept(update)
        }
    }

    /// Decides what is shown. While moving: the newest result. While still: keeps the shown
    /// result until the new ones agree with each other, so the selection doesn't flip.
    private func accept(_ update: LiveUpdate) {
        let new = update.result
        guard stillSince != nil, shown?.mask != nil else {
            show(new)
            return
        }
        if new.mask != nil, update.matchesShown {
            show(new)
            return
        }

        unmatched += 1
        let agreesWithCandidate = candidate.map { ($0.mask == nil && new.mask == nil) || update.matchesCandidate } ?? false
        if agreesWithCandidate || unmatched >= Live.unmatchedLimit {
            show(new)
            hold = 0
        } else {
            candidate = new
        }
    }

    private func show(_ result: LiveResult) {
        shown = result
        candidate = nil
        unmatched = 0
        if result.mask == nil { hold = 0 }
    }

    /// Tracks stillness and drives `hold` from each motion sample, using real elapsed time.
    private func runMotion() async {
        stillSince = nil
        var last: Double?
        for await sample in motion.samples() {
            let dt = last.map { sample.time - $0 } ?? 0
            last = sample.time

            if sample.rate < Live.stillRotationRate {
                if stillSince == nil { stillSince = sample.time }
            } else {
                stillSince = nil
            }

            var newHold = 0.0
            if let shown, shown.mask != nil {
                newHold = hold
                if let stillSince {
                    // Sample times and frame times are both seconds on the system uptime clock.
                    if CMTimeGetSeconds(shown.frame.timestamp) > stillSince {
                        newHold = min(1, hold + dt / Live.holdRiseTime)
                    }
                } else {
                    newHold = max(0, hold - dt / Live.holdFallTime)
                }
            }
            if newHold != hold { hold = newHold }
        }
    }

    // MARK: - Shutter

    /// Opens the whitening screen with the shown result: no new photo, no new segmentation.
    private func shoot() {
        guard let result = shown, !isCapturing else { return }
        isCapturing = true
        Task {
            if let capture = await InstanceTinter.capture(result) {
                shot = Shot(photo: UIImage(cgImage: capture.image), selection: capture.selection, tintOpacity: tintOpacity)
                clearLive()
            }
            isCapturing = false
        }
    }

    private func requestAccessIfNeeded() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            isAuthorized = true
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            isAuthorized = granted
            isDenied = !granted
        default:
            isDenied = true
        }
    }
}

/// All tuning numbers of the live mask.
private nonisolated enum Live {
    static let quality = GenerateIterativeSegmentationRequest.QualityLevel.balanced
    static let maxUpdatesPerSecond = 5.0
    static let tintScale = 1.0 / 3             // tint size relative to the frame
    static let compareScale = 1.0 / 8          // mask comparison size relative to the frame
    static let maskThreshold = 128             // gray value (0...255) from which a mask pixel is object
    static let maxScreenCoverage = 0.35        // larger masks are walls, tables, floors: no mask
    static let matchIoU = 0.7                  // masks match from this intersection / union
    static let unmatchedLimit = 4              // updates in a row without a match, then the newest is shown
    static let stillRotationRate = 0.15        // rad/s, below this the phone is still
    static let motionHz = 30.0
    static let holdRiseTime = 1.5              // s, hold 0 to 1 while still
    static let holdFallTime = 0.3              // s, hold 1 to 0 while moving
    static let tintBaseOpacity = 0.15          // live tint opacity at hold 0
    static let tintHoldOpacity = 0.85          // added at hold 1
}

/// Rotation-rate samples at `Live.motionHz`. Without device motion the phone counts as always
/// still, sampled by a timer.
private nonisolated struct MotionSample: Sendable {
    let time: Double   // s, system uptime clock
    let rate: Double   // rad/s
}

private nonisolated final class Motion: @unchecked Sendable {
    private let manager = CMMotionManager()

    func samples() -> AsyncStream<MotionSample> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            if manager.isDeviceMotionAvailable {
                manager.deviceMotionUpdateInterval = 1 / Live.motionHz
                manager.startDeviceMotionUpdates(to: OperationQueue()) { motion, _ in
                    guard let motion else { return }
                    let r = motion.rotationRate
                    continuation.yield(MotionSample(time: motion.timestamp, rate: (r.x * r.x + r.y * r.y + r.z * r.z).squareRoot()))
                }
                continuation.onTermination = { [manager] _ in manager.stopDeviceMotionUpdates() }
            } else {
                let timer = Task {
                    while !Task.isCancelled {
                        continuation.yield(MotionSample(time: ProcessInfo.processInfo.systemUptime, rate: 0))
                        try? await Task.sleep(for: .seconds(1 / Live.motionHz))
                    }
                }
                continuation.onTermination = { _ in timer.cancel() }
            }
        }
    }
}

/// A mask as a small 0/1 grid, for comparing and measuring.
private nonisolated struct MaskThumb: Sendable {
    let width: Int
    let height: Int
    let bits: [UInt8]

    /// Intersection / union with `other`; 0 if the sizes differ or both are empty.
    func iou(_ other: MaskThumb) -> Double {
        guard width == other.width, height == other.height else { return 0 }
        var both = 0, either = 0
        for i in 0..<bits.count {
            if bits[i] != 0 || other.bits[i] != 0 { either += 1 }
            if bits[i] != 0 && other.bits[i] != 0 { both += 1 }
        }
        return either == 0 ? 0 : Double(both) / Double(either)
    }

    /// Share of the normalized `area` (0...1 in both axes) covered by the mask.
    func coverage(of area: CGRect) -> Double {
        let x0 = Int((area.minX * Double(width)).rounded()), x1 = Int((area.maxX * Double(width)).rounded())
        let y0 = Int((area.minY * Double(height)).rounded()), y1 = Int((area.maxY * Double(height)).rounded())
        guard x1 > x0, y1 > y0 else { return 0 }
        var count = 0
        for y in y0..<y1 {
            for x in x0..<x1 where bits[y * width + x] != 0 { count += 1 }
        }
        return Double(count) / Double((x1 - x0) * (y1 - y0))
    }
}

/// The mask of one frame.
private nonisolated struct LiveMask: Sendable {
    let mask: CGImage    // gray mask from Vision, white = object
    let tint: UIImage    // 50% red overlay at about 1/3 of the frame size
    let thumb: MaskThumb
}

/// A frame and its optional mask. The frame's timestamp is its capture time.
private nonisolated struct LiveResult: Sendable {
    let frame: CameraFrame
    let mask: LiveMask?
}

private nonisolated struct LiveUpdate: Sendable {
    let result: LiveResult
    let matchesShown: Bool
    let matchesCandidate: Bool
}

/// The frozen frame handed to the whitening screen.
private struct Shot {
    let photo: UIImage
    let selection: InstanceTinter.Selection?
    let tintOpacity: Double   // opacity of the live tint at the moment of the shot
}

/// Crosshair position, shared by the crosshair and the whitening center.
/// `size` must come from a full-screen (ignoresSafeArea) geometry.
private func crosshairCenter(in size: CGSize) -> CGPoint {
    CGPoint(x: size.width / 2, y: size.height / 2 - size.height * 0.05)
}

/// Vision seed for the crosshair on an image of `pixelSize` shown scaledToFill in `viewSize`,
/// or nil if the crosshair is off the image.
private nonisolated func seedPoint(crosshair: CGPoint, viewSize: CGSize, pixelSize: CGSize) -> NormalizedPoint? {
    // Crosshair in image pixels, undoing the scaledToFill scale and center crop.
    let scale = max(viewSize.width / pixelSize.width, viewSize.height / pixelSize.height)
    let offsetX = (viewSize.width - pixelSize.width * scale) / 2
    let offsetY = (viewSize.height - pixelSize.height * scale) / 2
    let px = (crosshair.x - offsetX) / scale
    let py = (crosshair.y - offsetY) / scale
    guard px >= 0, py >= 0, px < pixelSize.width, py < pixelSize.height else { return nil }

    // Vision's normalized coordinates have a lower-left origin, so flip y.
    return NormalizedPoint(x: px / pixelSize.width, y: 1 - py / pixelSize.height)
}

/// After the shot: the red tint rises from its live opacity to full, the object stays highlighted,
/// dissolves with the fill, pauses, then the photo is veiled in soft white, edges first and the
/// crosshair point last, over 10 s. With no selection, the whitening starts at once.
/// The ambient track fades in as the whitening ends and loops until the tap.
/// Faint clouds pulse on the white with the sound.
private struct WhiteningView: View {
    let photo: UIImage
    let selection: InstanceTinter.Selection?
    let onTap: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var player: AVAudioPlayer?
    @State private var progress: CGFloat = 0
    @State private var patch: UIImage?
    @State private var tintOpacity: Double

    init(photo: UIImage, selection: InstanceTinter.Selection?, tintOpacity: Double, onTap: @escaping () -> Void) {
        self.photo = photo
        self.selection = selection
        self.onTap = onTap
        _tintOpacity = State(initialValue: tintOpacity)
    }

    private let tintFadeIn = 0.3       // s, tint rises from its live opacity to full
    private let highlightPause = 1.5   // s, object stays highlighted, fade-in included
    private let dissolveTime = 5.5     // s, object fades away
    private let emptyPause = 1.0       // s, photo without the object
    private let whitenTime = 10.0      // s, photo turns white
    private let soundLead = 3.0        // s, sound starts this long before full white
    private let soundFadeIn = 8.0      // s, sound rises to full volume
    private let soundFadeOut = 1.0     // s, sound fades after the tap

    var body: some View {
        GeometryReader { geometry in
            let center = crosshairCenter(in: geometry.size)

            ZStack {
                photoLayer

                if let selection {
                    filled(selection.tint)
                        .opacity(tintOpacity)
                }

                WhiteVeil(
                    progress: Double(progress),
                    center: UnitPoint(x: center.x / geometry.size.width, y: center.y / geometry.size.height)
                )

                Clouds(player: player)
                    .opacity(progress)
            }
            .task {
                if let selection {
                    async let fill = InstanceTinter.vanish(selection)      // runs during the pause
                    withAnimation(.easeOut(duration: tintFadeIn)) { tintOpacity = 1 }
                    try? await Task.sleep(for: .seconds(highlightPause))
                    let result = await fill
                    if Task.isCancelled { return }

                    // One animation for both, so the red and the object fade as one.
                    let fadeTime = result == nil ? 1 : dissolveTime   // no fill: only the red fades
                    withAnimation(.easeInOut(duration: fadeTime)) {
                        tintOpacity = 0
                        patch = result
                    }
                    try? await Task.sleep(for: .seconds(fadeTime + emptyPause))
                    if Task.isCancelled { return }
                }

                withAnimation(.linear(duration: whitenTime)) { progress = 1 }
                try? await Task.sleep(for: .seconds(whitenTime - soundLead))
                if Task.isCancelled { return }
                startSound()
            }
        }
        .ignoresSafeArea()
        .statusBarHidden()
        .contentShape(Rectangle())
        .onTapGesture {
            stopSound()
            onTap()
        }
        .onChange(of: scenePhase) {
            // The system pauses playback when the app leaves the screen.
            if scenePhase == .active { player?.play() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Return to camera")
        .accessibilityAddTraits(.isButton)
    }

    /// Fades the track in and loops it. Plays in silent mode and pauses other apps' audio.
    private func startSound() {
        guard let url = Bundle.main.url(forResource: "ambient", withExtension: "mp3"),
              let player = try? AVAudioPlayer(contentsOf: url)
        else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback)
        try? session.setActive(true)
        player.numberOfLoops = -1
        player.isMeteringEnabled = true   // drives the clouds
        player.volume = 0
        player.play()
        player.setVolume(1, fadeDuration: soundFadeIn)
        self.player = player
    }

    /// Fades out over the camera screen, then lets other apps' audio resume.
    private func stopSound() {
        guard let player else { return }
        player.setVolume(0, fadeDuration: soundFadeOut)
        Task {
            try? await Task.sleep(for: .seconds(soundFadeOut))
            player.stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    /// The photo with the fill (if any) on top, same layout for both.
    private var photoLayer: some View {
        ZStack {
            filled(photo)

            if let patch {
                filled(patch)
                    .transition(.opacity)
            }
        }
    }

    /// Same scaledToFill + clip layout for the photo, fill and tint, so they stay aligned.
    private func filled(_ image: UIImage) -> some View {
        Color.clear
            .overlay {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            }
            .clipped()
    }
}

/// White gradient that closes in from the screen edges to `center`. Clear at progress 0, solid white at 1.
private struct WhiteVeil: View, Animatable {
    var progress: Double
    let center: UnitPoint

    // Width of the soft edge relative to the center-to-corner distance. Larger = softer.
    private let softness = 1.2

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        EllipticalGradient(
            stops: (0...16).map { i in
                let distance = Double(i) / 16
                let x = min(max((distance - 1 + progress * (1 + softness)) / softness, 0), 1)
                return Gradient.Stop(color: .white.opacity(x * x * (3 - 2 * x)), location: distance)
            },
            center: center,
            startRadiusFraction: 0,
            endRadiusFraction: hypot(max(center.x, 1 - center.x), max(center.y, 1 - center.y))
        )
    }
}

/// Faint cloud shade for the white screen: deeper as the sound swells, a slow breath without sound.
private struct Clouds: View {
    let player: AVAudioPlayer?
    @State private var swell = Swell()

    private let calm = 0.03    // darkest shade when quiet, 0...1
    private let full = 0.08    // darkest shade at full swell

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
            let level = swell.level(at: timeline.date, player: player)
            Color.black
                .colorEffect(ShaderLibrary.clouds(
                    .float(swell.start.distance(to: timeline.date)),
                    .float(calm + (full - calm) * level)
                ))
        }
    }
}

/// Smoothed loudness, 0...1. A plain class: it is stepped once per frame, not observed.
private final class Swell {
    let start = Date.now
    private var last = Date.now
    private var level = 0.0

    private let quiet = -55.0, loud = -30.0   // dB, range of the ambient track
    private let smoothing = 1.0               // s, larger = softer response
    private let breath = 8.0                  // s, one pulse without sound

    func level(at date: Date, player: AVAudioPlayer?) -> Double {
        let target: Double
        if let player {
            player.updateMeters()
            target = min(max((Double(player.averagePower(forChannel: 0)) - quiet) / (loud - quiet), 0), 1)
        } else {
            target = 0.5 - 0.5 * cos(start.distance(to: date) / breath * 2 * .pi)
        }
        level += (target - level) * (1 - exp(-max(0, last.distance(to: date)) / smoothing))
        last = date
        return level
    }
}

private nonisolated enum InstanceTinter {
    nonisolated struct Selection: Sendable {
        let image: CGImage   // upright photo
        let mask: CGImage    // gray mask, white = object
        let tint: UIImage    // 50% red overlay, photo pixel size
    }

    private nonisolated(unsafe) static let ciContext = CIContext()

    enum ModelStatus: Sendable { case ready, needsDownload, unavailable }

    @concurrent
    static func modelStatus() async -> ModelStatus {
        let request = GenerateIterativeSegmentationRequest(seedPoint: NormalizedPoint(x: 0.5, y: 0.5))
        switch await request.assetStatus {
        case .ready: return .ready
        case .error: return .unavailable
        default: return .needsDownload
        }
    }

    /// True if the model is ready afterwards.
    @concurrent
    static func downloadModel() async -> Bool {
        let request = GenerateIterativeSegmentationRequest(seedPoint: NormalizedPoint(x: 0.5, y: 0.5))
        do {
            try await request.downloadAssets()
            return true
        } catch {
            return false
        }
    }

    /// One live update for a video frame: segments at the crosshair (a new request per frame, run
    /// directly on the pixel buffer), draws the tint and compares the mask with `shown` and
    /// `candidate`. No mask if the model isn't used, the request fails or finds nothing, or the
    /// mask covers too much of the visible screen (a wall, table or floor).
    /// `viewSize` is the full-screen size the frame is shown in with scaledToFill.
    @concurrent
    static func live(frame: CameraFrame, viewSize: CGSize, crosshair: CGPoint, useModel: Bool,
                     shown: MaskThumb?, candidate: MaskThumb?) async -> LiveUpdate {
        let none = LiveUpdate(result: LiveResult(frame: frame, mask: nil), matchesShown: false, matchesCandidate: false)
        let frameSize = CGSize(width: CVPixelBufferGetWidth(frame.pixelBuffer), height: CVPixelBufferGetHeight(frame.pixelBuffer))
        guard useModel,
              let seed = seedPoint(crosshair: crosshair, viewSize: viewSize, pixelSize: frameSize)
        else { return none }

        let request = GenerateIterativeSegmentationRequest(seedPoint: seed)
        request.qualityLevel = Live.quality
        guard let observation = try? await request.perform(on: frame.pixelBuffer),
              let mask = try? observation.cgImage,
              let thumb = thumb(of: mask, frameSize: frameSize)
        else { return none }

        // Visible part of the frame under scaledToFill, normalized to the frame.
        let scale = max(viewSize.width / frameSize.width, viewSize.height / frameSize.height)
        let visibleW = viewSize.width / scale / frameSize.width
        let visibleH = viewSize.height / scale / frameSize.height
        let visible = CGRect(x: (1 - visibleW) / 2, y: (1 - visibleH) / 2, width: visibleW, height: visibleH)
        guard thumb.coverage(of: visible) <= Live.maxScreenCoverage else { return none }

        let tintSize = CGSize(width: (frameSize.width * Live.tintScale).rounded(), height: (frameSize.height * Live.tintScale).rounded())
        guard let tint = redTint(of: mask, size: tintSize) else { return none }

        return LiveUpdate(
            result: LiveResult(frame: frame, mask: LiveMask(mask: mask, tint: tint, thumb: thumb)),
            matchesShown: shown.map { thumb.iou($0) >= Live.matchIoU } ?? false,
            matchesCandidate: candidate.map { thumb.iou($0) >= Live.matchIoU } ?? false)
    }

    /// The mask as a 0/1 grid at `Live.compareScale` of the frame (the mask covers the whole frame).
    private static func thumb(of mask: CGImage, frameSize: CGSize) -> MaskThumb? {
        let width = max(1, Int((frameSize.width * Live.compareScale).rounded()))
        let height = max(1, Int((frameSize.height * Live.compareScale).rounded()))
        guard let gray = grayPixels(of: mask, width: width, height: height) else { return nil }
        return MaskThumb(width: width, height: height, bits: gray.map { Int($0) >= Live.maskThreshold ? 1 : 0 })
    }

    private static func grayPixels(of image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? pixels : nil
    }

    struct Capture: Sendable {
        let image: CGImage
        let selection: Selection?
    }

    /// Full-size frozen frame and, if the shown result has a mask, its selection. The pixels are
    /// copied out of the camera buffer, so the buffer can be released afterwards.
    @concurrent
    static func capture(_ result: LiveResult) async -> Capture? {
        let ciImage = CIImage(cvPixelBuffer: result.frame.pixelBuffer)
        guard let image = ciContext.createCGImage(ciImage, from: ciImage.extent, format: .RGBA8,
                                                  colorSpace: CGColorSpace(name: CGColorSpace.displayP3))
        else { return nil }

        guard let live = result.mask,
              let tint = redTint(of: live.mask, size: CGSize(width: image.width, height: image.height))
        else { return Capture(image: image, selection: nil) }
        return Capture(image: image, selection: Selection(image: image, mask: live.mask, tint: tint))
    }

    /// 50% red where the gray mask is white, clear elsewhere, `size` pixels. The mask is scaled to
    /// `size` first (it may have a lower resolution but covers the whole image), then blended.
    private static func redTint(of maskCGImage: CGImage, size: CGSize) -> UIImage? {
        let width = Int(size.width), height = Int(size.height)
        guard width > 0, height > 0,
              let pixels = grayPixels(of: maskCGImage, width: width, height: height)
        else { return nil }
        let scaledMask = pixels.withUnsafeBytes { buffer -> CGImage? in
            guard let provider = CGDataProvider(data: Data(buffer) as CFData) else { return nil }
            return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                           space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                           provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
        guard let scaledMask else { return nil }

        let maskImage = CIImage(cgImage: scaledMask)
        let filter = CIFilter.blendWithMask()
        filter.inputImage = CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 0.5)).cropped(to: maskImage.extent)
        filter.backgroundImage = CIImage(color: .clear).cropped(to: maskImage.extent)
        filter.maskImage = maskImage
        guard let output = filter.outputImage,
              let result = ciContext.createCGImage(output, from: maskImage.extent)
        else { return nil }
        return UIImage(cgImage: result)
    }

    // MARK: - Vanish (PatchMatch fill)

    private static let patchRadius = 3   // 7x7 patches

    /// Returns a transparent, photo-size image holding a fill for the selected object (opaque
    /// inside the object's area, soft-edged), or nil if the fill is impossible.
    @concurrent
    static func vanish(_ selection: Selection) async -> UIImage? {
        var rng: UInt32 = 1
        let photoW = selection.image.width
        let photoH = selection.image.height
        let p3 = CGColorSpace(name: CGColorSpace.displayP3)

        // 1. Mask at photo size, object = value >= 128, and its bounding box.
        guard let grayContext = CGContext(data: nil, width: photoW, height: photoH, bitsPerComponent: 8,
                                          bytesPerRow: photoW, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let grayData = grayContext.data
        else { return nil }
        grayContext.draw(selection.mask, in: CGRect(x: 0, y: 0, width: photoW, height: photoH))
        let gray = grayData.assumingMemoryBound(to: UInt8.self)
        var minX = photoW, minY = photoH, maxX = -1, maxY = -1
        for y in 0..<photoH {
            let row = gray + y * photoW
            for x in 0..<photoW where row[x] >= 128 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                maxY = y
            }
        }
        guard maxX >= 0 else { return nil }

        // 2. Crop: bounding box grown by 0.4 x its longer side (at least 24 px), clamped.
        let grow = max(24, Int((0.4 * Double(max(maxX - minX + 1, maxY - minY + 1))).rounded()))
        let cropX = max(0, minX - grow)
        let cropY = max(0, minY - grow)
        let cropW = min(photoW, maxX + 1 + grow) - cropX
        let cropH = min(photoH, maxY + 1 + grow) - cropY
        let cropRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)
        guard let cropped = selection.image.cropping(to: cropRect),
              let maskFull = grayContext.makeImage(),
              let maskCropped = maskFull.cropping(to: cropRect)
        else { return nil }

        // 3. Work size: longer side <= 256, never scaled up.
        let workScale = min(1, 256 / Double(max(cropW, cropH)))
        let workW = max(1, Int((Double(cropW) * workScale).rounded()))
        let workH = max(1, Int((Double(cropH) * workScale).rounded()))
        let scaleX = Double(workW) / Double(cropW)
        let scaleY = Double(workH) / Double(cropH)

        // 4. Crop in Display P3: full size (kept for the output) and work size.
        guard let fullContext = rgbaContext(cropW, cropH, p3),
              let fullData = fullContext.data,
              let workContext = rgbaContext(workW, workH, p3),
              let workData = workContext.data,
              let maskContext = CGContext(data: nil, width: workW, height: workH, bitsPerComponent: 8,
                                          bytesPerRow: workW, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let maskData = maskContext.data
        else { return nil }
        fullContext.draw(cropped, in: CGRect(x: 0, y: 0, width: cropW, height: cropH))
        workContext.interpolationQuality = .high
        workContext.draw(cropped, in: CGRect(x: 0, y: 0, width: workW, height: workH))
        maskContext.interpolationQuality = .high
        maskContext.draw(maskCropped, in: CGRect(x: 0, y: 0, width: workW, height: workH))
        let full = fullData.assumingMemoryBound(to: UInt8.self)
        let work = workData.assumingMemoryBound(to: UInt8.self)
        let workMask = maskData.assumingMemoryBound(to: UInt8.self)

        var image = [Float](repeating: 0, count: 3 * workW * workH)
        for i in 0..<(workW * workH) {
            for c in 0..<3 { image[3 * i + c] = Float(work[4 * i + c]) / 255 }
        }

        // 5. Hole: work pixels at least half covered, dilated by 5 px (round).
        var covered = [UInt8](repeating: 0, count: workW * workH)
        for i in 0..<(workW * workH) where workMask[i] >= 128 { covered[i] = 1 }
        let hole0 = dilate(covered, workW, workH, radius: 5)
        var hx0 = workW, hy0 = workH, hx1 = -1, hy1 = -1
        for y in 0..<workH {
            for x in 0..<workW where hole0[y * workW + x] != 0 {
                hx0 = min(hx0, x); hx1 = max(hx1, x)
                hy0 = min(hy0, y); hy1 = max(hy1, y)
            }
        }
        guard hx1 >= 0 else { return nil }

        // 6. Pyramid.
        var levelW = [workW], levelH = [workH]
        var levelImage = [image], levelHole = [hole0]
        var holeSide = min(hx1 - hx0 + 1, hy1 - hy0 + 1)
        while min(levelW.last ?? 0, levelH.last ?? 0) > 40 && holeSide > 6 {
            let (w, h) = (levelW[levelW.count - 1], levelH[levelH.count - 1])
            let (nw, nh) = (w / 2, h / 2)
            let (img, hole) = (levelImage[levelImage.count - 1], levelHole[levelHole.count - 1])
            var nImage = [Float](repeating: 0, count: 3 * nw * nh)
            var nHole = [UInt8](repeating: 0, count: nw * nh)
            for y in 0..<nh {
                for x in 0..<nw {
                    var any: UInt8 = 0
                    for dy in 0..<2 {
                        for dx in 0..<2 {
                            let s = (2 * y + dy) * w + 2 * x + dx
                            any |= hole[s]
                            for c in 0..<3 { nImage[3 * (y * nw + x) + c] += img[3 * s + c] * 0.25 }
                        }
                    }
                    nHole[y * nw + x] = any
                }
            }
            levelW.append(nw); levelH.append(nh)
            levelImage.append(nImage); levelHole.append(nHole)
            holeSide /= 2
        }

        // 7. Coarsest to finest.
        var result: [Float] = []
        var resultNNF: [Int] = []
        for l in stride(from: levelW.count - 1, through: 0, by: -1) {
            if Task.isCancelled { return nil }
            let w = levelW[l], h = levelH[l]
            let hole = levelHole[l]
            var a = levelImage[l]
            var nnf = [Int](repeating: -1, count: w * h)
            var have = false
            if l == levelW.count - 1 {
                guard hole.contains(0) else { return nil }
                fillInward(&a, hole, w, h)
            } else {
                let pw = levelW[l + 1], ph = levelH[l + 1]
                for y in 0..<h {
                    for x in 0..<w where hole[y * w + x] != 0 {
                        let fx = max(0, min(Float(pw - 1), (Float(x) + 0.5) * Float(pw) / Float(w) - 0.5))
                        let fy = max(0, min(Float(ph - 1), (Float(y) + 0.5) * Float(ph) / Float(h) - 0.5))
                        let x0 = Int(fx), y0 = Int(fy)
                        let x1 = min(x0 + 1, pw - 1), y1 = min(y0 + 1, ph - 1)
                        let tx = fx - Float(x0), ty = fy - Float(y0)
                        for c in 0..<3 {
                            let top = result[3 * (y0 * pw + x0) + c] * (1 - tx) + result[3 * (y0 * pw + x1) + c] * tx
                            let bottom = result[3 * (y1 * pw + x0) + c] * (1 - tx) + result[3 * (y1 * pw + x1) + c] * tx
                            a[3 * (y * w + x) + c] = top * (1 - ty) + bottom * ty
                        }
                        let q = resultNNF[min(y / 2, ph - 1) * pw + min(x / 2, pw - 1)]
                        if q >= 0 {
                            let s = (q / pw * 2 + y % 2) * w + min(q % pw * 2 + x % 2, w - 1)
                            nnf[y * w + x] = s >= w * h ? -1 : s
                        }
                    }
                }
                have = true
            }
            let conf = confidence(hole, w, h)
            let filled = a.withUnsafeMutableBufferPointer { ap in
                hole.withUnsafeBufferPointer { hp in
                    conf.withUnsafeBufferPointer { cp in
                        nnf.withUnsafeMutableBufferPointer { np in
                            fillLevel(ap.baseAddress!, hp.baseAddress!, cp.baseAddress!, w, h,
                                      np.baseAddress!, have, &rng)
                        }
                    }
                }
            }
            guard filled else { return nil }
            result = a
            resultNNF = nnf
        }
        if Task.isCancelled { return nil }

        // 8. Output at full crop resolution, reusing the finest nnf so the patch keeps the grain.
        var alphaWork = dilate(hole0, workW, workH, radius: 2).map { Float($0) }
        blur(&alphaWork, workW, workH)

        guard let outContext = rgbaContext(cropW, cropH, p3),
              let outData = outContext.data
        else { return nil }
        let out = outData.assumingMemoryBound(to: UInt8.self)

        for Y in 0..<cropH {
            let v = max(0, min(Double(workH - 1), (Double(Y) + 0.5) * scaleY - 0.5))
            let y0 = Int(v), y1 = min(y0 + 1, workH - 1)
            let ty = Float(v - Double(y0))
            for X in 0..<cropW {
                let u = max(0, min(Double(workW - 1), (Double(X) + 0.5) * scaleX - 0.5))
                let x0 = Int(u), x1 = min(x0 + 1, workW - 1)
                let tx = Float(u - Double(x0))

                var alpha: Float = 0
                for k in 0..<4 {
                    let nx = k & 1 == 0 ? x0 : x1, ny = k < 2 ? y0 : y1
                    let wgt = (k & 1 == 0 ? 1 - tx : tx) * (k < 2 ? 1 - ty : ty)
                    alpha += wgt * alphaWork[ny * workW + nx]
                }
                if alpha <= 0 { continue }

                var r: Float = 0, g: Float = 0, b: Float = 0, total: Float = 0
                var fallback: (Float, Float, Float) = (0, 0, 0)
                for k in 0..<4 {
                    let nx = k & 1 == 0 ? x0 : x1, ny = k < 2 ? y0 : y1
                    let wgt = (k & 1 == 0 ? 1 - tx : tx) * (k < 2 ? 1 - ty : ty)
                    if wgt <= 0 { continue }
                    let n = ny * workW + nx
                    fallback.0 += wgt * result[3 * n]
                    fallback.1 += wgt * result[3 * n + 1]
                    fallback.2 += wgt * result[3 * n + 2]

                    var sx = X, sy = Y
                    if hole0[n] != 0 {
                        let s = resultNNF[n]
                        if s < 0 || nx < 3 || ny < 3 || nx >= workW - 3 || ny >= workH - 3 { continue }
                        sx = X + Int((Double(s % workW - nx) / scaleX).rounded())
                        sy = Y + Int((Double(s / workW - ny) / scaleY).rounded())
                        if sx < 0 || sy < 0 || sx >= cropW || sy >= cropH { continue }
                    }
                    let p = 4 * (sy * cropW + sx)
                    r += wgt * Float(full[p]) / 255
                    g += wgt * Float(full[p + 1]) / 255
                    b += wgt * Float(full[p + 2]) / 255
                    total += wgt
                }
                if total > 0 {
                    r /= total; g /= total; b /= total
                } else {
                    (r, g, b) = fallback
                }

                let o = 4 * (Y * cropW + X)
                let a = min(alpha, 1)
                out[o] = UInt8(max(0, min(255, (r * a * 255).rounded())))
                out[o + 1] = UInt8(max(0, min(255, (g * a * 255).rounded())))
                out[o + 2] = UInt8(max(0, min(255, (b * a * 255).rounded())))
                out[o + 3] = UInt8(max(0, min(255, (a * 255).rounded())))
            }
        }

        // Draw at the crop's position into a transparent photo-size context; the photo is never redrawn.
        guard let patchImage = outContext.makeImage(),
              let finalContext = rgbaContext(photoW, photoH, p3)
        else { return nil }
        finalContext.draw(patchImage, in: CGRect(x: cropX, y: photoH - cropY - cropH, width: cropW, height: cropH))
        guard let final = finalContext.makeImage() else { return nil }
        return UIImage(cgImage: final)
    }

    private static func rgbaContext(_ w: Int, _ h: Int, _ space: CGColorSpace?) -> CGContext? {
        guard let space else { return nil }
        return CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                         space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    /// Grows the 0/1 mask by a round structuring element of `radius` px.
    private static func dilate(_ mask: [UInt8], _ w: Int, _ h: Int, radius: Int) -> [UInt8] {
        var offsets: [(Int, Int)] = []
        for dy in -radius...radius {
            for dx in -radius...radius where dx * dx + dy * dy <= radius * radius { offsets.append((dx, dy)) }
        }
        var result = mask
        for y in 0..<h {
            for x in 0..<w where mask[y * w + x] != 0 {
                for (dx, dy) in offsets {
                    let nx = x + dx, ny = y + dy
                    if nx >= 0 && ny >= 0 && nx < w && ny < h { result[ny * w + nx] = 1 }
                }
            }
        }
        return result
    }

    /// Separable gaussian blur, sigma 1.5 px, edges clamped.
    private static func blur(_ values: inout [Float], _ w: Int, _ h: Int) {
        let radius = 4
        var kernel = (-radius...radius).map { Float(exp(-Double($0 * $0) / (2 * 1.5 * 1.5))) }
        let sum = kernel.reduce(0, +)
        kernel = kernel.map { $0 / sum }
        var temp = values
        for y in 0..<h {
            for x in 0..<w {
                var s: Float = 0
                for k in -radius...radius { s += kernel[k + radius] * values[y * w + max(0, min(w - 1, x + k))] }
                temp[y * w + x] = s
            }
        }
        for y in 0..<h {
            for x in 0..<w {
                var s: Float = 0
                for k in -radius...radius { s += kernel[k + radius] * temp[max(0, min(h - 1, y + k)) * w + x] }
                values[y * w + x] = s
            }
        }
    }

    /// Fills the hole inward from its border: unfilled pixels with a filled 3x3 neighbour take the
    /// average of those neighbours (read from the previous pass), until none are left.
    private static func fillInward(_ a: inout [Float], _ hole: [UInt8], _ w: Int, _ h: Int) {
        var filled = hole.map { $0 == 0 }
        var remaining = hole.reduce(0) { $0 + ($1 != 0 ? 1 : 0) }
        while remaining > 0 {
            let previous = a
            let wasFilled = filled
            var progress = 0
            for y in 0..<h {
                for x in 0..<w where !wasFilled[y * w + x] {
                    var sum: (Float, Float, Float) = (0, 0, 0)
                    var count: Float = 0
                    for dy in -1...1 {
                        for dx in -1...1 {
                            let nx = x + dx, ny = y + dy
                            guard nx >= 0, ny >= 0, nx < w, ny < h, wasFilled[ny * w + nx] else { continue }
                            let n = 3 * (ny * w + nx)
                            sum.0 += previous[n]; sum.1 += previous[n + 1]; sum.2 += previous[n + 2]
                            count += 1
                        }
                    }
                    if count > 0 {
                        let i = 3 * (y * w + x)
                        a[i] = sum.0 / count; a[i + 1] = sum.1 / count; a[i + 2] = sum.2 / count
                        filled[y * w + x] = true
                        progress += 1
                    }
                }
            }
            if progress == 0 { break }
            remaining -= progress
        }
    }

    /// 1.3^-(distance to the nearest non-hole pixel, capped at 40), via a two-pass chamfer distance.
    private static func confidence(_ hole: [UInt8], _ w: Int, _ h: Int) -> [Float] {
        var d = hole.map { $0 != 0 ? Float(1e9) : 0 }
        for y in 0..<h {
            for x in 0..<w {
                var v = d[y * w + x]
                if x > 0 { v = min(v, d[y * w + x - 1] + 1) }
                if y > 0 {
                    v = min(v, d[(y - 1) * w + x] + 1)
                    if x > 0 { v = min(v, d[(y - 1) * w + x - 1] + 1.4) }
                    if x < w - 1 { v = min(v, d[(y - 1) * w + x + 1] + 1.4) }
                }
                d[y * w + x] = v
            }
        }
        for y in stride(from: h - 1, through: 0, by: -1) {
            for x in stride(from: w - 1, through: 0, by: -1) {
                var v = d[y * w + x]
                if x < w - 1 { v = min(v, d[y * w + x + 1] + 1) }
                if y < h - 1 {
                    v = min(v, d[(y + 1) * w + x] + 1)
                    if x < w - 1 { v = min(v, d[(y + 1) * w + x + 1] + 1.4) }
                    if x > 0 { v = min(v, d[(y + 1) * w + x - 1] + 1.4) }
                }
                d[y * w + x] = v
            }
        }
        return d.map { Float(pow(1.3, Double(-min($0, 40)))) }
    }

    /// Squared RGB difference of two patches; stops early once >= best.
    private static func patchDistance(_ a: UnsafePointer<Float>, _ w: Int, _ t: Int, _ s: Int, _ best: Float) -> Float {
        let r = patchRadius
        var d: Float = 0
        for j in -r...r {
            let p = a + 3 * (t + j * w - r)
            let q = a + 3 * (s + j * w - r)
            for i in 0..<(3 * (2 * r + 1)) {
                let e = p[i] - q[i]
                d += e * e
            }
            if d >= best { return d }
        }
        return d
    }

    /// Fills one pyramid level in place. Returns false if there is no usable source patch.
    /// a: RGB floats 0...1. hole: 1 = fill. conf: confidence per pixel.
    /// nnf: per pixel, index of the source patch it copies, -1 = none yet.
    /// have: false at the coarsest level, true when nnf was upsampled from the previous level.
    private static func fillLevel(_ a: UnsafeMutablePointer<Float>, _ hole: UnsafePointer<UInt8>,
                                  _ conf: UnsafePointer<Float>, _ w: Int, _ h: Int,
                                  _ nnf: UnsafeMutablePointer<Int>, _ have: Bool, _ rng: inout UInt32) -> Bool {
        let r = patchRadius
        let n = w * h
        var ns = 0
        let ok = UnsafeMutablePointer<UInt8>.allocate(capacity: n)    // valid source
        let tg = UnsafeMutablePointer<UInt8>.allocate(capacity: n)    // patch touches the hole
        let src = UnsafeMutablePointer<Int>.allocate(capacity: n)
        let D = UnsafeMutablePointer<Float>.allocate(capacity: n)
        let acc = UnsafeMutablePointer<Float>.allocate(capacity: 4 * n)
        ok.initialize(repeating: 0, count: n)
        tg.initialize(repeating: 0, count: n)
        src.initialize(repeating: 0, count: n)
        D.initialize(repeating: 0, count: n)
        acc.initialize(repeating: 0, count: 4 * n)
        defer {
            ok.deallocate(); tg.deallocate(); src.deallocate(); D.deallocate(); acc.deallocate()
        }

        func rnd() -> UInt32 {
            rng ^= rng << 13
            rng ^= rng >> 17
            rng ^= rng << 5
            return rng
        }

        func tryCandidate(_ i: Int, _ c: Int) {
            if c >= 0 && c < n && ok[c] != 0 {
                let d = patchDistance(a, w, i, c, D[i])
                if d < D[i] {
                    D[i] = d
                    nnf[i] = c
                }
            }
        }

        if h > 2 * r && w > 2 * r {
            for y in r..<(h - r) {
                for x in r..<(w - r) {
                    var c: UInt8 = 0
                    let i = y * w + x
                    for j in -r...r {
                        for k in -r...r { c |= hole[i + j * w + k] }
                    }
                    if c != 0 {
                        tg[i] = 1
                    } else {
                        ok[i] = 1
                        src[ns] = i
                        ns += 1
                    }
                }
            }
        }
        guard ns > 0 else { return false }

        for i in 0..<n where tg[i] != 0 && (nnf[i] < 0 || ok[nnf[i]] == 0) {
            nnf[i] = src[Int(rnd() % UInt32(ns))]
        }

        // e == -1: vote only, so a new level starts from real copied pixels, not upsampled blur.
        for e in (have ? -1 : 0)..<6 {
            if e >= 0 {
                for i in 0..<n where tg[i] != 0 { D[i] = patchDistance(a, w, i, nnf[i], 1e30) }
                for p in 0..<3 {
                    let st = p & 1 != 0 ? -1 : 1
                    for k in 0..<n {
                        let i = st > 0 ? k : n - 1 - k
                        if tg[i] == 0 { continue }
                        if tg[i - st] != 0 { tryCandidate(i, nnf[i - st] + st) }              // propagate
                        if tg[i - st * w] != 0 { tryCandidate(i, nnf[i - st * w] + st * w) }
                        var radius = max(w, h)                                                 // random search
                        while radius >= 1 {
                            let sx = nnf[i] % w + Int(rnd() % UInt32(2 * radius + 1)) - radius
                            let sy = nnf[i] / w + Int(rnd() % UInt32(2 * radius + 1)) - radius
                            if sx >= 0 && sy >= 0 && sx < w && sy < h { tryCandidate(i, sy * w + sx) }
                            radius /= 2
                        }
                    }
                }
            }
            acc.update(repeating: 0, count: 4 * n)                                             // vote
            for i in 0..<n where tg[i] != 0 {
                let wt = conf[i] * (exp(-D[i] / 1.47) + 1e-6)
                for j in -r...r {
                    for k in -r...r {
                        if e == 5 && (j != 0 || k != 0) { continue }   // last pass: plain copy, keeps it sharp
                        let t = i + j * w + k, q = nnf[i] + j * w + k
                        if hole[t] == 0 { continue }
                        for c in 0..<3 { acc[4 * t + c] += wt * a[3 * q + c] }
                        acc[4 * t + 3] += wt
                    }
                }
            }
            for i in 0..<n where hole[i] != 0 && acc[4 * i + 3] > 0 {
                for c in 0..<3 { a[3 * i + c] = acc[4 * i + c] / acc[4 * i + 3] }
            }
        }
        return true
    }
}

private struct ShutterButton: View {
    var body: some View {
        ZStack {
            Circle()
                .stroke(.white, lineWidth: 4)
                .frame(width: 72, height: 72)
            Circle()
                .fill(.white)
                .frame(width: 60, height: 60)
        }
    }
}

private struct CrosshairIcon: View {
    var body: some View {
        ZStack {
            Capsule()
                .frame(width: 9, height: 40)
                .offset(y: -26)
            Capsule()
                .frame(width: 9, height: 40)
                .offset(y: 26)
            Capsule()
                .frame(width: 37, height: 9)
                .offset(x: -25, y: -0.5)
            Capsule()
                .frame(width: 37, height: 9)
                .offset(x: 25, y: -0.5)
        }
        .foregroundStyle(.white)
        .frame(width: 87, height: 92)
    }
}

#Preview {
    ContentView()
}
