import CoreGraphics
import Foundation

public struct SampledPixelColor: Sendable, Equatable {
    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public var hexString: String {
        String(format: "#%02X%02X%02X", red, green, blue)
    }

    public var rgbString: String {
        "rgb(\(red), \(green), \(blue))"
    }
}

public enum PixelColorSampler {
    public static func sample(from image: CGImage, pixelX: Int, pixelY: Int) -> SampledPixelColor? {
        guard image.width > 0, image.height > 0 else { return nil }
        let clampedX = min(max(0, pixelX), image.width - 1)
        let clampedY = min(max(0, pixelY), image.height - 1)
        guard let cropped = image.cropping(to: CGRect(x: clampedX, y: clampedY, width: 1, height: 1)) else {
            return nil
        }

        var pixel = [UInt8](repeating: 0, count: 4)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB() as CGColorSpace?,
              let context = CGContext(
                data: &pixel,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return SampledPixelColor(red: pixel[0], green: pixel[1], blue: pixel[2])
    }
}
