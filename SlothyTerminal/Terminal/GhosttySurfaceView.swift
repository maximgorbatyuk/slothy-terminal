import AppKit
import GhosttyVt
import os

enum TerminalSubmitGateDecision {
  case allow
  case block
}

final class GhosttySurfaceView: NSView, NSTextInputClient {
  private struct LaunchRequest {
    let command: String?
    let args: [String]
    let directory: URL?
    let environment: [String: String]
  }

  private struct Grid: Equatable {
    var columns: UInt16
    var rows: UInt16
    var cellWidth: UInt32
    var cellHeight: UInt32
  }

  private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SlothyTerminal", category: "GhosttySurface")
  private let renderer = TerminalRenderer()
  private var launchRequest: LaunchRequest?
  private var launchTask: Task<Void, Never>?
  private var renderHoldTimeout: DispatchWorkItem?
  private var vt: TerminalVT?
  private var pty: TerminalPTY?
  private var grid: Grid?
  private var focused = false
  private var terminalFont: (name: String?, size: CGFloat)?
  private var selectionAnchor: Int?
  private var selection: ClosedRange<Int>?
  private var scrollRemainder: CGFloat = 0
  private var lastTitle = ""
  private var lastDirectory = ""
  private var keyTextAccumulator: [String]?
  private var markedTextStorage = NSAttributedString()
  private var markedRange_ = NSRange(location: NSNotFound, length: 0)
  private var selectedRange_ = NSRange(location: 0, length: 0)

  var onTitleChanged: ((String) -> Void)?
  var onDirectoryChanged: ((URL) -> Void)?
  var onCommandEntered: (() -> Void)?
  var onCommandSubmitted: ((String) -> Void)?
  var onCommandFinished: (() -> Void)?
  var onClosed: (() -> Void)?
  var onTerminalActivity: (() -> Void)?
  var onBackgroundActivity: (() -> Void)?
  var onMouseDown: (() -> Void)?
  var onSubmitGate: (() -> TerminalSubmitGateDecision)?

  private(set) var hasNewRenderSinceLastRead = false
  private(set) var isTabActive = true
  private var lastViewportSnapshot = ""
  private var viewportSnapshotGeneration: UInt64 = 0
  private var activityDetectionWorkItem: DispatchWorkItem?
  private let activityDetectionGate = ActivityDetectionGate()
  private var lastUserInputAt: Date = .distantPast
  private var commandCaptureBuffer = TerminalCommandCaptureBuffer()

  private let activityDetectionDelay: TimeInterval = 0.12
  private let userInputSuppressionInterval: TimeInterval = 0.4

