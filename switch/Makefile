DEVKITPRO ?= /opt/devkitpro
CC        := $(DEVKITPRO)/devkitA64/bin/aarch64-none-elf-gcc
ELF2NSO   := $(DEVKITPRO)/tools/bin/elf2nso
NPDMTOOL  := $(DEVKITPRO)/tools/bin/npdmtool
BUILD_PFS := $(DEVKITPRO)/tools/bin/build_pfs0

ARCH      := -march=armv8-a+crc+crypto -mtune=cortex-a57 -mtp=soft -fPIE
CFLAGS    := -g -Wall -Wextra -O2 -ffunction-sections $(ARCH) -D__SWITCH__ -I$(DEVKITPRO)/libnx/include -I../capture
LDFLAGS   := -specs=$(DEVKITPRO)/libnx/switch.specs -g $(ARCH) -L$(DEVKITPRO)/libnx/lib

TARGET    := liteview-nx
SRCS      := source/main.c source/input.c source/game_debug.c ../capture/vic.c ../capture/msenc.c ../capture/surface.c ../capture/resolve.c
OBJS      := build/main.o build/input.o build/game_debug.o build/vic.o build/msenc.o build/surface.o build/resolve.o

.PHONY: all clean

all: $(TARGET).nsp

build/main.o: source/main.c source/input.h source/game_debug.h ../shared/InputReport.h ../capture/bridge.h ../capture/bitrate.h ../capture/vic.h ../capture/msenc.h
	@mkdir -p build/exefs
	$(CC) $(CFLAGS) -c source/main.c -o build/main.o

build/input.o: source/input.c source/input.h ../shared/InputReport.h
	@mkdir -p build/exefs
	$(CC) $(CFLAGS) -c source/input.c -o build/input.o

build/game_debug.o: source/game_debug.c source/game_debug.h
	@mkdir -p build/exefs
	$(CC) $(CFLAGS) -c source/game_debug.c -o build/game_debug.o

build/vic.o: ../capture/vic.c ../capture/vic.h ../capture/vic_drv.h ../capture/surface.h
	@mkdir -p build/exefs
	$(CC) $(CFLAGS) -c ../capture/vic.c -o build/vic.o

build/msenc.o: ../capture/msenc.c ../capture/msenc.h ../capture/msenc_drv.h ../capture/bitrate.h
	@mkdir -p build/exefs
	$(CC) $(CFLAGS) -c ../capture/msenc.c -o build/msenc.o

build/surface.o: ../capture/surface.c ../capture/surface.h
	@mkdir -p build/exefs
	$(CC) $(CFLAGS) -c ../capture/surface.c -o build/surface.o

build/resolve.o: ../capture/resolve.c ../capture/resolve.h ../capture/resolve_commands.h ../capture/bridge.h ../capture/surface.h
	@mkdir -p build/exefs
	$(CC) $(CFLAGS) -c ../capture/resolve.c -o build/resolve.o

$(TARGET).nsp: $(OBJS) liteview-nx.json
	$(CC) $(LDFLAGS) $(OBJS) -lnx -o build/liteview-nx.elf
	$(ELF2NSO) build/liteview-nx.elf build/exefs/main
	$(NPDMTOOL) liteview-nx.json build/exefs/main.npdm
	$(BUILD_PFS) build/exefs $(TARGET).nsp

clean:
	rm -rf build liteview-nx.nsp
