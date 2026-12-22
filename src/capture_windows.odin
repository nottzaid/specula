#+build windows
package specula

import "core:c"
import "core:fmt"
import "core:strconv"
import "core:sync"
import win32 "core:sys/windows"
import "../mp4"

foreign import dxgi_shim {
	"../win/libdxgicap.a",
}

DXGI_Info :: struct {
	width:          u32,
	height:         u32,
	refresh_hz:     u32,
	luid:           [8]u8,
	has_luid:       c.int,
	is_nt_handle:   c.int,
	shared_handles: [ENC_RING]rawptr,
}

@(default_calling_convention = "c")
foreign dxgi_shim {
	dxgi_cap_open         :: proc(mon_idx: c.int, out_info: ^DXGI_Info) -> rawptr ---
	dxgi_cap_acquire_into :: proc(cap: rawptr, slot: c.int, allow_initial: c.int, timeout_ms: u32) -> c.int ---
	dxgi_cap_close        :: proc(cap: rawptr) ---
}

@(private = "file")
g_stop_flag: i32 = 0

@(private = "file")
ctrl_handler :: proc "system" (ctrl_type: win32.DWORD) -> win32.BOOL {
	if ctrl_type == win32.CTRL_C_EVENT || ctrl_type == win32.CTRL_BREAK_EVENT || ctrl_type == win32.CTRL_CLOSE_EVENT {
		sync.atomic_store(&g_stop_flag, 1)
		return true
	}
	return false
}

foreign import kernel32_ext "system:kernel32.lib"
@(default_calling_convention = "system")
foreign kernel32_ext {
	SetPriorityClass :: proc(hProcess: win32.HANDLE, dwPriorityClass: win32.DWORD) -> win32.BOOL ---
}

load_vk_get_instance_proc_addr :: proc() -> rawptr {
	vk_mod := win32.LoadLibraryW(win32.L("vulkan-1.dll"))
	if vk_mod == nil {
		fmt.eprintln("specula: failed to load vulkan-1.dll")
		return nil
	}
	gipa := win32.GetProcAddress(vk_mod, "vkGetInstanceProcAddr")
	if gipa == nil {
		fmt.eprintln("specula: vkGetInstanceProcAddr not found in vulkan-1.dll")
		return nil
	}
	return gipa
}

lower_process_priority :: proc() {
	SetPriorityClass(win32.GetCurrentProcess(), win32.BELOW_NORMAL_PRIORITY_CLASS)
}

lower_thread_priority :: proc() {
	// Sets lowest CPU priority + IoPriorityVeryLow + MEMORY_PRIORITY_VERY_LOW on Windows!
	win32.SetThreadPriority(win32.GetCurrentThread(), win32.THREAD_MODE_BACKGROUND_BEGIN)
}

@(private = "file")
g_qpc_freq: i64 = 0

monotonic_ns :: proc() -> i64 {
	if g_qpc_freq == 0 {
		f: win32.LARGE_INTEGER
		win32.QueryPerformanceFrequency(&f)
		g_qpc_freq = i64(f)
	}
	now: win32.LARGE_INTEGER
	win32.QueryPerformanceCounter(&now)
	q := i64(now)
	sec := q / g_qpc_freq
	rem := q % g_qpc_freq
	return sec * 1_000_000_000 + (rem * 1_000_000_000) / g_qpc_freq
}

