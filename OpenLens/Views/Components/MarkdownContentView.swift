import SwiftUI
import UIKit

/// Renders markdown text as native SwiftUI views.
/// Supports: code blocks, headings, lists, and inline formatting via AttributedString.
///
/// Long messages are automatically truncated to `initialBlockLimit` blocks.
/// The user can tap "Show more" to reveal additional content incrementally.
struct MarkdownContentView: View {
    /// A parsed, immutable markdown document. It can only be made through
    /// `prepare`, which runs cache lookup and parsing on `parserQueue`.
    struct Prepared {
        fileprivate let cacheKey: Int
        let blocks: [Block]
    }

    let prepared: Prepared
    let foregroundColor: Color
    let usesRetroTypography: Bool

    /// Maximum blocks shown before truncation. Roughly 8-12 paragraphs worth.
    private static let initialBlockLimit = 12
    /// How many additional blocks to reveal per tap.
    private static let expandStep = 20
    /// Split very long plain paragraphs into smaller chunks to avoid expensive
    /// single Text layout passes when huge content is visible.
    private static let paragraphChunkSize = 1_600
    /// Code blocks need the same protection as prose: a single fenced block can
    /// otherwise contain an entire generated file or log transcript.
    private static let codeChunkSize = 1_600
    private static let codeLanguageLabelLimit = 80
    static let parserQueue = DispatchQueue(
        label: "com.openlens.MarkdownContentView.parser",
        qos: .userInitiated
    )

    /// Number of blocks currently visible (nil = show all).
    @State private var visibleBlockCount: Int?
    @State private var gallerySelection: ChatImageGallerySelection?

    // Global parse cache — avoids re-parsing the same (finished) message text on every
    // SwiftUI re-render of the parent. NSCache evicts under memory pressure automatically.
    // Keyed by a stable hash of the text to avoid expensive NSString copies for long messages.
    private static let blockCache: NSCache<NSNumber, BlocksBox> = {
        let c = NSCache<NSNumber, BlocksBox>()
        c.countLimit = 200
        c.totalCostLimit = 16 * 1_024 * 1_024
        return c
    }()

    // Wrapper so we can store [Block] in NSCache (which requires AnyObject values).
    // Stores `sourceText` (O(1) copy-on-write reference) to guard against 64-bit hash collisions.
    private final class BlocksBox {
        let sourceText: String
        let blocks: [Block]
        init(sourceText: String, blocks: [Block]) {
            self.sourceText = sourceText
            self.blocks = blocks
        }
    }

    init(
        prepared: Prepared,
        foregroundColor: Color = Color(.label),
        usesRetroTypography: Bool = false
    ) {
        self.prepared = prepared
        self.foregroundColor = foregroundColor
        self.usesRetroTypography = usesRetroTypography
    }

    /// Returns cached or small-message prepared blocks synchronously on the caller's thread
    /// so `DeferredMarkdownTextView` renders at its final height on the very first frame
    /// without a 2-pass placeholder height jump inside `LazyVStack`.
    static func cachedOrImmediatePrepared(for text: String) -> Prepared? {
        let key = cacheKey(for: text)
        if let cached = blockCache.object(forKey: key), cached.sourceText == text {
            return Prepared(cacheKey: key.intValue, blocks: cached.blocks)
        }
        guard text.utf8.count <= 4_096 else {
            return nil
        }
        let parsed = parseBlocks(from: text)
        blockCache.setObject(
            BlocksBox(sourceText: text, blocks: parsed),
            forKey: key,
            cost: max(text.utf8.count * 4, 256)
        )
        return Prepared(cacheKey: key.intValue, blocks: parsed)
    }

    /// Fast-path lookup for `DeferredMarkdownTextView`: returns any cached parse
    /// immediately, and only parses synchronously on MainActor for tiny plain
    /// strings without tables or link candidates so scrolling and session opens
    /// never block the UI thread running `NSDataDetector` or table layout.
    static func cachedOrTinyPlainPrepared(for text: String) -> Prepared? {
        let key = cacheKey(for: text)
        if let cached = blockCache.object(forKey: key), cached.sourceText == text {
            return Prepared(cacheKey: key.intValue, blocks: cached.blocks)
        }
        guard text.utf8.count <= 512,
              !text.utf8.contains(UInt8(ascii: "|")),
              !containsLinkCandidate(text) else {
            return nil
        }
        let parsed = parseBlocks(from: text)
        blockCache.setObject(
            BlocksBox(sourceText: text, blocks: parsed),
            forKey: key,
            cost: max(text.utf8.count * 4, 256)
        )
        return Prepared(cacheKey: key.intValue, blocks: parsed)
    }

    /// The completion runs on the main queue, but all O(n) work (hashing,
    /// cache lookup and markdown parsing) has completed before that hop.
    static func prepare(_ text: String, completion: @escaping (Prepared) -> Void) {
        parserQueue.async {
            let key = cacheKey(for: text)
            let prepared: Prepared

            if let cached = blockCache.object(forKey: key), cached.sourceText == text {
                prepared = Prepared(cacheKey: key.intValue, blocks: cached.blocks)
            } else {
                let signpostID = ChatStreamInstrumentation.beginMarkdownPrewarm(characterCount: text.count)
                let parsed = parseBlocks(from: text)
                blockCache.setObject(
                    BlocksBox(sourceText: text, blocks: parsed),
                    forKey: key,
                    cost: max(text.utf8.count * 4, 256)
                )
                ChatStreamInstrumentation.endMarkdownPrewarm(signpostID)
                prepared = Prepared(cacheKey: key.intValue, blocks: parsed)
            }

            DispatchQueue.main.async {
                completion(prepared)
            }
        }
    }

