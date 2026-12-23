#+build linux
package specula

import "core:c"
import "core:encoding/endian"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/linux"

// Wayland wire protocol (ABI-frozen opcodes for wl_display, wl_registry, wl_output,
// wl_buffer, zwp_linux_dmabuf_v1, ext_image_capture_source_v1, ext_image_copy_capture_v1).
@(private = "file") WL_DISPLAY_ID               :: u32(1)
@(private = "file") WL_DISPLAY_SYNC             :: u16(0)
@(private = "file") WL_DISPLAY_GET_REGISTRY     :: u16(1)
@(private = "file") WL_DISPLAY_EV_ERROR         :: u16(0)
@(private = "file") WL_DISPLAY_EV_DELETE_ID     :: u16(1)

@(private = "file") WL_REGISTRY_BIND            :: u16(0)
@(private = "file") WL_REGISTRY_EV_GLOBAL       :: u16(0)

@(private = "file") WL_CALLBACK_EV_DONE         :: u16(0)

@(private = "file") WL_OUTPUT_EV_MODE           :: u16(1)
@(private = "file") WL_OUTPUT_EV_NAME           :: u16(4)
@(private = "file") WL_OUTPUT_MODE_CURRENT      :: u32(1)

@(private = "file") WL_BUFFER_DESTROY           :: u16(0)

@(private = "file") DMABUF_CREATE_PARAMS        :: u16(1)
@(private = "file") BUF_PARAMS_DESTROY          :: u16(0)
@(private = "file") BUF_PARAMS_ADD              :: u16(1)
@(private = "file") BUF_PARAMS_CREATE_IMMED     :: u16(3)

@(private = "file") OUT_SRC_MGR_CREATE_SOURCE   :: u16(0)
@(private = "file") CAP_SRC_DESTROY             :: u16(0)

@(private = "file") CAP_MGR_CREATE_SESSION      :: u16(0)
@(private = "file") CAP_OPT_PAINT_CURSORS       :: u32(1)

@(private = "file") CAP_SESS_CREATE_FRAME       :: u16(0)
@(private = "file") CAP_SESS_DESTROY            :: u16(1)
@(private = "file") CAP_SESS_EV_BUFFER_SIZE     :: u16(0)
@(private = "file") CAP_SESS_EV_DMABUF_FORMAT   :: u16(3)
@(private = "file") CAP_SESS_EV_DONE            :: u16(4)
@(private = "file") CAP_SESS_EV_STOPPED         :: u16(5)

@(private = "file") CAP_FRAME_DESTROY           :: u16(0)
@(private = "file") CAP_FRAME_ATTACH_BUFFER     :: u16(1)
@(private = "file") CAP_FRAME_DAMAGE_BUFFER     :: u16(2)
@(private = "file") CAP_FRAME_CAPTURE           :: u16(3)
@(private = "file") CAP_FRAME_EV_PTIME          :: u16(2)
@(private = "file") CAP_FRAME_EV_READY          :: u16(3)
@(private = "file") CAP_FRAME_EV_FAILED         :: u16(4)

@(private = "file") SOL_SOCKET_LINUX            :: i32(1)
@(private = "file") SCM_RIGHTS_LINUX            :: i32(1)
@(private = "file") WL_MAX_MODS                 :: 32
@(private = "file") WL_MAX_OUTPUTS              :: 16

@(private = "file")
CMsg_Hdr :: struct {
	cmsg_len:   uint,
	cmsg_level: i32,
	cmsg_type:  i32,
}
#assert(size_of(CMsg_Hdr) == 16)

@(private = "file")
CMsg_FD :: struct {
	hdr:  CMsg_Hdr,
	fd:   i32,
	_pad: u32,
}
#assert(size_of(CMsg_FD) == 24)

@(private = "file")
WL_Output :: struct {
	id:         u32,
	refresh_hz: u32,
}

WL_Cap :: struct {
	fd:             linux.Fd,
	next_id:        u32,
	free_ids:       [64]u32,
	nfree_ids:      int,

	reg_id:         u32,
	sync_cb_id:     u32,
	sync_done:      bool,
	cap_mgr_id:     u32,
	out_src_mgr_id: u32,
	dmabuf_id:      u32,

	want_output:    string,
	outputs:        [WL_MAX_OUTPUTS]WL_Output,
	noutputs:       int,
	target_out_id:  u32,
	first_out_id:   u32,

	src_id:         u32,
	sess_id:        u32,
	buf_ids:        [ENC_RING]u32,
	cur_frame_id:   u32,

	width:          u32,
	height:         u32,
	refresh_hz:     u32,
	drm_fmt:        u32,
	mods:           [WL_MAX_MODS]u64,
	nmods:          u32,
	got_done:       bool,
	stopped:        bool,

	frame_state:    int, // 0=pending, 1=ready, -1=failed
	fail_reason:    u32,
	pts_ns:         i64,

	rx_buf:         [65536]u8,
	rx_pos:         int,
	rx_len:         int,
}

