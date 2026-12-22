package specula

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

Config :: struct {
	output:       string,
	file:         string,
	qp:           i32,
	idr_interval: u32,
	duration_sec: f64,
	max_fps:      u32,
	cursor:       bool,
	stats:        bool,
}

@(private = "file")
default_filename :: proc() -> string {
	now := time.now()
	y, mo, d := time.date(now)
	h, mi, s := time.clock_from_time(now)
	return fmt.aprintf("specula_%04d%02d%02d_%02d%02d%02d.mp4", y, int(mo), d, h, mi, s)
}

@(private = "file")
resolve_out_path :: proc(arg: string) -> string {
	if len(arg) == 0 {
		return default_filename()
	}
	// If arg ends with '/' or '\' or is an existing directory, place a timestamped file inside it
	if arg[len(arg)-1] == '/' || arg[len(arg)-1] == '\\' || os.is_dir(arg) {
		trimmed := strings.trim_right(arg, "/\\")
		fname := default_filename()
		defer delete(fname)
		sep := ODIN_OS == .Windows ? "\\" : "/"
		if len(trimmed) == 0 {
			return strings.concatenate({sep, fname})
		}
		return strings.concatenate({trimmed, sep, fname})
	}
	// Otherwise treat arg as an explicit file path (append .mp4 if no extension)
	if !strings.has_suffix(arg, ".mp4") && !strings.has_suffix(arg, ".MP4") {
		return strings.concatenate({arg, ".mp4"})
	}
	return strings.clone(arg)
}

main :: proc() {
	cfg := Config {
		qp           = 16,
		idr_interval = 120,
		stats        = true,
	}

	raw_out := ""
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		has_next := i + 1 < len(args)
		switch a {
		case "-h", "--help":
			fmt.println("usage: specula [options] [out.mp4|dir/]")
			fmt.println("  -o, --output <path>     output file or directory (default: specula_YYYYMMDD_HHMMSS.mp4)")
			when ODIN_OS == .Windows {
				fmt.println("  -m, --monitor <idx>     target monitor index (default: 0)")
			} else {
				fmt.println("  -m, --monitor <name>    target output name (e.g. HDMI-A-1, DP-1)")
			}
			fmt.println("      --qp <1..51>        H.264 constant QP (default: 16)")
			fmt.println("      --duration <sec>    stop automatically after <sec> seconds")
			fmt.println("      --fps <n>           cap recording framerate")
			when ODIN_OS == .Linux {
				fmt.println("      --cursor            paint cursor (uses Wayland capture)")
			}
			fmt.println("  -h, --help              show this help")
			return
		case "-o", "--output":
			if has_next { i += 1; raw_out = args[i] }
		case "-m", "--monitor":
			if has_next { i += 1; cfg.output = args[i] }
		case "--qp":
			if !has_next do continue
			i += 1
			if v, ok := strconv.parse_int(args[i]); ok do cfg.qp = i32(clamp(v, 1, 51))
		case "--duration":
			if !has_next do continue
			i += 1
			if v, ok := strconv.parse_f64(args[i]); ok && v > 0 do cfg.duration_sec = v
		case "--fps":
			if !has_next do continue
			i += 1
			if v, ok := strconv.parse_int(args[i]); ok && v > 0 do cfg.max_fps = u32(v)
		case "--cursor":
			cfg.cursor = true
		case:
			if len(a) > 0 && a[0] != '-' do raw_out = a
		}
	}

	cfg.file = resolve_out_path(raw_out)
	defer delete(cfg.file)

	if !run_capture_loop(&cfg) {
		os.exit(1)
	}
}
