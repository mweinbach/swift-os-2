# Separately compiled Embedded Swift modules. Each module builds once and is
# shared by the kernel, the UEFI probe, and (as a host build) the tests.

MODULE_DIR := $(BUILD_DIR)/modules
HOST_MODULE_DIR := $(BUILD_DIR)/host-modules
# Host builds need the compiler that matches the host SDK.
HOST_SWIFTC ?= $(if $(shell command -v xcrun),$(MACOS_SWIFTC),$(SWIFTC))
MODULE_FLAGS := $(filter-out -module-name SwiftOSKernel,$(SWIFT_FLAGS)) \
	-warnings-as-errors -I $(MODULE_DIR)

DRIVER_CORE_SOURCES := $(sort $(wildcard Modules/DriverCore/*.swift Modules/DriverCore/*/*.swift))
FIRMWARE_SOURCES := $(sort $(wildcard Modules/Firmware/*.swift Modules/Firmware/*/*.swift))
BOOT_CORE_SOURCES := $(sort $(wildcard Modules/BootCore/*.swift))
VULKAN_SOURCES := $(sort $(wildcard Modules/Vulkan/*.swift))
MODULE_OBJECTS := $(MODULE_DIR)/SwiftOSDriverCore.o $(MODULE_DIR)/SwiftOSFirmware.o \
	$(MODULE_DIR)/SwiftOSVulkan.o
HOST_MODULE_LIBS := $(HOST_MODULE_DIR)/libSwiftOSVulkan.a \
	$(HOST_MODULE_DIR)/libSwiftOSFirmware.a \
	$(HOST_MODULE_DIR)/libSwiftOSDriverCore.a

.PHONY: modules host-modules driver-core-host-test firmware-host-test \
	kernel-driver-adapter-host-test boot-core-host-test module-host-test

modules: $(MODULE_OBJECTS)

# Generic code lives only in the .swiftmodule, and swiftc leaves an
# unchanged object alone. Dependents watch the object, so mark it fresh.
define guest_module
	@mkdir -p $(MODULE_DIR)
	$(SWIFTC) $(MODULE_FLAGS) -module-name $(1) \
		-emit-module -emit-module-path $(MODULE_DIR)/$(1).swiftmodule \
		-emit-object $(2) -o $@
	@touch $@
endef

define host_module
	@mkdir -p $(HOST_MODULE_DIR) $(BUILD_DIR)/host-module-cache
	$(HOST_SWIFTC) -parse-as-library -warnings-as-errors -wmo -O \
		-module-cache-path $(BUILD_DIR)/host-module-cache \
		-I $(HOST_MODULE_DIR) -module-name $(1) \
		-emit-module -emit-module-path $(HOST_MODULE_DIR)/$(1).swiftmodule \
		-emit-library -static $(2) -o $@
endef

$(MODULE_DIR)/SwiftOSDriverCore.o: $(DRIVER_CORE_SOURCES) mk/modules.mk | $(BUILD_DIR)
	$(call guest_module,SwiftOSDriverCore,$(DRIVER_CORE_SOURCES))

$(MODULE_DIR)/SwiftOSFirmware.o: $(FIRMWARE_SOURCES) $(MODULE_DIR)/SwiftOSDriverCore.o
	$(call guest_module,SwiftOSFirmware,$(FIRMWARE_SOURCES))

$(HOST_MODULE_DIR)/libSwiftOSDriverCore.a: $(DRIVER_CORE_SOURCES) mk/modules.mk | $(BUILD_DIR)
	$(call host_module,SwiftOSDriverCore,$(DRIVER_CORE_SOURCES))

$(HOST_MODULE_DIR)/libSwiftOSFirmware.a: $(FIRMWARE_SOURCES) $(HOST_MODULE_DIR)/libSwiftOSDriverCore.a
	$(call host_module,SwiftOSFirmware,$(FIRMWARE_SOURCES))

$(MODULE_DIR)/SwiftOSVulkan.o: $(VULKAN_SOURCES) $(MODULE_DIR)/SwiftOSDriverCore.o
	$(call guest_module,SwiftOSVulkan,$(VULKAN_SOURCES))

$(HOST_MODULE_DIR)/libSwiftOSVulkan.a: $(VULKAN_SOURCES) $(HOST_MODULE_DIR)/libSwiftOSDriverCore.a
	$(call host_module,SwiftOSVulkan,$(VULKAN_SOURCES))

# Bootloader policy and the link protocol. The kernel does not link this.
BOOT_CORE_OBJECT := $(MODULE_DIR)/SwiftOSBootCore.o
HOST_BOOT_CORE_LIB := $(HOST_MODULE_DIR)/libSwiftOSBootCore.a
# Built before the parallel host tests, which would otherwise race on it.
host-modules: $(HOST_MODULE_LIBS) $(HOST_BOOT_CORE_LIB)

$(BOOT_CORE_OBJECT): $(BOOT_CORE_SOURCES) $(MODULE_DIR)/SwiftOSDriverCore.o
	$(call guest_module,SwiftOSBootCore,$(BOOT_CORE_SOURCES))

$(HOST_BOOT_CORE_LIB): $(BOOT_CORE_SOURCES) $(HOST_MODULE_DIR)/libSwiftOSDriverCore.a
	$(call host_module,SwiftOSBootCore,$(BOOT_CORE_SOURCES))

define host_module_test
	$(HOST_SWIFTC) -parse-as-library -warnings-as-errors \
		-module-cache-path $(BUILD_DIR)/host-module-cache \
		-I $(HOST_MODULE_DIR) Tests/Modules/TestSupport.swift $(1) \
		$(HOST_MODULE_LIBS) -o $(BUILD_DIR)/$(2)
	$(BUILD_DIR)/$(2)
endef

driver-core-host-test: $(HOST_MODULE_LIBS)
	$(call host_module_test,Tests/Modules/DriverCoreTests.swift,driver-core-host-tests)

firmware-host-test: $(HOST_MODULE_LIBS)
	$(call host_module_test,Tests/Modules/FirmwareTests.swift,firmware-host-tests)

kernel-driver-adapter-host-test: $(HOST_MODULE_LIBS)
	$(call host_module_test,Kernel/Networking/NetworkWire.swift \
		Kernel/Networking/NetworkLink.swift \
		Kernel/Drivers/Core/ManagedNetworkLink.swift \
		Kernel/Drivers/Security/VirtIOEntropyDevice.swift \
		Tests/Modules/KernelDriverAdapterTests.swift,kernel-driver-adapter-host-tests)

boot-core-host-test: $(HOST_BOOT_CORE_LIB)
	$(HOST_SWIFTC) -parse-as-library -warnings-as-errors \
		-module-cache-path $(BUILD_DIR)/host-module-cache \
		-I $(HOST_MODULE_DIR) Tests/Modules/TestSupport.swift Tests/Modules/BootCoreTests.swift \
		$(HOST_BOOT_CORE_LIB) $(HOST_MODULE_DIR)/libSwiftOSDriverCore.a -o $(BUILD_DIR)/boot-core-host-tests
	$(BUILD_DIR)/boot-core-host-tests

module-host-test: driver-core-host-test firmware-host-test kernel-driver-adapter-host-test \
	boot-core-host-test

$(BUILD_DIR)/swiftos-inventory: tools/Inventory/main.swift $(HOST_MODULE_LIBS)
	$(HOST_SWIFTC) -warnings-as-errors -module-cache-path $(BUILD_DIR)/host-module-cache \
		-I $(HOST_MODULE_DIR) tools/Inventory/main.swift $(HOST_MODULE_LIBS) -o $@

.PHONY: inventory
inventory: $(BUILD_DIR)/swiftos-inventory

# Driver primitives, one binary per group.
define driver_test
.PHONY: $(1)-host-test
$(1)-host-test: $$(HOST_MODULE_LIBS)
	$$(call host_module_test,Tests/Modules/MockSupport.swift Tests/Modules/$(2).swift,$(1)-host-tests)
module-host-test: $(1)-host-test
endef

$(eval $(call driver_test,platform-core,PlatformCoreTests))
$(eval $(call driver_test,compute,ComputeTests))
$(eval $(call driver_test,radio,RadioTests))
$(eval $(call driver_test,peripheral,PeripheralTests))
$(eval $(call driver_test,qualcomm,QualcommTests))
$(eval $(call driver_test,secure-app,SecureAppTests))
$(eval $(call driver_test,machine,MachineTests))
$(eval $(call driver_test,driver-link,DriverLinkTests))
$(eval $(call driver_test,clock,ClockTests))
$(eval $(call driver_test,spmi,SPMITests))
$(eval $(call driver_test,smmu,SMMUTests))
$(eval $(call driver_test,pcie,PCIeTests))
$(eval $(call driver_test,usb,USBTests))
$(eval $(call driver_test,hid-input,InputTests))
$(eval $(call driver_test,display,DisplayTests))
$(eval $(call driver_test,gpu,GPUTests))
$(eval $(call driver_test,neural,NeuralTests))
$(eval $(call driver_test,camera,CameraTests))
$(eval $(call driver_test,wpa,WPATests))
$(eval $(call driver_test,wifi,WiFiTests))
$(eval $(call driver_test,bluetooth,BluetoothTests))
$(eval $(call driver_test,audio,AudioTests))
$(eval $(call driver_test,volume,VolumeTests))
$(eval $(call driver_test,install,InstallTests))
$(eval $(call driver_test,vulkan,VulkanTests))
