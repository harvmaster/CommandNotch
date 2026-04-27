import AppKit
import CoreText
import SwiftTerm

enum TerminalScrollbackEstimator {
    private static let minimumColumns = 1
    private static let minimumRows = 1
    private static let defaultBytesPerLineOverhead = 256

    struct Estimate: Equatable {
        let bytes: Int
        let columns: Int
        let rows: Int

        var formattedBytes: String {
            ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)
        }
    }

    static func estimate(
        scrollbackLines: Int,
        fontSize: Double,
        openWidth: Double,
        openHeight: Double
    ) -> Estimate {
        let safeScrollbackLines = max(0, scrollbackLines)
        let dimensions = terminalGridDimensions(
            fontSize: fontSize,
            openWidth: openWidth,
            openHeight: openHeight
        )
        let totalLines = safeScrollbackLines + dimensions.rows
        let bytesPerCell = MemoryLayout<CharData>.stride
        let bytesPerLine = (dimensions.columns * bytesPerCell) + defaultBytesPerLineOverhead
        let totalBytes = max(0, totalLines * bytesPerLine)

        return Estimate(bytes: totalBytes, columns: dimensions.columns, rows: dimensions.rows)
    }

    private static func terminalGridDimensions(
        fontSize: Double,
        openWidth: Double,
        openHeight: Double
    ) -> (columns: Int, rows: Int) {
        let font = NSFont.monospacedSystemFont(ofSize: CGFloat(max(1, fontSize)), weight: .regular)
        let cellWidth = max(1, font.advancement(forGlyph: font.glyph(withName: "W")).width)
        let cellHeight = max(1, ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)))

        let columns = max(minimumColumns, Int(CGFloat(max(1, openWidth)) / cellWidth))
        let rows = max(minimumRows, Int(CGFloat(max(1, openHeight)) / cellHeight))

        return (columns, rows)
    }
}
