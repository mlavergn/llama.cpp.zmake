###############################################
#
# Makefile
#
# Zig build system for llama.cpp.
#
# The sources are not modified. This directory sits outside them: they are
# the `llama_cpp` package in build.zig.zon, which zig build fetches on first
# use into zig-pkg/<hash>.
#
###############################################

.DEFAULT_GOAL := build

.PHONY: fetch pin srcdir build dist lib cli run clean distclean macos ios linux linux-x86_64 windows-x86_64 cuda xcframework ui server web ref verify

# Pinned deliberately. A port against a moving target does not converge.
#
# build.zig.zon holds the pin, as upstream's release tarball URL and its
# content hash; the tag is read back from that URL rather than repeated here.
# Re-pin with `make pin LLAMA_CPP_TAG=<tag>`.
LLAMA_CPP_TAG ?= $(shell sed -n 's|.*/archive/refs/tags/\(.*\)\.tar\.gz",$$|\1|p' build.zig.zon)
LLAMA_CPP_URL  = https://github.com/ggml-org/llama.cpp/archive/refs/tags/$(LLAMA_CPP_TAG).tar.gz

# Where Zig unpacks the pinned sources: zig-pkg/ beside build.zig, under the
# package hash. llama_cpp is the only dependency, so the only hash.
LLAMA_CPP_DIR := zig-pkg/$(shell sed -n 's/^ *\.hash = "\(.*\)",$$/\1/p' build.zig.zon)

# The platform targets: arm64 everywhere, and x86_64 on Linux and Windows.
# build.zig derives its whole configuration -- backends, source lists,
# feature-test macros -- from the triple, so these are the only knob the
# platform targets turn.
#
# Both Apple deployment targets are 26.0, the floor this project needs. Lower
# ones build -- llama-cli compiles and links at macOS 13.0 and 13.3 under
# Zig 0.17 -- but nothing has been run there.
MACOS_TARGET ?= aarch64-macos.26.0
IOS_TARGET   ?= aarch64-ios.26.0
LINUX_TARGET ?= aarch64-linux-gnu
LINUX_X86_TARGET ?= x86_64-linux-gnu
WINDOWS_X86_TARGET ?= x86_64-windows-gnu
X86_CPU ?= x86_64_v3

# iOS pins a CPU; the other arm64 targets do not need to.
#
# Zig's aarch64 baseline already implies DOTPROD and FP16_VECTOR_ARITHMETIC for
# macOS and Linux. build.zig makes the baseline the default CPU, so naming a
# triple for macOS changes no ggml kernel -- under Zig 0.17 "native" on an M5
# would add i8mm. The iOS baseline is bare NEON, which would drop the dotprod
# quant kernels entirely.
#
# apple_a18 targets the iPhone 17 Pro Max, whose SoC is the A19 Pro. Zig 0.16
# modelled Apple cores only up to apple_a18, so the A19 Pro could not be named
# (0.17 adds apple_a19; moving the pin is a separate decision); A18
# is its immediate predecessor and a strict subset, so the code generated here
# runs correctly on it and uses every feature ggml can consume. What is given
# up is A19-specific instruction scheduling, not instructions.
#
# What this buys over the old apple_a13 pin is MATMUL_INT8 -- i8mm, used at 12
# sites in ggml-cpu/arch/arm/quants.c and 15 in repack.cpp -- plus BF16 and
# SME/SME2, which ggml only reports rather than generates code for. Notably it
# does NOT enable SVE, which Apple cores do not implement; upstream's own
# apple_m4 variant spells that out as NOSVE (ggml-cpu/CMakeLists.txt:539).
#
# The cost is device coverage: this binary now requires an A18 or newer, i.e.
# iPhone 16 and later. It will not run on the A13-A17 devices iOS 26 supports.
IOS_CPU ?= apple_a18

# Passed to every platform target. Override to build unoptimized, e.g.
#   make linux RELEASE=
RELEASE ?= --release=fast

