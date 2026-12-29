import Foundation

// MARK: - Segment Classification Helpers

/// Additional kinsoku/sticky sets not in UnicodeData.swift

private let forwardStickyGlueScalars: Set<Unicode.Scalar> = [
    "'", "\u{2018}", // ' and '
]

private let arabicNoSpaceTrailingPunctuation: Set<Unicode.Scalar> = [
    ":", ".", "\u{060C}", "\u{061B}",
]

private let myanmarMedialGlueScalars: Set<Unicode.Scalar> = [
    "\u{104F}",
]

private let closingQuoteChars: Set<Unicode.Scalar> = [
    "\"", "\u{2019}", "\u{201D}", "\u{00BB}", "\u{203A}",
    "\u{300D}", "\u{300F}", "\u{3011}", "\u{300B}", "\u{3009}", "\u{3015}", "\u{FF09}",
]

private let numericJoinerChars: Set<Unicode.Scalar> = [
    ":", "-", "/", "\u{00D7}", ",", ".", "+",
    "\u{2013}", // en dash
    "\u{2014}", // em dash
]

// MARK: - Segment Predicate Helpers

func isLeftStickyPunctuationSegment(_ segment: String) -> Bool {
    if isEscapedQuoteClusterSegment(segment) { return true }
    var sawPunctuation = false
    for scalar in segment.unicodeScalars {
        if leftStickyPunctuation.contains(scalar) {
            sawPunctuation = true
            continue
        }
        if sawPunctuation && isCombiningMark(scalar) { continue }
        return false
    }
    return sawPunctuation
}

func isCJKLineStartProhibitedSegment(_ segment: String) -> Bool {
    guard !segment.isEmpty else { return false }
    for scalar in segment.unicodeScalars {
        if !kinsokuStartScalars.contains(scalar) && !leftStickyPunctuation.contains(scalar) {
            return false
        }
    }
    return true
}

func isForwardStickyClusterSegment(_ segment: String) -> Bool {
    if isEscapedQuoteClusterSegment(segment) { return true }
    guard !segment.isEmpty else { return false }
    for scalar in segment.unicodeScalars {
        if !kinsokuEndScalars.contains(scalar)
            && !forwardStickyGlueScalars.contains(scalar)
            && !isCombiningMark(scalar) {
            return false
        }
    }
    return true
}

func isEscapedQuoteClusterSegment(_ segment: String) -> Bool {
    var sawQuote = false
    for scalar in segment.unicodeScalars {
        if scalar == "\\" || isCombiningMark(scalar) { continue }
        if kinsokuEndScalars.contains(scalar)
            || leftStickyPunctuation.contains(scalar)
            || forwardStickyGlueScalars.contains(scalar) {
            sawQuote = true
            continue
        }
        return false
    }
    return sawQuote
}

func endsWithArabicNoSpacePunctuation(_ segment: String) -> Bool {
    guard let last = segment.unicodeScalars.last,
        arabicNoSpaceTrailingPunctuation.contains(last)
    else { return false }
    return containsArabicScript(segment)
}

func endsWithMyanmarMedialGlue(_ segment: String) -> Bool {
    guard let last = segment.unicodeScalars.last else { return false }
    return myanmarMedialGlueScalars.contains(last)
}

func isRepeatedSingleCharRun(_ segment: String, char: String) -> Bool {
    guard !segment.isEmpty, !char.isEmpty else { return false }
    let target = char.unicodeScalars.first!
    for scalar in segment.unicodeScalars {
        if scalar != target { return false }
    }
    return true
}

func splitLeadingSpaceAndMarks(_ segment: String) -> (space: String, marks: String)? {
    guard segment.utf8.count >= 2, segment.utf8.first == 0x20 else { return nil }
    guard segment.utf16.count >= 2 else { return nil }
    let marks = String(segment.dropFirst())
    let allMarks = marks.unicodeScalars.allSatisfy { isCombiningMark($0) }
    guard allMarks else { return nil }
    return (" ", marks)
}

func splitTrailingForwardStickyCluster(_ text: String) -> (head: String, tail: String)? {
    let scalars = text.unicodeScalars
    var splitIndex = scalars.endIndex

    while splitIndex > scalars.startIndex {
        let previous = scalars.index(before: splitIndex)
        let ch = scalars[previous]
        if isCombiningMark(ch)
            || kinsokuEndScalars.contains(ch)
            || forwardStickyGlueScalars.contains(ch)
        {
            splitIndex = previous
            continue
        }
        break
    }

    guard splitIndex > scalars.startIndex, splitIndex < scalars.endIndex else { return nil }
    return (String(text[..<splitIndex]), String(text[splitIndex...]))
}