    static func cacheKey(for text: String) -> NSNumber {
        // Use Swift Hasher for the cache key — O(n) like NSString hash but
        // avoids the NSString copy overhead for long messages (10K+ chars).
        var hasher = Hasher()
        hasher.combine(text)
        return NSNumber(value: hasher.finalize())
    }

    /// Whether the content exceeds the initial block limit.
    private var needsTruncation: Bool {
        prepared.blocks.count > Self.initialBlockLimit
    }

    /// Blocks currently shown (respects the visible limit).
    private var displayedBlocks: [Block] {
        if let limit = visibleBlockCount {
            return Array(prepared.blocks.prefix(limit))
        }
        // No explicit limit set yet — use initial limit if content is long
        if needsTruncation {
            return Array(prepared.blocks.prefix(Self.initialBlockLimit))
        }
        return prepared.blocks
    }

    /// True when not all blocks are shown.
    private var isTruncated: Bool {
        let shown = visibleBlockCount ?? (needsTruncation ? Self.initialBlockLimit : prepared.blocks.count)
        return shown < prepared.blocks.count
    }

    /// Number of blocks still hidden.
    private var remainingCount: Int {
        let shown = visibleBlockCount ?? (needsTruncation ? Self.initialBlockLimit : prepared.blocks.count)
        return max(0, prepared.blocks.count - shown)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(displayedBlocks) { block in
                renderBlock(block)
            }

            if isTruncated {
                Button {
                    let current = visibleBlockCount ?? Self.initialBlockLimit
                    let next = current + Self.expandStep
                    if next >= prepared.blocks.count {
                        visibleBlockCount = prepared.blocks.count
                    } else {
                        visibleBlockCount = next
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 12, weight: .medium))
                        Text(AppText.markdownShowMore(remainingCount))
                            .font(usesRetroTypography ? RetroChatStyle.smallFont : .system(size: 14, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
                }
            }
        }
        .adaptiveImageViewerPresentation(selection: $gallerySelection)
    }

    private var markdownImageItems: [ChatImageItem] {
        Self.collectImageItems(from: prepared.blocks, cacheKey: prepared.cacheKey)
    }

    private static func collectImageItems(from blocks: [Block], cacheKey: Int) -> [ChatImageItem] {
        var items: [ChatImageItem] = []
        for block in blocks {
            switch block.kind {
            case let .image(alt, urlString):
                if let item = makeChatImageItem(
                    cacheKey: cacheKey,
                    blockID: block.id,
                    alt: alt,
                    urlString: urlString
                ) {
                    items.append(item)
                }
            case let .richBlockquote(nested):
                items.append(contentsOf: collectImageItems(from: nested, cacheKey: cacheKey))
            default:
                break
            }
        }
        return items
    }

    private static func makeChatImageItem(
        cacheKey: Int,
        blockID: Int,
        alt: String,
        urlString: String
    ) -> ChatImageItem? {
        let id = "md-img-\(cacheKey)-\(blockID)"
        let title = alt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (URL(string: urlString)?.lastPathComponent.nilIfBlank ?? AppText.image)
            : alt.trimmingCharacters(in: .whitespacesAndNewlines)

        if urlString.lowercased().hasPrefix("data:image/") {
            return ChatImageItem(id: id, title: title, source: .dataURL(urlString))
        }
        if let url = URL(string: urlString),
           let scheme = url.scheme?.lowercased(),
           scheme == "https" || scheme == "http" {
            return ChatImageItem(id: id, title: title, source: .remoteURL(url))
        }
        return nil
    }

    // MARK: - Block Types

    // AttributedString is computed once at parse time and stored in the block,
    // so renderBlock / body never calls AttributedString(markdown:) during rendering.
    struct Block: Identifiable {
        /// Stable identity: sequential index assigned at parse time.
        let id: Int
        let kind: BlockKind
    }

    enum BlockKind {
        case paragraph(AttributedString?, String)
        case codeBlock(language: String?, chunks: [String])
        case heading(level: Int, text: String)
        case unorderedList([ListFragment])
        case orderedList([ListFragment])
        case blockquote([TextFragment])
        case richBlockquote([Block])
        case thematicBreak
        case image(alt: String, urlString: String)
        case table(PreparedTable)
    }

    /// A table whose cells were already converted to attributed text and whose
    /// column widths were estimated on `parserQueue`.
    struct PreparedTable: Identifiable {
        struct Cell {
            let attributed: AttributedString?
            let raw: String
        }

        let id: Int
        let table: MarkdownTable
        let header: [Cell]
        let rows: [[Cell]]
        let columnWidths: [CGFloat]
    }

    /// Display text for one cell is bounded; exports keep the full source.
    private static let tableCellDisplayLimit = 1_000