@(private = "file")
wl_alloc_id :: proc(cap: ^WL_Cap) -> u32 {
	if cap.nfree_ids > 0 {
		cap.nfree_ids -= 1
		return cap.free_ids[cap.nfree_ids]
	}
	id := cap.next_id
	cap.next_id += 1
	return id
}

@(private = "file")
wl_put_u32 :: proc(buf: []u8, pos: ^int, v: u32) {
	endian.put_u32(buf[pos^:pos^ + 4], .Little, v)
	pos^ += 4
}

@(private = "file")
wl_put_hdr :: proc(buf: []u8, pos: ^int, obj_id: u32, opcode: u16, msg_bytes: int) {
	wl_put_u32(buf, pos, obj_id)
	wl_put_u32(buf, pos, (u32(msg_bytes) << 16) | u32(opcode))
}

@(private = "file")
wl_put_str :: proc(buf: []u8, pos: ^int, s: string) {
	slen := len(s) + 1
	padded := (slen + 3) & ~int(3)
	wl_put_u32(buf, pos, u32(slen))
	copy(buf[pos^:pos^ + len(s)], s)
	mem.zero(&buf[pos^ + len(s)], padded - len(s))
	pos^ += padded
}

@(private = "file")
wl_send_raw :: proc(cap: ^WL_Cap, data: []u8, fd_to_send: i32 = -1) -> bool {
	sent := 0
	send_fd := fd_to_send
	for sent < len(data) {
		rem := len(data) - sent
		iov := linux.IO_Vec{base = &data[sent], len = uint(rem)}
		hdr := linux.Msg_Hdr{iov = {iov}}
		cmsg: CMsg_FD
		if send_fd >= 0 {
			cmsg = CMsg_FD {
				hdr = {cmsg_len = 20, cmsg_level = SOL_SOCKET_LINUX, cmsg_type = SCM_RIGHTS_LINUX},
				fd  = send_fd,
			}
			hdr.control = mem.byte_slice(&cmsg, size_of(cmsg))
		}
		n, err := linux.sendmsg(cap.fd, &hdr, {.NOSIGNAL})
		if err == .EINTR do continue
		if err == .EAGAIN {
			pfd := Poll_Fd{fd = c.int(cap.fd), events = 0x0004} // POLLOUT
			poll(&pfd, 1, 1000)
			continue
		}
		if err != .NONE || n <= 0 do return false
		sent += n
		send_fd = -1
	}
	return true
}

@(private = "file")
wl_send_u32s :: proc(cap: ^WL_Cap, obj_id: u32, opcode: u16, args: ..u32) -> bool {
	buf: [64]u8
	pos := 0
	wl_put_hdr(buf[:], &pos, obj_id, opcode, 8 + len(args) * 4)
	for a in args do wl_put_u32(buf[:], &pos, a)
	return wl_send_raw(cap, buf[:pos])
}

@(private = "file")
wl_send_bind :: proc(cap: ^WL_Cap, name: u32, iface: string, ver: u32) -> u32 {
	new_id := wl_alloc_id(cap)
	padded := (len(iface) + 1 + 3) & ~int(3)
	msg_bytes := 8 + 4 + 4 + padded + 4 + 4
	buf: [256]u8
	pos := 0
	wl_put_hdr(buf[:], &pos, cap.reg_id, WL_REGISTRY_BIND, msg_bytes)
	wl_put_u32(buf[:], &pos, name)
	wl_put_str(buf[:], &pos, iface)
	wl_put_u32(buf[:], &pos, ver)
	wl_put_u32(buf[:], &pos, new_id)
	wl_send_raw(cap, buf[:pos])
	return new_id
}

@(private = "file")
wl_get_u32 :: proc(p: []u8, off: int) -> u32 {
	v, _ := endian.get_u32(p[off:off + 4], .Little)
	return v
}

