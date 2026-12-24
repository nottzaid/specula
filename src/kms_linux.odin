#+build linux
package specula

import "core:c"
import "core:fmt"
import "core:strings"
import "core:sys/linux"

// Linux DRM/KMS kernel UAPI (uapi/drm/drm.h & uapi/drm/drm_mode.h) — ABI-frozen.
@(private = "file") DRM_IOCTL_SET_CLIENT_CAP         :: u32(0x4010640d)
@(private = "file") DRM_IOCTL_MODE_GETRESOURCES      :: u32(0xc04064a0)
@(private = "file") DRM_IOCTL_MODE_GETCONNECTOR      :: u32(0xc05064a7)
@(private = "file") DRM_IOCTL_MODE_GETENCODER        :: u32(0xc01464a6)
@(private = "file") DRM_IOCTL_MODE_GETCRTC           :: u32(0xc06864a1)
@(private = "file") DRM_IOCTL_MODE_GETPLANERESOURCES :: u32(0xc01064b5)
@(private = "file") DRM_IOCTL_MODE_GETPLANE          :: u32(0xc02064b6)
@(private = "file") DRM_IOCTL_MODE_OBJ_GETPROPERTIES :: u32(0xc02064b9)
@(private = "file") DRM_IOCTL_MODE_GETPROPERTY       :: u32(0xc04064aa)
@(private = "file") DRM_IOCTL_MODE_GETFB2            :: u32(0xc06864ce)
@(private = "file") DRM_IOCTL_PRIME_HANDLE_TO_FD     :: u32(0xc00c642d)
@(private = "file") DRM_IOCTL_GEM_CLOSE              :: u32(0x40086409)
@(private = "file") DRM_IOCTL_WAIT_VBLANK            :: u32(0xc018643a)

@(private = "file") DRM_CLIENT_CAP_UNIVERSAL_PLANES :: u64(2)
@(private = "file") DRM_CLIENT_CAP_ATOMIC           :: u64(3)
@(private = "file") DRM_MODE_OBJECT_PLANE           :: u32(0xeeeeeeee)
@(private = "file") DRM_MODE_CONNECTED              :: u32(1)
@(private = "file") DRM_PLANE_TYPE_PRIMARY          :: u64(1)
@(private = "file") DRM_PLANE_TYPE_CURSOR           :: u64(2)
@(private = "file") DRM_MODE_FB_MODIFIERS           :: u32(2)
@(private = "file") DRM_CLOEXEC                     :: u32(0x80000)

@(private = "file") DRM_VBLANK_RELATIVE        :: u32(0x00000001)
@(private = "file") DRM_VBLANK_SECONDARY       :: u32(0x20000000)
@(private = "file") DRM_VBLANK_HIGH_CRTC_SHIFT :: u32(1)
@(private = "file") DRM_VBLANK_HIGH_CRTC_MASK  :: u32(0x0000003e)

@(private = "file")
DRM_Set_Client_Cap :: struct {
	capability: u64,
	value:      u64,
}
#assert(size_of(DRM_Set_Client_Cap) == 16)

@(private = "file")
DRM_Mode_Card_Res :: struct {
	fb_id_ptr:        u64,
	crtc_id_ptr:      u64,
	connector_id_ptr: u64,
	encoder_id_ptr:   u64,
	count_fbs:        u32,
	count_crtcs:      u32,
	count_connectors: u32,
	count_encoders:   u32,
	min_width:        u32,
	max_width:        u32,
	min_height:       u32,
	max_height:       u32,
}
#assert(size_of(DRM_Mode_Card_Res) == 64)

@(private = "file")
DRM_Mode_Modeinfo :: struct {
	clock:       u32,
	hdisplay:    u16,
	hsync_start: u16,
	hsync_end:   u16,
	htotal:      u16,
	hskew:       u16,
	vdisplay:    u16,
	vsync_start: u16,
	vsync_end:   u16,
	vtotal:      u16,
	vscan:       u16,
	vrefresh:    u32,
	flags:       u32,
	type:        u32,
	name:        [32]u8,
}
#assert(size_of(DRM_Mode_Modeinfo) == 68)

@(private = "file")
DRM_Mode_Get_Connector :: struct {
	encoders_ptr:      u64,
	modes_ptr:         u64,
	props_ptr:         u64,
	prop_values_ptr:   u64,
	count_modes:       u32,
	count_props:       u32,
	count_encoders:    u32,
	encoder_id:        u32,
	connector_id:      u32,
	connector_type:    u32,
	connector_type_id: u32,
	connection:        u32,
	mm_width:          u32,
	mm_height:         u32,
	subpixel:          u32,
	pad:               u32,
}
#assert(size_of(DRM_Mode_Get_Connector) == 80)

