/*
 * stealthvm-anchor-helper.c -- StealthVM R9 D3
 *
 * Two modes, invoked by the libvirt-qemu hook at migrate/begin (src)
 * and started/begin (dest):
 *
 *   stealthvm-anchor-helper --get <qemu_pid> <cookie_path>
 *     Walks /proc/<pid>/fd, finds the anon_inode:kvm-vm fd, issues
 *     KVM_GET_STEALTHVM_ANCHOR_STATE, and writes a 0600 cookie file
 *     with four KEY=VALUE lines: VM_UUID, ANCHOR_NS, GENERATION,
 *     EPOCH_NS.
 *
 *   stealthvm-anchor-helper --set <qemu_pid> <cookie_path>
 *     Reads cookie, walks /proc/<pid>/fd, issues KVM_SET_STEALTHVM_ANCHOR_STATE.
 *     Policy via env var STEALTHVM_ANCHOR_SET_POLICY:
 *       strict (default) -> FORCE flag clear; -EBUSY on race
 *       force            -> FORCE flag set
 *       lazy             -> FORCE flag clear (no NO_INIT; same as strict)
 *
 * Build: gcc -O2 -Wall -Wextra -std=gnu11 -o stealthvm-anchor-helper \
 *            stealthvm-anchor-helper.c
 */

#define _GNU_SOURCE
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

/* _IOWR(KVMIO=0xAE, 0xFC, struct stealthvm_anchor_state), 32B => 0x20 size. */
#define KVM_GET_STEALTHVM_ANCHOR_STATE 0xC020aefcUL
#define KVM_SET_STEALTHVM_ANCHOR_STATE 0xC020aefbUL
#define KVM_CHECK_EXTENSION            0xae03
#define KVM_CAP_USER_MEMORY            3

#define STEALTHVM_ANCHOR_FLAG_HAVE_UUID (1ULL << 0)
#define STEALTHVM_ANCHOR_FLAG_FORCE     (1ULL << 1)
#define STEALTHVM_ANCHOR_FLAG_NO_INIT   (1ULL << 2)

struct stealthvm_anchor_state {
    uint8_t  vm_uuid[16];
    uint64_t anchor_ns;
    uint64_t flags;
};
_Static_assert(sizeof(struct stealthvm_anchor_state) == 32, "anchor state size");

static int parse_uuid(const char *s, uint8_t out[16])
{
    static const int seg_hex[5] = {8, 4, 4, 4, 12};
    size_t len; int has_dashes; const char *p; int oi = 0, i, j;
    if (!s || !out) return -1;
    len = strlen(s);
    if (len == 36) has_dashes = 1;
    else if (len == 32) has_dashes = 0;
    else return -1;
    p = s;
    for (i = 0; i < 5; i++) {
        for (j = 0; j < seg_hex[i]; j += 2) {
            if (!isxdigit((unsigned char)p[0])) return -1;
            if (!isxdigit((unsigned char)p[1])) return -1;
            if (sscanf(p, "%2hhx", &out[oi]) != 1) return -1;
            p += 2; oi++;
        }
        if (has_dashes && i < 4) { if (*p != '-') return -1; p++; }
    }
    return (*p == '\0' && oi == 16) ? 0 : -1;
}

static int try_vm_fd(int fd)
{
    return ioctl(fd, KVM_CHECK_EXTENSION, KVM_CAP_USER_MEMORY);
}

static int find_vm_fd_for_pid(pid_t pid)
{
    char path[64]; DIR *d; struct dirent *de; int best = -1;
    snprintf(path, sizeof(path), "/proc/%d/fd", (int)pid);
    d = opendir(path); if (!d) return -1;
    while ((de = readdir(d))) {
        char link[128], target[256]; ssize_t n; int fd;
        if (de->d_name[0] == '.') continue;
        snprintf(link, sizeof(link), "%s/%s", path, de->d_name);
        n = readlink(link, target, sizeof(target) - 1);
        if (n < 0) continue;
        target[n] = '\0';
        if (strcmp(target, "anon_inode:kvm-vm") != 0) continue;
        fd = open(link, O_RDWR | O_CLOEXEC);
        if (fd < 0) continue;
        if (try_vm_fd(fd) >= 1) { best = fd; break; }
        close(fd);
    }
    closedir(d);
    return best;
}

static int write_cookie(const char *path, const struct stealthvm_anchor_state *s,
                        uint32_t generation, uint64_t epoch_ns)
{
    char tmp[512]; int fd; FILE *f; int i;
    char uuid_str[64];
    for (i = 0; i < 16; i++)
        snprintf(uuid_str + i*2, 3, "%02x", s->vm_uuid[i]);
    snprintf(tmp, sizeof(tmp), "%s.XXXXXX", path);
    fd = mkstemp(tmp);
    if (fd < 0) return -1;
    fchmod(fd, 0600);
    f = fdopen(fd, "w");
    if (!f) { close(fd); unlink(tmp); return -1; }
    fprintf(f, "# stealthvm-anchor-helper @ %llu\n", (unsigned long long)epoch_ns);
    fprintf(f, "VM_UUID=%s\n", uuid_str);
    fprintf(f, "ANCHOR_NS=%llu\n", (unsigned long long)s->anchor_ns);
    fprintf(f, "GENERATION=%u\n", generation);
    fprintf(f, "EPOCH_NS=%llu\n", (unsigned long long)epoch_ns);
    fclose(f);
    if (rename(tmp, path) < 0) { unlink(tmp); return -1; }
    return 0;
}

