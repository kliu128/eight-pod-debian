# SPDX-License-Identifier: ISC
#
# Entry point used by DKMS (see dkms.conf) and for building by hand:
#
#   make KVER=6.12.117+deb13-arm64        # default: the running kernel
#
# kbuild itself reads the Kbuild file in this directory, not this Makefile.

KVER ?= $(shell uname -r)
KDIR ?= /lib/modules/$(KVER)/build

# Written by dkms-pre-build.sh once the sources for $(KVER) are in ./mt76.
# Under DKMS the PRE_BUILD step has already done that.
STAMP := .sources-$(KVER)

modules: $(STAMP)
	$(MAKE) -C $(KDIR) M=$(CURDIR) CONFIG_MT7663S=m modules

$(STAMP):
	./dkms-pre-build.sh $(KVER) $(KDIR)

clean:
	if [ -e mt7663s-objs.mk ]; then $(MAKE) -C $(KDIR) M=$(CURDIR) CONFIG_MT7663S=m clean; fi
	rm -rf mt76 mt7663s-objs.mk .sources-* .fetch.*

.PHONY: modules clean