@(private = "file")
DRM_Mode_Get_Encoder :: struct {
	encoder_id:      u32,
	encoder_type:    u32,
	crtc_id:         u32,
	possible_crtcs:  u32,
	possible_clones: u32,
}
#assert(size_of(DRM_Mode_Get_Encoder) == 20)

@(private = "file")
DRM_Mode_Crtc :: struct {
	set_connectors_ptr: u64,
	count_connectors:   u32,
	crtc_id:            u32,
	fb_id:              u32,
	x:                  u32,
	y:                  u32,
	gamma_size:         u32,
	mode_valid:         u32,
	mode:               DRM_Mode_Modeinfo,
}
#assert(size_of(DRM_Mode_Crtc) == 104)

@(private = "file")
DRM_Mode_Get_Plane_Res :: struct {
	plane_id_ptr: u64,
	count_planes: u32,
}
#assert(size_of(DRM_Mode_Get_Plane_Res) == 16)

@(private = "file")
DRM_Mode_Get_Plane :: struct {
	plane_id:           u32,
	crtc_id:            u32,
	fb_id:              u32,
	possible_crtcs:     u32,
	gamma_size:         u32,
	count_format_types: u32,
	format_type_ptr:    u64,
}
#assert(size_of(DRM_Mode_Get_Plane) == 32)

@(private = "file")
DRM_Mode_Obj_Get_Properties :: struct {
	props_ptr:       u64,
	prop_values_ptr: u64,
	count_props:     u32,
	obj_id:          u32,
	obj_type:        u32,
}
#assert(size_of(DRM_Mode_Obj_Get_Properties) == 32)

@(private = "file")
DRM_Mode_Get_Property :: struct {
	values_ptr:       u64,
	enum_blob_ptr:    u64,
	prop_id:          u32,
	flags:            u32,
	name:             [32]u8,
	count_values:     u32,
	count_enum_blobs: u32,
}
#assert(size_of(DRM_Mode_Get_Property) == 64)

@(private = "file")
DRM_Mode_FB_Cmd2 :: struct {
	fb_id:        u32,
	width:        u32,
	height:       u32,
	pixel_format: u32,
	flags:        u32,
	handles:      [4]u32,
	pitches:      [4]u32,
	offsets:      [4]u32,
	modifier:     [4]u64,
}
#assert(size_of(DRM_Mode_FB_Cmd2) == 104)

@(private = "file")
DRM_Prime_Handle :: struct {
	handle: u32,
	flags:  u32,
	fd:     i32,
}
#assert(size_of(DRM_Prime_Handle) == 12)

@(private = "file")
DRM_Gem_Close :: struct {
	handle: u32,
	pad:    u32,
}
#assert(size_of(DRM_Gem_Close) == 8)

@(private = "file")
DRM_Wait_VBlank :: struct {
	type:      u32,
	sequence:  u32,
	tval_sec:  c.long,
	tval_usec: c.long,
}
#assert(size_of(DRM_Wait_VBlank) == 24)

KMS_Cap :: struct {
	fd:              linux.Fd,
	crtc_id:         u32,
	crtc_idx:        u32,
	plane_id:        u32,
	cursor_plane_id: u32,
	cur_prop_x:      u32,
	cur_prop_y:      u32,
	cur_prop_w:      u32,
	cur_prop_h:      u32,
	width:           u32,
	height:          u32,
	refresh_hz:      u32,
	drm_fmt:         u32,
	modifier:        u64,
}

KMS_Cursor_State :: struct {
	fb_id: u32,
	x, y:  i32,
	w, h:  u32,
}

KMS_FB_Export :: struct {
	fb_id:       u32,
	width:       u32,
	height:      u32,
	drm_fmt:     u32,
	modifier:    u64,
	plane_count: u32,
	pitches:     [4]u32,
	offsets:     [4]u32,
	dmabuf_fd:   c.int,
}

@(private = "file")
drm_ioctl :: proc(fd: linux.Fd, req: u32, arg: rawptr) -> linux.Errno {
	for {
		ret := int(linux.ioctl(fd, req, uintptr(arg)))
		if ret >= 0 do return .NONE
		err := linux.Errno(-ret)
		if err != .EINTR && err != .EAGAIN do return err
	}
}

