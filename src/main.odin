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
		if a == "-h" || a == "--help" {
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
		} else if a == "-o" || a == "--output" {
			if i + 1 < len(args) {
				i += 1
				raw_out = args[i]
			}
		} else if a == "-m" || a == "--monitor" {
			if i + 1 < len(args) {
				i += 1
				cfg.output = args[i]
			}
		} else if a == "--qp" {
			if i + 1 < len(args) {
				i += 1
				if v, ok := strconv.parse_int(args[i]); ok {
					cfg.qp = i32(clamp(v, 1, 51))
				}
			}
		} else if a == "--duration" {
			if i + 1 < len(args) {
				i += 1
				if v, ok := strconv.parse_f64(args[i]); ok && v > 0 {
					cfg.duration_sec = v
				}
			}
		} else if a == "--fps" {
			if i + 1 < len(args) {
				i += 1
				if v, ok := strconv.parse_int(args[i]); ok && v > 0 {
					cfg.max_fps = u32(v)
				}
			}
		} else if a == "--cursor" {
			cfg.cursor = true
		} else if len(a) > 0 && a[0] != '-' {
			raw_out = a
		}
	}

	cfg.file = resolve_out_path(raw_out)
	defer delete(cfg.file)

	if !run_capture_loop(&cfg) {
		os.exit(1)
	}
}
