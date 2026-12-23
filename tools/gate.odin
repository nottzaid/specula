package gate

import "core:bytes"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import "../mp4"

Budgets :: struct {
	linux_file_bytes:     u64 `json:"linux_file_bytes"`,
	linux_text_bytes:     u64 `json:"linux_text_bytes"`,
	linux_eh_frame_bytes: u64 `json:"linux_eh_frame_bytes"`,
	linux_dt_needed:      u64 `json:"linux_dt_needed"`,
	win_file_bytes:       u64 `json:"win_file_bytes"`,
	win_text_bytes:       u64 `json:"win_text_bytes"`,
	win_import_dlls:      u64 `json:"win_import_dlls"`,
	src_loc:              u64 `json:"src_loc"`,
	max_control_nesting:  u64 `json:"max_control_nesting"`,
	mux_64k_us:           u64 `json:"mux_64k_us"`,
	mux_min_mib_s:        u64 `json:"mux_min_mib_s"`,
	live_vram_bytes:      u64 `json:"live_vram_bytes"`,
}

rd_u16_le :: proc(b: []u8, o: int) -> u16 { v, _ := endian.get_u16(b[o:], .Little); return v }
rd_u32_le :: proc(b: []u8, o: int) -> u32 { v, _ := endian.get_u32(b[o:], .Little); return v }
rd_u64_le :: proc(b: []u8, o: int) -> u64 { v, _ := endian.get_u64(b[o:], .Little); return v }
rd_u32_be :: proc(b: []u8, o: int) -> u32 { v, _ := endian.get_u32(b[o:], .Big); return v }

cstr_at :: proc(b: []u8, o: int) -> string {
	if o < 0 || o >= len(b) do return ""
	end := o
	for end < len(b) && b[end] != 0 do end += 1
	return string(b[o:end])
}

inspect_elf64 :: proc(path: string) -> (file_b, text_b, eh_b, dt_needed: u64, ok: bool) {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil {
		fmt.eprintfln("FAIL [elf]: cannot read %s: %v", path, err)
		return
	}
	defer delete(data)
	if len(data) < 64 || data[0] != 0x7f || data[1] != 'E' || data[2] != 'L' || data[3] != 'F' || data[4] != 2 {
		fmt.eprintfln("FAIL [elf]: %s is not a valid ELF64 binary", path)
		return
	}
	file_b = u64(len(data))
	shoff := int(rd_u64_le(data, 40))
	shentsize := int(rd_u16_le(data, 58))
	shnum := int(rd_u16_le(data, 60))
	shstrndx := int(rd_u16_le(data, 62))
	if shentsize < 64 || shstrndx >= shnum || shoff + shnum * shentsize > len(data) {
		fmt.eprintln("FAIL [elf]: malformed section header table")
		return
	}
	str_hdr := shoff + shstrndx * shentsize
	str_off := int(rd_u64_le(data, str_hdr + 24))
	str_sz := int(rd_u64_le(data, str_hdr + 32))
	if str_off + str_sz > len(data) do return

	for i in 0..<shnum {
		h := shoff + i * shentsize
		name := cstr_at(data[str_off : str_off + str_sz], int(rd_u32_le(data, h + 0)))
		sh_type := rd_u32_le(data, h + 4)
		sh_off := int(rd_u64_le(data, h + 24))
		sh_sz := rd_u64_le(data, h + 32)
		if name == ".text" do text_b = sh_sz
		if name == ".eh_frame" do eh_b = sh_sz
		if sh_type == 6 { // SHT_DYNAMIC
			for d := sh_off; d + 16 <= sh_off + int(sh_sz) && d + 16 <= len(data); d += 16 {
				tag := rd_u64_le(data, d)
				if tag == 0 do break
				if tag == 1 do dt_needed += 1 // DT_NEEDED
			}
		}
	}
	return file_b, text_b, eh_b, dt_needed, true
}

rva_to_off :: proc(data: []u8, sec_base, nsec: int, rva: u32) -> int {
	for i in 0..<nsec {
		s := sec_base + i * 40
		va := rd_u32_le(data, s + 12)
		vsz := rd_u32_le(data, s + 8)
		rsz := rd_u32_le(data, s + 16)
		raw := rd_u32_le(data, s + 20)
		span := max(vsz, rsz)
		if rva >= va && rva < va + span {
			return int(raw + (rva - va))
		}
	}
	return -1
}