@(private = "file")
drm_close_gem :: proc(fd: linux.Fd, handle: u32) {
	if handle == 0 do return
	arg := DRM_Gem_Close{handle = handle}
	drm_ioctl(fd, DRM_IOCTL_GEM_CLOSE, &arg)
}

@(private = "file")
drm_close_fb_handles :: proc(fd: linux.Fd, handles: [4]u32) {
	for i in 0 ..< 4 {
		h := handles[i]
		if h == 0 do continue
		dup := false
		for j in 0 ..< i do if handles[j] == h do dup = true
		if !dup do drm_close_gem(fd, h)
	}
}

@(private = "file")
drm_conn_type_name :: proc(ctype: u32) -> string {
	switch ctype {
	case 1:  return "VGA"
	case 2:  return "DVI-I"
	case 3:  return "DVI-D"
	case 4:  return "DVI-A"
	case 10: return "DP"
	case 11: return "HDMI-A"
	case 12: return "HDMI-B"
	case 14: return "eDP"
	case 16: return "DSI"
	case:    return "Unknown"
	}
}

@(private = "file")
drm_inspect_plane :: proc(fd: linux.Fd, plane_id: u32) -> (ptype: u64, px, py, pw, ph: u32, ok: bool) {
	props_id: [64]u32
	props_val: [64]u64
	op := DRM_Mode_Obj_Get_Properties {
		obj_id          = plane_id,
		obj_type        = DRM_MODE_OBJECT_PLANE,
		props_ptr       = u64(uintptr(&props_id[0])),
		prop_values_ptr = u64(uintptr(&props_val[0])),
		count_props     = len(props_id),
	}
	if drm_ioctl(fd, DRM_IOCTL_MODE_OBJ_GETPROPERTIES, &op) != .NONE do return
	n := min(int(op.count_props), len(props_id))
	for j in 0 ..< n {
		pr := DRM_Mode_Get_Property{prop_id = props_id[j]}
		if drm_ioctl(fd, DRM_IOCTL_MODE_GETPROPERTY, &pr) != .NONE do continue
		switch strings.truncate_to_byte(string(pr.name[:]), 0) {
		case "type":   ptype = props_val[j]; ok = true
		case "CRTC_X": px = props_id[j]
		case "CRTC_Y": py = props_id[j]
		case "CRTC_W": pw = props_id[j]
		case "CRTC_H": ph = props_id[j]
		}
	}
	return
}

@(private = "file")
drm_discover_planes :: proc(fd: linux.Fd, crtc_id, crtc_idx: u32) -> (primary, cursor, cx, cy, cw, ch: u32) {
	planes: [64]u32
	pres := DRM_Mode_Get_Plane_Res {
		plane_id_ptr = u64(uintptr(&planes[0])),
		count_planes = len(planes),
	}
	if drm_ioctl(fd, DRM_IOCTL_MODE_GETPLANERESOURCES, &pres) != .NONE do return
	n := min(int(pres.count_planes), len(planes))
	crtc_bit := u32(1) << crtc_idx
	for i in 0 ..< n {
		p := DRM_Mode_Get_Plane{plane_id = planes[i]}
		if drm_ioctl(fd, DRM_IOCTL_MODE_GETPLANE, &p) != .NONE do continue
		if (p.possible_crtcs & crtc_bit) == 0 || (p.crtc_id != crtc_id && p.crtc_id != 0) do continue
		ptype, px, py, pw, ph, ok := drm_inspect_plane(fd, p.plane_id)
		if !ok do continue
		if ptype == DRM_PLANE_TYPE_PRIMARY && primary == 0 {
			primary = p.plane_id
		} else if ptype == DRM_PLANE_TYPE_CURSOR && cursor == 0 {
			cursor, cx, cy, cw, ch = p.plane_id, px, py, pw, ph
		}
	}
	return
}

