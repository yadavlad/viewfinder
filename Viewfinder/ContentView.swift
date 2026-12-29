import SwiftUI
import AVFoundation
import Vision
import CoreImage.CIFilterBuiltins

struct ContentView: View {
    @State private var isAuthorized = false
    @State private var isDenied = false
    @State private var camera = Camera()
    @State private var photo: UIImage?
    @State private var isCapturing = false

    var body: some View {
        Group {
            if isAuthorized {
                ZStack {
                    if let photo {
                        WhiteningView(photo: photo) {
                            self.photo = nil
                        }
                    } else {
                        CameraPreview(camera: camera)
                            .ignoresSafeArea()

                        GeometryReader { geometry in
                            CrosshairIcon()
                                .position(crosshairCenter(in: geometry.size))
                        }
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)

                        VStack {
                            Spacer()
                            Button {
                                isCapturing = true
                                Task {
                                    photo = await camera.capture()
                                    isCapturing = false
                                }
                            } label: {
                                ShutterButton()
                            }
                            .buttonStyle(.plain)
                            .disabled(isCapturing)
                            .accessibilityLabel("Take photo")
                            .padding(.bottom, 24)
                        }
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

/// Crosshair position, shared by the crosshair and the whitening center.
/// `size` must come from a full-screen (ignoresSafeArea) geometry.
private func crosshairCenter(in size: CGSize) -> CGPoint {
    CGPoint(x: size.width / 2, y: size.height / 2 - size.height * 0.05)
}

/// After the shot: highlights the object under the crosshair (red tint), pauses, dissolves it with
/// the fill, pauses, then veils the photo in soft white, edges first and the crosshair last, over
/// 10 s. With no object found, the whitening starts at once.
private struct WhiteningView: View {
    let photo: UIImage
    let onTap: () -> Void
    @State private var progress: CGFloat = 0
    @State private var tint: UIImage?
    @State private var patch: UIImage?
    @State private var tintOpacity = 1.0
    @State private var isProcessing = true

    private let highlightPause = 1.5   // s, object stays highlighted, fade-in included
    private let dissolveTime = 5.5     // s, object fades away
    private let emptyPause = 1.0       // s, photo without the object

    var body: some View {
        GeometryReader { geometry in
            let center = crosshairCenter(in: geometry.size)

            ZStack {
                photoLayer

                if let tint {
                    filled(tint)
                        .opacity(tintOpacity)
                        .transition(.opacity)
                }

                WhiteVeil(
                    progress: Double(progress),
                    center: UnitPoint(x: center.x / geometry.size.width, y: center.y / geometry.size.height)
                )

                CrosshairIcon()
                    .position(center)
                    .opacity(1 - progress)
                    .accessibilityHidden(true)

                if isProcessing {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                        .position(x: geometry.size.width / 2, y: geometry.size.height * 0.75)
                }
            }
            .task {
                let selection = await InstanceTinter.select(photo: photo, viewSize: geometry.size, crosshair: center)
                if Task.isCancelled { return }
                isProcessing = false

                if let selection {
                    async let fill = InstanceTinter.vanish(selection)      // runs during the pause
                    withAnimation(.easeOut(duration: 0.3)) { tint = selection.tint }
                    try? await Task.sleep(for: .seconds(highlightPause))
                    let result = await fill
                    if Task.isCancelled { return }

                    withAnimation(.easeOut(duration: 1)) { tintOpacity = 0 }
                    withAnimation(.easeInOut(duration: dissolveTime)) { patch = result }
                    // No fill: nothing dissolves, so wait only for the red to fade.
                    try? await Task.sleep(for: .seconds((result == nil ? 1 : dissolveTime) + emptyPause))
                    if Task.isCancelled { return }
                }

                withAnimation(.linear(duration: 10)) { progress = 1 }
            }
        }
        .ignoresSafeArea()
        .statusBarHidden()
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Return to camera")
        .accessibilityAddTraits(.isButton)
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


private nonisolated enum InstanceTinter {
    nonisolated struct Selection: Sendable {
        let image: CGImage   // upright photo
        let mask: CGImage    // gray mask, white = object
        let tint: UIImage    // 50% red overlay, photo pixel size
    }

    /// Finds the object that iterative segmentation selects at `crosshair`: returns the upright
    /// photo, its mask and a 50% red overlay (same pixel size and aspect as the photo), or nil
    /// if there is no mask. Downloads the request's model assets first if needed.
    /// `viewSize` is the full-screen size the photo is shown in with scaledToFill.
    @concurrent
    static func select(photo: UIImage, viewSize: CGSize, crosshair: CGPoint) async -> Selection? {
        // Bake the orientation flag into the pixels so Vision and the view agree on "up".
        let pixelSize = CGSize(width: photo.size.width * photo.scale, height: photo.size.height * photo.scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let upright = UIGraphicsImageRenderer(size: pixelSize, format: format).image { _ in
            photo.draw(in: CGRect(origin: .zero, size: pixelSize))
        }
        guard let cgImage = upright.cgImage else { return nil }

        // Crosshair in photo pixels, undoing the scaledToFill scale and center crop.
        let scale = max(viewSize.width / pixelSize.width, viewSize.height / pixelSize.height)
        let offsetX = (viewSize.width - pixelSize.width * scale) / 2
        let offsetY = (viewSize.height - pixelSize.height * scale) / 2
        let px = (crosshair.x - offsetX) / scale
        let py = (crosshair.y - offsetY) / scale
        guard px >= 0, py >= 0, px < pixelSize.width, py < pixelSize.height else { return nil }

        // Vision's normalized coordinates have a lower-left origin, so flip y.
        let seed = NormalizedPoint(x: px / pixelSize.width, y: 1 - py / pixelSize.height)
        let request = GenerateIterativeSegmentationRequest(seedPoint: seed)

        do {
            switch await request.assetStatus {
            case .ready:
                break
            case .error:
                return nil
            default:
                try await request.downloadAssets()
            }
            guard let observation = try await request.perform(on: cgImage) else { return nil }
            guard let mask = try? observation.cgImage,
                  let tint = redTint(of: mask, size: pixelSize)
            else { return nil }
            return Selection(image: cgImage, mask: mask, tint: tint)
        } catch {
            return nil
        }
    }

    /// 50% red where the gray mask is white, clear elsewhere, stretched to the photo's pixel size
    /// (the mask may have a lower resolution but covers the whole photo).
    private static func redTint(of maskCGImage: CGImage, size: CGSize) -> UIImage? {
        let maskImage = CIImage(cgImage: maskCGImage)
        let filter = CIFilter.blendWithMask()
        filter.inputImage = CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 0.5)).cropped(to: maskImage.extent)
        filter.backgroundImage = CIImage(color: .clear).cropped(to: maskImage.extent)
        filter.maskImage = maskImage
        guard let output = filter.outputImage,
              let result = CIContext().createCGImage(output, from: maskImage.extent)
        else { return nil }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIImage(cgImage: result).draw(in: CGRect(origin: .zero, size: size))
        }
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