  init() {
    super.init(frame: NSMakeRect(0, 0, 800, 600))
    renderer.onBlink = { [weak self] in
      guard let self, self.isTabActive else {
        return
      }

      self.needsDisplay = true
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  override var isFlipped: Bool { true }
  override var isOpaque: Bool { true }
  override var acceptsFirstResponder: Bool { true }
  override var canBecomeKeyView: Bool { true }

  func createSurface(
    command: String? = nil,
    args: [String] = [],
    workingDirectory: URL? = nil,
    environment: [String: String] = [:]
  ) {
    launchRequest = LaunchRequest(command: command, args: args, directory: workingDirectory, environment: environment)
    requestSurfaceMetricsRefresh()
  }

  func destroySurface() {
    launchRequest = nil
    launchTask?.cancel()
    launchTask = nil
    pty?.close()
    pty = nil
    vt = nil
    grid = nil
    activityDetectionWorkItem?.cancel()
    activityDetectionWorkItem = nil
    activityDetectionGate.cancelAll()
    renderHoldTimeout?.cancel()
    renderHoldTimeout = nil
    renderer.reset()
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    let center = NotificationCenter.default
    center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: window)
    center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
    setFocused(false)
    super.viewWillMove(toWindow: newWindow)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let window {
      let center = NotificationCenter.default
      center.addObserver(self, selector: #selector(windowFocusChanged), name: NSWindow.didBecomeKeyNotification, object: window)
      center.addObserver(self, selector: #selector(windowFocusChanged), name: NSWindow.didResignKeyNotification, object: window)
    }
    windowFocusChanged()
    requestSurfaceMetricsRefresh()
  }

  @objc private func windowFocusChanged() {
    setFocused(window?.firstResponder === self)
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    requestSurfaceMetricsRefresh()
  }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    needsLayout = true
  }

  override func layout() {
    super.layout()
    updateGrid()
  }

  func requestSurfaceMetricsRefresh() {
    needsLayout = true
    DispatchQueue.main.async { [weak self] in
      self?.updateGrid()
    }
  }

  func setTerminalFont(name: String?, size: CGFloat) {
    guard terminalFont?.name != name || terminalFont?.size != size else {
      return
    }

    terminalFont = (name, size)
    renderer.setFont(name: name, size: size)
    requestSurfaceMetricsRefresh()
    needsDisplay = true
  }

  private func updateGrid() {
    let size = bounds.size
    let cell = renderer.cellSize
    guard window != nil,
          size.width.isFinite, size.height.isFinite,
          size.width >= cell.width, size.height >= cell.height
    else {
      return
    }

    let pixels = convertToBacking(cell)
    let next = Grid(
      columns: UInt16(clamping: Int(size.width / cell.width)),
      rows: UInt16(clamping: Int(size.height / cell.height)),
      cellWidth: UInt32(max(1, pixels.width.rounded())),
      cellHeight: UInt32(max(1, pixels.height.rounded()))
    )
    if let request = launchRequest, vt == nil {
      launchRequest = nil
      start(request, size: next)
    }

    guard let vt, grid != next else {
      return
    }

    grid = next
    selection = nil
    selectionAnchor = nil
    vt.resize(columns: next.columns, rows: next.rows, cellWidth: next.cellWidth, cellHeight: next.cellHeight)
    resizePTY(next)
    redraw()
  }

  private func resizePTY(_ size: Grid) {
    pty?.resize(
      columns: size.columns, rows: size.rows,
      pixelWidth: UInt16(clamping: Int(size.columns) * Int(size.cellWidth)),
      pixelHeight: UInt16(clamping: Int(size.rows) * Int(size.cellHeight))
    )
  }

  private func start(_ request: LaunchRequest, size: Grid) {
    guard let vt = TerminalVT(columns: size.columns, rows: size.rows) else {
      logger.error("Could not create libghostty-vt terminal")
      return
    }

    self.vt = vt
    vt.onReply = { [weak self] data in
      self?.pty?.write(data)
    }
    launchTask = Task { [weak self] in
      let environment = await TerminalShellIntegration.environmentForLaunch(request.environment, command: request.command)
      guard let self, !Task.isCancelled, self.vt === vt else {
        return
      }

      self.launchTask = nil
      self.launchPTY(request, size: self.grid ?? size, environment: environment)
    }
  }

  private func launchPTY(_ request: LaunchRequest, size: Grid, environment: [String: String]) {
    do {
      pty = try TerminalPTY(
        command: request.command, arguments: request.args, workingDirectory: request.directory,
        environment: environment, columns: size.columns, rows: size.rows,
        onOutput: { [weak self] in self?.receive($0) },
        onExit: { [weak self] in self?.onClosed?() }
      )
      resizePTY(size)
    } catch {
      logger.error("Could not start terminal: \(error.localizedDescription)")
      receive(Data("Unable to start terminal: \(error.localizedDescription)\r\n".utf8))
    }
  }

  private func receive(_ data: Data) {
    guard let vt else {
      return
    }

    let completed = vt.completedCommands
    vt.write(data)
    if redraw() {
      markRenderDirty()
    }

    let title = vt.string(GHOSTTY_TERMINAL_DATA_TITLE)
    if title != lastTitle {
      lastTitle = title
      if !title.isEmpty {
        onTitleChanged?(title)
      }
    }

    let directory = vt.string(GHOSTTY_TERMINAL_DATA_PWD)
    if directory != lastDirectory {
      lastDirectory = directory
      if directory.hasPrefix("/") {
        onDirectoryChanged?(URL(fileURLWithPath: directory))
      } else if let url = URL(string: directory), url.isFileURL {
        onDirectoryChanged?(url)
      }
    }

    for _ in completed..<vt.completedCommands {
      onCommandFinished?()
    }
  }

  @discardableResult
  private func redraw() -> Bool {
    guard let vt else {
      return false
    }

    if vt.mode(2026) {
      if renderHoldTimeout == nil {
        let timeout = DispatchWorkItem { [weak self] in
          guard let self else {
            return
          }

          self.vt?.endRenderHold()
          if self.redraw() {
            self.markRenderDirty()
          }
        }
        renderHoldTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: timeout)
      }
      return false
    }

    renderHoldTimeout?.cancel()
    renderHoldTimeout = nil
    renderer.update(terminal: vt.terminal)
    if isTabActive {
      needsDisplay = true
    }
    return true
  }

  override func draw(_ dirtyRect: NSRect) {
    renderer.draw(in: dirtyRect, bounds: bounds, focused: focused, selection: selection, markedText: markedTextStorage.string)
  }

  override func updateTrackingAreas() {
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(NSTrackingArea(
      rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
      owner: self, userInfo: nil
    ))
    super.updateTrackingAreas()
  }

  func setFocused(_ requestedFocus: Bool) {
    let focused = requestedFocus && isTabActive && window?.isKeyWindow == true
    guard self.focused != focused else {
      return
    }

    self.focused = focused
    if vt?.mode(1004) == true {
      pty?.write(Data((focused ? "\u{1b}[I" : "\u{1b}[O").utf8))
    }
    needsDisplay = true
  }

  func setTabActive(_ active: Bool) {
    guard isTabActive != active else {
      return
    }

    isTabActive = active
    activityDetectionWorkItem?.cancel()
    activityDetectionWorkItem = nil
    activityDetectionGate.cancelAll()
    refreshViewportSnapshot()
    if active {
      needsDisplay = true
    }
  }

  override func becomeFirstResponder() -> Bool {
    setFocused(true)
    return super.becomeFirstResponder()
  }

  override func resignFirstResponder() -> Bool {
    setFocused(false)
    return super.resignFirstResponder()
  }

  override func keyDown(with event: NSEvent) {
    guard vt != nil else {
      super.keyDown(with: event)
      return
    }

    noteUserInput()
    if shouldBlockSubmission(for: event) {
      return
    }

    let wasComposing = hasMarkedText()
    keyTextAccumulator = []
    interpretKeyEvents([event])
    let committed = keyTextAccumulator ?? []
    keyTextAccumulator = nil

    if wasComposing || hasMarkedText() {
      for text in committed {
        writeTextToSurface(text)
      }
    } else {
      let action = event.isARepeat ? GHOSTTY_KEY_ACTION_REPEAT : GHOSTTY_KEY_ACTION_PRESS
      let text = committed.isEmpty ? event.characters : committed.joined()
      sendKeyAction(action, event: event, text: text)
    }

    if !wasComposing {
      trackCommandCapture(for: event, insertedTexts: committed)
      if shouldCountCommandEntry(for: event) {
        onCommandEntered?()
      }
    } else {
      for text in committed {
        trackCommandCaptureText(text, submitOnNewline: false)
      }
    }
  }

  override func doCommand(by selector: Selector) {}

  override func keyUp(with event: NSEvent) {
    if !hasMarkedText() {
      sendKeyAction(GHOSTTY_KEY_ACTION_RELEASE, event: event)
    }
  }

  override func flagsChanged(with event: NSEvent) {
    guard !hasMarkedText() else {
      return
    }

    let flag: NSEvent.ModifierFlags
    switch event.keyCode {
    case 54, 55: flag = .command
    case 56, 60: flag = .shift
    case 57: flag = .capsLock
    case 58, 61: flag = .option
    case 59, 62: flag = .control
    default: return
    }
    sendKeyAction(event.modifierFlags.contains(flag) ? GHOSTTY_KEY_ACTION_PRESS : GHOSTTY_KEY_ACTION_RELEASE, event: event)
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard window?.firstResponder === self,
          event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command
    else {
      return super.performKeyEquivalent(with: event)
    }

    switch event.charactersIgnoringModifiers?.lowercased() {
    case "c" where selection != nil:
      copySelection()
      return true

    case "v":
      pasteFromClipboard()
      return true

    default:
      return super.performKeyEquivalent(with: event)
    }
  }

  private func sendKeyAction(_ action: GhosttyKeyAction, event: NSEvent, text: String? = nil) {
    let key = TerminalKeyMapping.key(event.keyCode)
    let visibleText = text.flatMap { value -> String? in
      guard let first = value.unicodeScalars.first,
            first.properties.generalCategory != .control,
            !(0xF700...0xF8FF).contains(first.value)
      else {
        return nil
      }

      return value
    }
    let codepoint = event.characters(byApplyingModifiers: [])?.unicodeScalars.first?.value ?? 0
    guard let data = vt?.encodeKey(
      key, action: action, modifiers: TerminalKeyMapping.modifiers(event.modifierFlags),
      text: visibleText, unshifted: codepoint
    ), !data.isEmpty else {
      return
    }

    if action != GHOSTTY_KEY_ACTION_RELEASE {
      vt?.scrollToBottom()
      selection = nil
      redraw()
    }
    pty?.write(data)
  }

  private func shouldCountCommandEntry(for event: NSEvent) -> Bool {
    guard !hasMarkedText(),
          !event.isARepeat
    else {
      return false
    }

    guard event.keyCode == 36 || event.keyCode == 76 else {
      return false
    }

    let disallowed: NSEvent.ModifierFlags = [.command, .control, .option]
    return event.modifierFlags.intersection(disallowed).isEmpty
  }

  private func shouldBlockSubmission(for event: NSEvent) -> Bool {
    guard shouldCountCommandEntry(for: event) else {
      return false
    }

    return onSubmitGate?() == .block
  }

  private func shouldClearCommandCapture(for event: NSEvent) -> Bool {
    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

    guard modifiers == .control,
          let characters = event.charactersIgnoringModifiers?.lowercased()
    else {
      return false
    }

    return characters == "c" || characters == "u"
  }

  private func shouldDeleteLastWordFromCommandCapture(for event: NSEvent) -> Bool {
    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

    guard modifiers == .control,
          let characters = event.charactersIgnoringModifiers?.lowercased()
    else {
      return false
    }

    return characters == "w"
  }

  private func handleDeleteKeyForCommandCapture(_ event: NSEvent) -> Bool {
    guard event.keyCode == 51 || event.keyCode == 117 else {
      return false
    }

    let modifiers = event.modifierFlags
      .intersection(.deviceIndependentFlagsMask)
      .subtracting([.capsLock, .function, .numericPad, .shift])

    // Forward delete (keyCode 117). The capture buffer has no cursor position,
    // so forward delete can't be meaningfully replicated. Consume and skip.
    if event.keyCode == 117 {
      return true
    }

    if modifiers == .command {
      commandCaptureBuffer.clear()
      return true
    }

    if modifiers == .option {
      commandCaptureBuffer.deleteLastWord()
      return true
    }

    if modifiers.isEmpty {
      commandCaptureBuffer.deleteBackward()
      return true
    }

    // Remaining modifier+delete combos (e.g., Ctrl+Delete) can't be tracked
    // without cursor awareness. Consume to avoid appending stale characters.
    return true
  }

  private func trackCommandCapture(for event: NSEvent, insertedTexts: [String]) {
    if shouldCountCommandEntry(for: event) {
      if let commandLine = commandCaptureBuffer.submit() {
        emitSubmittedCommands([commandLine])
      }

      return
    }

    if shouldClearCommandCapture(for: event) {
      commandCaptureBuffer.clear()
      return
    }

    if shouldDeleteLastWordFromCommandCapture(for: event) {
      commandCaptureBuffer.deleteLastWord()
      return
    }

    if handleDeleteKeyForCommandCapture(event) {
      return
    }

    for text in insertedTexts {
      emitSubmittedCommands(commandCaptureBuffer.append(text))
    }
  }

  private func trackCommandCaptureText(_ text: String, submitOnNewline: Bool = true) {
    emitSubmittedCommands(commandCaptureBuffer.append(text, submitOnNewline: submitOnNewline))
  }

  private func emitSubmittedCommands(_ commandLines: [String]) {
    for commandLine in commandLines {
      onCommandSubmitted?(commandLine)
    }
  }

  static func shellEscape(_ argument: String) -> String {
    guard !argument.isEmpty else {
      return "''"
    }

    let specialCharacters = CharacterSet(charactersIn: " \t\n\"'`$\\!#&|;<>(){}[]?*~")

    if argument.unicodeScalars.allSatisfy({ !specialCharacters.contains($0) }) {
      return argument
    }

    return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }

  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    onMouseDown?()
    if reportMouse(event, action: GHOSTTY_MOUSE_ACTION_PRESS, button: GHOSTTY_MOUSE_BUTTON_LEFT) {
      return
    }

    selectionAnchor = cellIndex(event)
    selection = nil
    needsDisplay = true
  }

