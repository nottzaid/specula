#+build linux
package specula

import "core:c"
import "core:fmt"
import "core:sys/linux"
import "core:time"
import vk "vendor:vulkan"
import "../mp4"

foreign import libc_sys "system:c"
@(default_calling_convention = "c")
foreign libc_sys {
	setpriority :: proc(which: c.int, who: c.uint, prio: c.int) -> c.int ---
	syscall     :: proc(number: c.long, #c_vararg args: ..any) -> c.long ---
	poll        :: proc(fds: ^Poll_Fd, nfds: c.ulong, timeout: c.int) -> c.int ---
	sigemptyset :: proc(set: ^Sig_Set) -> c.int ---
	sigaddset   :: proc(set: ^Sig_Set, signum: c.int) -> c.int ---
	sigprocmask :: proc(how: c.int, set: ^Sig_Set, oldset: ^Sig_Set) -> c.int ---
	signalfd    :: proc(fd: c.int, mask: ^Sig_Set, flags: c.int) -> c.int ---
	close       :: proc(fd: c.int) -> c.int ---
	read        :: proc(fd: c.int, buf: rawptr, count: c.size_t) -> c.ssize_t ---
}

Poll_Fd :: struct {
	fd:      c.int,
	events:  c.short,
	revents: c.short,
}
Sig_Set :: struct {
	val: [16]c.ulong,
}

POLLIN          :: c.short(0x0001)
SIG_BLOCK       :: c.int(0)
SIGINT          :: c.int(2)
SIGTERM         :: c.int(15)
SFD_NONBLOCK    :: c.int(0o4000)
SFD_CLOEXEC     :: c.int(0o2000000)
PRIO_PROCESS    :: c.int(0)
SYS_ioprio_set  :: c.long(251) // x86_64
IOPRIO_WHO_PROC :: c.int(1)
IOPRIO_IDLE_7   :: c.int((3 << 13) | 7)

foreign import libvk "system:vulkan"
@(default_calling_convention = "c")
foreign libvk {
	vkGetInstanceProcAddr :: proc(instance: vk.Instance, pName: cstring) -> vk.ProcVoidFunction ---
}

load_vk_get_instance_proc_addr :: proc() -> rawptr {
	return rawptr(vkGetInstanceProcAddr)
}

lower_process_priority :: proc() {
	setpriority(PRIO_PROCESS, 0, 19)
	syscall(SYS_ioprio_set, IOPRIO_WHO_PROC, c.int(0), IOPRIO_IDLE_7)
}

lower_thread_priority :: proc() {
	lower_process_priority()
}

monotonic_ns :: proc() -> i64 {
	ts, _ := linux.clock_gettime(.MONOTONIC)
	return i64(ts.time_sec) * 1_000_000_000 + i64(ts.time_nsec)
}

@(private = "file")
req_next_cb :: proc(ctx: rawptr) {
	wl_cap_request_frame((^WL_Cap)(ctx))
}

drm_fmt_to_vk :: proc(drm_fmt: u32) -> vk.Format {
	// XB24 (0x34324258) / AB24 (0x34324241) -> R8G8B8A8_UNORM
	if drm_fmt == 0x34324258 || drm_fmt == 0x34324241 {
		return .R8G8B8A8_UNORM
	}
	// XR24 (0x34325258) / AR24 (0x34325241) -> B8G8R8A8_UNORM
	return .B8G8R8A8_UNORM
}

@(private = "file")
kms_resolve_slot :: proc(enc: ^Vk_Encoder, kms: ^KMS_Cap, fb_id: u32, warned: ^bool) -> int {
	if slot := vk_enc_find_kms_slot(enc, fb_id); slot >= 0 {
		return slot
	}
	exp, ok := kms_cap_export_fb(kms, fb_id)
	if !ok do return -1
	if exp.width != kms.width || exp.height != kms.height {
		close(exp.dmabuf_fd)
		if !warned^ {
			fmt.eprintfln("specula: KMS mode changed (%dx%d != %dx%d); waiting for %dx%d scanout",
				exp.width, exp.height, kms.width, kms.height, kms.width, kms.height)
			warned^ = true
		}
		return -1
	}
	sidx, sok := vk_enc_kms_import_slot(enc, fb_id, exp.width, exp.height, drm_fmt_to_vk(exp.drm_fmt), exp.modifier, exp.pitch, exp.offset, exp.dmabuf_fd)
	if !sok {
		close(exp.dmabuf_fd)
		return -1
	}
	warned^ = false
	return sidx
}

@(private = "file")
run_kms_capture_loop :: proc(cfg: ^Config, kms: ^KMS_Cap, sfd: c.int) -> bool {
	enc: Vk_Encoder
	enc.kms_mode = true
	if !vk_enc_init_device(&enc) do return false
	defer vk_enc_destroy(&enc)

	w: mp4.Writer
	if !mp4.open(&w, cfg.file, kms.width, kms.height) {
		fmt.eprintfln("specula: failed to open output '%s'", cfg.file)
		return false
	}
	if !vk_enc_setup_pipeline(&enc, kms.width, kms.height, kms.refresh_hz, cfg.qp, cfg.idr_interval, &w) {
		mp4.close(&w)
		return false
	}

	vram_b, sys_b := vk_enc_get_budget(&enc)
	if cfg.stats {
		fmt.eprintfln(
			"specula: [DRM/KMS direct scanout] %dx%d@%dHz -> %s | qp=%d | VkHeap0(VRAM)=%d B (%.3f MiB) | VkHeap1(SYS)=%d B",
			kms.width, kms.height, kms.refresh_hz, cfg.file, cfg.qp,
			vram_b, f64(vram_b) / 1048576.0, sys_b,
		)
	}

	start_ns := monotonic_ns()
	end_ns: i64 = cfg.duration_sec > 0 ? start_ns + i64(cfg.duration_sec * 1e9) : 0
	min_interval_ns: i64 = cfg.max_fps > 0 ? i64(1_000_000_000 / cfg.max_fps) : 0
	last_frame_ns: i64 = 0
	last_fb_id: u32 = 0
	warned_res_mismatch := false

	for {
		pfd := Poll_Fd{fd = sfd, events = POLLIN}
		if poll(&pfd, 1, 0) > 0 && (pfd.revents & POLLIN) != 0 {
			sig_buf: [128]u8
			read(sfd, &sig_buf[0], len(sig_buf))
			break
		}
		now := monotonic_ns()
		if end_ns > 0 && now >= end_ns do break

		defer if !kms_cap_wait_vblank(kms) do time.sleep(2 * time.Millisecond)

		fb_id := kms_cap_current_fb_id(kms)
		if fb_id == 0 || (fb_id == last_fb_id && enc.frame_idx > 0) do continue
		if min_interval_ns > 0 && last_frame_ns > 0 && (now - last_frame_ns) < min_interval_ns do continue

		slot := kms_resolve_slot(&enc, kms, fb_id, &warned_res_mismatch)
		if slot < 0 do continue

		if !vk_enc_encode_frame(&enc, now, &w, nil, nil, slot) {
			fmt.eprintln("specula: KMS encode frame failed")
			break
		}
		last_fb_id = fb_id
		last_frame_ns = now
	}

	vk_enc_stop_harvester(&enc)
	ok := mp4.close(&w)
	elapsed_s := f64(monotonic_ns() - start_ns) / 1e9
	if cfg.stats {
		avg_fps := elapsed_s > 0 ? f64(enc.frame_idx) / elapsed_s : 0
		mbps := elapsed_s > 0 ? (f64(w.total_bytes) * 8.0) / (elapsed_s * 1e6) : 0
		fmt.eprintfln(
			"specula: done [KMS] | frames=%d | dur=%.2fs | avg_fps=%.2f | bytes=%d (%.2f Mbps)",
			enc.frame_idx, elapsed_s, avg_fps, w.total_bytes, mbps,
		)
	}
	return ok
}

run_capture_loop :: proc(cfg: ^Config) -> bool {
	lower_process_priority()

	// Set up signalfd for SIGINT/SIGTERM stop
	mask: Sig_Set
	sigemptyset(&mask)
	sigaddset(&mask, SIGINT)
	sigaddset(&mask, SIGTERM)
	sigprocmask(SIG_BLOCK, &mask, nil)
	sfd := signalfd(-1, &mask, SFD_NONBLOCK | SFD_CLOEXEC)
	defer if sfd >= 0 do close(sfd)

	// 0. Auto-try DRM/KMS direct scanout FIRST (zero compositor blit, zero capture VRAM!)
	if !cfg.cursor {
		kms, needs_cap, kms_ok := kms_cap_open(cfg.output)
		if !kms_ok && needs_cap {
			fmt.eprintln("specula: CAP_SYS_ADMIN not set (run `sudo setcap cap_sys_admin+ep $(which specula)` once for zero-copy DRM/KMS); falling back to Wayland capture.")
		}
		if kms_ok {
			defer kms_cap_close(&kms)
			return run_kms_capture_loop(cfg, &kms, sfd)
		}
	}

	// 1. Init Vulkan Video device FIRST
	enc: Vk_Encoder
	if !vk_enc_init_device(&enc) do return false
	defer vk_enc_destroy(&enc)

	// 2. Open Wayland capture session
	cap: WL_Cap
	if !wl_cap_open(&cap, cfg.output, cfg.cursor) do return false
	defer wl_cap_close(&cap)

	vk_fmt := drm_fmt_to_vk(cap.drm_fmt)
	dmabuf_fd, dmabuf_ok := vk_enc_create_dmabuf_capture(&enc, cap.width, cap.height, vk_fmt, cap.mods[:cap.nmods])
	if !dmabuf_ok do return false

	if !wl_cap_attach_dmabuf(&cap, dmabuf_fd, u32(enc.cap_stride), u32(enc.cap_offset), enc.cap_drm_mod) {
		fmt.eprintln("specula: failed to attach DMA-BUF to Wayland")
		return false
	}

	// 3. Open streaming fragmented MP4 writer (posix_fadvise DONTNEED on every GOP flush)
	w: mp4.Writer
	if !mp4.open(&w, cfg.file, cap.width, cap.height) {
		fmt.eprintfln("specula: failed to open output '%s'", cfg.file)
		return false
	}

	if !vk_enc_setup_pipeline(&enc, cap.width, cap.height, cap.refresh_hz, cfg.qp, cfg.idr_interval, &w) {
		mp4.close(&w)
		return false
	}

	vram_b, sys_b := vk_enc_get_budget(&enc)
	if cfg.stats {
		fmt.eprintfln(
			"specula: [Wayland] %dx%d@%dHz -> %s | qp=%d | VkHeap0(VRAM)=%d B (%.3f MiB) | VkHeap1(SYS)=%d B (%.3f MiB)",
			cap.width, cap.height, cap.refresh_hz, cfg.file, cfg.qp,
			vram_b, f64(vram_b) / 1048576.0,
			sys_b, f64(sys_b) / 1048576.0,
		)
	}

	// 4. Event-driven capture + encode loop
	start_ns := monotonic_ns()
	end_ns: i64 = cfg.duration_sec > 0 ? start_ns + i64(cfg.duration_sec * 1e9) : 0
	min_interval_ns: i64 = cfg.max_fps > 0 ? i64(1_000_000_000 / cfg.max_fps) : 0
	last_frame_ns: i64 = 0

	if !wl_cap_request_frame(&cap) {
		mp4.close(&w)
		return false
	}

	for {
		now := monotonic_ns()
		if end_ns > 0 && now >= end_ns do break

		st, stop := wl_cap_wait_event(&cap, sfd, now, end_ns)
		if stop || st == -2 do break
		if st == 0 do continue

		if st == -1 {
			if cap.fail_reason == 2 do break // STOPPED
			if !wl_cap_request_frame(&cap) do break
			continue
		}

		pts_ns := cap.pts_ns > 0 ? cap.pts_ns : monotonic_ns()
		want_more := !(end_ns > 0 && monotonic_ns() >= end_ns)
		if min_interval_ns > 0 && last_frame_ns > 0 && (pts_ns - last_frame_ns) < min_interval_ns {
			if !want_more || !wl_cap_request_frame(&cap) do break
			continue
		}

		cb: proc(rawptr) = want_more ? req_next_cb : nil
		if !vk_enc_encode_frame(&enc, pts_ns, &w, cb, &cap) {
			fmt.eprintln("specula: encode frame failed")
			break
		}
		last_frame_ns = pts_ns
		if !want_more do break
	}

	vk_enc_stop_harvester(&enc)
	ok := mp4.close(&w)
	elapsed_s := f64(monotonic_ns() - start_ns) / 1e9
	if cfg.stats {
		avg_fps := elapsed_s > 0 ? f64(enc.frame_idx) / elapsed_s : 0
		mbps := elapsed_s > 0 ? (f64(w.total_bytes) * 8.0) / (elapsed_s * 1e6) : 0
		fmt.eprintfln(
			"specula: done | frames=%d | dur=%.2fs | avg_fps=%.2f | bytes=%d (%.2f Mbps)",
			enc.frame_idx, elapsed_s, avg_fps, w.total_bytes, mbps,
		)
	}
	return ok
}
