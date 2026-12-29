import CoreGraphics
import CoreText
import Foundation

// MARK: - Prepare (Expensive, One-Time, Any Thread)

/// Segments text, measures each segment via CoreText, and caches widths.
///
/// This is the expensive one-time operation. Call once per `(text, font)` pair.
/// The returned `PreparedText` can then be used with `layout()` for cheap
/// arithmetic reflow at any width.
///
/// Thread-safe: can be called from any thread.
///
/// - Parameters:
///   - text: The text to prepare.
///   - font: The font to measure with.
///   - options: White-space mode and other options.
/// - Returns: An opaque handle for use with `layout()`.
public func prepare(
    _ text: String,
    font: FontDescriptor,
    options: PrepareOptions = PrepareOptions()
) -> PreparedText {
    let analysis = analyzeText(text, whiteSpace: options.whiteSpace)
    let measurer = SegmentMeasurer(font: font.font)
    let result = measureAnalysis(analysis, font: font, measurer: measurer)
    return PreparedText(core: result.core)
}

/// Rich variant that also exposes segment text for custom rendering.
///
/// Use with `layoutWithLines()`, `walkLineRanges()`, or `layoutNextLine()`.
public func prepareWithSegments(
    _ text: String,
    font: FontDescriptor,
    options: PrepareOptions = PrepareOptions()
) -> PreparedTextWithSegments {
    let analysis = analyzeText(text, whiteSpace: options.whiteSpace)
    let measurer = SegmentMeasurer(font: font.font)
    let result = measureAnalysis(analysis, font: font, measurer: measurer)
    return PreparedTextWithSegments(core: result.core, segments: result.segments)
}

// MARK: - Layout (Cheap, Every Resize, Any Thread)

/// Pure arithmetic over cached widths. Zero CoreText calls, zero string work.
///
/// Call this on every resize — it's designed to be extremely fast (~0.001ms per text).
///
/// - Parameters:
///   - prepared: The result of `prepare()`.
///   - maxWidth: The maximum line width.
///   - lineHeight: The height of each line.
/// - Returns: Line count and total height.
public func layout(
    _ prepared: PreparedText,
    maxWidth: CGFloat,
    lineHeight: CGFloat
) -> LayoutResult {
    let lineCount = countPreparedLines(prepared.core, maxWidth: Float(maxWidth))
    return LayoutResult(lineCount: lineCount, height: CGFloat(lineCount) * lineHeight)
}

/// Layout overload for `PreparedTextWithSegments`.
public func layout(
    _ prepared: PreparedTextWithSegments,
    maxWidth: CGFloat,
    lineHeight: CGFloat
) -> LayoutResult {
    let lineCount = countPreparedLines(prepared.core, maxWidth: Float(maxWidth))
    return LayoutResult(lineCount: lineCount, height: CGFloat(lineCount) * lineHeight)
}

// MARK: - Rich Layout APIs

/// Returns all lines with text content and cursor positions.
///
/// More expensive than `layout()` because it materializes line text strings.
/// Use when you need the actual text content of each line for rendering.
public func layoutWithLines(
    _ prepared: PreparedTextWithSegments,
    maxWidth: CGFloat,
    lineHeight: CGFloat
) -> LayoutLinesResult {
    var lines: [LayoutLine] = []

    walkPreparedLines(prepared.core, segments: prepared.segments, maxWidth: Float(maxWidth)) { internal_line in
        let text = materializeLineText(
            prepared.segments,
            core: prepared.core,
            line: internal_line
        )
        lines.append(LayoutLine(
            text: text,
            width: CGFloat(internal_line.width),
            start: LayoutCursor(segmentIndex: internal_line.startSegmentIndex, graphemeIndex: internal_line.startGraphemeIndex),
            end: LayoutCursor(segmentIndex: internal_line.endSegmentIndex, graphemeIndex: internal_line.endGraphemeIndex)
        ))
    }

    let height = CGFloat(lines.count) * lineHeight
    return LayoutLinesResult(lineCount: lines.count, height: height, lines: lines)
}

