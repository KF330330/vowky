import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 把 .assets/ 里的图片编码成 data URI；纯函数 + 文件读取，无 UI。
/// 终稿 .md 用引用式链接（`![alt][img-01]` + 文末 `[img-01]: data:…`）内嵌：Typora 行内超长 data URI 不渲染、
/// 引用式可以；Typora 拒开约 2 MB 以上的 .md，所以整批有体积预算（像素阶梯降档）。
enum RecordingImageEmbedder {
    struct Policy: Equatable {
        /// 重编码时长边上限（像素）；原样嵌入也要求宽高都不超过它
        var maxPixel: Int
        /// 重编码为 JPEG 时的质量
        var jpegQuality: CGFloat
        /// 原样嵌入的文件字节上限
        var passthroughMaxBytes: Int

        init(maxPixel: Int = 1600, jpegQuality: CGFloat = 0.8, passthroughMaxBytes: Int = 512_000) {
            self.maxPixel = maxPixel
            self.jpegQuality = jpegQuality
            self.passthroughMaxBytes = passthroughMaxBytes
        }
    }

    struct Encoded: Equatable {
        let mimeType: String            // image/png | image/jpeg | image/gif | image/webp
        let data: Data
        var dataURI: String { "data:\(mimeType);base64,\(data.base64EncodedString())" }
    }

    /// 允许原样嵌入的类型（GIF 保留动画）
    private static let passthroughTypes: [UTType] = [.png, .jpeg, .gif, .webP]

    /// 单张：原样嵌入（≤ passthroughMaxBytes 且宽高 ≤ maxPixel 且类型 ∈ png/jpeg/gif/webp）或重编码
    /// （按 EXIF 方向、长边 maxPixel 缩图；真有透明像素 → PNG，否则 → JPEG）。读不到/解不出 → nil。
    static func encode(fileURL: URL, policy: Policy = Policy()) -> Encoded? {
        encodeDetailed(fileURL: fileURL, policy: policy)?.encoded
    }

    /// encode 的内部版：额外告知是否原样嵌入（embedBatch 据此让原样嵌入的小图不受阶梯影响）。
    private static func encodeDetailed(fileURL: URL, policy: Policy) -> (encoded: Encoded, passthrough: Bool)? {
        guard let data = try? Data(contentsOf: fileURL),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        if let mimeType = passthroughMIMEType(source: source, byteCount: data.count, policy: policy) {
            return (Encoded(mimeType: mimeType, data: data), true)
        }
        guard let reencoded = reencode(source: source, policy: policy) else { return nil }
        return (reencoded, false)
    }

    /// 满足原样嵌入条件 → MIME；否则 nil（走重编码）。属性缺失（坏文件/未知类型）也回 nil。
    private static func passthroughMIMEType(source: CGImageSource, byteCount: Int, policy: Policy) -> String? {
        guard byteCount <= policy.passthroughMaxBytes,
              let uti = CGImageSourceGetType(source) as String?,
              let type = UTType(uti),
              passthroughTypes.contains(where: { type.conforms(to: $0) }),
              let mimeType = type.preferredMIMEType,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width <= policy.maxPixel,
              height <= policy.maxPixel else { return nil }
        return mimeType
    }

