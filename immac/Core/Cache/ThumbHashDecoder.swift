import Foundation
import CoreGraphics
import AppKit

/// Pure-Swift ThumbHash decoder producing instant low-res placeholders while thumbnails load.
/// Based on Evan Wallace's ThumbHash specification.
enum ThumbHashDecoder {
    nonisolated(unsafe) private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 800
        return c
    }()

    static func image(from base64: String?) -> NSImage? {
        guard let base64, !base64.isEmpty else { return nil }
        let key = base64 as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        guard let data = Data(base64Encoded: base64),
              let cgImage = decodeCGImage(from: data) else {
            return nil
        }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        cache.setObject(image, forKey: key)
        return image
    }

    static func purgeCache() {
        cache.removeAllObjects()
    }

    static func decodeCGImage(from data: Data) -> CGImage? {
        guard data.count >= 5 else { return nil }
        let bytes = [UInt8](data)

        // Read header (first 5 bytes)
        let header24 = UInt32(bytes[0]) | (UInt32(bytes[1]) << 8) | (UInt32(bytes[2]) << 16)
        let header16 = UInt16(bytes[3]) | (UInt16(bytes[4]) << 8)

        let lDC = Float(header24 & 63) / 63.0
        let pDC = Float((header24 >> 6) & 63) / 31.5 - 1.0
        let qDC = Float((header24 >> 12) & 63) / 31.5 - 1.0
        let lScale = Float((header24 >> 18) & 31) / 31.0
        let hasAlpha = (header24 >> 23) != 0
        let pScale = Float((header16 >> 3) & 63) / 63.0
        let qScale = Float((header16 >> 9) & 63) / 63.0
        let isLandscape = (header16 >> 15) != 0
        let lx = max(3, isLandscape ? (hasAlpha ? 5 : 7) : Int(header16 & 7))
        let ly = max(3, isLandscape ? Int(header16 & 7) : (hasAlpha ? 5 : 7))
        let aDC = hasAlpha ? Float(bytes.count > 5 ? (bytes[5] & 15) : 15) / 15.0 : 1.0
        let aScale = hasAlpha ? Float(bytes.count > 5 ? (bytes[5] >> 4) : 0) / 15.0 : 0.0

        var acStart = hasAlpha ? 6 : 5
        var acIndex = 0

        func decodeChannel(nx: Int, ny: Int, scale: Float) -> [Float] {
            var ac: [Float] = []
            for cy in 0..<ny {
                var cx = cy > 0 ? 0 : 1
                while cx * ny < nx * (ny - cy) {
                    let byteIdx = acStart + (acIndex >> 1)
                    guard byteIdx < bytes.count else {
                        ac.append(0)
                        acIndex += 1
                        cx += 1
                        continue
                    }
                    let nibble = Int((bytes[byteIdx] >> ((acIndex & 1) << 2)) & 15)
                    ac.append((Float(nibble) / 7.5 - 1.0) * scale)
                    acIndex += 1
                    cx += 1
                }
            }
            return ac
        }

        let lAC = decodeChannel(nx: lx, ny: ly, scale: lScale)
        let pAC = decodeChannel(nx: 3, ny: 3, scale: pScale * 1.25)
        let qAC = decodeChannel(nx: 3, ny: 3, scale: qScale * 1.25)
        let aAC = hasAlpha ? decodeChannel(nx: 5, ny: 5, scale: aScale) : []
        acStart += 0

        let ratio = isLandscape ? Float(lx) / Float(max(ly, 1)) : Float(ly) / Float(max(lx, 1))
        let w = Int(round(ratio > 1 ? 32 : 32 * max(ratio, 0.25)))
        let h = Int(round(ratio > 1 ? 32 / ratio : 32))
        let width = max(1, min(w, 64))
        let height = max(1, min(h, 64))

        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        var fx = [Float](repeating: 0, count: max(lx, 5))
        var fy = [Float](repeating: 0, count: max(ly, 5))

        for y in 0..<height {
            for x in 0..<width {
                var l = lDC
                var p = pDC
                var q = qDC
                var a = aDC

                let maxCx = max(lx, hasAlpha ? 5 : 3)
                for cx in 0..<maxCx {
                    fx[cx] = cos(Float.pi / Float(width) * (Float(x) + 0.5) * Float(cx))
                }
                let maxCy = max(ly, hasAlpha ? 5 : 3)
                for cy in 0..<maxCy {
                    fy[cy] = cos(Float.pi / Float(height) * (Float(y) + 0.5) * Float(cy))
                }

                var j = 0
                for cy in 0..<ly {
                    var cx = cy > 0 ? 0 : 1
                    let fy2 = fy[cy] * 2
                    while cx * ly < lx * (ly - cy) {
                        l += lAC[j] * fx[cx] * fy2
                        j += 1
                        cx += 1
                    }
                }

                j = 0
                for cy in 0..<3 {
                    var cx = cy > 0 ? 0 : 1
                    let fy2 = fy[cy] * 2
                    while cx < 3 - cy {
                        let f = fx[cx] * fy2
                        p += pAC[j] * f
                        q += qAC[j] * f
                        j += 1
                        cx += 1
                    }
                }

                if hasAlpha {
                    j = 0
                    for cy in 0..<5 {
                        var cx = cy > 0 ? 0 : 1
                        let fy2 = fy[cy] * 2
                        while cx < 5 - cy {
                            a += aAC[j] * fx[cx] * fy2
                            j += 1
                            cx += 1
                        }
                    }
                }

                let b = l - (2.0 / 3.0) * p
                let r = (3.0 * l - b + q) / 2.0
                let g = r - q

                let idx = (y * width + x) * 4
                rgba[idx] = UInt8(max(0, min(255, r * 255)))
                rgba[idx + 1] = UInt8(max(0, min(255, g * 255)))
                rgba[idx + 2] = UInt8(max(0, min(255, b * 255)))
                rgba[idx + 3] = UInt8(max(0, min(255, a * 255)))
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
