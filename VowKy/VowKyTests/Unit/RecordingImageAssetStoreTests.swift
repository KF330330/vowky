import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import VowKy

/// 录音插图资产目录：复制命名、失败跳过、移除清理、目录派生。
final class RecordingImageAssetStoreTests: XCTestCase {
    /// 图片复制失败要写日志，但系统的报错文案里带着用户的文件名：日志只记错误域和错误码。
    func testLogCode_hasNoFileName() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("某某合同-\(UUID().uuidString).png")
        XCTAssertThrowsError(try FileManager.default.copyItem(at: missing, to: missing.appendingPathExtension("copy"))) { error in
            XCTAssertTrue(error.localizedDescription.contains("某某合同"), "前提：系统文案确实带文件名")
            XCTAssertFalse(error.logCode.contains("某某合同"))
            XCTAssertTrue(error.logCode.contains(NSCocoaErrorDomain))
        }
    }

    private var rootDir: URL!
    private var sourceDir: URL!
    private var assetsDir: URL!
    private let store = RecordingImageAssetStore()

    override func setUp() {
        super.setUp()
        rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_image_assets_\(UUID().uuidString)", isDirectory: true)
        sourceDir = rootDir.appendingPathComponent("src", isDirectory: true)
        try? FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        assetsDir = RecordingImageAssetStore.assetsDirectoryURL(
            for: rootDir.appendingPathComponent("out/会议.md")
        )
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: rootDir)
        rootDir = nil
        sourceDir = nil
        assetsDir = nil
        super.tearDown()
    }

    private func makeSource(_ name: String, bytes: [UInt8] = [1, 2, 3]) throws -> URL {
        let url = sourceDir.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    func testCopyCreatesDirectoryAndNamesSequentiallyWithLowercasedExtension() throws {
        let a = try makeSource("A.PNG", bytes: [1])
        let b = try makeSource("照片 b.JPG", bytes: [2])
        XCTAssertFalse(FileManager.default.fileExists(atPath: assetsDir.path))

        let result = store.copy([a, b], into: assetsDir, startingSequence: 1, anchorSeconds: 12, displaySeconds: 11)

        XCTAssertEqual(result.failedCount, 0)
        XCTAssertEqual(result.anchors.map(\.fileName), ["img-01.png", "img-02.jpg"])
        XCTAssertEqual(result.anchors.map(\.sequence), [1, 2])
        XCTAssertEqual(result.anchors.map(\.originalName), ["A.PNG", "照片 b.JPG"])
        XCTAssertTrue(result.anchors.allSatisfy { $0.anchorSeconds == 12 && $0.displaySeconds == 11 })
        XCTAssertEqual(try Data(contentsOf: assetsDir.appendingPathComponent("img-01.png")), Data([1]))
        XCTAssertEqual(try Data(contentsOf: assetsDir.appendingPathComponent("img-02.jpg")), Data([2]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.path), "复制而非移动：源文件必须保留")
    }

    func testCopyContinuesFromStartingSequenceAndGrowsPast99() throws {
        let a = try makeSource("a.gif")
        let b = try makeSource("b")
        let result = store.copy([a, b], into: assetsDir, startingSequence: 99, anchorSeconds: 0, displaySeconds: 0)
        XCTAssertEqual(result.anchors.map(\.fileName), ["img-99.gif", "img-100.img"])
        XCTAssertEqual(result.anchors.map(\.sequence), [99, 100])
    }

    func testMissingSourceCountsAsFailureWithoutStoppingLaterCopies() throws {
        let missing = sourceDir.appendingPathComponent("missing.png")
        let b = try makeSource("b.png")

        let result = store.copy([missing, b], into: assetsDir, startingSequence: 1, anchorSeconds: 3, displaySeconds: 3)

        XCTAssertEqual(result.failedCount, 1)
        XCTAssertEqual(result.anchors.map(\.fileName), ["img-01.png"], "失败的不占序号")
        XCTAssertTrue(FileManager.default.fileExists(atPath: assetsDir.appendingPathComponent("img-01.png").path))
    }

    func testAllFailuresLeaveNoDirectory() {
        let missing = sourceDir.appendingPathComponent("missing.png")
        let result = store.copy([missing], into: assetsDir, startingSequence: 1, anchorSeconds: 0, displaySeconds: 0)
        XCTAssertEqual(result.failedCount, 1)
        XCTAssertTrue(result.anchors.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: assetsDir.path))
    }

    func testRemoveDeletesFileAndEmptyDirectory() throws {
        let a = try makeSource("a.png")
        let b = try makeSource("b.png")
        let anchors = store.copy([a, b], into: assetsDir, startingSequence: 1, anchorSeconds: 0, displaySeconds: 0).anchors
        XCTAssertEqual(anchors.count, 2)

        store.remove(anchors[0], in: assetsDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: assetsDir.appendingPathComponent("img-01.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: assetsDir.appendingPathComponent("img-02.png").path))

        store.remove(anchors[1], in: assetsDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: assetsDir.path), "目录空了应一并删除")
    }

    func testAssetsDirectoryURLDerivesFromTextURL() {
        let textURL = URL(fileURLWithPath: "/Users/x/Documents/VowKy Recordings/VowKy Recording 2026-10-14 12.00.00.md")
        let derived = RecordingImageAssetStore.assetsDirectoryURL(for: textURL)
        XCTAssertEqual(derived.lastPathComponent, "VowKy Recording 2026-10-14 12.00.00.assets")
        XCTAssertEqual(derived.deletingLastPathComponent().path, "/Users/x/Documents/VowKy Recordings")

        let prepared = PreparedRecordingTranscriptionOutput(
            textURL: URL(fileURLWithPath: "/tmp/会议.md"),
            audioURL: URL(fileURLWithPath: "/tmp/会议.wav"),
            startedAt: Date()
        )
        XCTAssertEqual(prepared.assetsDirectoryURL.lastPathComponent, "会议.assets")
    }

    /// 纯红位图（宽 × 高），供写 JPEG/PNG 用。
    private func makeCGImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    func testThumbnailHonorsExifOrientation() throws {
        let image = try makeCGImage(width: 4, height: 2)

        // JPEG + EXIF 方向 6（手机竖拍：像素横放、显示时顺时针转 90°）
        let jpegURL = sourceDir.appendingPathComponent("rotated.jpg")
        let jpegDest = try XCTUnwrap(CGImageDestinationCreateWithURL(
            jpegURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(jpegDest, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(jpegDest))
        // 前置：方向确实写进了文件
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(jpegURL as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyOrientation] as? Int, 6)

        let rotated = try XCTUnwrap(RecordingImageThumbnailer.makeThumbnail(url: jpegURL, maxPixel: 96))
        XCTAssertLessThan(rotated.size.width, rotated.size.height, "按 EXIF 旋转后应为竖图：\(rotated.size)")

        // 对照：同尺寸 PNG（无方向）保持横图
        let pngURL = sourceDir.appendingPathComponent("plain.png")
        let pngDest = try XCTUnwrap(CGImageDestinationCreateWithURL(
            pngURL as CFURL, UTType.png.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(pngDest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(pngDest))
        let plain = try XCTUnwrap(RecordingImageThumbnailer.makeThumbnail(url: pngURL, maxPixel: 96))
        XCTAssertGreaterThan(plain.size.width, plain.size.height, "\(plain.size)")
    }

    func testPartitionSupportedImagesByExtension() throws {
        let supportedNames = ["a.png", "B.PNG", "c.jpg", "d.jpeg", "e.gif", "f.webp"]
        let supported = try supportedNames.map { try makeSource($0) }
        let unsupportedFiles = try ["g.txt", "h.heic", "i.pdf", "无扩展名"].map { try makeSource($0) }
        // 目录名故意带图片扩展名：必须靠「是目录」判不支持，而不是靠扩展名
        let directory = sourceDir.appendingPathComponent("相册.png")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // 支持与不支持交错传入，验证保持原顺序
        let input = [
            supported[0], unsupportedFiles[0], supported[1], supported[2], unsupportedFiles[1],
            supported[3], directory, supported[4], unsupportedFiles[2], supported[5], unsupportedFiles[3]
        ]
        let result = RecordingImageAssetStore.partitionSupportedImages(input)

        XCTAssertEqual(result.supported, supported)
        XCTAssertEqual(result.supported.map(\.lastPathComponent), supportedNames)
        XCTAssertEqual(result.unsupportedCount, 5)
        XCTAssertTrue(RecordingImageAssetStore.partitionSupportedImages([]).supported.isEmpty)
        XCTAssertEqual(RecordingImageAssetStore.partitionSupportedImages([]).unsupportedCount, 0)
    }
}

/// copyItem 按源文件名卡在信号量上直到 release：精确控制跨会话图片批次的完成顺序（RecordingTranscriptionViewModelTests 用）。
final class GatedFileManager: FileManager {
    private let lock = NSLock()
    private let gates: [String: DispatchSemaphore]   // 被拦的源文件名 → 闸；init 后只读
    private var completed: Set<String> = []          // lock 保护
    init(blocked: Set<String>) {
        gates = Dictionary(uniqueKeysWithValues: blocked.map { ($0, DispatchSemaphore(value: 0)) })
        super.init()
    }
    func release(_ name: String) { gates[name]?.signal() }
    func isCompleted(_ name: String) -> Bool { lock.lock(); defer { lock.unlock() }; return completed.contains(name) }
    override func copyItem(at srcURL: URL, to dstURL: URL) throws {
        let name = srcURL.lastPathComponent
        gates[name]?.wait()
        try super.copyItem(at: srcURL, to: dstURL)
        lock.lock(); completed.insert(name); lock.unlock()
    }
}
