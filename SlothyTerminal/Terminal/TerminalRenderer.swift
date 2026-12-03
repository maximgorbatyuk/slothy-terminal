import AppKit
import CoreText
import GhosttyVt

@MainActor
final class TerminalRenderer {
  private struct RGB: Equatable, Hashable {
    let red: UInt8
    let green: UInt8
    let blue: UInt8

    init(_ color: GhosttyColorRgb) {
      red = color.r
      green = color.g
      blue = color.b
    }

    init?(_ color: NSColor) {
      guard let rgb = color.usingColorSpace(.sRGB) else {
        return nil
      }

      red = UInt8(clamping: Int((rgb.redComponent * 255).rounded()))
      green = UInt8(clamping: Int((rgb.greenComponent * 255).rounded()))
      blue = UInt8(clamping: Int((rgb.blueComponent * 255).rounded()))
    }

    var cgColor: CGColor {
      CGColor(
        red: CGFloat(red) / 255,
        green: CGFloat(green) / 255,
        blue: CGFloat(blue) / 255,
        alpha: 1
      )
    }
  }

  /// These cast macros in GhosttyVt's style.h cannot be imported into Swift.
  private struct Style: OptionSet {
    let rawValue: UInt16

    static let bold = Self(rawValue: 1 << 0)
    static let italic = Self(rawValue: 1 << 1)
    static let faint = Self(rawValue: 1 << 2)
    static let blink = Self(rawValue: 1 << 3)
    static let inverse = Self(rawValue: 1 << 4)
    static let hidden = Self(rawValue: 1 << 5)
    static let strikethrough = Self(rawValue: 1 << 6)
    static let overline = Self(rawValue: 1 << 7)

    var underline: UInt32 {
      UInt32((rawValue >> GHOSTTY_STYLE_UNDERLINE_SHIFT) & 0b111)
    }
  }

  private struct Cell {
    var text = ""
    var width = 1
    var foreground: RGB?
    var background: RGB?
    var underline: RGB?
    var style: Style = []
  }

  private struct Row {
    let cells: [Cell]
    let wraps: Bool
    let hasBlinkingText: Bool
  }

  private struct Glyph: Hashable {
    let text: String
    let color: RGB
    let bold: Bool
    let italic: Bool
    let faint: Bool
  }

  private var state: GhosttyRenderState?
  private var rowIterator: GhosttyRenderStateRowIterator?
  private var cellIterator: GhosttyRenderStateRowCells?
  private var rowCache: [Row] = []
  private var utf8Buffer = [UInt8](repeating: 0, count: 32)
  private var glyphCache: [Glyph: CTLine] = [:]
  private var fonts: [NSFont] = []
  private var baseline: CGFloat = 0
  private var foreground = RGB(GhosttyColorRgb(r: 235, g: 235, b: 235))
  private var background = RGB(GhosttyColorRgb(r: 0, g: 0, b: 0))
  private var cursorColor: RGB?
  private var palette: [RGB] = []
  private var cursor = GhosttyRenderStateCursor()
  private var blinkTimer: Timer?
  private var blinkOn = true

  private(set) var columns = 0
  private(set) var rows = 0
  private(set) var cellSize = NSSize(width: 8, height: 16)
  var onBlink: (() -> Void)?

  init() {
    setFont(name: nil, size: 13)
    allocateState()
  }

  deinit {
    blinkTimer?.invalidate()
    ghostty_render_state_row_cells_free(cellIterator)
    ghostty_render_state_row_iterator_free(rowIterator)
    ghostty_render_state_free(state)
  }

  func reset() {
    ghostty_render_state_row_cells_free(cellIterator)
    ghostty_render_state_row_iterator_free(rowIterator)
    ghostty_render_state_free(state)
    cellIterator = nil
    rowIterator = nil
    state = nil
    rowCache.removeAll()
    columns = 0
    rows = 0
    cursor = GhosttyRenderStateCursor()
    setBlinking(false)
    allocateState()
  }

