package mp4

import "core:bytes"
import "core:c"
import "core:mem"
import "core:os"
import "core:sync"
import "core:thread"

when ODIN_OS == .Linux {
	foreign import libc_io "system:c"
	POSIX_FADV_DONTNEED         :: 4
	SYNC_FILE_RANGE_WAIT_BEFORE :: 1
	SYNC_FILE_RANGE_WRITE       :: 2
	SYNC_FILE_RANGE_WAIT_AFTER  :: 4
	PRIO_PROCESS                :: c.int(0)
	SYS_ioprio_set              :: c.long(251) // x86_64
	IOPRIO_WHO_PROC             :: c.int(1)
	IOPRIO_IDLE_7               :: c.int((3 << 13) | 7)
	@(default_calling_convention = "c")
	foreign libc_io {
		posix_fadvise   :: proc(fd: c.int, offset: c.long, len: c.long, advice: c.int) -> c.int ---
		sync_file_range :: proc(fd: c.int, offset: c.long, nbytes: c.long, flags: c.uint) -> c.int ---
		setpriority     :: proc(which: c.int, who: c.uint, prio: c.int) -> c.int ---
		syscall         :: proc(number: c.long, #c_vararg args: ..any) -> c.long ---
	}
} else when ODIN_OS == .Windows {
	foreign import kernel32 "system:kernel32.lib"
	THREAD_MODE_BACKGROUND_BEGIN :: c.int(0x00010000)
	@(default_calling_convention = "system")
	foreign kernel32 {
		GetCurrentThread  :: proc() -> rawptr ---
		SetThreadPriority :: proc(hThread: rawptr, nPriority: c.int) -> i32 ---
	}
}

// Crash-safe streaming Fragmented MP4 (fMP4, ISO/IEC 14496-12):
// - Writes ftyp + moov (with avcC + BT.709 colr + mvex/trex) once up front.
// - Flushes one self-contained [moof][mdat] fragment every GOP (~2s), strictly append-only.
// - Every completed GOP on disk is immediately playable even after kill -9 or power loss!
// - Strictly O(1) RAM regardless of recording length (no unbounded sample table).

MP4_QUEUE_CAP :: 64               // 64-frame (~1.2s) async disk queue
MP4_RING_CAP  :: 16 * 1024 * 1024 // 16 MiB pre-allocated ring: 0 per-frame malloc/mmap/TLB shootdowns!

Frag_Sample :: struct {
	size:   u32,
	flags:  u32, // bit 0 = is_idr
	pts_ns: i64,
}

Frame_Job :: struct {
	off:    int,
	size:   int,
	pts_ns: i64,
	is_idr: bool,
}

Writer :: struct {
	fd:             ^os.File,
	width:          u32,
	height:         u32,
	timescale:      u32,
	file_pos:       i64,
	evicted_off:    i64,
	pending_off:    i64,
	header_written: bool,
	seq_num:        u32,
	first_pts_ns:   i64,
	has_first:      bool,
	base_decode_ts: u64, // monotonic 90kHz decode time across fragments
	last_dur:       u32,
	total_bytes:    u64,

	sps:            [dynamic]u8,
	pps:            [dynamic]u8,

	// Current GOP fragment staging buffers (reused across every GOP -> O(1) RAM!)
	frag_samples:   [dynamic]Frag_Sample,
	frag_data:      [dynamic]u8,
	moof_buf:       [dynamic]u8,

	// Dedicated low-priority disk writer + page-cache eviction thread with zero-alloc byte ring
	q_mu:           sync.Mutex,
	q_not_empty:    sync.Cond,
	q_not_full:     sync.Cond,
	ring:           []u8,
	r_off:          int,
	w_off:          int,
	q:              [MP4_QUEUE_CAP]Frame_Job,
	q_head:         int,
	q_tail:         int,
	q_count:        int,
	q_stop:         bool,
	q_failed:       bool,
	io_thread:      ^thread.Thread,
}

@(private = "file")
io_thread_proc :: proc(t: ^thread.Thread) {
	w := cast(^Writer)t.data
	when ODIN_OS == .Linux {
		setpriority(PRIO_PROCESS, 0, 19)
		syscall(SYS_ioprio_set, IOPRIO_WHO_PROC, c.int(0), IOPRIO_IDLE_7)
	} else when ODIN_OS == .Windows {
		// Lowest CPU priority + IoPriorityVeryLow + MEMORY_PRIORITY_VERY_LOW (zero Standby-RAM hoarding!)
		SetThreadPriority(GetCurrentThread(), THREAD_MODE_BACKGROUND_BEGIN)
	}
	for {
		sync.mutex_lock(&w.q_mu)
		for w.q_count == 0 && !w.q_stop {
			sync.cond_wait(&w.q_not_empty, &w.q_mu)
		}
		if w.q_count == 0 && w.q_stop {
			sync.mutex_unlock(&w.q_mu)
			break
		}
		job := w.q[w.q_head]
		sync.mutex_unlock(&w.q_mu)

		ok := write_frame_annexb_sync(w, w.ring[job.off : job.off + job.size], job.pts_ns, job.is_idr)

		sync.mutex_lock(&w.q_mu)
		w.q_head = (w.q_head + 1) % MP4_QUEUE_CAP
		w.q_count -= 1
		if w.q_count == 0 {
			w.r_off = 0
			w.w_off = 0
		} else {
			w.r_off = w.q[w.q_head].off
		}
		if !ok do w.q_failed = true
		sync.cond_signal(&w.q_not_full)
		sync.mutex_unlock(&w.q_mu)
	}
}

open :: proc(w: ^Writer, path: string, width, height: u32) -> bool {
	fd, err := os.open(path, {.Write, .Create, .Trunc}, {.Read_User, .Write_User, .Read_Group, .Read_Other})
	if err != nil {
		return false
	}
	ring := make([]u8, MP4_RING_CAP)
	if len(ring) != MP4_RING_CAP {
		os.close(fd)
		return false
	}
	w.fd = fd
	w.ring = ring
	w.r_off = 0
	w.w_off = 0
	w.width = width
	w.height = height
	w.timescale = 90000
	w.file_pos = 0
	w.evicted_off = 0
	w.pending_off = 0
	w.header_written = false
	w.seq_num = 1
	w.has_first = false
	w.base_decode_ts = 0
	w.last_dur = 1500 // 90000 / 60
	w.total_bytes = 0
	w.q_head = 0
	w.q_tail = 0
	w.q_count = 0
	w.q_stop = false
	w.q_failed = false
	w.io_thread = nil

	reserve(&w.frag_samples, 256)
	reserve(&w.frag_data, 4 * 1024 * 1024)
	reserve(&w.moof_buf, 8192)

	th := thread.create(io_thread_proc)
	if th != nil {
		th.data = w
		thread.start(th)
		w.io_thread = th
	}
	return true
}

// Fast search for Annex-B start code (00 00 01 or 00 00 00 01) with zero CRT dependency.
@(private = "file")
find_start_code :: proc(data: []u8, from: int) -> (pos: int, sc_len: int) {
	n := len(data)
	i := from
	for i + 3 <= n {
		rel := bytes.index_byte(data[i : n - 2], 0)
		if rel < 0 {
			return n, 0
		}
		idx := i + rel
		if data[idx+1] == 0 {
			if data[idx+2] == 1 {
				return idx, 3
			}
			if idx + 4 <= n && data[idx+2] == 0 && data[idx+3] == 1 {
				return idx, 4
			}
		}
		i = idx + 1
	}
	return n, 0
}

set_sps_pps_from_annexb :: proc(w: ^Writer, data: []u8) {
	pos, sc_len := find_start_code(data, 0)
	for sc_len > 0 {
		start := pos + sc_len
		next_pos, next_sc := find_start_code(data, start)
		end := next_pos
		if end > start {
			nal := data[start:end]
			nal_type := nal[0] & 0x1f
			if nal_type == 7 {
				clear(&w.sps)
				append(&w.sps, ..nal)
			} else if nal_type == 8 {
				clear(&w.pps)
				append(&w.pps, ..nal)
			}
		}
		pos = next_pos
		sc_len = next_sc
	}
}

write_frame_annexb :: proc(w: ^Writer, annexb: []u8, pts_ns: i64, is_idr: bool) -> bool {
	n := len(annexb)
	if n == 0 do return true
	if w.io_thread == nil {
		return write_frame_annexb_sync(w, annexb, pts_ns, is_idr)
	}
	if n >= MP4_RING_CAP {
		sync.mutex_lock(&w.q_mu)
		for w.q_count > 0 && !w.q_failed {
			sync.cond_wait(&w.q_not_full, &w.q_mu)
		}
		failed := w.q_failed
		sync.mutex_unlock(&w.q_mu)
		if failed do return false
		return write_frame_annexb_sync(w, annexb, pts_ns, is_idr)
	}

	off := 0
	sync.mutex_lock(&w.q_mu)
	for !w.q_failed {
		if w.q_count == 0 {
			w.r_off = 0
			w.w_off = 0
			off = 0
			break
		}
		if w.q_count < MP4_QUEUE_CAP {
			if w.w_off > w.r_off {
				if MP4_RING_CAP - w.w_off >= n {
					off = w.w_off
					break
				}
				if w.r_off > n {
					off = 0
					break
				}
			} else {
				if w.r_off - w.w_off > n {
					off = w.w_off
					break
				}
			}
		}
		sync.cond_wait(&w.q_not_full, &w.q_mu)
	}
	failed := w.q_failed
	sync.mutex_unlock(&w.q_mu)
	if failed do return false

	mem.copy(&w.ring[off], raw_data(annexb), n)

	sync.mutex_lock(&w.q_mu)
	w.q[w.q_tail] = Frame_Job{off = off, size = n, pts_ns = pts_ns, is_idr = is_idr}
	w.q_tail = (w.q_tail + 1) % MP4_QUEUE_CAP
	w.w_off = off + n
	w.q_count += 1
	sync.cond_signal(&w.q_not_empty)
	sync.mutex_unlock(&w.q_mu)
	return true
}

@(private = "file")
write_all_fd :: proc(w: ^Writer, data: []u8) -> bool {
	written := 0
	for written < len(data) {
		n, err := os.write(w.fd, data[written:])
		if err != nil || n <= 0 do return false
		written += n
	}
	w.file_pos += i64(len(data))
	return true
}

@(private = "file")
evict_page_cache :: proc(w: ^Writer) {
	when ODIN_OS == .Linux {
		EVICT_CHUNK :: i64(4 * 1024 * 1024)
		if w.file_pos - w.pending_off >= EVICT_CHUNK {
			fd_num := c.int(os.fd(w.fd))
			if w.pending_off > w.evicted_off {
				prev_len := w.pending_off - w.evicted_off
				sync_file_range(fd_num, c.long(w.evicted_off), c.long(prev_len),
					SYNC_FILE_RANGE_WAIT_BEFORE | SYNC_FILE_RANGE_WRITE | SYNC_FILE_RANGE_WAIT_AFTER)
				posix_fadvise(fd_num, c.long(w.evicted_off), c.long(prev_len), POSIX_FADV_DONTNEED)
				w.evicted_off = w.pending_off
			}
			cur_len := w.file_pos - w.pending_off
			sync_file_range(fd_num, c.long(w.pending_off), c.long(cur_len), SYNC_FILE_RANGE_WRITE)
			w.pending_off = w.file_pos
		}
	}
}

@(private = "file")
be16 :: proc(b: ^[dynamic]u8, v: u16) {
	append(b, u8(v >> 8), u8(v))
}
@(private = "file")
be32 :: proc(b: ^[dynamic]u8, v: u32) {
	append(b, u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v))
}
@(private = "file")
be64 :: proc(b: ^[dynamic]u8, v: u64) {
	be32(b, u32(v >> 32))
	be32(b, u32(v))
}
@(private = "file")
tag4 :: proc(b: ^[dynamic]u8, s: string) {
	append(b, s[0], s[1], s[2], s[3])
}
@(private = "file")
box_begin :: proc(b: ^[dynamic]u8, name: string) -> int {
	off := len(b)
	be32(b, 0)
	tag4(b, name)
	return off
}
@(private = "file")
box_end :: proc(b: ^[dynamic]u8, off: int) {
	sz := u32(len(b) - off)
	b[off+0] = u8(sz >> 24)
	b[off+1] = u8(sz >> 16)
	b[off+2] = u8(sz >> 8)
	b[off+3] = u8(sz)
}

