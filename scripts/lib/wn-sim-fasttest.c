/*
 * Simulator-only DYLD interposer for local unit tests (`scripts/test.sh`).
 *
 * SQLCipher defaults to `cipher_memory_security = ON`, issuing ~94M `mlock()`
 * and ~94M `munlock()` calls plus ~25K `F_FULLFSYNC` barriers per full test
 * run on disposable temp databases. On macOS XNU, `mlock`/`munlock` serialize
 * on the global kernel VM map lock, stalling multi-core test runs from ~82s to
 * 309s+ (and blocking multi-simulator scaling).
 *
 * Never compiled into the app bundle or shipped; injected only into local iOS
 * Simulator test hosts via `.xctestrun` `DYLD_INSERT_LIBRARIES`.
 */
#include <fcntl.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/mman.h>
#include <unistd.h>

static int wn_noop_mlock(const void *addr, size_t len) {
    (void)addr;
    (void)len;
    return 0;
}

static int wn_noop_munlock(const void *addr, size_t len) {
    (void)addr;
    (void)len;
    return 0;
}

static int wn_noop_fsync(int fd) {
    (void)fd;
    return 0;
}

static int wn_fast_fcntl(int fd, int cmd, ...) {
    if (cmd == F_FULLFSYNC || cmd == F_BARRIERFSYNC) {
        return 0;
    }
    switch (cmd) {
        case F_GETFD:
        case F_GETFL:
        case F_GETOWN:
            return fcntl(fd, cmd);
        default: {
            va_list ap;
            va_start(ap, cmd);
            intptr_t arg = va_arg(ap, intptr_t);
            va_end(ap);
            return fcntl(fd, cmd, arg);
        }
    }
}

__attribute__((used, section("__DATA,__interpose")))
static const struct {
    const void *replacement;
    const void *original;
} wn_fasttest_interposers[] = {
    { (const void *)wn_noop_mlock,   (const void *)mlock },
    { (const void *)wn_noop_munlock, (const void *)munlock },
    { (const void *)wn_noop_fsync,   (const void *)fsync },
    { (const void *)wn_fast_fcntl,   (const void *)fcntl },
};
