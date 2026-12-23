package gate

import "core:bytes"
import "core:encoding/endian"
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

u16_le :: proc(b: []u8, o: int) -> u16 { v, _ := endian.get_u16(b[o:], .Little); return v }
u32_le :: proc(b: []u8, o: int) -> u32 { v, _ := endian.get_u32(b[o:], .Little); return v }
u64_le :: proc(b: []u8, o: int) -> u64 { v, _ := endian.get_u64(b[o:], .Little); return v }
u32_be :: proc(b: []u8, o: int) -> u32 { v, _ := endian.get_u32(b[o:], .Big); return v }

cstr_at :: proc(b: []u8, o: int) -> string {
	if o < 0 || o >= len(b) do return ""
	end := o
	for end < len(b) && b[end] != 0 do end += 1
	return string(b[o:end])
}

inspect_elf64 :: proc(path: string, m: ^Budgets) -> bool {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil || len(data) < 64 || string(data[:5]) != "\x7fELF\x02" {
		fmt.eprintfln("FAIL [elf]: invalid ELF64 %s", path)
		return false
	}
	defer delete(data)
	m.linux_file_bytes = u64(len(data))
	shoff, shent, shnum, shstr := int(u64_le(data, 40)), int(u16_le(data, 58)), int(u16_le(data, 60)), int(u16_le(data, 62))
	if shent < 64 || shstr >= shnum || shoff + shnum * shent > len(data) do return false
	s_hdr := shoff + shstr * shent
	s_off, s_sz := int(u64_le(data, s_hdr + 24)), int(u64_le(data, s_hdr + 32))
	if s_off + s_sz > len(data) do return false

	for i in 0..<shnum {
		h := shoff + i * shent
		name := cstr_at(data[s_off : s_off + s_sz], int(u32_le(data, h)))
		sz := u64_le(data, h + 32)
		if name == ".text" do m.linux_text_bytes = sz
		if name == ".eh_frame" do m.linux_eh_frame_bytes = sz
		if u32_le(data, h + 4) != 6 do continue // SHT_DYNAMIC
		off := int(u64_le(data, h + 24))
		for d := off; d + 16 <= off + int(sz) && d + 16 <= len(data); d += 16 {
			tag := u64_le(data, d)
			if tag == 0 do break
			if tag == 1 do m.linux_dt_needed += 1 // DT_NEEDED
		}
	}
	return true
}

inspect_pe32p :: proc(path: string, m: ^Budgets) -> bool {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil || len(data) < 0x100 || data[0] != 'M' || data[1] != 'Z' {
		fmt.eprintfln("FAIL [pe]: invalid PE32+ %s", path)
		return false
	}
	defer delete(data)
	m.win_file_bytes = u64(len(data))
	pe := int(u32_le(data, 0x3c))
	if pe + 24 > len(data) || string(data[pe : pe + 4]) != "PE\x00\x00" do return false
	nsec, opt_sz, opt := int(u16_le(data, pe + 6)), int(u16_le(data, pe + 20)), pe + 24
	sec_base := opt + opt_sz
	if opt_sz < 128 || sec_base + nsec * 40 > len(data) || u16_le(data, opt) != 0x020b do return false

	imp_rva := u32_le(data, opt + 120)
	imp_off := -1
	for i in 0..<nsec {
		s := sec_base + i * 40
		va, vsz, rsz, raw := u32_le(data, s + 12), u32_le(data, s + 8), u32_le(data, s + 16), u32_le(data, s + 20)
		if cstr_at(data[s : s + 8], 0) == ".text" do m.win_text_bytes = u64(vsz)
		if imp_rva != 0 && imp_rva >= va && imp_rva < va + max(vsz, rsz) {
			imp_off = int(raw + (imp_rva - va))
		}
	}
	for p := imp_off; p >= 0 && p + 20 <= len(data); p += 20 {
		if u32_le(data, p + 12) == 0 && u32_le(data, p + 16) == 0 do break
		m.win_import_dlls += 1
	}
	return true
}