inspect_pe32p :: proc(path: string) -> (file_b, text_b, import_dlls: u64, ok: bool) {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil {
		fmt.eprintfln("FAIL [pe]: cannot read %s: %v", path, err)
		return
	}
	defer delete(data)
	if len(data) < 0x100 || data[0] != 'M' || data[1] != 'Z' {
		fmt.eprintfln("FAIL [pe]: %s is not a valid PE binary", path)
		return
	}
	file_b = u64(len(data))
	pe := int(rd_u32_le(data, 0x3c))
	if pe + 24 > len(data) || string(data[pe : pe + 4]) != "PE\x00\x00" {
		fmt.eprintln("FAIL [pe]: missing PE signature")
		return
	}
	nsec := int(rd_u16_le(data, pe + 6))
	opt_sz := int(rd_u16_le(data, pe + 20))
	opt := pe + 24
	if opt + opt_sz > len(data) || rd_u16_le(data, opt) != 0x020b { // PE32+
		fmt.eprintln("FAIL [pe]: not PE32+")
		return
	}
	sec_base := opt + opt_sz
	if sec_base + nsec * 40 > len(data) do return

	for i in 0..<nsec {
		s := sec_base + i * 40
		name := cstr_at(data[s : s + 8], 0)
		if name == ".text" {
			text_b = u64(rd_u32_le(data, s + 8))
		}
	}

	// DataDirectory[1] = Import Table (at opt + 112 + 8 = opt + 120 in PE32+)
	if opt_sz >= 128 {
		imp_rva := rd_u32_le(data, opt + 120)
		imp_off := rva_to_off(data, sec_base, nsec, imp_rva)
		if imp_rva != 0 && imp_off >= 0 {
			for p := imp_off; p + 20 <= len(data); p += 20 {
				name_rva := rd_u32_le(data, p + 12)
				first_thunk := rd_u32_le(data, p + 16)
				if name_rva == 0 && first_thunk == 0 do break
				import_dlls += 1
			}
		}
	}
	return file_b, text_b, import_dlls, true
}

is_control_line :: proc(trimmed: string) -> bool {
	prefixes := [?]string{"if ", "if(", "else ", "else{", "for ", "for{", "switch ", "switch{", "} else"}
	for p in prefixes {
		if strings.has_prefix(trimmed, p) do return true
	}
	return trimmed == "for {" || trimmed == "else {" || trimmed == "switch {"
}

measure_control_nesting :: proc(src: string) -> u64 {
	stack: [128]bool
	sp := 0
	ctrl_depth := 0
	max_depth := 0

	lines := strings.split_lines(src)
	defer delete(lines)
	for raw in lines {
		line := strings.trim_space(raw)
		if strings.has_prefix(line, "//") || len(line) == 0 do continue
		ctrl_line := is_control_line(line)
		in_str := false
		in_chr := false
		esc := false
		for i := 0; i < len(line); i += 1 {
			ch := line[i]
			if !in_str && !in_chr && ch == '/' && i + 1 < len(line) && line[i + 1] == '/' do break
			if esc { esc = false; continue }
			if ch == '\\' && (in_str || in_chr) { esc = true; continue }
			if ch == '"' && !in_chr { in_str = !in_str; continue }
			if ch == '\'' && !in_str { in_chr = !in_chr; continue }
			if in_str || in_chr do continue

			if ch == '{' {
				is_ctrl := ctrl_line && i == len(line) - 1
				if sp < len(stack) {
					stack[sp] = is_ctrl
					sp += 1
				}
				if is_ctrl {
					ctrl_depth += 1
					if ctrl_depth > max_depth do max_depth = ctrl_depth
				}
			} else if ch == '}' {
				if sp > 0 {
					sp -= 1
					if stack[sp] do ctrl_depth -= 1
				}
			}
		}
	}
	return u64(max_depth)
}

