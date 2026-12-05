DEVKITPRO ?= /opt/devkitpro
CC = $(DEVKITPRO)/devkitA64/bin/aarch64-none-elf-gcc
TOOLS = $(DEVKITPRO)/tools/bin
ARCH = -march=armv8-a+crc+crypto -mtune=cortex-a57 -mtp=soft -fPIE
WARNINGS = -Wall -Wextra -Werror
CFLAGS = -O2 -g $(WARNINGS) $(ARCH) -D__SWITCH__ -I$(DEVKITPRO)/libnx/include
LDFLAGS = -specs=$(DEVKITPRO)/libnx/switch.specs $(ARCH) -L$(DEVKITPRO)/libnx/lib
BUILD = build

.PHONY: all verify package
all: $(BUILD)/LiteViewCapture.nro

$(BUILD):
	mkdir -p $@

$(BUILD)/%.o: %.c avc.h usb.h surface.h vic.h vic_drv.h msenc.h msenc_drv.h bridge.h Makefile | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(BUILD)/LiteViewCapture.elf: $(BUILD)/main.o $(BUILD)/avc.o $(BUILD)/usb.o $(BUILD)/surface.o $(BUILD)/vic.o $(BUILD)/msenc.o
	$(CC) $(LDFLAGS) $^ -lnx -o $@

$(BUILD)/LiteViewCapture.nacp: Makefile | $(BUILD)
	$(TOOLS)/nacptool --create 'LiteView Capture Test' LiteView 0.1 $@

$(BUILD)/LiteViewCapture.nro: $(BUILD)/LiteViewCapture.elf $(BUILD)/LiteViewCapture.nacp
	$(TOOLS)/elf2nro $< $@ --nacp=$(BUILD)/LiteViewCapture.nacp

$(BUILD)/fixture_mux: avc.c avc.h fixture_mux.c | $(BUILD)
	clang -std=c17 -O2 $(WARNINGS) avc.c fixture_mux.c -o $@

$(BUILD)/fixtures/.ready: fixture.py | $(BUILD)
	python3 fixture.py generate $(BUILD)/fixtures
	touch $@

verify: $(BUILD)/fixture_mux $(BUILD)/fixtures/.ready
	python3 fixture.py verify $(BUILD)/fixtures $(BUILD)/fixture_mux

package: all verify
	mkdir -p $(BUILD)/SD/switch/LiteViewCapture $(BUILD)/SD/source
	cp $(BUILD)/LiteViewCapture.nro $(BUILD)/fixtures/*.h264 $(BUILD)/SD/switch/LiteViewCapture/
	cp README.md $(BUILD)/SD/
	cp Makefile README.md fixture.py *.h *.c $(BUILD)/SD/source/
	cd $(BUILD)/SD && ditto -c -k --noextattr --norsrc . ../LiteView-Capture-SD.zip