measure_control_nesting :: proc(src: string) -> u64 {
	stack: [128]bool
	sp, cur, best := 0, 0, 0
	ctrl_kw := [?]string{"if ", "if(", "else ", "else{", "for ", "for{", "switch ", "switch{", "} else"}
	lines := strings.split_lines(src)
	defer delete(lines)
	for raw in lines {
		line := strings.trim_space(raw)
		if len(line) == 0 || strings.has_prefix(line, "//") do continue
		is_ctrl := false
		for k in ctrl_kw do if strings.has_prefix(line, k) do is_ctrl = true
		in_s, in_c, esc := false, false, false
		for i in 0..<len(line) {
			ch := line[i]
			if !in_s && !in_c && ch == '/' && i + 1 < len(line) && line[i + 1] == '/' do break
			if esc { esc = false; continue }
			if ch == '\\' && (in_s || in_c) { esc = true; continue }
			if ch == '"' && !in_c { in_s = !in_s; continue }
			if ch == '\'' && !in_s { in_c = !in_c; continue }
			if in_s || in_c do continue
			if ch == '{' && sp < len(stack) {
				b := is_ctrl && i == len(line) - 1
				stack[sp] = b; sp += 1
				if b { cur += 1; best = max(best, cur) }
			} else if ch == '}' && sp > 0 {
				sp -= 1
				if stack[sp] do cur -= 1
			}
		}
	}
	return u64(best)
}

check_static_firewall :: proc(m: ^Budgets) -> bool {
	bad_exts := [?]string{".c", ".cpp", ".cc", ".h", ".hpp", ".py", ".rs", ".js", ".ts"}
	for dir in ([?]string{"src", "mp4", "shaders"}) {
		entries, err := os.read_all_directory_by_path(dir, context.allocator)
		if err != nil do return false
		defer os.file_info_slice_delete(entries, context.allocator)
		for fi in entries {
			if fi.type == .Directory do continue
			ext := filepath.ext(fi.name)
			if fi.name == "Makefile" || fi.name == "CMakeLists.txt" do return false
			for b in bad_exts do if ext == b { fmt.eprintfln("FAIL [static]: %s/%s", dir, fi.name); return false }
			if ext != ".odin" && ext != ".comp" do continue
			data, rerr := os.read_entire_file_from_path(fmt.tprintf("%s/%s", dir, fi.name), context.allocator)
			if rerr != nil do return false
			text := string(data)
			m.src_loc += u64(strings.count(text, "\n") + (len(text) > 0 && text[len(text) - 1] != '\n' ? 1 : 0))
			if ext == ".odin" do m.max_control_nesting = max(m.max_control_nesting, measure_control_nesting(text))
			delete(data)
		}
	}
	spv, serr := os.read_entire_file_from_path("shaders/bgra_to_nv12.spv", context.allocator)
	if serr != nil || len(spv) < 20 || len(spv) % 4 != 0 || u32_le(spv, 0) != 0x07230203 {
		fmt.eprintln("FAIL [shader]: invalid bgra_to_nv12.spv")
		return false
	}
	delete(spv)
	sc, ec := os.stat("shaders/bgra_to_nv12.comp", context.allocator)
	ss, es := os.stat("shaders/bgra_to_nv12.spv", context.allocator)
	if ec != nil || es != nil do return false
	defer { os.file_info_delete(sc, context.allocator); os.file_info_delete(ss, context.allocator) }
	if time.diff(sc.modification_time, ss.modification_time) < 0 {
		fmt.eprintln("FAIL [shader]: bgra_to_nv12.spv older than .comp")
		return false
	}
	return true
}

