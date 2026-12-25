# sg-image -- the bootable Stained Glass OS image.
#
#   make image      build build/sg-image.raw
#   make boot-test  boot it headless in QEMU and run the Phase 0 gate
#   make test       both, in that order
#
# 'make image' needs network and either root or working user namespaces.
# 'make boot-test' needs qemu + OVMF, and is much faster with /dev/kvm.

SHELL       := /bin/bash
BUILD       := build
IMAGE       := $(BUILD)/sg-image.raw
SSH_KEY     := $(BUILD)/ssh/id_ed25519
EXTRA_TREE  := $(BUILD)/extra-tree
SG_SESSION  ?= ../sg-session
SG_WINE     ?= ../wine-sg
SG_COMPOSITOR ?= ../sg-compositor
SG_SHELL    ?= ../sg-shell
SG_OFFICE   ?= ../sg-office
SG_MAIL     ?= ../sg-mail

.PHONY: speech-model-deb-test image-current-test desktop-deb desktop-test keyring-test keyring-reset-test netlock-test firewall-test gtk-scale-debs gtk-scale-test surface-test boot-layout-test image-deps-test thunderbird-deb thunderbird-test thunderbird-test-mutants davmail-deb davmail-pkg davmail-test davmail-test-mutants mono-config-test mono-fork-test wpf-flow-test wpf-dpi-test wpf-print-test mono-deb gecko-deb gecko-test gtk-deb gtk-theme-test dymo-deb dymo-print-test splash boot-time-test print-test net-test fileaccess-test token-test procagent-test elevate-test elevated-test policy-test privilege-test addons speech apps apps-deb apps-test update-test repo repo-check publish lab-password compositor-deb shell-deb office-deb mail-deb all image boot-test multiuser-test d3d-test test deps sshkey staged-debs session-deb wine-deb d3d d3d-deb dcomp-test dcomp-refresh-test ctxstate-test videodecode-test d3d9-test surface-handle-test keyedmutex-test d3d12share-test sharedflush-test sharedopen-test programmemory-test wpf-d3dimage-test contextlock-test d3d-patchrev upgrade-order-test clean distclean

all: image

# --- inputs ----------------------------------------------------------------

# A throwaway key for lab access. Generated, never committed, and never put in
# the image: the gates hand it to their VMs as a systemd credential (QEMU
# -smbios type=11, ssh.authorized_keys.root), so a released image or ISO
# accepts no key and runs no ssh server (mkosi.extra's ssh.service.d).
sshkey: $(SSH_KEY)
$(SSH_KEY):
	@mkdir -p $(dir $@)
	ssh-keygen -t ed25519 -N '' -C 'sg-image boot gate (test only)' -f $@
	@echo "ssh key ready: $@"

