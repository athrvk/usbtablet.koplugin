# Makefile for kusbtab (Linux or WSL).
#
#   make            -> build/kusbtab (static 32-bit ARM, for the Kindle)
#   make native     -> build/kusbtab-native (PC build, only for --dump-descriptors)
#   make check      -> runs --dump-descriptors, the descriptor parse checker
#                      and the logic unit test (tests/logic_check.c) on the PC
#   make asan       -> the same PC programs built with ASan + UBSan, and run
#   make synthtest  -> native and qemu-arm `--synthetic --selftest` (3 s each)
#   make fifotest   -> FIFO integration test (tests/fifo_test.sh, test writer
#                      tests/fifo_feed.c) with the native and the ASan build
#   make plugin     -> copy build/kusbtab here and write helper.sha256 (the
#                      files one-tap start installs from the Kindle)
#   make clean
#
# Float ABI: the request was -mfloat-abi=soft, but this toolchain
# (arm-linux-gnueabihf, glibc) only ships hard-float headers and libc.a:
# "-mfloat-abi=soft" fails with "gnu/stubs-soft.h: No such file". Because the
# binary is STATIC it never calls into the Kindle's own libraries, so the
# float ABI only has to match the libc.a we link, which is hard-float.
# kusbtab.c itself uses no floating point at all. The Kindle kernel has
# CONFIG_VFP=y / CONFIG_VFPv3=y / CONFIG_NEON=y, so the VFP instructions glibc
# may contain (memcpy, setjmp) are supported. Hence: -mfloat-abi=hard
# -mfpu=vfpv3-d16 (the most conservative hard-float FPU setting).

CROSS    ?= arm-linux-gnueabihf-
WARN     := -Wall -Wextra -Wshadow
ARMFLAGS := -static -Os -march=armv7-a -mfpu=vfpv3-d16 -mfloat-abi=hard

all: build/kusbtab

build:
	mkdir -p build

build/kusbtab: kusbtab.c | build
	$(CROSS)gcc $(ARMFLAGS) $(WARN) -o $@ kusbtab.c
	$(CROSS)strip $@
	file $@

build/kusbtab-native: kusbtab.c | build
	gcc -O2 $(WARN) -o $@ kusbtab.c

native: build/kusbtab-native

build/ffs_parse_check: tests/ffs_parse_check.c kusbtab.c | build
	gcc -O2 $(WARN) -Wno-unused-function -o $@ tests/ffs_parse_check.c

build/logic_check: tests/logic_check.c kusbtab.c | build
	gcc -O2 $(WARN) -Wno-unused-function -o $@ tests/logic_check.c

logic: build/logic_check
	./build/logic_check

# PC build with AddressSanitizer + UBSan, for --dump-descriptors and the tests
SAN := -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer
asan: | build
	gcc $(SAN) $(WARN) -o build/kusbtab-asan kusbtab.c
	gcc $(SAN) $(WARN) -Wno-unused-function -o build/ffs_parse_check-asan tests/ffs_parse_check.c
	gcc $(SAN) $(WARN) -Wno-unused-function -o build/logic_check-asan tests/logic_check.c
	./build/kusbtab-asan --dump-descriptors >/dev/null
	./build/kusbtab-asan --synthetic --selftest --seconds 2 --synthetic-click-every 1 >/dev/null
	./build/ffs_parse_check-asan
	./build/logic_check-asan

check: build/kusbtab-native build/ffs_parse_check build/logic_check
	./build/kusbtab-native --dump-descriptors
	./build/ffs_parse_check
	./build/logic_check

build/fifo_feed: tests/fifo_feed.c | build
	gcc -O2 $(WARN) -o $@ tests/fifo_feed.c

synthtest: build/kusbtab-native build/kusbtab
	./build/kusbtab-native --synthetic --selftest --seconds 3 | tail -n 3
	qemu-arm ./build/kusbtab --synthetic --selftest --seconds 3 | tail -n 3

fifotest: build/kusbtab-native build/fifo_feed asan
	bash tests/fifo_test.sh ./build/kusbtab-native ./build/fifo_feed
	bash tests/fifo_test.sh ./build/kusbtab-asan ./build/fifo_feed


# Prebuilt helper files for one-tap start (run `make` first).
plugin:
	test -f build/kusbtab
	cp build/kusbtab .
	sha256sum kusbtab setup.sh restore.sh > helper.sha256
	cat helper.sha256

clean:
	rm -rf build

.PHONY: all native check clean logic asan synthtest fifotest plugin