test_and_bench_mp4 :: proc(m: ^Budgets) -> bool {
	sps_pps := [?]u8{
		0, 0, 0, 1, 0x67, 0x64, 0x00, 0x2a, 0xac, 0xd9, 0x40, 0x78, 0x02, 0x27, 0xe5, 0xc0, 0x44, 0, 0, 3, 0, 4, 0, 0, 3, 0, 0xf0, 0x3c, 0x60, 0xc6, 0x58,
		0, 0, 0, 1, 0x68, 0xeb, 0xe3, 0xcb, 0x22, 0xc0,
	}
	idr := [?]u8{0, 0, 0, 1, 0x65, 0x88, 0x84, 0x21, 0xa0, 0x11, 0x22, 0x33, 0x44, 0x55}
	pf  := [?]u8{0, 0, 0, 1, 0x41, 0x9a, 0x22, 0x10, 0x01, 0x02, 0x03, 0x04}

	tmp := "/tmp/specula_gate_test.mp4"
	defer os.remove(tmp)
	w: mp4.Writer
	if !mp4.open(&w, tmp, 1920, 1080) do return false
	mp4.set_sps_pps_from_annexb(&w, sps_pps[:])
	for i in 0..<120 {
		is_idr := i == 0 || i == 60
		if !mp4.write_frame_annexb(&w, is_idr ? idr[:] : pf[:], i64(i) * 16_666_667, is_idr) { mp4.close(&w); return false }
	}
	if !mp4.close(&w) do return false

	data, rerr := os.read_entire_file_from_path(tmp, context.allocator)
	if rerr != nil || i64(len(data)) != w.file_pos || w.total_bytes == 0 do return false
	defer delete(data)

	off, idx, moofs, mdats := 0, 0, 0, 0
	has_avcc, has_709 := false, false
	sig_709 := [?]u8{'n', 'c', 'l', 'x', 0, 1, 0, 1, 0, 1}
	for off + 8 <= len(data) {
		sz := int(u32_be(data, off))
		tag := string(data[off + 4 : off + 8])
		if sz < 8 || off + sz > len(data) do return false
		if idx == 0 && tag != "ftyp" do return false
		if idx == 1 {
			if tag != "moov" do return false
			moov := data[off : off + sz]
			has_avcc = bytes.index(moov, []u8{'a', 'v', 'c', 'C'}) >= 0
			has_709 = bytes.index(moov, sig_709[:]) >= 0
		}
		if tag == "moof" do moofs += 1
		if tag == "mdat" do mdats += 1
		off += sz; idx += 1
	}
	if off != len(data) || !has_avcc || !has_709 || moofs != 2 || mdats != 2 {
		fmt.eprintfln("FAIL [mp4]: structure off=%d/%d avcC=%v bt709=%v moof=%d mdat=%d", off, len(data), has_avcc, has_709, moofs, mdats)
		return false
	}

	bench := os.exists("/dev/shm") ? "/dev/shm/specula_gate_bench.mp4" : "/tmp/specula_gate_bench.mp4"
	defer os.remove(bench)
	f64 := make([]u8, 65536)
	defer delete(f64)
	for n in 0..<4 { f64[n * 16384 + 3] = 1; f64[n * 16384 + 4] = n == 0 ? 0x65 : 0x41 }

	bw: mp4.Writer
	if !mp4.open(&bw, bench, 1920, 1080) do return false
	mp4.set_sps_pps_from_annexb(&bw, sps_pps[:])
	mp4.write_frame_annexb(&bw, f64, 0, true)
	N :: 60
	t0 := time.now()
	for i in 0..<N do mp4.write_frame_annexb(&bw, f64, i64(i + 1) * 16_666_667, false)
	mp4.close(&bw)
	us := u64(max(time.duration_microseconds(time.since(t0)), 1))
	m.mux_64k_us = max(us / N, 1)
	m.mux_min_mib_s = (u64(N) * 62_500) / us
	return true
}

run_live_probe :: proc(m: ^Budgets) -> bool {
	p := "/tmp/specula_gate_live.mp4"
	defer os.remove(p)
	st, _, stderr, err := os.process_exec({command = {"./specula", "--duration", "2", "--stats", p}}, context.allocator)
	if err != nil || !st.exited || st.exit_code != 0 do return false
	defer delete(stderr)
	parse_field := proc(s, key: string) -> u64 {
		idx := strings.index(s, key)
		if idx < 0 do return 0
		rest := s[idx + len(key):]
		sp := strings.index_byte(rest, ' ')
		v, _ := strconv.parse_u64(sp > 0 ? rest[:sp] : rest)
		return v
	}
	out := string(stderr)
	m.live_vram_bytes = parse_field(out, "VkHeap0(VRAM)=")
	return parse_field(out, "frames=") > 0 && m.live_vram_bytes > 0
}

