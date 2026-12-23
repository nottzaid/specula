# specula

A small hardware H.264 screen recorder for Linux and Windows.

It records your monitor at its native refresh rate and constant quality (QP 16) straight to MP4. It encodes on the GPU's video hardware, uses around 15 MiB of VRAM, and runs at the lowest GPU, CPU, and disk priority so games and desktop apps don't slow down. Video is flushed in small chunks every couple of seconds, so recordings stay playable even after a crash or power cut.

## Usage

```sh
specula                         # record default monitor to a timestamped .mp4
specula out.mp4                 # record to a specific file
specula ~/Videos/               # save a timestamped file in a directory
specula -m HDMI-A-1 --qp 14     # pick a monitor (index on Windows) and quality (1..51)
specula --duration 30 --fps 60  # stop after 30s, cap at 60 fps
specula --cursor out.mp4        # include mouse cursor
```

Press `Ctrl+C` to stop.

## Build

Requires a GPU with Vulkan H.264 encode (`VK_KHR_video_encode_h264`), Odin, and `glslc`. On Linux you also need `vulkan-icd-loader`; cross-compiling for Windows from Linux needs `x86_64-w64-mingw32-gcc`.

```sh
./build.sh          # build ./specula
./build.sh install  # install to ~/.local/bin/specula
./build.sh win      # cross-compile ./specula.exe
./build.sh gate     # build ./specula-gate and verify binary/muxer/slop budgets
```

On Windows, compile the shader and run `odin build src -out:specula.exe -o:speed` directly.

On Linux, grant `CAP_SYS_ADMIN` once so `specula` can read the display directly without going through the compositor:

```sh
sudo setcap cap_sys_admin+ep ~/.local/bin/specula
```