// MARK: - In-Place Compaction Helpers

private func moveSegment(_ seg: inout MergedSegmentation, from read: Int, to write: Int) {
    guard write != read else { return }
    seg.texts[write] = seg.texts[read]
    seg.isWordLike[write] = seg.isWordLike[read]
    seg.kinds[write] = seg.kinds[read]
    seg.starts[write] = seg.starts[read]
}

private func writeMergedSegment(
    _ seg: inout MergedSegmentation,
    at write: Int,
    from start: Int,
    to end: Int,
    isWordLike: Bool,
    kind: SegmentBreakKind
) {
    var totalBytes = 0
    for index in start..<end { totalBytes += seg.texts[index].utf8.count }
    var merged = ""
    merged.reserveCapacity(totalBytes)
    for index in start..<end { merged.append(seg.texts[index]) }
    seg.texts[write] = merged
    seg.isWordLike[write] = isWordLike
    seg.kinds[write] = kind
    seg.starts[write] = seg.starts[start]
}

private func truncateSegments(_ seg: inout MergedSegmentation, to count: Int) {
    let excess = seg.texts.count - count
    if excess > 0 {
        seg.texts.removeLast(excess)
        seg.isWordLike.removeLast(excess)
        seg.kinds.removeLast(excess)
        seg.starts.removeLast(excess)
    }
}

// MARK: - Text Run Boundary

private func isTextRunBoundary(_ kind: SegmentBreakKind) -> Bool {
    kind == .space || kind == .preservedSpace || kind == .zeroWidthBreak || kind == .hardBreak
}

// MARK: - URL Merging

private func isUrlSchemeSegment(_ text: String) -> Bool {
    guard text.hasSuffix(":") else { return false }
    let prefix = text.dropLast()
    guard !prefix.isEmpty else { return false }
    return prefix.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "." || $0 == "-") }
}

private func isUrlLikeRunStart(_ seg: MergedSegmentation, index: Int) -> Bool {
    let text = seg.texts[index]
    if text.utf8.first == 0x77, text.hasPrefix("www.") { return true }
    if index + 1 < seg.count,
        seg.kinds[index + 1] == .text,
        text.utf8.last == 0x3A,
        seg.texts[index + 1] == "//",
        isUrlSchemeSegment(text)
    {
        return true
    }
    return false
}

private func isUrlQueryBoundarySegment(_ text: String) -> Bool {
    guard text.utf8.count >= 4, text.utf8.contains(0x3F) else { return false }
    return text.contains("?") && (text.contains("://") || text.hasPrefix("www."))
}

func mergeUrlLikeAndQueryRuns(_ seg: inout MergedSegmentation) {
    let count = seg.count
    guard count > 1 else { return }

    var read = 0
    var write = 0

    while read < count {
        let startIdx = read
        if seg.kinds[read] == .text,
            read + 1 < count,
            !isTextRunBoundary(seg.kinds[read + 1]),
            isUrlLikeRunStart(seg, index: read)
        {
            var j = read + 1
            while j < count, !isTextRunBoundary(seg.kinds[j]) {
                let endsQuery = seg.texts[j].utf8.contains(0x3F) && seg.texts[j].contains("?")
                j += 1
                if endsQuery { break }
            }
            writeMergedSegment(
                &seg, at: write, from: startIdx, to: j, isWordLike: true, kind: .text
            )
            read = j
        } else {
            if seg.texts[startIdx].isEmpty {
                read += 1
                continue
            }
            moveSegment(&seg, from: startIdx, to: write)
            read += 1
        }

        let emitted = write
        write += 1

        if read < count,
            !isTextRunBoundary(seg.kinds[read]),
            isUrlQueryBoundarySegment(seg.texts[emitted])
        {
            let queryStart = read
            var q = read
            var hasContent = false
            while q < count, !isTextRunBoundary(seg.kinds[q]) {
                if !seg.texts[q].isEmpty { hasContent = true }
                q += 1
            }
            if hasContent {
                if q > queryStart + 1 {
                    writeMergedSegment(
                        &seg, at: write, from: queryStart, to: q, isWordLike: true, kind: .text
                    )
                } else {
                    moveSegment(&seg, from: queryStart, to: write)
                    seg.isWordLike[write] = true
                    seg.kinds[write] = .text
                }
                write += 1
                read = q
            }
        }
    }

    truncateSegments(&seg, to: write)
}

// MARK: - Numeric Run Merging