# The model `make cli` chats with.
#
# Looked for here first, then in the parent directory -- where it is when this
# checkout sits inside llamazig. A name given on the command line, e.g.
# MODEL=../Qwen3-0.6B-Q8_0.gguf, is used as is.
MODEL_NAME ?= Qwen3.5-2B-Q4_K_M.gguf
MODEL ?= $(or $(firstword $(wildcard $(MODEL_NAME) ../$(MODEL_NAME))),$(MODEL_NAME))

# VULKAN=1 adds ggml's Vulkan backend to any target below, e.g.
#   make lib VULKAN=1
# It needs glslc on PATH (or GLSLC=<path>), the Vulkan and SPIR-V headers
# (/usr/include on Linux; VULKAN_INCLUDE=<dir> elsewhere), and libvulkan to
# link llama-cli. The glslc and headers decide which C++ compiles, so build
# both sides of a comparison with the same ones. See build.zig, `-Dvulkan`.
VULKAN_FLAGS = $(if $(VULKAN),-Dvulkan) $(if $(GLSLC),-Dglslc=$(GLSLC)) \
               $(foreach d,$(VULKAN_INCLUDE),-Dvulkan-include=$(d))

# Fetch the sources this build compiles. Every zig build does this on its
# own; this is for fetching ahead of an offline build, or before `make ui`.
fetch:
	zig build --fetch

# Re-pin build.zig.zon to another release tag, e.g.
#   make pin LLAMA_CPP_TAG=v0.10.0
# build.zig's version, commit and build number are not derived from the
# sources and still have to be updated by hand.
pin:
	zig fetch --save=llama_cpp $(LLAMA_CPP_URL)

# Print the pinned sources' directory, for a CMake reference build of the
# same bytes (see CLAUDE.md, "How to verify a change").
srcdir: fetch
	@echo "$(abspath $(LLAMA_CPP_DIR))"

# Everything: ggml, libllama, and llama-cli.
build:
	zig build $(VULKAN_FLAGS)

# Optimized.
dist:
	zig build --release=fast $(VULKAN_FLAGS)

# ggml and libllama only.
lib:
	zig build lib $(VULKAN_FLAGS)

# Build llama-cli optimized and start an interactive chat with $(MODEL).
# Extra flags go in ARGS, e.g.
#   make cli MODEL=other.gguf ARGS="-c 4096"
cli:
	zig build cli $(RELEASE) $(VULKAN_FLAGS)
	./zig-out/bin/llama-cli -m $(MODEL) $(ARGS)

# Per-platform builds of llama-cli: arm64 everywhere, and x86_64 on Linux
# and Windows.
#
# Each installs to a prefix of its own so they can coexist -- a single
# zig-out would have them overwrite each other's llama-cli and libggml.a.

# macOS: Metal, Accelerate, subprocess. Requires the macosx SDK.
macos:
	zig build cli $(RELEASE) -Dtarget=$(MACOS_TARGET) -p zig-out/macos $(VULKAN_FLAGS)

# iOS: the same as macOS minus subprocess, which CMake turns off on mobile
# because spawning one is not sandbox-friendly. Requires the iphoneos SDK.
# The binary is unsigned and links no app bundle; it is a build artifact for
# embedding, not something to run from a shell.
ios:
	zig build cli $(RELEASE) -Dtarget=$(IOS_TARGET) -Dcpu=$(IOS_CPU) -p zig-out/ios $(VULKAN_FLAGS)

# Linux: CPU backend only. Cross-compiles from any host -- Zig ships glibc
# and its own libc++, so no sysroot is needed.
linux:
	zig build cli $(RELEASE) -Dtarget=$(LINUX_TARGET) -p zig-out/linux $(VULKAN_FLAGS)

