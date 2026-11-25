/* Load-test NFS delay shim (LD_PRELOAD). Delays open/stat/opendir on paths under LT_SHIM_PREFIX by the
 * number of ms in the control file LT_SHIM_CTL (re-read at most every 200 ms). Test-only. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>
#include <dirent.h>

static __thread int busy = 0;
static long cached_ms = 0;
static long cached_at = -1000000;

static long now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}

static long delay_ms_now(void) {
  long t = now_ms();
  if (t - cached_at < 200) return cached_ms;
  cached_at = t;
  cached_ms = 0;
  const char *ctl = getenv("LT_SHIM_CTL");
  if (!ctl) return 0;
  busy++;
  FILE *f = fopen(ctl, "r");
  if (f) {
    long v = 0;
    if (fscanf(f, "%ld", &v) == 1) cached_ms = v;
    fclose(f);
  }
  busy--;
  return cached_ms;
}

static void maybe_delay(const char *path) {
  if (busy || !path) return;
  const char *pfx = getenv("LT_SHIM_PREFIX");
  if (!pfx || !*pfx) return;
  if (strncmp(path, pfx, strlen(pfx)) != 0) return;
  long d = delay_ms_now();
  if (d <= 0) return;
  struct timespec ts = { d / 1000, (d % 1000) * 1000000L };
  nanosleep(&ts, NULL);
}

#define REAL(name) static __typeof__(&name) real_##name = NULL; if (!real_##name) real_##name = (__typeof__(&name))dlsym(RTLD_NEXT, #name)

int open(const char *path, int flags, ...) {
  REAL(open);
  maybe_delay(path);
  mode_t mode = 0;
  if (flags & O_CREAT) { va_list ap; va_start(ap, flags); mode = va_arg(ap, int); va_end(ap); }
  return real_open(path, flags, mode);
}
int open64(const char *path, int flags, ...) {
  REAL(open64);
  maybe_delay(path);
  mode_t mode = 0;
  if (flags & O_CREAT) { va_list ap; va_start(ap, flags); mode = va_arg(ap, int); va_end(ap); }
  return real_open64(path, flags, mode);
}
int openat(int dirfd, const char *path, int flags, ...) {
  REAL(openat);
  if (path && path[0] == '/') maybe_delay(path);
  mode_t mode = 0;
  if (flags & O_CREAT) { va_list ap; va_start(ap, flags); mode = va_arg(ap, int); va_end(ap); }
  return real_openat(dirfd, path, flags, mode);
}
int stat(const char *path, struct stat *sb) {
  REAL(stat);
  maybe_delay(path);
  return real_stat(path, sb);
}
int lstat(const char *path, struct stat *sb) {
  REAL(lstat);
  maybe_delay(path);
  return real_lstat(path, sb);
}
int fstatat(int dirfd, const char *path, struct stat *sb, int flags) {
  REAL(fstatat);
  if (path && path[0] == '/') maybe_delay(path);
  return real_fstatat(dirfd, path, sb, flags);
}
DIR *opendir(const char *path) {
  REAL(opendir);
  maybe_delay(path);
  return real_opendir(path);
}

int statx(int dirfd, const char *path, int flags, unsigned int mask, struct statx *buf) {
  REAL(statx);
  if (path && path[0] == '/') maybe_delay(path);
  return real_statx(dirfd, path, flags, mask, buf);
}
