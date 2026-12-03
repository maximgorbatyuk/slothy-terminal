import AppKit
import GhosttyVt

@MainActor
final class TerminalVT {
  let terminal: GhosttyTerminal
  private var keyEncoder: GhosttyKeyEncoder?
  private var keyEvent: GhosttyKeyEvent?
  private var mouseEncoder: GhosttyMouseEncoder?
  private var mouseEvent: GhosttyMouseEvent?

  var onReply: ((Data) -> Void)?
  private(set) var completedCommands = 0
  fileprivate var sizeReport: GhosttySizeReportSize

  init?(columns: UInt16, rows: UInt16) {
    var handle: GhosttyTerminal?
    guard ghostty_terminal_new(nil, &handle, columns, rows) == GHOSTTY_SUCCESS,
          let handle
    else {
      return nil
    }

    terminal = handle
    sizeReport = GhosttySizeReportSize(rows: rows, columns: columns, cell_width: 0, cell_height: 0)
    ghostty_key_encoder_new(nil, &keyEncoder)
    ghostty_key_event_new(nil, &keyEvent)
    ghostty_mouse_encoder_new(nil, &mouseEncoder)
    ghostty_mouse_event_new(nil, &mouseEvent)

    let userdata = Unmanaged.passUnretained(self).toOpaque()
    ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_USERDATA, userdata)
    ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, unsafeBitCast(terminalReply, to: UnsafeRawPointer.self))
    ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_BELL, unsafeBitCast(terminalBell, to: UnsafeRawPointer.self))
    ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SIZE, unsafeBitCast(terminalSize, to: UnsafeRawPointer.self))
    ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT, unsafeBitCast(terminalPrompt, to: UnsafeRawPointer.self))
    ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE, unsafeBitCast(terminalClipboardWrite, to: UnsafeRawPointer.self))
  }

  deinit {
    ghostty_mouse_event_free(mouseEvent)
    ghostty_mouse_encoder_free(mouseEncoder)
    ghostty_key_event_free(keyEvent)
    ghostty_key_encoder_free(keyEncoder)
    ghostty_terminal_free(terminal)
  }

  func write(_ bytes: Data) {
    bytes.withUnsafeBytes { data in
      ghostty_terminal_vt_write(terminal, data.bindMemory(to: UInt8.self).baseAddress, data.count)
    }
  }

  func string(_ value: GhosttyTerminalData) -> String {
    var text = GhosttyString()
    guard ghostty_terminal_get(terminal, value, &text) == GHOSTTY_SUCCESS else {
      return ""
    }

    return vtString(text)
  }

  func resize(columns: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32) {
    let previous = sizeReport
    sizeReport = GhosttySizeReportSize(rows: rows, columns: columns, cell_width: cellWidth, cell_height: cellHeight)
    if ghostty_terminal_resize(terminal, columns, rows, cellWidth, cellHeight) != GHOSTTY_SUCCESS {
      sizeReport = previous
    }
  }

  func scroll(_ rows: Int) {
    ghostty_terminal_scroll_viewport(terminal, .init(tag: GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA, value: .init(delta: rows)))
  }

  func scrollToBottom() {
    ghostty_terminal_scroll_viewport(terminal, .init(tag: GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM, value: .init()))
  }

  func mode(_ number: UInt16) -> Bool {
    var mode = GhosttyTerminalModeConfig(mode: ghostty_mode_new(number, false), value: false)
    return ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode) == GHOSTTY_SUCCESS && mode.value
  }

  func endRenderHold() {
    var mode = GhosttyTerminalModeConfig(mode: ghostty_mode_new(2026, false), value: false)
    ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_MODE, &mode)
  }

  var tracksMouse: Bool {
    var enabled = false
    return ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &enabled) == GHOSTTY_SUCCESS && enabled
  }

  var alternateScreen: Bool {
    var screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY
    let result = ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen)
    return result == GHOSTTY_SUCCESS && screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE
  }

  func encodeKey(
    _ key: GhosttyKey,
    action: GhosttyKeyAction,
    modifiers: GhosttyMods,
    text: String? = nil,
    unshifted: UInt32 = 0,
    composing: Bool = false
  ) -> Data? {
    guard let keyEncoder,
          let keyEvent
    else {
      return nil
    }

    ghostty_key_encoder_set_from_terminal(keyEncoder, terminal)
    ghostty_key_event_set_key(keyEvent, key)
    ghostty_key_event_set_action(keyEvent, action)
    ghostty_key_event_set_mods(keyEvent, modifiers)
    ghostty_key_event_set_unshifted_codepoint(keyEvent, unshifted)
    ghostty_key_event_set_composing(keyEvent, composing)

    let utf8 = Array((text ?? "").utf8)
    return utf8.withUnsafeBufferPointer { bytes in
      ghostty_key_event_set_utf8(keyEvent, .init(ptr: bytes.baseAddress, len: bytes.count))
      defer { ghostty_key_event_set_utf8(keyEvent, .init()) }
      return encode { ghostty_key_encoder_encode(keyEncoder, keyEvent, $0, $1, $2) }
    }
  }

  func encodeMouse(
    action: GhosttyMouseAction,
    button: GhosttyMouseButton?,
    modifiers: GhosttyMods,
    point: CGPoint,
    size: CGSize,
    cellSize: CGSize
  ) -> Data? {
    guard let mouseEncoder,
          let mouseEvent
    else {
      return nil
    }

    ghostty_mouse_encoder_set_from_terminal(mouseEncoder, terminal)
    var geometry = GhosttyMouseEncoderSize()
    geometry.size = MemoryLayout<GhosttyMouseEncoderSize>.size
    geometry.screen_width = UInt32(max(1, size.width.rounded()))
    geometry.screen_height = UInt32(max(1, size.height.rounded()))
    geometry.cell_width = UInt32(max(1, cellSize.width.rounded()))
    geometry.cell_height = UInt32(max(1, cellSize.height.rounded()))
    ghostty_mouse_encoder_set(mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &geometry)
    ghostty_mouse_event_set_action(mouseEvent, action)
    if let button {
      ghostty_mouse_event_set_button(mouseEvent, button)
    } else {
      ghostty_mouse_event_clear_button(mouseEvent)
    }
    ghostty_mouse_event_set_mods(mouseEvent, modifiers)
    ghostty_mouse_event_set_position(mouseEvent, .init(x: Float(point.x), y: Float(point.y)))

    return encode { ghostty_mouse_encoder_encode(mouseEncoder, mouseEvent, $0, $1, $2) }
  }

  func encodePaste(_ text: String) -> Data? {
    var utf8 = text.utf8.map { CChar(bitPattern: $0) }
    let bracketed = mode(2004)
    return utf8.withUnsafeMutableBufferPointer { bytes in
      encode { output, capacity, written in
        ghostty_paste_encode(bytes.baseAddress, bytes.count, bracketed, output, capacity, written)
      }
    }
  }

  private func encode(
    _ operation: (UnsafeMutablePointer<UInt8>?, Int, UnsafeMutablePointer<Int>) -> GhosttyResult
  ) -> Data? {
    var written = 0
    var data = Data(count: 128)
    func run() -> GhosttyResult {
      data.withUnsafeMutableBytes { bytes in
        operation(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &written)
      }
    }

    var result = run()
    if result == GHOSTTY_OUT_OF_SPACE, written > data.count {
      data = Data(count: written)
      result = run()
    }

    guard result == GHOSTTY_SUCCESS else {
      return nil
    }

    data.count = written
    return data
  }

  fileprivate func didFinishCommand() {
    completedCommands += 1
  }
}