compare_budgets :: proc(a, b: Budgets, include_live: bool) -> bool {
	Row :: struct { name: string, val, lim: u64, floor: bool }
	rows := [?]Row{
		{"linux_file_bytes", a.linux_file_bytes, b.linux_file_bytes, false},
		{"linux_text_bytes", a.linux_text_bytes, b.linux_text_bytes, false},
		{"linux_eh_frame_bytes", a.linux_eh_frame_bytes, b.linux_eh_frame_bytes, false},
		{"linux_dt_needed", a.linux_dt_needed, b.linux_dt_needed, false},
		{"win_file_bytes", a.win_file_bytes, b.win_file_bytes, false},
		{"win_text_bytes", a.win_text_bytes, b.win_text_bytes, false},
		{"win_import_dlls", a.win_import_dlls, b.win_import_dlls, false},
		{"src_loc", a.src_loc, b.src_loc, false},
		{"max_control_nesting", a.max_control_nesting, b.max_control_nesting, false},
		{"mux_64k_us", a.mux_64k_us, b.mux_64k_us, false},
		{"mux_min_mib_s", a.mux_min_mib_s, b.mux_min_mib_s, true},
		{"live_vram_bytes", a.live_vram_bytes, b.live_vram_bytes, false},
	}
	fails := 0
	for r, i in rows {
		if i == len(rows) - 1 && !include_live do continue
		ok := r.floor ? r.val >= r.lim : r.val <= r.lim
		fmt.printfln("  [%s] %-22s %10d %s %10d  (%s)", ok ? "PASS" : "FAIL", r.name, r.val, r.floor ? ">=" : "<=", r.lim, r.floor ? "floor" : "ceiling")
		if !ok do fails += 1
	}
	return fails == 0
}

load_budgets :: proc(path: string) -> (b: Budgets, ok: bool) {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil do return
	defer delete(data)
	s := string(data)
	get :: proc(src, key: string) -> (u64, bool) {
		needle := fmt.tprintf("\"%s\":", key)
		idx := strings.index(src, needle)
		if idx < 0 do return 0, false
		rest := strings.trim_left_space(src[idx + len(needle):])
		end := 0
		for end < len(rest) && rest[end] >= '0' && rest[end] <= '9' do end += 1
		if end == 0 do return 0, false
		return strconv.parse_u64(rest[:end])
	}
	ok = true
	rd := proc(src, k: string, dst: ^u64, all_ok: ^bool) {
		v, vok := get(src, k)
		if !vok do all_ok^ = false
		dst^ = v
	}
	rd(s, "linux_file_bytes", &b.linux_file_bytes, &ok)
	rd(s, "linux_text_bytes", &b.linux_text_bytes, &ok)
	rd(s, "linux_eh_frame_bytes", &b.linux_eh_frame_bytes, &ok)
	rd(s, "linux_dt_needed", &b.linux_dt_needed, &ok)
	rd(s, "win_file_bytes", &b.win_file_bytes, &ok)
	rd(s, "win_text_bytes", &b.win_text_bytes, &ok)
	rd(s, "win_import_dlls", &b.win_import_dlls, &ok)
	rd(s, "src_loc", &b.src_loc, &ok)
	rd(s, "max_control_nesting", &b.max_control_nesting, &ok)
	rd(s, "mux_64k_us", &b.mux_64k_us, &ok)
	rd(s, "mux_min_mib_s", &b.mux_min_mib_s, &ok)
	rd(s, "live_vram_bytes", &b.live_vram_bytes, &ok)
	return
}

format_budgets :: proc(b: Budgets) -> string {
	return fmt.tprintf(
		"{{\n" +
		"\t\"linux_file_bytes\": %d,\n" +
		"\t\"linux_text_bytes\": %d,\n" +
		"\t\"linux_eh_frame_bytes\": %d,\n" +
		"\t\"linux_dt_needed\": %d,\n" +
		"\t\"win_file_bytes\": %d,\n" +
		"\t\"win_text_bytes\": %d,\n" +
		"\t\"win_import_dlls\": %d,\n" +
		"\t\"src_loc\": %d,\n" +
		"\t\"max_control_nesting\": %d,\n" +
		"\t\"mux_64k_us\": %d,\n" +
		"\t\"mux_min_mib_s\": %d,\n" +
		"\t\"live_vram_bytes\": %d\n" +
		"}}\n",
		b.linux_file_bytes, b.linux_text_bytes, b.linux_eh_frame_bytes, b.linux_dt_needed,
		b.win_file_bytes, b.win_text_bytes, b.win_import_dlls, b.src_loc,
		b.max_control_nesting, b.mux_64k_us, b.mux_min_mib_s, b.live_vram_bytes,
	)
}

