/*
 * stealthvm-anchor-helper.c -- StealthVM R10 D1 (supersedes R9 D3 draft)
 *
 * Rewritten against the real UAPI shipped by patches/kvm/anchor-migration.patch:
 *
 *   struct stealthvm_anchor_state {
 *       __u8  vm_uuid[16];      // byte  0 .. 15
 *       __u64 elapsed_ns;       // byte 16 .. 23
 *       __u32 flags;            // byte 24 .. 27
 *       __u32 version;          // byte 28 .. 31   MUST be 1
 *   };  // sizeof == 32
 *
 * The R9 draft declared flags as u64 (no version field). _IOC size agreed
 * (both 32B) and copy_from_user succeeded, but bytes 28..31 of the SET
 * buffer were always zero, so the kernels mandatory
 *     if (state.version != STEALTHVM_ANCHOR_STATE_VERSION) return -EINVAL;
 * rejected every migration SET. Dest TRC then silently reset to host-boot.
 *
 * Modes (preserved for module 27 and the libvirt hook):
 *   --get <qemu_pid> [cookie_path]   /proc walk + GET + write cookie
 *   --set <qemu_pid> [cookie_path]   read cookie + UUID-match + SET
 *   --probe-abi                      one-line stable ABI tag (CI pin)
 *
 * Exit codes:
 *   0   success
 *   2   usage
 *   3   /proc walk / no kvm-vm fd
 *   4   ioctl failure
 *   5   cookie read/write I/O failure
 *   42  UUID mismatch (STEALTHVM_ANCHOR_UUID_ENFORCE=1)
 */

#define _GNU_SOURCE
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <limits.h>
#include <time.h>
#include <unistd.h>

#if __SIZEOF_POINTER__ != 8
# error "stealthvm-anchor-helper requires a 64-bit build"
#endif

/* --------------------------------------------------------------------
 * UAPI mirror. Must match include/uapi/linux/kvm.h exactly. The static
 * asserts below (and the twin ones in tests/anchor-helper-abi-check.c
 * which include the real kernel header) make ABI drift a build error.
 * -------------------------------------------------------------------- */
struct stealthvm_anchor_state {
    uint8_t  vm_uuid[16];
    uint64_t elapsed_ns;
    uint32_t flags;
    uint32_t version;
};
_Static_assert(sizeof(struct stealthvm_anchor_state) == 32,
               "stealthvm_anchor_state must be 32 bytes");
_Static_assert(offsetof(struct stealthvm_anchor_state, vm_uuid) == 0,
               "vm_uuid must be at offset 0");
_Static_assert(offsetof(struct stealthvm_anchor_state, elapsed_ns) == 16,
               "elapsed_ns must be at offset 16");
_Static_assert(offsetof(struct stealthvm_anchor_state, flags) == 24,
               "flags must be at offset 24 (u32, not u64)");
_Static_assert(offsetof(struct stealthvm_anchor_state, version) == 28,
               "version must be at offset 28");

#define STEALTHVM_ANCHOR_STATE_VERSION   1U

/* _IOWR(KVMIO=0xAE, nr, struct stealthvm_anchor_state) with sizeof==32:
 *   dir=3<<30 | size=32<<16 | type=0xAE<<8 | nr
 *   nr=0xfc -> 0xC020AEFC  (GET)
 *   nr=0xfb -> 0xC020AEFB  (SET)
 */
#define KVM_GET_STEALTHVM_ANCHOR_STATE   0xC020AEFCUL
#define KVM_SET_STEALTHVM_ANCHOR_STATE   0xC020AEFBUL
#define KVM_CHECK_EXTENSION              0xAE03
#define KVM_CAP_USER_MEMORY              3

#define STEALTHVM_ANCHOR_FLAG_HAVE_UUID  (1U << 0)
#define STEALTHVM_ANCHOR_FLAG_FORCE      (1U << 1)
#define STEALTHVM_ANCHOR_FLAG_NO_INIT    (1U << 2)

#define EX_OK              0
#define EX_USAGE           2
#define EX_PIDFAIL         3
#define EX_IOCTL           4
#define EX_COOKIE_IO       5
#define EX_UUID_MISMATCH  42

static const char DEFAULT_COOKIE_DIR[] = "/run/stealthvm/anchor-cookies";

/* --------------------------------------------------------------------
 * Cleanup trap. Arm before the SET cycle; disarm on success. On any
 * signal or normal exit the cookie is unlinked so a crashed helper
 * never leaves an anchor cookie on tmpfs (tmpfiles.d GC still runs
 * on reboot; this is the per-invocation safety net).
 * -------------------------------------------------------------------- */
