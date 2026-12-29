import Foundation

// MARK: - Word Segmentation via CFStringTokenizer

private final class WordTokenizerSlot {
    private static let key = "PretextKit.WordTokenizerSlot" as NSString

    static var current: WordTokenizerSlot {
        let dictionary = Thread.current.threadDictionary
        if let slot = dictionary[key] as? WordTokenizerSlot { return slot }
        let slot = WordTokenizerSlot()
        dictionary[key] = slot
        return slot
    }

    var idle: (tokenizer: CFStringTokenizer, locale: Locale?, systemLocale: Locale)?
}

/// Use the tokenizer only inside this synchronous call. Nested calls need independent cursors.
func withWordTokenizer<T>(
    _ text: CFString, locale: Locale?, _ body: (CFStringTokenizer) throws -> T
) rethrows -> T {
    let slot = WordTokenizerSlot.current
    // A snapshot detects changes even for an autoupdating locale. Keep nil automatic in CF.
    let systemLocale = Locale.current
    let range = CFRangeMake(0, CFStringGetLength(text))
    let tokenizer: CFStringTokenizer
    if let idle = slot.idle, idle.locale == locale, idle.systemLocale == systemLocale {
        slot.idle = nil
        tokenizer = idle.tokenizer
        CFStringTokenizerSetString(tokenizer, text, range)
    } else {
        tokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault, text, range, kCFStringTokenizerUnitWord,
            locale.map { $0 as CFLocale }
        )
    }
    defer {
        // An empty range can leave the cursor holding the input. Move it onto a fixed token.
        CFStringTokenizerSetString(tokenizer, "0" as CFString, CFRangeMake(0, 1))
        _ = CFStringTokenizerAdvanceToNextToken(tokenizer)
        slot.idle = (tokenizer, locale, systemLocale)
    }
    return try body(tokenizer)
}

/// Segments text into words using CFStringTokenizer, then classifies
/// each character within segments by break kind.
func streamSegmentationPieces(
    _ text: String,
    locale: Locale?,
    whiteSpace: WhiteSpaceMode,
    _ body: (_ text: String, _ isWordLike: Bool, _ kind: SegmentBreakKind, _ utf16Start: Int) ->
        Void
) {
    let cfStr = text as CFString
    let length = CFStringGetLength(cfStr)
    guard length > 0 else { return }

    func streamUTF16(_ utf16: UnsafeBufferPointer<UInt16>) {
        let base = utf16.baseAddress!

        func emitRange(start: Int, end: Int, isWordLike: Bool) {
            var pos = start
            while pos < end {
                let pieceStart = pos
                let firstUnit = utf16[pos]
                let kind = classifyUTF16Unit(firstUnit, whiteSpace: whiteSpace)
                pos += 1

                while pos < end {
                    if classifyUTF16Unit(utf16[pos], whiteSpace: whiteSpace) != kind {
                        break
                    }
                    pos += 1
                }

                let pieceCount = pos - pieceStart
                let pieceText: String
                if pieceCount == 1 {
                    switch firstUnit {
                    case 0x0020: pieceText = " "
                    case 0x000A: pieceText = "\n"
                    case 0x0009: pieceText = "\t"
                    default:
                        pieceText = String(
                            decoding: UnsafeBufferPointer(start: base + pieceStart, count: 1),
                            as: UTF16.self
                        )
                    }
                } else {
                    pieceText = String(
                        decoding: UnsafeBufferPointer(start: base + pieceStart, count: pieceCount),
                        as: UTF16.self
                    )
                }
                body(pieceText, kind == .text && isWordLike, kind, pieceStart)
            }
        }

        withWordTokenizer(cfStr, locale: locale) { tokenizer in
            var lastEnd = 0
            while true {
                let tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
                if tokenType == [] { break }

                let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
                let tokenStart = range.location
                let tokenEnd = tokenStart + range.length
                guard tokenStart >= 0, range.length >= 0, tokenEnd <= length else { continue }

                if tokenStart > lastEnd {
                    emitRange(start: lastEnd, end: tokenStart, isWordLike: false)
                }
                if tokenEnd > tokenStart {
                    emitRange(start: tokenStart, end: tokenEnd, isWordLike: true)
                }
                lastEnd = tokenEnd
            }

            if lastEnd < length {
                emitRange(start: lastEnd, end: length, isWordLike: false)
            }
        }
    }

    withExtendedLifetime(cfStr) {
        if let utf16Ptr = CFStringGetCharactersPtr(cfStr) {
            streamUTF16(UnsafeBufferPointer(start: utf16Ptr, count: length))
        } else {
            withUnsafeTemporaryAllocation(of: UInt16.self, capacity: length) { temp in
                let tempBase = temp.baseAddress!
                CFStringGetCharacters(cfStr, CFRangeMake(0, length), tempBase)
                streamUTF16(UnsafeBufferPointer(start: UnsafePointer(tempBase), count: length))
            }
        }
    }
}

// MARK: - Break Kind Classification

@inline(__always)
private func classifyUTF16Unit(
    _ unit: UInt16,
    whiteSpace: WhiteSpaceMode
) -> SegmentBreakKind {
    if unit > 0x0020 && unit < 0x00A0 { return .text }
    guard let scalar = Unicode.Scalar(unit) else { return .text }
    return classifyBreakKindForMode(scalar, whiteSpace: whiteSpace)
}

/// Classify a scalar's break kind, respecting white-space mode.
private func classifyBreakKindForMode(_ scalar: Unicode.Scalar, whiteSpace: WhiteSpaceMode) -> SegmentBreakKind {
    if whiteSpace == .preWrap {
        switch scalar {
        case " ": return .preservedSpace
        case "\t": return .tab
        case "\n": return .hardBreak
        default: break
        }
    }
    return classifyBreakKind(scalar)
}