  override func mouseDragged(with event: NSEvent) {
    if reportMouse(event, action: GHOSTTY_MOUSE_ACTION_MOTION, button: GHOSTTY_MOUSE_BUTTON_LEFT) {
      return
    }
    guard let first = selectionAnchor, let last = cellIndex(event) else {
      return
    }

    selection = min(first, last)...max(first, last)
    needsDisplay = true
  }

  override func mouseUp(with event: NSEvent) {
    _ = reportMouse(event, action: GHOSTTY_MOUSE_ACTION_RELEASE, button: GHOSTTY_MOUSE_BUTTON_LEFT)
    selectionAnchor = nil
  }

  override func mouseMoved(with event: NSEvent) {
    _ = reportMouse(event, action: GHOSTTY_MOUSE_ACTION_MOTION)
  }

  override func rightMouseDown(with event: NSEvent) {
    if !reportMouse(event, action: GHOSTTY_MOUSE_ACTION_PRESS, button: GHOSTTY_MOUSE_BUTTON_RIGHT) {
      super.rightMouseDown(with: event)
    }
  }

  override func rightMouseUp(with event: NSEvent) {
    _ = reportMouse(event, action: GHOSTTY_MOUSE_ACTION_RELEASE, button: GHOSTTY_MOUSE_BUTTON_RIGHT)
  }