private func classifyNumericRunSegment(_ text: String) -> (isNumeric: Bool, hasDigit: Bool) {
    guard !text.isEmpty else { return (false, false) }
    var hasDigit = false
    for scalar in text.unicodeScalars {
        let value = scalar.value
        if value >= 0x30 && value <= 0x39 {
            hasDigit = true
            continue
        }
        if numericJoinerChars.contains(scalar) { continue }
        if value >= 0x80 && isDecimalDigit(scalar) {
            hasDigit = true
            continue
        }
        return (false, false)
    }
    return (true, hasDigit)
}

func mergeNumericRuns(_ seg: inout MergedSegmentation) {
    let count = seg.count
    guard count > 0 else { return }

    var read = 0
    var write = 0

    while read < count {
        let startIdx = read
        if seg.kinds[read] == .text,
            !seg.isWordLike[read] || (read + 1 < count && seg.kinds[read + 1] == .text),
            let first = seg.texts[read].utf8.first,
            first >= 0x80 || (first >= 0x2B && first <= 0x3A)
        {
            let classification = classifyNumericRunSegment(seg.texts[read])
            if classification.isNumeric && classification.hasDigit {
                var j = read + 1
                while j < count,
                    seg.kinds[j] == .text,
                    let nextFirst = seg.texts[j].utf8.first,
                    nextFirst >= 0x80 || (nextFirst >= 0x2B && nextFirst <= 0x3A),
                    classifyNumericRunSegment(seg.texts[j]).isNumeric
                {
                    j += 1
                }
                if j > startIdx + 1 {
                    writeMergedSegment(
                        &seg, at: write, from: startIdx, to: j, isWordLike: true, kind: .text
                    )
                } else {
                    moveSegment(&seg, from: startIdx, to: write)
                    seg.isWordLike[write] = true
                }
                read = j
                write += 1
                continue
            }
        }

        moveSegment(&seg, from: startIdx, to: write)
        read += 1
        write += 1
    }

    truncateSegments(&seg, to: write)
}

// MARK: - Hyphenated Numeric Splitting

private func hyphenatedNumericParts(_ text: String) -> [Substring]? {
    let utf8 = text.utf8
    guard utf8.count >= 3,
        let first = utf8.first,
        first >= 0x80 || (first >= 0x2B && first <= 0x3A && first != 0x2D),
        utf8.contains(0x2D)
    else {
        return nil
    }
    let classification = classifyNumericRunSegment(text)
    guard classification.isNumeric, classification.hasDigit, text.contains("-") else {
        return nil
    }
    let parts = text.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count > 1 else { return nil }
    for part in parts {
        if part.isEmpty || !part.unicodeScalars.contains(where: isDecimalDigit) {
            return nil
        }
    }
    return parts
}

func splitHyphenatedNumericRuns(_ seg: inout MergedSegmentation) {
    let oldCount = seg.count
    guard oldCount > 0 else { return }

    var firstSplit = -1
    var totalExtra = 0
    for i in 0..<oldCount {
        guard seg.kinds[i] == .text, let parts = hyphenatedNumericParts(seg.texts[i]) else {
            continue
        }
        if firstSplit < 0 { firstSplit = i }
        totalExtra += parts.count - 1
    }
    guard totalExtra > 0 else { return }

    let newCount = oldCount + totalExtra
    seg.texts.append(contentsOf: repeatElement("", count: totalExtra))
    seg.isWordLike.append(contentsOf: repeatElement(false, count: totalExtra))
    seg.kinds.append(contentsOf: repeatElement(SegmentBreakKind.text, count: totalExtra))
    seg.starts.append(contentsOf: repeatElement(0, count: totalExtra))

    var writeEnd = newCount
    var read = oldCount - 1
    while read >= firstSplit {
        if seg.kinds[read] == .text {
            let text = seg.texts[read]
            if let parts = hyphenatedNumericParts(text) {
                let writeStart = writeEnd - parts.count
                let baseStart = seg.starts[read]
                var offset = 0
                for (j, part) in parts.enumerated() {
                    var splitText = String(part)
                    if j < parts.count - 1 { splitText.append("-") }
                    let dest = writeStart + j
                    seg.texts[dest] = splitText
                    seg.isWordLike[dest] = true
                    seg.kinds[dest] = .text
                    seg.starts[dest] = baseStart + offset
                    offset += splitText.utf16.count
                }
                writeEnd = writeStart
                read -= 1
                continue
            }
        }

        writeEnd -= 1
        moveSegment(&seg, from: read, to: writeEnd)
        read -= 1
    }
}

// MARK: - ASCII Punctuation Chain Merging

private func isAsciiPunctuationChainSegment(_ text: String) -> Bool {
    guard !text.isEmpty else { return false }
    for ch in text {
        if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "," || ch == ":" || ch == ";") {
            continue
        }
        return false
    }
    return true
}