static char g_cleanup_path[PATH_MAX];
static int  g_cleanup_armed;

static void disarm_cleanup(void) {
    g_cleanup_armed = 0;
    g_cleanup_path[0] = '\0';
}

static void arm_cleanup(const char *p) {
    strncpy(g_cleanup_path, p, sizeof(g_cleanup_path) - 1);
    g_cleanup_path[sizeof(g_cleanup_path) - 1] = '\0';
    g_cleanup_armed = 1;
}

static void do_cleanup(void) {
    if (g_cleanup_armed && g_cleanup_path[0]) {
        unlink(g_cleanup_path);
        disarm_cleanup();
    }
}

static void on_signal(int sig) {
    (void)sig;
    do_cleanup();
    _exit(128 + sig);
}

static void install_traps(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_signal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGINT,  &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGHUP,  &sa, NULL);
    sigaction(SIGPIPE, &sa, NULL);
    atexit(do_cleanup);
}

/* --------------------------------------------------------------------
 * UUID parsing. Accepts both "deadbeef-dead-beef-dead-beefdeadbeef"
 * (36 chars with 4 dashes) and the dashless 32-hex form libvirt
 * emits in its XML 'uuid' element when operators strip dashes.
 * -------------------------------------------------------------------- */
static int parse_uuid(const char *s, uint8_t out[16]) {
    static const int seg_hex[5] = {8, 4, 4, 4, 12};
    size_t len;
    int has_dashes;
    const char *p;
    int oi = 0, i, j;

    if (!s || !out) return -1;
    len = strlen(s);
    if (len == 36) has_dashes = 1;
    else if (len == 32) has_dashes = 0;
    else return -1;

    p = s;
    for (i = 0; i < 5; i++) {
        for (j = 0; j < seg_hex[i]; j += 2) {
            if (!isxdigit((unsigned char)p[0]) ||
                !isxdigit((unsigned char)p[1])) return -1;
            if (sscanf(p, "%2hhx", &out[oi]) != 1) return -1;
            p += 2;
            oi++;
        }
        if (has_dashes && i < 4) {
            if (*p != '-') return -1;
            p++;
        }
    }
    return (*p == '\0' && oi == 16) ? 0 : -1;
}

static void format_uuid_hex(const uint8_t v[16], char out[33]) {
    int i;
    for (i = 0; i < 16; i++)
        snprintf(out + i*2, 3, "%02x", v[i]);
    out[32] = '\0';
}

/* --------------------------------------------------------------------
 * /proc walk: find a QEMU process's anon_inode:kvm-vm file descriptor.
 * KVM_CHECK_EXTENSION(KVM_CAP_USER_MEMORY) sanity-checks we have the
 * VM fd, not some other anon_inode (confusion with kvm-vcpu would be
 * fatal — vcpu fds don't accept these ioctls).
 * -------------------------------------------------------------------- */
static int try_vm_fd(int fd) {
    return ioctl(fd, KVM_CHECK_EXTENSION, KVM_CAP_USER_MEMORY);
}

static int find_vm_fd_for_pid(pid_t pid) {
    char path[64];
    DIR *d;
    struct dirent *de;
    int best = -1;

    snprintf(path, sizeof(path), "/proc/%d/fd", (int)pid);
    d = opendir(path);
    if (!d) return -1;

    while ((de = readdir(d))) {
        char link[128], target[256];
        ssize_t n;
        int fd;
        if (de->d_name[0] == '.') continue;
        snprintf(link, sizeof(link), "%s/%s", path, de->d_name);
        n = readlink(link, target, sizeof(target) - 1);
        if (n < 0) continue;
        target[n] = '\0';
        if (strcmp(target, "anon_inode:kvm-vm") != 0) continue;
        fd = open(link, O_RDWR | O_CLOEXEC);
        if (fd < 0) continue;
        if (try_vm_fd(fd) >= 1) {
            best = fd;
            break;
        }
        close(fd);
    }
    closedir(d);
    return best;
}

/* --------------------------------------------------------------------
 * Cookie I/O. Format is text, one KEY=VALUE per line, so a sysadmin
 * can `cat` one during migration triage. Version is embedded so a
 * mismatched helper fails cleanly on read.
 * -------------------------------------------------------------------- */
