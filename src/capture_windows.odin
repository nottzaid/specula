#+build windows
package specula

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:sync"
import "core:thread"
import win32 "core:sys/windows"
import "vendor:directx/d3d11"
import "vendor:directx/dxgi"
import "../mp4"

// Official D3D11.4/11.5 IIDs & COM vtable slots (from Windows SDK / d3d11_3.h & d3d11_4.h)
@(private = "file") IID_ID3D11Device5        := win32.IID{0x8ffde202, 0xa0e7, 0x45df, {0x9e, 0x01, 0xe8, 0x37, 0x80, 0x1b, 0x5e, 0xa0}}
@(private = "file") IID_ID3D11DeviceContext4 := win32.IID{0x917600da, 0xf58c, 0x4c33, {0x98, 0xd8, 0x3e, 0x15, 0xb3, 0x90, 0xfa, 0x24}}
@(private = "file") IID_ID3D11Fence          := win32.IID{0xaffde9d1, 0x1df7, 0x4bb7, {0x8a, 0x34, 0x0f, 0x46, 0x25, 0x1d, 0xab, 0x80}}

@(private = "file")
com_release :: proc(obj: rawptr) {
	if obj == nil do return
	vt := (cast(^[^]rawptr)obj)^
	(cast(proc "system" (rawptr) -> u32)vt[2])(obj)
}

@(private = "file")
d3d11_create_fence :: proc(dev5: rawptr, init_val: u64, flags: u32, out_fence: ^rawptr) -> win32.HRESULT {
	vt := (cast(^[^]rawptr)dev5)^
	return (cast(proc "system" (rawptr, u64, u32, ^win32.IID, ^rawptr) -> win32.HRESULT)vt[68])(dev5, init_val, flags, &IID_ID3D11Fence, out_fence)
}

@(private = "file")
d3d11_fence_share :: proc(fence: rawptr, out_handle: ^win32.HANDLE) -> win32.HRESULT {
	vt := (cast(^[^]rawptr)fence)^
	return (cast(proc "system" (rawptr, rawptr, u32, cstring16, ^win32.HANDLE) -> win32.HRESULT)vt[7])(fence, nil, 0x10000000, nil, out_handle)
}

@(private = "file")
d3d11_ctx4_signal :: proc(ctx4, fence: rawptr, val: u64) -> win32.HRESULT {
	vt := (cast(^[^]rawptr)ctx4)^
	return (cast(proc "system" (rawptr, rawptr, u64) -> win32.HRESULT)vt[147])(ctx4, fence, val)
}

@(private = "file")
d3d11_ctx4_wait :: proc(ctx4, fence: rawptr, val: u64) -> win32.HRESULT {
	vt := (cast(^[^]rawptr)ctx4)^
	return (cast(proc "system" (rawptr, rawptr, u64) -> win32.HRESULT)vt[148])(ctx4, fence, val)
}

@(private = "file")
DXGI_Cap :: struct {
	factory:        ^dxgi.IFactory1,
	adapter:        ^dxgi.IAdapter1,
	output:         ^dxgi.IOutput,
	output1:        ^dxgi.IOutput1,
	dev:            ^d3d11.IDevice,
	ctx:            ^d3d11.IDeviceContext,
	ctx4:           rawptr,
	copy_fence:     rawptr,
	dupl:           ^dxgi.IOutputDuplication,
	shared_tex:     ^d3d11.ITexture2D,
	copy_ev:        ^d3d11.IQuery,
	shared_handle:  rawptr,
	fence_handle:   rawptr,
	fence_val:      u64,
	luid:           [8]u8,
	has_luid:       bool,
	is_nt_handle:   bool,
	width:          u32,
	height:         u32,
	refresh_hz:     u32,
	co_inited:      bool,
	cur_x, cur_y:   i32,
	cur_w, cur_h:   u32,
	cur_visible:    bool,
	cur_dirty:      bool,
	cur_rgba:       [dynamic]u8,
	shape_buf:      [dynamic]u8,
	has_frame:      bool,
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
	return (q / g_qpc_freq) * 1_000_000_000 + ((q % g_qpc_freq) * 1_000_000_000) / g_qpc_freq
}