    static func prepareTable(_ table: MarkdownTable, id: Int) -> PreparedTable {
        func cell(_ raw: String) -> PreparedTable.Cell {
            var display = MarkdownTable.normalizeLineBreaks(raw)
            if display.count > tableCellDisplayLimit {
                display = String(display.prefix(tableCellDisplayLimit)) + "…"
            }
            return PreparedTable.Cell(attributed: makeAttributed(display), raw: display)
        }
        return PreparedTable(
            id: id,
            table: table,
            header: table.headers.map(cell),
            rows: table.rows.map { $0.map(cell) },
            columnWidths: table.estimatedColumnWidths(horizontalPadding: 28).map { CGFloat($0) }
        )
    }

    /// A bounded piece of prose that can be laid out independently. Quotes use
    /// these instead of one unbounded `Text` for their entire source block.
    struct TextFragment: Identifiable {
        let id: Int
        let attributed: AttributedString?
        let raw: String
    }

    /// A bounded visual row in a Markdown list. Continuations intentionally
    /// omit the marker so one very long list item retains a single bullet or
    /// ordinal while still avoiding an unbounded text layout pass.
    struct ListFragment: Identifiable {
        let id: Int
        let marker: String?
        let attributed: AttributedString?
        let raw: String
    }

    // MARK: - Inline AttributedString helper (called once at parse time only)

    private static func makeAttributed(_ text: String) -> AttributedString? {
        // Fast path: most assistant text is plain prose with no markdown markers.
        // Skipping the markdown parser here removes a significant CPU spike for
        // long messages while preserving markdown rendering when syntax is present.
        var attributed: AttributedString
        if needsInlineMarkdownParsing(text) {
            attributed = (try? AttributedString(
                markdown: text,
                options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            )) ?? AttributedString(text)
        } else if containsLinkCandidate(text) {
            attributed = AttributedString(text)
        } else {
            return nil
        }
        return applyingDetectedLinks(to: attributed, linkColor: Color.appAccent)
    }

