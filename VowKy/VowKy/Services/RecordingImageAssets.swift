import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 录音中插入的一张图片（已复制进 <base>.assets/）。不存绝对 URL，目录由当前 textURL 派生。
struct RecordingImageAnchor: Equatable, Identifiable {
    let id: UUID
    /// 放置用锚点：WAV 时间轴秒（含暂停接缝静音）
    let anchorSeconds: TimeInterval
    /// 显示用时刻：窗口时钟秒（不含接缝），alt 文本与缩略图条的 mm:ss 用它
    let displaySeconds: TimeInterval
    /// 复制后的文件名，如 "img-01.png"
    let fileName: String
    /// 用户原始文件名（仅作 alt 文本）
    let originalName: String
    /// 会话内序号 1..N（决定 img-NN 与同锚点顺序；移除后不回收）
    let sequence: Int
}

/// 终稿的一个带时间文本块：三条终稿路径统一成这个形状后再与图片合并
struct TranscriptTimedBlock: Equatable {
    /// WAV 时间轴秒
    let start: TimeInterval
    /// 不含说话人标签
    let text: String
    /// 分离路径 = LL("diarization.speakerLabel", n)；其余 nil
    let speakerLabel: String?
    /// 与前一块之间：true → "\n\n"（并输出标签），false → "\n"；首块按 true 处理
    let startsParagraph: Bool
    /// 与前一块之间无分隔符（同段落内相邻句，快速引擎路径用）。仅 startsParagraph == false 时有意义；
    /// 前一项是图片时仍另起段落（"\n\n"）。默认 false = 阶段 1 行为。
    var joinsInline: Bool = false
}

enum RecordingTranscriptComposer {
    /// 纯函数。images 为空 ⇒ 输出逐字节等于现有 finalText（plain）/ labeledText（分离）。
    /// 放置规则（因果优先）：图片插在「最后一个 start < 锚点的块」之后；同锚点按 sequence 升序；
    /// 每张图独占一段（前后空行）；图后的文本块另起段落并重新带上说话人标签。
    static func compose(blocks: [TranscriptTimedBlock], images: [RecordingImageAnchor], textURL: URL) -> String {
        let blockStarts = blocks.map(\.start)
        var imagesByIndex: [Int: [RecordingImageAnchor]] = [:]
        for image in images {
            let index = insertionIndex(for: image.anchorSeconds, blockStarts: blockStarts)
            imagesByIndex[index, default: []].append(image)
        }

        var output = ""
        var isFirstItem = true
        var previousItemWasImage = false

        for index in 0...blocks.count {
            let imagesHere = (imagesByIndex[index] ?? []).sorted { $0.sequence < $1.sequence }
            for image in imagesHere {
                if !isFirstItem {
                    output += "\n\n"
                }
                output += imageMarkdown(image, textURL: textURL)
                isFirstItem = false
                previousItemWasImage = true
            }

            guard index < blocks.count else { break }
            let block = blocks[index]
            let isFirstBlock = index == 0
            let emitLabel = isFirstBlock || block.startsParagraph || previousItemWasImage
            if !isFirstItem {
                if previousItemWasImage {
                    output += "\n\n"
                } else if block.joinsInline {
                    // 行内相连，无分隔符
                } else {
                    output += block.startsParagraph ? "\n\n" : "\n"
                }
            }
            output += (emitLabel ? (block.speakerLabel ?? "") : "") + block.text
            isFirstItem = false
            previousItemWasImage = false
        }
        return output
    }

    /// = blockStarts.filter { $0 < anchor }.count，范围 0...count；图片插在 index 之前。
    static func insertionIndex(for anchor: TimeInterval, blockStarts: [TimeInterval]) -> Int {
        blockStarts.filter { $0 < anchor }.count
    }

    /// "![mm:ss 原名](<base>.assets/img-01.png)"；mm:ss 取 displaySeconds 向下取整；
    /// alt 去掉 [ ] ( ) 与换行；路径对 % # ? ( ) 空格 百分号编码（% 最先）。
    static func imageMarkdown(_ image: RecordingImageAnchor, textURL: URL) -> String {
        let totalSeconds = max(0, Int(image.displaySeconds.rounded(.down)))
        let timeText = String(format: "%02d:%02d", totalSeconds / 60, totalSeconds % 60)
        let name = sanitizedAltText(image.originalName)
        let alt = name.isEmpty ? timeText : "\(timeText) \(name)"

        let directoryName = RecordingImageAssetStore.assetsDirectoryURL(for: textURL).lastPathComponent
        let path = percentEncodedLinkPath("\(directoryName)/\(image.fileName)")
        return "![\(alt)](\(path))"
    }