  private func allocateState() {
    ghostty_render_state_new(nil, &state)
    ghostty_render_state_row_iterator_new(nil, &rowIterator)
    ghostty_render_state_row_cells_new(nil, &cellIterator)
  }

  func setFont(name: String?, size: CGFloat) {
    let regular = name.flatMap { NSFont(name: $0, size: size) }
      ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    let manager = NSFontManager.shared
    let bold = manager.convert(regular, toHaveTrait: .boldFontMask)
    fonts = [
      regular,
      bold,
      manager.convert(regular, toHaveTrait: .italicFontMask),
      manager.convert(bold, toHaveTrait: .italicFontMask),
    ]
    glyphCache.removeAll()
    let lineHeight = regular.ascender - regular.descender
    cellSize = NSSize(
      width: max(1, ceil(("M" as NSString).size(withAttributes: [.font: regular]).width)),
      height: max(1, ceil(lineHeight + max(0, regular.leading)))
    )
    baseline = regular.ascender + (cellSize.height - lineHeight) / 2
  }

  func update(terminal: GhosttyTerminal) {
    guard let state, var rowIterator, let cellIterator,
          ghostty_render_state_update(state, terminal) == GHOSTTY_SUCCESS
    else {
      return
    }

    updateCursor(state)
    var dirty = GHOSTTY_RENDER_STATE_DIRTY_FALSE
    ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty)
    guard dirty != GHOSTTY_RENDER_STATE_DIRTY_FALSE || rowCache.isEmpty else {
      return
    }