# Linux on x86_64: the CPU backend's arch/x86 sources. A static build
# compiles one SIMD level; X86_CPU picks it, AVX2 (x86-64-v3) by default and
# x86_64_v4 for AVX-512.
linux-x86_64:
	zig build cli $(RELEASE) -Dtarget=$(LINUX_X86_TARGET) -Dcpu=$(X86_CPU) -p zig-out/linux-x86_64 $(VULKAN_FLAGS)

# Windows on x86_64: MinGW, the only Windows ABI Zig ships a libc for. The
# same arch/x86 sources and X86_CPU as Linux; CPU backend only.
windows-x86_64:
	zig build cli $(RELEASE) -Dtarget=$(WINDOWS_X86_TARGET) -Dcpu=$(X86_CPU) -p zig-out/windows-x86_64 $(VULKAN_FLAGS)

# CUDA: llama-cli with ggml's CUDA backend, for this machine (Linux, the
# host's architecture). The .cu files are compiled by the toolkit's nvcc with
# its default host compiler, g++, exactly as CMake compiles them -- the
# objects match a CMake build's byte for byte -- and the rest by Zig as
# usual. Needs the CUDA toolkit (CUDA_PATH=<dir>, default /usr/local/cuda)
# and g++.
#
# CUDA_ARCH picks the GPU architectures, in CMAKE_CUDA_ARCHITECTURES
# spelling. It defaults to 121a-real, the GB10 alone, because CMake's
# non-native default compiles every file for seven architectures; pass
# CUDA_ARCH= for that list, or e.g. CUDA_ARCH="86-real 89-real".
CUDA_ARCH ?= 121a-real
CUDA_FLAGS = -Dcuda $(foreach a,$(CUDA_ARCH),-Dcuda-arch=$(a)) $(if $(CUDA_PATH),-Dcuda-path=$(CUDA_PATH))

cuda:
	zig build cli $(RELEASE) $(CUDA_FLAGS) -p zig-out/cuda $(VULKAN_FLAGS)

# llama.xcframework from the stock sources: upstream's seven slices and
# bundle layout, the libraries built by build.zig, minimum OS 26.0. The same
# shape as llamazig's xcframework/, for comparing the two. Everything is in
# zig/xcframework/xcframework.mk; one slice is e.g.
#   make xcframework XCF_BUILDS=macos
# -> zig-out/xcframework/llama.xcframework
xcframework: fetch
	$(MAKE) -f zig/xcframework/xcframework.mk LLAMA_CPP_DIR=$(LLAMA_CPP_DIR)

# The web UI. upstream's CMake (scripts/ui-assets.cmake, LLAMA_BUILD_UI)
# stages ui/ (the chat app in apps/chat beside the lib/ packages it imports)
# in its build tree, runs `npm ci` and `npm run build` in apps/chat
# with the output directory and build number in the environment, then embeds
# the result. This is the npm half, staged in .ui/ so the checkout is never
# written to (npm writes node_modules and .svelte-kit beside its sources);
# `zig build -Dui=.ui/dist` embeds it (zig/ui_embed.zig). Needs node and npm.
UI_DIR       ?= .ui
UI_BUILD_NUM ?= b$(shell sed -n 's/^const build_number = \([0-9]*\);/\1/p' build.zig)
PORT         ?= 8080

ui: fetch
	mkdir -p $(UI_DIR)
	rsync -a --delete --exclude node_modules --exclude .svelte-kit --exclude dist $(LLAMA_CPP_DIR)/ui/ $(UI_DIR)/src/
	cd $(UI_DIR)/src/apps/chat && npm ci --no-audit --no-fund
	rm -rf $(UI_DIR)/dist
	cd $(UI_DIR)/src/apps/chat && LLAMA_UI_OUT_DIR="$(abspath $(UI_DIR))/dist" LLAMA_UI_VERSION=$(UI_BUILD_NUM) \
		LLAMA_BUILD_NUMBER=$(UI_BUILD_NUM) npm run build
	test -f $(UI_DIR)/dist/index.html

