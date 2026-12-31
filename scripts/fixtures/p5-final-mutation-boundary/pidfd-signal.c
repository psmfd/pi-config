#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <unistd.h>

/* Narrow P5 escalation helper. Open a stable pidfd first, then verify the
 * expected /proc start-time identity before signaling that descriptor. */

static int read_start_time(pid_t pid, char *output, size_t output_size) {
  char path[64], buffer[4096], *suffix, *token, *save = NULL;
  ssize_t count;
  int fd, field = 3;
  snprintf(path, sizeof(path), "/proc/%ld/stat", (long)pid);
  fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
  if (fd < 0) return -1;
  count = read(fd, buffer, sizeof(buffer) - 1);
  close(fd);
  if (count <= 0) return -1;
  buffer[count] = '\0';
  suffix = strrchr(buffer, ')');
  if (suffix == NULL || suffix[1] != ' ') return -1;
  token = strtok_r(suffix + 2, " ", &save);
  while (token != NULL) {
    if (field == 22) {
      if (strlen(token) + 1 > output_size) return -1;
      strcpy(output, token);
      return 0;
    }
    field += 1;
    token = strtok_r(NULL, " ", &save);
  }
  return -1;
}

int main(int argc, char **argv) {
  char *end = NULL, actual[64];
  long raw_pid, raw_signal;
  int pidfd;
  if (argc != 4) return 2;
  errno = 0;
  raw_pid = strtol(argv[1], &end, 10);
  if (errno != 0 || end == argv[1] || *end != '\0' || raw_pid <= 1) return 2;
  errno = 0;
  raw_signal = strtol(argv[3], &end, 10);
  if (errno != 0 || end == argv[3] || *end != '\0' || (raw_signal != SIGTERM && raw_signal != SIGKILL)) return 2;
  pidfd = (int)syscall(SYS_pidfd_open, (pid_t)raw_pid, 0U);
  if (pidfd < 0) return errno == ESRCH ? 0 : 1;
  if (read_start_time((pid_t)raw_pid, actual, sizeof(actual)) < 0 || strcmp(actual, argv[2]) != 0) {
    close(pidfd);
    return 3;
  }
  if (syscall(SYS_pidfd_send_signal, pidfd, (int)raw_signal, NULL, 0U) < 0 && errno != ESRCH) {
    close(pidfd);
    return 1;
  }
  close(pidfd);
  return 0;
}
