# SPDX-License-Identifier: ISC
#
# Entry point used by DKMS (see dkms.conf) and for building by hand:
#
#   make KVER=6.12.121+deb13-arm64        # default: the running kernel
#
# kbuild itself reads the Kbuild file in this directory, not this Makefile.

KVER ?= $(shell uname -r)
KDIR ?= /lib/modules/$(KVER)/build

# Written by dkms-pre-build.sh once the sources for $(KVER) are in this
# directory.  Under DKMS the PRE_BUILD step has already done that.
STAMP := .sources-$(KVER)

# check-exports.sh: the rebuilt module must export what the kernel's mt76.ko
# exports, with the same CRCs; if not, the build fails and nothing is installed.
modules: $(STAMP)
	$(MAKE) -C $(KDIR) M=$(CURDIR) modules
	./check-exports.sh $(KDIR)

$(STAMP):
	./dkms-pre-build.sh $(KVER) $(KDIR)

clean:
	if [ -e mt76-objs.mk ]; then $(MAKE) -C $(KDIR) M=$(CURDIR) clean; fi
	rm -rf *.c *.h mt76-objs.mk fix-status .sources-* .fetch.*

.PHONY: modules clean