static int ensure_parent_dir(const char *path) {
    char tmp[PATH_MAX];
    char *p;
    strncpy(tmp, path, sizeof(tmp) - 1);
    tmp[sizeof(tmp) - 1] = '\0';
    p = strrchr(tmp, '/');
    if (!p) return 0;
    *p = '\0';
    if (mkdir(tmp, 0700) < 0 && errno != EEXIST) return -1;
    return 0;
}

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static int write_cookie(const char *path,
                        const struct stealthvm_anchor_state *s,
                        uint64_t epoch_ns)
{
    int fd;
    FILE *f;
    char uuid_str[33];

    format_uuid_hex(s->vm_uuid, uuid_str);
    if (ensure_parent_dir(path) < 0) return -1;

    fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
    if (fd < 0) return -1;
    if (fchmod(fd, 0600) < 0) {
        close(fd);
        unlink(path);
        return -1;
    }
    arm_cleanup(path);

    f = fdopen(fd, "w");
    if (!f) {
        close(fd);
        unlink(path);
        disarm_cleanup();
        return -1;
    }

    fprintf(f, "# stealthvm-anchor-helper R10 @ %llu\n",
            (unsigned long long)epoch_ns);
    fprintf(f, "VERSION=%u\n", STEALTHVM_ANCHOR_STATE_VERSION);
    fprintf(f, "VM_UUID=%s\n", uuid_str);
    fprintf(f, "ELAPSED_NS=%llu\n", (unsigned long long)s->elapsed_ns);
    fprintf(f, "EPOCH_NS=%llu\n", (unsigned long long)epoch_ns);

    if (fflush(f) != 0 || fsync(fileno(f)) < 0) {
        fclose(f);
        unlink(path);
        disarm_cleanup();
        return -1;
    }
    fclose(f);
    disarm_cleanup();
    return 0;
}

static int read_cookie(const char *path, struct stealthvm_anchor_state *out) {
    FILE *f;
    char line[256];
    char uuid_str[64] = {0};
    uint64_t elapsed_ns = 0;
    unsigned ver = 0;

    f = fopen(path, "r");
    if (!f) return -1;
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, "VM_UUID=", 8) == 0)
            sscanf(line + 8, "%63s", uuid_str);
        else if (strncmp(line, "ELAPSED_NS=", 11) == 0)
            sscanf(line + 11, "%llu", (unsigned long long *)&elapsed_ns);
        else if (strncmp(line, "VERSION=", 8) == 0)
            sscanf(line + 8, "%u", &ver);
    }
    fclose(f);
    if (!uuid_str[0] || !elapsed_ns || ver != STEALTHVM_ANCHOR_STATE_VERSION)
        return -1;
    memset(out, 0, sizeof(*out));
    if (parse_uuid(uuid_str, out->vm_uuid) < 0) return -1;
    out->elapsed_ns = elapsed_ns;
    out->version    = STEALTHVM_ANCHOR_STATE_VERSION;
    return 0;
}

static int default_cookie_path(long pid, int for_send, char out[PATH_MAX]) {
    const char *leaf = for_send ? "send" : "recv";
    int n = snprintf(out, PATH_MAX, "%s/%s/anchor-%ld.bin",
                     DEFAULT_COOKIE_DIR, leaf, pid);
    return (n > 0 && n < PATH_MAX) ? 0 : -1;
}

/* --------------------------------------------------------------------
 * --probe-abi: emit a single line with fixed hex widths so the CI
 * harness (tests/anchor-helper-abi-test.sh + anchor-abi-manifest.expected)
 * can byte-match it. Any UAPI drift immediately changes this string.
 * -------------------------------------------------------------------- */
static int do_probe_abi(void) {
    printf("ABI-TAG=stealthvm-anchor"
           " v=%u"
           " size=%zu"
           " off_uuid=%zu"
           " off_elapsed=%zu"
           " off_flags=%zu"
           " off_version=%zu"
           " ioctl_get=0x%08lx"
           " ioctl_set=0x%08lx\n",
        STEALTHVM_ANCHOR_STATE_VERSION,
        sizeof(struct stealthvm_anchor_state),
        offsetof(struct stealthvm_anchor_state, vm_uuid),
        offsetof(struct stealthvm_anchor_state, elapsed_ns),
        offsetof(struct stealthvm_anchor_state, flags),
        offsetof(struct stealthvm_anchor_state, version),
        (unsigned long)KVM_GET_STEALTHVM_ANCHOR_STATE,
        (unsigned long)KVM_SET_STEALTHVM_ANCHOR_STATE);
    return EX_OK;
}