  override func rightMouseDragged(with event: NSEvent) {
    _ = reportMouse(event, action: GHOSTTY_MOUSE_ACTION_MOTION, button: GHOSTTY_MOUSE_BUTTON_RIGHT)
  }

  override func otherMouseDown(with event: NSEvent) {
    _ = reportMouse(event, action: GHOSTTY_MOUSE_ACTION_PRESS, button: GHOSTTY_MOUSE_BUTTON_MIDDLE)
  }

  override func otherMouseUp(with event: NSEvent) {
    _ = reportMouse(event, action: GHOSTTY_MOUSE_ACTION_RELEASE, button: GHOSTTY_MOUSE_BUTTON_MIDDLE)
  }

  override func otherMouseDragged(with event: NSEvent) {
    _ = reportMouse(event, action: GHOSTTY_MOUSE_ACTION_MOTION, button: GHOSTTY_MOUSE_BUTTON_MIDDLE)
  }

  override func scrollWheel(with event: NSEvent) {
    guard let vt else {
      return
    }

    let delta = event.scrollingDeltaY
    scrollRemainder += event.hasPreciseScrollingDeltas ? delta / renderer.cellSize.height : delta
    let lines = Int(scrollRemainder)
    guard lines != 0 else {
      return
    }

    scrollRemainder -= CGFloat(lines)
    if vt.tracksMouse, !event.modifierFlags.contains(.shift) {
      let button = lines > 0 ? GHOSTTY_MOUSE_BUTTON_FOUR : GHOSTTY_MOUSE_BUTTON_FIVE
      for _ in 0..<abs(lines) {
        _ = reportMouse(event, action: GHOSTTY_MOUSE_ACTION_PRESS, button: button)
      }
    } else if vt.alternateScreen, vt.mode(1007),
              let step = vt.encodeKey(
                lines > 0 ? GHOSTTY_KEY_ARROW_UP : GHOSTTY_KEY_ARROW_DOWN,
                action: GHOSTTY_KEY_ACTION_PRESS, modifiers: 0
              )
    {
      for _ in 0..<abs(lines) {
        pty?.write(step)
      }
    } else {
      selection = nil
      vt.scroll(-lines)
      redraw()
    }
  }

