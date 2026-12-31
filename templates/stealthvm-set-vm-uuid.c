/*
 * stealthvm-set-vm-uuid.c -- StealthVM R8.1 D3
 *
 * Two invocation modes:
 *   stealthvm-set-vm-uuid --pending <vm_uuid>
 *     Opens /dev/kvm and queues a pending UUID keyed by hook-process
 *     credential. Called from the libvirt prepare/begin hook BEFORE
 *     QEMU has been exec()'d. The kernel pops the entry on the next
 *     KVM_CREATE_VM() originating from the same credential.
 *   stealthvm-set-vm-uuid <qemu_pid> <vm_uuid>
 *     Legacy path: walks /proc/<pid>/fd for an anon_inode:kvm-vm fd and
 *     issues KVM_SET_STEALTHVM_VM_UUID directly. Retained for operators
 *     who dispatch this helper from started/begin on libvirt versions
 *     that don't fire prepare/begin.
 *
 * Build: gcc -O2 -Wall -Wextra -std=gnu11 -o stealthvm-set-vm-uuid stealthvm-set-vm-uuid.c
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

/* _IOW(KVMIO=0xAE, 0xFE, struct stealthvm_vm_uuid) = 0x4014aefe
 * (sizeof = 16 + 4 = 20 bytes -> encoded as 0x14 in the size field). */
#define KVM_SET_STEALTHVM_VM_UUID  0x4014aefeUL
/* _IOW(KVMIO, 0xFD, struct stealthvm_vm_uuid_pending) -- the pending
 * variant. Same struct layout, different ioctl number so the kernel
 * can distinguish "queue for next CREATE_VM" from "apply to this VM". */
#define KVM_QUEUE_STEALTHVM_VM_UUID 0x4014aefdUL

struct stealthvm_vm_uuid {
    unsigned char b[16];
    unsigned int  flags;
};

#define KVM_CHECK_EXTENSION  0xae03
#define KVM_CAP_USER_MEMORY  3

static int parse_uuid(const char *s, unsigned char out[16])
{
    static const int seg_hex_chars[5] = {8, 4, 4, 4, 12};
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
        for (j = 0; j < seg_hex_chars[i]; j += 2) {
            if (!isxdigit((unsigned char)p[0])) return -1;
            if (!isxdigit((unsigned char)p[1])) return -1;
            if (sscanf(p, "%2hhx", &out[oi]) != 1) return -1;
            p += 2;
            oi++;
        }
        if (has_dashes && i < 4) {
            if (*p != '-') return -1;
            p++;
        }
    }
    if (*p != '\0') return -1;
    if (oi != 16) return -1;
    return 0;
}

static int wait_dev_kvm(int max_ms)
{
    int total = 0, delay = 10;
    struct timespec ts;
    while (total < max_ms) {
        if (access("/dev/kvm", F_OK) == 0) return 0;
        ts.tv_sec = delay / 1000;
        ts.tv_nsec = (delay % 1000) * 1000000L;
        nanosleep(&ts, NULL);
        total += delay;
        delay = delay * 2;
        if (delay > 500) delay = 500;
    }
    return -1;
}

static int do_pending(const char *uuid_str)
{
    struct stealthvm_vm_uuid u;
    int fd, r, save_errno;

    memset(&u, 0, sizeof(u));
    if (parse_uuid(uuid_str, u.b) < 0) {
        fprintf(stderr, "bad uuid: %s\n", uuid_str);
        return 2;
    }
    if (wait_dev_kvm(2000) < 0) {
        fprintf(stderr, "/dev/kvm not present after 2s\n");
        return 3;
    }
    fd = open("/dev/kvm", O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "open /dev/kvm: %s\n", strerror(errno));
        return 3;
    }
    r = ioctl(fd, KVM_QUEUE_STEALTHVM_VM_UUID, &u);
    save_errno = errno;
    close(fd);
    if (r < 0) {
        fprintf(stderr, "KVM_QUEUE_STEALTHVM_VM_UUID: %s\n", strerror(save_errno));
        return 4;
    }
    fprintf(stdout, "ok pending uuid=%s\n", uuid_str);
    return 0;
}

static int try_vm_fd(int fd)
{
    return ioctl(fd, KVM_CHECK_EXTENSION, KVM_CAP_USER_MEMORY);
}

static int find_vm_fd_for_pid(pid_t pid)
{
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
        if (try_vm_fd(fd) >= 1) { best = fd; break; }
        close(fd);
    }
    closedir(d);
    return best;
}

static int do_direct(const char *pid_s, const char *uuid_str)
{
    long pidv;
    char *endp = NULL;
    struct stealthvm_vm_uuid u;
    int fd, r, save_errno;

    pidv = strtol(pid_s, &endp, 10);
    if (!endp || *endp != '\0' || pidv <= 0 || pidv > (long)INT32_MAX) {
        fprintf(stderr, "bad pid: %s\n", pid_s);
        return 2;
    }
    memset(&u, 0, sizeof(u));
    if (parse_uuid(uuid_str, u.b) < 0) {
        fprintf(stderr, "bad uuid: %s\n", uuid_str);
        return 2;
    }
    fd = find_vm_fd_for_pid((pid_t)pidv);
    if (fd < 0) {
        fprintf(stderr, "no kvm-vm fd for pid %ld\n", pidv);
        return 3;
    }
    r = ioctl(fd, KVM_SET_STEALTHVM_VM_UUID, &u);
    save_errno = errno;
    close(fd);
    if (r < 0) {
        fprintf(stderr, "KVM_SET_STEALTHVM_VM_UUID: %s\n", strerror(save_errno));
        return 4;
    }
    fprintf(stdout, "ok pid=%ld\n", pidv);
    return 0;
}

int main(int argc, char **argv)
{
    if (argc == 3 && strcmp(argv[1], "--pending") == 0)
        return do_pending(argv[2]);
    if (argc == 3)
        return do_direct(argv[1], argv[2]);
    fprintf(stderr, "usage: %s --pending <vm_uuid> | %s <qemu_pid> <vm_uuid>\n",
            argv[0], argv[0]);
    return 2;
}