    // Separate detectors for main thread vs background worker so scrolling on
    // MainActor never blocks behind a background `parserQueue` lock.
    private static let mainThreadLinkDetector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue
    )
    private static let backgroundLinkDetector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue
    )
    private static let backgroundLinkDetectorLock = NSLock()
    private static let domainCandidateRegex = try? NSRegularExpression(
        pattern: #"[A-Za-z0-9-]\.[A-Za-z]{2,}(/|\b)"#
    )

    /// Cheap pre-check before the data detector: a scheme, `www.`, or a
    /// domain-looking token such as `github.com/foo` or `example.dev`.
    private static func containsLinkCandidate(_ text: String) -> Bool {
        if text.contains("://") || text.contains("www.") || text.contains("mailto:") {
            return true
        }
        guard text.contains("."), let domainCandidateRegex else { return false }
        let range = NSRange(text.startIndex..., in: text)
        return domainCandidateRegex.firstMatch(in: text, options: [], range: range) != nil
    }

    /// Inline Markdown (bold, code, links) for short single-line labels such as
    /// subagent summaries. Block syntax is flattened to plain text first.
    static func inlineAttributed(_ text: String) -> AttributedString? {
        makeAttributed(MarkdownPreview.flattenedBlockSyntax(text))
    }

    /// Plain prose (no Markdown) with bare URLs made tappable, or nil when the
    /// text has no link so callers can keep their cheap `Text(String)` path.
    /// `underlined` without a color is for text on the accent fill (user
    /// bubbles), where recoloring would make the link unreadable.
    static func linkedPlainText(_ text: String, underlined: Bool = false) -> AttributedString? {
        guard containsLinkCandidate(text) else { return nil }
        return applyingDetectedLinks(
            to: AttributedString(text),
            linkColor: underlined ? nil : Color.appAccent
        )
    }

    /// Bare URLs in prose become tappable. Markdown links already carry a
    /// `.link` attribute and only get styled. The bubble's `foregroundStyle`
    /// would otherwise paint links the same as body text, so the run itself
    /// carries the color and underline. Synchronized because both `parserQueue`
    /// and `MainActor` (`linkedPlainText`) invoke link detection.
    private static func applyingDetectedLinks(to attributed: AttributedString, linkColor: Color?) -> AttributedString {
        var result = attributed
        let plain = String(result.characters)
        if containsLinkCandidate(plain) {
            let nsRange = NSRange(plain.startIndex..., in: plain)
            let matches: [NSTextCheckingResult]
            if Thread.isMainThread {
                matches = mainThreadLinkDetector?.matches(in: plain, range: nsRange) ?? []
            } else {
                matches = backgroundLinkDetectorLock.withLock {
                    backgroundLinkDetector?.matches(in: plain, range: nsRange) ?? []
                }
            }
            for match in matches {
                guard let url = match.url,
                      let range = Range(match.range, in: result),
                      result[range].link == nil else { continue }
                result[range].link = url
            }
        }
        for run in result.runs where run.link != nil {
            result[run.range].underlineStyle = .single
            if let linkColor {
                result[run.range].foregroundColor = linkColor
            }
        }
        return result
    }

    private static func needsInlineMarkdownParsing(_ text: String) -> Bool {
        if text.isEmpty { return false }

        // Common inline markdown patterns.
        if text.contains("**") || text.contains("__") || text.contains("~~") {
            return true
        }
        if text.contains("`") || text.contains("[") || text.contains("](") {
            return true
        }

        // Single-marker emphasis can still be valid markdown.
        if text.contains("*") || text.contains("_") {
            return true
        }

        return false
    }

    // MARK: - Parser

    private static func parseBlocks(from text: String, depth: Int = 0) -> [Block] {
        var blocks: [Block] = []
        var nextID = 0
        let lines = MarkdownTable.normalizedLines(from: text)
        var i = 0

        while i < lines.count {
            let line = lines[i]

            if let openingFence = MarkdownTable.parseCodeFence(line) {
                let lang = openingFence.info
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    if let closingFence = MarkdownTable.parseCodeFence(lines[i]),
                       closingFence.marker == openingFence.marker,
                       closingFence.length >= openingFence.length,
                       closingFence.info.isEmpty {
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                blocks.append(Block(id: nextID, kind: .codeBlock(
                    language: lang.isEmpty ? nil : boundedLanguageLabel(lang),
                    chunks: splitCodeBlock(codeLines.joined(separator: "\n"))
                )))
                nextID += 1
                i += 1
                continue
            }

            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                i += 1
                continue
            }

            if MarkdownTable.stripBlockquotePrefix(line) != nil {
                var quoteLines: [String] = []
                while i < lines.count, let stripped = MarkdownTable.stripBlockquotePrefix(lines[i]) {
                    quoteLines.append(stripped)
                    i += 1
                }
                let raw = quoteLines.joined(separator: "\n")
                if depth < 3, MarkdownTable.containsTable(raw) {
                    let nested = parseBlocks(from: raw, depth: depth + 1)
                    blocks.append(Block(id: nextID, kind: .richBlockquote(nested)))
                } else {
                    let fragments = textFragments(from: raw)
                    blocks.append(Block(id: nextID, kind: .blockquote(fragments)))
                }
                nextID += 1
                continue
            }

            if let parsedImage = parseStandaloneImageLine(line) {
                blocks.append(Block(id: nextID, kind: .image(alt: parsedImage.alt, urlString: parsedImage.urlString)))
                nextID += 1
                i += 1
                continue
            }

            // Parse pipe tables before list/heading checks so tables without
            // leading pipes whose first header starts with `1. ` or `- ` are
            // recognized as tables rather than hijacked as lists.
            if let parsedTable = MarkdownTable.parse(lines: lines, at: i) {
                blocks.append(Block(id: nextID, kind: .table(prepareTable(parsedTable.table, id: nextID))))
                nextID += 1
                i = parsedTable.nextIndex
                continue
            }

            if MarkdownTable.isThematicBreak(line) {
                blocks.append(Block(id: nextID, kind: .thematicBreak))
                nextID += 1
                i += 1
                continue
            }

            if MarkdownTable.isHeadingLine(line) {
                let trimmedLeading = line.trimmingCharacters(in: .whitespaces)
                let level = trimmedLeading.prefix(while: { $0 == "#" }).count
                let headingText = String(trimmedLeading.dropFirst(level)).trimmingCharacters(in: .whitespaces)
                // A generated heading can be arbitrarily large. Turn it
                // into ordinary bounded blocks while parsing off-main, so
                // the first render never asks one Text view to lay out a
                // 100 KB line.
                for chunk in splitLongParagraph(headingText, maxLength: Self.paragraphChunkSize) {
                    blocks.append(Block(id: nextID, kind: .heading(level: level, text: chunk)))
                    nextID += 1
                }
                i += 1
                continue
            }

            if MarkdownTable.isUnorderedListLine(line) {
                var fragments: [ListFragment] = []
                while i < lines.count && MarkdownTable.isUnorderedListLine(lines[i]) {
                    let raw = String(lines[i].dropFirst(2))
                    appendListFragments(raw: raw, marker: "•", to: &fragments)
                    i += 1
                }
                blocks.append(Block(id: nextID, kind: .unorderedList(fragments)))
                nextID += 1
                continue
            }

            if MarkdownTable.parseOrderedListItem(line) != nil {
                var fragments: [ListFragment] = []
                while i < lines.count, let item = MarkdownTable.parseOrderedListItem(lines[i]) {
                    appendListFragments(raw: item.body, marker: "\(item.ordinal).", to: &fragments)
                    i += 1
                }
                blocks.append(Block(id: nextID, kind: .orderedList(fragments)))
                nextID += 1
                continue
            }

            // Paragraph: collect consecutive non-special lines
            var paraLines: [String] = []
            while i < lines.count {
                let current = lines[i]
                let trimmed = current.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty
                    || MarkdownTable.parseCodeFence(current) != nil
                    || MarkdownTable.isHeadingLine(current)
                    || MarkdownTable.stripBlockquotePrefix(current) != nil
                    || MarkdownTable.isThematicBreak(current)
                    || MarkdownTable.isUnorderedListLine(current)
                    || MarkdownTable.parseOrderedListItem(current) != nil
                    || parseStandaloneImageLine(current) != nil
                    || MarkdownTable.startsTable(lines: lines, at: i) {
                    break
                }
                paraLines.append(current)
                i += 1
            }
            if !paraLines.isEmpty {
                let raw = paraLines.joined(separator: "\n")
                let chunks = splitLongParagraph(raw, maxLength: Self.paragraphChunkSize)
                for chunk in chunks {
                    blocks.append(Block(id: nextID, kind: .paragraph(makeAttributed(chunk), chunk)))
                    nextID += 1
                }
            }
        }

        return blocks
    }

    /// Parses a standalone Markdown image line `![alt](url)` when the target is an inline
    /// base64 `data:image/` URI or an `http(s)://` image URL.
    private static func parseStandaloneImageLine(_ line: String) -> (alt: String, urlString: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("!["), trimmed.hasSuffix(")") else { return nil }
        guard let separator = trimmed.range(of: "](") else { return nil }

        let altStart = trimmed.index(trimmed.startIndex, offsetBy: 2)
        guard altStart <= separator.lowerBound else { return nil }
        let alt = String(trimmed[altStart..<separator.lowerBound])
        // Avoid accidentally matching two images or trailing prose on the same line.
        guard !alt.contains("]") else { return nil }

        let destEnd = trimmed.index(before: trimmed.endIndex)
        var rawDest = String(trimmed[separator.upperBound..<destEnd]).trimmingCharacters(in: .whitespaces)
        guard !rawDest.isEmpty else { return nil }

        if rawDest.hasPrefix("<"), let closingAngle = rawDest.firstIndex(of: ">") {
            rawDest = String(rawDest[rawDest.index(after: rawDest.startIndex)..<closingAngle])
        } else if let space = rawDest.firstIndex(where: \.isWhitespace) {
            let suffix = rawDest[space...].trimmingCharacters(in: .whitespaces)
            // Accept optional Markdown title ("..." or '...') after the URL, reject arbitrary prose.
            if (suffix.hasPrefix("\"") && suffix.hasSuffix("\""))
                || (suffix.hasPrefix("'") && suffix.hasSuffix("'")) {
                rawDest = String(rawDest[..<space])
            } else {
                return nil
            }
        }

        let lower = rawDest.lowercased()
        if lower.hasPrefix("data:image/") && lower.contains(";base64,") {
            return (alt, rawDest)
        }
        if let url = URL(string: rawDest),
           let scheme = url.scheme?.lowercased(),
           (scheme == "https" || scheme == "http"),
           let host = url.host,
           !host.isEmpty {
            return (alt, rawDest)
        }
        return nil
    }

    private static func textFragments(from text: String) -> [TextFragment] {
        splitLongParagraph(text, maxLength: Self.paragraphChunkSize)
            .enumerated()
            .map { offset, chunk in
                TextFragment(
                    id: offset,
                    attributed: makeAttributed(chunk),
                    raw: chunk
                )
            }
    }

    private static func appendListFragments(
        raw: String,
        marker: String,
        to fragments: inout [ListFragment]
    ) {
        for (offset, chunk) in splitLongParagraph(raw, maxLength: Self.paragraphChunkSize).enumerated() {
            fragments.append(
                ListFragment(
                    id: fragments.count,
                    marker: offset == 0 ? marker : nil,
                    attributed: makeAttributed(chunk),
                    raw: chunk
                )
            )
        }
    }

    private static func boundedLanguageLabel(_ language: String) -> String {
        guard language.count > Self.codeLanguageLabelLimit else { return language }
        let end = language.index(language.startIndex, offsetBy: Self.codeLanguageLabelLimit)
        return String(language[..<end]) + "..."
    }

    /// Splits a long paragraph into smaller chunks on whitespace boundaries
    /// to reduce per-view text layout cost for extremely long responses.
    private static func splitLongParagraph(_ text: String, maxLength: Int) -> [String] {
        guard text.count > maxLength, maxLength > 0 else { return [text] }

        var chunks: [String] = []
        var currentStart = text.startIndex

        while currentStart < text.endIndex {
            let hardEnd = text.index(currentStart, offsetBy: maxLength, limitedBy: text.endIndex) ?? text.endIndex
            if hardEnd == text.endIndex {
                chunks.append(String(text[currentStart..<text.endIndex]))
                break
            }

            let segment = text[currentStart..<hardEnd]
            if let breakPoint = segment.lastIndex(where: { $0.isWhitespace }) {
                let chunk = String(text[currentStart..<breakPoint])
                if !chunk.isEmpty { chunks.append(chunk) }
                currentStart = text.index(after: breakPoint)
            } else {
                chunks.append(String(segment))
                currentStart = hardEnd
            }
        }

        return chunks.isEmpty ? [text] : chunks
    }

    /// Splits source while preserving every character (including newline
    /// boundaries), so Copy can reconstruct the original code on demand.
    private static func splitCodeBlock(_ code: String) -> [String] {
        guard code.count > Self.codeChunkSize else { return [code] }

        var chunks: [String] = []
        var start = code.startIndex

        while start < code.endIndex {
            let hardEnd = code.index(
                start,
                offsetBy: Self.codeChunkSize,
                limitedBy: code.endIndex
            ) ?? code.endIndex
            if hardEnd == code.endIndex {
                chunks.append(String(code[start..<code.endIndex]))
                break
            }

            let segment = code[start..<hardEnd]
            let end = segment.lastIndex(of: "\n")
                .map { code.index(after: $0) }
                ?? hardEnd
            chunks.append(String(code[start..<end]))
            start = end
        }

        return chunks.isEmpty ? [code] : chunks
    }

    // MARK: - Render

    @ViewBuilder
    private func renderBlock(_ block: Block) -> some View {
        switch block.kind {
        case .paragraph(let attributed, let raw):
            MarkdownInlineText(
                attributed: attributed,
                fallback: raw,
                foregroundColor: foregroundColor,
                usesRetroTypography: usesRetroTypography
            )

        case .codeBlock(let language, let chunks):
            MarkdownCodeBlockView(
                language: language,
                chunks: chunks,
                foregroundColor: foregroundColor,
                usesRetroTypography: usesRetroTypography
            )

        case .heading(let level, let text):
            Text(text)
                .font(usesRetroTypography ? RetroChatStyle.headerFont : .system(size: headingSize(level), weight: .bold))
                .foregroundStyle(foregroundColor)

        case .unorderedList(let fragments),
             .orderedList(let fragments):
            MarkdownListBlockView(
                fragments: fragments,
                foregroundColor: foregroundColor,
                usesRetroTypography: usesRetroTypography
            )

        case .blockquote(let fragments):
            MarkdownBlockquoteView(
                fragments: fragments,
                usesRetroTypography: usesRetroTypography
            )

        case .richBlockquote(let nestedBlocks):
            MarkdownRichBlockquoteView(
                blocks: nestedBlocks,
                cacheKey: prepared.cacheKey,
                usesRetroTypography: usesRetroTypography
            )

        case .thematicBreak:
            Rectangle()
                .fill(usesRetroTypography ? RetroChatStyle.mutedInk.opacity(0.45) : Color.primary.opacity(0.14))
                .frame(height: 1)
                .padding(.vertical, 4)

        case .image(let alt, let urlString):
            if let item = Self.makeChatImageItem(
                cacheKey: prepared.cacheKey,
                blockID: block.id,
                alt: alt,
                urlString: urlString
            ) {
                MarkdownImageBlockView(
                    item: item,
                    alt: alt,
                    urlString: urlString,
                    usesRetroTypography: usesRetroTypography
                ) {
                    let allItems = markdownImageItems
                    gallerySelection = ChatImageGallerySelection(
                        items: allItems.isEmpty ? [item] : allItems,
                        initialItemID: item.id
                    )
                }
            }

        case .table(let table):
            MarkdownTableBlockView(
                table: table,
                usesRetroTypography: usesRetroTypography
            )
            .padding(.vertical, 4)
        }
    }

    private func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: return 24
        case 2: return 20
        case 3: return 18
        default: return 16
        }
    }
}

