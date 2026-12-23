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

drm_fmt_to_vk :: proc(drm_fmt: u32) -> vk.Format {
	// XB24 (0x34324258) / AB24 (0x34324241) -> R8G8B8A8_UNORM
	if drm_fmt == 0x34324258 || drm_fmt == 0x34324241 {
		return .R8G8B8A8_UNORM
	}
	// XB30 (0x30334258) / AB30 (0x30334241) -> A2B10G10R10_UNORM_PACK32
	if drm_fmt == 0x30334258 || drm_fmt == 0x30334241 {
		return .A2B10G10R10_UNORM_PACK32
	}
	// XR30 (0x30335258) / AR30 (0x30335241) -> A2R10G10B10_UNORM_PACK32
	if drm_fmt == 0x30335258 || drm_fmt == 0x30335241 {
		return .A2R10G10B10_UNORM_PACK32
	}
	// XB4H (0x48344258) / AB4H (0x48344241) -> R16G16B16A16_SFLOAT
	if drm_fmt == 0x48344258 || drm_fmt == 0x48344241 {
		return .R16G16B16A16_SFLOAT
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
	if !sok do return -1
	warned^ = false
	return sidx
}

@(private = "file")
kms_resolve_cursor :: proc(enc: ^Vk_Encoder, kms: ^KMS_Cap, cs: KMS_Cursor_State) -> Cursor_Overlay {
	if cs.fb_id == 0 do return {}
	if cs.fb_id != enc.cur_fb_id {
		cexp, cok := kms_cap_export_fb(kms, cs.fb_id)
		if !cok do return {}
		vk_enc_set_cursor_dmabuf(enc, cs.fb_id, cexp.width, cexp.height, drm_fmt_to_vk(cexp.drm_fmt), cexp.modifier, cexp.pitch, cexp.offset, cexp.dmabuf_fd)
	}
	if enc.cur_img == 0 || enc.cur_fb_id != cs.fb_id do return {}
	return {x = cs.x, y = cs.y, w = enc.cur_w, h = enc.cur_h, active = true}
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
	lower_process_priority()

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
	last_cur_fb: u32 = 0
	last_cur_x: i32 = 0
	last_cur_y: i32 = 0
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
		if fb_id == 0 do continue

		cs := cfg.cursor ? kms_cap_cursor_state(kms) : KMS_Cursor_State{}
		cur_vis := cs.fb_id != 0
		cur_changed := cfg.cursor && (cs.fb_id != last_cur_fb || (cur_vis && (cs.x != last_cur_x || cs.y != last_cur_y)))
		if fb_id == last_fb_id && !cur_changed && enc.frame_idx > 0 do continue
		if min_interval_ns > 0 && last_frame_ns > 0 && (now - last_frame_ns) < min_interval_ns do continue

		slot := kms_resolve_slot(&enc, kms, fb_id, &warned_res_mismatch)
		if slot < 0 do continue

		cur := cfg.cursor ? kms_resolve_cursor(&enc, kms, cs) : Cursor_Overlay{}
		if !vk_enc_encode_frame(&enc, now, &w, slot, cur) {
			fmt.eprintln("specula: KMS encode frame failed")
			break
		}
		last_fb_id = fb_id
		last_frame_ns = now
		last_cur_fb = cs.fb_id
		last_cur_x = cs.x
		last_cur_y = cs.y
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
	// Set up signalfd for SIGINT/SIGTERM stop
	mask: Sig_Set
	sigemptyset(&mask)
	sigaddset(&mask, SIGINT)
	sigaddset(&mask, SIGTERM)
	sigprocmask(SIG_BLOCK, &mask, nil)
	sfd := signalfd(-1, &mask, SFD_NONBLOCK | SFD_CLOEXEC)
	defer if sfd >= 0 do close(sfd)

	// 0. Auto-try DRM/KMS direct scanout FIRST (zero compositor blit, zero capture VRAM; composites DRM cursor plane when --cursor is set!)
	kms, needs_cap, kms_ok := kms_cap_open(cfg.output)
	if !kms_ok && needs_cap {
		fmt.eprintln("specula: CAP_SYS_ADMIN not set (run `sudo setcap cap_sys_admin+ep $(which specula)` once for zero-copy DRM/KMS); falling back to Wayland capture.")
	}
	if kms_ok {
		defer kms_cap_close(&kms)
		return run_kms_capture_loop(cfg, &kms, sfd)
	}

	// 1. Init Vulkan Video device FIRST
	enc: Vk_Encoder
	if !vk_enc_init_device(&enc) do return false
	defer vk_enc_destroy(&enc)

	// 2. Open Wayland capture session (double-buffered VRAM DMA-BUF ring matching Windows DXGI!)
	cap: WL_Cap
	if !wl_cap_open(&cap, cfg.output, cfg.cursor) do return false
	defer wl_cap_close(&cap)

	vk_fmt := drm_fmt_to_vk(cap.drm_fmt)
	dmabuf_fds, dmabuf_ok := vk_enc_create_dmabuf_captures(&enc, cap.width, cap.height, vk_fmt, cap.mods[:cap.nmods])
	if !dmabuf_ok do return false

	for i in 0..<ENC_RING {
		if !wl_cap_attach_dmabuf(&cap, i, dmabuf_fds[i], u32(enc.cap_stride[i]), u32(enc.cap_offset[i]), enc.cap_drm_mod[i]) {
			fmt.eprintln("specula: failed to attach DMA-BUF to Wayland")
			return false
		}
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
	lower_process_priority()

	vram_b, sys_b := vk_enc_get_budget(&enc)
	if cfg.stats {
		fmt.eprintfln(
			"specula: [Wayland] %dx%d@%dHz -> %s | qp=%d | VkHeap0(VRAM)=%d B (%.3f MiB) | VkHeap1(SYS)=%d B (%.3f MiB)",
			cap.width, cap.height, cap.refresh_hz, cfg.file, cfg.qp,
			vram_b, f64(vram_b) / 1048576.0,
			sys_b, f64(sys_b) / 1048576.0,
		)
	}

	// 4. Event-driven double-buffered capture + async encode loop (zero fence wait!)
	start_ns := monotonic_ns()
	end_ns: i64 = cfg.duration_sec > 0 ? start_ns + i64(cfg.duration_sec * 1e9) : 0
	min_interval_ns: i64 = cfg.max_fps > 0 ? i64(1_000_000_000 / cfg.max_fps) : 0
	last_frame_ns: i64 = 0
	pending_slot := u32(0)

	if !wl_cap_request_frame(&cap, int(pending_slot)) {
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
			if !wl_cap_request_frame(&cap, int(pending_slot)) do break
			continue
		}

		pts_ns := cap.pts_ns > 0 ? cap.pts_ns : monotonic_ns()
		want_more := !(end_ns > 0 && monotonic_ns() >= end_ns)
		if min_interval_ns > 0 && last_frame_ns > 0 && (pts_ns - last_frame_ns) < min_interval_ns {
			if !want_more || !wl_cap_request_frame(&cap, int(pending_slot)) do break
			continue
		}

		if !vk_enc_encode_frame(&enc, pts_ns, &w) {
			fmt.eprintln("specula: encode frame failed")
			break
		}
		last_frame_ns = pts_ns
		if !want_more do break

		next_ri, ready_ok := vk_enc_wait_next_slot(&enc)
		if !ready_ok do break
		pending_slot = next_ri
		if !wl_cap_request_frame(&cap, int(pending_slot)) do break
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
