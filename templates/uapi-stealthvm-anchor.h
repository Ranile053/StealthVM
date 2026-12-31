/* templates/uapi-stealthvm-anchor.h -- StealthVM R10 D1 fallback UAPI */
#ifndef _UAPI_STEALTHVM_ANCHOR_H
#define _UAPI_STEALTHVM_ANCHOR_H
#include <linux/types.h>
#include <asm-generic/ioctl.h>
#ifndef KVMIO
# define KVMIO 0xAE
#endif
struct stealthvm_anchor_state {
	__u8  vm_uuid[16];
	__u64 elapsed_ns;
	__u32 flags;
	__u32 version;
};
#define STEALTHVM_ANCHOR_STATE_VERSION  1U
#define STEALTHVM_ANCHOR_FLAG_HAVE_UUID (1U << 0)
#define STEALTHVM_ANCHOR_FLAG_FORCE     (1U << 1)
#define STEALTHVM_ANCHOR_FLAG_NO_INIT   (1U << 2)
#define KVM_GET_STEALTHVM_ANCHOR_STATE  _IOWR(KVMIO, 0xfc, struct stealthvm_anchor_state)
#define KVM_SET_STEALTHVM_ANCHOR_STATE  _IOWR(KVMIO, 0xfb, struct stealthvm_anchor_state)
#endif