check_static_firewall :: proc() -> (total_loc, max_nest: u64, ok: bool) {
	forbidden_exts := [?]string{".c", ".cpp", ".cc", ".h", ".hpp", ".py", ".rs", ".js", ".ts"}
	dirs := [?]string{"src", "mp4", "shaders"}
	for dir in dirs {
		entries, err := os.read_all_directory_by_path(dir, context.allocator)
		if err != nil {
			fmt.eprintfln("FAIL [static]: cannot scan %s/: %v", dir, err)
			return
		}
		defer os.file_info_slice_delete(entries, context.allocator)
		for fi in entries {
			if fi.type == .Directory do continue
			name := fi.name
			ext := filepath.ext(name)
			if name == "Makefile" || name == "CMakeLists.txt" {
				fmt.eprintfln("FAIL [static]: forbidden build file %s/%s", dir, name)
				return
			}
			for fext in forbidden_exts {
				if ext == fext {
					fmt.eprintfln("FAIL [static]: non-Odin/GLSL source %s/%s", dir, name)
					return
				}
			}
			if ext != ".odin" && ext != ".comp" do continue
			full := fmt.tprintf("%s/%s", dir, name)
			data, rerr := os.read_entire_file_from_path(full, context.allocator)
			if rerr != nil do return
			text := string(data)
			total_loc += u64(strings.count(text, "\n"))
			if len(text) > 0 && text[len(text) - 1] != '\n' do total_loc += 1
			if ext == ".odin" {
				nest := measure_control_nesting(text)
				if nest > max_nest do max_nest = nest
			}
			delete(data)
		}
	}

	spv, serr := os.read_entire_file_from_path("shaders/bgra_to_nv12.spv", context.allocator)
	if serr != nil || len(spv) < 20 || len(spv) % 4 != 0 || rd_u32_le(spv, 0) != 0x07230203 {
		fmt.eprintln("FAIL [shader]: shaders/bgra_to_nv12.spv missing or invalid SPIR-V")
		if serr == nil do delete(spv)
		return
	}
	delete(spv)
	st_comp, ec := os.stat("shaders/bgra_to_nv12.comp", context.allocator)
	st_spv, es := os.stat("shaders/bgra_to_nv12.spv", context.allocator)
	if ec != nil || es != nil {
		fmt.eprintln("FAIL [shader]: stat failed")
		return
	}
	defer { os.file_info_delete(st_comp, context.allocator); os.file_info_delete(st_spv, context.allocator) }
	if time.diff(st_comp.modification_time, st_spv.modification_time) < 0 {
		fmt.eprintln("FAIL [shader]: bgra_to_nv12.spv is older than bgra_to_nv12.comp")
		return
	}
	return total_loc, max_nest, true
}

