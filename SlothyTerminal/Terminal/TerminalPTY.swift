import Darwin
import Foundation

@MainActor
final class TerminalPTY {
  private var transport: Transport?
  private(set) var isRunning = true

  init(
    command: String?,
    arguments: [String],
    workingDirectory: URL?,
    environment: [String: String],
    columns: UInt16,
    rows: UInt16,
    onOutput: @escaping (Data) -> Void,
    onExit: @escaping () -> Void
  ) throws {
    let directory = workingDirectory?.path
    let exportedEnvironment = environment.map { "\($0.key)=\($0.value)" }
    let launchStrings = [command, directory].compactMap { $0 } + arguments + exportedEnvironment
    guard !launchStrings.contains(where: { $0.utf8.contains(0) }) else {
      throw POSIXError(.EINVAL)
    }

    let transport = Transport { [weak self] event in
      guard let self, self.isRunning else {
        return
      }

      switch event {
      case .output(let data):
        onOutput(data)

      case .exit:
        self.isRunning = false
        onExit()
      }
    }
    self.transport = transport
    transport.start(
      command: command,
      arguments: arguments,
      directory: directory,
      environment: environment,
      exportedEnvironment: exportedEnvironment,
      columns: columns,
      rows: rows
    )
  }

  deinit {
    transport?.stop()
  }

  @discardableResult
  func write(_ data: Data) -> Bool {
    guard isRunning, let transport else {
      return false
    }

    transport.write(data)
    return true
  }

  func resize(columns: UInt16, rows: UInt16, pixelWidth: UInt16, pixelHeight: UInt16) {
    transport?.resize(columns: columns, rows: rows, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
  }

  func close() {
    isRunning = false
    transport?.stop()
    transport = nil
  }
}

private extension TerminalPTY {
  enum Event: Sendable {
    case output(Data)
    case exit
  }

  /// The queue serializes descriptor access with dispatch-source cancellation.
  final class Transport: @unchecked Sendable {
    private let queue = DispatchQueue(label: "SlothyTerminal.pty", qos: .userInitiated)
    private let onEvent: @MainActor (Event) -> Void
    private var master: Int32 = -1
    private var child: pid_t = 0
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var process: DispatchSourceProcess?
    private var readerSuspended = false
    private var pendingInput = Data()
    private var stopped = false

    init(onEvent: @escaping @MainActor (Event) -> Void) {
      self.onEvent = onEvent
    }

    func start(
      command: String?,
      arguments: [String],
      directory: String?,
      environment: [String: String],
      exportedEnvironment: [String],
      columns: UInt16,
      rows: UInt16
    ) {
      queue.async {
        do {
          let shell = environment["SHELL"] ?? "/bin/zsh"
          let executable: String
          let argv: [String]
          if let command {
            executable = try self.resolve(command, directory: directory, path: environment["PATH"])
            argv = [command] + arguments
          } else {
            executable = (try? self.resolve(shell, directory: directory, path: environment["PATH"])) ?? "/bin/zsh"
            argv = ["-" + URL(fileURLWithPath: executable).lastPathComponent]
          }

          try self.spawn(
            executable: executable,
            arguments: argv,
            environment: exportedEnvironment,
            directory: directory,
            columns: columns,
            rows: rows
          )
        } catch {
          self.emit(.output(Data("SlothyTerminal: \(error.localizedDescription)\r\n".utf8)))
          self.finish()
        }
      }
    }

    func write(_ data: Data) {
      queue.async {
        guard self.master >= 0, !data.isEmpty else {
          return
        }

        self.pendingInput.append(data)
        self.flushInput()
      }
    }

    func resize(columns: UInt16, rows: UInt16, pixelWidth: UInt16, pixelHeight: UInt16) {
      queue.async {
        guard self.master >= 0 else {
          return
        }

        _ = slothy_pty_resize(self.master, max(1, columns), max(1, rows), pixelWidth, pixelHeight)
      }
    }

    func stop() {
      queue.async { [self] in
        guard !self.stopped else {
          return
        }

        self.stopped = true
        self.closeMaster()
        let child = self.child
        guard child > 0 else {
          return
        }

        self.signalProcess(child, with: SIGHUP)
        self.queue.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
          guard let self, self.child == child else {
            return
          }

          self.signalProcess(child, with: SIGKILL)
        }
      }
    }

