// Loaded into a test process (DYLD_INSERT_LIBRARIES) to see every change it asks the disk for,
// whether it comes from SQLite or from our own code. Test only; never part of the program.
//   POWER_DIR  the one directory to watch
//   POWER_LOG  append each operation here, in order
//   POWER_FAST skip real syncing (for checking many throwaway copies)
// Anything that could change a file without being recorded is logged as 'X', which fails the test.
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/param.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <unistd.h>

#define HOOK(f) __attribute__((used, section("__DATA,__interpose"))) \
  static struct { const void *a, *b; } hook_##f = {(const void *)my_##f, (const void *)f};

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static const char *dir;
static int out = -1, fast;

__attribute__((constructor)) static void start(void) {
  dir = getenv("POWER_DIR");
  fast = getenv("POWER_FAST") != NULL;
  const char *log = getenv("POWER_LOG");
  if (dir && log) out = open(log, O_WRONLY | O_CREAT | O_APPEND, 0600);
}

static void all(const void *p, size_t n) {
  for (const char *b = p; n;) {
    ssize_t w = write(out, b, n);
    if (w <= 0) abort();
    b += w, n -= (size_t)w;
  }
}

static void rec(char op, uint64_t a, uint64_t b, const char *name, const void *data, uint32_t n) {
  uint32_t m = (uint32_t)strlen(name);
  all(&op, 1), all(&a, 8), all(&b, 8), all(&m, 4), all(name, m), all(&n, 4), all(data, n);
}

// The name inside the watched directory ("" for the directory itself), or NULL.
static const char *inside(const char *p) {
  size_t n = out < 0 ? 0 : strlen(dir);
  if (!n || strncmp(p, dir, n)) return NULL;
  return p[n] == '/' ? p + n + 1 : p[n] ? NULL : "";
}

static __thread char path[MAXPATHLEN];
static const char *name_of(int fd) {
  int e = errno;
  const char *r = out >= 0 && fcntl(fd, F_GETPATH, path) == 0 ? inside(path) : NULL;
  errno = e;
  return r;
}
static uint64_t ino(int fd) {
  struct stat s;
  if (fstat(fd, &s)) abort();
  return s.st_ino;
}
// Recording needs one order for everything; merely skipping syncs does not.
#define BEGIN if (out >= 0) pthread_mutex_lock(&lock)
#define END if (out >= 0) pthread_mutex_unlock(&lock)

static int my_open(const char *p, int flags, ...) {
  int mode = 0;
  if (flags & O_CREAT) { va_list v; va_start(v, flags); mode = va_arg(v, int); va_end(v); }
  BEGIN;
  struct stat s;
  int existed = lstat(p, &s) == 0;
  int fd = open(p, flags, mode), e = errno;
  const char *n = inside(p);
  if (fd >= 0 && n && *n) {
    if (!existed) rec('C', ino(fd), 0, n, "", 0);
    else if (flags & O_TRUNC) rec('T', ino(fd), 0, n, "", 0);
  }
  END;
  errno = e;
  return fd;
}

static void wrote(int fd, const void *b, ssize_t n, off_t at) {
  const char *name;
  if (n > 0 && (name = name_of(fd))) rec('W', ino(fd), (uint64_t)at, name, b, (uint32_t)n);
}
static ssize_t my_write(int fd, const void *b, size_t n) {
  BEGIN;
  int track = out >= 0 && name_of(fd) != NULL;
  ssize_t r = write(fd, b, n);
  int e = errno;
  if (track) wrote(fd, b, r, lseek(fd, 0, SEEK_CUR) - r);
  else if (out >= 0 && fd == 2 && n > 2 && !memcmp(b, "@@", 2)) rec('M', 0, 0, "", b, (uint32_t)n);
  END;
  errno = e;
  return r;
}
static ssize_t my_writev(int fd, const struct iovec *v, int c) {
  if (out >= 0 && name_of(fd)) { BEGIN; rec('X', 0, 0, "writev", "", 0); END; }
  return writev(fd, v, c);
}
static ssize_t my_pwrite(int fd, const void *b, size_t n, off_t at) {
  BEGIN;
  ssize_t r = pwrite(fd, b, n, at);
  int e = errno;
  wrote(fd, b, r, at);
  END;
  errno = e;
  return r;
}
static int my_ftruncate(int fd, off_t n) {
  BEGIN;
  int r = ftruncate(fd, n), e = errno;
  const char *name;
  if (!r && (name = name_of(fd))) rec('T', ino(fd), (uint64_t)n, name, "", 0);
  END;
  errno = e;
  return r;
}
static void synced(char op, int fd) {
  const char *name = name_of(fd);
  if (name) rec(op, ino(fd), !*name, name, "", 0);
}
static int my_fsync(int fd) {
  BEGIN;
  int r = fast ? 0 : fsync(fd), e = errno;
  if (!r) synced('S', fd);
  END;
  errno = e;
  return r;
}
static int my_fcntl(int fd, int cmd, ...) {
  va_list v; va_start(v, cmd);
  void *arg = va_arg(v, void *);
  va_end(v);
  if (cmd != F_FULLFSYNC && cmd != F_BARRIERFSYNC) return fcntl(fd, cmd, arg);
  BEGIN;
  int r = fast ? 0 : fcntl(fd, cmd, arg), e = errno;
  if (!r) synced(cmd == F_FULLFSYNC ? 'F' : 'X', fd);
  END;
  errno = e;
  return r;
}
static int my_rename(const char *a, const char *b) {
  BEGIN;
  int r = rename(a, b), e = errno;
  const char *x = inside(a), *y = inside(b);
  if (!r && x && y) rec('R', 0, 0, x, y, (uint32_t)strlen(y));
  else if (!r && (x || y)) rec('X', 0, 0, "rename across directories", "", 0);
  END;
  errno = e;
  return r;
}
static int my_unlink(const char *a) {
  BEGIN;
  int r = unlink(a), e = errno;
  const char *x = inside(a);
  if (!r && x) rec('U', 0, 0, x, "", 0);
  END;
  errno = e;
  return r;
}
static int my_linkat(int f, const char *a, int g, const char *b, int flags) {
  BEGIN;
  int r = linkat(f, a, g, b, flags), e = errno;
  const char *x = inside(a), *y = inside(b);
  if (!r && x && y) rec('L', 0, 0, x, y, (uint32_t)strlen(y));
  else if (!r && (x || y)) rec('X', 0, 0, "link across directories", "", 0);
  END;
  errno = e;
  return r;
}
static void *my_mmap(void *at, size_t n, int prot, int flags, int fd, off_t off) {
  if (fd >= 0 && (flags & MAP_SHARED) && (prot & PROT_WRITE) && out >= 0 && name_of(fd)) {
    BEGIN; rec('X', 0, 0, "shared writable mapping", "", 0); END;
  }
  return mmap(at, n, prot, flags, fd, off);
}

HOOK(open) HOOK(write) HOOK(writev) HOOK(pwrite) HOOK(ftruncate) HOOK(fsync) HOOK(fcntl)
HOOK(rename) HOOK(unlink) HOOK(linkat) HOOK(mmap)