test_and_bench_mp4 :: proc() -> (mux_64k_us, mux_mib_s: u64, ok: bool) {
	sps_pps := [?]u8{
		0, 0, 0, 1, 0x67, 0x64, 0x00, 0x2a, 0xac, 0xd9, 0x40, 0x78, 0x02, 0x27, 0xe5, 0xc0, 0x44, 0x00, 0x00, 0x03, 0x00, 0x04, 0x00, 0x00, 0x03, 0x00, 0xf0, 0x3c, 0x60, 0xc6, 0x58,
		0, 0, 0, 1, 0x68, 0xeb, 0xe3, 0xcb, 0x22, 0xc0,
	}
	idr_nal := [?]u8{0, 0, 0, 1, 0x65, 0x88, 0x84, 0x21, 0xa0, 0x11, 0x22, 0x33, 0x44, 0x55}
	p_nal   := [?]u8{0, 0, 0, 1, 0x41, 0x9a, 0x22, 0x10, 0x01, 0x02, 0x03, 0x04}

	tmp_path := "/tmp/specula_gate_test.mp4"
	defer os.remove(tmp_path)

	w: mp4.Writer
	if !mp4.open(&w, tmp_path, 1920, 1080) {
		fmt.eprintln("FAIL [mp4]: mp4.open failed")
		return
	}
	mp4.set_sps_pps_from_annexb(&w, sps_pps[:])
	for i in 0..<120 {
		is_idr := i == 0 || i == 60
		pts := i64(i) * 16_666_667
		nal := is_idr ? idr_nal[:] : p_nal[:]
		if !mp4.write_frame_annexb(&w, nal, pts, is_idr) {
			fmt.eprintfln("FAIL [mp4]: write_frame_annexb failed at %d", i)
			mp4.close(&w)
			return
		}
	}
	if !mp4.close(&w) {
		fmt.eprintln("FAIL [mp4]: mp4.close failed")
		return
	}

	data, rerr := os.read_entire_file_from_path(tmp_path, context.allocator)
	if rerr != nil {
		fmt.eprintln("FAIL [mp4]: cannot read back test output")
		return
	}
	defer delete(data)

	if i64(len(data)) != w.file_pos || w.total_bytes == 0 || len(data) < 64 {
		fmt.eprintfln("FAIL [mp4]: size mismatch file=%d file_pos=%d video=%d", len(data), w.file_pos, w.total_bytes)
		return
	}
	off := 0
	box_idx := 0
	moof_cnt := 0
	mdat_cnt := 0
	has_avcc := false
	has_bt709 := false
	bt709_sig := [?]u8{'n', 'c', 'l', 'x', 0, 1, 0, 1, 0, 1}

	for off + 8 <= len(data) {
		sz := int(rd_u32_be(data, off))
		tag := string(data[off + 4 : off + 8])
		if sz < 8 || off + sz > len(data) {
			fmt.eprintfln("FAIL [mp4]: invalid box '%s' size=%d at off=%d", tag, sz, off)
			return
		}
		if box_idx == 0 && tag != "ftyp" { fmt.eprintln("FAIL [mp4]: first box != ftyp"); return }
		if box_idx == 1 {
			if tag != "moov" { fmt.eprintln("FAIL [mp4]: second box != moov"); return }
			moov := data[off : off + sz]
			has_avcc = bytes.index(moov, []u8{'a', 'v', 'c', 'C'}) >= 0
			has_bt709 = bytes.index(moov, bt709_sig[:]) >= 0
		}
		if tag == "moof" do moof_cnt += 1
		if tag == "mdat" do mdat_cnt += 1
		off += sz
		box_idx += 1
	}
	if off != len(data) || !has_avcc || !has_bt709 || moof_cnt != 2 || mdat_cnt != 2 {
		fmt.eprintfln("FAIL [mp4]: bad structure off=%d/%d avcC=%v bt709=%v moof=%d mdat=%d", off, len(data), has_avcc, has_bt709, moof_cnt, mdat_cnt)
		return
	}

	// Microbenchmark: 100 x 64 KiB 4-NALU Annex-B frames through write_frame_annexb_sync
	bench_path := "/tmp/specula_gate_bench.mp4"
	defer os.remove(bench_path)
	frame64 := make([]u8, 65536)
	defer delete(frame64)
	for n in 0..<4 {
		p := n * 16384
		frame64[p + 3] = 1
		frame64[p + 4] = n == 0 ? 0x65 : 0x41
	}

	bw: mp4.Writer
	if !mp4.open(&bw, bench_path, 1920, 1080) do return
	mp4.set_sps_pps_from_annexb(&bw, sps_pps[:])
	mp4.write_frame_annexb(&bw, frame64, 0, true)

	N :: 60
	t0 := time.now()
	for i in 0..<N {
		mp4.write_frame_annexb(&bw, frame64, i64(i + 1) * 16_666_667, false)
	}
	mp4.close(&bw)
	total_us := u64(max(time.duration_microseconds(time.since(t0)), 1))
	per_frame_us := max(total_us / N, 1)
	// N * 64 KiB / total_us -> MiB/s = (N * 65536 * 1_000_000) / (total_us * 1_048_576) = (N * 62500) / total_us
	mib_s := (u64(N) * 62_500) / total_us
	return per_frame_us, mib_s, true
}

