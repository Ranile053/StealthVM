# SPDX-License-Identifier: GPL-2.0
#
#   make            kernel module and userspace tool
#   make user       userspace tool only (add LDFLAGS=-static to copy it elsewhere)
#   make module     kernel module only; KDIR=... selects another kernel tree

ifneq ($(KERNELRELEASE),)

# Read by the kernel build system.
obj-m := x86_state_probe.o

else

KDIR ?= /lib/modules/$(shell uname -r)/build
CFLAGS ?= -O2 -g

.PHONY: all module user clean

all: module user

module:
	$(MAKE) -C $(KDIR) M=$(CURDIR) modules

user: x86_state_probe_user

x86_state_probe_user: x86_state_probe_user.c x86_state_probe.h
	$(CC) -std=gnu11 -Wall -Wextra $(CFLAGS) $(LDFLAGS) -o $@ $<

clean:
	-$(MAKE) -C $(KDIR) M=$(CURDIR) clean
	$(RM) x86_state_probe_user

endif
