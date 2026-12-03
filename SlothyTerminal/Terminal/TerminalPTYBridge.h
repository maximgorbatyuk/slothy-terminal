#ifndef TERMINAL_PTY_BRIDGE_H
#define TERMINAL_PTY_BRIDGE_H

#include <stdint.h>
#include <sys/types.h>

int slothy_pty_start(const char *path, char *const argv[], char *const envp[],
                     const char *directory, uint16_t columns, uint16_t rows,
                     int *master, pid_t *child);

int slothy_pty_resize(int master, uint16_t columns, uint16_t rows,
                      uint16_t pixel_width, uint16_t pixel_height);

#endif
