/*
 * Luros Android Runtime Shim (libwx_jit.dylib)
 *
 * MIT License — Copyright (c) 2026 Luros contributors.
 *
 * Loaded via DYLD_INSERT_LIBRARIES into on-device Android build tools
 * (OpenJDK 17, Gradle, CMake, Ninja) so standard macOS/iOS toolchains run
 * cleanly on iOS 16+ (roothide and rootless) without kernel hacks:
 *
 * 1. W^X JIT transition (mmap / mprotect / sigaction):
 *    Under `dynamic-codesigning`, iOS forbids simultaneous RWX pages and
 *    rejects MAP_JIT without a debugger. We map JIT regions as RW and toggle
 *    individual pages between RW and RX on demand via SIGBUS/SIGSEGV, matching
 *    OpenJDK's iOS W^X model.
 * 2. sendfile(2) fallback:
 *    iOS XNU removes syscall 337 (sendfile -> SIGSYS). Java NIO's
 *    FileChannelImpl.transferTo0 calls sendfile when packaging APKs (zipflinger)
 *    and falls back to standard read/write when sendfile sets *len = 0 and
 *    fails with ENOTSOCK (macOS's normal behavior for non-socket targets).
 * 3. posix_spawn("/bin/sh") redirection:
 *    Tools such as Ninja hardcode "/bin/sh", which does not exist at the root
 *    filesystem on roothide or rootless iOS. When "/bin/sh" is absent, redirect
 *    to the caller-provided LUROS_SH environment variable (no hardcoded prefix).
 */

#include <errno.h>
#include <libkern/OSCacheControl.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/ucontext.h>
#include <unistd.h>

#define LUROS_WX_MAX_REGIONS 64

typedef struct {
    uintptr_t start;
    uintptr_t end;
} LurosWXRegion;

static LurosWXRegion g_regions[LUROS_WX_MAX_REGIONS];
static volatile int g_region_count = 0;
static struct sigaction g_prev_sigbus;
static struct sigaction g_prev_sigsegv;
static pthread_once_t g_handler_once = PTHREAD_ONCE_INIT;
static size_t g_page_size = 16384;

static int luros_in_jit_region(uintptr_t addr) {
    int count = g_region_count;
    for (int i = 0; i < count; i++) {
        if (addr >= g_regions[i].start && addr < g_regions[i].end) {
            return 1;
        }
    }
    return 0;
}

static void luros_record_region(void *addr, size_t len) {
    if (addr == MAP_FAILED || len == 0) {
        return;
    }
    uintptr_t start = (uintptr_t)addr;
    uintptr_t end = start + len;
    int count = g_region_count;
    for (int i = 0; i < count; i++) {
        if (start >= g_regions[i].start && end <= g_regions[i].end) {
            return;
        }
    }
    if (count < LUROS_WX_MAX_REGIONS) {
        g_regions[count].start = start;
        g_regions[count].end = end;
        __sync_synchronize();
        g_region_count = count + 1;
    }
}

static void luros_wx_signal_handler(int sig, siginfo_t *info, void *uap) {
    if (info != NULL && uap != NULL) {
        ucontext_t *uc = (ucontext_t *)uap;
        uintptr_t pc = (uintptr_t)uc->uc_mcontext->__ss.__pc;
        uintptr_t fault = (uintptr_t)info->si_addr;

        if (luros_in_jit_region(fault)) {
            uintptr_t page = fault & ~(g_page_size - 1);
            if (pc == fault) {
                if (mprotect((void *)page, g_page_size, PROT_READ | PROT_EXEC) == 0) {
                    sys_icache_invalidate((void *)page, g_page_size);
                    return;
                }
            } else {
                if (mprotect((void *)page, g_page_size, PROT_READ | PROT_WRITE) == 0) {
                    return;
                }
            }
        }
    }

    struct sigaction *prev = (sig == SIGBUS) ? &g_prev_sigbus : &g_prev_sigsegv;
    if ((prev->sa_flags & SA_SIGINFO) && prev->sa_sigaction != NULL) {
        prev->sa_sigaction(sig, info, uap);
    } else if (prev->sa_handler != SIG_DFL && prev->sa_handler != SIG_IGN && prev->sa_handler != NULL) {
        prev->sa_handler(sig);
    } else {
        signal(sig, SIG_DFL);
        raise(sig);
    }
}

