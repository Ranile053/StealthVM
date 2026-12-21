/* tests/anchor-helper-abi-check.c -- StealthVM R10 D1 */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/ioctl.h>
#ifndef KVMIO
# define KVMIO 0xAE
#endif
_Static_assert(sizeof(struct stealthvm_anchor_state) == 32, "size==32");
_Static_assert(offsetof(struct stealthvm_anchor_state, vm_uuid) == 0, "uuid@0");
_Static_assert(offsetof(struct stealthvm_anchor_state, elapsed_ns) == 16, "elapsed@16");
_Static_assert(offsetof(struct stealthvm_anchor_state, flags) == 24, "flags@24");
_Static_assert(offsetof(struct stealthvm_anchor_state, version) == 28, "version@28");
_Static_assert(STEALTHVM_ANCHOR_STATE_VERSION == 1, "version==1");
_Static_assert((unsigned long)KVM_GET_STEALTHVM_ANCHOR_STATE == 0xC020aefcUL, "GET ioctl");
_Static_assert((unsigned long)KVM_SET_STEALTHVM_ANCHOR_STATE == 0xC020aefbUL, "SET ioctl");
_Static_assert(STEALTHVM_ANCHOR_FLAG_HAVE_UUID == (1U << 0), "HAVE_UUID");
_Static_assert(STEALTHVM_ANCHOR_FLAG_FORCE     == (1U << 1), "FORCE");
_Static_assert(STEALTHVM_ANCHOR_FLAG_NO_INIT   == (1U << 2), "NO_INIT");
int main(void) {
    printf("ABI-TAG=stealthvm-anchor v=%u size=%zu off_uuid=%zu off_elapsed=%zu off_flags=%zu off_version=%zu ioctl_get=0x%lx ioctl_set=0x%lx\n",
        (unsigned)STEALTHVM_ANCHOR_STATE_VERSION, sizeof(struct stealthvm_anchor_state),
        offsetof(struct stealthvm_anchor_state, vm_uuid), offsetof(struct stealthvm_anchor_state, elapsed_ns),
        offsetof(struct stealthvm_anchor_state, flags), offsetof(struct stealthvm_anchor_state, version),
        (unsigned long)KVM_GET_STEALTHVM_ANCHOR_STATE, (unsigned long)KVM_SET_STEALTHVM_ANCHOR_STATE);
    return 0;
}