@(private = "file")
wl_get_str :: proc(p: []u8, off: int) -> (s: string, next_off: int, ok: bool) {
	if off + 4 > len(p) do return "", off, false
	slen := int(wl_get_u32(p, off))
	padded := (slen + 3) & ~int(3)
	if slen <= 0 || off + 4 + padded > len(p) do return "", off, false
	return string(p[off + 4 : off + 4 + slen - 1]), off + 4 + padded, true
}

@(private = "file")
wl_dispatch_event :: proc(cap: ^WL_Cap, obj_id: u32, opcode: u16, p: []u8) {
	switch obj_id {
	case WL_DISPLAY_ID:
		if opcode == WL_DISPLAY_EV_ERROR && len(p) >= 12 {
			err_obj := wl_get_u32(p, 0)
			err_code := wl_get_u32(p, 4)
			msg, _, _ := wl_get_str(p, 8)
			fmt.eprintfln("specula: Wayland protocol error on object %d (code %d): %s", err_obj, err_code, msg)
			cap.stopped = true
		} else if opcode == WL_DISPLAY_EV_DELETE_ID && len(p) >= 4 {
			if cap.nfree_ids < len(cap.free_ids) {
				cap.free_ids[cap.nfree_ids] = wl_get_u32(p, 0)
				cap.nfree_ids += 1
			}
		}
		return

	case cap.sync_cb_id:
		if opcode == WL_CALLBACK_EV_DONE {
			cap.sync_done = true
		}
		return

	case cap.reg_id:
		if opcode != WL_REGISTRY_EV_GLOBAL || len(p) < 12 do return
		name := wl_get_u32(p, 0)
		iface, off, ok := wl_get_str(p, 4)
		if !ok || off + 4 > len(p) do return
		ver := wl_get_u32(p, off)
		switch iface {
		case "ext_image_copy_capture_manager_v1":
			cap.cap_mgr_id = wl_send_bind(cap, name, iface, 1)
		case "ext_output_image_capture_source_manager_v1":
			cap.out_src_mgr_id = wl_send_bind(cap, name, iface, 1)
		case "zwp_linux_dmabuf_v1":
			cap.dmabuf_id = wl_send_bind(cap, name, iface, min(ver, 4))
		case "wl_output":
			if cap.noutputs < WL_MAX_OUTPUTS {
				oid := wl_send_bind(cap, name, iface, min(ver, 4))
				cap.outputs[cap.noutputs] = WL_Output{id = oid}
				cap.noutputs += 1
			}
		}
		return

	case cap.sess_id:
		switch opcode {
		case CAP_SESS_EV_BUFFER_SIZE:
			if len(p) >= 8 {
				cap.width = wl_get_u32(p, 0)
				cap.height = wl_get_u32(p, 4)
			}
		case CAP_SESS_EV_DMABUF_FORMAT:
			if len(p) < 8 do return
			drm_fmt := wl_get_u32(p, 0)
			is_good := drm_fmt == 0x34325258 || drm_fmt == 0x34325241 || drm_fmt == 0x34324258 || drm_fmt == 0x34324241
			if !is_good || cap.drm_fmt == 0x34325258 do return // already got XR24
			arr_bytes := int(wl_get_u32(p, 4))
			if 8 + arr_bytes > len(p) do return
			cap.drm_fmt = drm_fmt
			cap.nmods = 0
			cnt := min(arr_bytes / 8, WL_MAX_MODS)
			for i in 0 ..< cnt {
				m, _ := endian.get_u64(p[8 + i * 8 : 8 + (i + 1) * 8], .Little)
				cap.mods[i] = m
			}
			cap.nmods = u32(cnt)
		case CAP_SESS_EV_DONE:
			cap.got_done = true
		case CAP_SESS_EV_STOPPED:
			cap.stopped = true
		}
		return

	case cap.cur_frame_id:
		if cap.cur_frame_id == 0 do return
		switch opcode {
		case CAP_FRAME_EV_PTIME:
			if len(p) >= 12 {
				sec := (u64(wl_get_u32(p, 0)) << 32) | u64(wl_get_u32(p, 4))
				nsec := u64(wl_get_u32(p, 8))
				cap.pts_ns = i64(sec * 1_000_000_000 + nsec)
			}
		case CAP_FRAME_EV_READY:
			cap.frame_state = 1
		case CAP_FRAME_EV_FAILED:
			cap.frame_state = -1
			cap.fail_reason = len(p) >= 4 ? wl_get_u32(p, 0) : 0
		}
		return
	}

	// Check bound wl_output instances
	for i in 0 ..< cap.noutputs {
		if cap.outputs[i].id != obj_id do continue
		if opcode == WL_OUTPUT_EV_MODE && len(p) >= 16 {
			flags := wl_get_u32(p, 0)
			refresh_mhz := i32(wl_get_u32(p, 12))
			if (flags & WL_OUTPUT_MODE_CURRENT) != 0 && refresh_mhz > 0 {
				cap.outputs[i].refresh_hz = u32((refresh_mhz + 500) / 1000)
			}
		} else if opcode == WL_OUTPUT_EV_NAME {
			name, _, ok := wl_get_str(p, 0)
			if !ok do return
			if cap.first_out_id == 0 do cap.first_out_id = obj_id
			if len(cap.want_output) > 0 && name == cap.want_output {
				cap.target_out_id = obj_id
			}
		}
		return
	}
}