/// Plain text whose bare URLs are tappable. For short strings such as tool
/// output previews, where a full Markdown pass is unnecessary.
struct LinkedPlainText: View {
    let text: String
    var tint: Color = Color.appAccent

    var body: some View {
        Group {
            if let linked = MarkdownContentView.linkedPlainText(text) {
                Text(linked)
                    .tint(tint)
            } else {
                Text(text)
            }
        }
        .macInlineTextSelection()
    }
}

/// A compact preview of Markdown for collapsed rows and status labels: block
/// markers (headings, bullets, table pipes) are flattened, inline styles kept.
/// Intended for short strings such as subagent summaries.
struct MarkdownPreviewText: View {
    let text: String

    var body: some View {
        if let attributed = MarkdownContentView.inlineAttributed(text) {
            Text(attributed)
        } else {
            Text(MarkdownPreview.flattenedBlockSyntax(text))
        }
    }
}

/// Renders an already-prepared inline Markdown fragment. Parsing remains on
/// `MarkdownContentView.parserQueue`; this view only selects the prepared text.
private struct MarkdownInlineText: View {
    let attributed: AttributedString?
    let fallback: String
    let foregroundColor: Color
    let usesRetroTypography: Bool

    var body: some View {
        Group {
            if let attributed {
                Text(attributed)
            } else {
                Text(fallback)
            }
        }
        .font(usesRetroTypography ? RetroChatStyle.bodyFont : .system(size: 17))
        .foregroundStyle(foregroundColor)
        // Links inside `Text` render with the tint, not the foreground style.
        .tint(usesRetroTypography ? RetroChatStyle.blueAccent : Color.appAccent)
        .macInlineTextSelection()
    }
}