static int parse_pid(const char *s, long *out) {
    char *endp = NULL;
    long v = strtol(s, &endp, 10);
    if (!endp || *endp != '\0' || v <= 0 || v > (long)INT32_MAX) return -1;
    *out = v;
    return 0;
}

/* --------------------------------------------------------------------
 * --get: GET the anchor state from the source VM, verify the kernel
 * stamped version == 1 on return (any other value means ABI drift —
 * the helper and the loaded kvm.ko disagree on the struct layout),
 * then write the cookie for the destination helper to consume.
 * -------------------------------------------------------------------- */
static int do_get(const char *pid_s, const char *cookie_arg) {
    long pidv;
    struct stealthvm_anchor_state s;
    char path_buf[PATH_MAX];
    const char *path;
    int fd, r, save_errno;

    if (parse_pid(pid_s, &pidv) < 0) return EX_USAGE;
    path = cookie_arg ? cookie_arg
                      : (default_cookie_path(pidv, 1, path_buf) == 0
                         ? path_buf : NULL);
    if (!path) return EX_USAGE;

    fd = find_vm_fd_for_pid((pid_t)pidv);
    if (fd < 0) {
        fprintf(stderr, "no kvm-vm fd for pid %ld\n", pidv);
        return EX_PIDFAIL;
    }

    memset(&s, 0, sizeof(s));
    s.version = STEALTHVM_ANCHOR_STATE_VERSION;
    r = ioctl(fd, KVM_GET_STEALTHVM_ANCHOR_STATE, &s);
    save_errno = errno;
    close(fd);
    if (r < 0) {
        fprintf(stderr, "KVM_GET_STEALTHVM_ANCHOR_STATE: %s\n",
                strerror(save_errno));
        return EX_IOCTL;
    }

    /* Task: "--get path: MUST check returned s.version == 1". */
    if (s.version != STEALTHVM_ANCHOR_STATE_VERSION) {
        fprintf(stderr,
                "ABI drift: GET returned version=%u, expected %u -- "
                "helper and loaded kvm.ko disagree on struct layout\n",
                (unsigned)s.version,
                (unsigned)STEALTHVM_ANCHOR_STATE_VERSION);
        return EX_IOCTL;
    }

    if (write_cookie(path, &s, now_ns()) < 0) {
        fprintf(stderr, "cookie write failed: %s\n", strerror(errno));
        return EX_COOKIE_IO;
    }
    fprintf(stdout,
            "ok get pid=%ld elapsed_ns=%llu ioctl=0x%08lx cookie=%s\n",
            pidv, (unsigned long long)s.elapsed_ns,
            (unsigned long)KVM_GET_STEALTHVM_ANCHOR_STATE, path);
    return EX_OK;
}

/* --------------------------------------------------------------------
 * UUID compare in constant time (prevents a timing oracle on the
 * enforce path; harmless on the lazy path).
 * -------------------------------------------------------------------- */
static int uuids_equal(const uint8_t a[16], const uint8_t b[16]) {
    size_t i;
    uint8_t d = 0;
    for (i = 0; i < 16; i++) d |= (uint8_t)(a[i] ^ b[i]);
    return d == 0;
}

/* --------------------------------------------------------------------
 * --set: read cookie, optionally verify UUID against dest VM, stamp
 * version=1 + HAVE_UUID flag, SET. Cookie is unlinked on success and
 * on failure (signal trap + atexit).
 *
 * Environment:
 *   STEALTHVM_ANCHOR_SET_POLICY   strict | force | lazy
 *   STEALTHVM_ANCHOR_UUID_ENFORCE 0 | 1  (default 1)
 * -------------------------------------------------------------------- */
