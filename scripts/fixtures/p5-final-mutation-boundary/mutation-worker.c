#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/limits.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/random.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

/* A2/P5 bounded mutation worker. The only operation is an atomic regular-file
 * replacement beneath one already-opened grant root. It has no shell or
 * subprocess capability. landlock-run confines the whole process separately. */

static int cleanup_directory = -1;
static char cleanup_name[80];
static volatile sig_atomic_t cleanup_required = 0;

static void die(const char *code, const char *format, ...) {
  va_list args;
  fprintf(stderr, "P5_%s: ", code);
  va_start(args, format);
  vfprintf(stderr, format, args);
  va_end(args);
  fputc('\n', stderr);
  if (cleanup_required && cleanup_directory >= 0)
    (void)unlinkat(cleanup_directory, cleanup_name, 0);
  exit(1);
}

static void terminate_handler(int signal_number) {
  if (cleanup_required && cleanup_directory >= 0)
    (void)unlinkat(cleanup_directory, cleanup_name, 0);
  _exit(128 + signal_number);
}

static void check_component(const char *value) {
  if (!value[0] || strcmp(value, ".") == 0 || strcmp(value, "..") == 0 ||
      strchr(value, '/')) {
    die("PATH", "invalid relative path component");
  }
}

static int open_child_directory(int parent, const char *name, dev_t root_dev) {
  int fd;
  struct stat metadata;
  check_component(name);
  fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
  if (fd < 0 && errno == ENOENT) {
    if (mkdirat(parent, name, 0700) < 0 && errno != EEXIST)
      die("MKDIR", "mkdirat failed: %s", strerror(errno));
    fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
  }
  if (fd < 0) die("PATH", "cannot open directory component: %s", strerror(errno));
  if (fstat(fd, &metadata) < 0) die("STAT", "cannot inspect directory: %s", strerror(errno));
  if (!S_ISDIR(metadata.st_mode) || metadata.st_dev != root_dev)
    die("MOUNT", "directory crosses the granted filesystem");
  return fd;
}

static void write_all(int fd, const unsigned char *buffer, size_t length) {
  while (length > 0) {
    ssize_t written = write(fd, buffer, length);
    if (written < 0) {
      if (errno == EINTR) continue;
      die("WRITE", "write failed: %s", strerror(errno));
    }
    buffer += (size_t)written;
    length -= (size_t)written;
  }
}

static void copy_stdin(int fd) {
  unsigned char buffer[65536];
  for (;;) {
    ssize_t count = read(STDIN_FILENO, buffer, sizeof(buffer));
    if (count == 0) return;
    if (count < 0) {
      if (errno == EINTR) continue;
      die("READ", "stdin read failed: %s", strerror(errno));
    }
    write_all(fd, buffer, (size_t)count);
  }
}