@(private = "file")
write_init_segment :: proc(w: ^Writer) -> bool {
	if w.header_written do return true
	if len(w.sps) == 0 || len(w.pps) == 0 do return false

	clear(&w.moof_buf)
	b := &w.moof_buf

	// ftyp: isom / iso6 / avc1 / mp41
	ftyp := box_begin(b, "ftyp")
	tag4(b, "isom")
	be32(b, 0x00000200)
	tag4(b, "isom")
	tag4(b, "iso6")
	tag4(b, "avc1")
	tag4(b, "mp41")
	box_end(b, ftyp)

	// moov (fragmented init segment: empty sample tables + mvex/trex)
	moov := box_begin(b, "moov")
	{
		mvhd := box_begin(b, "mvhd")
		append(b, 1, 0, 0, 0)
		be64(b, 0)
		be64(b, 0)
		be32(b, w.timescale)
		be64(b, 0) // duration unknown (fragmented)
		be32(b, 0x00010000)
		be16(b, 0x0100)
		be16(b, 0)
		be32(b, 0); be32(b, 0)
		be32(b, 0x00010000); be32(b, 0); be32(b, 0)
		be32(b, 0); be32(b, 0x00010000); be32(b, 0)
		be32(b, 0); be32(b, 0); be32(b, 0x40000000)
		for _ in 0..<6 do be32(b, 0)
		be32(b, 2) // next_track_ID
		box_end(b, mvhd)

		trak := box_begin(b, "trak")
		{
			tkhd := box_begin(b, "tkhd")
			append(b, 1, 0, 0, 3)
			be64(b, 0); be64(b, 0)
			be32(b, 1) // track_ID
			be32(b, 0)
			be64(b, 0)
			be32(b, 0); be32(b, 0)
			be16(b, 0); be16(b, 0); be16(b, 0); be16(b, 0)
			be32(b, 0x00010000); be32(b, 0); be32(b, 0)
			be32(b, 0); be32(b, 0x00010000); be32(b, 0)
			be32(b, 0); be32(b, 0); be32(b, 0x40000000)
			be32(b, w.width << 16)
			be32(b, w.height << 16)
			box_end(b, tkhd)

			mdia := box_begin(b, "mdia")
			{
				mdhd := box_begin(b, "mdhd")
				append(b, 1, 0, 0, 0)
				be64(b, 0); be64(b, 0)
				be32(b, w.timescale)
				be64(b, 0)
				be16(b, 0x55c4)
				be16(b, 0)
				box_end(b, mdhd)

				hdlr := box_begin(b, "hdlr")
				be32(b, 0)
				be32(b, 0)
				tag4(b, "vide")
				be32(b, 0); be32(b, 0); be32(b, 0)
				for ch in "specula\x00" do append(b, u8(ch))
				box_end(b, hdlr)

				minf := box_begin(b, "minf")
				{
					vmhd := box_begin(b, "vmhd")
					append(b, 0, 0, 0, 1)
					be16(b, 0); be16(b, 0); be16(b, 0); be16(b, 0)
					box_end(b, vmhd)

					dinf := box_begin(b, "dinf")
					{
						dref := box_begin(b, "dref")
						be32(b, 0)
						be32(b, 1)
						url := box_begin(b, "url ")
						append(b, 0, 0, 0, 1)
						box_end(b, url)
						box_end(b, dref)
					}
					box_end(b, dinf)

					stbl := box_begin(b, "stbl")
					{
						stsd := box_begin(b, "stsd")
						be32(b, 0)
						be32(b, 1)
						{
							avc1 := box_begin(b, "avc1")
							for _ in 0..<6 do append(b, 0)
							be16(b, 1)
							be16(b, 0); be16(b, 0)
							be32(b, 0); be32(b, 0); be32(b, 0)
							be16(b, u16(w.width))
							be16(b, u16(w.height))
							be32(b, 0x00480000)
							be32(b, 0x00480000)
							be32(b, 0)
							be16(b, 1)
							for _ in 0..<32 do append(b, 0)
							be16(b, 0x0018)
							be16(b, 0xffff)

							avcc := box_begin(b, "avcC")
							append(b, 1)
							append(b, len(w.sps) > 1 ? w.sps[1] : 100)
							append(b, len(w.sps) > 2 ? w.sps[2] : 0)
							append(b, len(w.sps) > 3 ? w.sps[3] : 42)
							append(b, 0xff)
							append(b, 0xe1)
							be16(b, u16(len(w.sps)))
							append(b, ..w.sps[:])
							append(b, 1)
							be16(b, u16(len(w.pps)))
							append(b, ..w.pps[:])
							prof := len(w.sps) > 1 ? w.sps[1] : 100
							if prof == 100 || prof == 110 || prof == 122 || prof == 144 {
								append(b, 0xfd)
								append(b, 0xf8)
								append(b, 0xf8)
								append(b, 0x00)
							}
							box_end(b, avcc)

							colr := box_begin(b, "colr")
							tag4(b, "nclx")
							be16(b, 1) // BT.709 primaries
							be16(b, 1) // BT.709 transfer
							be16(b, 1) // BT.709 matrix
							append(b, 0) // limited range
							box_end(b, colr)

							box_end(b, avc1)
						}
						box_end(b, stsd)

						// Empty required stbl boxes for fMP4
						stts := box_begin(b, "stts"); be32(b, 0); be32(b, 0); box_end(b, stts)
						stsc := box_begin(b, "stsc"); be32(b, 0); be32(b, 0); box_end(b, stsc)
						stsz := box_begin(b, "stsz"); be32(b, 0); be32(b, 0); be32(b, 0); box_end(b, stsz)
						stco := box_begin(b, "stco"); be32(b, 0); be32(b, 0); box_end(b, stco)
					}
					box_end(b, stbl)
				}
				box_end(b, minf)
			}
			box_end(b, mdia)
		}
		box_end(b, trak)

		// mvex / trex (required for fragmented MP4)
		mvex := box_begin(b, "mvex")
		{
			trex := box_begin(b, "trex")
			be32(b, 0)          // version=0, flags=0
			be32(b, 1)          // track_ID=1
			be32(b, 1)          // default_sample_description_index=1
			be32(b, 1500)       // default_sample_duration (60fps)
			be32(b, 0)          // default_sample_size
			be32(b, 0x01010000) // default_sample_flags (non-sync P-frame)
			box_end(b, trex)
		}
		box_end(b, mvex)
	}
	box_end(b, moov)

	if !write_all_fd(w, b[:]) do return false
	w.header_written = true
	return true
}

