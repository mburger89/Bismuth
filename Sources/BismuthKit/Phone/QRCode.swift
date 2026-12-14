import CoreGraphics
import CoreImage
import Foundation
import MetalUI

/// A QR code for a piece of text, as a bitmap the Phone tab can show.
enum QRCode {
    /// Black modules on white with a quiet border, each module a whole number of pixels so the edges stay sharp.
    /// Nil when the text does not fit in a QR code.
    static func bitmap(for text: String, targetPixels: Int = 320) -> ImageBitmap? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let context = CIContext(options: [.useSoftwareRenderer: true])
        guard let modules = context.createCGImage(output, from: output.extent) else { return nil }
        let border = 4
        let count = modules.width
        let scale = max(2, targetPixels / (count + 2 * border))
        let side = (count + 2 * border) * scale
        var rgba = [UInt8](repeating: 255, count: side * side * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let canvas = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                         bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            canvas.interpolationQuality = .none
            canvas.draw(modules, in: CGRect(x: border * scale, y: border * scale, width: count * scale, height: count * scale))
            return true
        }
        return drawn ? ImageBitmap(width: side, height: side, rgba: rgba) : nil
    }
}