int main(int argc, char **argv) {
  int root_fd = -1, directory_fd = -1, temp_fd = -1;
  struct stat root_metadata, target_metadata;
  char relative[PATH_MAX], *save = NULL, *component = NULL, *next = NULL;
  char temporary[80];
  unsigned char nonce[16];
  mode_t mode = 0600;
  bool target_exists = false;

  if (argc != 3 || strcmp(argv[1], "atomic-write") != 0)
    die("PROTOCOL", "usage: mutation-worker atomic-write <relative-path>");
  if (!argv[2][0] || argv[2][0] == '/' || argv[2][strlen(argv[2]) - 1] == '/' ||
      strstr(argv[2], "//") != NULL || strlen(argv[2]) >= sizeof(relative))
    die("PATH", "target must be a bounded relative path");
  strcpy(relative, argv[2]);
  {
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_handler = terminate_handler;
    sigemptyset(&action.sa_mask);
    if (sigaction(SIGTERM, &action, NULL) < 0 ||
        sigaction(SIGINT, &action, NULL) < 0 ||
        sigaction(SIGHUP, &action, NULL) < 0)
      die("SIGNAL", "cannot install termination handlers: %s", strerror(errno));
  }

  root_fd = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
  if (root_fd < 0) die("ROOT", "cannot open grant root: %s", strerror(errno));
  if (fstat(root_fd, &root_metadata) < 0 || !S_ISDIR(root_metadata.st_mode))
    die("ROOT", "grant root is not a directory");
  directory_fd = dup(root_fd);
  if (directory_fd < 0) die("ROOT", "cannot duplicate grant root");

  component = strtok_r(relative, "/", &save);
  if (!component) die("PATH", "empty target");
  for (;;) {
    next = strtok_r(NULL, "/", &save);
    check_component(component);
    if (!next) break;
    int child = open_child_directory(directory_fd, component, root_metadata.st_dev);
    close(directory_fd);
    directory_fd = child;
    component = next;
  }

  if (fstatat(directory_fd, component, &target_metadata, AT_SYMLINK_NOFOLLOW) == 0) {
    target_exists = true;
    if (!S_ISREG(target_metadata.st_mode)) die("TYPE", "target is not a regular file");
    if (target_metadata.st_nlink != 1) die("LINKS", "target must have exactly one hard link");
    if (target_metadata.st_dev != root_metadata.st_dev) die("MOUNT", "target crosses the granted filesystem");
    mode = target_metadata.st_mode & 07777;
  } else if (errno != ENOENT) {
    die("STAT", "cannot inspect target: %s", strerror(errno));
  }

  if (getrandom(nonce, sizeof(nonce), 0) != (ssize_t)sizeof(nonce))
    die("RANDOM", "getrandom failed: %s", strerror(errno));
  snprintf(temporary, sizeof(temporary), ".p5-%ld-%02x%02x%02x%02x%02x%02x%02x%02x",
           (long)getpid(), nonce[0], nonce[1], nonce[2], nonce[3],
           nonce[4], nonce[5], nonce[6], nonce[7]);
  {
    sigset_t blocked, previous;
    int open_error;
    sigemptyset(&blocked);
    sigaddset(&blocked, SIGTERM);
    sigaddset(&blocked, SIGINT);
    sigaddset(&blocked, SIGHUP);
    if (sigprocmask(SIG_BLOCK, &blocked, &previous) < 0)
      die("SIGNAL", "cannot block termination signals: %s", strerror(errno));
    temp_fd = openat(directory_fd, temporary,
                     O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
    open_error = errno;
    if (temp_fd >= 0) {
      cleanup_directory = directory_fd;
      strcpy(cleanup_name, temporary);
      cleanup_required = 1;
    }
    if (sigprocmask(SIG_SETMASK, &previous, NULL) < 0)
      die("SIGNAL", "cannot restore termination signals: %s", strerror(errno));
    if (temp_fd < 0) die("TEMP", "cannot create temporary file: %s", strerror(open_error));
  }

  copy_stdin(temp_fd);
  if (fchmod(temp_fd, target_exists ? mode : 0600) < 0)
    die("MODE", "fchmod failed: %s", strerror(errno));
  if (fsync(temp_fd) < 0) die("FSYNC", "file fsync failed: %s", strerror(errno));
  if (close(temp_fd) < 0) die("CLOSE", "file close failed: %s", strerror(errno));
  temp_fd = -1;
  {
    struct stat final_metadata;
    int result = fstatat(directory_fd, component, &final_metadata, AT_SYMLINK_NOFOLLOW);
    if (target_exists) {
      if (result < 0 || !S_ISREG(final_metadata.st_mode) || final_metadata.st_nlink != 1 ||
          final_metadata.st_dev != target_metadata.st_dev || final_metadata.st_ino != target_metadata.st_ino ||
          final_metadata.st_size != target_metadata.st_size ||
          final_metadata.st_ctim.tv_sec != target_metadata.st_ctim.tv_sec ||
          final_metadata.st_ctim.tv_nsec != target_metadata.st_ctim.tv_nsec)
        die("FINAL_RECHECK", "target changed during replacement");
    } else if (result == 0 || errno != ENOENT) {
      die("FINAL_RECHECK", "missing target appeared during replacement");
    }
  }
  {
    sigset_t blocked, previous;
    struct sigaction ignored;
    int fsync_error;
    sigemptyset(&blocked);
    sigaddset(&blocked, SIGTERM);
    sigaddset(&blocked, SIGINT);
    sigaddset(&blocked, SIGHUP);
    if (sigprocmask(SIG_BLOCK, &blocked, &previous) < 0)
      die("SIGNAL", "cannot block commit signals: %s", strerror(errno));
    if (getenv("P5_WORKER_TEST_PAUSE_COMMIT") != NULL) {
      static const char marker[] = "P5_TEST_COMMIT_WINDOW\n";
      (void)write(STDERR_FILENO, marker, sizeof(marker) - 1);
      const struct timespec pause = { .tv_sec = 1, .tv_nsec = 0 };
      (void)nanosleep(&pause, NULL);
    }
    if (renameat(directory_fd, temporary, directory_fd, component) < 0) {
      int rename_error = errno;
      (void)unlinkat(directory_fd, temporary, 0);
      cleanup_required = 0;
      (void)sigprocmask(SIG_SETMASK, &previous, NULL);
      die("RENAME", "atomic replacement failed: %s", strerror(rename_error));
    }
    fsync_error = fsync(directory_fd) < 0 ? errno : 0;
    cleanup_required = 0;
    memset(&ignored, 0, sizeof(ignored));
    ignored.sa_handler = SIG_IGN;
    sigemptyset(&ignored.sa_mask);
    if (sigaction(SIGTERM, &ignored, NULL) < 0 ||
        sigaction(SIGINT, &ignored, NULL) < 0 ||
        sigaction(SIGHUP, &ignored, NULL) < 0)
      _exit(0);
    if (sigprocmask(SIG_SETMASK, &previous, NULL) < 0) _exit(0);
    if (fsync_error != 0)
      fprintf(stderr, "P5_COMMITTED_DURABILITY_UNKNOWN: %s\n", strerror(fsync_error));
  }

  close(directory_fd);
  close(root_fd);
  return 0;
}