/// Walks lines without materializing text strings.
///
/// The most efficient way to get line geometry (widths, cursors) when you
/// don't need the text content. Ideal for shrink-wrap width calculation.
///
/// - Returns: The total number of lines.
@discardableResult
public func walkLineRanges(
    _ prepared: PreparedTextWithSegments,
    maxWidth: CGFloat,
    onLine: (LayoutLineRange) -> Void
) -> Int {
    var lineCount = 0
    walkPreparedLines(prepared.core, segments: prepared.segments, maxWidth: Float(maxWidth)) { internal_line in
        onLine(LayoutLineRange(
            width: CGFloat(internal_line.width),
            start: LayoutCursor(segmentIndex: internal_line.startSegmentIndex, graphemeIndex: internal_line.startGraphemeIndex),
            end: LayoutCursor(segmentIndex: internal_line.endSegmentIndex, graphemeIndex: internal_line.endGraphemeIndex)
        ))
        lineCount += 1
    }
    return lineCount
}

/// Steps one line at a time for variable-width flows.
///
/// Returns the next line starting from `start`, or `nil` if the text is exhausted.
/// Chain the returned line's `end` cursor as the next `start` to iterate.
///
/// This enables text flowing around obstacles where each line may have a different width.
public func layoutNextLine(
    _ prepared: PreparedTextWithSegments,
    start: LayoutCursor,
    maxWidth: CGFloat
) -> LayoutLine? {
    let core = prepared.core
    let segments = prepared.segments
    let totalSegments = segments.count

    guard start.segmentIndex < totalSegments else { return nil }

    var result: LayoutLine?
    walkSingleLine(core, start: start, maxWidth: Float(maxWidth)) { internal_line in
        let text = materializeLineText(segments, core: core, line: internal_line)
        result = LayoutLine(
            text: text,
            width: CGFloat(internal_line.width),
            start: LayoutCursor(segmentIndex: internal_line.startSegmentIndex, graphemeIndex: internal_line.startGraphemeIndex),
            end: LayoutCursor(segmentIndex: internal_line.endSegmentIndex, graphemeIndex: internal_line.endGraphemeIndex)
        )
    }
    return result
}

// MARK: - Cache Management

/// Clears all cached segment measurements.
///
/// Call when fonts change dynamically or to free memory.
public func clearCache() {
    sharedMetricsCache.clear()
}

/// Sets the locale for word segmentation. Also clears the cache.
///
/// Use before `prepare()` when the app needs a specific locale for
/// word breaking (e.g., Thai requires locale context).
public func setLocale(_ locale: Locale?) {
    setAnalysisLocale(locale)
    sharedMetricsCache.clear()
}

// MARK: - Internal Text Materialization

/// Build the text string for a laid-out line from segments.
private func materializeLineText(
    _ segments: [String],
    core: PreparedCore,
    line: InternalLayoutLine
) -> String {
    var text = ""

    for i in line.startSegmentIndex..<line.endSegmentIndex {
        let segText = segments[i]
        let kind = core.measurements[i].kind

        if kind == .space && i == line.endSegmentIndex - 1 { continue }

        if i == line.startSegmentIndex && line.startGraphemeIndex > 0 {
            let graphemes = Array(segText)
            text += graphemes[line.startGraphemeIndex...].map(String.init).joined()
        } else if i == line.endSegmentIndex - 1 && line.endGraphemeIndex > 0 {
            let graphemes = Array(segText)
            let endIdx = min(line.endGraphemeIndex, graphemes.count)
            text += graphemes[..<endIdx].map(String.init).joined()
        } else if kind == .softHyphen {
            if i == line.endSegmentIndex - 1 {
                text += "-"
            }
        } else {
            text += segText
        }
    }

    return text
}

// MARK: - Single-line arithmetic

/// The walk needs individual measurements, including advances that differ from the
/// visible width. Concrete inputs let the compiler specialize both the walk and its reach.
protocol SingleLineInput {
    var segmentCount: Int { get }
    var tabStopAdvance: Float { get }
    func measurement(at index: Int) -> CompactMeasurements.Item
    func graphemeWidths(at index: Int) -> BreakableWidths.Row?
    func fitAdvance(at index: Int, item: CompactMeasurements.Item) -> Float
    func paintAdvance(at index: Int, item: CompactMeasurements.Item) -> Float
}

extension PreparedCore: SingleLineInput {
    var segmentCount: Int { measurements.count }

    @inline(__always)
    func measurement(at index: Int) -> CompactMeasurements.Item { measurements[index] }

    @inline(__always)
    func graphemeWidths(at index: Int) -> BreakableWidths.Row? { breakableWidths[index] }
}