  private func reportMouse(
    _ event: NSEvent,
    action: GhosttyMouseAction,
    button: GhosttyMouseButton? = nil
  ) -> Bool {
    guard let vt, vt.tracksMouse, !event.modifierFlags.contains(.shift) else {
      return false
    }

    let point = convert(event.locationInWindow, from: nil)
    let mouse = convertToBacking(NSPoint(x: point.x - bounds.minX, y: point.y - bounds.minY))
    let origin = convertToBacking(NSPoint.zero)
    if let data = vt.encodeMouse(
      action: action, button: button, modifiers: TerminalKeyMapping.modifiers(event.modifierFlags),
      point: NSPoint(x: mouse.x - origin.x, y: mouse.y - origin.y),
      size: convertToBacking(bounds.size), cellSize: convertToBacking(renderer.cellSize)
    ), !data.isEmpty {
      pty?.write(data)
    }
    return true
  }

  private func cellIndex(_ event: NSEvent) -> Int? {
    guard renderer.columns > 0, renderer.rows > 0 else {
      return nil
    }

    let point = convert(event.locationInWindow, from: nil)
    let col = min(max(Int(floor((point.x - bounds.minX) / renderer.cellSize.width)), 0), renderer.columns - 1)
    let row = min(max(Int(floor((point.y - bounds.minY) / renderer.cellSize.height)), 0), renderer.rows - 1)
    return row * renderer.columns + col
  }