static int do_set(const char *pid_s, const char *cookie_arg) {
    long pidv;
    struct stealthvm_anchor_state cookie, dest;
    char path_buf[PATH_MAX];
    const char *path;
    const char *policy  = getenv("STEALTHVM_ANCHOR_SET_POLICY");
    const char *enforce = getenv("STEALTHVM_ANCHOR_UUID_ENFORCE");
    int fd, r, save_errno;

    if (parse_pid(pid_s, &pidv) < 0) return EX_USAGE;
    path = cookie_arg ? cookie_arg
                      : (default_cookie_path(pidv, 0, path_buf) == 0
                         ? path_buf : NULL);
    if (!path) return EX_USAGE;

    if (read_cookie(path, &cookie) < 0) {
        fprintf(stderr, "cannot read cookie %s "
                        "(missing, bad VERSION, or malformed)\n", path);
        return EX_COOKIE_IO;
    }

    /* Arm the delete-on-exit trap BEFORE opening the VM fd so a crash
     * during the pre-SET GET (or in the SET itself) still unlinks. */
    arm_cleanup(path);
    install_traps();

    fd = find_vm_fd_for_pid((pid_t)pidv);
    if (fd < 0) {
        fprintf(stderr, "no kvm-vm fd for pid %ld\n", pidv);
        return EX_PIDFAIL;
    }

    /* UUID enforce (default on): read dest UUID via GET, compare. */
    if (!enforce || strcmp(enforce, "0") != 0) {
        memset(&dest, 0, sizeof(dest));
        dest.version = STEALTHVM_ANCHOR_STATE_VERSION;
        r = ioctl(fd, KVM_GET_STEALTHVM_ANCHOR_STATE, &dest);
        save_errno = errno;
        if (r < 0) {
            fprintf(stderr, "pre-SET GET failed: %s\n", strerror(save_errno));
            close(fd);
            return EX_IOCTL;
        }
        if (dest.version != STEALTHVM_ANCHOR_STATE_VERSION) {
            fprintf(stderr,
                    "ABI drift: pre-SET GET returned version=%u, "
                    "expected %u -- aborting before SET\n",
                    (unsigned)dest.version,
                    (unsigned)STEALTHVM_ANCHOR_STATE_VERSION);
            close(fd);
            return EX_IOCTL;
        }
        if (!uuids_equal(cookie.vm_uuid, dest.vm_uuid)) {
            char c[33], d[33];
            format_uuid_hex(cookie.vm_uuid, c);
            format_uuid_hex(dest.vm_uuid,   d);
            fprintf(stderr,
                    "UUID mismatch: cookie=%s dest=%s -- refusing SET "
                    "(set STEALTHVM_ANCHOR_UUID_ENFORCE=0 to override)\n",
                    c, d);
            close(fd);
            return EX_UUID_MISMATCH;
        }
    }

    /* MUST be set before the ioctl: byte range 28..31 of the buffer
     * is what the kernel reads as 'version'. Zero here is the bug
     * this file exists to fix. */
    cookie.flags   = STEALTHVM_ANCHOR_FLAG_HAVE_UUID;
    if (policy && strcmp(policy, "force") == 0)
        cookie.flags |= STEALTHVM_ANCHOR_FLAG_FORCE;
    cookie.version = STEALTHVM_ANCHOR_STATE_VERSION;

    r = ioctl(fd, KVM_SET_STEALTHVM_ANCHOR_STATE, &cookie);
    save_errno = errno;
    close(fd);
    if (r < 0) {
        fprintf(stderr, "KVM_SET_STEALTHVM_ANCHOR_STATE: %s\n",
                strerror(save_errno));
        /* Cookie is deleted by atexit/trap. */
        return EX_IOCTL;
    }

    /* Success: delete the cookie and disarm the trap. */
    unlink(path);
    disarm_cleanup();
    fprintf(stdout,
            "ok set pid=%ld elapsed_ns=%llu ioctl=0x%08lx\n",
            pidv, (unsigned long long)cookie.elapsed_ns,
            (unsigned long)KVM_SET_STEALTHVM_ANCHOR_STATE);
    return EX_OK;
}

static void usage(const char *a0) {
    fprintf(stderr,
        "stealthvm-anchor-helper (R10 D1, UAPI v=%u, size=%zu)\n"
        "usage:\n"
        "  %s --get <qemu_pid> [cookie_path]\n"
        "  %s --set <qemu_pid> [cookie_path]\n"
        "  %s --probe-abi\n"
        "environment:\n"
        "  STEALTHVM_ANCHOR_SET_POLICY   strict | force | lazy\n"
        "  STEALTHVM_ANCHOR_UUID_ENFORCE 0 | 1  (default 1)\n"
        "default cookie dir: %s (0700, tmpfs)\n",
        STEALTHVM_ANCHOR_STATE_VERSION,
        sizeof(struct stealthvm_anchor_state),
        a0, a0, a0, DEFAULT_COOKIE_DIR);
}

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "--probe-abi") == 0)
        return do_probe_abi();
    if ((argc == 3 || argc == 4) && strcmp(argv[1], "--get") == 0)
        return do_get(argv[2], argc == 4 ? argv[3] : NULL);
    if ((argc == 3 || argc == 4) && strcmp(argv[1], "--set") == 0)
        return do_set(argv[2], argc == 4 ? argv[3] : NULL);
    usage(argv[0] ? argv[0] : "stealthvm-anchor-helper");
    return EX_USAGE;
}