@(private = "file")
drm_find_active_crtc :: proc(fd: linux.Fd, want_output: string) -> (crtc_id, crtc_idx, width, height, hz: u32, ok: bool) {
	crtcs: [32]u32
	conns: [64]u32
	res := DRM_Mode_Card_Res {
		crtc_id_ptr      = u64(uintptr(&crtcs[0])),
		connector_id_ptr = u64(uintptr(&conns[0])),
		count_crtcs      = len(crtcs),
		count_connectors = len(conns),
	}
	if drm_ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res) != .NONE do return

	nc := min(int(res.count_connectors), len(conns))
	nk := min(int(res.count_crtcs), len(crtcs))
	dummy_mode: DRM_Mode_Modeinfo
	name_buf: [64]u8

	for ci in 0 ..< nc {
		conn := DRM_Mode_Get_Connector {
			connector_id = conns[ci],
			modes_ptr    = u64(uintptr(&dummy_mode)),
			count_modes  = 1,
		}
		if drm_ioctl(fd, DRM_IOCTL_MODE_GETCONNECTOR, &conn) != .NONE do continue
		if conn.connection != DRM_MODE_CONNECTED || conn.encoder_id == 0 do continue

		cname := fmt.bprintf(name_buf[:], "%s-%d", drm_conn_type_name(conn.connector_type), conn.connector_type_id)
		if len(want_output) > 0 && cname != want_output do continue

		enc := DRM_Mode_Get_Encoder{encoder_id = conn.encoder_id}
		if drm_ioctl(fd, DRM_IOCTL_MODE_GETENCODER, &enc) != .NONE || enc.crtc_id == 0 do continue

		for k in 0 ..< nk {
			if crtcs[k] != enc.crtc_id do continue
			crtc := DRM_Mode_Crtc{crtc_id = enc.crtc_id}
			if drm_ioctl(fd, DRM_IOCTL_MODE_GETCRTC, &crtc) != .NONE || crtc.mode_valid == 0 do break
			return enc.crtc_id, u32(k), u32(crtc.mode.hdisplay), u32(crtc.mode.vdisplay), crtc.mode.vrefresh != 0 ? crtc.mode.vrefresh : 60, true
		}
	}
	return
}

kms_cap_open :: proc(want_output: string) -> (cap: KMS_Cap, needs_cap_sys_admin: bool, ok: bool) {
	path_buf: [32]u8
	for card in 0 ..< 8 {
		path := fmt.bprintf(path_buf[:], "/dev/dri/card%d\x00", card)
		fd, err := linux.open(cstring(raw_data(path)), {.CLOEXEC})
		if err != .NONE do continue

		cap_up := DRM_Set_Client_Cap{capability = DRM_CLIENT_CAP_UNIVERSAL_PLANES, value = 1}
		cap_at := DRM_Set_Client_Cap{capability = DRM_CLIENT_CAP_ATOMIC, value = 1}
		drm_ioctl(fd, DRM_IOCTL_SET_CLIENT_CAP, &cap_up)
		drm_ioctl(fd, DRM_IOCTL_SET_CLIENT_CAP, &cap_at)

		crtc_id, crtc_idx, w, h, hz, found := drm_find_active_crtc(fd, want_output)
		if !found {
			linux.close(fd)
			continue
		}

		plane_id, cur_plane_id, cx, cy, cw, ch := drm_discover_planes(fd, crtc_id, crtc_idx)
		cap = KMS_Cap {
			fd              = fd,
			crtc_id         = crtc_id,
			crtc_idx        = crtc_idx,
			plane_id        = plane_id,
			cursor_plane_id = cur_plane_id,
			cur_prop_x      = cx,
			cur_prop_y      = cy,
			cur_prop_w      = cw,
			cur_prop_h      = ch,
			width           = w,
			height          = h,
			refresh_hz      = hz,
		}

		fb_id := kms_cap_current_fb_id(&cap)
		if fb_id == 0 {
			linux.close(fd)
			continue
		}

		fb2 := DRM_Mode_FB_Cmd2{fb_id = fb_id}
		if drm_ioctl(fd, DRM_IOCTL_MODE_GETFB2, &fb2) != .NONE {
			linux.close(fd)
			return {}, false, false
		}
		if fb2.handles[0] == 0 {
			// Hardware CRTC exists, only CAP_SYS_ADMIN is missing!
			linux.close(fd)
			return {}, true, false
		}

		prime := DRM_Prime_Handle{handle = fb2.handles[0], flags = DRM_CLOEXEC}
		perr := drm_ioctl(fd, DRM_IOCTL_PRIME_HANDLE_TO_FD, &prime)
		drm_close_fb_handles(fd, fb2.handles)
		if perr != .NONE || prime.fd < 0 {
			linux.close(fd)
			return {}, false, false
		}
		linux.close(linux.Fd(prime.fd))

		cap.drm_fmt = fb2.pixel_format
		cap.modifier = (fb2.flags & DRM_MODE_FB_MODIFIERS) != 0 ? fb2.modifier[0] : 0
		return cap, false, true
	}
	return {}, false, false
}

