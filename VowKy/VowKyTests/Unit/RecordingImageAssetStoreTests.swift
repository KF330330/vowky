import XCTest
@testable import VowKy

/// 录音插图资产目录：复制命名、失败跳过、移除清理、目录派生。
final class RecordingImageAssetStoreTests: XCTestCase {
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
}