@(private = "file")
wl_close_cmsg_fds :: proc(cmsg_bytes: []u8) {
	off := 0
	for off + size_of(CMsg_Hdr) <= len(cmsg_bytes) {
		hdr := (^CMsg_Hdr)(&cmsg_bytes[off])^
		if hdr.cmsg_len < size_of(CMsg_Hdr) || off + int(hdr.cmsg_len) > len(cmsg_bytes) do break
		if hdr.cmsg_level == SOL_SOCKET_LINUX && hdr.cmsg_type == SCM_RIGHTS_LINUX {
			data_off := off + size_of(CMsg_Hdr)
			data_end := off + int(hdr.cmsg_len)
			for p := data_off; p + 4 <= data_end; p += 4 {
				fd := (^i32)(&cmsg_bytes[p])^
				if fd >= 0 do linux.close(linux.Fd(fd))
			}
		}
		step := (int(hdr.cmsg_len) + 7) & ~int(7)
		if step == 0 do break
		off += step
	}
}

@(private = "file")
wl_dispatch_buffered :: proc(cap: ^WL_Cap) {
	for cap.rx_len - cap.rx_pos >= 8 {
		obj_id := wl_get_u32(cap.rx_buf[:], cap.rx_pos)
		size_op := wl_get_u32(cap.rx_buf[:], cap.rx_pos + 4)
		msg_size := int(size_op >> 16)
		opcode := u16(size_op & 0xffff)
		if msg_size < 8 || msg_size > len(cap.rx_buf) {
			cap.stopped = true
			return
		}
		if cap.rx_len - cap.rx_pos < msg_size do break
		payload := cap.rx_buf[cap.rx_pos + 8 : cap.rx_pos + msg_size]
		cap.rx_pos += msg_size
		wl_dispatch_event(cap, obj_id, opcode, payload)
	}
	if cap.rx_pos == cap.rx_len {
		cap.rx_pos = 0
		cap.rx_len = 0
	}
}

@(private = "file")
wl_read_and_dispatch :: proc(cap: ^WL_Cap) -> bool {
	if cap.rx_pos > 0 && cap.rx_pos < cap.rx_len {
		rem := cap.rx_len - cap.rx_pos
		mem.copy(&cap.rx_buf[0], &cap.rx_buf[cap.rx_pos], rem)
		cap.rx_pos = 0
		cap.rx_len = rem
	} else if cap.rx_pos == cap.rx_len {
		cap.rx_pos = 0
		cap.rx_len = 0
	}

	cmsg_buf: [256]u8
	avail := len(cap.rx_buf) - cap.rx_len
	iov := linux.IO_Vec{base = &cap.rx_buf[cap.rx_len], len = uint(avail)}
	hdr := linux.Msg_Hdr{iov = {iov}, control = cmsg_buf[:]}
	for {
		n, err := linux.recvmsg(cap.fd, &hdr, {.CMSG_CLOEXEC})
		if err == .EINTR do continue
		if err == .EAGAIN do return true
		if err != .NONE || n <= 0 {
			cap.stopped = true
			return false
		}
		if len(hdr.control) > 0 {
			wl_close_cmsg_fds(hdr.control)
		}
		cap.rx_len += n
		wl_dispatch_buffered(cap)
		return !cap.stopped
	}
}