main :: proc() {
	t0 := time.now()
	mode_dump, mode_ratchet, mode_live := false, false, false
	mono_base := ""
	for i := 1; i < len(os.args); i += 1 {
		switch os.args[i] {
		case "--ci":
		case "--dump":    mode_dump = true
		case "--ratchet": mode_ratchet = true
		case "--live":    mode_live = true
		case "--check-monotone":
			if i + 1 < len(os.args) { i += 1; mono_base = os.args[i] }
		case:
			fmt.eprintln("usage: specula-gate [--ci|--live|--dump|--ratchet|--check-monotone BASE_JSON]")
			os.exit(2)
		}
	}
	if len(mono_base) > 0 {
		base, bok := load_budgets(mono_base)
		cur, cok := load_budgets("budgets.json")
		os.exit(bok && cok && compare_budgets(cur, base, true) ? 0 : 1)
	}

	m: Budgets
	if !inspect_elf64("specula", &m) || !inspect_pe32p("specula.exe", &m) || !check_static_firewall(&m) || !test_and_bench_mp4(&m) do os.exit(1)
	if mode_live && !run_live_probe(&m) do os.exit(1)

	if mode_dump {
		fmt.print(format_budgets(m))
		return
	}
	if mode_ratchet {
		pad := proc(v: u64) -> u64 { return (v * 105 + 99) / 100 }
		b := Budgets {
			linux_file_bytes = pad(m.linux_file_bytes), linux_text_bytes = pad(m.linux_text_bytes),
			linux_eh_frame_bytes = pad(m.linux_eh_frame_bytes), linux_dt_needed = m.linux_dt_needed,
			win_file_bytes = pad(m.win_file_bytes), win_text_bytes = pad(m.win_text_bytes),
			win_import_dlls = m.win_import_dlls, src_loc = pad(m.src_loc),
			max_control_nesting = m.max_control_nesting, mux_64k_us = max(m.mux_64k_us * 3, 250),
			mux_min_mib_s = max(m.mux_min_mib_s / 3, 200), live_vram_bytes = mode_live ? pad(m.live_vram_bytes) : 40 * 1024 * 1024,
		}
		if prev, pok := load_budgets("budgets.json"); pok {
			b.linux_file_bytes = min(b.linux_file_bytes, prev.linux_file_bytes)
			b.linux_text_bytes = min(b.linux_text_bytes, prev.linux_text_bytes)
			b.linux_eh_frame_bytes = min(b.linux_eh_frame_bytes, prev.linux_eh_frame_bytes)
			b.linux_dt_needed = min(b.linux_dt_needed, prev.linux_dt_needed)
			b.win_file_bytes = min(b.win_file_bytes, prev.win_file_bytes)
			b.win_text_bytes = min(b.win_text_bytes, prev.win_text_bytes)
			b.win_import_dlls = min(b.win_import_dlls, prev.win_import_dlls)
			b.src_loc = min(b.src_loc, prev.src_loc)
			b.max_control_nesting = min(b.max_control_nesting, prev.max_control_nesting)
			b.mux_64k_us = min(b.mux_64k_us, prev.mux_64k_us)
			b.mux_min_mib_s = max(b.mux_min_mib_s, prev.mux_min_mib_s)
			b.live_vram_bytes = min(b.live_vram_bytes, prev.live_vram_bytes)
		}
		out := format_budgets(b)
		if os.write_entire_file_from_bytes("budgets.json", transmute([]u8)out) != nil do os.exit(1)
		fmt.printfln("Wrote budgets.json in %.2f ms", time.duration_milliseconds(time.since(t0)))
		return
	}

	b, bok := load_budgets("budgets.json")
	if !bok do os.exit(1)
	fmt.println("specula slop-prevention gate:")
	ok := compare_budgets(m, b, mode_live)
	fmt.printfln("gate %s in %.2f ms", ok ? "PASSED" : "FAILED", time.duration_milliseconds(time.since(t0)))
	os.exit(ok ? 0 : 1)
}
