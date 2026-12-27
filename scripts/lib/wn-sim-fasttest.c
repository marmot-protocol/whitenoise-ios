/*
 * Simulator-only DYLD interposer for local unit tests (`scripts/test.sh`).
 *
 * SQLCipher defaults to `cipher_memory_security = ON`, issuing ~94M `mlock()`
 * and ~94M `munlock()` calls per full test run on disposable temporary
 * databases. On macOS XNU, `mlock`/`munlock` serialize on the global kernel VM
 * map lock, stalling multi-core test runs from ~76–82s to 309s+ (and blocking
 * multi-simulator scaling).
 *
 * Interposes only the two fixed-signature memory-locking calls (`mlock` and
 * `munlock`); file-descriptor and fsync syscalls are left untouched. Never
 * compiled into the app bundle or shipped; injected only into local iOS
 * Simulator test hosts via `.xctestrun` `DYLD_INSERT_LIBRARIES`.
 */
#include <stddef.h>
#include <sys/mman.h>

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

__attribute__((used, section("__DATA,__interpose")))
static const struct {
    const void *replacement;
    const void *original;
} wn_fasttest_interposers[] = {
    { (const void *)wn_noop_mlock,   (const void *)mlock },
    { (const void *)wn_noop_munlock, (const void *)munlock },
};