run_live_probe :: proc() -> (vram_bytes: u64, ok: bool) {
	live_path := "/tmp/specula_gate_live.mp4"
	defer os.remove(live_path)
	st, _, stderr, err := os.process_exec({command = {"./specula", "--duration", "2", "--stats", live_path}}, context.allocator)
	if err != nil || !st.exited || st.exit_code != 0 {
		fmt.eprintfln("FAIL [live]: specula failed: err=%v code=%d\n%s", err, st.exit_code, string(stderr))
		return
	}
	defer delete(stderr)
	out := string(stderr)
	if idx := strings.index(out, "VkHeap0(VRAM)="); idx >= 0 {
		rest := out[idx + len("VkHeap0(VRAM)="):]
		if sp := strings.index_byte(rest, ' '); sp > 0 {
			if v, vok := strconv.parse_u64(rest[:sp]); vok do vram_bytes = v
		}
	}
	frames: u64 = 0
	if idx := strings.index(out, "frames="); idx >= 0 {
		rest := out[idx + len("frames="):]
		if sp := strings.index_byte(rest, ' '); sp > 0 {
			if f, fok := strconv.parse_u64(rest[:sp]); fok do frames = f
		}
	}
	if frames == 0 || vram_bytes == 0 {
		fmt.eprintfln("FAIL [live]: invalid live stats frames=%d vram=%d\n%s", frames, vram_bytes, out)
		return
	}
	return vram_bytes, true
}

check_le :: proc(name: string, val, lim: u64, fails: ^int) {
	tag := val <= lim ? "PASS" : "FAIL"
	fmt.printfln("  [%s] %-22s %10d <= %10d  (ceiling)", tag, name, val, lim)
	if val > lim do fails^ += 1
}

check_ge :: proc(name: string, val, floor: u64, fails: ^int) {
	tag := val >= floor ? "PASS" : "FAIL"
	fmt.printfln("  [%s] %-22s %10d >= %10d  (floor)", tag, name, val, floor)
	if val < floor do fails^ += 1
}

load_budgets :: proc(path: string) -> (b: Budgets, ok: bool) {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil {
		fmt.eprintfln("FAIL: cannot read %s: %v", path, err)
		return
	}
	defer delete(data)
	if uerr := json.unmarshal(data, &b); uerr != nil {
		fmt.eprintfln("FAIL: invalid JSON in %s: %v", path, uerr)
		return
	}
	return b, true
}

check_monotone :: proc(base_path, cur_path: string) -> bool {
	base, bok := load_budgets(base_path)
	cur, cok := load_budgets(cur_path)
	if !bok || !cok do return false
	fails := 0
	fmt.printfln("Monotone budget ratchet check (%s vs %s):", cur_path, base_path)
	check_le("linux_file_bytes", cur.linux_file_bytes, base.linux_file_bytes, &fails)
	check_le("linux_text_bytes", cur.linux_text_bytes, base.linux_text_bytes, &fails)
	check_le("linux_eh_frame_bytes", cur.linux_eh_frame_bytes, base.linux_eh_frame_bytes, &fails)
	check_le("linux_dt_needed", cur.linux_dt_needed, base.linux_dt_needed, &fails)
	check_le("win_file_bytes", cur.win_file_bytes, base.win_file_bytes, &fails)
	check_le("win_text_bytes", cur.win_text_bytes, base.win_text_bytes, &fails)
	check_le("win_import_dlls", cur.win_import_dlls, base.win_import_dlls, &fails)
	check_le("src_loc", cur.src_loc, base.src_loc, &fails)
	check_le("max_control_nesting", cur.max_control_nesting, base.max_control_nesting, &fails)
	check_le("mux_64k_us", cur.mux_64k_us, base.mux_64k_us, &fails)
	check_ge("mux_min_mib_s", cur.mux_min_mib_s, base.mux_min_mib_s, &fails)
	check_le("live_vram_bytes", cur.live_vram_bytes, base.live_vram_bytes, &fails)
	return fails == 0
}