# Everything ships as a .deb. Build them from the sibling checkouts and drop
# them where the image build will pick them up.
#
# staged-debs is what image depends on; it clears the staging directory once,
# then each package target adds to it.
staged-debs: $(SSH_KEY) lab-password
	@mkdir -p $(EXTRA_TREE)/opt/sg-packages
	@rm -f $(EXTRA_TREE)/opt/sg-packages/*.deb
	$(MAKE) wine-deb compositor-deb shell-deb session-deb office-deb mail-deb
	@# The source each package was built from (repo/build-repo.sh publishes it
	@# beside the .deb): a rebuild of an unchanged, already-published version
	@# keeps the published build instead of being refused.
	@for p in wine-sg:$(SG_WINE) sg-compositor:$(SG_COMPOSITOR) sg-shell:$(SG_SHELL) sg-office:$(SG_SHELL) sg-pdf:$(SG_SHELL) sg-session:$(SG_SESSION) sg-office-editors:$(SG_OFFICE) sg-mail:$(SG_MAIL); do \
	  d=$${p#*:}; [ -d "$$d" ] || continue; c=$$(git -C $$d rev-parse HEAD); \
	  git -C $$d diff --quiet HEAD -- . 2>/dev/null || c=$$c-dirty; \
	  echo "$${p%%:*} $$c"; done > $(EXTRA_TREE)/opt/sg-packages/SOURCES
	@echo "staged for the image:"; ls -1 $(EXTRA_TREE)/opt/sg-packages/

# wine-sg is the reason this image can run 32-bit Windows applications without
# i386 multiarch. The first build takes about 12 minutes; later ones are
# incremental, since wine-sg keeps its object tree.
wine-deb:
	@test -d $(SG_WINE) || { \
		echo "wine-sg checkout not found at $(SG_WINE)."; \
		echo "clone it beside this repo, or set SG_WINE=/path/to/wine-sg"; \
		exit 1; }
	$(MAKE) -C $(SG_WINE) deb
	@mkdir -p $(EXTRA_TREE)/opt/sg-packages
	@# The newest version only. Copying every wine-sg_*.deb beside the checkout
	@# made dpkg unpack them all in glob order, and 10.0-9 sorts after 10.0-11:
	@# images shipped an old Wine, silently.
	@cp "$$(ls $(SG_WINE)/../wine-sg_*_amd64.deb | sort -V | tail -1)" $(EXTRA_TREE)/opt/sg-packages/

session-deb:
	@test -d $(SG_SESSION) || { \
		echo "sg-session checkout not found at $(SG_SESSION)."; \
		echo "clone it beside this repo, or set SG_SESSION=/path/to/sg-session"; \
		exit 1; }
	$(MAKE) -C $(SG_SESSION) deb
	@mkdir -p $(EXTRA_TREE)/opt/sg-packages
	@# The newest build, by name and architecture. sg-session became
	@# Architecture: any; a glob for the old _all package would silently ship a
	@# stale build left in the parent directory.
	@cp "$$(ls -t $(SG_SESSION)/../sg-session_*_amd64.deb | head -1)" $(EXTRA_TREE)/opt/sg-packages/

shell-deb:
	@test -d $(SG_SHELL) || { \
		echo "sg-shell checkout not found at $(SG_SHELL)."; \
		echo "clone it beside this repo, or set SG_SHELL=/path/to/sg-shell"; \
		exit 1; }
	$(MAKE) -C $(SG_SHELL) deb
	@mkdir -p $(EXTRA_TREE)/opt/sg-packages
	@cp "$$(ls -t $(SG_SHELL)/../sg-shell_*_all.deb | head -1)" $(EXTRA_TREE)/opt/sg-packages/
	@# SG Office (built from sg-shell's source): its programs, Get SG Office and
	@# its registrations -- no LibreOffice binary (users fetch that themselves)
	@cp "$$(ls -t $(SG_SHELL)/../sg-office_*_all.deb | head -1)" $(EXTRA_TREE)/opt/sg-packages/
	@# SG PDF (built from sg-shell's source, sg-session depends on it)
	@cp "$$(ls -t $(SG_SHELL)/../sg-pdf_*_all.deb | head -1)" $(EXTRA_TREE)/opt/sg-packages/

# SG Office's editors (package sg-office-editors, based on ONLYOFFICE): built
# from source by the sg-office repository's debian/rules -- its engines in a
# rootless trixie build root, niced, -j3; a first build takes hours, later ones
# are incremental (its build trees live under /var/tmp/sgoffice) -- then its
# package gate: the .deb installed into a scratch root and the program's gate
# run as installed. sg-shell's sg-office depends on it.
# SG_NO_OFFICE=1 (CI: the editors take hours to build) leaves SG Office out.
# The editors deb of the checkout's version is reused when it is already
# built (every sg-office commit bumps its changelog): the build takes hours
# and nearly ran the host out of memory when a release re-ran it for nothing.
# SG_OFFICE_REBUILD=1 builds it anyway.
# no editors, and sg-shell's sg-office package, which needs them, unstaged.
# sg-session depends on sg-office and sg-mail (so machines installed before
# them get them with an update); an image built without one (SG_NO_OFFICE,
# SG_NO_MAIL: CI) stages an empty placeholder of that name so the staged
# packages still install. $(1): the package. Never published: release.sh
# builds both for real.
define placeholder_deb
	d=$$(mktemp -d) && mkdir -p "$$d/DEBIAN" && \
	printf 'Package: %s\nVersion: 0~placeholder\nArchitecture: all\nMaintainer: Stained Glass OS <dev@stained-glass.example>\nDescription: placeholder: %s left out of this image\n' $(1) $(1) > "$$d/DEBIAN/control" && \
	mkdir -p $(EXTRA_TREE)/opt/sg-packages && \
	dpkg-deb --root-owner-group -b "$$d" $(EXTRA_TREE)/opt/sg-packages/$(1)_0~placeholder_all.deb >/dev/null && rm -rf "$$d"
endef

office-deb:
	@if [ "$(SG_NO_OFFICE)" = 1 ]; then \
		rm -f $(EXTRA_TREE)/opt/sg-packages/sg-office_*.deb; \
		$(call placeholder_deb,sg-office); \
		echo "SG_NO_OFFICE=1: SG Office left out of this image"; exit 0; fi; \
	test -d $(SG_OFFICE) || { \
		echo "sg-office checkout not found at $(SG_OFFICE)."; \
		echo "clone it beside this repo, or set SG_OFFICE=/path/to/sg-office"; \
		echo "(or SG_NO_OFFICE=1 for an image without SG Office)"; \
		exit 1; }; \
	ver=$$(dpkg-parsechangelog -l $(SG_OFFICE)/debian/changelog -SVersion) && \
	deb=$(SG_OFFICE)/../sg-office-editors_$${ver}_amd64.deb && \
	if [ -f "$$deb" ] && [ "$(SG_OFFICE_REBUILD)" != 1 ]; then \
		echo "sg-office-editors $$ver already built: reusing $$deb (SG_OFFICE_REBUILD=1 rebuilds)"; \
	else \
		$(MAKE) -C $(SG_OFFICE) deb && $(MAKE) -C $(SG_OFFICE) test-deb; \
	fi && test -f "$$deb" && \
	mkdir -p $(EXTRA_TREE)/opt/sg-packages && \
	rm -f $(EXTRA_TREE)/opt/sg-packages/sg-office-editors_*.deb && \
	cp "$$deb" $(EXTRA_TREE)/opt/sg-packages/

# SG Mail (package sg-mail): Stained Glass OS's mail and calendar, our window
# (a Thunderbird extension, a launcher) on Debian's unmodified Thunderbird,
# which mkosi.conf installs. Nothing to compile: the package is the extension
# zipped and laid out. Its launcher gate runs here (seconds); its Thunderbird
# gates (make -C ../sg-mail test: a test root with Dovecot, Radicale and an
# SMTP stand-in, about twenty minutes) are the developer's.
# SG_NO_MAIL=1 leaves it out.
mail-deb:
	@if [ "$(SG_NO_MAIL)" = 1 ]; then \
		rm -f $(EXTRA_TREE)/opt/sg-packages/sg-mail_*.deb; \
		$(call placeholder_deb,sg-mail); \
		echo "SG_NO_MAIL=1: SG Mail left out of this image"; exit 0; fi; \
	test -d $(SG_MAIL) || { \
		echo "sg-mail checkout not found at $(SG_MAIL)."; \
		echo "clone it beside this repo, or set SG_MAIL=/path/to/sg-mail"; \
		echo "(or SG_NO_MAIL=1 for an image without SG Mail)"; \
		exit 1; }; \
	ver=$$(dpkg-parsechangelog -l $(SG_MAIL)/debian/changelog -SVersion) && \
	sh $(SG_MAIL)/test/launcher-gate.sh >/dev/null && \
	$(MAKE) -C $(SG_MAIL) deb && \
	deb=$(SG_MAIL)/../sg-mail_$${ver}_all.deb && test -f "$$deb" && \
	mkdir -p $(EXTRA_TREE)/opt/sg-packages && \
	rm -f $(EXTRA_TREE)/opt/sg-packages/sg-mail_*.deb && \
	cp "$$deb" $(EXTRA_TREE)/opt/sg-packages/

compositor-deb:
	@test -d $(SG_COMPOSITOR) || { \
		echo "sg-compositor checkout not found at $(SG_COMPOSITOR)."; \
		echo "clone it beside this repo, or set SG_COMPOSITOR=/path/to/sg-compositor"; \
		exit 1; }
	$(MAKE) -C $(SG_COMPOSITOR) deb
	@mkdir -p $(EXTRA_TREE)/opt/sg-packages
	@cp "$$(ls -t $(SG_COMPOSITOR)/../sg-compositor_*_amd64.deb | head -1)" $(EXTRA_TREE)/opt/sg-packages/

# The lab user's password. Generated per build into build/ (gitignored, like
# the ssh key) and never committed; only its SHA-512 crypt hash enters the
# image, and mkosi.postinst.chroot deletes that after applying it. The boot
# gate reads the password from here to log in through the real login screen.
# Lower-case letters and digits only, so the gate can type it as plain keys.
LAB_PASSWORD := $(BUILD)/lab-password
$(LAB_PASSWORD):
	@mkdir -p $(dir $@)
	@umask 077; head -c 64 /dev/urandom | tr -dc 'a-z0-9' | head -c 20 > $@
	@echo "lab password generated: $@"

lab-password: $(LAB_PASSWORD)
	@mkdir -p $(EXTRA_TREE)/root
	@umask 077; openssl passwd -6 -stdin < $(LAB_PASSWORD) > $(EXTRA_TREE)/root/.sg-lab-password-hash

# --- Direct3D --------------------------------------------------------------

# DXVK and VKD3D-Proton, as upstream PE DLLs.
#
# Not Debian's dxvk packages: those ship `.dll.so` ELF builtins laid out for an
# old-WoW64 Wine, which this image does not have. VKD3D-Proton was never
# packaged at all. Upstream ships exactly the right shape -- PE DLLs in x64 and
# x32/x86 -- so they are fetched and staged rather than built.
#
# Each staged payload's stamp depends on this Makefile, so changing a pinned
# version or hash re-stages it; without that, a version bump was silently
# ignored and the old payload shipped.
#
# Versions and hashes are pinned. A release that does not match its hash is a
# build failure, not a warning: this is third-party binary code going into an
# image people log into.
VKD3D_VERSION := 3.0.1
VKD3D_SHA256  := 3cf2315522af5e43605ef6d3c41dad91387040bf97199934f3f7ab76caaa2f0c
DXVK_VERSION  := 3.1.1
DXVK_SHA256   := 40565b4a724aadc4433fa4e010b4b23916d9b1f1baeee64e17186db94f54e608
# DXVK's dxgi.dll and d3d11.dll are rebuilt from this commit of the tag with
# dxvk/patches (swap chains for composition: Qt Quick and Chromium windows
# were black under DXVK; context states Chromium's WebGPU asks for); the rest
# of DXVK is the release above.
DXVK_COMMIT   := b1a1c99ab52b687cf950d62c88bc2fa316b41663
# ICU for Windows programs (Windows 10 has it in System32: icuuc.dll, icuin.dll,
# icu.dll -- Qt 6's Windows builds and winget use it), built with mingw-w64 from
# Debian's ICU source (icu/build-icu.sh), in the same package.
ICU_VERSION   := 76.1
# our build's revision: raised when icu/build-icu.sh changes what is built (1:
# res_index without the locales .NET cannot use), so sg-d3d's version changes
ICU_SGREV     := 1
ICU_SHA256    := dfacb46bfe4747410472ce3e1144bf28a102feeaa4e3875bac9b4c6cf30f4f3e
ICU_URL       := https://deb.debian.org/debian/pool/main/i/icu/icu_$(ICU_VERSION).orig.tar.gz

# Staged here and packaged as sg-d3d (d3d-deb/build-deb.sh), installed in the
# image and published on the apt site: installed machines get a fixed DXVK
# with their updates, not only machines made from a new image.
D3D_DIR   := $(BUILD)/d3d-payload
# Our DXVK's revision in sg-d3d's version: when dxvk/patches last changed (UTC,
# minutes), then their hash. The time puts each new build above the last --
# the hash alone did not (sg9302f260 sorts below sg21616153: apt kept the old
# DXVK, release 616).
D3D_PATCHREV = printf '%s.%s' "$$(TZ=UTC git log -1 --format=%cd --date=format-local:%Y%m%d%H%M -- dxvk/patches)" \
	"$$(cat dxvk/patches/*.patch | sha256sum | cut -c1-8)"
D3D_CACHE := $(BUILD)/d3d-cache

d3d: $(D3D_DIR)/VERSION

$(D3D_DIR)/VERSION: Makefile dxvk/build-dxgi.sh $(wildcard dxvk/patches/*.patch) icu/build-icu.sh
	@rm -rf $(EXTRA_TREE)/opt/sg-d3d
	@mkdir -p $(D3D_CACHE) $(D3D_DIR)
	@rm -rf $(D3D_DIR)/dxvk $(D3D_DIR)/vkd3d-proton $(D3D_DIR)/icu
	@set -e; \
	v=$(D3D_CACHE)/vkd3d-proton-$(VKD3D_VERSION).tar.zst; \
	d=$(D3D_CACHE)/dxvk-$(DXVK_VERSION).tar.gz; \
	[ -f $$v ] || curl -sSL --retry 3 -o $$v \
	  https://github.com/HansKristian-Work/vkd3d-proton/releases/download/v$(VKD3D_VERSION)/vkd3d-proton-$(VKD3D_VERSION).tar.zst; \
	[ -f $$d ] || curl -sSL --retry 3 -o $$d \
	  https://github.com/doitsujin/dxvk/releases/download/v$(DXVK_VERSION)/dxvk-$(DXVK_VERSION).tar.gz; \
	echo "$(VKD3D_SHA256)  $$v" | sha256sum -c - ; \
	echo "$(DXVK_SHA256)  $$d" | sha256sum -c - ; \
	tmp=$$(mktemp -d); \
	tar --zstd -C $$tmp -xf $$v; \
	tar -C $$tmp -xzf $$d; \
	mkdir -p $(D3D_DIR)/vkd3d-proton $(D3D_DIR)/dxvk; \
	cp -r $$tmp/vkd3d-proton-$(VKD3D_VERSION)/x64 $$tmp/vkd3d-proton-$(VKD3D_VERSION)/x86 $(D3D_DIR)/vkd3d-proton/; \
	cp -r $$tmp/dxvk-$(DXVK_VERSION)/x64 $$tmp/dxvk-$(DXVK_VERSION)/x32 $(D3D_DIR)/dxvk/; \
	rm -rf $$tmp
	@cp licenses/vkd3d-proton.LICENSE $(D3D_DIR)/vkd3d-proton/LICENSE
	@cp licenses/dxvk.LICENSE $(D3D_DIR)/dxvk/LICENSE
	@dxvk/build-dxgi.sh $(DXVK_VERSION) $(DXVK_COMMIT) $(abspath $(D3D_CACHE)) $(abspath $(D3D_DIR)/dxvk)
	@set -e; \
	i=$(D3D_CACHE)/icu_$(ICU_VERSION).orig.tar.gz; \
	[ -f $$i ] || curl -sSL --retry 3 -o $$i $(ICU_URL); \
	echo "$(ICU_SHA256)  $$i" | sha256sum -c - ; \
	c=$(D3D_CACHE)/icu-$(ICU_VERSION)-$$(sha256sum icu/build-icu.sh | cut -c1-8); \
	[ -f $$c/x86_64/icuuc.dll ] || { rm -rf $$c; icu/build-icu.sh $$i $$c x86_64; }; \
	mkdir -p $(D3D_DIR)/icu/x64; \
	cp $$c/x86_64/*.dll $(D3D_DIR)/icu/x64/; \
	cp licenses/icu.LICENSE $(D3D_DIR)/icu/LICENSE
	@r=$$($(D3D_PATCHREV)); case $$r in .*) echo "d3d: no commit time for dxvk/patches (not a git checkout?)" >&2; exit 1;; esac; \
	  echo "vkd3d-proton $(VKD3D_VERSION), dxvk $(DXVK_VERSION)+sg$$r, icu $(ICU_VERSION)+sg$(ICU_SGREV)" > $@
	@echo "staged D3D: $$(cat $@)"

# sg-d3d's DXVK part, as the payload's VERSION gets it (test/upgrade-order-test.sh)
d3d-patchrev:
	@$(D3D_PATCHREV); echo

# The package, beside the other staged debs (staged-debs clears them first).
d3d-deb: staged-debs d3d
	d3d-deb/build-deb.sh $(D3D_DIR) $(EXTRA_TREE)/opt/sg-packages
	@echo "sg-d3d $$( { cat d3d-deb/build-deb.sh $(D3D_DIR)/VERSION; } | sha256sum | cut -c1-40)" \
	  >> $(EXTRA_TREE)/opt/sg-packages/SOURCES

# A composition swap chain made through our DXVK shows in its window (host
# test; WINE= a current wine-sg: DirectComposition is wine-sg's).
dcomp-test: d3d
	@test/dcomp-test.sh

# Composition swap chains stay shown after DirectComposition paints their
# window, and 16-bit float ones are drawn (dxvk/patches/0003; Paint.NET's
# canvas and lists were black). Host test, as dcomp-test.
dcomp-refresh-test: d3d
	@test/dcomp-refresh-test.sh

# Context states Chromium's WebGPU asks for (dxvk/patches/0002).
ctxstate-test: d3d
	@test/ctxstate-test.sh

# Direct3D 9 through the DXVK built here (sg-d3d builds d3d9.dll from source since dxvk/patches/0010,
# DXVA2 video decoders): clear, draw, an NV12 surface, a P010 one (0013), present, 64- and 32-bit. Host test.
d3d9-test: d3d
	@test/d3d9-test.sh

# Direct3D 11 video decoders on Vulkan Video (dxvk/patches/0006): H.264 clips
# decoded through D3D11VA by an FFmpeg built here for the test (never shipped),
# bit for bit the software decoder's frames. Host test; needs a GPU whose
# Vulkan driver decodes H.264, skips without.
FFMPEG_TEST_VERSION := 7.1.1
FFMPEG_TEST_SHA256  := 733984395e0dbbe5c046abda2dc49a5544e7e0e1e2366bba849222ae9e3a03b1
FFMPEG_TEST_URL     := https://ffmpeg.org/releases/ffmpeg-$(FFMPEG_TEST_VERSION).tar.xz
videodecode-test: d3d
	@mkdir -p $(D3D_CACHE)
	@t=$(D3D_CACHE)/ffmpeg-$(FFMPEG_TEST_VERSION).tar.xz; \
	[ -f $$t ] || { curl -sSL --retry 3 -o $$t.part $(FFMPEG_TEST_URL) && echo "$(FFMPEG_TEST_SHA256)  $$t.part" | sha256sum -c - >/dev/null && mv $$t.part $$t; }; \
	c=$(D3D_CACHE)/ffmpeg-d3d11va-$(FFMPEG_TEST_VERSION)-$$(sha256sum test/ffmpeg-d3d11va-build.sh | cut -c1-8); \
	[ -f $$c/ffmpeg.exe ] || test/ffmpeg-d3d11va-build.sh $$t $$c; \
	FFMPEG_D3D11VA=$$c/ffmpeg.exe test/videodecode-test.sh

# A composition swap chain for a DirectComposition surface handle through DXVK
# (dxvk/patches/0004): Windows Terminal's pane was black. Host test, as dcomp-test.
surface-handle-test: d3d
	@test/surface-handle-test.sh

# A texture shared between two processes under its keyed mutex shows each the
# other's drawing (dxvk/patches/0014, 0015: Sigil's Qt WebEngine preview was
# black). Host test, as dcomp-test: lavapipe, and a hardware driver if any.
keyedmutex-test: d3d
	@test/keyedmutex-test.sh

# A Direct3D 11 texture read by Direct3D 12 in another process (Qt's D3D12
# renderer taking Chromium's frames): dxvk/patches/0014. Host test, as above.
d3d12share-test: d3d
	@test/d3d12share-test.sh

# What a device wrote to a texture shared without a keyed mutex is what another
# device reads after the writer's Flush (dxvk/patches/0017: Sigil's preview was one
# frame behind). Host test, as above.
sharedflush-test: d3d
	@test/sharedflush-test.sh

# A shared texture keeps its contents when another device opens it
# (dxvk/patches/0020: Direct3D 9 wiped it). Host test, as above.
sharedopen-test: d3d
	@test/sharedopen-test.sh

# Direct3D 9Ex textures on the program's own memory (dxvk/patches/0021: WPF's
# D3DImage stayed empty). Host test, as above.
programmemory-test: d3d
	@test/programmemory-test.sh

# WPF's D3DImage shows what Direct3D 9 and 11 drew (dxvk/patches/0020, 0021).
# Host test; needs a Wine Mono (make mono-deb, or the installed one).
wpf-d3dimage-test: d3d
	@test/wpf-d3dimage-test.sh

# Calls on the Direct3D 11 context wait for its lock (dxvk/patches/0022: swapping
# the context state did not, and crashed Paint.NET). Host test, as above.
contextlock-test: d3d
	@test/contextlock-test.sh

# A new build sorts above the published one; publish refuses one that does not
# (sg-d3d 616: a hash-only version apt took for a downgrade).
upgrade-order-test:
	@test/upgrade-order-test.sh

# --- bundled Windows applications -------------------------------------------

# PowerShell 7 and CPython, as upstream's own Windows builds. sg-session's
# sg-install-apps copies them into the prefix's Program Files, puts them on the
# machine PATH and in the Start menu; sg-apps-check is the gate.
#
# PowerShell is MIT and ships its LICENSE.txt and ThirdPartyNotices.txt; Python
# is the PSF licence and ships LICENSE.txt. Both stay with the payload.
#
# Python comes from python.org's NuGet package, not its installer: the
# installer is a WiX bootstrapper that would have to run silently under Wine at
# first boot, while the NuGet package is the complete install layout (stdlib,
# pip, venv) meant for exactly this kind of installer-free deployment.
#
# Versions and hashes are pinned, and a mismatch fails the build -- as for D3D.
PWSH_VERSION   := 7.6.6
PWSH_SHA256    := 02fe458be20493fbdf43f61ea20610b811ee6c738ab1676c61b9cfcd1a33c860
PYTHON_VERSION := 3.14.7
PYTHON_SHA256  := 46a4da5529a92d18ff894911f6e6033a8253198d705b8161bf28c9123c87d46b

APPS_DIR   := $(BUILD)/apps-payload
APPS_CACHE := $(BUILD)/apps-cache

apps: $(APPS_DIR)/VERSION

$(APPS_DIR)/VERSION: Makefile
	@mkdir -p $(APPS_CACHE) $(APPS_DIR)
	@rm -rf $(APPS_DIR)/powershell $(APPS_DIR)/python
	@set -e; \
	p=$(APPS_CACHE)/PowerShell-$(PWSH_VERSION)-win-x64.zip; \
	y=$(APPS_CACHE)/python-$(PYTHON_VERSION).nupkg; \
	[ -f $$p ] || curl -sSL --retry 3 -o $$p \
	  https://github.com/PowerShell/PowerShell/releases/download/v$(PWSH_VERSION)/PowerShell-$(PWSH_VERSION)-win-x64.zip; \
	[ -f $$y ] || curl -sSL --retry 3 -o $$y \
	  https://www.nuget.org/api/v2/package/python/$(PYTHON_VERSION); \
	echo "$(PWSH_SHA256)  $$p" | sha256sum -c - ; \
	echo "$(PYTHON_SHA256)  $$y" | sha256sum -c - ; \
	tmp=$$(mktemp -d); \
	unzip -q $$p -d $(APPS_DIR)/powershell; \
	unzip -q $$y 'tools/*' -d $$tmp; \
	mv $$tmp/tools $(APPS_DIR)/python; \
	rm -rf $$tmp; \
	chmod -R u=rwX,go=rX $(APPS_DIR)/powershell $(APPS_DIR)/python
	@echo "$(PYTHON_VERSION)" > $(APPS_DIR)/python/SG_VERSION
	@echo "powershell $(PWSH_VERSION), python $(PYTHON_VERSION)" > $@
	@echo "staged apps: $$(cat $@)"

# ...as the package sg-apps (apps-deb/build-deb.sh): images install it with
# the other packages, and installed and converted machines get it from apt.
# An older build's loose copy in the extra tree must not ship beside it.
apps-deb: staged-debs apps
	@rm -rf $(EXTRA_TREE)/opt/sg-apps
	apps-deb/build-deb.sh $(APPS_DIR) $(EXTRA_TREE)/opt/sg-packages
	@echo "sg-apps $$( { cat apps-deb/build-deb.sh $(APPS_DIR)/VERSION; echo $(PWSH_SHA256) $(PYTHON_SHA256); } | sha256sum | cut -c1-40)" \
	  >> $(EXTRA_TREE)/opt/sg-packages/SOURCES

# --- Wine's .NET Framework and HTML engine ------------------------------------

# Wine Mono (a .NET Framework implementation) and Wine Gecko (the HTML engine
# behind mshtml), at exactly the versions wine-sg's Wine expects. Without them
# every .NET Framework program fails and anything that embeds HTML -- installers,
# help, sign-in pages -- shows nothing.
#
# Packaged (sg-wine-mono, sg-wine-gecko), unpacked as Linux distributions
# ship them, not as MSIs: Wine finds
# /usr/share/wine/mono/wine-mono-<ver> and /usr/share/wine/gecko/wine-gecko-<ver>-<arch>
# and runs them in place. Nothing is installed per prefix beyond Mono's small
# support files, one root-owned read-only copy serves every prefix and user --
# not even SYSTEM can modify it -- and nothing can be half-installed. (The MSI
# route was tried first: Gecko installs lazily, on first use of mshtml, so the
# image booted with Mono installed and Gecko not.)
#
# Both Gecko architectures: 32-bit programs use the 32-bit engine. Hashes are
# pinned; Wine's own addons.c pins only the MSIs, so these are the tarballs'
# measured on download from dl.winehq.org. Licences: Wine Mono is MIT, with some
# components under their own free licences; Wine Gecko is MPL-2.0.
#
# Wine Mono is our build of it: upstream 9.4.0 with mono/patches (what the
# athenaNet Device Manager and SQL Server Compact need, WPF's flow layout for
# rich text; mono/patches/README),
# built by mono/build-wine-mono.sh and served from the project's server. The
# upstream tarball (dl.winehq.org, sha256 fd772219...bf13858) is what it
# replaces; test/mono-fork-test.sh tells them apart.
MONO_VERSION       := 9.4.0
MONO_BUILD         := sg43
MONO_URL           := https://freesoft.page/addons/wine-mono-$(MONO_VERSION)-$(MONO_BUILD)-x86.tar.xz
MONO_SHA256        := bc072737b2faf261abe728215418dee18a1637794ee5af14c5f46a39c10ba416
GECKO_VERSION      := 2.47.4
GECKO_X86_SHA256   := 2cfc8d5c948602e21eff8a78613e1826f2d033df9672cace87fed56e8310afb6
GECKO_X64_SHA256   := fd88fc7e537d058d7a8abf0c1ebc90c574892a466de86706a26d254710a82814

ADDONS_DIR   := $(EXTRA_TREE)/usr/share/wine
ADDONS_CACHE := $(BUILD)/addons-cache

# Both are packages now (sg-wine-mono, sg-wine-gecko), so updates carry them
# (David 2026-10-01: every update arrives through apt). An older build's loose
# copies must not stay in the extra tree beside them.
addons:
	@rm -rf $(ADDONS_DIR)/mono $(ADDONS_DIR)/gecko $(ADDONS_DIR)/.sg-addons

# Wine Gecko as the Debian package sg-wine-gecko (gecko/build-deb.sh):
# upstream's tarballs, both architectures, unmodified.
GECKO_X86_TARBALL := $(ADDONS_CACHE)/wine-gecko-$(GECKO_VERSION)-x86.tar.xz
GECKO_X64_TARBALL := $(ADDONS_CACHE)/wine-gecko-$(GECKO_VERSION)-x86_64.tar.xz
GECKO_ROOT        := $(BUILD)/gecko-deb-root

$(GECKO_X86_TARBALL):
	@mkdir -p $(ADDONS_CACHE)
	curl -sSL --retry 3 -o $@.part https://dl.winehq.org/wine/wine-gecko/$(GECKO_VERSION)/$(notdir $@)
	echo "$(GECKO_X86_SHA256)  $@.part" | sha256sum -c -
	mv $@.part $@

$(GECKO_X64_TARBALL):
	@mkdir -p $(ADDONS_CACHE)
	curl -sSL --retry 3 -o $@.part https://dl.winehq.org/wine/wine-gecko/$(GECKO_VERSION)/$(notdir $@)
	echo "$(GECKO_X64_SHA256)  $@.part" | sha256sum -c -
	mv $@.part $@

gecko-deb: staged-debs $(GECKO_X86_TARBALL) $(GECKO_X64_TARBALL)
	@echo "$(GECKO_X86_SHA256)  $(GECKO_X86_TARBALL)" | sha256sum -c - >/dev/null
	@echo "$(GECKO_X64_SHA256)  $(GECKO_X64_TARBALL)" | sha256sum -c - >/dev/null
	gecko/build-deb.sh $(GECKO_VERSION) $(GECKO_X86_TARBALL) $(GECKO_X64_TARBALL) $(EXTRA_TREE)/opt/sg-packages
	@echo "sg-wine-gecko $$( { echo $(GECKO_X86_SHA256) $(GECKO_X64_SHA256); cat gecko/build-deb.sh; } | sha256sum | cut -c1-40)" \
	  >> $(EXTRA_TREE)/opt/sg-packages/SOURCES

# The package's tree, for the gate below (no other package is built)
$(GECKO_ROOT)/.done: $(GECKO_X86_TARBALL) $(GECKO_X64_TARBALL) gecko/build-deb.sh
	@rm -rf $(GECKO_ROOT) $(BUILD)/gecko-deb
	gecko/build-deb.sh $(GECKO_VERSION) $(GECKO_X86_TARBALL) $(GECKO_X64_TARBALL) $(BUILD)/gecko-deb
	dpkg-deb -x $(BUILD)/gecko-deb/sg-wine-gecko_*_all.deb $(GECKO_ROOT)
	@touch $@

# mshtml renders HTML with the packaged engine, 32- and 64-bit.
gecko-test: $(GECKO_ROOT)/.done
	SG_GECKO_DIR=$(GECKO_ROOT)/usr/share/wine/gecko sh test/gecko-test.sh

# Wine Mono as the Debian package sg-wine-mono (mono/build-deb.sh): installed
# in the image and published on the apt site, so machines installed before a
# Mono fix get it with their updates (sg-session depends on it). Rebuilt every
# time (staged-debs clears the staging directory); the tarball is cached.
MONO_TARBALL := $(ADDONS_CACHE)/wine-mono-$(MONO_VERSION)-$(MONO_BUILD)-x86.tar.xz
MONO_ROOT    := $(BUILD)/mono-deb-root

$(MONO_TARBALL):
	@mkdir -p $(ADDONS_CACHE)
	curl -sSL --retry 3 -o $@.part $(MONO_URL)
	echo "$(MONO_SHA256)  $@.part" | sha256sum -c -
	mv $@.part $@

mono-deb: staged-debs $(MONO_TARBALL)
	@echo "$(MONO_SHA256)  $(MONO_TARBALL)" | sha256sum -c - >/dev/null
	mono/build-deb.sh $(MONO_TARBALL) $(EXTRA_TREE)/opt/sg-packages
	@# Its source: the tarball, the fixes and the packaging script.
	@echo "sg-wine-mono $$( { echo $(MONO_SHA256); cat mono/mono-fixes.sh mono/build-deb.sh; } | sha256sum | cut -c1-40)" \
	  >> $(EXTRA_TREE)/opt/sg-packages/SOURCES

# The package's tree, for the gates below (no other package is built)
$(MONO_ROOT)/.done: $(MONO_TARBALL) mono/build-deb.sh mono/mono-fixes.sh
	@rm -rf $(MONO_ROOT) $(BUILD)/mono-deb
	mono/build-deb.sh $(MONO_TARBALL) $(BUILD)/mono-deb
	dpkg-deb -x $(BUILD)/mono-deb/sg-wine-mono_*_all.deb $(MONO_ROOT)
	@touch $@

# Thunderbird, SG Mail's engine: our package of Mozilla's official build
# (thunderbird/build-deb.sh: Mozilla's tarball unmodified, in place of
# Debian's ESR; David 2026-10-05). Each image or publish asks Mozilla's
# product-details for the newest version on SG_TB_CHANNEL (release); a newer
# one is downloaded, verified against Mozilla's signed SHA512SUMS, built,
# gated (thunderbird/gate-new.sh: the package gate, then SG Mail's gates
# against it) and cached in $(TB_CACHE); otherwise the cached package is used.
# Mozilla unreachable, or a new version failing any of that, keeps the
# cached one (a WARNING in the log); only no package at all fails.
TB_CACHE := $(BUILD)/thunderbird-cache

# (SG Mail's gates run on DavMail too: the sg-davmail package staged first)
thunderbird-deb: staged-debs davmail-deb
	SG_TB_GATE="$(CURDIR)/thunderbird/gate-new.sh" SG_MAIL="$(abspath $(SG_MAIL))" \
	  SG_DAVMAIL_DEB="$$(ls $(abspath $(EXTRA_TREE))/opt/sg-packages/sg-davmail_*_all.deb | tail -1)" \
	  thunderbird/update.sh $(TB_CACHE) $(EXTRA_TREE)/opt/sg-packages

# The gates on the cached package and the cached Mozilla release:
# test/thunderbird-deb-test.sh (installs over Debian's thunderbird and fresh,
# `thunderbird --version`, unmodified) and test/thunderbird-update-test.sh
# (update.sh's decisions against stand-ins). The -mutants target runs each
# against its mutants (each must fail).
TB_TEST_RUN = rm -rf $(BUILD)/thunderbird-stage && mkdir -p $(BUILD)/thunderbird-stage && \
	SG_TB_GATE= thunderbird/update.sh $(TB_CACHE) $(BUILD)/thunderbird-stage >/dev/null && \
	deb=$$(ls $(TB_CACHE)/thunderbird_*_amd64.deb | head -1) && \
	v=$$(dpkg-deb -f $$deb Version | sed 's/^[0-9]*://; s/-sg[0-9]*$$//') && \
	test -f $(TB_CACHE)/dl/$$v/thunderbird-$$v.tar.xz || { echo "no Mozilla tarball cached for $$v (a package seeded from the repository): rm -rf $(TB_CACHE) to build one"; exit 77; }
thunderbird-test:
	@$(TB_TEST_RUN); \
	  test/thunderbird-deb-test.sh $$deb $(TB_CACHE)/dl/$$v/thunderbird-$$v.tar.xz && \
	  test/thunderbird-update-test.sh $(TB_CACHE)/dl/$$v
thunderbird-test-mutants:
	@$(TB_TEST_RUN); \
	  test/thunderbird-deb-test.sh $$deb $(TB_CACHE)/dl/$$v/thunderbird-$$v.tar.xz --mutants && \
	  test/thunderbird-update-test.sh $(TB_CACHE)/dl/$$v --mutants

# DavMail, SG Mail's gateway to Microsoft calendars and contacts (David
# 2026-10-06): sg-davmail (davmail/build-deb.sh), upstream's release
# unmodified, pinned here with the corresponding source of its copyleft
# parts; Debian's davmail (6.3.0) predates DavMail's Graph backend. SG Mail
# depends on it, so updates carry it. A new upstream release: change the
# version, build and hashes (measured on download from SourceForge, checked
# against upstream's checksums.md5) and set DAVMAIL_REV back to 1; a
# packaging change: bump DAVMAIL_REV.
DAVMAIL_VERSION    := 7.0.0
DAVMAIL_BUILD      := 4403
DAVMAIL_REV        := 1
DAVMAIL_URL        := https://downloads.sourceforge.net/project/davmail/davmail/$(DAVMAIL_VERSION)
DAVMAIL_ZIP_SHA256 := cd137f36929b296ae80f199a98c09d626b7e5adb73764568f8b458595154fdc6
DAVMAIL_SRC_SHA256 := c4fd9fef43364998e0ab6a2baa406aa279d3ec7c483183a88b5345ab129ce545
MAVEN              := https://repo1.maven.org/maven2
DAVMAIL_JCHARSET_SRC_SHA256   := ce6b2d916e9218cbc25123a0b7844af2c0aca067f85d8a26cb7922f4b168c6bf
DAVMAIL_JAVAMAIL_SRC_SHA256   := 91024fcbc346764ed923ab9cb00ae856b0ca8aa4ff152988d7a7a3349cf49995
DAVMAIL_ACTIVATION_SRC_SHA256 := 8f0625a411700ec64163f8d4bba860475519acb9799f47139c7f49740fd93703
DAVMAIL_CACHE := $(BUILD)/davmail-cache
DAVMAIL_ZIP   := $(DAVMAIL_CACHE)/davmail-$(DAVMAIL_VERSION)-$(DAVMAIL_BUILD).zip
DAVMAIL_FILES := $(DAVMAIL_ZIP) \
	$(DAVMAIL_CACHE)/davmail-srconly-$(DAVMAIL_VERSION)-$(DAVMAIL_BUILD).tgz \
	$(DAVMAIL_CACHE)/jcharset-2.0-sources.jar \
	$(DAVMAIL_CACHE)/javax.mail-1.6.2-sources.jar \
	$(DAVMAIL_CACHE)/activation-1.1.1-sources.jar
# fetch FILE URL SHA256: downloaded once, kept only if it matches its pin
davmail_fetch = mkdir -p $(DAVMAIL_CACHE) && curl -fsSL --retry 3 -o $(1).part $(2) && \
	echo "$(3)  $(1).part" | sha256sum -c - >/dev/null && mv $(1).part $(1)

$(DAVMAIL_ZIP):
	$(call davmail_fetch,$@,$(DAVMAIL_URL)/$(notdir $@),$(DAVMAIL_ZIP_SHA256))
$(DAVMAIL_CACHE)/davmail-srconly-$(DAVMAIL_VERSION)-$(DAVMAIL_BUILD).tgz:
	$(call davmail_fetch,$@,$(DAVMAIL_URL)/$(notdir $@),$(DAVMAIL_SRC_SHA256))
$(DAVMAIL_CACHE)/jcharset-2.0-sources.jar:
	$(call davmail_fetch,$@,$(MAVEN)/net/freeutils/jcharset/2.0/$(notdir $@),$(DAVMAIL_JCHARSET_SRC_SHA256))
$(DAVMAIL_CACHE)/javax.mail-1.6.2-sources.jar:
	$(call davmail_fetch,$@,$(MAVEN)/com/sun/mail/javax.mail/1.6.2/$(notdir $@),$(DAVMAIL_JAVAMAIL_SRC_SHA256))
$(DAVMAIL_CACHE)/activation-1.1.1-sources.jar:
	$(call davmail_fetch,$@,$(MAVEN)/javax/activation/activation/1.1.1/$(notdir $@),$(DAVMAIL_ACTIVATION_SRC_SHA256))

davmail-deb: staged-debs $(DAVMAIL_FILES)
	@echo "$(DAVMAIL_ZIP_SHA256)  $(DAVMAIL_ZIP)" | sha256sum -c - >/dev/null
	davmail/build-deb.sh $(DAVMAIL_VERSION) $(DAVMAIL_BUILD) $(DAVMAIL_ZIP) $(DAVMAIL_CACHE) $(EXTRA_TREE)/opt/sg-packages $(DAVMAIL_REV)
	@echo "sg-davmail $$( { echo $(DAVMAIL_ZIP_SHA256) $(DAVMAIL_SRC_SHA256) $(DAVMAIL_REV); cat davmail/build-deb.sh; } | sha256sum | cut -c1-40)" \
	  >> $(EXTRA_TREE)/opt/sg-packages/SOURCES

# The package alone (for SG Mail's gates: SG_DAVMAIL_DEB=build/davmail-deb/...),
# and its gate: built from the pins, it installs and its DavMail answers
# CalDAV on the loopback only (test/davmail-deb-test.sh, with mutants).
davmail-pkg: $(DAVMAIL_FILES)
	@rm -rf $(BUILD)/davmail-deb
	davmail/build-deb.sh $(DAVMAIL_VERSION) $(DAVMAIL_BUILD) $(DAVMAIL_ZIP) $(DAVMAIL_CACHE) $(BUILD)/davmail-deb $(DAVMAIL_REV)
davmail-test: davmail-pkg
	sh test/davmail-deb-test.sh $(BUILD)/davmail-deb/sg-davmail_*_all.deb
davmail-test-mutants: davmail-pkg
	sh test/davmail-deb-test.sh $(BUILD)/davmail-deb/sg-davmail_*_all.deb --mutants

# Wine Mono with the image's fixes runs a WinForms program's .config
# (Greenshot's DpiAwareness section); test/mono-config-test.sh.
mono-config-test: $(MONO_ROOT)/.done
	SG_MONO_DIR=$(MONO_ROOT)/usr/share/wine/mono sh test/mono-config-test.sh

# Our Wine Mono's fixes (mono/patches): event log types, the certificate
# store, <startup> twice, UserInteractive in a service, NDP v4 InstallPath.
mono-fork-test: $(MONO_ROOT)/.done
	SG_MONO_DIR=$(MONO_ROOT)/usr/share/wine/mono sh test/mono-fork-test.sh

# WPF's flow layout (rich text: FlowDocument, RichTextBox) in our Mono (wpf-*.patch)
wpf-flow-test: $(MONO_ROOT)/.done
	SG_MONO_DIR=$(MONO_ROOT)/usr/share/wine/mono sh test/wpf-flow-test.sh

# WPF programs at the display scale (wpf-0006): aware of the system DPI.
wpf-dpi-test: $(MONO_ROOT)/.done
	SG_MONO_DIR=$(MONO_ROOT)/usr/share/wine/mono sh test/wpf-dpi-test.sh

# WPF printing (wpf-0009, wpf-0010): PrintVisual/PrintDocument/XpsDocumentWriter through the printer's GDI driver, text as text.
wpf-print-test: $(MONO_ROOT)/.done
	SG_MONO_DIR=$(MONO_ROOT)/usr/share/wine/mono sh test/wpf-print-test.sh

# --- Linux programs' look ------------------------------------------------------

# sg-gtk-theme (gtk-theme/build-deb.sh, sg-gtk3.css, sg-gtk4.css): Orchis in
# Stained Glass purple, light and dark, made to look like the Windows side
# (controls, menus, scroll bars, window buttons, Inter 9 pt), the system's GTK
# theme -- Linux programs looked plain beside the Windows side (David
# 2026-10-01). Built from Debian's orchis-gtk-theme at a
# pinned version (cached); installed in the image and published, and
# sg-session depends on it, so updates carry it.
GTK_THEME_CACHE := $(BUILD)/gtk-theme-cache

gtk-deb: staged-debs
	gtk-theme/build-deb.sh $(GTK_THEME_CACHE) $(EXTRA_TREE)/opt/sg-packages
	@echo "sg-gtk-theme $$(cat gtk-theme/build-deb.sh gtk-theme/sg-gtk3.css gtk-theme/sg-gtk4.css | sha256sum | cut -c1-40)" >> $(EXTRA_TREE)/opt/sg-packages/SOURCES

gtk-theme-test:
	sh test/gtk-theme-test.sh

# GTK 3 and GTK 4 at a fractional display scale on X11 (175% drawn at 175%,
# not 200%; docs/gtk-fractional-scale.md): Debian's current gtk+3.0 and gtk4
# rebuilt with gtk-scale/*.patch, version <Debian's>+sg<date>.<rev> (built
# once per Debian version and patch, cached). The image has GTK 3's library
# and data (libgtk-3-0t64, libgtk-3-common): those are staged for it; the
# rest of both sources (GTK 4, gir, -bin, -dev) only goes to the apt
# repository, so a machine installing them gets matching versions -- and so
# do both sources' i386 builds (gtk-scale/build-i386.sh, in an i386 chroot:
# Steam's libgtk-3-0t64:i386 must be at the amd64 copy's version).
GTK_SCALE_CACHE := $(BUILD)/gtk-scale-cache
GTK_SCALE_OUT   := $(BUILD)/gtk-scale-out
REPO_ONLY       := $(BUILD)/repo-only

gtk-scale-debs: staged-debs
	rm -rf $(GTK_SCALE_OUT) && mkdir -p $(GTK_SCALE_OUT) $(REPO_ONLY)
	@# SG_GTK_FROM_REPO=1 (CI: no deb-src, and the build takes 1.5 h): the
	@# image's two GTK packages as our repository publishes them, each
	@# checked against the SHA-256 its index gives; releases build them
	@if [ "$(SG_GTK_FROM_REPO)" = 1 ]; then \
		exec gtk-scale/from-repo.sh $(GTK_SCALE_OUT); fi; \
	gtk-scale/build-debs.sh gtk3 $(GTK_SCALE_CACHE) $(GTK_SCALE_OUT) && \
	gtk-scale/build-debs.sh gtk4 $(GTK_SCALE_CACHE) $(GTK_SCALE_OUT) && \
	gtk-scale/build-i386.sh gtk3 $(GTK_SCALE_CACHE) $(GTK_SCALE_OUT) && \
	gtk-scale/build-i386.sh gtk4 $(GTK_SCALE_CACHE) $(GTK_SCALE_OUT)
	@rm -f $(REPO_ONLY)/*.deb
	@rm -rf $(EXTRA_TREE)/opt/sg-upgrades && mkdir -p $(EXTRA_TREE)/opt/sg-upgrades
	@# the rest of both sources' amd64 packages also go to the image's
	@# upgrades: mkosi takes Debian's for whatever its packages depend on
	@# (orca: gir1.2-gtk-3.0, gcr4: libgtk-4-1, adwaita-icon-theme:
	@# gtk-update-icon-cache), and the image put in ours only for those
	@# (mkosi.postinst.chroot; ledger i1714: apt upgraded four right after install)
	@for d in $(GTK_SCALE_OUT)/*.deb; do \
	    case "$$(basename $$d)" in libgtk-3-0t64_*_amd64.deb|libgtk-3-common_*) cp $$d $(EXTRA_TREE)/opt/sg-packages/ ;; \
	        *_amd64.deb|*_all.deb) cp $$d $(REPO_ONLY)/ && cp $$d $(EXTRA_TREE)/opt/sg-upgrades/ ;; \
	        *) cp $$d $(REPO_ONLY)/ ;; esac; \
	done
	@src="gtk-scale $$(cat gtk-scale/build-debs.sh gtk-scale/*.patch | sha256sum | cut -c1-40)"; \
	for d in $(GTK_SCALE_OUT)/*.deb; do echo "$$(dpkg-deb -f $$d Package) $$src"; done | sort -u > $(REPO_ONLY)/SOURCES; \
	for d in libgtk-3-0t64 libgtk-3-common; do echo "$$d $$src"; done >> $(EXTRA_TREE)/opt/sg-packages/SOURCES

gtk-scale-test:
	sh test/gtk-scale-test.sh $(GTK_SCALE_OUT)

# DYMO's CUPS driver for the LabelWriter 5xx (550, 550 Turbo, 5XL), built from
# DYMO's GPL source at a pinned commit with dymo-deb/patches: sg-dymo-lw5xx.
# sg-session depends on it and makes the queue when such a printer is plugged
# in (sg-dymo-queue), so installed machines get it with their updates.
DYMO_CACHE := $(BUILD)/dymo-cache

dymo-deb: staged-debs
	dymo-deb/build-deb.sh $(DYMO_CACHE) $(EXTRA_TREE)/opt/sg-packages
	@echo "sg-dymo-lw5xx $$(cat dymo-deb/build-deb.sh dymo-deb/patches/*.patch | sha256sum | cut -c1-40)" >> $(EXTRA_TREE)/opt/sg-packages/SOURCES

# The filter renders a LabelWriter 550 job through CUPS (a CUPS server of the
# test's own, a simulated printer), and a killed job does not lock the printer.
dymo-print-test:
	sh test/dymo-print-test.sh $(DYMO_CACHE)

image-deps-test:
	sh test/image-deps-test.sh $(EXTRA_TREE)/opt/sg-packages

# --- voice typing's speech model ---------------------------------------------

# Parakeet TDT 0.6B v3 (int8 ONNX, CC BY 4.0) and Silero VAD (MIT), 642 MB, as
# the Debian package sg-speech-model-parakeet (speech-model/build-deb.sh):
# installed in the image so Win+H works out of the box and offline, and
# published on the apt site like any package. A machine without it still gets
# the model from sg-speechd on first use, out of the same published file.
#
# The published file itself is staged (speech-model/from-repo.sh), checked
# against sg-session's sgspeech.py and cached: the model is nowhere else any
# more, and its version and contents stay as they are.
SPEECH_CACHE := $(BUILD)/speech-cache

speech: staged-debs
	@rm -rf $(EXTRA_TREE)/var/lib/stained-glass-speech
	speech-model/from-repo.sh $(SG_SESSION) $(SPEECH_CACHE) $(EXTRA_TREE)/opt/sg-packages

speech-model-deb-test:
	bash test/speech-model-deb-test.sh && bash test/speech-model-deb-test.sh --mutants

# --- Stained Glass OS on an existing Debian ------------------------------------

# stained-glass-desktop (desktop-deb/build-deb.sh): `apt install` turns a
# Debian 13 machine into a Stained Glass machine -- the image's packages (read
# from mkosi.conf) and what mkosi.postinst.chroot does. Published on the apt
# site only: an image is built with all of it already.
DESKTOP_OUT := $(BUILD)/desktop-deb

desktop-deb:
	rm -rf $(DESKTOP_OUT) && mkdir -p $(DESKTOP_OUT)
	desktop-deb/build-deb.sh $(DESKTOP_OUT)
	@echo "stained-glass-desktop $$(cat mkosi.conf desktop-deb/* mkosi.extra/etc/greetd/config.toml mkosi.extra/etc/NetworkManager/conf.d/50-stained-glass.conf | sha256sum | cut -c1-40)" > $(DESKTOP_OUT)/SOURCES

desktop-test:
	sh test/desktop-deb-test.sh

# --- package repository --------------------------------------------------------

# The signed apt repository, https://freesoft.page/apt (stained-glass
# docs/package-repository.md). Signed here with the key in ~/.sgkeys; no CI
# system holds it.
#
#   make repo         build and sign it into build/apt
#   make repo-check   verify it with apt, as a machine would (and that a
#                     tampered index is rejected)
#   make publish      fetch what is live, rebuild, verify, replace the live site
REPO_DEBS = $(wildcard $(EXTRA_TREE)/opt/sg-packages/*.deb) $(wildcard $(REPO_ONLY)/*.deb) $(wildcard $(DESKTOP_OUT)/*.deb)

repo: staged-debs
	repo/build-repo.sh $(BUILD)/apt $(REPO_DEBS)

repo-check: repo
	repo/check-repo.sh $(BUILD)/apt

publish: staged-debs speech d3d-deb apps-deb mono-deb gecko-deb gtk-deb gtk-scale-debs dymo-deb davmail-deb thunderbird-deb desktop-deb
	repo/publish.sh $(REPO_DEBS)

# --- the boot splash ---------------------------------------------------------

# The Plymouth theme is sg-session's (its splash/: the script, and pictures it
# draws at build time), so installed machines get it with their updates. The
# image's boot entries carry it in an initrd of their own (mkosi.postoutput),
# which reads it from the extra tree: taken here from the staged package.
SPLASH_DIR := $(EXTRA_TREE)/usr/share/plymouth/themes/stained-glass

splash: staged-debs
	@deb=$$(ls -t $(EXTRA_TREE)/opt/sg-packages/sg-session_*_amd64.deb | head -1); \
	  test -n "$$deb" || { echo "splash: no staged sg-session package"; exit 1; }; \
	  rm -rf $(SPLASH_DIR); mkdir -p $(EXTRA_TREE); \
	  dpkg-deb --fsys-tarfile "$$deb" | tar -x -C $(EXTRA_TREE) ./usr/share/plymouth/themes/stained-glass \
	  && test -f $(SPLASH_DIR)/stained-glass.script && test -f $(SPLASH_DIR)/diamond.png \
	  || { echo "splash: $$deb has no Stained Glass theme"; exit 1; }
	@# and inside the source tree, for mkosi.postoutput's initrd: build/ is a
	@# symlink in the release worktrees, which mkosi's sandbox cannot follow
	@rm -rf .splash && mkdir -p .splash/usr/share/plymouth/themes && \
	  cp -r $(SPLASH_DIR) .splash/usr/share/plymouth/themes/

# --- image -----------------------------------------------------------------

image: staged-debs d3d-deb apps-deb addons mono-deb gecko-deb gtk-deb gtk-scale-debs dymo-deb davmail-deb thunderbird-deb speech splash
	@# Our packages go in with dpkg: their dependencies must be in mkosi.conf
	@# (or come with what is), else the build fails at its very end.
	sh test/image-deps-test.sh $(EXTRA_TREE)/opt/sg-packages || [ $$? = 77 ]
	@# Older builds put the gate key in the extra tree: it must never ship.
	rm -f $(EXTRA_TREE)/root/.ssh/authorized_keys
	mkosi --force --image-version=$$(date -u +%Y%m%d)-$$(git rev-parse --short HEAD)$$(git diff --quiet HEAD -- . 2>/dev/null || echo -dirty)
	@ls -lh $(IMAGE)
	@# no package of ours older in the image than we build it (i1714)
	sh test/image-current-test.sh $(IMAGE) $(GTK_SCALE_OUT) || [ $$? = 77 ]

image-current-test:
	sh test/image-current-test.sh $(IMAGE) $(GTK_SCALE_OUT)

# --- gate ------------------------------------------------------------------

boot-test:
	test/boot-test.sh

# The session keyring across a password change: boot-test, then change the
# password (sg-password-change, what "Change your password" runs), sign out
# and in with the new one, and the keyring must open with it.
keyring-test:
	SG_TEST_KEYRING_PWCHANGE=1 test/boot-test.sh

# An administrator's reset: the next sign-in says "Saved passwords are
# locked"; the password used before and the current one unlock them.
keyring-reset-test:
	SG_TEST_KEYRING_RESET=1 test/boot-test.sh

# The live ISO's boot, timed and watched: the splash on the screen, no text
# console, and firmware-to-Setup within SG_BOOT_BUDGET seconds (QA B2, B4).
boot-time-test:
	ISO=$(ISO) test/boot-time.sh

# The S2 gate, driven against a real booted image. Expected to fail until S2
# lands -- see sg-session/bin/sg-multiuser-check. Deliberately not part of
# 'make test': a known-red gate wired into CI would mask real regressions.
multiuser-test:
	SG_GUEST_CHECK=multiuser test/boot-test.sh

# Direct3D through DXVK and VKD3D-Proton, in the guest. Separate from the Phase
# 0 gate because it needs a Vulkan driver, and because Phase 0 is about running
# Windows applications at all rather than about rendering.
d3d-test:
	SG_GUEST_CHECK=d3d test/boot-test.sh

# The bundled Windows applications (PowerShell 7, Python), in the guest.
apps-test:
	SG_GUEST_CHECK=apps test/boot-test.sh

# Printing: a Windows program prints to the Print to PDF printer (CUPS,
# cups-pdf, sg-session's sg-print-setup) and the PDF lands in Documents.
print-test:
	SG_GUEST_CHECK=print test/boot-test.sh

# Users' file access against Unix's verdict (ADR 0013).
fileaccess-test:
	SG_GUEST_CHECK=fileaccess test/boot-test.sh

# Whether an ordinary user's program can obtain an administrator's token (D17).
token-test:
	SG_GUEST_CHECK=token test/boot-test.sh

# Cross-process memory/debug for a user's own processes (D16/D19, ADR 0014).
procagent-test:
	SG_SKIP_LOGIN=1 SG_GUEST_CHECK=procagent test/boot-test.sh

# "Run as administrator" runs as the SYSTEM account, only after consent (ADR 0012).
elevate-test:
	SG_SKIP_LOGIN=1 SG_GUEST_CHECK=elevate test/boot-test.sh

# Elevated programs get a display of their own (ADR 0012, bug B56): a real GUI
# installer that demands administrator rights runs through the consent prompt
# and shows its window, usable with the real keyboard and out of the session's
# reach. Signs in (no SG_SKIP_LOGIN) and drives the prompt and installer with
# QMP; needs makensis and the mingw cross compiler on the host to build the
# fixtures. Installs to Program Files with a Start menu shortcut for the user;
# also "Add someone else to this PC".
elevated-test:
	SG_GUEST_CHECK=elevated test/boot-test.sh

# VPN kill switches (Eddie's Network Lock): nft and iptables work from a system
# service, a desktop user cannot change the firewall, nftables.service loads
# nothing at boot (Stained Glass Firewall keeps to its own table, beside).
netlock-test:
	SG_GUEST_CHECK=netlock test/boot-test.sh

# Stained Glass Firewall: on at boot, SSH reachable through it, what is not
# allowed kept out, rules taking effect (sg-session's sg-firewall-check).
firewall-test:
	SG_GUEST_CHECK=firewall test/boot-test.sh

# Machine Group Policy: an admin's policy binds every user, a user cannot override.
policy-test:
	SG_SKIP_LOGIN=1 SG_GUEST_CHECK=policy test/boot-test.sh

# Both privilege-boundary gates in one boot.
privilege-test:
	SG_GUEST_CHECK=privilege test/boot-test.sh

# Staged updates: download while running, install on the next reboot (F3).
# Reboots the guest twice; uses the same ssh port, so never run it alongside
# another boot test.
update-test:
	test/update-test.sh

# A Surface gets its touch and pen support by update; other PCs nothing
# (sg-session's sg-hwsupport). QEMU with a Surface Pro 7's SMBIOS on a copy
# of the install gate's disk; needs the network and SG_SESSION_DEB (the
# package to test; SG_EXTRA_DEBS for dependencies not yet published).
surface-test:
	test/surface-test.sh

# Kernel packages upgrade and the new kernel boots: /boot on the root file
# system, the boot partition at /efi or /xbootldr (sg-session's
# sg-boot-layout). A new install (build/install-target.raw) and, with
# SG_OLD_DISK and SG_SESSION_DEB, an old one updated and moved over.
boot-layout-test:
	test/boot-layout-test.sh

# Displays unplugged and back, locked and asleep (GitHub #49): layout, main display, windows,
# work area and the lock screen over both heads. SG_HOTPLUG_DISK (a disk with an account);
# the packages under test as SG_HOTPLUG_DEBS or SG_HOTPLUG_FILES.
hotplug-test:
	test/hotplug-test.sh

# The sign-in screen on a 1920x1080 and a 2560x1440 monitor (GitHub #52): the main display covered
# with the sign-in on it, the other with the picture, in both orders and after a session that
# arranged them otherwise. SG_HEADS_DISK (a disk with an account); the packages under test as
# SG_HEADS_DEBS or SG_HEADS_FILES.
.PHONY: signin-heads-test
signin-heads-test:
	test/signin-heads-test.sh

# The shell ended three times in a row with programs with tray icons running (wine-sg 8921): each
# time it comes back and Xwayland does not hang. SG_SHELLKILL_DISK (a disk with an account); the
# packages under test as SG_SHELLKILL_DEBS or SG_SHELLKILL_FILES.
.PHONY: shellkill-test
shellkill-test:
	test/shellkill-test.sh

# F5: install from the live system onto a blank disk, then boot that disk
# alone and sign in as the owner it created (needs sudo for the boot menu).
install-test:
	SG_INSTALL_SCENARIO=blank test/install-test.sh
	SG_INSTALL_SCENARIO=dualboot test/install-test.sh
	SG_INSTALL_SCENARIO=dualtarget test/install-test.sh

# One scenario of it: the hybrid path onto a blank disk, or beside Windows.
.PHONY: install-blank-test install-dualboot-test install-dualtarget-test
install-blank-test:
	SG_INSTALL_SCENARIO=blank test/install-test.sh
install-dualboot-test:
	SG_INSTALL_SCENARIO=dualboot test/install-test.sh
install-dualtarget-test:
	SG_INSTALL_SCENARIO=dualtarget test/install-test.sh

# Beside Windows on an MBR disk, legacy BIOS (SeaBIOS): the installer goes
# into the unallocated space, Windows' partitions and MBR code are kept, and
# GRUB starts Windows from its menu (an NTFS fixture whose boot sector says so).
.PHONY: bios-mbr-test
bios-mbr-test:
	SG_LIVE_ISO=$(ISO) test/bios-mbr-test.sh

# A kernel update never fills the boot partition: real Debian kernels through
# apt on install-test's installed disk, its ESP nearly full (sg-boot-space).
.PHONY: esp-space-test
esp-space-test:
	test/esp-space-test.sh

# The ISO: the finished image as a hybrid UEFI ISO (DVD, a VM's CD drive, or a
# USB stick) that boots the live system -- try it, or install from it. Built
# from build/sg-image.raw; needs sudo to read its root file system.
ISO := $(BUILD)/sg-live.iso
.PHONY: iso iso-test
iso:
	iso/build-iso.sh $(IMAGE) $(ISO)

# Install from the ISO as a USB stick (blank disk), then from a CD drive
# (beside Windows): the same gate as install-test, from the other medium; and
# booted from a Ventoy-style multiboot stick (the .iso as a file on exFAT).
iso-test:
	SG_LIVE_ISO=$(ISO) SG_LIVE_ISO_AS=disk SG_INSTALL_SCENARIO=blank test/install-test.sh
	SG_LIVE_ISO=$(ISO) SG_LIVE_ISO_AS=cdrom SG_INSTALL_SCENARIO=dualboot test/install-test.sh
	ISO=$(ISO) test/ventoy-test.sh
	SG_LIVE_ISO=$(ISO) test/bios-test.sh
	SG_LIVE_ISO=$(ISO) test/bios-mbr-test.sh
	SG_LIVE_ISO=$(ISO) test/bios-usb-test.sh
	SG_LIVE_ISO=$(ISO) test/live-medium-test.sh
	SG_LIVE_ISO=$(ISO) test/basic-display-test.sh
	SG_LIVE_ISO=$(ISO) SG_LIVE_ISO_AS=cdrom SG_BASIC_DISPLAY=1 SG_INSTALL_SCENARIO=blank test/install-test.sh
	test/nouveau-initrd-vm-test.sh

# The ISO dd'ed to a USB stick: an active MBR entry (legacy BIOSes that pass
# over a disk without one), boots SeaBIOS and OVMF from usb-storage.
.PHONY: bios-usb-test
bios-usb-test:
	SG_LIVE_ISO=$(ISO) test/bios-usb-test.sh

# The live medium is not found: the screen says what was looked for, and S
# saves a report to a USB stick (instead of a silent emergency mode).
.PHONY: live-medium-test
live-medium-test:
	SG_LIVE_ISO=$(ISO) test/live-medium-test.sh

# No GPU driver (OVMF + ramfb): the login screen draws on the Basic Display
# Adapter, Ctrl+Alt+F2 reaches a console, and when nothing can draw, tty1
# shows the boot report screen and S saves the report to a USB stick.
.PHONY: basic-display-test
basic-display-test:
	SG_LIVE_ISO=$(ISO) test/basic-display-test.sh

# Setup on the Basic Display Adapter (no GPU driver: OVMF + ramfb), from the
# live desktop to the installed machine's first-run setup, login screen,
# desktop and sg-drivers; then, on that installed disk, the nouveau guard in
# its initrds with a (fake) NVIDIA Ada card and no firmware.
.PHONY: install-basic-display-test nouveau-initrd-vm-test
install-basic-display-test:
	SG_LIVE_ISO=$(ISO) SG_LIVE_ISO_AS=cdrom SG_BASIC_DISPLAY=1 SG_INSTALL_SCENARIO=blank test/install-test.sh
nouveau-initrd-vm-test:
	test/nouveau-initrd-vm-test.sh

# Legacy BIOS (SeaBIOS, no UEFI): the ISO boots; Setup installs a system with
# GRUB a BIOS starts; kernel updates keep starting, with boot counting -- a
# kernel GRUB cannot load, or one that hangs, gives way to the previous one by
# itself (sg-session's sg-grub-bios).
.PHONY: bios-test
bios-test:
	SG_LIVE_ISO=$(ISO) test/bios-test.sh

# Put the ISO on https://freesoft.page/iso/ as sg-live-DATE-TIME-REV.iso (UTC;
# a rebuild of the same sg-image revision with newer packages gets its own name), with its
# SHA-256 in SHA256SUMS and sg-live-latest.iso pointing at it. release.sh does
# this only after the ISO install gates pass. Only the newest ISO is kept (the
# server's disk is small): the others go once the new one is verified.
ISO_HOST ?= root@freesoft.page
ISO_DIR  ?= /srv/www/iso
.PHONY: upload-iso
upload-iso:
	@test -f $(ISO) || { echo "no $(ISO) -- run 'make iso'"; exit 2; }
	@release/iso-size-check.sh $(ISO)
	@set -e; name=sg-live-$$(date -u +%Y%m%d-%H%M)-$$(git rev-parse --short HEAD).iso; \
	ssh="ssh -i $$HOME/.ssh/sg -o BatchMode=yes"; \
	sum=$$(sha256sum < $(ISO) | cut -d' ' -f1); \
	rsync -a --partial --info=progress2 -e "$$ssh" $(ISO) $(ISO_HOST):$(ISO_DIR)/$$name.part; \
	$$ssh $(ISO_HOST) "cd $(ISO_DIR) && echo '$$sum  $$name.part' | sha256sum -c --quiet - && mv $$name.part $$name \
	  && echo '$$sum  $$name' > SHA256SUMS.new && mv SHA256SUMS.new SHA256SUMS \
	  && ln -sfn $$name sg-live-latest.iso \
	  && find . -maxdepth 1 -name 'sg-live-*.iso*' ! -name $$name ! -name sg-live-latest.iso -delete \
	  && sg-iso-index"; \
	echo "uploaded https://freesoft.page/iso/$$name (sha256 $$sum)"

# Chrome in a signed-in session, started from Run as a person does, with its
# memory sampled: GPU-process deaths, OOM kills, crash dumps. Chrome is the
# user's to supply (CHROME_DIR, the enterprise MSI unpacked); SG_GPU=virgl
# gives the guest this machine's GPU. An investigation, not a release gate.
.PHONY: chrome-gpu-test
chrome-gpu-test:
	test/chrome-gpu-test.sh

# Remote Desktop (E1): sign in to the image over RDP from this machine with a
# real FreeRDP client; a remote session, its own lock screen, reconnect.
.PHONY: rdp-test
rdp-test:
	test/rdp-test.sh

# The domain controller role (D2): provision SGTEST.LAN in the image and use it
# as a member would -- DNS SRV records, Kerberos, the directory, SMB, a reboot.
.PHONY: dc-test
dc-test:
	test/dc-test.sh

# A domain member (D1) of the image's own DC role: two VMs on a private
# segment, a join, a domain user signed in at the console, single sign-on from
# a Windows program, Domain Admins as administrators.
.PHONY: domain-test
domain-test:
	test/domain-test.sh

# Connectivity (NetworkManager, sg-netd): wired DHCP, static addresses by
# administrators only, and Wi-Fi joined by a standard user, over a simulated
# radio pair with an access point of the test's own.
net-test:
	test/net-test.sh

test: image boot-test

deps:
	sudo apt-get install -y mkosi systemd-repart qemu-system-x86 qemu-utils \
	                        systemd-boot-efi systemd-boot-tools \
	                        ovmf debian-archive-keyring openssh-client \
	                        dosfstools e2fsprogs mtools unzip python3-numpy \
	                        xorriso erofs-utils espeak-ng \
	                        meson ninja-build glslang-tools g++-mingw-w64-x86-64-posix g++-mingw-w64-i686-posix

clean:
	rm -rf $(BUILD)/run-disk.raw $(BUILD)/run-vars.fd $(BUILD)/artifacts $(BUILD)/qmp.sock
	rm -rf $(EXTRA_TREE)/opt/sg-packages $(EXTRA_TREE)/opt/sg-upgrades

distclean: clean
	mkosi clean || true
	rm -rf $(BUILD)
