import CoreGraphics
import Foundation

/// Maps an HLG video frame (as `AVAssetImageGenerator` gives it with `.matchSource`) to 8-bit sRGB with arithmetic of our
/// own. Apple's `CIToneMapHeadroom` gives different results depending on the SDK version stamped in the running program
/// (SwiftPM stamps the oldest supported one), and `.forceSDR` turns HLG white grey; this depends on neither.
///
/// The steps: HLG code to scene light, the HLG system gamma (the exponent is a fitted 0.05 on luminance, 203 nits = 1), a
/// tone curve on the largest channel that leaves ordinary white near 229 and reaches 255 at 2x white, BT.2020 to sRGB
/// primaries, sRGB encoding. The constants were fitted to what `CIToneMapHeadroom` (source headroom 2, target 1) gives when
/// the program is stamped with a current SDK: within 4 levels on 3500 random colours, 1 on greys. A source headroom of 2
/// (a peak of twice ordinary white) beat 3 and 1.5 when models were asked to name white and count bars.
enum HLGToneMap {
    private static let systemGamma: Float = 0.05
    /// 1000 nits (the HLG reference display) over 203 nits (ordinary white).
    private static let reference: Float = 1000 / 203
    private static let knotCount = 48
    /// Input above this (in units of ordinary white) maps to full white.
    private static let knotMax: Float = 2.4
    /// The tone curve at x = knotMax * (i / knotCount)^2, linear light in and out.
    private static let knots: [Float] = [
        0.0000, 0.0003, 0.0015, 0.0037, 0.0070, 0.0110, 0.0168, 0.0232, 0.0319, 0.0409, 0.0513,
        0.0635, 0.0782, 0.0922, 0.1095, 0.1274, 0.1467, 0.1683, 0.1890, 0.2122, 0.2384, 0.2664,
        0.2961, 0.3231, 0.3569, 0.3916, 0.4257, 0.4621, 0.5029, 0.5428, 0.5841, 0.6294, 0.6736,
        0.7231, 0.7722, 0.8148, 0.8469, 0.8714, 0.8879, 0.9088, 0.9216, 0.9387, 0.9560, 0.9647,
        0.9734, 0.9877, 1.0000, 1.0000, 1.0000,
    ]

    /// Inverse HLG OETF by the 16 bits of a half float; negatives become 0, NaN and infinity 1, and nothing is above 2 (more would overflow).
    private static let sceneLight: [Float] = (0..<65536).map { bits in
        // Half float by hand (Float16 does not exist on Intel Macs): sign, 5 bits of exponent, 10 of fraction.
        let exponent = (bits >> 10) & 31, fraction = Float(bits & 1023)
        let magnitude: Float = exponent == 0 ? fraction / 1024 / 16384
            : exponent == 31 ? 1 : (1 + fraction / 1024) * exp2f(Float(exponent) - 15)
        let e = bits >= 0x8000 ? 0 : min(magnitude, 2)
        let a: Float = 0.17883277, b: Float = 0.28466892, c: Float = 0.55991073
        return e <= 0.5 ? e * e / 3 : (expf((e - c) / a) + b) / 12
    }

    /// sRGB code by the square root of linear light in 4096 steps.
    private static let srgbCode: [UInt8] = (0...4096).map { i in
        let s = Double(i) / 4096
        let v = s * s
        let encoded = v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
        return UInt8(min(max((encoded * 255).rounded(), 0), 255))
    }

    /// The picture as 8-bit sRGB, or nil when `image` is not the half-float HLG format this expects (the caller then
    /// asks for a `.forceSDR` frame instead; an HDR frame is never passed on unmapped).
    static func map(_ image: CGImage) -> CGImage? {
        let info = image.bitmapInfo
        let alpha = CGImageAlphaInfo(rawValue: info.rawValue & CGBitmapInfo.alphaInfoMask.rawValue)
        guard image.bitsPerComponent == 16, image.bitsPerPixel == 64, info.contains(.floatComponents),
              info.rawValue & CGBitmapInfo.byteOrderMask.rawValue == CGBitmapInfo.byteOrder16Little.rawValue,
              alpha == .noneSkipLast || alpha == .premultipliedLast || alpha == .last,
              image.colorSpace?.name == CGColorSpace.itur_2100_HLG,
              let data = image.dataProvider?.data, let srgb = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        let width = image.width, height = image.height, rowWords = image.bytesPerRow / 2
        guard width > 0, height > 0, CFDataGetLength(data) >= image.bytesPerRow * (height - 1) + width * 8 else { return nil }
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        let source = UnsafeRawPointer(CFDataGetBytePtr(data)).assumingMemoryBound(to: UInt16.self)
        let bands = min(height, 8)
        // The bands write to separate rows, so sharing these pointers between threads is safe.
        struct Pointers: @unchecked Sendable {
            var source: UnsafePointer<UInt16>
            var target: UnsafeMutablePointer<UInt8>
            var scene: UnsafePointer<Float>
            var curve: UnsafePointer<Float>
            var code: UnsafePointer<UInt8>
        }
        pixels.withUnsafeMutableBufferPointer { out in
            sceneLight.withUnsafeBufferPointer { sceneBuffer in
            knots.withUnsafeBufferPointer { curveBuffer in
            srgbCode.withUnsafeBufferPointer { codeBuffer in
                guard let target = out.baseAddress, let scene = sceneBuffer.baseAddress,
                      let curve = curveBuffer.baseAddress, let code = codeBuffer.baseAddress
                else { preconditionFailure("the picture and the tables are never empty") }
                let p = Pointers(source: source, target: target, scene: scene, curve: curve, code: code)
                DispatchQueue.concurrentPerform(iterations: bands) { band in
                    for y in (height * band / bands)..<(height * (band + 1) / bands) {
                        var inp = p.source + y * rowWords
                        var o = p.target + y * width * 4
                        for _ in 0..<width {
                            let r = p.scene[Int(inp[0])], g = p.scene[Int(inp[1])], b = p.scene[Int(inp[2])]
                            inp += 4
                            let y709 = 0.2627 * r + 0.678 * g + 0.0593 * b
                            if y709 > 0 {
                                let k = reference * powf(y709, systemGamma)
                                let x0 = k * r, x1 = k * g, x2 = k * b
                                let peak = max(x0, x1, x2)
                                var scale: Float = 0
                                if peak > 0 {
                                    var mapped: Float = 1
                                    if peak < knotMax {
                                        let t = sqrtf(peak / knotMax) * Float(knotCount)
                                        let i = min(Int(t), knotCount - 1)   // t can round up to knotCount
                                        mapped = p.curve[i] + (p.curve[i + 1] - p.curve[i]) * (t - Float(i))
                                    }
                                    scale = mapped / peak
                                }
                                let lr = (1.6605 * x0 - 0.5876 * x1 - 0.0728 * x2) * scale
                                let lg = (-0.1246 * x0 + 1.1329 * x1 - 0.0083 * x2) * scale
                                let lb = (-0.0182 * x0 - 0.1006 * x1 + 1.1187 * x2) * scale
                                o[0] = p.code[Int(sqrtf(min(max(lr, 0), 1)) * 4096 + 0.5)]
                                o[1] = p.code[Int(sqrtf(min(max(lg, 0), 1)) * 4096 + 0.5)]
                                o[2] = p.code[Int(sqrtf(min(max(lb, 0), 1)) * 4096 + 0.5)]
                            } else {
                                o[0] = 0; o[1] = 0; o[2] = 0
                            }
                            o += 4
                        }
                    }
                }
            } } }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: srgb, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