run_capture_loop :: proc(cfg: ^Config) -> bool {
	lower_process_priority()
	win32.SetConsoleCtrlHandler(ctrl_handler, true)

	mon_idx: c.int = 0
	if len(cfg.output) > 0 {
		if v, ok := strconv.parse_int(cfg.output); ok && v >= 0 {
			mon_idx = c.int(v)
		}
	}

	dinfo: DXGI_Info
	cap := dxgi_cap_open(mon_idx, &dinfo)
	if cap == nil do return false
	defer dxgi_cap_close(cap)

	// Init Vulkan Video on the exact same GPU LUID that owns the monitor
	enc: Vk_Encoder
	luid_ptr: ^[8]u8 = dinfo.has_luid != 0 ? &dinfo.luid : nil
	if !vk_enc_init_device(&enc, luid_ptr) {
		if dinfo.is_nt_handle != 0 {
			for h in dinfo.shared_handles do if h != nil do win32.CloseHandle(win32.HANDLE(h))
		}
		return false
	}
	defer vk_enc_destroy(&enc)

	if !vk_enc_import_win32_slots(&enc, dinfo.width, dinfo.height, dinfo.shared_handles, dinfo.is_nt_handle != 0) {
		if dinfo.is_nt_handle != 0 {
			for h in dinfo.shared_handles do if h != nil do win32.CloseHandle(win32.HANDLE(h))
		}
		return false
	}
	// Vulkan does not take ownership of Win32 NT handles on vkAllocateMemory -> close exported copies now
	if dinfo.is_nt_handle != 0 {
		for h in dinfo.shared_handles do if h != nil do win32.CloseHandle(win32.HANDLE(h))
	}

	w: mp4.Writer
	if !mp4.open(&w, cfg.file, dinfo.width, dinfo.height) {
		fmt.eprintfln("specula: failed to open output '%s'", cfg.file)
		return false
	}
	if !vk_enc_setup_pipeline(&enc, dinfo.width, dinfo.height, dinfo.refresh_hz, cfg.qp, cfg.idr_interval, &w) {
		mp4.close(&w)
		return false
	}

	vram_b, sys_b := vk_enc_get_budget(&enc)
	if cfg.stats {
		fmt.eprintfln(
			"specula: [DXGI + Vulkan Video] %dx%d@%dHz -> %s | qp=%d | VkHeap0(VRAM)=%d B (%.3f MiB) | VkHeap1(SYS)=%d B",
			dinfo.width, dinfo.height, dinfo.refresh_hz, cfg.file, cfg.qp,
			vram_b, f64(vram_b) / 1048576.0, sys_b,
		)
	}

	start_ns := monotonic_ns()
	end_ns: i64 = cfg.duration_sec > 0 ? start_ns + i64(cfg.duration_sec * 1e9) : 0
	min_interval_ns: i64 = cfg.max_fps > 0 ? i64(1_000_000_000 / cfg.max_fps) : 0
	last_frame_ns: i64 = 0

	for sync.atomic_load(&g_stop_flag) == 0 {
		now := monotonic_ns()
		if end_ns > 0 && now >= end_ns do break

		// Wait for next ring slot BEFORE copying into its shared DXGI texture (0 GPU-GPU race!)
		ri, ready_ok := vk_enc_wait_next_slot(&enc)
		if !ready_ok do break

		st := dxgi_cap_acquire_into(cap, c.int(ri), enc.frame_idx == 0 ? 1 : 0, 100)
		if st == 0 do continue
		if st < 0 {
			fmt.eprintln("specula: DXGI capture error")
			break
		}

		pts_ns := monotonic_ns()
		if min_interval_ns > 0 && last_frame_ns > 0 && (pts_ns - last_frame_ns) < min_interval_ns {
			continue
		}

		if !vk_enc_encode_frame(&enc, pts_ns, &w, nil, nil, -1) {
			fmt.eprintln("specula: encode frame failed")
			break
		}
		last_frame_ns = pts_ns
	}

	vk_enc_stop_harvester(&enc)
	ok := mp4.close(&w)
	elapsed_s := f64(monotonic_ns() - start_ns) / 1e9
	if cfg.stats {
		avg_fps := elapsed_s > 0 ? f64(enc.frame_idx) / elapsed_s : 0
		mbps := elapsed_s > 0 ? (f64(w.total_bytes) * 8.0) / (elapsed_s * 1e6) : 0
		fmt.eprintfln(
			"specula: done [DXGI] | frames=%d | dur=%.2fs | avg_fps=%.2f | bytes=%d (%.2f Mbps)",
			enc.frame_idx, elapsed_s, avg_fps, w.total_bytes, mbps,
		)
	}
	return ok
}
