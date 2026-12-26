import CoreGraphics

/// Retained native array storage, including the allocation header when there is a buffer.
func preparedBufferBytes<Element>(_ array: [Element]) -> Int {
    array.capacity == 0 ? 0 : 32 + array.capacity * MemoryLayout<Element>.stride
}

/// Scale each measured operand before a line adds or compares it. A native walk reads it as-is.
func scaledMeasurement(_ value: Float, by factor: Float?) -> Float {
    guard let factor else { return value }
    return value * factor
}

// MARK: - Internal Core

/// Plain and caller-supplied cores can have distinct fit and paint advances. Attributed
/// preparations need only the exceptions to the first font's soft-hyphen measurement.
enum LineEndAdvances: Sendable {
    case supplied(fit: [Float], paint: [Float])
    case attributed(hyphens: [Int: Float], zero: Float = 0)

    private static func shared(_ fit: [Float], _ paint: [Float]) -> Bool {
        fit.withUnsafeBufferPointer { left in
            paint.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }

    var bufferBytes: Int {
        switch self {
        case .supplied(let fit, let paint):
            return preparedBufferBytes(fit)
                + (Self.shared(fit, paint) ? 0 : preparedBufferBytes(paint))
        case .attributed(let hyphens, _):
            return hyphens.isEmpty ? 0 : 64 + hyphens.capacity * MemoryLayout<(Int, Float)>.stride
        }
    }

    func scaled(by factor: Float) -> Self {
        switch self {
        case .supplied(let fit, let paint):
            let scaled = fit.map { $0 * factor }
            return .supplied(
                fit: scaled, paint: Self.shared(fit, paint) ? scaled : paint.map { $0 * factor })
        case .attributed(let hyphens, let zero):
            // Carry the actual product even for zero to preserve the sign at each scale.
            return .attributed(hyphens: hyphens.mapValues { $0 * factor }, zero: zero * factor)
        }
    }
}

/// Internal storage shared by both `PreparedText` and `PreparedTextWithSegments`.
/// Contains all cached segment widths and metadata needed for arithmetic reflow.
struct PreparedCore: @unchecked Sendable {
    /// Per-segment measured widths.
    let widths: [Float]

    let lineEnds: LineEndAdvances

    /// Break classification for each segment.
    let kinds: [SegmentBreakKind]

    /// True if all segments are text, space, or zero-width-break —
    /// enables a stripped-down fast-path line walker.
    let simpleLineWalkFastPath: Bool

    /// Per-grapheme widths for segments that may need overflow-wrap breaking.
    /// `nil` for segments that don't need grapheme-level breaking.
    let breakableWidths: BreakableWidths

    /// Width of a visible hyphen `-` in the current font.
    /// Used when a soft-hyphen break is chosen.
    let discretionaryHyphenWidth: Float

    /// Tab stop advance: `spaceWidth * 8`.
    let tabStopAdvance: Float

    /// Hard-break chunk boundaries. Normal text has one chunk covering everything.
    /// Pre-wrap text with `\n` characters splits into multiple chunks.
    let chunks: [PreparedLineChunk]

    func fitAdvance(at index: Int) -> Float {
        switch lineEnds {
        case .supplied(let fit, _): return fit[index]
        case .attributed(let hyphens, let zero):
            switch kinds[index] {
            case .text, .glue: return widths[index]
            case .softHyphen: return hyphens[index] ?? discretionaryHyphenWidth
            case .space, .preservedSpace, .tab, .hardBreak, .zeroWidthBreak: return zero
            }
        }
    }

    func paintAdvance(at index: Int) -> Float {
        if case .supplied(_, let paint) = lineEnds { return paint[index] }
        return fitAdvance(at: index)
    }

    /// An indexed view shares the supplied array or derives each attributed advance on demand.
    enum AdvanceView: RandomAccessCollection, Sendable {
        case supplied([Float])
        case attributed(PreparedCore)

        var startIndex: Int { 0 }

        var endIndex: Int {
            switch self {
            case .supplied(let values): return values.count
            case .attributed(let core): return core.kinds.count
            }
        }

        subscript(index: Int) -> Float {
            switch self {
            case .supplied(let values): return values[index]
            case .attributed(let core): return core.fitAdvance(at: index)
            }
        }
    }

    var lineEndFitAdvances: AdvanceView {
        if case .supplied(let fit, _) = lineEnds { return .supplied(fit) }
        return .attributed(self)
    }

    var lineEndPaintAdvances: AdvanceView {
        if case .supplied(_, let paint) = lineEnds { return .supplied(paint) }
        return .attributed(self)
    }

    var measurementBytes: Int {
        preparedBufferBytes(widths) + lineEnds.bufferBytes + breakableWidths.bufferBytes
    }

