import Foundation

enum TerminalShellIntegration {
  private static let originalZdotdir = "SLOTHY_TERMINAL_ORIGINAL_ZDOTDIR"

  private static let startupDirectory = Task<URL?, Never>.detached(priority: .utility) {
    let manager = FileManager.default
    let directory = manager.temporaryDirectory.appendingPathComponent(
      "slothy-terminal-zsh-\(UUID().uuidString)", isDirectory: true
    )
    do {
      try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    } catch {
      return nil
    }

    do {
      try zshEnvironment.write(to: directory.appendingPathComponent(".zshenv"), atomically: true, encoding: .utf8)
      return directory
    } catch {
      try? manager.removeItem(at: directory)
      return nil
    }
  }

  static func environmentForLaunch(_ environment: [String: String], command: String?) async -> [String: String] {
    let shell = environment["SHELL"] ?? "/bin/zsh"
    guard command == nil,
          URL(fileURLWithPath: shell).lastPathComponent == "zsh",
          let directory = await startupDirectory.value
    else {
      return environment
    }

    var result = environment
    result[originalZdotdir] = environment["ZDOTDIR"]
    result["ZDOTDIR"] = directory.path
    return result
  }

  private static let zshEnvironment = #"""
    if (( ${+SLOTHY_TERMINAL_ORIGINAL_ZDOTDIR} )); then
      export ZDOTDIR=$SLOTHY_TERMINAL_ORIGINAL_ZDOTDIR
    else
      unset ZDOTDIR
    fi
    unset SLOTHY_TERMINAL_ORIGINAL_ZDOTDIR

    if [[ -o interactive ]]; then
      _slothy_report_cwd() {
        emulate -L zsh
        setopt no_multibyte
        if [[ $ZSH_SUBSHELL != 0 || $PWD == ${_slothy_reported_cwd-} ]]; then
          return 0
        fi
        typeset -g _slothy_reported_cwd=$PWD
        local encoded= character escaped
        local -i i
        for (( i = 1; i <= ${#PWD}; ++i )); do
          character=$PWD[i]
          case $character in
            ([A-Za-z0-9./_~-]) encoded+=$character ;;
            (*) builtin printf -v escaped '%%%02X' "'$character"; encoded+=$escaped ;;
          esac
        done
        builtin printf '\e]7;file://localhost%s\a' "$encoded"
      }

      _slothy_preexec() {
        typeset -g _slothy_command_started=1
        builtin printf '\e]133;C\a'
      }

      _slothy_precmd() {
        local -i last_status=$?
        if [[ ${_slothy_command_started-} == 1 ]]; then
          builtin printf '\e]133;D;%d\a' "$last_status"
          unset _slothy_command_started
        fi
        _slothy_report_cwd
        builtin printf '\e]133;A\a'
      }

      autoload -Uz add-zsh-hook
      add-zsh-hook chpwd _slothy_report_cwd
      add-zsh-hook precmd _slothy_precmd
      add-zsh-hook preexec _slothy_preexec
    fi

    # Let zsh load later startup files through the restored ZDOTDIR.
    if [[ -r ${ZDOTDIR-$HOME}/.zshenv ]]; then
      builtin source -- "${ZDOTDIR-$HOME}/.zshenv"
    fi
    """#
}
