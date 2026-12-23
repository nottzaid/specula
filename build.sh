#!/bin/sh
set -eu

ODIN="${ODIN:-odin}"
GLSLC="${GLSLC:-glslc}"
MINGW="${MINGW:-x86_64-w64-mingw32-gcc}"
PREFIX="${PREFIX:-$HOME/.local}"

cmd="${1:-linux}"

build_shader() {
	if [ ! -f shaders/bgra_to_nv12.spv ] || [ shaders/bgra_to_nv12.comp -nt shaders/bgra_to_nv12.spv ]; then
		"$GLSLC" -fshader-stage=compute shaders/bgra_to_nv12.comp -o shaders/bgra_to_nv12.spv
	fi
}

case "$cmd" in
	linux)
		build_shader
		"$ODIN" build src -out:specula -o:speed
		;;
	install)
		build_shader
		"$ODIN" build src -out:specula -o:speed
		install -Dm755 specula "$PREFIX/bin/specula"
		;;
	win)
		build_shader
		"$ODIN" build src -target:windows_amd64 -build-mode:obj -use-single-module -o:speed -out:specula_win.obj
		"$MINGW" -municode specula_win.obj -o specula.exe \
			-Wl,--defsym=__chkstk=___chkstk_ms \
			-ld3d11 -ldxgi -lole32 -luuid -lkernel32 -ladvapi32 -lshell32 -luser32 -lbcrypt -lws2_32 -lsynchronization -lntdll
		rm -f specula_win.obj
		;;
	gate)
		"$ODIN" build tools -out:specula-gate -o:speed
		;;
	clean)
		rm -f specula specula.exe specula-gate specula_win.obj shaders/bgra_to_nv12.spv
		;;
	*)
		echo "usage: $0 [linux|install|win|gate|clean]" >&2
		exit 1
		;;
esac