extension LineBreakReader {
    // Keep the concrete call beside the generic walk and reach so a single-file build
    // can specialize both without exposing their implementations to package clients.
    func nextLine(
        start: LayoutCursor, maxWidth: Float, scale: Float?, tabStopAdvance: Float?
    ) -> LayoutLineRange? {
        var result: LayoutLineRange?
        walkSingleLine(
            self, start: start, maxWidth: maxWidth, scale: scale,
            tabStopAdvance: tabStopAdvance, attributedZero: attributedZero
        ) { line in
            result = LayoutLineRange(
                width: CGFloat(line.width),
                start: LayoutCursor(
                    segmentIndex: line.startSegmentIndex, graphemeIndex: line.startGraphemeIndex),
                end: LayoutCursor(
                    segmentIndex: line.endSegmentIndex, graphemeIndex: line.endGraphemeIndex),
                bounds: line.bounds)
        }
        return result
    }
}

/// Walk a single line from a given start position.
/// Internal rather than private: the attributed `layoutNextLine` steps
/// through prepared attributed text with the same walker.
///
/// A segment with measured grapheme widths breaks inside itself when it
/// is wider than the line: the line ends at the last grapheme that fits
/// (one at least), and a start cursor inside such a segment weighs only
/// its remaining graphemes. `tabStopAdvance` overrides the core's when
/// given.
///
/// The walk tests its width limit in three places, `overflows` for an
/// overlong segment and for its graphemes and `fits` for each later segment,
/// and each one it makes is folded into the line's `bounds`, so the line is
/// the same at every maximum width at which they hold. A line that ends at
/// its last break keeps the bounds that break left, with the walk's reach
/// past it refused: the segments the walk took past the break and dropped
/// bound no narrower width, since a width that refuses one of them ends the
/// line at the same break, and only a width that takes every segment up to
/// the walk's next break moves the line (`reach`). The tab advance reads the
/// line's width and the tab stop, never `maxWidth`.
func walkSingleLine<Input: SingleLineInput>(
    _ core: Input,
    start: LayoutCursor,
    maxWidth: Float,
    scale: Float? = nil,
    tabStopAdvance: Float? = nil,
    attributedZero: Float? = nil,
    onLine: (InternalLayoutLine) -> Void
) {
    let totalSegments = core.segmentCount
    guard start.segmentIndex < totalSegments else { return }
    let tabStop = tabStopAdvance ?? scaledMeasurement(core.tabStopAdvance, by: scale)
    let limit = maxWidth + lineFitEpsilon
    let zeroFit = attributedZero.map { scaledMeasurement($0, by: scale) }

    var lineW: Float = 0
    var hasContent = false
    var pendingBreakIndex = -1
    var pendingBreakPaintWidth: Float = 0
    var bounds = LineWidthBounds.always
    // The bounds as they stood at the pending break, which a line that ends
    // there keeps.
    var boundsAtBreak = LineWidthBounds.always
    let lineStart = start.segmentIndex
    let lineStartGrapheme = start.graphemeIndex

    for i in start.segmentIndex..<totalSegments {
        let item = core.measurement(at: i)
        let kind = item.kind

        if kind == .hardBreak {
            onLine(InternalLayoutLine(
                startSegmentIndex: lineStart,
                startGraphemeIndex: lineStartGrapheme,
                endSegmentIndex: i + 1,
                endGraphemeIndex: 0,
                width: lineW,
                bounds: bounds
            ))
            return
        }

        var advance: Float =
            kind == .tab
            ? getTabAdvance(lineW: lineW, tabStopAdvance: tabStop)
            : scaledMeasurement(item.width, by: scale)

        if !hasContent {
            if kind.isSimpleCollapsibleSpace { continue }
            // A resumed word uses only its remaining graphemes. A tab always uses its stop.
            let graphemeStart = i == lineStart ? lineStartGrapheme : 0
            let graphemeWidths = core.graphemeWidths(at: i)
            if graphemeStart > 0, kind != .tab, let graphemeWidths {
                advance = graphemeWidths.dropFirst(graphemeStart).reduce(0) {
                    $0 + scaledMeasurement($1, by: scale)
                }
            }
            // An overlong segment breaks inside itself: the line ends at
            // the last grapheme that fits, and the next line starts
            // there. A segment whose remaining graphemes fit after all
            // goes whole. A segment with no grapheme widths goes whole at
            // every width, and the first grapheme goes at every width, so
            // neither compares itself against the width.
            if let graphemeWidths, bounds.overflows(advance, pastLimit: limit) {
                var fitted: Float = 0
                var grapheme = graphemeStart
                while grapheme < graphemeWidths.count {
                    let graphemeWidth = scaledMeasurement(graphemeWidths[grapheme], by: scale)
                    if grapheme > graphemeStart,
                        bounds.overflows(fitted + graphemeWidth, pastLimit: limit)
                    {
                        break
                    }
                    fitted += graphemeWidth
                    grapheme += 1
                }
                if grapheme < graphemeWidths.count {
                    onLine(InternalLayoutLine(
                        startSegmentIndex: lineStart,
                        startGraphemeIndex: lineStartGrapheme,
                        endSegmentIndex: i,
                        endGraphemeIndex: grapheme,
                        width: fitted,
                        bounds: bounds
                    ))
                    return
                }
            }
            lineW = advance
            hasContent = true
            if kind.canBreakAfter {
                pendingBreakIndex = i
                pendingBreakPaintWidth = scaledMeasurement(
                    core.paintAdvance(at: i, item: item), by: scale)
                boundsAtBreak = bounds
            }
            continue
        }

        // Only the first segment can start inside a word. Later attributed text and glue
        // fit by their full advance. A hanging break still adds the signed, scaled zero.
        let fitW: Float
        if let zeroFit, kind != .softHyphen {
            fitW = lineW + (kind == .text || kind == .glue ? advance : zeroFit)
        } else {
            fitW = lineW + scaledMeasurement(core.fitAdvance(at: i, item: item), by: scale)
        }
        if bounds.fits(fitW, withinLimit: limit) {
            lineW += advance
            if kind.canBreakAfter {
                pendingBreakIndex = i
                pendingBreakPaintWidth = lineW
                boundsAtBreak = bounds
            }
        } else if kind.isSimpleCollapsibleSpace {
            if kind.canBreakAfter {
                pendingBreakIndex = i
                pendingBreakPaintWidth = lineW
                boundsAtBreak = bounds
            }
        } else {
            let endSeg = pendingBreakIndex >= 0 ? pendingBreakIndex + 1 : i
            let paintW = pendingBreakIndex >= 0 ? pendingBreakPaintWidth : lineW
            let lineBounds = pendingBreakIndex >= 0
                ? LineWidthBounds(
                    fitted: boundsAtBreak.fitted,
                    refused: min(
                        boundsAtBreak.refused,
                        reach(
                            core, from: i, kind: kind, count: totalSegments, fit: fitW,
                            lineWidth: lineW + advance, scale: scale)))
                : bounds
            onLine(InternalLayoutLine(
                startSegmentIndex: lineStart,
                startGraphemeIndex: lineStartGrapheme,
                endSegmentIndex: endSeg,
                endGraphemeIndex: 0,
                width: paintW,
                bounds: lineBounds
            ))
            return
        }
    }

    if hasContent {
        onLine(InternalLayoutLine(
            startSegmentIndex: lineStart,
            startGraphemeIndex: lineStartGrapheme,
            endSegmentIndex: totalSegments,
            endGraphemeIndex: 0,
            width: lineW,
            bounds: bounds
        ))
    }
}

/// The least maximum width at which a walk past a line's last break takes
/// every segment up to its next break, from segment `index`, the one the
/// line refused at `fit`, with `lineWidth` the line's width once it takes
/// that segment. No segment between them can break, so the line moves only
/// once all of them fit, and it ends at the same break while one is refused.
/// A segment that can break moves it once it fits; the next one does too,
/// unless it is a collapsible space, which the walk takes as its break even
/// when it does not fit, so the reach is the last fit before such a space, a
/// hard break or the end. The sums are the walker's own, in its order.
private func reach<Input: SingleLineInput>(
    _ core: Input, from index: Int, kind: SegmentBreakKind, count: Int,
    fit: Float, lineWidth: Float, scale: Float?
) -> Float {
    guard !kind.canBreakAfter else { return fit }
    var reached = fit
    var width = lineWidth
    var next = index + 1
    while next < count {
        let item = core.measurement(at: next)
        if item.kind == .hardBreak || item.kind.isSimpleCollapsibleSpace { break }
        reached = width + scaledMeasurement(core.fitAdvance(at: next, item: item), by: scale)
        if item.kind.canBreakAfter { break }
        width += scaledMeasurement(item.width, by: scale)
        next += 1
    }
    return reached
}