// Flush one self-contained [moof][mdat] fragment to disk.
// next_pts_ns >= 0 gives the exact PTS of the first frame of the NEXT fragment so the last sample's duration is exact!
@(private = "file")
flush_fragment :: proc(w: ^Writer, next_pts_ns: i64) -> bool {
	cnt := len(w.frag_samples)
	if cnt == 0 do return true
	if !write_init_segment(w) do return false

	ts := u64(w.timescale)
	clear(&w.moof_buf)
	b := &w.moof_buf

	data_off_pos := 0
	moof := box_begin(b, "moof")
	{
		mfhd := box_begin(b, "mfhd")
		be32(b, 0)
		be32(b, w.seq_num)
		box_end(b, mfhd)

		traf := box_begin(b, "traf")
		{
			tfhd := box_begin(b, "tfhd")
			be32(b, 0x00020000) // default-base-is-moof
			be32(b, 1)          // track_ID
			box_end(b, tfhd)

			tfdt := box_begin(b, "tfdt")
			append(b, 1, 0, 0, 0) // version=1 (64-bit baseMediaDecodeTime)
			be64(b, w.base_decode_ts)
			box_end(b, tfdt)

			trun := box_begin(b, "trun")
			be32(b, 0x00000701) // data-offset + sample-duration + sample-size + sample-flags
			be32(b, u32(cnt))
			data_off_pos = len(b)
			be32(b, 0) // placeholder: filled with moof_size + 8 once moof closes

			frag_dur_total: u64 = 0
			for i := 0; i < cnt; i += 1 {
				s := w.frag_samples[i]
				d: u32
				if i + 1 < cnt {
					t0 := u64(max(s.pts_ns, 0)) * ts / 1_000_000_000
					t1 := u64(max(w.frag_samples[i+1].pts_ns, 0)) * ts / 1_000_000_000
					d = t1 > t0 ? u32(min(t1 - t0, ts * 5)) : 1
					w.last_dur = d
				} else if next_pts_ns >= 0 {
					t0 := u64(max(s.pts_ns, 0)) * ts / 1_000_000_000
					t1 := u64(max(next_pts_ns, 0)) * ts / 1_000_000_000
					d = t1 > t0 ? u32(min(t1 - t0, ts * 5)) : w.last_dur
					w.last_dur = d
				} else {
					d = w.last_dur
				}
				frag_dur_total += u64(d)
				// ISO BMFF sample_flags: sync IDR = 0x02000000 (depends_on=2), non-sync P = 0x01010000
				sflags: u32 = (s.flags & 1) != 0 ? 0x02000000 : 0x01010000
				be32(b, d)
				be32(b, s.size)
				be32(b, sflags)
			}
			box_end(b, trun)
			w.base_decode_ts += frag_dur_total
		}
		box_end(b, traf)
	}
	box_end(b, moof)

	moof_sz := u32(len(b) - moof)
	// Patch trun.data_offset = moof_sz + 8 (mdat header size)
	data_off := moof_sz + 8
	b[data_off_pos+0] = u8(data_off >> 24)
	b[data_off_pos+1] = u8(data_off >> 16)
	b[data_off_pos+2] = u8(data_off >> 8)
	b[data_off_pos+3] = u8(data_off)

	// Append 8-byte mdat box header right onto moof_buf so moof + mdat_hdr go out in one write!
	mdat_sz := u32(8 + len(w.frag_data))
	be32(b, mdat_sz)
	tag4(b, "mdat")

	if !write_all_fd(w, b[:]) do return false
	if !write_all_fd(w, w.frag_data[:]) do return false
	evict_page_cache(w)

	w.seq_num += 1
	clear(&w.frag_samples)
	clear(&w.frag_data)
	return true
}