kms_cap_current_fb_id :: proc(c: ^KMS_Cap) -> u32 {
	crtc := DRM_Mode_Crtc{crtc_id = c.crtc_id}
	if drm_ioctl(c.fd, DRM_IOCTL_MODE_GETCRTC, &crtc) == .NONE && crtc.fb_id != 0 {
		return crtc.fb_id
	}
	if c.plane_id != 0 {
		plane := DRM_Mode_Get_Plane{plane_id = c.plane_id}
		if drm_ioctl(c.fd, DRM_IOCTL_MODE_GETPLANE, &plane) == .NONE && plane.fb_id != 0 {
			return plane.fb_id
		}
	}
	return 0
}

kms_cap_cursor_state :: proc(c: ^KMS_Cap) -> KMS_Cursor_State {
	if c.cursor_plane_id == 0 do return {}
	plane := DRM_Mode_Get_Plane{plane_id = c.cursor_plane_id}
	if drm_ioctl(c.fd, DRM_IOCTL_MODE_GETPLANE, &plane) != .NONE || plane.fb_id == 0 || plane.crtc_id != c.crtc_id {
		return {}
	}
	props_id: [64]u32
	props_val: [64]u64
	op := DRM_Mode_Obj_Get_Properties {
		obj_id          = c.cursor_plane_id,
		obj_type        = DRM_MODE_OBJECT_PLANE,
		props_ptr       = u64(uintptr(&props_id[0])),
		prop_values_ptr = u64(uintptr(&props_val[0])),
		count_props     = len(props_id),
	}
	if drm_ioctl(c.fd, DRM_IOCTL_MODE_OBJ_GETPROPERTIES, &op) != .NONE do return {}
	st := KMS_Cursor_State{fb_id = plane.fb_id}
	n := min(int(op.count_props), len(props_id))
	for j in 0 ..< n {
		switch props_id[j] {
		case c.cur_prop_x: st.x = i32(i64(props_val[j]))
		case c.cur_prop_y: st.y = i32(i64(props_val[j]))
		case c.cur_prop_w: st.w = u32(props_val[j])
		case c.cur_prop_h: st.h = u32(props_val[j])
		}
	}
	return st
}

kms_cap_export_fb :: proc(cap: ^KMS_Cap, fb_id: u32) -> (exp: KMS_FB_Export, ok: bool) {
	fb2 := DRM_Mode_FB_Cmd2{fb_id = fb_id}
	if drm_ioctl(cap.fd, DRM_IOCTL_MODE_GETFB2, &fb2) != .NONE || fb2.handles[0] == 0 {
		return {}, false
	}
	plane_count: u32 = 0
	disjoint := false
	for i in 0 ..< 4 {
		if fb2.handles[i] == 0 do break
		plane_count += 1
		if fb2.handles[i] != fb2.handles[0] do disjoint = true
	}
	if disjoint {
		drm_close_fb_handles(cap.fd, fb2.handles)
		return {}, false
	}
	prime := DRM_Prime_Handle{handle = fb2.handles[0], flags = DRM_CLOEXEC}
	perr := drm_ioctl(cap.fd, DRM_IOCTL_PRIME_HANDLE_TO_FD, &prime)
	drm_close_fb_handles(cap.fd, fb2.handles)
	if perr != .NONE || prime.fd < 0 {
		return {}, false
	}
	return KMS_FB_Export {
		fb_id       = fb_id,
		width       = fb2.width,
		height      = fb2.height,
		drm_fmt     = fb2.pixel_format,
		modifier    = (fb2.flags & DRM_MODE_FB_MODIFIERS) != 0 ? fb2.modifier[0] : 0,
		plane_count = plane_count,
		pitches     = fb2.pitches,
		offsets     = fb2.offsets,
		dmabuf_fd   = c.int(prime.fd),
	}, true
}

kms_cap_wait_vblank :: proc(c: ^KMS_Cap) -> bool {
	vbl := DRM_Wait_VBlank {
		type     = DRM_VBLANK_RELATIVE,
		sequence = 1,
	}
	if c.crtc_idx == 1 {
		vbl.type |= DRM_VBLANK_SECONDARY
	} else if c.crtc_idx > 1 {
		vbl.type |= (c.crtc_idx << DRM_VBLANK_HIGH_CRTC_SHIFT) & DRM_VBLANK_HIGH_CRTC_MASK
	}
	return drm_ioctl(c.fd, DRM_IOCTL_WAIT_VBLANK, &vbl) == .NONE
}

kms_cap_close :: proc(c: ^KMS_Cap) {
	if c.fd >= 0 {
		linux.close(c.fd)
		c.fd = -1
	}
}