    /// 引用标签 = 文件名去扩展名（img-01）
    static func referenceLabel(for image: RecordingImageAnchor) -> String {
        (image.fileName as NSString).deletingPathExtension
    }

    /// 把阶段 2 的相对链接改写为引用式 data URI；没有 URI 的张改为绝对路径链接；文末追加定义块。
    /// 纯字符串操作：对每张图用 imageMarkdown(image, textURL:) 得到相对形式，整体 replacingOccurrences。
    /// 定义块 = "\n\n" + "[img-NN]: data:…" 逐行（按 sequence 升序）；无图 → 原样返回。
    static func embedReferences(
        into markdown: String, images: [RecordingImageAnchor], textURL: URL, dataURIs: [UUID: String]
    ) -> String {
        guard !images.isEmpty else { return markdown }
        var body = markdown
        var definitions: [String] = []
        for image in images.sorted(by: { $0.sequence < $1.sequence }) {
            let relative = imageMarkdown(image, textURL: textURL)
            // "![alt](path)"：alt 已去掉 [ ] ( )，首个 "](" 即 alt 与路径的分界
            guard let boundary = relative.range(of: "](") else { continue }
            let altPart = relative[..<boundary.lowerBound]          // "![alt"
            let replacement: String
            if let uri = dataURIs[image.id] {
                let label = referenceLabel(for: image)
                replacement = "\(altPart)][\(label)]"
                definitions.append("[\(label)]: \(uri)")
            } else {
                replacement = "\(altPart)](\(absoluteImageLinkPath(image, textURL: textURL)))"
            }
            body = body.replacingOccurrences(of: relative, with: replacement)
        }
        guard !definitions.isEmpty else { return body }
        return body + "\n\n" + definitions.joined(separator: "\n")
    }

    /// 绝对路径链接目标："/Users/…/<基名>.assets/img-01.jpg" 经 percentEncodedLinkPath（% # ? ( ) 空格）
    static func absoluteImageLinkPath(_ image: RecordingImageAnchor, textURL: URL) -> String {
        let fileURL = RecordingImageAssetStore.assetsDirectoryURL(for: textURL)
            .appendingPathComponent(image.fileName)
        return percentEncodedLinkPath(fileURL.path)
    }

    private static func sanitizedAltText(_ raw: String) -> String {
        let removed = CharacterSet(charactersIn: "[]()").union(.newlines)
        return String(String.UnicodeScalarView(raw.unicodeScalars.filter { !removed.contains($0) }))
    }

    /// 只编码 % # ? ( ) 空格（% 最先，避免二次编码）；中文等保留原样（Typora 同款写法）。
    private static func percentEncodedLinkPath(_ path: String) -> String {
        var encoded = path.replacingOccurrences(of: "%", with: "%25")
        for (character, replacement) in [
            ("#", "%23"),
            ("?", "%3F"),
            ("(", "%28"),
            (")", "%29"),
            (" ", "%20"),
        ] {
            encoded = encoded.replacingOccurrences(of: character, with: replacement)
        }
        return encoded
    }
}

struct RecordingImageAssetStore {
    static let allowedContentTypes: [UTType] = [.png, .jpeg, .gif, .webP]

    /// 不经 NSOpenPanel 的入口（拖放、将来的粘贴）用：按扩展名对应的 UTType 是否 conforms 到 allowedContentTypes 之一分拣。
    /// 只看扩展名不读内容（与 copy 的命名口径一致）；目录、无扩展名、未知扩展名一律算不支持。保持原顺序。
    static func partitionSupportedImages(_ urls: [URL]) -> (supported: [URL], unsupportedCount: Int) {
        var supported: [URL] = []
        var unsupportedCount = 0
        for url in urls {
            if isSupportedImageFile(url) {
                supported.append(url)
            } else {
                unsupportedCount += 1
            }
        }
        return (supported, unsupportedCount)
    }

