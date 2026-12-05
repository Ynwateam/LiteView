DEVKITPRO ?= /opt/devkitpro
CXX       := $(DEVKITPRO)/devkitA64/bin/aarch64-none-elf-g++
NACPTOOL  := $(DEVKITPRO)/tools/bin/nacptool
ELF2NRO   := $(DEVKITPRO)/tools/bin/elf2nro

TARGET    := LiteView
APP_TITLE := LiteView
APP_AUTH  := LiteView
APP_VER   := 1.0.0

ARCH      := -march=armv8-a+crc+crypto -mtune=cortex-a57 -mtp=soft -fPIE
CXXFLAGS  := -g -Wall -Wextra -O2 -ffunction-sections $(ARCH) -D__SWITCH__ -fno-exceptions -std=c++20 -Iinclude -I../capture -I$(DEVKITPRO)/libnx/include
LDFLAGS   := -specs=$(DEVKITPRO)/libnx/switch.specs -g $(ARCH) -L$(DEVKITPRO)/libnx/lib

.PHONY: all clean

all: $(TARGET).ovl

$(TARGET).ovl: source/main.cpp ../capture/bridge.h
	@mkdir -p build
	$(CXX) $(CXXFLAGS) -c source/main.cpp -o build/main.o
	$(CXX) $(LDFLAGS) build/main.o -lnx -o build/$(TARGET).elf
	$(NACPTOOL) --create "$(APP_TITLE)" "$(APP_AUTH)" "$(APP_VER)" build/$(TARGET).nacp
	$(ELF2NRO) build/$(TARGET).elf $(TARGET).ovl --nacp=build/$(TARGET).nacp

clean:
	rm -rf build $(TARGET).ovl
