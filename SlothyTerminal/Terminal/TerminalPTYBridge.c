#include "TerminalPTYBridge.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <unistd.h>
#include <util.h>

static void reset_child_signals(void) {
  const int signals[] = { SIGHUP, SIGINT, SIGQUIT, SIGPIPE, SIGTERM, SIGCHLD,
                          SIGTSTP, SIGTTIN, SIGTTOU, SIGWINCH };
  struct sigaction action = { .sa_handler = SIG_DFL };
  sigemptyset(&action.sa_mask);
  for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); ++i) {
    sigaction(signals[i], &action, NULL);
  }

  sigset_t mask;
  sigemptyset(&mask);
  sigprocmask(SIG_SETMASK, &mask, NULL);
}

int slothy_pty_start(const char *path, char *const argv[], char *const envp[],
                     const char *directory, uint16_t columns, uint16_t rows,
                     int *master, pid_t *child) {
  struct winsize size = { .ws_row = rows, .ws_col = columns };
  int fd = -1;
  pid_t pid = forkpty(&fd, NULL, NULL, &size);
  if (pid < 0) {
    return errno;
  }

  if (pid == 0) {
    // Only async-signal-safe calls are safe in a child of the multithreaded app.
    reset_child_signals();
    if (directory != NULL && chdir(directory) < 0) {
      const char message[] = "SlothyTerminal: cannot open working directory\r\n";
      write(STDERR_FILENO, message, sizeof(message) - 1);
      _exit(126);
    }

    execve(path, argv, envp);
    int error = errno;
    const char message[] = "SlothyTerminal: cannot execute terminal command\r\n";
    write(STDERR_FILENO, message, sizeof(message) - 1);
    _exit(error == ENOENT ? 127 : 126);
  }

  int flags = fcntl(fd, F_GETFL);
  if (flags < 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 ||
      fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
    int error = errno;
    close(fd);
    kill(pid, SIGKILL);
    while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
    return error;
  }

  *master = fd;
  *child = pid;
  return 0;
}

int slothy_pty_resize(int master, uint16_t columns, uint16_t rows,
                      uint16_t pixel_width, uint16_t pixel_height) {
  struct winsize size = {
    .ws_row = rows,
    .ws_col = columns,
    .ws_xpixel = pixel_width,
    .ws_ypixel = pixel_height,
  };
  return ioctl(master, TIOCSWINSZ, &size);
}