@(private = "file")
dxgi_close_handles :: proc(c: ^DXGI_Cap) {
	if c.is_nt_handle && c.shared_handle != nil {
		win32.CloseHandle(win32.HANDLE(c.shared_handle))
		c.shared_handle = nil
	}
	if c.fence_handle != nil {
		win32.CloseHandle(win32.HANDLE(c.fence_handle))
		c.fence_handle = nil
	}
}

@(private = "file")
dxgi_cap_close :: proc(c: ^DXGI_Cap) {
	dxgi_close_handles(c)
	com_release(c.copy_fence)
	com_release(c.ctx4)
	if c.copy_ev != nil do c.copy_ev->Release()
	if c.shared_tex != nil do c.shared_tex->Release()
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

// Fast (~1 ms) monitor & GPU LUID discovery so Vulkan init can run in parallel with D3D11/DXGI init!
@(private = "file")
dxgi_cap_find_output :: proc(c: ^DXGI_Cap, mon_idx: int) -> bool {
	if win32.SUCCEEDED(win32.CoInitializeEx(nil, .MULTITHREADED)) {
		c.co_inited = true
	}
	if win32.FAILED(dxgi.CreateDXGIFactory1(dxgi.IFactory1_UUID, (^rawptr)(&c.factory))) {
		fmt.eprintln("specula: CreateDXGIFactory1 failed")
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
	return true
}

@(private = "file")
dxgi_cap_init_device :: proc(c: ^DXGI_Cap) -> bool {
	fl: d3d11.FEATURE_LEVEL
	hr := d3d11.CreateDevice(c.adapter, .UNKNOWN, nil, {.SINGLETHREADED, .BGRA_SUPPORT}, nil, 0, d3d11.SDK_VERSION, &c.dev, &fl, &c.ctx)
	if win32.FAILED(hr) {
		fmt.eprintfln("specula: D3D11CreateDevice failed: 0x%08x", u32(hr))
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
		return false
	}
	hr = c.output1->DuplicateOutput(c.dev, &c.dupl)
	if win32.FAILED(hr) {
		fmt.eprintfln("specula: DuplicateOutput failed: 0x%08x (requires active desktop session)", u32(hr))
		return false
	}

	// 1 single shared VRAM texture (8 MiB @ 1080p) synced GPU-to-GPU via ID3D11Fence!
	td := d3d11.TEXTURE2D_DESC {
		Width = c.width, Height = c.height, MipLevels = 1, ArraySize = 1,
		Format = .B8G8R8A8_UNORM, SampleDesc = {Count = 1},
		Usage = .DEFAULT, BindFlags = {.SHADER_RESOURCE}, MiscFlags = {.SHARED_NTHANDLE},
	}
	try_nt := true
	hr = c.dev->CreateTexture2D(&td, nil, &c.shared_tex)
	if win32.FAILED(hr) {
		try_nt = false
		td.MiscFlags = {.SHARED}
		hr = c.dev->CreateTexture2D(&td, nil, &c.shared_tex)
	}
	if win32.FAILED(hr) {
		fmt.eprintfln("specula: CreateTexture2D(shared) failed: 0x%08x", u32(hr))
		return false
	}
	h: win32.HANDLE
	if try_nt {
		r1: ^dxgi.IResource1
		if win32.FAILED(c.shared_tex->QueryInterface(dxgi.IResource1_UUID, (^rawptr)(&r1))) do return false
		hr = r1->CreateSharedHandle(nil, {.READ}, nil, &h)
		r1->Release()
	} else {
		r0: ^dxgi.IResource
		if win32.FAILED(c.shared_tex->QueryInterface(dxgi.IResource_UUID, (^rawptr)(&r0))) do return false
		hr = r0->GetSharedHandle(&h)
		r0->Release()
	}
	if win32.FAILED(hr) || h == nil {
		fmt.eprintfln("specula: shared handle export failed: 0x%08x", u32(hr))
		return false
	}
	c.shared_handle = rawptr(h)
	c.is_nt_handle = try_nt

	// D3D11.5 shared timeline fence for 0us GPU-to-GPU sync (fallback to EVENT query only if pre-1703 Win10)
	dev5: rawptr
	if win32.SUCCEEDED(c.dev->QueryInterface(&IID_ID3D11Device5, &dev5)) {
		if win32.SUCCEEDED(c.ctx->QueryInterface(&IID_ID3D11DeviceContext4, &c.ctx4)) {
			fh: win32.HANDLE
			if win32.SUCCEEDED(d3d11_create_fence(dev5, 0, 0x2, &c.copy_fence)) &&
			   win32.SUCCEEDED(d3d11_fence_share(c.copy_fence, &fh)) && fh != nil {
				c.fence_handle = rawptr(fh)
			} else {
				com_release(c.copy_fence); c.copy_fence = nil
				com_release(c.ctx4); c.ctx4 = nil
			}
		}
		com_release(dev5)
	}
	if c.fence_handle == nil {
		qd := d3d11.QUERY_DESC{Query = .EVENT}
		if win32.FAILED(c.dev->CreateQuery(&qd, &c.copy_ev)) do return false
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

// Acquire next DXGI frame and copy it GPU-to-GPU into shared_tex (0us CPU wait via ID3D11Fence!).
// Returns: st (1=new frame, 2=cursor-only update, 0=timeout/no change, -1=fatal), wait_val (timeline value for Vulkan).
@(private = "file")
dxgi_cap_acquire :: proc(c: ^DXGI_Cap, allow_initial, want_cursor: bool, timeout_ms: u32) -> (st: int, wait_val: u64) {
	fi: dxgi.OUTDUPL_FRAME_INFO
	res: ^dxgi.IResource

	hr := c.dupl->AcquireNextFrame(timeout_ms, &fi, &res)
	if hr == dxgi.ERROR_WAIT_TIMEOUT do return 0, 0
	if hr == dxgi.ERROR_ACCESS_LOST {
		c.dupl->Release()
		c.dupl = nil
		for _ in 0 ..< 40 {
			win32.Sleep(25)
			if win32.SUCCEEDED(c.output1->DuplicateOutput(c.dev, &c.dupl)) do return 0, 0
		}
		return -1, 0
	}
	if win32.FAILED(hr) do return -1, 0

	cur_changed := false
	if want_cursor {
		if fi.LastMouseUpdateTime != 0 {
			vis := bool(fi.PointerPosition.Visible)
			nx, ny := i32(fi.PointerPosition.Position.x), i32(fi.PointerPosition.Position.y)
			if vis != c.cur_visible || (vis && (nx != c.cur_x || ny != c.cur_y)) do cur_changed = true
			c.cur_visible, c.cur_x, c.cur_y = vis, nx, ny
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

	if fi.LastPresentTime == 0 && !allow_initial {
		if res != nil do res->Release()
		c.dupl->ReleaseFrame()
		if !want_cursor || !cur_changed || !c.has_frame do return 0, 0
		// Reuse last shared_tex; Vulkan waits on current fence_val (already signaled) and advances it by +1
		return 2, c.copy_fence != nil ? c.fence_val : 0
	}

	ok := false
	frame_tex: ^d3d11.ITexture2D
	if res != nil && win32.SUCCEEDED(res->QueryInterface(d3d11.ITexture2D_UUID, (^rawptr)(&frame_tex))) {
		fd: d3d11.TEXTURE2D_DESC
		frame_tex->GetDesc(&fd)
		if fd.Width == c.width && fd.Height == c.height {
			if c.copy_fence != nil && c.fence_val > 0 {
				d3d11_ctx4_wait(c.ctx4, c.copy_fence, c.fence_val)
			}
			c.ctx->CopyResource(c.shared_tex, frame_tex)
			if c.copy_fence != nil {
				c.fence_val += 1
				d3d11_ctx4_signal(c.ctx4, c.copy_fence, c.fence_val)
				wait_val = c.fence_val
			} else {
				c.ctx->End(c.copy_ev)
			}
			c.ctx->Flush()
			ok = true
		}
		frame_tex->Release()
	}
	if res != nil do res->Release()
	c.dupl->ReleaseFrame()
	if !ok do return 0, 0

	if c.copy_fence == nil {
		done: win32.BOOL
		for c.ctx->GetData(c.copy_ev, &done, size_of(done), {}) == win32.S_FALSE {
			win32.SwitchToThread()
		}
	}
	c.has_frame = true
	return 1, wait_val
}

@(private = "file")
Vk_Init_Job :: struct {
	enc:  ^Vk_Encoder,
	luid: ^[8]u8,
	ok:   bool,
}

@(private = "file")
vk_init_thread_proc :: proc(t: ^thread.Thread) {
	j := cast(^Vk_Init_Job)t.data
	j.ok = vk_enc_init_device(j.enc, j.luid)
}

run_capture_loop :: proc(cfg: ^Config) -> bool {
	win32.SetConsoleCtrlHandler(ctrl_handler, true)

	mon_idx := 0
	if len(cfg.output) > 0 {
		if v, ok := strconv.parse_int(cfg.output); ok && v >= 0 do mon_idx = v
	}

	cap: DXGI_Cap
	if !dxgi_cap_find_output(&cap, mon_idx) {
		dxgi_cap_close(&cap)
		return false
	}
	defer dxgi_cap_close(&cap)

	// Overlap D3D11/DXGI init (~200ms) with Vulkan device init (~180ms) on 2 cores -> ~2x faster startup!
	enc: Vk_Encoder
	defer vk_enc_destroy(&enc)
	vk_job := Vk_Init_Job{enc = &enc, luid = cap.has_luid ? &cap.luid : nil}
	vk_th := thread.create(vk_init_thread_proc)
	if vk_th != nil {
		vk_th.data = &vk_job
		thread.start(vk_th)
	} else {
		vk_job.ok = vk_enc_init_device(&enc, vk_job.luid)
	}

	dxgi_ok := dxgi_cap_init_device(&cap)
	if vk_th != nil {
		thread.join(vk_th)
		thread.destroy(vk_th)
	}
	if !dxgi_ok || !vk_job.ok do return false

	if !vk_enc_import_win32(&enc, cap.width, cap.height, cap.shared_handle, cap.is_nt_handle, cap.fence_handle) {
		return false
	}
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
	cur_interval_ns: i64 = max(min_interval_ns, i64(1_000_000_000 / max(cap.refresh_hz, 1)))
	last_frame_ns: i64 = 0

	for sync.atomic_load(&g_stop_flag) == 0 {
		now := monotonic_ns()
		if end_ns > 0 && now >= end_ns do break

		_, ready_ok := vk_enc_wait_next_slot(&enc)
		if !ready_ok do break

		st, wait_val := dxgi_cap_acquire(&cap, enc.frame_idx == 0, cfg.cursor, 100)
		if st == 0 do continue
		if st < 0 {
			fmt.eprintln("specula: DXGI capture error")
			break
		}

		pts_ns := monotonic_ns()
		cap_interval := st == 2 ? cur_interval_ns : min_interval_ns
		if cap_interval > 0 && last_frame_ns > 0 && (pts_ns - last_frame_ns) < cap_interval {
			continue
		}

		if cfg.cursor && cap.cur_dirty && cap.cur_w > 0 && cap.cur_h > 0 {
			vk_enc_upload_cursor_rgba(&enc, cap.cur_w, cap.cur_h, cap.cur_rgba[:])
			cap.cur_dirty = false
		}
		cur := Cursor_Overlay {
			x = cap.cur_x, y = cap.cur_y, w = cap.cur_w, h = cap.cur_h,
			active = cfg.cursor && cap.cur_visible && cap.cur_w > 0 && cap.cur_h > 0,
		}

		if !vk_enc_encode_frame(&enc, pts_ns, &w, -1, cur, wait_val) {
			fmt.eprintln("specula: encode frame failed")
			break
		}
		if wait_val > 0 do cap.fence_val = wait_val + 1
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
