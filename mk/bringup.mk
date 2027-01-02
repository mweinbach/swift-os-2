# Relocatable kernel for the SwiftOS bootloader, and the test loop that
# starts it on a machine attached over the USB link.

ifeq ($(PROFILE),dev)
KERNEL_SWIFT_INPUT := @$(BUILD_DIR)/dev/objects.txt
KERNEL_SWIFT_DEP := $(BUILD_DIR)/dev/objects.txt
else
KERNEL_SWIFT_INPUT := $(SWIFT_OBJECT)
KERNEL_SWIFT_DEP := $(SWIFT_OBJECT)
endif
RELOC_ELF := $(KERNEL_ELF:.elf=-reloc.elf)
KERNEL_IMAGE := $(KERNEL_ELF:.elf=-kernel.img)
BRINGUP_ARGS ?=

.PHONY: kernel-image bringup-smoke install-smoke installer-smoke bringup-test bringup-host-test

kernel-image: $(KERNEL_IMAGE)

$(RELOC_ELF): $(BOOT_OBJECT) $(HANDOFF_OBJECT) $(ID_OBJECT) $(KERNEL_SWIFT_DEP) \
		$(MODULE_OBJECTS) $(USERLAND_OBJECT) Kernel/linker.ld mk/bringup.mk
	$(LD_LLD) -flavor gnu -m aarch64elf -nostdlib -static \
		--gc-sections --build-id=none --emit-relocs -u handoff_start -T Kernel/linker.ld \
		-o $@ $(BOOT_OBJECT) $(HANDOFF_OBJECT) $(ID_OBJECT) $(KERNEL_SWIFT_INPUT) \
		$(MODULE_OBJECTS) $(USERLAND_OBJECT)

$(KERNEL_IMAGE): $(RELOC_ELF) tools/elf_to_kernel.py tools/elf_to_efi.py
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) tools/elf_to_kernel.py $< $@

bringup-smoke: $(BUILD_DIR)/uefi/probe.efi $(KERNEL_IMAGE)
	@test -n "$(UEFI_FIRMWARE)" || \
		(echo "UEFI_FIRMWARE must name an AArch64 EDK2 firmware image" >&2; exit 2)
	CLANG=$(CLANG) LLVM_OBJCOPY=$(LLVM_OBJCOPY) QEMU=$(QEMU) $(PYTHON) Tests/Smoke/bringup_smoke.py $(BUILD_DIR)/uefi/probe.efi $(KERNEL_IMAGE) \
		--firmware "$(UEFI_FIRMWARE)"

install-smoke: $(BUILD_DIR)/uefi/probe.efi $(KERNEL_IMAGE)
	@test -n "$(UEFI_FIRMWARE)" || \
		(echo "UEFI_FIRMWARE must name an AArch64 EDK2 firmware image" >&2; exit 2)
	CLANG=$(CLANG) LLVM_OBJCOPY=$(LLVM_OBJCOPY) QEMU=$(QEMU) $(PYTHON) Tests/Smoke/install_smoke.py $(BUILD_DIR)/uefi/probe.efi $(KERNEL_IMAGE) \
		--firmware "$(UEFI_FIRMWARE)"

# Rehearses installation and updates through live Linux. Like link-smoke,
# this needs the downloaded kernel.
installer-smoke: $(BUILD_DIR)/uefi/probe.efi $(KERNEL_IMAGE) live-helper inventory
	@test -n "$(UEFI_FIRMWARE)" || \
		(echo "UEFI_FIRMWARE must name an AArch64 EDK2 firmware image" >&2; exit 2)
	QEMU=$(QEMU) $(PYTHON) Tests/Smoke/installer_smoke.py --firmware "$(UEFI_FIRMWARE)" --kernel $(KERNEL_IMAGE)

# make bringup-test BRINGUP_ARGS="--hold 5"
bringup-test: $(BUILD_DIR)/uefi/probe.efi $(KERNEL_IMAGE)
	$(PYTHON) tools/swiftos_link.py test $(KERNEL_IMAGE) --no-build $(BRINGUP_ARGS)

bringup-host-test: $(HOST_MODULE_LIBS) $(HOST_BOOT_CORE_LIB)
	$(HOST_SWIFTC) -parse-as-library -warnings-as-errors \
		-module-cache-path $(BUILD_DIR)/host-module-cache \
		-I $(HOST_MODULE_DIR) Tests/Modules/TestSupport.swift \
		Kernel/Graphics/BitmapFont.swift Kernel/BringUp/BringUpMap.swift \
		Kernel/BringUp/BringUpScreen.swift Kernel/BringUp/BringUpMemory.swift \
		Kernel/BringUp/BringUpGIC.swift Kernel/BringUp/BringUpWatchdog.swift \
		Kernel/BringUp/BringUpUser.swift \
		Tests/Modules/BringUpTests.swift Tests/Modules/BringUpCoreTests.swift \
		$(HOST_BOOT_CORE_LIB) $(HOST_MODULE_LIBS) -o $(BUILD_DIR)/bringup-host-tests
	$(BUILD_DIR)/bringup-host-tests
	$(PYTHON) Tests/Host/bringup_tool_test.py
	$(PYTHON) Tests/Host/installer_tool_test.py

module-host-test: bringup-host-test