    private static func isSupportedImageFile(_ url: URL) -> Bool {
        if url.hasDirectoryPath || (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            return false
        }
        let pathExtension = url.pathExtension
        guard !pathExtension.isEmpty, let type = UTType(filenameExtension: pathExtension) else { return false }
        return allowedContentTypes.contains { type.conforms(to: $0) }
    }

    /// xxx.md → 同目录 xxx.assets/
    static func assetsDirectoryURL(for textURL: URL) -> URL {
        let baseName = textURL.deletingPathExtension().lastPathComponent
        return textURL.deletingLastPathComponent()
            .appendingPathComponent("\(baseName).assets", isDirectory: true)
    }

    let fileManager: FileManager

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    /// 逐张 copyItem 到 directory/img-NN.<ext>（ext = 原扩展名小写，空则 "img"；NN = %02d，超 99 自然增长）。
    /// startingSequence = 第一张成功复制的图片的序号；失败的不占序号。
    /// 目录不存在则创建（本次全部失败且目录为本次新建 → 删掉空目录）。单张失败计入 failedCount 不抛错、不中断后续。
    func copy(
        _ urls: [URL],
        into directory: URL,
        startingSequence: Int,
        anchorSeconds: TimeInterval,
        displaySeconds: TimeInterval
    ) -> (anchors: [RecordingImageAnchor], failedCount: Int) {
        guard !urls.isEmpty else { return ([], 0) }

        let directoryExisted = fileManager.fileExists(atPath: directory.path)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            NSLog("[VowKy][RecordingImages] 创建图片目录失败: \(error.localizedDescription)")
            return ([], urls.count)
        }

        var anchors: [RecordingImageAnchor] = []
        var failedCount = 0
        var sequence = startingSequence
        for url in urls {
            let pathExtension = url.pathExtension.lowercased()
            let fileName = String(format: "img-%02d", sequence) + "." + (pathExtension.isEmpty ? "img" : pathExtension)
            do {
                try fileManager.copyItem(at: url, to: directory.appendingPathComponent(fileName))
                anchors.append(RecordingImageAnchor(
                    id: UUID(),
                    anchorSeconds: anchorSeconds,
                    displaySeconds: displaySeconds,
                    fileName: fileName,
                    originalName: url.lastPathComponent,
                    sequence: sequence
                ))
                sequence += 1
            } catch {
                NSLog("[VowKy][RecordingImages] 图片复制失败，已跳过: \(error.localizedDescription)")
                failedCount += 1
            }
        }

        if anchors.isEmpty, !directoryExisted,
           let contents = try? fileManager.contentsOfDirectory(atPath: directory.path),
           contents.isEmpty {
            try? fileManager.removeItem(at: directory)
        }
        return (anchors, failedCount)
    }

    /// 删 directory/anchor.fileName；removeDirectoryIfEmpty 为 true 且目录随之为空则删目录。
    /// 有图片批次仍在后台复制时调用方传 false（否则在途 copy 的目录可能被删）。
    func remove(_ anchor: RecordingImageAnchor, in directory: URL, removeDirectoryIfEmpty: Bool = true) {
        try? fileManager.removeItem(at: directory.appendingPathComponent(anchor.fileName))
        if removeDirectoryIfEmpty {
            self.removeDirectoryIfEmpty(directory)
        }
    }

    /// 目录存在且为空 → 删目录；不存在或非空 → 不动。
    func removeDirectoryIfEmpty(_ directory: URL) {
        if let contents = try? fileManager.contentsOfDirectory(atPath: directory.path), contents.isEmpty {
            try? fileManager.removeItem(at: directory)
        }
    }
}

enum RecordingImageThumbnailer {
    /// ImageIO CGImageSourceCreateThumbnailAtIndex（kCGImageSourceThumbnailMaxPixelSize = maxPixel，
    /// kCGImageSourceCreateThumbnailFromImageAlways = true，kCGImageSourceCreateThumbnailWithTransform = true），失败回 nil
    static func makeThumbnail(url: URL, maxPixel: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            // 按 EXIF 方向旋转/翻转（手机竖拍 JPEG 不再横躺）；只影响窗口缩略图，落盘原图不动
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}