private func hasTrailingAsciiPunctuationJoiners(_ text: String) -> Bool {
    guard let lastByte = text.utf8.last,
        lastByte == 0x2C || lastByte == 0x3A || lastByte == 0x3B
    else { return false }
    guard let last = text.last else { return false }
    return last == "," || last == ":" || last == ";"
}

func mergeAsciiPunctuationChains(_ seg: inout MergedSegmentation) {
    let count = seg.count
    guard count > 1 else { return }

    var read = 0
    var write = 0

    while read < count {
        let startIdx = read
        if seg.kinds[read] == .text,
            seg.isWordLike[read],
            read + 1 < count,
            seg.kinds[read + 1] == .text,
            seg.isWordLike[read + 1],
            hasTrailingAsciiPunctuationJoiners(seg.texts[read]),
            isAsciiPunctuationChainSegment(seg.texts[read])
        {
            var j = read + 1
            var trailingJoiner = true
            while trailingJoiner,
                j < count,
                seg.kinds[j] == .text,
                seg.isWordLike[j],
                isAsciiPunctuationChainSegment(seg.texts[j])
            {
                trailingJoiner = hasTrailingAsciiPunctuationJoiners(seg.texts[j])
                j += 1
            }
            if j > startIdx + 1 {
                writeMergedSegment(
                    &seg, at: write, from: startIdx, to: j, isWordLike: true, kind: .text
                )
            } else {
                moveSegment(&seg, from: startIdx, to: write)
            }
            read = j
        } else {
            moveSegment(&seg, from: startIdx, to: write)
            read += 1
        }
        write += 1
    }

    truncateSegments(&seg, to: write)
}

// MARK: - Glue-Connected Text Run Merging

private func absorbTrailingGlueAndText(
    _ seg: MergedSegmentation,
    count: Int,
    read: inout Int,
    wordLike: inout Bool
) {
    while read < count, seg.kinds[read] == .glue {
        while read < count, seg.kinds[read] == .glue { read += 1 }
        if read < count, seg.kinds[read] == .text {
            wordLike = wordLike || seg.isWordLike[read]
            read += 1
        }
    }
}

func mergeGlueConnectedTextRuns(_ seg: inout MergedSegmentation) {
    let count = seg.count
    guard count > 0 else { return }

    var read = 0
    var write = 0

    while read < count {
        let startIdx = read
        let kind = seg.kinds[read]
        if kind == .glue {
            read += 1
            while read < count, seg.kinds[read] == .glue { read += 1 }
            if read < count, seg.kinds[read] == .text {
                var wordLike = seg.isWordLike[read]
                read += 1
                absorbTrailingGlueAndText(seg, count: count, read: &read, wordLike: &wordLike)
                writeMergedSegment(
                    &seg, at: write, from: startIdx, to: read, isWordLike: wordLike, kind: .text
                )
            } else if read > startIdx + 1 {
                writeMergedSegment(
                    &seg, at: write, from: startIdx, to: read, isWordLike: false, kind: .glue
                )
            } else {
                moveSegment(&seg, from: startIdx, to: write)
                seg.isWordLike[write] = false
            }
        } else if kind == .text, read + 1 < count, seg.kinds[read + 1] == .glue {
            var wordLike = seg.isWordLike[read]
            read += 1
            absorbTrailingGlueAndText(seg, count: count, read: &read, wordLike: &wordLike)
            writeMergedSegment(
                &seg, at: write, from: startIdx, to: read, isWordLike: wordLike, kind: .text
            )
        } else {
            moveSegment(&seg, from: startIdx, to: write)
            read += 1
        }
        write += 1
    }

    truncateSegments(&seg, to: write)
}

// MARK: - CJK Forward-Sticky Carry

func carryTrailingForwardStickyAcrossCJKBoundary(_ seg: inout MergedSegmentation) {
    guard seg.count > 1 else { return }
    for i in 0..<(seg.count - 1) {
        guard seg.kinds[i] == .text, seg.kinds[i + 1] == .text else { continue }
        guard let lastByte = seg.texts[i].utf8.last, lastByte == 0x27 || lastByte >= 0x80 else {
            continue
        }
        guard isCJK(seg.texts[i]), isCJK(seg.texts[i + 1]) else { continue }

        guard let split = splitTrailingForwardStickyCluster(seg.texts[i]) else { continue }
        seg.texts[i] = split.head
        seg.texts[i + 1] = split.tail + seg.texts[i + 1]
        seg.starts[i + 1] = seg.starts[i] + split.head.utf16.count
    }
}