    var width: UInt16 = 0
    var height: UInt16 = 0
    ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_COLS, &width)
    ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_ROWS, &height)
    let layoutChanged = columns != Int(width) || rows != Int(height)
    columns = Int(width)
    rows = Int(height)

    if layoutChanged {
      rowCache = Array(repeating: Row(cells: [], wraps: false, hasBlinkingText: false), count: rows)
    }
    let colorsChanged = updateColors(state, updatePalette: layoutChanged || dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL)

    let redrawAll = layoutChanged || colorsChanged || dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL
    guard ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &rowIterator) == GHOSTTY_SUCCESS else {
      return
    }

    var row = 0
    while row < rows && ghostty_render_state_row_iterator_next(rowIterator) {
      var rowDirty = false
      ghostty_render_state_row_get(rowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_DIRTY, &rowDirty)
      if redrawAll || rowDirty || rowCache[row].cells.isEmpty {
        rowCache[row] = readRow(rowIterator, cellIterator: cellIterator)
      }
      row += 1
    }

    /// The row cache owns the captured damage even if AppKit draws it in a later run-loop pass.
    ghostty_render_state_clean(state)
  }

  private func updateColors(_ state: GhosttyRenderState, updatePalette: Bool) -> Bool {
    var colors = GhosttyRenderStateColors()
    colors.size = MemoryLayout<GhosttyRenderStateColors>.stride
    guard ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors) == GHOSTTY_SUCCESS else {
      return false
    }

    background = RGB(colors.background)
    foreground = RGB(colors.foreground)
    cursorColor = colors.cursor_has_value ? RGB(colors.cursor) : nil
    let newPalette = withUnsafeBytes(of: &colors.palette) {
      $0.bindMemory(to: GhosttyColorRgb.self).map(RGB.init)
    }
    guard updatePalette || palette != newPalette else {
      return false
    }

    palette = newPalette
    return true
  }

  private func updateCursor(_ state: GhosttyRenderState) {
    let prior = cursor
    cursor.size = MemoryLayout<GhosttyRenderStateCursor>.stride
    guard ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursor) == GHOSTTY_SUCCESS else {
      return
    }

    if !prior.viewport_has_value ||
        !cursor.viewport_has_value ||
        prior.viewport_x != cursor.viewport_x ||
        prior.viewport_y != cursor.viewport_y
    {
      blinkOn = true
      blinkTimer?.fireDate = Date(timeIntervalSinceNow: 0.6)
    }
  }

  private func readRow(_ iterator: GhosttyRenderStateRowIterator, cellIterator: GhosttyRenderStateRowCells) -> Row {
    var cells = cellIterator
    var rowValue: GhosttyRow = 0
    var wraps = false
    ghostty_render_state_row_get(iterator, GHOSTTY_RENDER_STATE_ROW_DATA_RAW, &rowValue)
    ghostty_row_get(rowValue, GHOSTTY_ROW_DATA_WRAP, &wraps)

    guard ghostty_render_state_row_get(iterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &cells) == GHOSTTY_SUCCESS else {
      return Row(cells: [], wraps: wraps, hasBlinkingText: false)
    }

    var content: [Cell] = []
    content.reserveCapacity(columns)
    while ghostty_render_state_row_cells_next(cells) {
      content.append(readCell(cells))
    }
    return Row(
      cells: content,
      wraps: wraps,
      hasBlinkingText: content.contains { $0.style.contains(.blink) && !$0.text.isEmpty }
    )
  }

  private func readCell(_ iterator: GhosttyRenderStateRowCells) -> Cell {
    var cell = Cell()
    var raw: GhosttyCell = 0
    var wide = GHOSTTY_CELL_WIDE_NARROW
    var hasText = false
    var styled = false
    ghostty_render_state_row_cells_get(iterator, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw)
    ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide)
    ghostty_cell_get(raw, GHOSTTY_CELL_DATA_HAS_TEXT, &hasText)
    ghostty_cell_get(raw, GHOSTTY_CELL_DATA_HAS_STYLING, &styled)

    switch wide {
    case GHOSTTY_CELL_WIDE_WIDE:
      cell.width = 2

    case GHOSTTY_CELL_WIDE_SPACER_TAIL, GHOSTTY_CELL_WIDE_SPACER_HEAD:
      cell.width = 0

    default:
      break
    }

    if hasText && cell.width != 0 {
      cell.text = readText(iterator)
    }

    var color = GhosttyColorRgb()
    if ghostty_render_state_row_cells_get(iterator, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &color) == GHOSTTY_SUCCESS {
      cell.background = RGB(color)
    }
    if styled {
      var style = GhosttyStyle()
      ghostty_render_state_row_cells_get(iterator, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style)
      cell.style = Style(rawValue: style.flags)
      cell.underline = resolveColor(style.underline_color)
      if ghostty_render_state_row_cells_get(iterator, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &color) == GHOSTTY_SUCCESS {
        cell.foreground = RGB(color)
      }
    }
    return cell
  }

  private func readText(_ iterator: GhosttyRenderStateRowCells) -> String {
    let result = utf8Buffer.withUnsafeMutableBufferPointer { storage in
      var buffer = GhosttyBuffer(ptr: storage.baseAddress, cap: storage.count, len: 0)
      return (ghostty_render_state_row_cells_get(iterator, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &buffer), buffer.len)
    }
    if result.0 == GHOSTTY_OUT_OF_SPACE && result.1 > utf8Buffer.count {
      utf8Buffer = [UInt8](repeating: 0, count: result.1)
      return readText(iterator)
    }
    guard result.0 == GHOSTTY_SUCCESS, result.1 <= utf8Buffer.count else {
      return ""
    }

    return String(decoding: utf8Buffer.prefix(result.1), as: UTF8.self)
  }

  private func resolveColor(_ color: GhosttyStyleColor) -> RGB? {
    switch color.tag {
    case UInt8(GHOSTTY_STYLE_COLOR_RGB.rawValue):
      return RGB(color.value.rgb)

    case UInt8(GHOSTTY_STYLE_COLOR_PALETTE.rawValue):
      let index = Int(color.value.palette)
      return palette.indices.contains(index) ? palette[index] : nil

    default:
      return nil
    }
  }

  var cursorRect: NSRect {
    guard cursor.viewport_has_value, rowCache.indices.contains(Int(cursor.viewport_y)) else {
      return .zero
    }

    let column = max(0, Int(cursor.viewport_x) - (cursor.wide_tail ? 1 : 0))
    let row = Int(cursor.viewport_y)
    let cells = rowCache[row].cells
    let width = cells.indices.contains(column) ? max(1, cells[column].width) : 1
    return rect(column: column, row: row, width: width)
  }

  var viewportText: String {
    guard rows > 0, columns > 0 else {
      return ""
    }

    return selectionText(0...(rows * columns - 1))
      .trimmingCharacters(in: .newlines)
  }

  func selectionText(_ range: ClosedRange<Int>) -> String {
    guard columns > 0, rows > 0,
          range.upperBound >= 0, range.lowerBound < rows * columns
    else {
      return ""
    }

    let start = max(0, range.lowerBound)
    let end = min(rows * columns - 1, range.upperBound)
    let firstRow = start / columns
    let lastRow = end / columns
    var text = ""
    for row in firstRow...lastRow {
      let startColumn = row == firstRow ? start % columns : 0
      let endColumn = row == lastRow ? end % columns : columns - 1
      let cells = rowCache[row].cells
      let firstColumn = startColumn > 0 && cells.indices.contains(startColumn) &&
        cells[startColumn].width == 0 && cells[startColumn - 1].width == 2
        ? startColumn - 1 : startColumn
      var emptyCells = 0
      for column in firstColumn...endColumn where cells.indices.contains(column) {
        let cell = cells[column]
        if cell.width == 0 {
          continue
        }
        if cell.text.isEmpty {
          emptyCells += 1
          continue
        }
        text += String(repeating: " ", count: emptyCells) + cell.text
        emptyCells = 0
      }
      if row != lastRow && !rowCache[row].wraps {
        text += "\n"
      }
    }
    return text
  }

  func draw(in dirtyRect: NSRect, bounds: NSRect, focused: Bool, selection: ClosedRange<Int>?, markedText: String?) {
    guard let context = NSGraphicsContext.current?.cgContext else {
      return
    }

    let blinkCursor = focused && cursor.visible && cursor.blinking && cursor.viewport_has_value
    setBlinking(blinkCursor || rowCache.contains(where: \.hasBlinkingText))
    context.saveGState()
    defer { context.restoreGState() }
    context.clip(to: dirtyRect.intersection(bounds))
    fill(dirtyRect, color: background.cgColor, in: context)

    /// Core Text glyphs use a bottom-left origin, while AppKit supplies a flipped drawing context.
    context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    let firstRow = max(0, Int(floor(dirtyRect.minY / cellSize.height)))
    let lastRow = min(rows, Int(ceil(dirtyRect.maxY / cellSize.height)))
    if firstRow < lastRow {
      for row in firstRow..<lastRow {
        drawRow(row, selection: selection, in: context)
      }
    }

    let cursorRect = self.cursorRect
    if cursor.visible && !cursorRect.isEmpty && cursorRect.intersects(dirtyRect) {
      drawCursor(in: context, rect: cursorRect, focused: focused)
    }
    if let markedText, !cursorRect.isEmpty, !markedText.isEmpty {
      drawMarkedText(markedText, at: cursorRect.origin, bounds: bounds, in: context)
    }
  }

  private func drawRow(_ row: Int, selection: ClosedRange<Int>?, in context: CGContext) {
    let cells = rowCache[row].cells
    let selectionColor = NSColor.selectedTextBackgroundColor.cgColor
    let selectedTextColor = RGB(NSColor.selectedTextColor) ?? foreground
    for (column, cell) in cells.enumerated() {
      if isSelected(column, row: row, cells: cells, selection: selection) {
        fill(rect(column: column, row: row), color: selectionColor, in: context)
      } else if cell.style.contains(.inverse) {
        fill(rect(column: column, row: row), color: (cell.foreground ?? foreground).cgColor, in: context)
      } else if let background = cell.background {
        fill(rect(column: column, row: row), color: background.cgColor, in: context)
      }
    }

    for (column, cell) in cells.enumerated() where cell.width > 0 {
      let selected = isSelected(column, row: row, cells: cells, selection: selection)
      let naturalColor = cell.style.contains(.inverse) ? (cell.background ?? background) : (cell.foreground ?? foreground)
      drawCell(
        cell,
        at: rect(column: column, row: row, width: cell.width),
        color: selected ? selectedTextColor : naturalColor,
        in: context
      )
    }
  }

  private func isSelected(_ column: Int, row: Int, cells: [Cell], selection: ClosedRange<Int>?) -> Bool {
    guard let selection else {
      return false
    }

    let index = row * columns + column
    if selection.contains(index) {
      return true
    }
    if cells[column].width == 2 && column + 1 < columns {
      return selection.contains(index + 1)
    }
    return cells[column].width == 0 && column > 0 && cells[column - 1].width == 2 && selection.contains(index - 1)
  }

  private func drawCell(_ cell: Cell, at rect: NSRect, color: RGB, in context: CGContext) {
    guard !cell.style.contains(.hidden), blinkOn || !cell.style.contains(.blink) else {
      return
    }

    if !cell.text.isEmpty {
      let glyph = Glyph(
        text: cell.text,
        color: color,
        bold: cell.style.contains(.bold),
        italic: cell.style.contains(.italic),
        faint: cell.style.contains(.faint)
      )
      let line = glyphLine(glyph)
      context.textPosition = NSPoint(x: rect.minX, y: rect.minY + baseline)
      CTLineDraw(line, context)
    }
    if !cell.style.isEmpty {
      drawDecorations(cell, at: rect, color: color, in: context)
    }
  }

  private func glyphLine(_ glyph: Glyph) -> CTLine {
    if let line = glyphCache[glyph] {
      return line
    }

    let fontIndex = (glyph.bold ? 1 : 0) + (glyph.italic ? 2 : 0)
    let color = glyph.color.cgColor.copy(alpha: glyph.faint ? 0.55 : 1) ?? glyph.color.cgColor
    let line = CTLineCreateWithAttributedString(NSAttributedString(
      string: glyph.text,
      attributes: [
        .font: fonts[fontIndex],
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
      ]
    ))
    /// Large truecolor streams should not turn the glyph cache into scrollback.
    if glyphCache.count >= 512 {
      glyphCache.removeAll(keepingCapacity: true)
    }
    glyphCache[glyph] = line
    return line
  }

  private func drawDecorations(_ cell: Cell, at rect: NSRect, color: RGB, in context: CGContext) {
    let underline = GhosttySgrUnderline(rawValue: cell.style.underline)
    let underlineColor = (cell.underline ?? color).cgColor
    let y = rect.maxY - 2
    switch underline {
    case GHOSTTY_SGR_UNDERLINE_SINGLE, GHOSTTY_SGR_UNDERLINE_DOUBLE:
      fill(NSRect(x: rect.minX, y: y, width: rect.width, height: 1), color: underlineColor, in: context)
      if underline == GHOSTTY_SGR_UNDERLINE_DOUBLE {
        fill(NSRect(x: rect.minX, y: y - 2, width: rect.width, height: 1), color: underlineColor, in: context)
      }

    case GHOSTTY_SGR_UNDERLINE_CURLY, GHOSTTY_SGR_UNDERLINE_DOTTED, GHOSTTY_SGR_UNDERLINE_DASHED:
      context.saveGState()
      context.setStrokeColor(underlineColor)
      context.setLineWidth(1)
      if underline != GHOSTTY_SGR_UNDERLINE_CURLY {
        context.setLineDash(phase: 0, lengths: underline == GHOSTTY_SGR_UNDERLINE_DOTTED ? [1, 2] : [3, 2])
        context.move(to: NSPoint(x: rect.minX, y: y))
        context.addLine(to: NSPoint(x: rect.maxX, y: y))
      } else {
        context.move(to: NSPoint(x: rect.minX, y: y))
        context.addCurve(
          to: NSPoint(x: rect.maxX, y: y),
          control1: NSPoint(x: rect.minX + rect.width / 3, y: y - 2),
          control2: NSPoint(x: rect.minX + rect.width * 2 / 3, y: y + 2)
        )
      }
      context.strokePath()
      context.restoreGState()

    default:
      break
    }
    if cell.style.contains(.strikethrough) {
      fill(NSRect(x: rect.minX, y: rect.minY + baseline * 0.66, width: rect.width, height: 1), color: color.cgColor, in: context)
    }
    if cell.style.contains(.overline) {
      fill(NSRect(x: rect.minX, y: rect.minY + 1, width: rect.width, height: 1), color: color.cgColor, in: context)
    }
  }

  private func drawCursor(in context: CGContext, rect: NSRect, focused: Bool) {
    guard !focused || blinkOn || !cursor.blinking else {
      return
    }

    let color = (cursorColor ?? foreground).cgColor
    if !focused || cursor.visual_style == GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW {
      context.setStrokeColor(color)
      context.setLineWidth(1)
      context.stroke(rect.insetBy(dx: 0.5, dy: 0.5))
      return
    }

    switch cursor.visual_style {
    case GHOSTTY_CURSOR_STYLE_BAR:
      fill(NSRect(x: rect.minX, y: rect.minY, width: 2, height: rect.height), color: color, in: context)

    case GHOSTTY_CURSOR_STYLE_UNDERLINE:
      fill(NSRect(x: rect.minX, y: rect.maxY - 2, width: rect.width, height: 2), color: color, in: context)

    default:
      fill(rect, color: color, in: context)
      let row = Int(cursor.viewport_y)
      let column = max(0, Int(cursor.viewport_x) - (cursor.wide_tail ? 1 : 0))
      if rowCache.indices.contains(row) && rowCache[row].cells.indices.contains(column) {
        drawCell(rowCache[row].cells[column], at: rect, color: background, in: context)
      }
    }
  }

  private func drawMarkedText(_ text: String, at point: NSPoint, bounds: NSRect, in context: CGContext) {
    let glyph = Glyph(text: text, color: foreground, bold: false, italic: false, faint: false)
    let line = glyphLine(glyph)
    let textWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    let width = min(max(0, bounds.maxX - point.x), ceil(textWidth))
    let rect = NSRect(origin: point, size: NSSize(width: width, height: cellSize.height))
    context.saveGState()
    defer { context.restoreGState() }
    context.clip(to: rect)
    fill(rect, color: background.cgColor, in: context)
    context.textPosition = NSPoint(x: point.x, y: point.y + baseline)
    CTLineDraw(line, context)
    fill(NSRect(x: rect.minX, y: rect.maxY - 2, width: width, height: 1), color: foreground.cgColor, in: context)
  }

  private func setBlinking(_ enabled: Bool) {
    if !enabled || onBlink == nil {
      blinkTimer?.invalidate()
      blinkTimer = nil
      blinkOn = true
      return
    }
    guard blinkTimer == nil else {
      return
    }

    let timer = Timer(timeInterval: 0.6, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.blinkOn.toggle()
        self?.onBlink?()
      }
    }
    blinkTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  private func rect(column: Int, row: Int, width: Int = 1) -> NSRect {
    NSRect(x: CGFloat(column) * cellSize.width, y: CGFloat(row) * cellSize.height,
           width: CGFloat(width) * cellSize.width, height: cellSize.height)
  }

  private func fill(_ rect: NSRect, color: CGColor, in context: CGContext) {
    context.setFillColor(color)
    context.fill(rect)
  }
}