static void luros_install_handlers_once(void) {
    int ps = getpagesize();
    if (ps > 0) {
        g_page_size = (size_t)ps;
    }
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = luros_wx_signal_handler;
    sa.sa_flags = SA_SIGINFO | SA_RESTART;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGBUS, &sa, &g_prev_sigbus);
    sigaction(SIGSEGV, &sa, &g_prev_sigsegv);
}

static void luros_ensure_handlers(void) {
    pthread_once(&g_handler_once, luros_install_handlers_once);
}

static void *luros_wx_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off) {
    luros_ensure_handlers();
    int is_jit = (flags & MAP_JIT) || ((prot & PROT_EXEC) && (flags & MAP_ANON));
    int clean_flags = flags & ~MAP_JIT;
    int clean_prot = prot;
    if (is_jit && (clean_prot & PROT_EXEC) && (clean_prot & PROT_WRITE)) {
        clean_prot = PROT_READ | PROT_WRITE;
    }
    void *result = mmap(addr, len, clean_prot, clean_flags, fd, off);
    if (result != MAP_FAILED && is_jit) {
        luros_record_region(result, len);
    }
    return result;
}

static int luros_wx_mprotect(void *addr, size_t len, int prot) {
    if (luros_in_jit_region((uintptr_t)addr) && (prot & PROT_EXEC) && (prot & PROT_WRITE)) {
        prot = PROT_READ | PROT_WRITE;
    }
    return mprotect(addr, len, prot);
}

static int luros_wx_sigaction(int sig, const struct sigaction *act, struct sigaction *oact) {
    luros_ensure_handlers();
    if ((sig == SIGBUS || sig == SIGSEGV) && act != NULL) {
        struct sigaction *slot = (sig == SIGBUS) ? &g_prev_sigbus : &g_prev_sigsegv;
        if (oact != NULL) {
            *oact = *slot;
        }
        *slot = *act;
        return 0;
    }
    return sigaction(sig, act, oact);
}

extern int sendfile(int fd, int s, off_t offset, off_t *len, void *hdtr, int flags);

static int luros_wx_sendfile(int fd, int s, off_t offset, off_t *len, void *hdtr, int flags) {
    (void)fd;
    (void)s;
    (void)offset;
    (void)hdtr;
    (void)flags;
    if (len != NULL) {
        *len = 0;
    }
    errno = ENOTSOCK;
    return -1;
}

static int luros_wx_posix_spawn(
    pid_t *pid,
    const char *path,
    const posix_spawn_file_actions_t *file_actions,
    const posix_spawnattr_t *attrp,
    char *const argv[],
    char *const envp[]
) {
    if (path != NULL && strcmp(path, "/bin/sh") == 0 && access("/bin/sh", X_OK) != 0) {
        const char *alt = getenv("LUROS_SH");
        if (alt != NULL && alt[0] != '\0') {
            path = alt;
        }
    }
    return posix_spawn(pid, path, file_actions, attrp, argv, envp);
}

__attribute__((used)) static struct {
    const void *replacement;
    const void *replacee;
} luros_android_interposers[] __attribute__((section("__DATA,__interpose"))) = {
    {(const void *)luros_wx_mmap, (const void *)mmap},
    {(const void *)luros_wx_mprotect, (const void *)mprotect},
    {(const void *)luros_wx_sigaction, (const void *)sigaction},
    {(const void *)luros_wx_sendfile, (const void *)sendfile},
    {(const void *)luros_wx_posix_spawn, (const void *)posix_spawn},
};