    /// The same core at another size: every width and advance multiplied by
    /// `factor` — pure arithmetic, no measuring — for text whose fonts scale
    /// uniformly. Kinds, chunks, and the fast-path flag are unchanged.
    func scaled(by factor: Float, scaledWidths: [Float]? = nil) -> PreparedCore {
        PreparedCore(
            widths: scaledWidths ?? widths.map { $0 * factor },
            lineEnds: lineEnds.scaled(by: factor),
            kinds: kinds,
            simpleLineWalkFastPath: simpleLineWalkFastPath,
            breakableWidths: breakableWidths.scaled(by: factor),
            discretionaryHyphenWidth: discretionaryHyphenWidth * factor,
            tabStopAdvance: tabStopAdvance * factor,
            chunks: chunks
        )
    }
}

extension PreparedCore {
    init(
        widths: [Float], lineEndFitAdvances: [Float], lineEndPaintAdvances: [Float],
        kinds: [SegmentBreakKind], simpleLineWalkFastPath: Bool,
        breakableWidths: BreakableWidths, discretionaryHyphenWidth: Float,
        tabStopAdvance: Float, chunks: [PreparedLineChunk]
    ) {
        self.init(
            widths: widths,
            lineEnds: .supplied(fit: lineEndFitAdvances, paint: lineEndPaintAdvances),
            kinds: kinds, simpleLineWalkFastPath: simpleLineWalkFastPath,
            breakableWidths: breakableWidths, discretionaryHyphenWidth: discretionaryHyphenWidth,
            tabStopAdvance: tabStopAdvance, chunks: chunks)
    }

    /// The plain-text builder supplies a dense array, including unbreakable positions.
    init(
        widths: [Float], lineEndFitAdvances: [Float], lineEndPaintAdvances: [Float],
        kinds: [SegmentBreakKind], simpleLineWalkFastPath: Bool,
        breakableWidths: [ContiguousArray<Float>?], discretionaryHyphenWidth: Float,
        tabStopAdvance: Float, chunks: [PreparedLineChunk]
    ) {
        self.init(
            widths: widths, lineEndFitAdvances: lineEndFitAdvances,
            lineEndPaintAdvances: lineEndPaintAdvances, kinds: kinds,
            simpleLineWalkFastPath: simpleLineWalkFastPath,
            breakableWidths: .dense(breakableWidths),
            discretionaryHyphenWidth: discretionaryHyphenWidth, tabStopAdvance: tabStopAdvance,
            chunks: chunks)
    }
}

/// Only segments with a measured overflow break need a row. A dense array costs less
/// when most segments have one. Both representations index the same segment space.
enum BreakableWidths: RandomAccessCollection, Sendable {
    typealias Row = ContiguousArray<Float>

    case dense([Row?])
    case sparse(count: Int, rows: [Int: Row])

    init(count: Int, rows: [Int: Row]) {
        let denseBytes = 32 + count * MemoryLayout<Row?>.stride
        if Self.tableBytes(rows) < denseBytes {
            self = .sparse(count: count, rows: rows)
        } else {
            var dense = [Row?](repeating: nil, count: count)
            for (index, row) in rows { dense[index] = row }
            self = .dense(dense)
        }
    }

    var startIndex: Int { 0 }

    var endIndex: Int {
        switch self {
        case .dense(let rows): return rows.count
        case .sparse(let count, _): return count
        }
    }

    subscript(index: Int) -> Row? {
        switch self {
        case .dense(let rows): return rows[index]
        case .sparse(_, let rows): return rows.isEmpty ? nil : rows[index]
        }
    }

    private static func tableBytes(_ rows: [Int: Row]) -> Int {
        rows.isEmpty ? 0 : 64 + rows.capacity * MemoryLayout<(Int, Row)>.stride
    }

    var bufferBytes: Int {
        func bytes(_ row: Row) -> Int {
            row.capacity == 0 ? 0 : 32 + row.capacity * MemoryLayout<Float>.stride
        }
        switch self {
        case .dense(let rows):
            var size = preparedBufferBytes(rows)
            for case let row? in rows { size += bytes(row) }
            return size
        case .sparse(_, let rows):
            return rows.values.reduce(Self.tableBytes(rows)) { $0 + bytes($1) }
        }
    }

    func scaled(by factor: Float) -> Self {
        func scale(_ row: Row) -> Row {
            var result = Row()
            result.reserveCapacity(row.count)
            for width in row { result.append(width * factor) }
            return result
        }
        switch self {
        case .dense(let rows): return .dense(rows.map { $0.map(scale) })
        case .sparse(let count, let rows):
            return .sparse(count: count, rows: rows.mapValues(scale))
        }
    }
}

/// A contiguous region between hard breaks.
struct PreparedLineChunk: Sendable {
    let startSegmentIndex: Int
    let endSegmentIndex: Int
    /// Includes the hard-break segment itself (for the line walker to consume it).
    let consumedEndSegmentIndex: Int
}

// MARK: - Public Types

/// The opaque result of `prepare()`.
///
/// Contains all cached segment widths and metadata needed for `layout()` to
/// compute line count and height using pure arithmetic — no CoreText calls,
/// no string work, no allocations.
///
/// Thread-safe and immutable after creation.
public struct PreparedText: @unchecked Sendable {
    let core: PreparedCore
}

/// Rich variant of `PreparedText` that also exposes segment text arrays
/// for custom rendering via `layoutWithLines()`, `walkLineRanges()`, and `layoutNextLine()`.
public struct PreparedTextWithSegments: @unchecked Sendable {
    let core: PreparedCore

    /// The text of each segment, in order.
    public let segments: [String]

    /// The break kind of each segment.
    public var kinds: [SegmentBreakKind] { core.kinds }

    /// The measured width of each segment.
    public var widths: [Float] { core.widths }
}