/// A list can contain thousands of short rows or one enormous row. Render only
/// a bounded prefix, and add fragments with stable identities when the person
/// explicitly asks to see more.
private struct MarkdownListBlockView: View {
    private static let initialFragmentLimit = 12
    private static let expandStep = 20

    let fragments: [MarkdownContentView.ListFragment]
    let foregroundColor: Color
    let usesRetroTypography: Bool

    @State private var visibleFragmentCount: Int?

    private var shownFragmentCount: Int {
        min(visibleFragmentCount ?? Self.initialFragmentLimit, fragments.count)
    }

    private var isTruncated: Bool {
        shownFragmentCount < fragments.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(fragments.prefix(shownFragmentCount)) { fragment in
                HStack(alignment: .top, spacing: 6) {
                    Text(fragment.marker ?? "")
                        .font(usesRetroTypography ? RetroChatStyle.bodyFont : .system(size: 17))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, alignment: .trailing)

                    MarkdownInlineText(
                        attributed: fragment.attributed,
                        fallback: fragment.raw,
                        foregroundColor: foregroundColor,
                        usesRetroTypography: usesRetroTypography
                    )
                }
            }

            if isTruncated {
                Button {
                    visibleFragmentCount = min(
                        shownFragmentCount + Self.expandStep,
                        fragments.count
                    )
                } label: {
                    Text(AppText.markdownShowMore(fragments.count - shownFragmentCount))
                        .font(usesRetroTypography ? RetroChatStyle.smallFont : .system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 26)
                .padding(.top, 4)
            }
        }
    }
}