  private func copySelection() {
    guard let selection else {
      return
    }

    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(renderer.selectionText(selection), forType: .string)
  }

  private func pasteFromClipboard() {
    guard let text = NSPasteboard.general.string(forType: .string),
          let data = vt?.encodePaste(text),
          pty?.write(data) == true
    else {
      return
    }

    noteUserInput()
    trackCommandCaptureText(text, submitOnNewline: false)
    vt?.scrollToBottom()
    selection = nil
    redraw()
  }

  func insertText(_ string: Any, replacementRange: NSRange) {
    guard let text = (string as? NSAttributedString)?.string ?? string as? String else {
      return
    }

    if keyTextAccumulator != nil {
      keyTextAccumulator?.append(text)
      return
    }

    noteUserInput()
    trackCommandCaptureText(text, submitOnNewline: false)
    writeTextToSurface(text)
  }

  func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
    if let attributed = string as? NSAttributedString {
      markedTextStorage = attributed
    } else if let text = string as? String {
      markedTextStorage = NSAttributedString(string: text)
    }

    markedRange_ = NSRange(location: markedTextStorage.length > 0 ? 0 : NSNotFound, length: markedTextStorage.length)
    selectedRange_ = selectedRange
    needsDisplay = true
  }

  func unmarkText() {
    markedTextStorage = NSAttributedString()
    markedRange_ = NSRange(location: NSNotFound, length: 0)
    needsDisplay = true
  }

  func selectedRange() -> NSRange {
    selectedRange_
  }

  func markedRange() -> NSRange {
    markedRange_
  }

  func hasMarkedText() -> Bool {
    markedRange_.location != NSNotFound
  }

  func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
    nil
  }

  func validAttributesForMarkedText() -> [NSAttributedString.Key] {
    []
  }

  func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
    guard let window else {
      return .zero
    }

    return window.convertToScreen(convert(renderer.cursorRect, to: nil))
  }

  func characterIndex(for point: NSPoint) -> Int { NSNotFound }
}

extension GhosttySurfaceView: InjectableSurface {
  func injectText(_ text: String) -> Bool {
    guard writeTextToSurface(text) else {
      return false
    }

    noteUserInput()
    trackCommandCaptureText(text)
    return true
  }

  func injectCommand(_ command: String, submit: CommandSubmitMode) -> Bool {
    let suffix = submit == .execute ? "\r" : ""
    return injectText(command + suffix)
  }

  func injectPaste(_ text: String, mode: PasteMode) -> Bool {
    let payload = mode == .bracketed ? "\u{1b}[200~" + text + "\u{1b}[201~" : text
    guard writeTextToSurface(payload) else {
      return false
    }

    noteUserInput()
    trackCommandCaptureText(text, submitOnNewline: false)
    return true
  }

  func injectControl(_ signal: ControlSignal) -> Bool {
    guard pty?.write(Data([signal.asciiValue])) == true else {
      return false
    }

    noteUserInput()
    if signal == .ctrlC {
      commandCaptureBuffer.clear()
    }
    return true
  }