    private func resolve(_ command: String, directory: String?, path: String?) throws -> String {
      let base = URL(fileURLWithPath: directory ?? FileManager.default.currentDirectoryPath, isDirectory: true)
      let candidates: [URL]
      if command.contains("/") {
        candidates = [URL(fileURLWithPath: command, relativeTo: base)]
      } else {
        candidates = (path ?? "/usr/bin:/bin").split(separator: ":", omittingEmptySubsequences: false).map { entry in
          let location = entry.isEmpty ? base : URL(fileURLWithPath: String(entry), isDirectory: true, relativeTo: base)
          return location.appendingPathComponent(command)
        }
      }

      guard let result = candidates.first(where: { candidate in
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory) &&
          !isDirectory.boolValue && FileManager.default.isExecutableFile(atPath: candidate.path)
      }) else {
        throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "Command not found: \(command)"])
      }

      return result.path
    }

    private func spawn(
      executable: String,
      arguments: [String],
      environment: [String],
      directory: String?,
      columns: UInt16,
      rows: UInt16
    ) throws {
      var descriptor: Int32 = -1
      var pid: pid_t = 0
      let result = try withCStringArray(arguments) { argv in
        try withCStringArray(environment) { envp in
          if let directory {
            return slothy_pty_start(executable, argv, envp, directory, max(1, columns), max(1, rows), &descriptor, &pid)
          }
          return slothy_pty_start(executable, argv, envp, nil, max(1, columns), max(1, rows), &descriptor, &pid)
        }
      }
      guard result == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO)
      }

      master = descriptor
      child = pid
      let reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
      reader.setEventHandler { [weak self] in self?.readOutput() }
      reader.setCancelHandler { [descriptor] in _ = Darwin.close(descriptor) }
      self.reader = reader
      reader.resume()

      let process = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
      // The source owns the transport until the child can be reaped, even after a tab closes.
      process.setEventHandler { self.reapChild() }
      self.process = process
      process.resume()
    }

    private func readOutput() {
      guard let reader, !readerSuspended else {
        return
      }

      var buffer = [UInt8](repeating: 0, count: 64 * 1024)
      var count: Int
      repeat {
        count = buffer.withUnsafeMutableBytes { Darwin.read(master, $0.baseAddress, $0.count) }
      } while count < 0 && errno == EINTR

      if count > 0 {
        let data = Data(buffer.prefix(count))
        // Limit queued output to one batch until the main actor consumes it.
        readerSuspended = true
        reader.suspend()
        DispatchQueue.main.async {
          self.onEvent(.output(data))
          self.queue.async { self.resumeReader() }
        }
        return
      }

      if count == 0 || errno != EAGAIN || child == 0 {
        closeMaster()
        finish()
      }
    }

    private func resumeReader() {
      guard let reader, readerSuspended else {
        return
      }

      readerSuspended = false
      reader.resume()
      if child == 0 {
        readOutput()
      }
    }

    private func flushInput() {
      guard master >= 0, !pendingInput.isEmpty else {
        return
      }

      var written = 0
      var wouldBlock = false
      pendingInput.withUnsafeBytes { input in
        while written < input.count {
          let count = Darwin.write(master, input.baseAddress?.advanced(by: written), input.count - written)
          if count > 0 {
            written += count
          } else if count < 0 && errno == EINTR {
            continue
          } else {
            wouldBlock = count < 0 && errno == EAGAIN
            break
          }
        }
      }
      pendingInput.removeFirst(written)
      if !pendingInput.isEmpty && wouldBlock {
        if writer == nil {
          let writer = DispatchSource.makeWriteSource(fileDescriptor: master, queue: queue)
          writer.setEventHandler { [weak self] in self?.flushInput() }
          self.writer = writer
          writer.resume()
        }
      } else {
        pendingInput.removeAll(keepingCapacity: true)
        writer?.cancel()
        writer = nil
      }
    }

    private func reapChild() {
      process?.cancel()
      process = nil
      while waitpid(child, nil, 0) < 0 && errno == EINTR {}
      child = 0
      readOutput()
      finish()
    }

    private func closeMaster() {
      writer?.cancel()
      writer = nil
      pendingInput.removeAll()
      if readerSuspended {
        readerSuspended = false
        reader?.resume()
      }
      reader?.cancel()
      reader = nil
      master = -1
    }

    private func finish() {
      guard !stopped, child == 0, master < 0 else {
        return
      }

      stopped = true
      emit(.exit)
    }

    private func signalProcess(_ pid: pid_t, with signal: Int32) {
      if kill(-pid, signal) < 0 && errno == ESRCH {
        _ = kill(pid, signal)
      }
    }

    private func emit(_ event: Event) {
      DispatchQueue.main.async { self.onEvent(event) }
    }

    private func withCStringArray<T>(
      _ strings: [String],
      perform: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws -> T
    ) throws -> T {
      var pointers: [UnsafeMutablePointer<CChar>?] = []
      pointers.reserveCapacity(strings.count + 1)
      defer {
        pointers.forEach { free($0) }
      }

      for string in strings {
        guard let pointer = strdup(string) else {
          throw POSIXError(.ENOMEM)
        }

        pointers.append(pointer)
      }
      pointers.append(nil)
      return try pointers.withUnsafeMutableBufferPointer { buffer in
        guard let baseAddress = buffer.baseAddress else {
          throw POSIXError(.ENOMEM)
        }

        return try perform(baseAddress)
      }
    }
  }
}
