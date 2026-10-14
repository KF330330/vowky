import Foundation

/// SpeechAnalyzer 输出的轻量清理与分段。纯函数、无编译门控（任何工具链可编译可单测）；
/// 只挂在 SpeechAnalyzer 路径，绝不处理 SenseVoice 输出。
/// 实测怪癖：标点/数字前带空格（「第 10页」「 ，」）；连续数字错位无法修复，不处理。
enum SpeechAnalyzerTextCleaner {

    /// 仅当文本含汉字时启用 CJK 规则（纯英文输出原样返回）。
    static func clean(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.properties.isIdeographic }) else { return text }
        var result = text
        // 1) CJK 标点前的空白
        result = replacing(result, pattern: "\\s+(?=[，。！？；：、）】」』…])", with: "")
        // 2) 汉字与数字之间的单个空格（对齐 SenseVoice 输出风格；英文单词两侧空格不动）
        result = replacing(result, pattern: "(?<=\\p{Han}) (?=[0-9])", with: "")
        result = replacing(result, pattern: "(?<=[0-9]) (?=\\p{Han})", with: "")
        // 3) 折叠连续空格
        result = replacing(result, pattern: " {2,}", with: " ")
        return result
    }

    /// 结果内部一个 run 的时间（来自 result.text.runs 的 audioTimeRange）；偏移/长度按 unicode scalar 计。
    struct TimedRun: Equatable {
        let scalarOffset: Int
        let scalarLength: Int
        /// nil = 该 run 没有 audioTimeRange（标点/空格常见），装配时继承前一原子的 end（首原子继承所属片段的 start）
        let start: TimeInterval?
        let end: TimeInterval?
    }

    /// 带时间的已定稿片段（来自 SpeechTranscriber isFinal 结果的 CMTimeRange）。
    struct TimedText: Equatable {
        let text: String
        let start: TimeInterval
        let end: TimeInterval
        /// run 级时间（按 scalarOffset 升序、首尾相接覆盖全文）；空 = 整片段一个原子（旧测试与无 run 信息的来源）
        var runs: [TimedRun] = []
    }

    /// 单流输出没有 SenseVoice 30s 切块的天然换行，长音频会成一坨——
    /// 用相邻定稿片段的音频间隙分段：间隙 > gapThreshold 插换行，否则原样拼接
    /// （保留片段自带空格，不 trim，避免破坏英文词间距）。
    static func assembleParagraphs(
        _ results: [TimedText],
        gapThreshold: TimeInterval = 1.5
    ) -> String {
        String(String.UnicodeScalarView(assembleCore(results, gapThreshold: gapThreshold).assembled))
    }

    // MARK: - 带时间块装配（录音快速引擎终稿与图片合成用）

    /// 封块规则常量（run 级原子按规则合并成块，不依赖句末标点；规则见 assembleTimedTranscript）
    static let hardTerminators: Set<Unicode.Scalar> = ["。", "！", "？", "!", "?", ".", "…"]
    static let softTerminators: Set<Unicode.Scalar> = ["，", "、", "；", ";", ","]
    static let trailingClosers: Set<Unicode.Scalar> = ["”", "’", "」", "』", "）", ")", "]", "】"]
    static let softTerminatorMinSpanSeconds: TimeInterval = 8
    static let pauseSealSeconds: TimeInterval = 0.8
    static let maxBlockSpanSeconds: TimeInterval = 30

    /// 终稿装配（文本 + 时间块）。text == clean(assembleParagraphs(results)).trimmingCharacters(in: .whitespacesAndNewlines)；
    /// blocks 从 text 切片而来，TimedTranscript.joined(blocks) == text。
    /// 原子（run；无 run 的片段整段一个原子）顺序合并成块，处理原子 a 之后遇下一原子 n 满足任一条件即封块：
    /// ① n 前有段落换行；② a 去尾部空白/右引号右括号后以硬终止符结尾；③ 以软终止符结尾且块跨度 ≥ 8 s；
    /// ④ 与 n 之间停顿 ≥ 0.8 s；⑤ 并入 n 会让块跨度 > 30 s。对齐失败 → 退化为单块（start 0）。
    static func assembleTimedTranscript(
        _ results: [TimedText],
        gapThreshold: TimeInterval = 1.5
    ) -> TimedTranscript {
        let core = assembleCore(results, gapThreshold: gapThreshold)
        let assembledString = String(String.UnicodeScalarView(core.assembled))
        let cleanedString = clean(assembledString).trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackBlocks = cleanedString.isEmpty
            ? []
            : [TimedTranscriptBlock(start: 0, text: cleanedString, afterNewline: false)]

        let cleaned = Array(cleanedString.unicodeScalars)
        guard let offsets = cleanedOffsets(
            assembled: core.assembled,
            cleaned: cleaned,
            entries: core.atoms.map(\.entry)
        ) else {
            NSLog("[VowKy][SpeechAnalyzer] 时间块对齐失败，退化为单块")
            return TimedTranscript(text: cleanedString, blocks: fallbackBlocks)
        }
        let slices = sliceAtoms(core.atoms, offsets: offsets, cleaned: cleaned)
        let blocks = mergeIntoBlocks(slices)
        guard TimedTranscript.joined(blocks) == cleanedString else {
            NSLog("[VowKy][SpeechAnalyzer] 时间块对齐失败，退化为单块")
            return TimedTranscript(text: cleanedString, blocks: fallbackBlocks)
        }
        return TimedTranscript(text: cleanedString, blocks: blocks)
    }

    /// 贪心双指针：cleaned 必须是 assembled 的子序列；返回每个 entries 偏移在 cleaned 中的对应偏移（= 该偏移之前被保留的标量数）。
    /// 不是子序列 → nil。internal 供单测。
    static func cleanedOffsets(
        assembled: [Unicode.Scalar],
        cleaned: [Unicode.Scalar],
        entries: [Int]
    ) -> [Int]? {
        // kept[i] = assembled[0..<i] 中被保留（匹配进 cleaned）的标量数；长度 assembled.count + 1，
        // entry 可以等于 assembled.count（尾部空白片段被裁后钉在末尾）。
        var kept = [Int](repeating: 0, count: assembled.count + 1)
        var j = 0
        for i in assembled.indices {
            var matched = false
            if j < cleaned.count, assembled[i] == cleaned[j] {
                matched = true
                j += 1
            }
            kept[i + 1] = kept[i] + (matched ? 1 : 0)
        }
        guard j == cleaned.count else { return nil }
        return entries.map { kept[min(max($0, 0), assembled.count)] }
    }

    /// 原子：在 assembled 中的入口偏移 + 音频时间
    private typealias Atom = (entry: Int, start: TimeInterval, end: TimeInterval)

    /// 切片后的原子（文本取自清理后的终稿；afterNewline = 它认领了前面那个段落换行）
    private struct AtomSlice {
        let start: TimeInterval
        let end: TimeInterval
        let text: [Unicode.Scalar]
        let afterNewline: Bool
    }

    /// 逐字复刻 assembleParagraphs 的片段级间隙与裁剪算法，并为每个片段登记它的原子。
    private static func assembleCore(
        _ results: [TimedText],
        gapThreshold: TimeInterval
    ) -> (assembled: [Unicode.Scalar], atoms: [Atom]) {
        var output: [Unicode.Scalar] = []
        var atoms: [Atom] = []
        var previousEnd: TimeInterval?
        // 空片段不参与间隙判断、不登记原子
        for piece in results where !piece.text.isEmpty {
            if let previousEnd, piece.start - previousEnd > gapThreshold {
                // 两端都裁（空格/制表，不含换行），再接段落换行
                let (trimmed, leadingRemoved) = trimBothEnds(output, in: .whitespaces)
                atoms = atoms.map { clampEntry($0, leadingRemoved: leadingRemoved, count: trimmed.count) }
                output = trimmed + ["\n"]
            }
            let base = output.count
            if piece.runs.isEmpty {
                atoms.append((base, piece.start, piece.end))
            } else {
                var lastEnd = piece.start
                for run in piece.runs {
                    let start = run.start ?? lastEnd
                    let end = run.end ?? start
                    atoms.append((base + run.scalarOffset, start, end))
                    lastEnd = max(lastEnd, end)
                }
            }
            output.append(contentsOf: piece.text.unicodeScalars)
            previousEnd = piece.end
        }
        let (assembled, leadingRemoved) = trimBothEnds(output, in: .whitespacesAndNewlines)
        atoms = atoms.map { clampEntry($0, leadingRemoved: leadingRemoved, count: assembled.count) }
        return (assembled, atoms)
    }

    private static func clampEntry(_ atom: Atom, leadingRemoved: Int, count: Int) -> Atom {
        (min(max(atom.entry - leadingRemoved, 0), count), atom.start, atom.end)
    }

    /// 按 CharacterSet 成员从两端裁标量；返回裁后数组与开头裁掉的标量数。
    private static func trimBothEnds(
        _ scalars: [Unicode.Scalar],
        in set: CharacterSet
    ) -> (trimmed: [Unicode.Scalar], leadingRemoved: Int) {
        var lower = 0
        var upper = scalars.count
        while lower < upper, set.contains(scalars[lower]) { lower += 1 }
        while upper > lower, set.contains(scalars[upper - 1]) { upper -= 1 }
        return (Array(scalars[lower..<upper]), lower)
    }

    /// 按对齐后的偏移切片：换行归后一个原子（同一偏移上多个原子只有第一个认领）；
    /// 丢掉文本为空且未认领换行的原子（对拼接零贡献）。
    private static func sliceAtoms(
        _ atoms: [Atom],
        offsets lo: [Int],
        cleaned: [Unicode.Scalar]
    ) -> [AtomSlice] {
        let newline: Unicode.Scalar = "\n"
        let count = atoms.count
        var slices: [AtomSlice] = []
        for k in 0..<count {
            let low = lo[k]
            let nextLow = k + 1 < count ? lo[k + 1] : cleaned.count
            let afterNewline = k > 0 && low > lo[k - 1] && cleaned[low - 1] == newline
            var high = nextLow
            if k + 1 < count, nextLow > low, cleaned[nextLow - 1] == newline {
                high = nextLow - 1 // 给下一原子认领
            }
            let text = Array(cleaned[low..<max(low, high)])
            if text.isEmpty && !afterNewline { continue }
            slices.append(AtomSlice(start: atoms[k].start, end: atoms[k].end, text: text, afterNewline: afterNewline))
        }
        return slices
    }

    /// 原子顺序合并成块：块的 start/afterNewline 取块首原子，文本直接相连；最后一个原子之后无条件封块。
    private static func mergeIntoBlocks(_ slices: [AtomSlice]) -> [TimedTranscriptBlock] {
        var blocks: [TimedTranscriptBlock] = []
        var blockStart: TimeInterval = 0
        var blockAfterNewline = false
        var blockText: [Unicode.Scalar] = []
        var blockOpen = false
        for (index, atom) in slices.enumerated() {
            if !blockOpen {
                blockStart = atom.start
                blockAfterNewline = atom.afterNewline
                blockText = []
                blockOpen = true
            }
            blockText.append(contentsOf: atom.text)
            if index + 1 < slices.count,
               !shouldSeal(after: atom, next: slices[index + 1], blockStart: blockStart) {
                continue
            }
            blocks.append(TimedTranscriptBlock(
                start: blockStart,
                text: String(String.UnicodeScalarView(blockText)),
                afterNewline: blockAfterNewline
            ))
            blockOpen = false
        }
        return blocks
    }

    private static func shouldSeal(after atom: AtomSlice, next: AtomSlice, blockStart: TimeInterval) -> Bool {
        // ① 段落换行
        if next.afterNewline { return true }
        // ②③ 终止符（文本为空/全是空白与右引号的原子不参与）
        if let last = lastMeaningfulScalar(atom.text) {
            if hardTerminators.contains(last) { return true }
            if softTerminators.contains(last), atom.end - blockStart >= softTerminatorMinSpanSeconds { return true }
        }
        // ④ 停顿
        if next.start - atom.end >= pauseSealSeconds { return true }
        // ⑤ 跨度上限
        if next.end - blockStart > maxBlockSpanSeconds { return true }
        return false
    }

    /// 去掉尾部空白与右引号/右括号后的末标量
    private static func lastMeaningfulScalar(_ text: [Unicode.Scalar]) -> Unicode.Scalar? {
        var index = text.count - 1
        while index >= 0 {
            let scalar = text[index]
            if CharacterSet.whitespacesAndNewlines.contains(scalar) || trailingClosers.contains(scalar) {
                index -= 1
                continue
            }
            return scalar
        }
        return nil
    }

    private static func replacing(_ text: String, pattern: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        return regex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: template
        )
    }
}