private func vtString(_ string: GhosttyString) -> String {
  String(decoding: UnsafeBufferPointer(start: string.ptr, count: string.len), as: UTF8.self)
}

private let terminalReply: GhosttyTerminalWritePtyFn = { _, userdata, bytes, count in
  guard let userdata,
        let bytes,
        count > 0
  else {
    return
  }

  MainActor.assumeIsolated {
    let vt = Unmanaged<TerminalVT>.fromOpaque(userdata).takeUnretainedValue()
    vt.onReply?(Data(bytes: bytes, count: count))
  }
}

private let terminalBell: GhosttyTerminalBellFn = { _, _ in
  MainActor.assumeIsolated {
    NSSound.beep()
  }
}

private let terminalSize: GhosttyTerminalSizeFn = { _, userdata, output in
  guard let userdata, let output else {
    return false
  }

  return MainActor.assumeIsolated {
    output.pointee = Unmanaged<TerminalVT>.fromOpaque(userdata).takeUnretainedValue().sizeReport
    return true
  }
}

private let terminalPrompt: GhosttyTerminalSemanticPromptFn = { _, userdata, event in
  guard let userdata,
        event?.pointee.kind == GHOSTTY_SEMANTIC_PROMPT_COMMAND_END
  else {
    return
  }

  MainActor.assumeIsolated {
    Unmanaged<TerminalVT>.fromOpaque(userdata).takeUnretainedValue().didFinishCommand()
  }
}

private let terminalClipboardWrite: GhosttyTerminalClipboardWriteFn = { _, _, request in
  guard let request,
        request.pointee.location == GHOSTTY_CLIPBOARD_LOCATION_STANDARD
  else {
    return
  }

  let contents = UnsafeBufferPointer(start: request.pointee.contents, count: request.pointee.contents_len)
  guard let value = contents.first(where: { vtString($0.mime) == "text/plain" }) else {
    return
  }

  MainActor.assumeIsolated {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    let success = pasteboard.setString(vtString(value.data), forType: .string)
    var reply = GhosttyClipboardWriteReply()
    reply.size = MemoryLayout<GhosttyClipboardWriteReply>.size
    reply.result = success ? GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS : GHOSTTY_CLIPBOARD_WRITE_RESULT_IO_ERROR
    request.pointee.reply?(request, &reply)
  }
}