/// Quotes are divided before rendering so a quoted log or transcript cannot
/// turn into one giant text layout on the main executor.
private struct MarkdownBlockquoteView: View {
    private static let initialFragmentLimit = 8
    private static let expandStep = 12

    let fragments: [MarkdownContentView.TextFragment]
    let usesRetroTypography: Bool

    @State private var visibleFragmentCount: Int?

    private var shownFragmentCount: Int {
        min(visibleFragmentCount ?? Self.initialFragmentLimit, fragments.count)
    }

    private var isTruncated: Bool {
        shownFragmentCount < fragments.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 0) {
                Rectangle()
                    .fill(Color(.systemGray3))
                    .frame(width: 3)

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(fragments.prefix(shownFragmentCount)) { fragment in
                        MarkdownInlineText(
                            attributed: fragment.attributed,
                            fallback: fragment.raw,
                            foregroundColor: .secondary,
                            usesRetroTypography: usesRetroTypography
                        )
                    }
                }
                .padding(.leading, 10)
            }

            if isTruncated {
                Button {
                    visibleFragmentCount = min(
                        shownFragmentCount + Self.expandStep,
                        fragments.count
                    )
                } label: {
                    Text(AppText.markdownShowMore(fragments.count - shownFragmentCount))
                        .font(usesRetroTypography ? RetroChatStyle.smallFont : .system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 13)
            }
        }
    }
}

/// Blockquotes containing rich block structures (such as Markdown tables) render
/// their nested blocks inside the quote bar so quoted tables stay interactive.
private struct MarkdownRichBlockquoteView: View {
    let blocks: [MarkdownContentView.Block]
    let cacheKey: Int
    let usesRetroTypography: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Rectangle()
                .fill(usesRetroTypography ? RetroChatStyle.mutedInk : Color(.systemGray3))
                .frame(width: 3)

            MarkdownContentView(
                prepared: MarkdownContentView.Prepared(cacheKey: cacheKey, blocks: blocks),
                foregroundColor: usesRetroTypography ? RetroChatStyle.secondaryInk : .secondary,
                usesRetroTypography: usesRetroTypography
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 10)
        }
    }
}

/// Keeps a single giant fenced block from forcing one unbounded `Text` layout.
/// It reveals the code in stable, newline-preserving chunks and only joins them
/// if the person explicitly chooses Copy Code.
private struct MarkdownCodeBlockView: View {
    private static let initialChunkLimit = 8
    private static let expandStep = 12

    let language: String?
    let chunks: [String]
    let foregroundColor: Color
    let usesRetroTypography: Bool

    @State private var visibleChunkCount: Int?
    @State private var didCopy = false

    private var shownChunkCount: Int {
        min(visibleChunkCount ?? Self.initialChunkLimit, chunks.count)
    }

    private var isTruncated: Bool {
        shownChunkCount < chunks.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language ?? "code")
                    .font(usesRetroTypography ? RetroChatStyle.smallFont : .system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Button {
                    UIPasteboard.general.string = chunks.joined()
                    didCopy = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        didCopy = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                        Text(didCopy ? "Copied" : "Copy")
                            .font(usesRetroTypography ? RetroChatStyle.smallFont : .system(size: 11, weight: .medium, design: .rounded))
                    }
                    .foregroundStyle(didCopy ? Color.green : .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color(.systemGray5).opacity(0.8), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppText.copyCode)
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 4)

            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(chunks.prefix(shownChunkCount).enumerated()), id: \.offset) { _, chunk in
                        Text(chunk)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(foregroundColor)
                            .fixedSize(horizontal: true, vertical: true)
                    }
                }
                .macInlineTextSelection()
                .padding(12)
            }

            if isTruncated {
                Button {
                    visibleChunkCount = min(
                        shownChunkCount + Self.expandStep,
                        chunks.count
                    )
                } label: {
                    Text(AppText.markdownShowMore(chunks.count - shownChunkCount))
                        .font(usesRetroTypography ? RetroChatStyle.smallFont : .system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemGray6))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        // The header Copy button replaced the nested long-press menu, which
        // hijacked the bubble's menu whenever the finger landed on a code block.
    }
}

/// Keeps final assistant text responsive while its Markdown representation is
/// prepared off the main thread. The plain `Text` fallback remains visible until
/// a fully parsed immutable document is available.
struct DeferredMarkdownTextView: View {
    private static let fallbackPreviewLimit = 800