static int read_cookie(const char *path, struct stealthvm_anchor_state *out,
                       uint64_t *epoch_out)
{
    FILE *f; char line[256]; char uuid_str[64] = {0};
    uint64_t anchor_ns = 0, epoch_ns = 0;
    f = fopen(path, "r"); if (!f) return -1;
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, "VM_UUID=", 8) == 0) {
            sscanf(line + 8, "%63s", uuid_str);
        } else if (strncmp(line, "ANCHOR_NS=", 10) == 0) {
            sscanf(line + 10, "%llu", (unsigned long long *)&anchor_ns);
        } else if (strncmp(line, "EPOCH_NS=", 9) == 0) {
            sscanf(line + 9, "%llu", (unsigned long long *)&epoch_ns);
        }
    }
    fclose(f);
    if (!uuid_str[0] || !anchor_ns) return -1;
    memset(out, 0, sizeof(*out));
    if (parse_uuid(uuid_str, out->vm_uuid) < 0) return -1;
    out->anchor_ns = anchor_ns;
    if (epoch_out) *epoch_out = epoch_ns;
    return 0;
}

static uint64_t now_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static int do_get(const char *pid_s, const char *cookie_path)
{
    long pidv; char *endp = NULL;
    struct stealthvm_anchor_state s;
    int fd, r, save_errno;
    pidv = strtol(pid_s, &endp, 10);
    if (!endp || *endp != '\0' || pidv <= 0 || pidv > (long)INT32_MAX) {
        fprintf(stderr, "bad pid: %s\n", pid_s); return 2;
    }
    fd = find_vm_fd_for_pid((pid_t)pidv);
    if (fd < 0) { fprintf(stderr, "no kvm-vm fd for pid %ld\n", pidv); return 3; }
    memset(&s, 0, sizeof(s));
    s.flags = 0;
    r = ioctl(fd, KVM_GET_STEALTHVM_ANCHOR_STATE, &s);
    save_errno = errno;
    close(fd);
    if (r < 0) {
        fprintf(stderr, "KVM_GET_STEALTHVM_ANCHOR_STATE: %s\n", strerror(save_errno));
        return 4;
    }
    if (write_cookie(cookie_path, &s, (uint32_t)(s.flags >> 32), now_ns()) < 0) {
        fprintf(stderr, "cannot write cookie %s: %s\n", cookie_path, strerror(errno));
        return 5;
    }
    fprintf(stdout, "ok get pid=%ld anchor_ns=%llu\n", pidv,
            (unsigned long long)s.anchor_ns);
    return 0;
}

static int do_set(const char *pid_s, const char *cookie_path)
{
    long pidv; char *endp = NULL;
    struct stealthvm_anchor_state s;
    uint64_t epoch_ns = 0;
    const char *policy = getenv("STEALTHVM_ANCHOR_SET_POLICY");
    int fd, r, save_errno;
    pidv = strtol(pid_s, &endp, 10);
    if (!endp || *endp != '\0' || pidv <= 0 || pidv > (long)INT32_MAX) {
        fprintf(stderr, "bad pid: %s\n", pid_s); return 2;
    }
    if (read_cookie(cookie_path, &s, &epoch_ns) < 0) {
        fprintf(stderr, "cannot read cookie %s\n", cookie_path); return 3;
    }
    s.flags = STEALTHVM_ANCHOR_FLAG_HAVE_UUID;
    if (policy && strcmp(policy, "force") == 0)
        s.flags |= STEALTHVM_ANCHOR_FLAG_FORCE;
    fd = find_vm_fd_for_pid((pid_t)pidv);
    if (fd < 0) { fprintf(stderr, "no kvm-vm fd for pid %ld\n", pidv); return 4; }
    r = ioctl(fd, KVM_SET_STEALTHVM_ANCHOR_STATE, &s);
    save_errno = errno;
    close(fd);
    if (r < 0) {
        fprintf(stderr, "KVM_SET_STEALTHVM_ANCHOR_STATE: %s\n", strerror(save_errno));
        return 5;
    }
    fprintf(stdout, "ok set pid=%ld anchor_ns=%llu\n", pidv,
            (unsigned long long)s.anchor_ns);
    return 0;
}

int main(int argc, char **argv)
{
    if (argc == 4 && strcmp(argv[1], "--get") == 0) return do_get(argv[2], argv[3]);
    if (argc == 4 && strcmp(argv[1], "--set") == 0) return do_set(argv[2], argv[3]);
    fprintf(stderr,
            "usage: %s --get <qemu_pid> <cookie_path>\n"
            "       %s --set <qemu_pid> <cookie_path>\n",
            argv[0], argv[0]);
    return 2;
}