main :: proc() {
	t_start := time.now()
	mode_dump := false
	mode_ratchet := false
	mode_live := false
	mono_base := ""

	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--ci":
		case "--dump":
			mode_dump = true
		case "--ratchet":
			mode_ratchet = true
		case "--live":
			mode_live = true
		case "--check-monotone":
			if i + 1 < len(args) { i += 1; mono_base = args[i] }
		case:
			fmt.eprintfln("usage: specula-gate [--ci|--live|--dump|--ratchet|--check-monotone BASE_JSON]")
			os.exit(2)
		}
	}

	if len(mono_base) > 0 {
		os.exit(check_monotone(mono_base, "budgets.json") ? 0 : 1)
	}

	m: Budgets
	ok: bool
	m.linux_file_bytes, m.linux_text_bytes, m.linux_eh_frame_bytes, m.linux_dt_needed, ok = inspect_elf64("specula")
	if !ok do os.exit(1)
	m.win_file_bytes, m.win_text_bytes, m.win_import_dlls, ok = inspect_pe32p("specula.exe")
	if !ok do os.exit(1)
	m.src_loc, m.max_control_nesting, ok = check_static_firewall()
	if !ok do os.exit(1)
	m.mux_64k_us, m.mux_min_mib_s, ok = test_and_bench_mp4()
	if !ok do os.exit(1)
	if mode_live {
		m.live_vram_bytes, ok = run_live_probe()
		if !ok do os.exit(1)
	}

	if mode_dump {
		raw, _ := json.marshal(m, {pretty = true})
		fmt.println(string(raw))
		return
	}

	if mode_ratchet {
		pad := proc(v: u64) -> u64 { return (v * 105 + 99) / 100 }
		b := Budgets {
			linux_file_bytes     = pad(m.linux_file_bytes),
			linux_text_bytes     = pad(m.linux_text_bytes),
			linux_eh_frame_bytes = pad(m.linux_eh_frame_bytes),
			linux_dt_needed      = m.linux_dt_needed,
			win_file_bytes       = pad(m.win_file_bytes),
			win_text_bytes       = pad(m.win_text_bytes),
			win_import_dlls      = m.win_import_dlls,
			src_loc              = pad(m.src_loc),
			max_control_nesting  = m.max_control_nesting,
			mux_64k_us           = max(m.mux_64k_us * 3, 250),
			mux_min_mib_s        = max(m.mux_min_mib_s / 3, 200),
			live_vram_bytes      = mode_live ? pad(m.live_vram_bytes) : 40 * 1024 * 1024,
		}
		raw, _ := json.marshal(b, {pretty = true})
		out := strings.concatenate({string(raw), "\n"})
		if werr := os.write_entire_file_from_bytes("budgets.json", transmute([]u8)out); werr != nil {
			fmt.eprintfln("FAIL: cannot write budgets.json: %v", werr)
			os.exit(1)
		}
		fmt.printfln("Wrote budgets.json in %.2f ms", time.duration_milliseconds(time.since(t_start)))
		return
	}

	b, bok := load_budgets("budgets.json")
	if !bok do os.exit(1)

	fails := 0
	fmt.println("specula slop-prevention gate:")
	check_le("linux_file_bytes", m.linux_file_bytes, b.linux_file_bytes, &fails)
	check_le("linux_text_bytes", m.linux_text_bytes, b.linux_text_bytes, &fails)
	check_le("linux_eh_frame_bytes", m.linux_eh_frame_bytes, b.linux_eh_frame_bytes, &fails)
	check_le("linux_dt_needed", m.linux_dt_needed, b.linux_dt_needed, &fails)
	check_le("win_file_bytes", m.win_file_bytes, b.win_file_bytes, &fails)
	check_le("win_text_bytes", m.win_text_bytes, b.win_text_bytes, &fails)
	check_le("win_import_dlls", m.win_import_dlls, b.win_import_dlls, &fails)
	check_le("src_loc", m.src_loc, b.src_loc, &fails)
	check_le("max_control_nesting", m.max_control_nesting, b.max_control_nesting, &fails)
	check_le("mux_64k_us", m.mux_64k_us, b.mux_64k_us, &fails)
	check_ge("mux_min_mib_s", m.mux_min_mib_s, b.mux_min_mib_s, &fails)
	if mode_live {
		check_le("live_vram_bytes", m.live_vram_bytes, b.live_vram_bytes, &fails)
	}
	fmt.printfln("gate %s in %.2f ms", fails == 0 ? "PASSED" : "FAILED", time.duration_milliseconds(time.since(t_start)))
	os.exit(fails == 0 ? 0 : 1)
}