# llama-server, with the web UI embedded once `make ui` has built it and
# without one otherwise.
server:
	zig build server $(RELEASE) $(VULKAN_FLAGS) $(if $(wildcard $(UI_DIR)/dist/index.html),-Dui=$(UI_DIR)/dist)

# Build the UI and the server, serve $(MODEL) on $(PORT), and open the
# default browser on it once /health answers 200 (it answers 503 while the
# model loads). The server runs in the foreground; Ctrl-C stops it. The
# waiter gives up after five minutes or as soon as the server has exited.
OPEN ?= $(if $(filter Darwin,$(shell uname -s)),open,xdg-open)

web: ui server
	@( for i in $$(seq 1 600); do \
	     curl -sf -o /dev/null http://127.0.0.1:$(PORT)/health && { $(OPEN) http://127.0.0.1:$(PORT)/; exit 0; }; \
	     kill -0 $$$$ 2>/dev/null || exit 0; sleep 0.5; \
	   done ) & \
	exec ./zig-out/bin/llama-server -m $(MODEL) --port $(PORT) $(ARGS)

# The CMake reference: llama-cli built by upstream's CMake from the same
# pinned sources, configured as CLAUDE.md's "How to verify a change" gives it
# for macOS. Needs cmake (CMAKE=<path> for one not on PATH). Its banner's
# build number and commit come from this repository's git, which CMake finds
# above zig-pkg/; verify ignores that line.
REF_DIR ?= .ref
CMAKE   ?= cmake
# A bounded -j: CMake's Makefiles have hundreds of independent compiles, and a
# bare -j starts them all at once.
JOBS    ?= $(shell sysctl -n hw.logicalcpu 2>/dev/null || nproc 2>/dev/null || echo 4)

ref: fetch
	@test "$$(uname -s)" = Darwin || { echo "make ref: this is the macOS reference (Metal, Accelerate); see CLAUDE.md for other platforms"; exit 1; }
	mkdir -p $(REF_DIR)
	cd $(REF_DIR) && "$(CMAKE)" "$(abspath $(LLAMA_CPP_DIR))" -G "Unix Makefiles" \
	  -DCMAKE_SYSTEM_NAME=Darwin -DCMAKE_OSX_SYSROOT=macosx \
	  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0 \
	  -DCMAKE_BUILD_TYPE=Release -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON \
	  -DGGML_ACCELERATE=ON -DGGML_BLAS=OFF -DGGML_OPENMP=OFF -DGGML_NATIVE=OFF \
	  -DBUILD_SHARED_LIBS=OFF -DLLAMA_CURL=OFF
	$(MAKE) -C $(REF_DIR) -j$(JOBS) llama-cli

# Diff the tokens llama-cli generates against a reference build of the same
# sources (zig/verify.sh): greedy, fixed seed, three prompts, each on the GPU
# and the CPU by default (VERIFY_NGL). Fails on any difference, any non-zero
# exit, and any run that generated nothing. REF defaults to `make ref`'s.
REF        ?= $(REF_DIR)/bin/llama-cli
VERIFY_NGL ?= 99 0

verify:
	@test -x "$(REF)" || { echo "make verify: no reference llama-cli at $(REF); run 'make ref', or pass REF=<binary>"; exit 1; }
	zig build cli $(RELEASE) $(VULKAN_FLAGS)
	zig/verify.sh "$(REF)" zig-out/bin/llama-cli "$(MODEL)" $(VERIFY_NGL)

# Run llama-cli. Pass arguments with ARGS, e.g.
#   make run ARGS="-m model.gguf -p 'hello' -ngl 99"
run:
	zig build run -- $(ARGS)

# Remove build output, keeping the sources.
clean:
	rm -rf zig-out .zig-cache

# Also remove the fetched sources. The download stays in Zig's global cache,
# so the next build unpacks it again without the network.
distclean: clean
	rm -rf zig-pkg