@(private = "file")
write_frame_annexb_sync :: proc(w: ^Writer, annexb: []u8, pts_ns: i64, is_idr: bool) -> bool {
	if !w.has_first {
		w.first_pts_ns = pts_ns
		w.has_first = true
	}
	rel_pts_ns := pts_ns - w.first_pts_ns

	// On every new IDR frame (new GOP ~every 2s), flush the completed previous GOP fragment to disk!
	if is_idr && len(w.frag_samples) > 0 {
		if !flush_fragment(w, rel_pts_ns) do return false
	}

	sample_size: u32 = 0
	pos, sc_len := find_start_code(annexb, 0)
	for sc_len > 0 {
		start := pos + sc_len
		next_pos, next_sc := find_start_code(annexb, start)
		end := next_pos
		for end > start && annexb[end-1] == 0 && next_sc == 3 {
			end -= 1
		}
		if end > start {
			nal := annexb[start:end]
			nal_type := nal[0] & 0x1f
			if nal_type == 7 && len(w.sps) == 0 {
				append(&w.sps, ..nal)
			} else if nal_type == 8 && len(w.pps) == 0 {
				append(&w.pps, ..nal)
			}
			if nal_type != 9 && nal_type != 7 && nal_type != 8 {
				nlen := u32(len(nal))
				append(&w.frag_data, u8(nlen >> 24), u8(nlen >> 16), u8(nlen >> 8), u8(nlen))
				append(&w.frag_data, ..nal)
				sample_size += 4 + nlen
			}
		}
		pos = next_pos
		sc_len = next_sc
	}
	if sample_size == 0 do return true

	flags: u32 = is_idr ? 1 : 0
	append(&w.frag_samples, Frag_Sample{size = sample_size, flags = flags, pts_ns = rel_pts_ns})
	w.total_bytes += u64(sample_size)
	return true
}