    /// 缩图（首帧）→ 真透明 PNG / 否则 JPEG；缩图或写出失败 → nil
    private static func reencode(source: CGImageSource, policy: Policy) -> Encoded? {
        let options: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: policy.maxPixel,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            // 按 EXIF 方向旋转/翻转：像素已转正，输出不再带方向标记
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        // RGBA 但全不透明（常见截图）走 JPEG，避免 1–3 MB 的 PNG
        let transparent = hasTransparentPixels(thumbnail)
        let type: UTType = transparent ? .png : .jpeg
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output as CFMutableData, type.identifier as CFString, 1, nil
        ) else { return nil }
        let properties: [CFString: Any]? = transparent
            ? nil
            : [kCGImageDestinationLossyCompressionQuality: policy.jpegQuality]
        CGImageDestinationAddImage(destination, thumbnail, properties as CFDictionary?)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return Encoded(mimeType: transparent ? "image/png" : "image/jpeg", data: output as Data)
    }

    /// 缩图是否真有透明像素（alpha < 255）；无 alpha 通道直接 false。
    static func hasTransparentPixels(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            break
        }
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return false }
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        // 画不出来无从判断：按「有透明」处理（输出 PNG，宁大勿丢透明）
        guard drawn else { return true }
        var index = 3
        while index < pixels.count {
            if pixels[index] < 255 { return true }
            index += 4
        }
        return false
    }

    /// 文档总预算（含正文），留出 Typora 约 2 MB 拒开上限的余量
    static let documentBudgetBytes = 1_700_000
    /// 超预算时整体降档的长边阶梯
    static let pixelLadder = [1600, 1200, 900, 640]

    struct BatchResult: Equatable {
        /// index（与入参 fileURLs 同序）→ data URI；失败/超预算的 index 不在字典里
        let dataURIs: [Int: String]
        let maxPixelUsed: Int
        let overBudget: [Int]           // 超预算的 index（升序）
        let failed: [Int]               // 编码失败的 index（升序）
    }

    /// 阶梯降档直到 baseTextBytes + Σ("[label]: " + uri + "\n") ≤ budget；最低档仍超则按序纳入放得下的。
    /// 原样嵌入的小图在首档定下后各档复用（不受阶梯影响）；编码失败的不重试、不占预算。
    static func embedBatch(
        fileURLs: [URL],
        labels: [String],
        baseTextBytes: Int,
        budgetBytes: Int = documentBudgetBytes,
        ladder: [Int] = pixelLadder,
        policy: Policy = Policy()
    ) -> BatchResult {
        let steps = ladder.isEmpty ? [policy.maxPixel] : ladder
        var passthroughURIs: [Int: String] = [:]
        var failedSet: Set<Int> = []

        var lastURIs: [Int: String] = [:]
        var lastPixel = steps[0]
        for (stepIndex, pixel) in steps.enumerated() {
            var stepPolicy = policy
            stepPolicy.maxPixel = pixel
            var uris: [Int: String] = [:]
            for index in fileURLs.indices {
                if failedSet.contains(index) { continue }
                if let cached = passthroughURIs[index] {
                    uris[index] = cached
                    continue
                }
                guard let result = encodeDetailed(fileURL: fileURLs[index], policy: stepPolicy) else {
                    failedSet.insert(index)
                    continue
                }
                let uri = result.encoded.dataURI
                if stepIndex == 0, result.passthrough {
                    passthroughURIs[index] = uri
                }
                uris[index] = uri
            }
            lastURIs = uris
            lastPixel = pixel

            let total = uris.reduce(baseTextBytes) { sum, entry in
                sum + definitionLineBytes(label: label(at: entry.key, in: labels), uri: entry.value)
            }
            if total <= budgetBytes {
                return BatchResult(dataURIs: uris, maxPixelUsed: pixel, overBudget: [], failed: failedSet.sorted())
            }
        }

        // 最低档仍放不下：按 index 升序，放得下就纳入，其余列为超预算
        var included: [Int: String] = [:]
        var overBudget: [Int] = []
        var total = baseTextBytes
        for index in lastURIs.keys.sorted() {
            guard let uri = lastURIs[index] else { continue }
            let bytes = definitionLineBytes(label: label(at: index, in: labels), uri: uri)
            if total + bytes <= budgetBytes {
                included[index] = uri
                total += bytes
            } else {
                overBudget.append(index)
            }
        }
        return BatchResult(dataURIs: included, maxPixelUsed: lastPixel, overBudget: overBudget, failed: failedSet.sorted())
    }

    /// 定义行 "[label]: uri" 加换行的字节数
    private static func definitionLineBytes(label: String, uri: String) -> Int {
        "[\(label)]: ".utf8.count + uri.utf8.count + 1
    }

    private static func label(at index: Int, in labels: [String]) -> String {
        labels.indices.contains(index) ? labels[index] : ""
    }
}
