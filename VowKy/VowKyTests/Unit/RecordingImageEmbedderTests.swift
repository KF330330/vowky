import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import VowKy

/// 录音插图内嵌：单张原样/重编码策略、MIME 映射、整批体积预算阶梯。
final class RecordingImageEmbedderTests: XCTestCase {
    private var rootDir: URL!

    override func setUp() {
        super.setUp()
        rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_image_embedder_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: rootDir)
        rootDir = nil
        super.tearDown()
    }

    // MARK: - 辅助

    /// 纯红位图（宽 × 高）。alpha: true → premultipliedLast + 指定填充 alpha；false → noneSkipLast（无 alpha）。
    private func makeCGImage(width: Int, height: Int, alpha: Bool = false, fillAlpha: CGFloat = 1) throws -> CGImage {
        let info = alpha ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: alpha ? fillAlpha : 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    /// 有纹理的不透明位图：各档重编码字节数随像素数单调变化（纯色图压缩后差异太小）。
    private func makePatternImage(width: Int, height: Int) throws -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        pixels.withUnsafeMutableBufferPointer { buffer in
            for y in 0..<height {
                for x in 0..<width {
                    let offset = (y * width + x) * 4
                    buffer[offset] = UInt8(truncatingIfNeeded: x)
                    buffer[offset + 1] = UInt8(truncatingIfNeeded: y)
                    buffer[offset + 2] = UInt8(truncatingIfNeeded: (x * y) >> 3)
                }
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        return try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }

    @discardableResult
    private func write(
        _ image: CGImage, type: UTType, name: String, properties: [CFString: Any]? = nil
    ) throws -> URL {
        let url = rootDir.appendingPathComponent(name)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, type.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary?)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func writeGarbage(name: String) throws -> URL {
        let url = rootDir.appendingPathComponent(name)
        try Data([0x01, 0x02, 0x03]).write(to: url)
        return url
    }

    private func decode(_ data: Data) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    /// 与 embedBatch 预算口径一致的定义行字节数（"[label]: uri\n"）
    private func lineBytes(_ label: String, _ uri: String) -> Int {
        "[\(label)]: ".utf8.count + uri.utf8.count + 1
    }

    /// 同一函数（encode）按指定长边编码全部，算出该档定义行总字节
    private func ladderBytes(_ urls: [URL], labels: [String], maxPixel: Int) throws -> [Int] {
        try zip(urls, labels).map { url, label in
            let encoded = try XCTUnwrap(RecordingImageEmbedder.encode(
                fileURL: url, policy: RecordingImageEmbedder.Policy(maxPixel: maxPixel)
            ))
            return lineBytes(label, encoded.dataURI)
        }
    }

    // MARK: - 单张策略

    func test01_smallPNG_passthroughOriginalBytes() throws {
        let url = try write(makeCGImage(width: 4, height: 4), type: .png, name: "small.png")
        let original = try Data(contentsOf: url)

        let encoded = try XCTUnwrap(RecordingImageEmbedder.encode(fileURL: url))
        XCTAssertEqual(encoded.mimeType, "image/png")
        XCTAssertEqual(encoded.data, original)
        let prefix = "data:image/png;base64,"
        XCTAssertTrue(encoded.dataURI.hasPrefix(prefix))
        XCTAssertEqual(Data(base64Encoded: String(encoded.dataURI.dropFirst(prefix.count))), original)
    }

    func test02_largeJPEG_downscaledTo1600() throws {
        let url = try write(makeCGImage(width: 3200, height: 1600), type: .jpeg, name: "large.jpg")
        let encoded = try XCTUnwrap(RecordingImageEmbedder.encode(fileURL: url))
        XCTAssertEqual(encoded.mimeType, "image/jpeg")
        let image = try decode(encoded.data)
        XCTAssertEqual(image.width, 1600)
        XCTAssertEqual(image.height, 800)
    }

    func test03_exifOrientation6_rotatedUpright() throws {
        let url = try write(
            makeCGImage(width: 3200, height: 1600), type: .jpeg, name: "rotated.jpg",
            properties: [kCGImagePropertyOrientation: 6]
        )
        let encoded = try XCTUnwrap(RecordingImageEmbedder.encode(fileURL: url))
        XCTAssertEqual(encoded.mimeType, "image/jpeg")
        let image = try decode(encoded.data)
        XCTAssertEqual(image.width, 800)
        XCTAssertEqual(image.height, 1600)
    }

    func test04_trulyTransparentLargePNG_staysPNG() throws {
        let url = try write(
            makeCGImage(width: 1800, height: 1800, alpha: true, fillAlpha: 0.5), type: .png, name: "alpha.png"
        )
        let encoded = try XCTUnwrap(RecordingImageEmbedder.encode(fileURL: url))
        XCTAssertEqual(encoded.mimeType, "image/png")
        let image = try decode(encoded.data)
        XCTAssertEqual(image.width, 1600)
        XCTAssertEqual(image.height, 1600)
        XCTAssertTrue(RecordingImageEmbedder.hasTransparentPixels(image))
    }

    func test05_rgbaButOpaqueLargePNG_becomesJPEG() throws {
        // 截图场景：RGBA 通道但全不透明
        let url = try write(
            makeCGImage(width: 2000, height: 1000, alpha: true, fillAlpha: 1), type: .png, name: "screenshot.png"
        )
        let encoded = try XCTUnwrap(RecordingImageEmbedder.encode(fileURL: url))
        XCTAssertEqual(encoded.mimeType, "image/jpeg")
        let image = try decode(encoded.data)
        XCTAssertEqual(image.width, 1600)
        XCTAssertEqual(image.height, 800)
    }

    func test06_smallGIF_passthroughOriginalBytes() throws {
        let url = try write(makeCGImage(width: 8, height: 8), type: .gif, name: "small.gif")
        let encoded = try XCTUnwrap(RecordingImageEmbedder.encode(fileURL: url))
        XCTAssertEqual(encoded.mimeType, "image/gif")
        XCTAssertEqual(encoded.data, try Data(contentsOf: url))
    }

    func test07_garbageOrMissingFile_returnsNil() throws {
        XCTAssertNil(RecordingImageEmbedder.encode(fileURL: try writeGarbage(name: "bad.png")))
        XCTAssertNil(RecordingImageEmbedder.encode(fileURL: rootDir.appendingPathComponent("missing.png")))
    }

    func test08_customMaxPixel() throws {
        let url = try write(makeCGImage(width: 150, height: 50), type: .png, name: "wide.png")
        let encoded = try XCTUnwrap(RecordingImageEmbedder.encode(
            fileURL: url, policy: RecordingImageEmbedder.Policy(maxPixel: 100)
        ))
        XCTAssertEqual(try decode(encoded.data).width, 100)
    }

    func test09_overPassthroughBytes_reencodedAsJPEG() throws {
        let url = try write(makeCGImage(width: 4, height: 4), type: .png, name: "tiny.png")
        let encoded = try XCTUnwrap(RecordingImageEmbedder.encode(
            fileURL: url, policy: RecordingImageEmbedder.Policy(passthroughMaxBytes: 16)
        ))
        XCTAssertEqual(encoded.mimeType, "image/jpeg")
    }

    func test10_largeGIF_reencodedFirstFrameAsJPEG() throws {
        let url = try write(makeCGImage(width: 2000, height: 1000), type: .gif, name: "large.gif")
        let encoded = try XCTUnwrap(RecordingImageEmbedder.encode(fileURL: url))
        XCTAssertEqual(encoded.mimeType, "image/jpeg")
        let image = try decode(encoded.data)
        XCTAssertEqual(image.width, 1600)
        XCTAssertEqual(image.height, 800)
    }

    func test11_mimeMappingPinned() {
        XCTAssertEqual(UTType.webP.identifier, "org.webmproject.webp")
        XCTAssertEqual(UTType("org.webmproject.webp")?.preferredMIMEType, "image/webp")
        XCTAssertEqual(UTType.gif.preferredMIMEType, "image/gif")
    }

    // MARK: - 整批预算阶梯

    func test12_batchFitsBudget_allEmbeddedAt1600() throws {
        let urls = try (1...3).map { try write(makeCGImage(width: 4, height: 4), type: .png, name: "s\($0).png") }
        let result = RecordingImageEmbedder.embedBatch(
            fileURLs: urls, labels: ["img-01", "img-02", "img-03"], baseTextBytes: 100
        )
        XCTAssertEqual(result.dataURIs.count, 3)
        XCTAssertEqual(result.maxPixelUsed, 1600)
        XCTAssertEqual(result.overBudget, [])
        XCTAssertEqual(result.failed, [])
    }

    func test13_batchOverBudget_stepsDownLadder() throws {
        let image = try makePatternImage(width: 3200, height: 1600)
        let urls = try (1...3).map { try write(image, type: .jpeg, name: "p\($0).jpg") }
        let labels = ["img-01", "img-02", "img-03"]
        let base = 100
        let sum1600 = try ladderBytes(urls, labels: labels, maxPixel: 1600).reduce(0, +)
        let sum1200 = try ladderBytes(urls, labels: labels, maxPixel: 1200).reduce(0, +)
        let budget = base + sum1600 - 1
        XCTAssertLessThanOrEqual(base + sum1200, budget, "前置：1200 档应放得下")

        let result = RecordingImageEmbedder.embedBatch(
            fileURLs: urls, labels: labels, baseTextBytes: base, budgetBytes: budget
        )
        XCTAssertEqual(result.maxPixelUsed, 1200)
        XCTAssertEqual(Set(result.dataURIs.keys), [0, 1, 2])
        XCTAssertEqual(result.overBudget, [])
        XCTAssertEqual(result.failed, [])
    }

    func test14_batchLowestStepStillOver_includesInOrder() throws {
        let image = try makePatternImage(width: 3200, height: 1600)
        let urls = try (1...3).map { try write(image, type: .jpeg, name: "q\($0).jpg") }
        let labels = ["img-01", "img-02", "img-03"]
        let base = 100
        let lines640 = try ladderBytes(urls, labels: labels, maxPixel: 640)
        // 640 档：第 1 张恰好放得下，第 2 张放不下
        let budget = base + lines640[0]

        let result = RecordingImageEmbedder.embedBatch(
            fileURLs: urls, labels: labels, baseTextBytes: base, budgetBytes: budget
        )
        XCTAssertEqual(Array(result.dataURIs.keys).sorted(), [0])
        XCTAssertEqual(result.overBudget, [1, 2])
        XCTAssertEqual(result.maxPixelUsed, 640)
        XCTAssertEqual(result.failed, [])
    }

    func test15_batchWithGarbageFile_marksFailed() throws {
        let urls = [
            try write(makeCGImage(width: 4, height: 4), type: .png, name: "ok1.png"),
            try writeGarbage(name: "bad.png"),
            try write(makeCGImage(width: 4, height: 4), type: .png, name: "ok2.png"),
        ]
        let result = RecordingImageEmbedder.embedBatch(
            fileURLs: urls, labels: ["img-01", "img-02", "img-03"], baseTextBytes: 100
        )
        XCTAssertEqual(result.failed, [1])
        XCTAssertEqual(Array(result.dataURIs.keys).sorted(), [0, 2])
        XCTAssertEqual(result.overBudget, [])
        XCTAssertEqual(result.maxPixelUsed, 1600)
    }
}
