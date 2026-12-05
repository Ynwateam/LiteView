DEVKITPRO ?= /opt/devkitpro
CC        := $(DEVKITPRO)/devkitA64/bin/aarch64-none-elf-gcc

TARGET    := LiteViewProducer.elf

ARCH      := -march=armv8-a+crc+crypto -mtune=cortex-a57 -mtp=soft -fPIC
ASFLAGS   := $(ARCH)
CFLAGS    := -O2 -Wall -Wextra -fno-plt -fno-builtin -fno-stack-protector -ffunction-sections -fdata-sections $(ARCH) -D__SWITCH__ -I../capture -I$(DEVKITPRO)/libnx/include
LDFLAGS   := -shared -nostdlib -T plugin.ld -z max-page-size=0x1000 -z now -Wl,-Bsymbolic -Wl,--unresolved-symbols=ignore-all $(ARCH)

.PHONY: all clean

all: $(TARGET)

$(TARGET): source/crt0.s source/main.c ../capture/bridge.h plugin.ld
	@mkdir -p build
	$(CC) $(ASFLAGS) -c source/crt0.s -o build/crt0.o
	$(CC) $(CFLAGS) -c source/main.c -o build/main.o
	$(CC) $(LDFLAGS) build/crt0.o build/main.o -o $(TARGET)

clean:
	rm -rf build $(TARGET)