  func injectKey(keyCode: UInt32, modifiers: UInt32) -> Bool {
    guard let vt, let pty else {
      return false
    }

    let key = TerminalKeyMapping.key(UInt16(truncatingIfNeeded: keyCode))
    let mods = GhosttyMods(truncatingIfNeeded: modifiers)
    var input = Data()
    for action in [GHOSTTY_KEY_ACTION_PRESS, GHOSTTY_KEY_ACTION_RELEASE] {
      if let data = vt.encodeKey(key, action: action, modifiers: mods) {
        input.append(data)
      }
    }
    return !input.isEmpty && pty.write(input)
  }

  @discardableResult
  private func writeTextToSurface(_ text: String) -> Bool {
    guard pty?.write(Data(text.utf8)) == true else {
      return false
    }

    vt?.scrollToBottom()
    selection = nil
    redraw()
    return true
  }
}

extension GhosttySurfaceView {
  func readViewportText() -> String? {
    guard vt != nil else {
      return nil
    }

    return renderer.viewportText
  }

  func markRenderDirty() {
    hasNewRenderSinceLastRead = true
    scheduleBackgroundActivityDetection()
  }

  /// Clears the dirty flag after a viewport read.
  func clearRenderDirty() {
    hasNewRenderSinceLastRead = false
  }

  private func noteUserInput() {
    lastUserInputAt = Date()
  }

  private func nextViewportSnapshotGeneration() -> UInt64 {
    viewportSnapshotGeneration &+= 1
    return viewportSnapshotGeneration
  }

  private func shouldAcceptViewportSnapshotGeneration(_ generation: UInt64) -> Bool {
    generation == viewportSnapshotGeneration
  }

  private func scheduleBackgroundActivityDetection() {
    guard activityDetectionGate.noteRender() else {
      return
    }

    scheduleBackgroundActivityDetectionWorkItem()
  }

  private func scheduleBackgroundActivityDetectionWorkItem() {
    guard activityDetectionWorkItem == nil else {
      return
    }

    let workItem = DispatchWorkItem { [weak self] in
      guard let self else {
        return
      }

      self.activityDetectionWorkItem = nil

      guard let version = self.activityDetectionGate.beginScheduledCheck() else {
        return
      }

      self.detectBackgroundActivityIfNeeded(for: version)
    }

    activityDetectionWorkItem = workItem
    DispatchQueue.main.asyncAfter(deadline: .now() + activityDetectionDelay, execute: workItem)
  }

  private func detectBackgroundActivityIfNeeded(for version: UInt64) {
    guard let text = readViewportText() else {
      finishBackgroundActivityDetection(for: version)
      return
    }

    let snapshotGeneration = nextViewportSnapshotGeneration()
    let previousSnapshot = lastViewportSnapshot

    DispatchQueue.global(qos: .utility).async { [weak self] in
      let snapshot = ANSIStripper.strip(text)

      DispatchQueue.main.async {
        guard let self else {
          return
        }

        defer {
          self.finishBackgroundActivityDetection(for: version)
        }

        guard self.activityDetectionGate.shouldAcceptResult(for: version),
              self.shouldAcceptViewportSnapshotGeneration(snapshotGeneration)
        else {
          return
        }

        guard snapshot != previousSnapshot else {
          return
        }

        self.lastViewportSnapshot = snapshot
        self.onTerminalActivity?()

        guard !self.isTabActive else {
          return
        }

        guard Date().timeIntervalSince(self.lastUserInputAt) > self.userInputSuppressionInterval else {
          return
        }

        self.onBackgroundActivity?()
      }
    }
  }

  private func finishBackgroundActivityDetection(for version: UInt64) {
    guard activityDetectionGate.completeScheduledCheck(for: version) else {
      return
    }

    scheduleBackgroundActivityDetectionWorkItem()
  }

  private func refreshViewportSnapshot() {
    guard let text = readViewportText() else {
      return
    }

    let snapshotGeneration = nextViewportSnapshotGeneration()

    DispatchQueue.global(qos: .utility).async { [weak self] in
      let stripped = ANSIStripper.strip(text)

      DispatchQueue.main.async {
        guard let self,
              self.shouldAcceptViewportSnapshotGeneration(snapshotGeneration)
        else {
          return
        }

        self.lastViewportSnapshot = stripped
      }
    }
  }
}
