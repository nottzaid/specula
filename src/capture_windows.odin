#+build windows
package specula

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:sync"
import win32 "core:sys/windows"
import "vendor:directx/d3d11"
import "vendor:directx/dxgi"
import "../mp4"

@(private = "file")
DXGI_Cap :: struct {
	factory:        ^dxgi.IFactory1,
	adapter:        ^dxgi.IAdapter1,
	output:         ^dxgi.IOutput,
	output1:        ^dxgi.IOutput1,
	dev:            ^d3d11.IDevice,
	ctx:            ^d3d11.IDeviceContext,
	dupl:           ^dxgi.IOutputDuplication,
	shared_tex:     [ENC_RING]^d3d11.ITexture2D,
	copy_ev:        [ENC_RING]^d3d11.IQuery,
	shared_handles: [ENC_RING]rawptr,
	luid:           [8]u8,
	has_luid:       bool,
	is_nt_handle:   bool,
	width:           u32,
	height:          u32,
	refresh_hz:      u32,
	co_inited:       bool,
	cur_x, cur_y:    i32,
	cur_w, cur_h:    u32,
	cur_visible:     bool,
	cur_dirty:       bool,
	cur_rgba:        [dynamic]u8,
	shape_buf:       [dynamic]u8,
	last_frame_slot: int,
	has_frame:       bool,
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

@(private = "file")
dxgi_close_handles :: proc(c: ^DXGI_Cap) {
	if !c.is_nt_handle do return
	for i in 0 ..< ENC_RING {
		if c.shared_handles[i] != nil {
			win32.CloseHandle(win32.HANDLE(c.shared_handles[i]))
			c.shared_handles[i] = nil
		}
	}
}

@(private = "file")
dxgi_cap_close :: proc(c: ^DXGI_Cap) {
	dxgi_close_handles(c)
	for i in 0 ..< ENC_RING {
		if c.copy_ev[i] != nil do c.copy_ev[i]->Release()
		if c.shared_tex[i] != nil do c.shared_tex[i]->Release()
	}
	if c.dupl != nil do c.dupl->Release()
	if c.output1 != nil do c.output1->Release()
	if c.output != nil do c.output->Release()
	if c.ctx != nil do c.ctx->Release()
	if c.dev != nil do c.dev->Release()
	if c.adapter != nil do c.adapter->Release()
	if c.factory != nil do c.factory->Release()
	delete(c.cur_rgba)
	delete(c.shape_buf)
	if c.co_inited do win32.CoUninitialize()
}

@(private = "file")
dxgi_cap_open :: proc(c: ^DXGI_Cap, mon_idx: int) -> bool {
	if win32.SUCCEEDED(win32.CoInitializeEx(nil, .MULTITHREADED)) {
		c.co_inited = true
	}

	if win32.FAILED(dxgi.CreateDXGIFactory1(dxgi.IFactory1_UUID, (^rawptr)(&c.factory))) {
		fmt.eprintln("specula: CreateDXGIFactory1 failed")
		dxgi_cap_close(c)
		return false
	}

	seen := 0
	for ai := u32(0); c.output == nil; ai += 1 {
		ad: ^dxgi.IAdapter1
		if c.factory->EnumAdapters1(ai, &ad) == dxgi.ERROR_NOT_FOUND do break
		for oi := u32(0); ; oi += 1 {
			out: ^dxgi.IOutput
			if ad->EnumOutputs(oi, &out) == dxgi.ERROR_NOT_FOUND do break
			if seen == mon_idx {
				c.adapter = ad
				c.output = out
				c.adapter->AddRef()
				break
			}
			out->Release()
			seen += 1
		}
		ad->Release()
	}
	if c.output == nil {
		fmt.eprintfln("specula: monitor %d not found (total=%d)", mon_idx, seen)
		dxgi_cap_close(c)
		return false
	}

	adesc: dxgi.ADAPTER_DESC1
	if win32.SUCCEEDED(c.adapter->GetDesc1(&adesc)) {
		mem.copy(&c.luid[0], &adesc.AdapterLuid, 8)
		c.has_luid = true
	}

	odesc: dxgi.OUTPUT_DESC
	c.output->GetDesc(&odesc)
	c.width = u32(odesc.DesktopCoordinates.right - odesc.DesktopCoordinates.left)
	c.height = u32(odesc.DesktopCoordinates.bottom - odesc.DesktopCoordinates.top)
	dm: win32.DEVMODEW
	dm.dmSize = size_of(win32.DEVMODEW)
	if win32.EnumDisplaySettingsW(cstring16(&odesc.DeviceName[0]), win32.ENUM_CURRENT_SETTINGS, &dm) && dm.dmDisplayFrequency > 0 {
		c.refresh_hz = u32(dm.dmDisplayFrequency)
	} else {
		c.refresh_hz = 60
	}

	fl: d3d11.FEATURE_LEVEL
	hr := d3d11.CreateDevice(
		c.adapter,
		.UNKNOWN,
		nil,
		{.BGRA_SUPPORT},
		nil,
		0,
		d3d11.SDK_VERSION,
		&c.dev,
		&fl,
		&c.ctx,
	)
	if win32.FAILED(hr) {
		fmt.eprintfln("specula: D3D11CreateDevice failed: 0x%08x", u32(hr))
		dxgi_cap_close(c)
		return false
	}

	// Lowest WDDM GPU scheduling priority (-7) so DXGI copy always yields to games!
	dxgi_dev: ^dxgi.IDevice
	if win32.SUCCEEDED(c.dev->QueryInterface(dxgi.IDevice_UUID, (^rawptr)(&dxgi_dev))) {
		dxgi_dev->SetGPUThreadPriority(-7)
		dxgi_dev->Release()
	}

	if win32.FAILED(c.output->QueryInterface(dxgi.IOutput1_UUID, (^rawptr)(&c.output1))) {
		fmt.eprintln("specula: IDXGIOutput1 QI failed")
		dxgi_cap_close(c)
		return false
	}

	hr = c.output1->DuplicateOutput(c.dev, &c.dupl)
	if win32.FAILED(hr) {
		fmt.eprintfln("specula: DuplicateOutput failed: 0x%08x (requires active desktop session)", u32(hr))
		dxgi_cap_close(c)
		return false
	}

	// Allocate ENC_RING shared VRAM textures for zero-copy Vulkan import (prefer NT handle, fallback KMT)
	td := d3d11.TEXTURE2D_DESC {
		Width      = c.width,
		Height     = c.height,
		MipLevels  = 1,
		ArraySize  = 1,
		Format     = .B8G8R8A8_UNORM,
		SampleDesc = {Count = 1},
		Usage      = .DEFAULT,
		BindFlags  = {.SHADER_RESOURCE},
	}

	try_nt := true
	for i in 0 ..< ENC_RING {
		td.MiscFlags = try_nt ? {.SHARED_NTHANDLE} : {.SHARED}
		hr = c.dev->CreateTexture2D(&td, nil, &c.shared_tex[i])
		if win32.FAILED(hr) && try_nt && i == 0 {
			try_nt = false
			td.MiscFlags = {.SHARED}
			hr = c.dev->CreateTexture2D(&td, nil, &c.shared_tex[i])
		}
		if win32.FAILED(hr) {
			fmt.eprintfln("specula: CreateTexture2D(shared[%d]) failed: 0x%08x", i, u32(hr))
			dxgi_cap_close(c)
			return false
		}

		h: win32.HANDLE
		if try_nt {
			r1: ^dxgi.IResource1
			if win32.FAILED(c.shared_tex[i]->QueryInterface(dxgi.IResource1_UUID, (^rawptr)(&r1))) {
				dxgi_cap_close(c)
				return false
			}
			hr = r1->CreateSharedHandle(nil, {.READ}, nil, &h)
			r1->Release()
		} else {
			r0: ^dxgi.IResource
			if win32.FAILED(c.shared_tex[i]->QueryInterface(dxgi.IResource_UUID, (^rawptr)(&r0))) {
				dxgi_cap_close(c)
				return false
			}
			hr = r0->GetSharedHandle(&h)
			r0->Release()
		}
		if win32.FAILED(hr) || h == nil {
			fmt.eprintfln("specula: shared handle export[%d] failed: 0x%08x", i, u32(hr))
			dxgi_cap_close(c)
			return false
		}
		c.shared_handles[i] = rawptr(h)
		c.is_nt_handle = try_nt

		qd := d3d11.QUERY_DESC{Query = .EVENT}
		if win32.FAILED(c.dev->CreateQuery(&qd, &c.copy_ev[i])) {
			dxgi_cap_close(c)
			return false
		}
	}
	return true
}

@(private = "file")
dxgi_convert_pointer_shape :: proc(c: ^DXGI_Cap, info: dxgi.OUTDUPL_POINTER_SHAPE_INFO, src: []u8) {
	w := info.Width
	h := info.Type == .MONOCHROME ? info.Height / 2 : info.Height
	if w == 0 || h == 0 do return
	resize(&c.cur_rgba, int(w * h * 4))
	dst := mem.slice_data_cast([][4]u8, c.cur_rgba[:])
	pitch := int(info.Pitch)
	xor_off := int(h) * pitch

	for y in 0..<int(h) {
		for x in 0..<int(w) {
			di := y * int(w) + x
			if info.Type == .MONOCHROME {
				ai := y * pitch + (x >> 3)
				if xor_off + ai >= len(src) do continue
				bit := u8(0x80 >> u32(x & 7))
				and_b := (src[ai] & bit) != 0
				xor_b := (src[xor_off + ai] & bit) != 0
				dst[di] = and_b && !xor_b ? {0, 0, 0, 0} : (!and_b && !xor_b ? {0, 0, 0, 255} : {255, 255, 255, 255})
				continue
			}
			si := y * pitch + x * 4
			if si + 3 >= len(src) do continue
			b, g, r, a := src[si + 0], src[si + 1], src[si + 2], src[si + 3]
			if info.Type == .COLOR {
				av := u32(a)
				dst[di] = {u8((u32(r) * av + 127) / 255), u8((u32(g) * av + 127) / 255), u8((u32(b) * av + 127) / 255), a}
			} else {
				dst[di] = (a == 0 || (r | g | b) != 0) ? {r, g, b, 255} : {0, 0, 0, 0}
			}
		}
	}
	c.cur_w, c.cur_h, c.cur_dirty = w, h, true
}

// Acquire next DXGI frame and copy it GPU-to-GPU into shared_tex[slot].
// Returns: 1=captured new frame (or cursor update when want_cursor), 0=timeout/no change, -1=fatal error.
@(private = "file")
dxgi_cap_acquire_into :: proc(c: ^DXGI_Cap, slot: int, allow_initial: bool, want_cursor: bool, timeout_ms: u32) -> int {
	fi: dxgi.OUTDUPL_FRAME_INFO
	res: ^dxgi.IResource

	hr := c.dupl->AcquireNextFrame(timeout_ms, &fi, &res)
	if hr == dxgi.ERROR_WAIT_TIMEOUT do return 0
	if hr == dxgi.ERROR_ACCESS_LOST {
		// Auto-recover across fullscreen transitions, Alt-Tab, UAC
		c.dupl->Release()
		c.dupl = nil
		for _ in 0 ..< 40 {
			win32.Sleep(25)
			if win32.SUCCEEDED(c.output1->DuplicateOutput(c.dev, &c.dupl)) do return 0
		}
		return -1
	}
	if win32.FAILED(hr) do return -1

	cur_changed := false
	if want_cursor {
		if fi.LastMouseUpdateTime != 0 {
			vis := bool(fi.PointerPosition.Visible)
			nx := i32(fi.PointerPosition.Position.x)
			ny := i32(fi.PointerPosition.Position.y)
			if vis != c.cur_visible || (vis && (nx != c.cur_x || ny != c.cur_y)) {
				cur_changed = true
			}
			c.cur_visible = vis
			c.cur_x = nx
			c.cur_y = ny
		}
		if fi.PointerShapeBufferSize > 0 {
			resize(&c.shape_buf, int(fi.PointerShapeBufferSize))
			req: u32 = 0
			sinfo: dxgi.OUTDUPL_POINTER_SHAPE_INFO
			if win32.SUCCEEDED(c.dupl->GetFramePointerShape(fi.PointerShapeBufferSize, raw_data(c.shape_buf), &req, &sinfo)) && req > 0 {
				dxgi_convert_pointer_shape(c, sinfo, c.shape_buf[:req])
				cur_changed = true
			}
		}
	}

	// Skip pure cursor-only wakeups unless --cursor is active and cursor state changed
	if fi.LastPresentTime == 0 && !allow_initial {
		if res != nil do res->Release()
		c.dupl->ReleaseFrame()
		if !want_cursor || !cur_changed || !c.has_frame do return 0
		if slot != c.last_frame_slot {
			c.ctx->CopyResource(c.shared_tex[slot], c.shared_tex[c.last_frame_slot])
			c.ctx->End(c.copy_ev[slot])
			c.ctx->Flush()
			done: win32.BOOL
			for c.ctx->GetData(c.copy_ev[slot], &done, size_of(done), {}) == win32.S_FALSE {
				win32.SwitchToThread()
			}
			c.last_frame_slot = slot
		}
		return 1
	}

	ok := false
	frame_tex: ^d3d11.ITexture2D
	if res != nil && win32.SUCCEEDED(res->QueryInterface(d3d11.ITexture2D_UUID, (^rawptr)(&frame_tex))) {
		fd: d3d11.TEXTURE2D_DESC
		frame_tex->GetDesc(&fd)
		if fd.Width == c.width && fd.Height == c.height {
			c.ctx->CopyResource(c.shared_tex[slot], frame_tex)
			c.ctx->End(c.copy_ev[slot])
			c.ctx->Flush()
			ok = true
		}
		frame_tex->Release()
	}
	if res != nil do res->Release()

	// Release DXGI Desktop Duplication surface immediately so DWM/games are never held back!
	c.dupl->ReleaseFrame()
	if !ok do return 0

	// Wait (~30-60us) for the VRAM-to-VRAM CopyResource DMA to complete before Vulkan compute reads it
	done: win32.BOOL
	for c.ctx->GetData(c.copy_ev[slot], &done, size_of(done), {}) == win32.S_FALSE {
		win32.SwitchToThread()
	}
	c.has_frame = true
	c.last_frame_slot = slot
	return 1
}

run_capture_loop :: proc(cfg: ^Config) -> bool {
	win32.SetConsoleCtrlHandler(ctrl_handler, true)

	mon_idx := 0
	if len(cfg.output) > 0 {
		if v, ok := strconv.parse_int(cfg.output); ok && v >= 0 {
			mon_idx = v
		}
	}

	cap: DXGI_Cap
	if !dxgi_cap_open(&cap, mon_idx) do return false
	defer dxgi_cap_close(&cap)

	// Init Vulkan Video on the exact same GPU LUID that owns the monitor
	enc: Vk_Encoder
	luid_ptr: ^[8]u8 = cap.has_luid ? &cap.luid : nil
	if !vk_enc_init_device(&enc, luid_ptr) do return false
	defer vk_enc_destroy(&enc)

	if !vk_enc_import_win32_slots(&enc, cap.width, cap.height, cap.shared_handles, cap.is_nt_handle) {
		return false
	}
	// Vulkan does not take ownership of Win32 NT handles on vkAllocateMemory -> close exported copies now
	dxgi_close_handles(&cap)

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
			"specula: [DXGI + Vulkan Video] %dx%d@%dHz -> %s | qp=%d | VkHeap0(VRAM)=%d B (%.3f MiB) | VkHeap1(SYS)=%d B",
			cap.width, cap.height, cap.refresh_hz, cfg.file, cfg.qp,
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

		st := dxgi_cap_acquire_into(&cap, int(ri), enc.frame_idx == 0, cfg.cursor, 100)
		if st == 0 do continue
		if st < 0 {
			fmt.eprintln("specula: DXGI capture error")
			break
		}

		pts_ns := monotonic_ns()
		if min_interval_ns > 0 && last_frame_ns > 0 && (pts_ns - last_frame_ns) < min_interval_ns {
			continue
		}

		if cfg.cursor && cap.cur_dirty && cap.cur_w > 0 && cap.cur_h > 0 {
			vk_enc_upload_cursor_rgba(&enc, cap.cur_w, cap.cur_h, cap.cur_rgba[:])
			cap.cur_dirty = false
		}
		cur := Cursor_Overlay {
			x      = cap.cur_x,
			y      = cap.cur_y,
			w      = cap.cur_w,
			h      = cap.cur_h,
			active = cfg.cursor && cap.cur_visible && cap.cur_w > 0 && cap.cur_h > 0,
		}

		if !vk_enc_encode_frame(&enc, pts_ns, &w, -1, cur) {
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
