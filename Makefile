CC      ?= cc
AR      ?= ar
ODIN    ?= odin
GLSLC   ?= glslc
MINGW   ?= x86_64-w64-mingw32-gcc
MINGWAR ?= x86_64-w64-mingw32-ar
PREFIX  ?= $(HOME)/.local

WL_SRCS := wayland/wl_cap.c \
           wayland/kms_cap.c \
           wayland/ext-image-copy-capture-v1.c \
           wayland/ext-image-capture-source-v1.c \
           wayland/ext-foreign-toplevel-list-v1.c \
           wayland/linux-dmabuf-v1.c
WL_OBJS := $(WL_SRCS:.c=.o)

DRM_CFLAGS := $(shell pkg-config --cflags libdrm 2>/dev/null || echo -I/usr/include/libdrm)
CFLAGS     := -O2 -fPIC $(DRM_CFLAGS)

.PHONY: all linux win install clean

all: linux

linux: specula

shaders/bgra_to_nv12.spv: shaders/bgra_to_nv12.comp
	$(GLSLC) -fshader-stage=compute $< -o $@

wayland/%.o: wayland/%.c
	$(CC) $(CFLAGS) -c $< -o $@

wayland/libwlprotos.a: $(WL_OBJS)
	$(AR) rcs $@ $^

specula: shaders/bgra_to_nv12.spv wayland/libwlprotos.a $(wildcard src/*.odin) mp4/mp4.odin
	$(ODIN) build src -out:$@ -o:speed

win: specula.exe

win/dxgi_cap.o: win/dxgi_cap.c
	$(MINGW) -O2 -c $< -o $@

win/libdxgicap.a: win/dxgi_cap.o
	$(MINGWAR) rcs $@ $^

specula.exe: shaders/bgra_to_nv12.spv win/libdxgicap.a $(wildcard src/*.odin) mp4/mp4.odin
	$(ODIN) build src -target:windows_amd64 -build-mode:obj -use-single-module -o:speed -out:win/specula_odin.obj
	$(MINGW) -municode win/specula_odin.obj win/libdxgicap.a -o $@ \
		-Wl,--defsym=__chkstk=___chkstk_ms \
		-ld3d11 -ldxgi -lole32 -luuid -lkernel32 -ladvapi32 -lshell32 -luser32 -lbcrypt -lws2_32 -lsynchronization -lntdll

install: specula
	install -Dm755 specula $(PREFIX)/bin/specula

clean:
	rm -f specula specula.exe $(WL_OBJS) wayland/libwlprotos.a \
	      win/dxgi_cap.o win/libdxgicap.a win/specula_odin.obj shaders/bgra_to_nv12.spv