@(private = "file")
wl_roundtrip :: proc(cap: ^WL_Cap) -> bool {
	cap.sync_cb_id = wl_alloc_id(cap)
	cap.sync_done = false
	if !wl_send_u32s(cap, WL_DISPLAY_ID, WL_DISPLAY_SYNC, cap.sync_cb_id) do return false
	for !cap.sync_done && !cap.stopped {
		if !wl_read_and_dispatch(cap) do return false
	}
	cap.sync_cb_id = 0
	return !cap.stopped
}

wl_cap_open :: proc(cap: ^WL_Cap, output_name: string, paint_cursor: bool) -> bool {
	cap.fd = -1
	cap.next_id = 2
	cap.want_output = output_name

	display := os.get_env("WAYLAND_DISPLAY", context.temp_allocator)
	if len(display) == 0 do display = "wayland-0"

	path_buf: [108]u8
	sock_path: string
	if strings.has_prefix(display, "/") {
		sock_path = fmt.bprintf(path_buf[:], "%s", display)
	} else {
		runtime_dir := os.get_env("XDG_RUNTIME_DIR", context.temp_allocator)
		if len(runtime_dir) == 0 {
			fmt.eprintln("specula: XDG_RUNTIME_DIR not set; cannot connect to Wayland")
			return false
		}
		sock_path = fmt.bprintf(path_buf[:], "%s/%s", runtime_dir, display)
	}

	fd, err := linux.socket(.UNIX, .STREAM, {.CLOEXEC}, .HOPOPT)
	if err != .NONE {
		fmt.eprintln("specula: Wayland socket() failed")
		return false
	}
	addr := linux.Sock_Addr_Un{sun_family = .UNIX}
	copy(addr.sun_path[:len(addr.sun_path) - 1], sock_path)
	if linux.connect(fd, &addr) != .NONE {
		fmt.eprintfln("specula: failed to connect to Wayland socket '%s'", sock_path)
		linux.close(fd)
		return false
	}
	cap.fd = fd

	cap.reg_id = wl_alloc_id(cap)
	if !wl_send_u32s(cap, WL_DISPLAY_ID, WL_DISPLAY_GET_REGISTRY, cap.reg_id) {
		wl_cap_close(cap)
		return false
	}
	if !wl_roundtrip(cap) || !wl_roundtrip(cap) {
		wl_cap_close(cap)
		return false
	}

	if cap.cap_mgr_id == 0 || cap.dmabuf_id == 0 {
		fmt.eprintln("specula: missing Wayland ext-image-copy-capture or linux-dmabuf")
		wl_cap_close(cap)
		return false
	}

	out_id := cap.target_out_id != 0 ? cap.target_out_id : cap.first_out_id
	if cap.out_src_mgr_id == 0 || out_id == 0 {
		fmt.eprintfln("specula: output '%s' not found", output_name)
		wl_cap_close(cap)
		return false
	}
	for i in 0 ..< cap.noutputs {
		if cap.outputs[i].id == out_id && cap.outputs[i].refresh_hz > 0 {
			cap.refresh_hz = cap.outputs[i].refresh_hz
			break
		}
	}
	if cap.refresh_hz == 0 do cap.refresh_hz = 60

	cap.src_id = wl_alloc_id(cap)
	wl_send_u32s(cap, cap.out_src_mgr_id, OUT_SRC_MGR_CREATE_SOURCE, cap.src_id, out_id)

	cap.sess_id = wl_alloc_id(cap)
	opts := paint_cursor ? CAP_OPT_PAINT_CURSORS : 0
	wl_send_u32s(cap, cap.cap_mgr_id, CAP_MGR_CREATE_SESSION, cap.sess_id, cap.src_id, opts)

	for !cap.got_done && !cap.stopped {
		if !wl_read_and_dispatch(cap) do break
	}
	if !cap.got_done || cap.width == 0 || cap.height == 0 || cap.nmods == 0 {
		fmt.eprintfln("specula: capture session init failed (w=%d h=%d nmods=%d)", cap.width, cap.height, cap.nmods)
		wl_cap_close(cap)
		return false
	}
	return true
}

