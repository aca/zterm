import CoreGraphics
import Foundation
import ImageIO

// libghostty expects straight RGBA. Core Graphics draws premultiplied RGBA.
@_cdecl("zterm_decode_png")
func decodePNG(_ data: UnsafePointer<UInt8>, _ length: Int, _ pixels: UnsafeMutablePointer<UInt8>,
               _ width: UInt32, _ height: UInt32) -> Bool {
    let w = Int(width), h = Int(height)
    guard let source = CGImageSourceCreateWithData(Data(bytes: data, count: length) as CFData, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
        image.width == w, image.height == h,
        let context = CGContext(data: pixels, width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return false }
    context.setBlendMode(.copy)
    context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    for i in stride(from: 0, to: w * h * 4, by: 4) {
        let alpha = Int(pixels[i + 3])
        if alpha > 0 && alpha < 255 {
            for j in i..<(i + 3) {
                pixels[j] = UInt8(clamping: (Int(pixels[j]) * 255 + alpha / 2) / alpha)
            }
        }
    }
    return true
}