    let text: String
    let foregroundColor: Color
    let usesRetroTypography: Bool

    @State private var prepared: MarkdownContentView.Prepared?
    @State private var preparedText: String?
    @State private var requestID = UUID()

    init(text: String, foregroundColor: Color, usesRetroTypography: Bool) {
        self.text = text
        self.foregroundColor = foregroundColor
        self.usesRetroTypography = usesRetroTypography
    }

    var body: some View {
        let activePrepared: MarkdownContentView.Prepared? =
            (preparedText == text ? prepared : nil)
            ?? MarkdownContentView.cachedOrTinyPlainPrepared(for: text)

        Group {
            if let activePrepared {
                MarkdownContentView(
                    prepared: activePrepared,
                    foregroundColor: foregroundColor,
                    usesRetroTypography: usesRetroTypography
                )
                .id(activePrepared.cacheKey)
            } else {
                plainText
            }
        }
        .onAppear {
            syncPreparation(for: text)
        }
        .onChange(of: text) { _, newText in
            syncPreparation(for: newText)
        }
    }

    private func syncPreparation(for targetText: String) {
        if preparedText == targetText, prepared != nil {
            return
        }
        if let immediate = MarkdownContentView.cachedOrTinyPlainPrepared(for: targetText) {
            prepared = immediate
            preparedText = targetText
        } else {
            requestPreparation(for: targetText)
        }
    }

    private var plainText: some View {
        let end = text.index(
            text.startIndex,
            offsetBy: Self.fallbackPreviewLimit,
            limitedBy: text.endIndex
        ) ?? text.endIndex
        let fallbackPreview = String(text[..<end])
        let fallbackIsTruncated = end != text.endIndex

        return VStack(alignment: .leading, spacing: 8) {
            Text(fallbackPreview)
                .font(usesRetroTypography ? RetroChatStyle.bodyFont : .system(size: 17))
                .foregroundStyle(foregroundColor)

            if fallbackIsTruncated {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Preparing full response")
            }
        }
    }

    private func requestPreparation(for text: String) {
        let nextRequestID = UUID()
        requestID = nextRequestID
        prepared = nil
        preparedText = nil

        MarkdownContentView.prepare(text) { candidate in
            guard requestID == nextRequestID else { return }
            prepared = candidate
            preparedText = text
        }
    }
}

/// Renders a standalone Markdown image (`![alt](url)`) inline in a chat bubble,
/// opening the full zoomable & downloadable `ChatImageViewer` on tap.
private struct MarkdownImageBlockView: View {
    let item: ChatImageItem
    let alt: String
    let urlString: String
    let usesRetroTypography: Bool
    let onOpenViewer: () -> Void

    private enum LoadState {
        case loading
        case loaded(UIImage, ChatImageMetadata)
        case failed
    }

    @Environment(\.workspaceService) private var workspaceService
    @Environment(\.chatSessionDirectory) private var sessionDirectory
    @Environment(\.openURL) private var openURL
    @State private var loadState: LoadState = .loading
    @State private var isHovered = false

    private var caption: String? {
        alt.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch loadState {
            case .loading:
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.quaternary.opacity(0.6))
                    .frame(maxWidth: 320, minHeight: 120, maxHeight: 160)
                    .overlay {
                        ProgressView()
                    }

            case let .loaded(image, metadata):
                Button(action: onOpenViewer) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 420, maxHeight: 280, alignment: .leading)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(Color.primary.opacity(0.1), lineWidth: 0.75)
                        }
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(6)
                                .background(.black.opacity(isHovered ? 0.72 : 0.48), in: Circle())
                                .padding(8)
                                .allowsHitTesting(false)
                        }
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isHovered = hovering
                }
                .chatImageContextMenu(item: item, onOpenViewer: onOpenViewer)
                .accessibilityLabel(caption ?? item.title)
                .accessibilityHint(AppText.imageViewAndZoom)

                HStack(spacing: 6) {
                    if let caption {
                        Text(caption)
                            .lineLimit(2)
                    }
                    Text(metadata.summaryLabel)
                        .monospacedDigit()
                }
                .font(usesRetroTypography ? RetroChatStyle.smallFont : .caption)
                .foregroundStyle(.secondary)

            case .failed:
                if let url = URL(string: urlString),
                   let scheme = url.scheme?.lowercased(),
                   scheme == "https" || scheme == "http" {
                    Button {
                        openURL(url)
                    } label: {
                        Label(caption ?? urlString, systemImage: "photo")
                            .font(usesRetroTypography ? RetroChatStyle.smallFont : .footnote)
                            .foregroundStyle(Color.appAccent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.plain)
                } else if let caption {
                    Label(caption, systemImage: "photo")
                        .font(usesRetroTypography ? RetroChatStyle.smallFont : .footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task(id: item.id) {
            do {
                let loaded = try await ChatImageLoader.load(
                    item: item,
                    workspaceService: workspaceService,
                    sessionDirectory: sessionDirectory
                )
                guard !Task.isCancelled else { return }
                loadState = .loaded(loaded.image, loaded.payload.metadata)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                loadState = .failed
            }
        }
    }
}