wl_cap_attach_dmabuf :: proc(cap: ^WL_Cap, slot: int, dmabuf_fd: c.int, stride, offset: u32, mod: u64) -> bool {
	defer linux.close(linux.Fd(dmabuf_fd))

	params_id := wl_alloc_id(cap)
	if !wl_send_u32s(cap, cap.dmabuf_id, DMABUF_CREATE_PARAMS, params_id) do return false

	// zwp_linux_buffer_params_v1.add(fd[SCM_RIGHTS], plane_idx=0, offset, stride, mod_hi, mod_lo)
	add_buf: [32]u8
	pos := 0
	wl_put_hdr(add_buf[:], &pos, params_id, BUF_PARAMS_ADD, 8 + 5 * 4)
	wl_put_u32(add_buf[:], &pos, 0)
	wl_put_u32(add_buf[:], &pos, offset)
	wl_put_u32(add_buf[:], &pos, stride)
	wl_put_u32(add_buf[:], &pos, u32(mod >> 32))
	wl_put_u32(add_buf[:], &pos, u32(mod & 0xffffffff))
	if !wl_send_raw(cap, add_buf[:pos], i32(dmabuf_fd)) do return false

	cap.buf_ids[slot] = wl_alloc_id(cap)
	if !wl_send_u32s(cap, params_id, BUF_PARAMS_CREATE_IMMED, cap.buf_ids[slot], cap.width, cap.height, cap.drm_fmt, 0) {
		return false
	}
	wl_send_u32s(cap, params_id, BUF_PARAMS_DESTROY)
	return wl_roundtrip(cap)
}

wl_cap_request_frame :: proc(cap: ^WL_Cap, slot: int) -> bool {
	buf: [128]u8
	pos := 0
	if cap.cur_frame_id != 0 {
		wl_put_hdr(buf[:], &pos, cap.cur_frame_id, CAP_FRAME_DESTROY, 8)
		cap.cur_frame_id = 0
	}
	cap.frame_state = 0
	cap.pts_ns = 0
	fid := wl_alloc_id(cap)
	cap.cur_frame_id = fid

	// Batch create_frame + attach_buffer + damage_buffer + capture into one sendmsg!
	wl_put_hdr(buf[:], &pos, cap.sess_id, CAP_SESS_CREATE_FRAME, 12)
	wl_put_u32(buf[:], &pos, fid)

	wl_put_hdr(buf[:], &pos, fid, CAP_FRAME_ATTACH_BUFFER, 12)
	wl_put_u32(buf[:], &pos, cap.buf_ids[slot])

	wl_put_hdr(buf[:], &pos, fid, CAP_FRAME_DAMAGE_BUFFER, 24)
	wl_put_u32(buf[:], &pos, 0)
	wl_put_u32(buf[:], &pos, 0)
	wl_put_u32(buf[:], &pos, cap.width)
	wl_put_u32(buf[:], &pos, cap.height)

	wl_put_hdr(buf[:], &pos, fid, CAP_FRAME_CAPTURE, 8)
	return wl_send_raw(cap, buf[:pos])
}

// Wait for the next Wayland frame event or stop signal.
// Returns st: 1=frame ready, 0=timeout/no frame yet, -1=frame failed, -2=fatal/stopped.
wl_cap_wait_event :: proc(cap: ^WL_Cap, sfd: c.int, now, end_ns: i64) -> (st: int, stop: bool) {
	wl_dispatch_buffered(cap)
	if cap.stopped do return -2, false
	if cap.frame_state != 0 do return cap.frame_state, false

	timeout_ms: c.int = -1
	if end_ns > 0 {
		rem_ms := clamp((end_ns - now + 999_999) / 1_000_000, 1, 5000)
		timeout_ms = c.int(rem_ms)
	}
	pfds := [2]Poll_Fd {
		{fd = c.int(cap.fd), events = POLLIN},
		{fd = sfd, events = POLLIN},
	}
	if poll(&pfds[0], 2, timeout_ms) < 0 do return 0, false
	if (pfds[1].revents & POLLIN) != 0 {
		sig_buf: [128]u8
		read(sfd, &sig_buf[0], len(sig_buf))
		return 0, true
	}
	if (pfds[0].revents & POLLIN) == 0 do return 0, false
	if !wl_read_and_dispatch(cap) do return -2, false
	return cap.frame_state, false
}

wl_cap_close :: proc(cap: ^WL_Cap) {
	if cap.fd < 0 do return
	if cap.cur_frame_id != 0 do wl_send_u32s(cap, cap.cur_frame_id, CAP_FRAME_DESTROY)
	for id in cap.buf_ids do if id != 0 do wl_send_u32s(cap, id, WL_BUFFER_DESTROY)
	if cap.sess_id != 0 do wl_send_u32s(cap, cap.sess_id, CAP_SESS_DESTROY)
	if cap.src_id != 0 do wl_send_u32s(cap, cap.src_id, CAP_SRC_DESTROY)
	linux.close(cap.fd)
	cap.fd = -1
}