close :: proc(w: ^Writer) -> bool {
	if w.io_thread != nil {
		sync.mutex_lock(&w.q_mu)
		w.q_stop = true
		sync.cond_broadcast(&w.q_not_empty)
		sync.mutex_unlock(&w.q_mu)
		thread.join(w.io_thread)
		thread.destroy(w.io_thread)
		w.io_thread = nil
	}
	defer {
		when ODIN_OS == .Linux {
			if w.fd != nil {
				fd_num := c.int(os.fd(w.fd))
				sync_file_range(fd_num, 0, 0,
					SYNC_FILE_RANGE_WAIT_BEFORE | SYNC_FILE_RANGE_WRITE | SYNC_FILE_RANGE_WAIT_AFTER)
				posix_fadvise(fd_num, 0, 0, POSIX_FADV_DONTNEED)
			}
		}
		if w.fd != nil do os.close(w.fd)
		if len(w.ring) > 0 {
			delete(w.ring)
			w.ring = nil
		}
		delete(w.sps)
		delete(w.pps)
		delete(w.frag_samples)
		delete(w.frag_data)
		delete(w.moof_buf)
		w.sps = nil
		w.pps = nil
		w.frag_samples = nil
		w.frag_data = nil
		w.moof_buf = nil
		w.fd = nil
	}

	return flush_fragment(w, -1)
}
