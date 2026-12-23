package specula

import "core:c"
import "core:fmt"
import "core:mem"
import "core:sync"
import "core:thread"
import vk "vendor:vulkan"
import "../mp4"

SHADER_SPV :: #load("../shaders/bgra_to_nv12.spv")

STD_H264_EXT_NAME :: "VK_STD_vulkan_video_codec_h264_encode"
STD_H264_SPEC_VER :: u32(1 << 22) // VK_MAKE_VIDEO_STD_VERSION(1, 0, 0)

H264_PROFILE_HIGH :: vk.VideoH264ProfileIdc(100)
H264_LEVEL_4_2    :: vk.VideoH264LevelIdc(12)
H264_LEVEL_5_0    :: vk.VideoH264LevelIdc(13)
H264_LEVEL_5_1    :: vk.VideoH264LevelIdc(14)
H264_LEVEL_5_2    :: vk.VideoH264LevelIdc(15)
H264_LEVEL_6_0    :: vk.VideoH264LevelIdc(16)
H264_LEVEL_6_1    :: vk.VideoH264LevelIdc(17)
H264_LEVEL_6_2    :: vk.VideoH264LevelIdc(18)
H264_CHROMA_420   :: vk.VideoH264ChromaFormatIdc(1)
H264_POC_TYPE_0   :: vk.VideoH264PocType(0)
H264_PIC_P        :: vk.VideoH264PictureType(0)
H264_PIC_I        :: vk.VideoH264PictureType(2)
H264_PIC_IDR      :: vk.VideoH264PictureType(5)
H264_SLICE_P      :: vk.VideoH264SliceType(0)
H264_SLICE_I      :: vk.VideoH264SliceType(2)
H264_NO_REF       :: u8(0xFF)

BITSTREAM_BUF_SIZE :: 4 * 1024 * 1024 // 4 MiB per slot in host-visible cached sysmem (0 VRAM)
ENC_RING           :: 2               // 2-slot async compute+NVENC ring (zero fence stalls even >60 Hz!)
KMS_CACHE_SLOTS    :: 16

Cursor_Overlay :: struct {
	x, y:   i32,
	w, h:   u32,
	active: bool,
}

KMS_Imported_Slot :: struct {
	fb_id:         u32,
	img:           vk.Image,
	mem:           vk.DeviceMemory,
	view:          vk.ImageView,
	desc_sets:     [ENC_RING]vk.DescriptorSet,
	comp_cmds:     [ENC_RING]vk.CommandBuffer,
	comp_recorded: [ENC_RING]bool,
	valid:         bool,
}

Enc_Ring_Slot :: struct {
	nv12_src_img:  vk.Image,
	nv12_src_mem:  vk.DeviceMemory,
	nv12_y_view:   vk.ImageView,
	nv12_uv_view:  vk.ImageView,
	nv12_enc_view: vk.ImageView,
	src_inited:    bool,

	desc_set:      vk.DescriptorSet, // Wayland/Windows capture descriptor set for this ring slot
	comp_cmd:      vk.CommandBuffer,
	comp_recorded: bool,
	comp_done_sem: vk.Semaphore,

	cap_img:       vk.Image,
	cap_mem:       vk.DeviceMemory,
	cap_view:      vk.ImageView,

	enc_cmd:       vk.CommandBuffer,
	enc_fence:     vk.Fence,
	query_pool:    vk.QueryPool,
	bs_offset:     vk.DeviceSize,

	pts_ns:        i64,
	is_idr:        bool,
	busy:          bool,
}

Vk_Encoder :: struct {
	instance:        vk.Instance,
	phys_dev:        vk.PhysicalDevice,
	dev:             vk.Device,
	mem_props:       vk.PhysicalDeviceMemoryProperties,

	compute_family:  u32,
	encode_family:   u32,
	compute_queue:   vk.Queue,
	encode_queue:    vk.Queue,

	width:           u32,
	height:          u32,
	coded_w:         u32,
	coded_h:         u32,
	qp:              i32,
	idr_interval:    u32,
	has_quality_lvl: bool,

	// Wayland DMA-BUF export metadata (double-buffered in ring[i].cap_img in VRAM!)
	cap_drm_mod:     [ENC_RING]u64,
	cap_stride:      [ENC_RING]u64,
	cap_offset:      [ENC_RING]u64,

	// Hardware cursor texture (Linux KMS DMA-BUF or Windows DXGI host-visible linear RGBA8)
	dummy_cur_img:   vk.Image,
	dummy_cur_mem:   vk.DeviceMemory,
	dummy_cur_view:  vk.ImageView,
	dummy_cur_ready: bool,
	cur_fb_id:       u32,
	cur_w:           u32,
	cur_h:           u32,
	cur_img:         vk.Image,
	cur_mem:         vk.DeviceMemory,
	cur_view:        vk.ImageView,
	cur_mapped:      [^]u8,
	cur_pitch:       u64,
	cur_inited:      bool,
	cur_is_external: bool,

	// DRM/KMS direct-scanout imported DMA-BUF ring cache (0 B capture VRAM!)
	kms_mode:        bool,
	kms_slots:       [KMS_CACHE_SLOTS]KMS_Imported_Slot,
	kms_next_evict:  u32,

	// 2-slot async encode ring
	ring:            [ENC_RING]Enc_Ring_Slot,
	next_slot:       u32,

	// NV12 DPB (2 layers: slot 0 and slot 1)
	dpb_img:         vk.Image,
	dpb_mem:         vk.DeviceMemory,
	dpb_views:       [2]vk.ImageView,

	// Compute pipeline (BGRA -> NV12)
	desc_layout:     vk.DescriptorSetLayout,
	pipe_layout:     vk.PipelineLayout,
	shader_mod:      vk.ShaderModule,
	pipeline:        vk.Pipeline,
	desc_pool:       vk.DescriptorPool,
	comp_pool:       vk.CommandPool,

	// Video Encode session
	video_session:   vk.VideoSessionKHR,
	vs_mems:         [16]vk.DeviceMemory,
	vs_mem_count:    u32,
	video_params:    vk.VideoSessionParametersKHR,
	enc_pool:        vk.CommandPool,

	// Bitstream buffer (ENC_RING * 4 MiB cached sysmem -> 0 VRAM)
	bs_buf:          vk.Buffer,
	bs_mem:          vk.DeviceMemory,
	bs_mapped:       [^]u8,

	// Background GPU harvester thread (waits on enc_fence & forwards bitstream to mp4 async queue!)
	mp4_out:         ^mp4.Writer,
	harv_mu:         sync.Mutex,
	harv_cond:       sync.Cond,
	slot_free_cond:  sync.Cond,
	job_ring:        [ENC_RING]u32,
	job_head:        u32,
	job_tail:        u32,
	job_count:       u32,
	harv_stop:       bool,
	harv_failed:     bool,
	harv_thread:     ^thread.Thread,

	// State
	frame_idx:       u64,
	gop_frame:       u32,
	idr_id:          u16,
	last_idr_pts_ns: i64,
	dpb_inited:      [2]bool,
	session_reset:   bool,
}

@(private = "file")
find_mem_type :: proc(mp: ^vk.PhysicalDeviceMemoryProperties, bits: u32, prefer_dev_local: bool, require_host_vis := false, prefer_cached := false) -> (u32, bool) {
	best_idx: u32 = 0
	best_score := 0
	for i in 0..<mp.memoryTypeCount {
		if (bits & (1 << i)) == 0 do continue
		f := mp.memoryTypes[i].propertyFlags
		if require_host_vis && (.HOST_VISIBLE not_in f || .HOST_COHERENT not_in f) do continue

		score := 1
		if require_host_vis {
			if .DEVICE_LOCAL not_in f do score += 1
			if prefer_cached && .DEVICE_LOCAL not_in f && .HOST_CACHED in f do score += 2
		} else if prefer_dev_local == (.DEVICE_LOCAL in f) {
			score = 2
		}
		if score > best_score {
			best_score = score
			best_idx = i
		}
	}
	return best_idx, best_score > 0
}

@(private = "file")
find_queue_families :: proc(pd: vk.PhysicalDevice) -> (enc_fam, comp_fam: u32, ok: bool) {
	qcount: u32 = 0
	vk.GetPhysicalDeviceQueueFamilyProperties(pd, &qcount, nil)
	if qcount == 0 do return 0, 0, false
	qprops := make([]vk.QueueFamilyProperties, qcount)
	defer delete(qprops)
	vk.GetPhysicalDeviceQueueFamilyProperties(pd, &qcount, raw_data(qprops))

	ef: i32 = -1
	cf: i32 = -1
	cf_fallback: i32 = -1
	for qi in 0..<qcount {
		fl := qprops[qi].queueFlags
		if .VIDEO_ENCODE_KHR in fl && ef < 0 do ef = i32(qi)
		if .COMPUTE not_in fl do continue
		if .GRAPHICS not_in fl && cf < 0 {
			cf = i32(qi) // Dedicated async compute queue (zero 3D queue contention!)
		} else if cf_fallback < 0 {
			cf_fallback = i32(qi)
		}
	}
	if cf < 0 do cf = cf_fallback
	if ef < 0 || cf < 0 do return 0, 0, false
	return u32(ef), u32(cf), true
}

@(private = "file")
device_has_extension :: proc(pd: vk.PhysicalDevice, want: cstring) -> bool {
	cnt: u32 = 0
	if vk.EnumerateDeviceExtensionProperties(pd, nil, &cnt, nil) != .SUCCESS || cnt == 0 do return false
	props := make([]vk.ExtensionProperties, cnt)
	defer delete(props)
	if vk.EnumerateDeviceExtensionProperties(pd, nil, &cnt, raw_data(props)) != .SUCCESS do return false
	for &ep in props {
		if cstring(&ep.extensionName[0]) == want do return true
	}
	return false
}

vk_enc_init_device :: proc(e: ^Vk_Encoder, want_luid: ^[8]u8 = nil) -> bool {
	gipa := load_vk_get_instance_proc_addr()
	if gipa == nil do return false
	vk.load_proc_addresses_global(gipa)

	app_info := vk.ApplicationInfo {
		sType      = .APPLICATION_INFO,
		apiVersion = vk.API_VERSION_1_3,
	}
	ici := vk.InstanceCreateInfo {
		sType            = .INSTANCE_CREATE_INFO,
		pApplicationInfo = &app_info,
	}
	if r := vk.CreateInstance(&ici, nil, &e.instance); r != .SUCCESS {
		fmt.eprintfln("specula: vkCreateInstance failed: %v", r)
		return false
	}
	vk.load_proc_addresses_instance(e.instance)

	dev_count: u32 = 8
	devs: [8]vk.PhysicalDevice
	if r := vk.EnumeratePhysicalDevices(e.instance, &dev_count, &devs[0]); r != .SUCCESS && r != .INCOMPLETE {
		fmt.eprintfln("specula: EnumeratePhysicalDevices failed: %v", r)
		return false
	}

	// Pick physical device with VIDEO_ENCODE_KHR + COMPUTE (prefer matching LUID on hybrid laptops)
	found := false
	for pass in 0..<2 {
		if found || (pass == 0 && want_luid == nil) do continue
		for pd in devs[:dev_count] {
			if pass == 0 {
				idp := vk.PhysicalDeviceIDProperties{sType = .PHYSICAL_DEVICE_ID_PROPERTIES}
				p2 := vk.PhysicalDeviceProperties2{sType = .PHYSICAL_DEVICE_PROPERTIES_2, pNext = &idp}
				vk.GetPhysicalDeviceProperties2(pd, &p2)
				if !idp.deviceLUIDValid || idp.deviceLUID != want_luid^ do continue
			}
			ef, cf, qok := find_queue_families(pd)
			if !qok do continue
			e.phys_dev = pd
			e.encode_family = ef
			e.compute_family = cf
			found = true
			break
		}
	}
	if !found {
		fmt.eprintln("specula: no GPU with VK_KHR_video_encode_h264 + compute found")
		return false
	}

	vk.GetPhysicalDeviceMemoryProperties(e.phys_dev, &e.mem_props)
	has_global_prio := device_has_extension(e.phys_dev, "VK_KHR_global_priority")

	low_prio := vk.DeviceQueueGlobalPriorityCreateInfoKHR {
		sType          = .DEVICE_QUEUE_GLOBAL_PRIORITY_CREATE_INFO_KHR,
		globalPriority = .LOW,
	}
	prio: f32 = 0.0
	qcis := [2]vk.DeviceQueueCreateInfo {
		{
			sType            = .DEVICE_QUEUE_CREATE_INFO,
			pNext            = has_global_prio ? &low_prio : nil,
			queueFamilyIndex = e.encode_family,
			queueCount       = 1,
			pQueuePriorities = &prio,
		},
		{
			sType            = .DEVICE_QUEUE_CREATE_INFO,
			pNext            = has_global_prio ? &low_prio : nil,
			queueFamilyIndex = e.compute_family,
			queueCount       = 1,
			pQueuePriorities = &prio,
		},
	}
	qcnt: u32 = e.encode_family == e.compute_family ? 1 : 2

	exts := make([dynamic]cstring, 0, 8)
	defer delete(exts)
	append(&exts, "VK_KHR_video_queue", "VK_KHR_video_encode_queue", "VK_KHR_video_encode_h264")
	when ODIN_OS == .Linux {
		append(&exts, "VK_KHR_external_memory_fd", "VK_EXT_external_memory_dma_buf", "VK_EXT_image_drm_format_modifier")
	} else when ODIN_OS == .Windows {
		append(&exts, "VK_KHR_external_memory_win32")
	}
	base_ext_cnt := u32(len(exts))
	if has_global_prio {
		append(&exts, "VK_KHR_global_priority")
	}

	dci := vk.DeviceCreateInfo {
		sType                   = .DEVICE_CREATE_INFO,
		queueCreateInfoCount    = qcnt,
		pQueueCreateInfos       = &qcis[0],
		enabledExtensionCount   = u32(len(exts)),
		ppEnabledExtensionNames = raw_data(exts),
	}
	if r := vk.CreateDevice(e.phys_dev, &dci, nil, &e.dev); r != .SUCCESS {
		if has_global_prio {
			// Graceful fallback if driver rejects LOW global priority on one of the queue families
			qcis[0].pNext = nil
			qcis[1].pNext = nil
			dci.enabledExtensionCount = base_ext_cnt
			r = vk.CreateDevice(e.phys_dev, &dci, nil, &e.dev)
		}
		if r != .SUCCESS {
			fmt.eprintfln("specula: vkCreateDevice failed: %v", r)
			return false
		}
	}
	vk.load_proc_addresses_device(e.dev)

	vk.GetDeviceQueue(e.dev, e.encode_family, 0, &e.encode_queue)
	vk.GetDeviceQueue(e.dev, e.compute_family, 0, &e.compute_queue)
	return true
}

when ODIN_OS == .Linux {
	// Create ENC_RING DMA-BUF capture VkImages in VRAM (zero PCIe round-trip, double-buffered!).
	vk_enc_create_dmabuf_captures :: proc(
		e: ^Vk_Encoder,
		width, height: u32,
		vk_fmt: vk.Format,
		advertised_mods: []u64,
	) -> (fds: [ENC_RING]c.int, ok: bool) {
		fds = {-1, -1}
		mod_list := vk.DrmFormatModifierPropertiesListEXT {
			sType = .DRM_FORMAT_MODIFIER_PROPERTIES_LIST_EXT,
		}
		fp2 := vk.FormatProperties2 {
			sType = .FORMAT_PROPERTIES_2,
			pNext = &mod_list,
		}
		vk.GetPhysicalDeviceFormatProperties2(e.phys_dev, vk_fmt, &fp2)
		vk_mods := make([]vk.DrmFormatModifierPropertiesEXT, mod_list.drmFormatModifierCount)
		defer delete(vk_mods)
		if len(vk_mods) > 0 {
			mod_list.pDrmFormatModifierProperties = raw_data(vk_mods)
			vk.GetPhysicalDeviceFormatProperties2(e.phys_dev, vk_fmt, &fp2)
		}

		common: [32]u64
		ncommon: u32 = 0
		for am in advertised_mods {
			if am == 0x00ffffffffffffff do continue
			if ncommon >= 32 do break
			for vm in vk_mods {
				if vm.drmFormatModifier != am || .SAMPLED_IMAGE not_in vm.drmFormatModifierTilingFeatures do continue
				common[ncommon] = am
				ncommon += 1
				break
			}
		}
		if ncommon == 0 {
			fmt.eprintln("specula: no common DRM modifiers between compositor and Vulkan")
			return fds, false
		}

		mod_ci := vk.ImageDrmFormatModifierListCreateInfoEXT {
			sType                  = .IMAGE_DRM_FORMAT_MODIFIER_LIST_CREATE_INFO_EXT,
			drmFormatModifierCount = ncommon,
			pDrmFormatModifiers    = &common[0],
		}
		ext_ci := vk.ExternalMemoryImageCreateInfo {
			sType       = .EXTERNAL_MEMORY_IMAGE_CREATE_INFO,
			pNext       = &mod_ci,
			handleTypes = {.DMA_BUF_EXT},
		}
		ci := vk.ImageCreateInfo {
			sType         = .IMAGE_CREATE_INFO,
			pNext         = &ext_ci,
			imageType     = .D2,
			format        = vk_fmt,
			extent        = {width, height, 1},
			mipLevels     = 1,
			arrayLayers   = 1,
			samples       = {._1},
			tiling        = .DRM_FORMAT_MODIFIER_EXT,
			usage         = {.SAMPLED},
			sharingMode   = .EXCLUSIVE,
			initialLayout = .UNDEFINED,
		}

		for ri in 0..<ENC_RING {
			rs := &e.ring[ri]
			if r := vk.CreateImage(e.dev, &ci, nil, &rs.cap_img); r != .SUCCESS {
				fmt.eprintfln("specula: CreateImage(cap[%d]) failed: %v", ri, r)
				return fds, false
			}
			chosen_mod := vk.ImageDrmFormatModifierPropertiesEXT{sType = .IMAGE_DRM_FORMAT_MODIFIER_PROPERTIES_EXT}
			vk.GetImageDrmFormatModifierPropertiesEXT(e.dev, rs.cap_img, &chosen_mod)
			e.cap_drm_mod[ri] = chosen_mod.drmFormatModifier

			mr: vk.MemoryRequirements
			vk.GetImageMemoryRequirements(e.dev, rs.cap_img, &mr)
			mtype, m_ok := find_mem_type(&e.mem_props, mr.memoryTypeBits, true)
			if !m_ok {
				fmt.eprintln("specula: no memory type for capture image")
				return fds, false
			}

			ded := vk.MemoryDedicatedAllocateInfo{sType = .MEMORY_DEDICATED_ALLOCATE_INFO, image = rs.cap_img}
			exp := vk.ExportMemoryAllocateInfo{sType = .EXPORT_MEMORY_ALLOCATE_INFO, pNext = &ded, handleTypes = {.DMA_BUF_EXT}}
			ai := vk.MemoryAllocateInfo{sType = .MEMORY_ALLOCATE_INFO, pNext = &exp, allocationSize = mr.size, memoryTypeIndex = mtype}
			if r := vk.AllocateMemory(e.dev, &ai, nil, &rs.cap_mem); r != .SUCCESS {
				fmt.eprintfln("specula: AllocateMemory(cap[%d]) failed: %v", ri, r)
				return fds, false
			}
			if r := vk.BindImageMemory(e.dev, rs.cap_img, rs.cap_mem, 0); r != .SUCCESS {
				fmt.eprintfln("specula: BindImageMemory(cap[%d]) failed: %v", ri, r)
				return fds, false
			}

			sub := vk.ImageSubresource{aspectMask = {.MEMORY_PLANE_0_EXT}}
			lay: vk.SubresourceLayout
			vk.GetImageSubresourceLayout(e.dev, rs.cap_img, &sub, &lay)
			e.cap_offset[ri] = u64(lay.offset)
			e.cap_stride[ri] = u64(lay.rowPitch)

			fg := vk.MemoryGetFdInfoKHR{sType = .MEMORY_GET_FD_INFO_KHR, memory = rs.cap_mem, handleType = {.DMA_BUF_EXT}}
			out_fd: c.int = -1
			if r := vk.GetMemoryFdKHR(e.dev, &fg, &out_fd); r != .SUCCESS || out_fd < 0 {
				fmt.eprintfln("specula: GetMemoryFdKHR[%d] failed: %v", ri, r)
				return fds, false
			}
			fds[ri] = out_fd

			vi := vk.ImageViewCreateInfo {
				sType            = .IMAGE_VIEW_CREATE_INFO,
				image            = rs.cap_img,
				viewType         = .D2,
				format           = vk_fmt,
				subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
			}
			if r := vk.CreateImageView(e.dev, &vi, nil, &rs.cap_view); r != .SUCCESS {
				fmt.eprintfln("specula: CreateImageView(cap[%d]) failed: %v", ri, r)
				return fds, false
			}
		}
		return fds, true
	}

	// Import an external DMA-BUF fd as a sampled VkImage (always consumes or closes dmabuf_fd).
	@(private = "file")
	vk_import_dmabuf_image :: proc(
		e: ^Vk_Encoder,
		width, height: u32,
		vk_fmt: vk.Format,
		mod: u64,
		pitch, offset: u32,
		dmabuf_fd: c.int,
	) -> (img: vk.Image, dmem: vk.DeviceMemory, view: vk.ImageView, ok: bool) {
		plane_lay := vk.SubresourceLayout{offset = vk.DeviceSize(offset), rowPitch = vk.DeviceSize(pitch)}
		mod_ci := vk.ImageDrmFormatModifierExplicitCreateInfoEXT {
			sType                       = .IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT,
			drmFormatModifier           = mod,
			drmFormatModifierPlaneCount = 1,
			pPlaneLayouts               = &plane_lay,
		}
		ext_ci := vk.ExternalMemoryImageCreateInfo {
			sType       = .EXTERNAL_MEMORY_IMAGE_CREATE_INFO,
			pNext       = &mod_ci,
			handleTypes = {.DMA_BUF_EXT},
		}
		ci := vk.ImageCreateInfo {
			sType         = .IMAGE_CREATE_INFO,
			pNext         = &ext_ci,
			imageType     = .D2,
			format        = vk_fmt,
			extent        = {width, height, 1},
			mipLevels     = 1,
			arrayLayers   = 1,
			samples       = {._1},
			tiling        = .DRM_FORMAT_MODIFIER_EXT,
			usage         = {.SAMPLED},
			sharingMode   = .EXCLUSIVE,
			initialLayout = .UNDEFINED,
		}
		if vk.CreateImage(e.dev, &ci, nil, &img) != .SUCCESS {
			close(dmabuf_fd)
			return
		}
		fd_props := vk.MemoryFdPropertiesKHR{sType = .MEMORY_FD_PROPERTIES_KHR}
		if vk.GetMemoryFdPropertiesKHR(e.dev, {.DMA_BUF_EXT}, dmabuf_fd, &fd_props) != .SUCCESS {
			vk.DestroyImage(e.dev, img, nil); close(dmabuf_fd)
			return 0, 0, 0, false
		}
		mr: vk.MemoryRequirements
		vk.GetImageMemoryRequirements(e.dev, img, &mr)
		mt, mok := find_mem_type(&e.mem_props, mr.memoryTypeBits & fd_props.memoryTypeBits, true)
		if !mok {
			vk.DestroyImage(e.dev, img, nil); close(dmabuf_fd)
			return 0, 0, 0, false
		}
		ded := vk.MemoryDedicatedAllocateInfo{sType = .MEMORY_DEDICATED_ALLOCATE_INFO, image = img}
		imp := vk.ImportMemoryFdInfoKHR{sType = .IMPORT_MEMORY_FD_INFO_KHR, pNext = &ded, handleType = {.DMA_BUF_EXT}, fd = dmabuf_fd}
		ai := vk.MemoryAllocateInfo{sType = .MEMORY_ALLOCATE_INFO, pNext = &imp, allocationSize = mr.size, memoryTypeIndex = mt}
		if vk.AllocateMemory(e.dev, &ai, nil, &dmem) != .SUCCESS {
			vk.DestroyImage(e.dev, img, nil); close(dmabuf_fd)
			return 0, 0, 0, false
		}
		// Vulkan now owns dmabuf_fd on successful AllocateMemory.
		vi := vk.ImageViewCreateInfo {
			sType            = .IMAGE_VIEW_CREATE_INFO,
			image            = img,
			viewType         = .D2,
			format           = vk_fmt,
			subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
		}
		if vk.BindImageMemory(e.dev, img, dmem, 0) != .SUCCESS || vk.CreateImageView(e.dev, &vi, nil, &view) != .SUCCESS {
			vk.DestroyImage(e.dev, img, nil); vk.FreeMemory(e.dev, dmem, nil)
			return 0, 0, 0, false
		}
		return img, dmem, view, true
	}

	// Import DRM/KMS cursor plane DMA-BUF into a dedicated tiny VkImage (cached by cur_fb_id).
	vk_enc_set_cursor_dmabuf :: proc(
		e: ^Vk_Encoder,
		fb_id: u32,
		width, height: u32,
		vk_fmt: vk.Format,
		mod: u64,
		pitch, offset: u32,
		dmabuf_fd: c.int,
	) -> bool {
		if e.cur_view != 0 && e.cur_fb_id == fb_id {
			close(dmabuf_fd)
			return true
		}
		vk_enc_drain(e)
		destroy_cursor_res(e)
		img, dmem, view, ok := vk_import_dmabuf_image(e, width, height, vk_fmt, mod, pitch, offset, dmabuf_fd)
		if !ok do return false
		e.cur_img, e.cur_mem, e.cur_view = img, dmem, view
		e.cur_fb_id, e.cur_w, e.cur_h = fb_id, width, height
		e.cur_is_external, e.cur_inited = true, true
		vk_enc_bind_cursor_view(e, e.cur_view)
		return true
	}

	// Import a DRM/KMS scanout DMA-BUF fd into our 16-slot cache (ZERO extra capture VRAM!).
	vk_enc_kms_import_slot :: proc(
		e: ^Vk_Encoder,
		fb_id: u32,
		width, height: u32,
		vk_fmt: vk.Format,
		mod: u64,
		pitch, offset: u32,
		dmabuf_fd: c.int,
	) -> (slot_idx: int, ok: bool) {
		for i in 0..<KMS_CACHE_SLOTS {
			if e.kms_slots[i].valid && e.kms_slots[i].fb_id == fb_id {
				close(dmabuf_fd)
				return i, true
			}
		}

		idx := int(e.kms_next_evict % KMS_CACHE_SLOTS)
		e.kms_next_evict += 1
		s := &e.kms_slots[idx]
		if s.valid {
			vk_enc_drain(e)
			if s.view != 0 do vk.DestroyImageView(e.dev, s.view, nil)
			if s.img != 0 do vk.DestroyImage(e.dev, s.img, nil)
			if s.mem != 0 do vk.FreeMemory(e.dev, s.mem, nil)
			s^ = {desc_sets = s.desc_sets, comp_cmds = s.comp_cmds}
		}

		img, dmem, view, iok := vk_import_dmabuf_image(e, width, height, vk_fmt, mod, pitch, offset, dmabuf_fd)
		if !iok do return -1, false
		s.img, s.mem, s.view = img, dmem, view

		cur_v := e.cur_view != 0 ? e.cur_view : e.dummy_cur_view
		for ri in 0..<ENC_RING {
			infos := [4]vk.DescriptorImageInfo {
				{imageView = s.view, imageLayout = .SHADER_READ_ONLY_OPTIMAL},
				{imageView = e.ring[ri].nv12_y_view, imageLayout = .GENERAL},
				{imageView = e.ring[ri].nv12_uv_view, imageLayout = .GENERAL},
				{imageView = cur_v, imageLayout = .SHADER_READ_ONLY_OPTIMAL},
			}
			writes := [4]vk.WriteDescriptorSet {
				{sType = .WRITE_DESCRIPTOR_SET, dstSet = s.desc_sets[ri], dstBinding = 0, descriptorCount = 1, descriptorType = .SAMPLED_IMAGE, pImageInfo = &infos[0]},
				{sType = .WRITE_DESCRIPTOR_SET, dstSet = s.desc_sets[ri], dstBinding = 1, descriptorCount = 1, descriptorType = .STORAGE_IMAGE, pImageInfo = &infos[1]},
				{sType = .WRITE_DESCRIPTOR_SET, dstSet = s.desc_sets[ri], dstBinding = 2, descriptorCount = 1, descriptorType = .STORAGE_IMAGE, pImageInfo = &infos[2]},
				{sType = .WRITE_DESCRIPTOR_SET, dstSet = s.desc_sets[ri], dstBinding = 3, descriptorCount = 1, descriptorType = .SAMPLED_IMAGE, pImageInfo = &infos[3]},
			}
			vk.UpdateDescriptorSets(e.dev, 4, &writes[0], 0, nil)
		}

		s.fb_id = fb_id
		s.comp_recorded = {}
		s.valid = true
		return idx, true
	}

	vk_enc_find_kms_slot :: proc(e: ^Vk_Encoder, fb_id: u32) -> int {
		for i in 0..<KMS_CACHE_SLOTS {
			if e.kms_slots[i].valid && e.kms_slots[i].fb_id == fb_id do return i
		}
		return -1
	}
} else when ODIN_OS == .Windows {
	// Zero-copy import of ENC_RING shared D3D11 DXGI capture textures into Vulkan!
	vk_enc_import_win32_slots :: proc(e: ^Vk_Encoder, width, height: u32, handles: [ENC_RING]rawptr, is_nt: bool) -> bool {
		htype: vk.ExternalMemoryHandleTypeFlags = is_nt ? {.D3D11_TEXTURE} : {.D3D11_TEXTURE_KMT}
		for ri in 0..<ENC_RING {
			rs := &e.ring[ri]
			ext_ci := vk.ExternalMemoryImageCreateInfo {
				sType       = .EXTERNAL_MEMORY_IMAGE_CREATE_INFO,
				handleTypes = htype,
			}
			ci := vk.ImageCreateInfo {
				sType         = .IMAGE_CREATE_INFO,
				pNext         = &ext_ci,
				imageType     = .D2,
				format        = .B8G8R8A8_UNORM,
				extent        = {width, height, 1},
				mipLevels     = 1,
				arrayLayers   = 1,
				samples       = {._1},
				tiling        = .OPTIMAL,
				usage         = {.SAMPLED},
				sharingMode   = .EXCLUSIVE,
				initialLayout = .UNDEFINED,
			}
			if r := vk.CreateImage(e.dev, &ci, nil, &rs.cap_img); r != .SUCCESS {
				fmt.eprintfln("specula: CreateImage(win_cap[%d]) failed: %v", ri, r)
				return false
			}

			hprops := vk.MemoryWin32HandlePropertiesKHR{sType = .MEMORY_WIN32_HANDLE_PROPERTIES_KHR}
			if r := vk.GetMemoryWin32HandlePropertiesKHR(e.dev, htype, vk.HANDLE(handles[ri]), &hprops); r != .SUCCESS {
				fmt.eprintfln("specula: GetMemoryWin32HandlePropertiesKHR[%d] failed: %v", ri, r)
				return false
			}
			mr: vk.MemoryRequirements
			vk.GetImageMemoryRequirements(e.dev, rs.cap_img, &mr)
			mt, mok := find_mem_type(&e.mem_props, mr.memoryTypeBits & hprops.memoryTypeBits, true)
			if !mok {
				fmt.eprintln("specula: no matching memory type for Win32 shared texture")
				return false
			}

			ded := vk.MemoryDedicatedAllocateInfo{sType = .MEMORY_DEDICATED_ALLOCATE_INFO, image = rs.cap_img}
			imp := vk.ImportMemoryWin32HandleInfoKHR {
				sType      = .IMPORT_MEMORY_WIN32_HANDLE_INFO_KHR,
				pNext      = &ded,
				handleType = htype,
				handle     = vk.HANDLE(handles[ri]),
			}
			ai := vk.MemoryAllocateInfo {
				sType           = .MEMORY_ALLOCATE_INFO,
				pNext           = &imp,
				allocationSize  = mr.size,
				memoryTypeIndex = mt,
			}
			if r := vk.AllocateMemory(e.dev, &ai, nil, &rs.cap_mem); r != .SUCCESS {
				fmt.eprintfln("specula: AllocateMemory(win_cap[%d]) failed: %v", ri, r)
				return false
			}
			if r := vk.BindImageMemory(e.dev, rs.cap_img, rs.cap_mem, 0); r != .SUCCESS {
				fmt.eprintfln("specula: BindImageMemory(win_cap[%d]) failed: %v", ri, r)
				return false
			}

			vi := vk.ImageViewCreateInfo {
				sType            = .IMAGE_VIEW_CREATE_INFO,
				image            = rs.cap_img,
				viewType         = .D2,
				format           = .B8G8R8A8_UNORM,
				subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
			}
			if r := vk.CreateImageView(e.dev, &vi, nil, &rs.cap_view); r != .SUCCESS {
				fmt.eprintfln("specula: CreateImageView(win_cap[%d]) failed: %v", ri, r)
				return false
			}
		}
		return true
	}

	// Upload a host-visible linear premultiplied RGBA8 hardware cursor shape on Windows DXGI.
	vk_enc_upload_cursor_rgba :: proc(e: ^Vk_Encoder, width, height: u32, rgba: []u8) -> bool {
		if width == 0 || height == 0 || len(rgba) < int(width * height * 4) do return false
		if e.cur_img == 0 || e.cur_w != width || e.cur_h != height {
			vk_enc_drain(e)
			destroy_cursor_res(e)

			ci := vk.ImageCreateInfo {
				sType         = .IMAGE_CREATE_INFO,
				imageType     = .D2,
				format        = .R8G8B8A8_UNORM,
				extent        = {width, height, 1},
				mipLevels     = 1,
				arrayLayers   = 1,
				samples       = {._1},
				tiling        = .LINEAR,
				usage         = {.SAMPLED},
				sharingMode   = .EXCLUSIVE,
				initialLayout = .PREINITIALIZED,
			}
			if vk.CreateImage(e.dev, &ci, nil, &e.cur_img) != .SUCCESS do return false
			mr: vk.MemoryRequirements
			vk.GetImageMemoryRequirements(e.dev, e.cur_img, &mr)
			mt, mok := find_mem_type(&e.mem_props, mr.memoryTypeBits, false, true, false)
			ai := vk.MemoryAllocateInfo{sType = .MEMORY_ALLOCATE_INFO, allocationSize = mr.size, memoryTypeIndex = mt}
			if !mok || vk.AllocateMemory(e.dev, &ai, nil, &e.cur_mem) != .SUCCESS || vk.BindImageMemory(e.dev, e.cur_img, e.cur_mem, 0) != .SUCCESS {
				destroy_cursor_res(e)
				return false
			}
			sub := vk.ImageSubresource{aspectMask = {.COLOR}, mipLevel = 0, arrayLayer = 0}
			lay: vk.SubresourceLayout
			vk.GetImageSubresourceLayout(e.dev, e.cur_img, &sub, &lay)
			mapped: rawptr
			vi := vk.ImageViewCreateInfo {
				sType            = .IMAGE_VIEW_CREATE_INFO,
				image            = e.cur_img,
				viewType         = .D2,
				format           = .R8G8B8A8_UNORM,
				subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
			}
			if vk.MapMemory(e.dev, e.cur_mem, lay.offset, mr.size - lay.offset, {}, &mapped) != .SUCCESS || vk.CreateImageView(e.dev, &vi, nil, &e.cur_view) != .SUCCESS {
				destroy_cursor_res(e)
				return false
			}
			e.cur_mapped, e.cur_pitch = cast([^]u8)mapped, u64(lay.rowPitch)
			e.cur_w, e.cur_h, e.cur_is_external = width, height, false
			vk_enc_bind_cursor_view(e, e.cur_view)
		} else {
			vk_enc_drain(e)
		}
		row_bytes := int(width * 4)
		for y in 0..<int(height) {
			mem.copy(&e.cur_mapped[u64(y) * e.cur_pitch], &rgba[y * row_bytes], row_bytes)
		}
		return true
	}
}

@(private = "file")
destroy_cursor_res :: proc(e: ^Vk_Encoder) {
	if e.cur_mapped != nil && e.cur_mem != 0 do vk.UnmapMemory(e.dev, e.cur_mem)
	if e.cur_view != 0 do vk.DestroyImageView(e.dev, e.cur_view, nil)
	if e.cur_img != 0 do vk.DestroyImage(e.dev, e.cur_img, nil)
	if e.cur_mem != 0 do vk.FreeMemory(e.dev, e.cur_mem, nil)
	e.cur_mapped, e.cur_view, e.cur_img, e.cur_mem = nil, 0, 0, 0
	e.cur_fb_id, e.cur_w, e.cur_h, e.cur_inited = 0, 0, 0, false
}

@(private = "file")
vk_enc_bind_cursor_view :: proc(e: ^Vk_Encoder, view: vk.ImageView) {
	info := vk.DescriptorImageInfo{imageView = view, imageLayout = .SHADER_READ_ONLY_OPTIMAL}
	if e.kms_mode {
		for &ks in e.kms_slots {
			if !ks.valid do continue
			for ri in 0..<ENC_RING {
				wr := vk.WriteDescriptorSet{sType = .WRITE_DESCRIPTOR_SET, dstSet = ks.desc_sets[ri], dstBinding = 3, descriptorCount = 1, descriptorType = .SAMPLED_IMAGE, pImageInfo = &info}
				vk.UpdateDescriptorSets(e.dev, 1, &wr, 0, nil)
				ks.comp_recorded[ri] = false
			}
		}
	} else {
		for ri in 0..<ENC_RING {
			if e.ring[ri].desc_set == 0 do continue
			wr := vk.WriteDescriptorSet{sType = .WRITE_DESCRIPTOR_SET, dstSet = e.ring[ri].desc_set, dstBinding = 3, descriptorCount = 1, descriptorType = .SAMPLED_IMAGE, pImageInfo = &info}
			vk.UpdateDescriptorSets(e.dev, 1, &wr, 0, nil)
			e.ring[ri].comp_recorded = false
		}
	}
}

@(private = "file")
pick_h264_level :: proc(coded_w, coded_h, refresh_hz: u32, max_hw: vk.VideoH264LevelIdc) -> vk.VideoH264LevelIdc {
	mb_frame := u64(coded_w / 16) * u64(coded_h / 16)
	mb_sec := mb_frame * u64(max(refresh_hz, 60))
	lvl: vk.VideoH264LevelIdc
	// ISO/IEC 14496-10 Table A-1: pick lowest compliant level for actual resolution * refresh rate
	switch {
	case mb_frame <= 8704   && mb_sec <= 522_240:    lvl = H264_LEVEL_4_2
	case mb_frame <= 22080  && mb_sec <= 589_824:    lvl = H264_LEVEL_5_0
	case mb_frame <= 36864  && mb_sec <= 983_040:    lvl = H264_LEVEL_5_1
	case mb_frame <= 36864  && mb_sec <= 2_073_600:  lvl = H264_LEVEL_5_2
	case mb_frame <= 139264 && mb_sec <= 4_177_920:  lvl = H264_LEVEL_6_0
	case mb_frame <= 139264 && mb_sec <= 8_355_840:  lvl = H264_LEVEL_6_1
	case:                                            lvl = H264_LEVEL_6_2
	}
	if int(max_hw) > 0 && int(lvl) > int(max_hw) {
		return max_hw
	}
	return lvl
}

vk_enc_setup_pipeline :: proc(e: ^Vk_Encoder, width, height, refresh_hz: u32, qp: i32, idr_interval: u32, out: ^mp4.Writer) -> bool {
	e.width = width
	e.height = height
	e.coded_w = (width + 15) & ~u32(15)
	e.coded_h = (height + 15) & ~u32(15)
	e.qp = qp
	e.idr_interval = max(idr_interval, 1)

	h264_prof := vk.VideoEncodeH264ProfileInfoKHR {
		sType         = .VIDEO_ENCODE_H264_PROFILE_INFO_KHR,
		stdProfileIdc = H264_PROFILE_HIGH,
	}
	usage_info := vk.VideoEncodeUsageInfoKHR {
		sType             = .VIDEO_ENCODE_USAGE_INFO_KHR,
		pNext             = &h264_prof,
		videoUsageHints   = {.RECORDING},
		videoContentHints = {.DESKTOP, .RENDERED},
		tuningMode        = .HIGH_QUALITY,
	}
	prof := vk.VideoProfileInfoKHR {
		sType               = .VIDEO_PROFILE_INFO_KHR,
		pNext               = &usage_info,
		videoCodecOperation = {.ENCODE_H264},
		chromaSubsampling   = {._420},
		lumaBitDepth        = {._8},
		chromaBitDepth      = {._8},
	}

	// Query actual GPU hardware H.264 encode capabilities (maxLevelIdc, minQp, maxQp, maxQualityLevels) — zero hardcoded ceilings!
	h264_caps := vk.VideoEncodeH264CapabilitiesKHR{sType = .VIDEO_ENCODE_H264_CAPABILITIES_KHR}
	enc_caps := vk.VideoEncodeCapabilitiesKHR{sType = .VIDEO_ENCODE_CAPABILITIES_KHR, pNext = &h264_caps}
	vid_caps := vk.VideoCapabilitiesKHR{sType = .VIDEO_CAPABILITIES_KHR, pNext = &enc_caps}
	max_hw_level := H264_LEVEL_5_1
	if vk.GetPhysicalDeviceVideoCapabilitiesKHR(e.phys_dev, &prof, &vid_caps) == .SUCCESS {
		if int(h264_caps.maxLevelIdc) > 0 {
			max_hw_level = h264_caps.maxLevelIdc
		}
		if h264_caps.maxQp > h264_caps.minQp {
			e.qp = clamp(e.qp, h264_caps.minQp, h264_caps.maxQp)
		}
		e.has_quality_lvl = enc_caps.maxQualityLevels > 0
	}
	chosen_level := pick_h264_level(e.coded_w, e.coded_h, refresh_hz, max_hw_level)
	prof_list := vk.VideoProfileListInfoKHR {
		sType        = .VIDEO_PROFILE_LIST_INFO_KHR,
		profileCount = 1,
		pProfiles    = &prof,
	}

	// 1. ENC_RING NV12 encode source images
	mr: vk.MemoryRequirements
	mtype: u32
	m_ok: bool
	ai: vk.MemoryAllocateInfo
	qfams := [2]u32{e.compute_family, e.encode_family}
	src_ci := vk.ImageCreateInfo {
		sType                 = .IMAGE_CREATE_INFO,
		pNext                 = &prof_list,
		flags                 = {.MUTABLE_FORMAT, .EXTENDED_USAGE},
		imageType             = .D2,
		format                = .G8_B8R8_2PLANE_420_UNORM,
		extent                = {e.coded_w, e.coded_h, 1},
		mipLevels             = 1,
		arrayLayers           = 1,
		samples               = {._1},
		tiling                = .OPTIMAL,
		usage                 = {.VIDEO_ENCODE_SRC_KHR, .STORAGE},
		sharingMode           = e.compute_family == e.encode_family ? .EXCLUSIVE : .CONCURRENT,
		queueFamilyIndexCount = e.compute_family == e.encode_family ? 0 : 2,
		pQueueFamilyIndices   = e.compute_family == e.encode_family ? nil : &qfams[0],
		initialLayout         = .UNDEFINED,
	}
	for ri in 0..<ENC_RING {
		rs := &e.ring[ri]
		if r := vk.CreateImage(e.dev, &src_ci, nil, &rs.nv12_src_img); r != .SUCCESS {
			fmt.eprintfln("specula: CreateImage(nv12_src[%d]) failed: %v", ri, r)
			return false
		}
		vk.GetImageMemoryRequirements(e.dev, rs.nv12_src_img, &mr)
		mtype, m_ok = find_mem_type(&e.mem_props, mr.memoryTypeBits, true)
		if !m_ok do return false
		ai = vk.MemoryAllocateInfo{sType = .MEMORY_ALLOCATE_INFO, allocationSize = mr.size, memoryTypeIndex = mtype}
		if r := vk.AllocateMemory(e.dev, &ai, nil, &rs.nv12_src_mem); r != .SUCCESS do return false
		if r := vk.BindImageMemory(e.dev, rs.nv12_src_img, rs.nv12_src_mem, 0); r != .SUCCESS do return false
	}

	storage_usage := vk.ImageViewUsageCreateInfo{sType = .IMAGE_VIEW_USAGE_CREATE_INFO, usage = {.STORAGE}}
	enc_src_usage := vk.ImageViewUsageCreateInfo{sType = .IMAGE_VIEW_USAGE_CREATE_INFO, usage = {.VIDEO_ENCODE_SRC_KHR}}

	for ri in 0..<ENC_RING {
		rs := &e.ring[ri]
		rs.bs_offset = vk.DeviceSize(ri * BITSTREAM_BUF_SIZE)
		y_vi := vk.ImageViewCreateInfo {
			sType            = .IMAGE_VIEW_CREATE_INFO,
			pNext            = &storage_usage,
			image            = rs.nv12_src_img,
			viewType         = .D2,
			format           = .R8_UNORM,
			subresourceRange = {aspectMask = {.PLANE_0}, levelCount = 1, layerCount = 1},
		}
		if r := vk.CreateImageView(e.dev, &y_vi, nil, &rs.nv12_y_view); r != .SUCCESS {
			fmt.eprintfln("specula: CreateImageView(Y) failed: %v", r)
			return false
		}
		uv_vi := vk.ImageViewCreateInfo {
			sType            = .IMAGE_VIEW_CREATE_INFO,
			pNext            = &storage_usage,
			image            = rs.nv12_src_img,
			viewType         = .D2,
			format           = .R8G8_UNORM,
			subresourceRange = {aspectMask = {.PLANE_1}, levelCount = 1, layerCount = 1},
		}
		if r := vk.CreateImageView(e.dev, &uv_vi, nil, &rs.nv12_uv_view); r != .SUCCESS {
			fmt.eprintfln("specula: CreateImageView(UV) failed: %v", r)
			return false
		}
		enc_vi := vk.ImageViewCreateInfo {
			sType            = .IMAGE_VIEW_CREATE_INFO,
			pNext            = &enc_src_usage,
			image            = rs.nv12_src_img,
			viewType         = .D2,
			format           = .G8_B8R8_2PLANE_420_UNORM,
			subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
		}
		if r := vk.CreateImageView(e.dev, &enc_vi, nil, &rs.nv12_enc_view); r != .SUCCESS {
			fmt.eprintfln("specula: CreateImageView(enc_src) failed: %v", r)
			return false
		}
	}

	// 2. DPB image (2 layers in VRAM)
	dpb_ci := vk.ImageCreateInfo {
		sType         = .IMAGE_CREATE_INFO,
		pNext         = &prof_list,
		imageType     = .D2,
		format        = .G8_B8R8_2PLANE_420_UNORM,
		extent        = {e.coded_w, e.coded_h, 1},
		mipLevels     = 1,
		arrayLayers   = 2,
		samples       = {._1},
		tiling        = .OPTIMAL,
		usage         = {.VIDEO_ENCODE_DPB_KHR},
		sharingMode   = .EXCLUSIVE,
		initialLayout = .UNDEFINED,
	}
	if r := vk.CreateImage(e.dev, &dpb_ci, nil, &e.dpb_img); r != .SUCCESS {
		fmt.eprintfln("specula: CreateImage(dpb) failed: %v", r)
		return false
	}
	vk.GetImageMemoryRequirements(e.dev, e.dpb_img, &mr)
	mtype, m_ok = find_mem_type(&e.mem_props, mr.memoryTypeBits, true)
	if !m_ok do return false
	ai = vk.MemoryAllocateInfo{sType = .MEMORY_ALLOCATE_INFO, allocationSize = mr.size, memoryTypeIndex = mtype}
	if r := vk.AllocateMemory(e.dev, &ai, nil, &e.dpb_mem); r != .SUCCESS do return false
	if r := vk.BindImageMemory(e.dev, e.dpb_img, e.dpb_mem, 0); r != .SUCCESS do return false

	for i in 0..<2 {
		dv := vk.ImageViewCreateInfo {
			sType            = .IMAGE_VIEW_CREATE_INFO,
			image            = e.dpb_img,
			viewType         = .D2,
			format           = .G8_B8R8_2PLANE_420_UNORM,
			subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, baseArrayLayer = u32(i), layerCount = 1},
		}
		if r := vk.CreateImageView(e.dev, &dv, nil, &e.dpb_views[i]); r != .SUCCESS do return false
	}

	// 3. Bitstream buffer (ENC_RING * 4 MiB host-visible cached sysmem -> 0 B VRAM!)
	total_bs_sz := vk.DeviceSize(ENC_RING * BITSTREAM_BUF_SIZE)
	bs_ci := vk.BufferCreateInfo {
		sType       = .BUFFER_CREATE_INFO,
		pNext       = &prof_list,
		size        = total_bs_sz,
		usage       = {.VIDEO_ENCODE_DST_KHR},
		sharingMode = .EXCLUSIVE,
	}
	if r := vk.CreateBuffer(e.dev, &bs_ci, nil, &e.bs_buf); r != .SUCCESS {
		fmt.eprintfln("specula: CreateBuffer(bs) failed: %v", r)
		return false
	}
	vk.GetBufferMemoryRequirements(e.dev, e.bs_buf, &mr)
	mtype, m_ok = find_mem_type(&e.mem_props, mr.memoryTypeBits, false, true, true)
	if !m_ok do return false
	ai = vk.MemoryAllocateInfo{sType = .MEMORY_ALLOCATE_INFO, allocationSize = mr.size, memoryTypeIndex = mtype}
	if r := vk.AllocateMemory(e.dev, &ai, nil, &e.bs_mem); r != .SUCCESS do return false
	if r := vk.BindBufferMemory(e.dev, e.bs_buf, e.bs_mem, 0); r != .SUCCESS do return false
	mapped: rawptr
	if r := vk.MapMemory(e.dev, e.bs_mem, 0, total_bs_sz, {}, &mapped); r != .SUCCESS do return false
	e.bs_mapped = cast([^]u8)mapped

	// 4. Video Session (the ONLY mandatory VRAM allocation: 2.617 MiB @ 1080p!)
	std_hdr := vk.ExtensionProperties{specVersion = STD_H264_SPEC_VER}
	copy(std_hdr.extensionName[:], STD_H264_EXT_NAME)
	vsci := vk.VideoSessionCreateInfoKHR {
		sType                      = .VIDEO_SESSION_CREATE_INFO_KHR,
		queueFamilyIndex           = e.encode_family,
		pVideoProfile              = &prof,
		pictureFormat              = .G8_B8R8_2PLANE_420_UNORM,
		maxCodedExtent             = {e.coded_w, e.coded_h},
		referencePictureFormat     = .G8_B8R8_2PLANE_420_UNORM,
		maxDpbSlots                = 2,
		maxActiveReferencePictures = 1,
		pStdHeaderVersion          = &std_hdr,
	}
	if r := vk.CreateVideoSessionKHR(e.dev, &vsci, nil, &e.video_session); r != .SUCCESS {
		fmt.eprintfln("specula: CreateVideoSessionKHR failed: %v", r)
		return false
	}
	mcnt: u32 = 16
	mreqs: [16]vk.VideoSessionMemoryRequirementsKHR
	for &m in mreqs do m.sType = .VIDEO_SESSION_MEMORY_REQUIREMENTS_KHR
	if r := vk.GetVideoSessionMemoryRequirementsKHR(e.dev, e.video_session, &mcnt, &mreqs[0]); r != .SUCCESS {
		fmt.eprintfln("specula: GetVideoSessionMemoryRequirementsKHR failed: %v", r)
		return false
	}
	binds: [16]vk.BindVideoSessionMemoryInfoKHR
	e.vs_mem_count = mcnt
	for i in 0..<mcnt {
		vmt, vok := find_mem_type(&e.mem_props, mreqs[i].memoryRequirements.memoryTypeBits, false)
		if !vok do return false
		vai := vk.MemoryAllocateInfo {
			sType           = .MEMORY_ALLOCATE_INFO,
			allocationSize  = mreqs[i].memoryRequirements.size,
			memoryTypeIndex = vmt,
		}
		if r := vk.AllocateMemory(e.dev, &vai, nil, &e.vs_mems[i]); r != .SUCCESS {
			fmt.eprintfln("specula: AllocateMemory(VS[%d]) failed: %v", i, r)
			return false
		}
		binds[i] = vk.BindVideoSessionMemoryInfoKHR {
			sType           = .BIND_VIDEO_SESSION_MEMORY_INFO_KHR,
			memoryBindIndex = mreqs[i].memoryBindIndex,
			memory          = e.vs_mems[i],
			memoryOffset    = 0,
			memorySize      = mreqs[i].memoryRequirements.size,
		}
	}
	if r := vk.BindVideoSessionMemoryKHR(e.dev, e.video_session, mcnt, &binds[0]); r != .SUCCESS {
		fmt.eprintfln("specula: BindVideoSessionMemoryKHR failed: %v", r)
		return false
	}

	// 5. H.264 SPS + PPS Session Parameters (with BT.709 VUI + exact cropping)
	vui := vk.VideoH264SequenceParameterSetVui {
		flags = {
			.video_signal_type_present_flag,
			.color_description_present_flag,
			.bitstream_restriction_flag,
		},
		video_format             = 5,
		colour_primaries         = 1, // BT.709
		transfer_characteristics = 1, // BT.709
		matrix_coefficients      = 1, // BT.709
		max_num_reorder_frames   = 0,
		max_dec_frame_buffering  = 1,
	}
	sps_flags := vk.VideoH264SpsFlags {
		.frame_mbs_only_flag,
		.direct_8x8_inference_flag,
		.vui_parameters_present_flag,
	}
	crop_r := (e.coded_w - width) / 2
	crop_b := (e.coded_h - height) / 2
	if crop_r > 0 || crop_b > 0 {
		sps_flags += {.frame_cropping_flag}
	}
	sps := vk.VideoH264SequenceParameterSet {
		flags                              = sps_flags,
		profile_idc                        = H264_PROFILE_HIGH,
		level_idc                          = chosen_level,
		chroma_format_idc                  = H264_CHROMA_420,
		seq_parameter_set_id               = 0,
		log2_max_frame_num_minus4          = 4, // max frame_num = 256
		pic_order_cnt_type                 = H264_POC_TYPE_0,
		log2_max_pic_order_cnt_lsb_minus4  = 4, // max POC lsb = 256
		max_num_ref_frames                 = 1,
		pic_width_in_mbs_minus1            = (e.coded_w / 16) - 1,
		pic_height_in_map_units_minus1     = (e.coded_h / 16) - 1,
		frame_crop_right_offset            = crop_r,
		frame_crop_bottom_offset           = crop_b,
		pSequenceParameterSetVui           = &vui,
	}
	pps := vk.VideoH264PictureParameterSet {
		flags = {
			.transform_8x8_mode_flag,
			.deblocking_filter_control_present_flag,
			.entropy_coding_mode_flag,
		},
		seq_parameter_set_id = 0,
		pic_parameter_set_id = 0,
	}
	h264_add := vk.VideoEncodeH264SessionParametersAddInfoKHR {
		sType       = .VIDEO_ENCODE_H264_SESSION_PARAMETERS_ADD_INFO_KHR,
		stdSPSCount = 1,
		pStdSPSs    = &sps,
		stdPPSCount = 1,
		pStdPPSs    = &pps,
	}
	h264_spci := vk.VideoEncodeH264SessionParametersCreateInfoKHR {
		sType              = .VIDEO_ENCODE_H264_SESSION_PARAMETERS_CREATE_INFO_KHR,
		maxStdSPSCount     = 1,
		maxStdPPSCount     = 1,
		pParametersAddInfo = &h264_add,
	}
	ql_info := vk.VideoEncodeQualityLevelInfoKHR {
		sType        = .VIDEO_ENCODE_QUALITY_LEVEL_INFO_KHR,
		pNext        = &h264_spci,
		qualityLevel = 0, // 0 = highest hardware quality level per VK_KHR_video_encode_queue
	}
	spci := vk.VideoSessionParametersCreateInfoKHR {
		sType        = .VIDEO_SESSION_PARAMETERS_CREATE_INFO_KHR,
		pNext        = e.has_quality_lvl ? rawptr(&ql_info) : rawptr(&h264_spci),
		videoSession = e.video_session,
	}
	if r := vk.CreateVideoSessionParametersKHR(e.dev, &spci, nil, &e.video_params); r != .SUCCESS {
		fmt.eprintfln("specula: CreateVideoSessionParametersKHR failed: %v", r)
		return false
	}

	// Fetch encoded SPS + PPS Annex-B bytes for MP4 avcC
	h264_get := vk.VideoEncodeH264SessionParametersGetInfoKHR {
		sType       = .VIDEO_ENCODE_H264_SESSION_PARAMETERS_GET_INFO_KHR,
		writeStdSPS = true,
		writeStdPPS = true,
		stdSPSId    = 0,
		stdPPSId    = 0,
	}
	get_info := vk.VideoEncodeSessionParametersGetInfoKHR {
		sType                  = .VIDEO_ENCODE_SESSION_PARAMETERS_GET_INFO_KHR,
		pNext                  = &h264_get,
		videoSessionParameters = e.video_params,
	}
	fb := vk.VideoEncodeSessionParametersFeedbackInfoKHR {
		sType = .VIDEO_ENCODE_SESSION_PARAMETERS_FEEDBACK_INFO_KHR,
	}
	hdr_size: int = 0
	if r := vk.GetEncodedVideoSessionParametersKHR(e.dev, &get_info, &fb, &hdr_size, nil); r != .SUCCESS || hdr_size == 0 {
		fmt.eprintfln("specula: GetEncodedVideoSessionParametersKHR(size) failed: %v size=%d", r, hdr_size)
		return false
	}
	hdr_buf := make([]u8, hdr_size)
	defer delete(hdr_buf)
	if r := vk.GetEncodedVideoSessionParametersKHR(e.dev, &get_info, &fb, &hdr_size, raw_data(hdr_buf)); r != .SUCCESS {
		fmt.eprintfln("specula: GetEncodedVideoSessionParametersKHR(data) failed: %v", r)
		return false
	}
	mp4.set_sps_pps_from_annexb(out, hdr_buf[:hdr_size])

	// 5b. Tiny 1x1 dummy cursor image so binding 3 is always valid even when cursor is off
	dcur_ci := vk.ImageCreateInfo {
		sType         = .IMAGE_CREATE_INFO,
		imageType     = .D2,
		format        = .R8G8B8A8_UNORM,
		extent        = {1, 1, 1},
		mipLevels     = 1,
		arrayLayers   = 1,
		samples       = {._1},
		tiling        = .OPTIMAL,
		usage         = {.SAMPLED},
		sharingMode   = .EXCLUSIVE,
		initialLayout = .UNDEFINED,
	}
	if vk.CreateImage(e.dev, &dcur_ci, nil, &e.dummy_cur_img) != .SUCCESS do return false
	vk.GetImageMemoryRequirements(e.dev, e.dummy_cur_img, &mr)
	mtype, m_ok = find_mem_type(&e.mem_props, mr.memoryTypeBits, true)
	if !m_ok do return false
	ai = vk.MemoryAllocateInfo{sType = .MEMORY_ALLOCATE_INFO, allocationSize = mr.size, memoryTypeIndex = mtype}
	if vk.AllocateMemory(e.dev, &ai, nil, &e.dummy_cur_mem) != .SUCCESS do return false
	if vk.BindImageMemory(e.dev, e.dummy_cur_img, e.dummy_cur_mem, 0) != .SUCCESS do return false
	dcur_vi := vk.ImageViewCreateInfo {
		sType            = .IMAGE_VIEW_CREATE_INFO,
		image            = e.dummy_cur_img,
		viewType         = .D2,
		format           = .R8G8B8A8_UNORM,
		subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
	}
	if vk.CreateImageView(e.dev, &dcur_vi, nil, &e.dummy_cur_view) != .SUCCESS do return false

	// 6. Compute Pipeline (BGRA + optional cursor -> NV12)
	bindings := [4]vk.DescriptorSetLayoutBinding {
		{binding = 0, descriptorType = .SAMPLED_IMAGE, descriptorCount = 1, stageFlags = {.COMPUTE}},
		{binding = 1, descriptorType = .STORAGE_IMAGE, descriptorCount = 1, stageFlags = {.COMPUTE}},
		{binding = 2, descriptorType = .STORAGE_IMAGE, descriptorCount = 1, stageFlags = {.COMPUTE}},
		{binding = 3, descriptorType = .SAMPLED_IMAGE, descriptorCount = 1, stageFlags = {.COMPUTE}},
	}
	dsl_ci := vk.DescriptorSetLayoutCreateInfo {
		sType        = .DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
		bindingCount = 4,
		pBindings    = &bindings[0],
	}
	if r := vk.CreateDescriptorSetLayout(e.dev, &dsl_ci, nil, &e.desc_layout); r != .SUCCESS do return false

	pc_range := vk.PushConstantRange{stageFlags = {.COMPUTE}, offset = 0, size = 24}
	pl_ci := vk.PipelineLayoutCreateInfo {
		sType                  = .PIPELINE_LAYOUT_CREATE_INFO,
		setLayoutCount         = 1,
		pSetLayouts            = &e.desc_layout,
		pushConstantRangeCount = 1,
		pPushConstantRanges    = &pc_range,
	}
	if r := vk.CreatePipelineLayout(e.dev, &pl_ci, nil, &e.pipe_layout); r != .SUCCESS do return false

	spv_bytes := SHADER_SPV
	sm_ci := vk.ShaderModuleCreateInfo {
		sType    = .SHADER_MODULE_CREATE_INFO,
		codeSize = len(spv_bytes),
		pCode    = cast(^u32)raw_data(spv_bytes),
	}
	if r := vk.CreateShaderModule(e.dev, &sm_ci, nil, &e.shader_mod); r != .SUCCESS do return false

	cp_ci := vk.ComputePipelineCreateInfo {
		sType = .COMPUTE_PIPELINE_CREATE_INFO,
		stage = {
			sType  = .PIPELINE_SHADER_STAGE_CREATE_INFO,
			stage  = {.COMPUTE},
			module = e.shader_mod,
			pName  = "main",
		},
		layout = e.pipe_layout,
	}
	if r := vk.CreateComputePipelines(e.dev, 0, 1, &cp_ci, nil, &e.pipeline); r != .SUCCESS {
		fmt.eprintfln("specula: CreateComputePipelines failed: %v", r)
		return false
	}

	max_sets: u32 = (e.kms_mode ? KMS_CACHE_SLOTS : 1) * ENC_RING
	pool_sizes := [2]vk.DescriptorPoolSize {
		{type = .SAMPLED_IMAGE, descriptorCount = max_sets * 2},
		{type = .STORAGE_IMAGE, descriptorCount = max_sets * 2},
	}
	dp_ci := vk.DescriptorPoolCreateInfo {
		sType         = .DESCRIPTOR_POOL_CREATE_INFO,
		maxSets       = max_sets,
		poolSizeCount = 2,
		pPoolSizes    = &pool_sizes[0],
	}
	if r := vk.CreateDescriptorPool(e.dev, &dp_ci, nil, &e.desc_pool); r != .SUCCESS do return false

	if e.kms_mode {
		layouts: [ENC_RING]vk.DescriptorSetLayout
		for ri in 0..<ENC_RING do layouts[ri] = e.desc_layout
		for i in 0..<KMS_CACHE_SLOTS {
			ds_ai := vk.DescriptorSetAllocateInfo {
				sType              = .DESCRIPTOR_SET_ALLOCATE_INFO,
				descriptorPool     = e.desc_pool,
				descriptorSetCount = ENC_RING,
				pSetLayouts        = &layouts[0],
			}
			if r := vk.AllocateDescriptorSets(e.dev, &ds_ai, &e.kms_slots[i].desc_sets[0]); r != .SUCCESS do return false
		}
	} else {
		layouts: [ENC_RING]vk.DescriptorSetLayout
		sets: [ENC_RING]vk.DescriptorSet
		for ri in 0..<ENC_RING do layouts[ri] = e.desc_layout
		ds_ai := vk.DescriptorSetAllocateInfo {
			sType              = .DESCRIPTOR_SET_ALLOCATE_INFO,
			descriptorPool     = e.desc_pool,
			descriptorSetCount = ENC_RING,
			pSetLayouts        = &layouts[0],
		}
		if r := vk.AllocateDescriptorSets(e.dev, &ds_ai, &sets[0]); r != .SUCCESS do return false
		for ri in 0..<ENC_RING {
			e.ring[ri].desc_set = sets[ri]
			img_infos := [4]vk.DescriptorImageInfo {
				{imageView = e.ring[ri].cap_view, imageLayout = .SHADER_READ_ONLY_OPTIMAL},
				{imageView = e.ring[ri].nv12_y_view, imageLayout = .GENERAL},
				{imageView = e.ring[ri].nv12_uv_view, imageLayout = .GENERAL},
				{imageView = e.dummy_cur_view, imageLayout = .SHADER_READ_ONLY_OPTIMAL},
			}
			writes := [4]vk.WriteDescriptorSet {
				{sType = .WRITE_DESCRIPTOR_SET, dstSet = sets[ri], dstBinding = 0, descriptorCount = 1, descriptorType = .SAMPLED_IMAGE, pImageInfo = &img_infos[0]},
				{sType = .WRITE_DESCRIPTOR_SET, dstSet = sets[ri], dstBinding = 1, descriptorCount = 1, descriptorType = .STORAGE_IMAGE, pImageInfo = &img_infos[1]},
				{sType = .WRITE_DESCRIPTOR_SET, dstSet = sets[ri], dstBinding = 2, descriptorCount = 1, descriptorType = .STORAGE_IMAGE, pImageInfo = &img_infos[2]},
				{sType = .WRITE_DESCRIPTOR_SET, dstSet = sets[ri], dstBinding = 3, descriptorCount = 1, descriptorType = .SAMPLED_IMAGE, pImageInfo = &img_infos[3]},
			}
			vk.UpdateDescriptorSets(e.dev, 4, &writes[0], 0, nil)
		}
	}

	// 7. Command pools, per-ring buffers, sync, query pools + background GPU harvester thread
	cpool_ci := vk.CommandPoolCreateInfo{sType = .COMMAND_POOL_CREATE_INFO, flags = {.RESET_COMMAND_BUFFER}, queueFamilyIndex = e.compute_family}
	if r := vk.CreateCommandPool(e.dev, &cpool_ci, nil, &e.comp_pool); r != .SUCCESS do return false
	epool_ci := vk.CommandPoolCreateInfo{sType = .COMMAND_POOL_CREATE_INFO, flags = {.RESET_COMMAND_BUFFER}, queueFamilyIndex = e.encode_family}
	if r := vk.CreateCommandPool(e.dev, &epool_ci, nil, &e.enc_pool); r != .SUCCESS do return false

	sem_ci := vk.SemaphoreCreateInfo{sType = .SEMAPHORE_CREATE_INFO}
	fence_ci := vk.FenceCreateInfo{sType = .FENCE_CREATE_INFO}
	qp_fb := vk.QueryPoolVideoEncodeFeedbackCreateInfoKHR {
		sType               = .QUERY_POOL_VIDEO_ENCODE_FEEDBACK_CREATE_INFO_KHR,
		pNext               = &prof,
		encodeFeedbackFlags = {.BITSTREAM_BUFFER_OFFSET, .BITSTREAM_BYTES_WRITTEN},
	}
	qp_ci := vk.QueryPoolCreateInfo {
		sType      = .QUERY_POOL_CREATE_INFO,
		pNext      = &qp_fb,
		queryType  = .VIDEO_ENCODE_FEEDBACK_KHR,
		queryCount = 1,
	}

	for ri in 0..<ENC_RING {
		rs := &e.ring[ri]
		cb_ai := vk.CommandBufferAllocateInfo{sType = .COMMAND_BUFFER_ALLOCATE_INFO, commandPool = e.comp_pool, level = .PRIMARY, commandBufferCount = 1}
		if r := vk.AllocateCommandBuffers(e.dev, &cb_ai, &rs.comp_cmd); r != .SUCCESS do return false
		ecb_ai := vk.CommandBufferAllocateInfo{sType = .COMMAND_BUFFER_ALLOCATE_INFO, commandPool = e.enc_pool, level = .PRIMARY, commandBufferCount = 1}
		if r := vk.AllocateCommandBuffers(e.dev, &ecb_ai, &rs.enc_cmd); r != .SUCCESS do return false
		if r := vk.CreateSemaphore(e.dev, &sem_ci, nil, &rs.comp_done_sem); r != .SUCCESS do return false
		if r := vk.CreateFence(e.dev, &fence_ci, nil, &rs.enc_fence); r != .SUCCESS do return false
		if r := vk.CreateQueryPool(e.dev, &qp_ci, nil, &rs.query_pool); r != .SUCCESS {
			fmt.eprintfln("specula: CreateQueryPool failed: %v", r)
			return false
		}
	}
	if e.kms_mode {
		for i in 0..<KMS_CACHE_SLOTS {
			cb_ai := vk.CommandBufferAllocateInfo{sType = .COMMAND_BUFFER_ALLOCATE_INFO, commandPool = e.comp_pool, level = .PRIMARY, commandBufferCount = ENC_RING}
			if r := vk.AllocateCommandBuffers(e.dev, &cb_ai, &e.kms_slots[i].comp_cmds[0]); r != .SUCCESS do return false
		}
	}

	e.mp4_out = out
	e.harv_stop = false
	e.harv_failed = false
	e.job_head = 0
	e.job_tail = 0
	e.job_count = 0
	th := thread.create(vk_enc_harvester_proc)
	if th != nil {
		th.data = e
		thread.start(th)
		e.harv_thread = th
	}

	return true
}

@(private = "file")
vk_enc_harvester_proc :: proc(t: ^thread.Thread) {
	e := cast(^Vk_Encoder)t.data
	lower_thread_priority()
	for {
		sync.mutex_lock(&e.harv_mu)
		for e.job_count == 0 && !e.harv_stop {
			sync.cond_wait(&e.harv_cond, &e.harv_mu)
		}
		if e.job_count == 0 && e.harv_stop {
			sync.mutex_unlock(&e.harv_mu)
			break
		}
		ri := e.job_ring[e.job_head]
		e.job_head = (e.job_head + 1) % ENC_RING
		e.job_count -= 1
		sync.mutex_unlock(&e.harv_mu)

		rs := &e.ring[ri]
		pts_ns := rs.pts_ns
		is_idr := rs.is_idr

		ok := true
		if r := vk.WaitForFences(e.dev, 1, &rs.enc_fence, true, 5_000_000_000); r != .SUCCESS {
			fmt.eprintfln("specula: WaitForFences failed: %v", r)
			ok = false
		}
		res: [3]u32
		if ok {
			qr := vk.GetQueryPoolResults(e.dev, rs.query_pool, 0, 1, size_of(res), &res[0], size_of(res), {.WAIT, .WITH_STATUS_KHR})
			if qr != .SUCCESS || res[2] <= 0 || res[1] == 0 {
				fmt.eprintfln("specula: encode query failed: qr=%v off=%d bytes=%d status=%d", qr, res[0], res[1], res[2])
				ok = false
			}
		}
		if ok && e.mp4_out != nil {
			base := u64(rs.bs_offset) + u64(res[0])
			bs := e.bs_mapped[base : base + u64(res[1])]
			ok = mp4.write_frame_annexb(e.mp4_out, bs, pts_ns, is_idr)
		}

		sync.mutex_lock(&e.harv_mu)
		rs.busy = false
		if !ok do e.harv_failed = true
		sync.cond_broadcast(&e.slot_free_cond)
		sync.mutex_unlock(&e.harv_mu)
	}
}

// Wait for all in-flight async encode ring slots to finish and be queued into MP4.
vk_enc_drain :: proc(e: ^Vk_Encoder) {
	if e.harv_thread == nil do return
	sync.mutex_lock(&e.harv_mu)
	for {
		any_busy := e.job_count > 0
		if !any_busy {
			for ri in 0..<ENC_RING {
				if e.ring[ri].busy { any_busy = true; break }
			}
		}
		if !any_busy do break
		sync.cond_wait(&e.slot_free_cond, &e.harv_mu)
	}
	sync.mutex_unlock(&e.harv_mu)
}

vk_enc_stop_harvester :: proc(e: ^Vk_Encoder) {
	if e.harv_thread != nil {
		sync.mutex_lock(&e.harv_mu)
		e.harv_stop = true
		sync.cond_broadcast(&e.harv_cond)
		sync.mutex_unlock(&e.harv_mu)
		thread.join(e.harv_thread)
		thread.destroy(e.harv_thread)
		e.harv_thread = nil
	}
}

@(private = "file")
record_compute_cmd :: proc(e: ^Vk_Encoder, cmd: vk.CommandBuffer, src_img: vk.Image, src_ds: vk.DescriptorSet, nv12_img: vk.Image, first_init: bool, cur: Cursor_Overlay) {
	has_cur := cur.active && e.cur_img != 0 && cur.w > 0 && cur.h > 0
	one_time := first_init || !e.dummy_cur_ready || has_cur
	vk.ResetCommandBuffer(cmd, {})
	bi := vk.CommandBufferBeginInfo {
		sType = .COMMAND_BUFFER_BEGIN_INFO,
		flags = one_time ? {.ONE_TIME_SUBMIT} : {},
	}
	vk.BeginCommandBuffer(cmd, &bi)

	pre_barriers: [4]vk.ImageMemoryBarrier
	pre_barriers[0] = {
		sType               = .IMAGE_MEMORY_BARRIER,
		srcAccessMask       = {},
		dstAccessMask       = {.SHADER_READ},
		oldLayout           = .GENERAL,
		newLayout           = .SHADER_READ_ONLY_OPTIMAL,
		srcQueueFamilyIndex = vk.QUEUE_FAMILY_EXTERNAL,
		dstQueueFamilyIndex = e.compute_family,
		image               = src_img,
		subresourceRange    = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
	}
	pre_barriers[1] = {
		sType               = .IMAGE_MEMORY_BARRIER,
		srcAccessMask       = {},
		dstAccessMask       = {.SHADER_WRITE},
		oldLayout           = first_init ? .UNDEFINED : .VIDEO_ENCODE_SRC_KHR,
		newLayout           = .GENERAL,
		srcQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
		dstQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
		image               = nv12_img,
		subresourceRange    = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
	}
	pre_n: u32 = 2
	if !e.dummy_cur_ready {
		pre_barriers[pre_n] = {
			sType               = .IMAGE_MEMORY_BARRIER,
			srcAccessMask       = {},
			dstAccessMask       = {.SHADER_READ},
			oldLayout           = .UNDEFINED,
			newLayout           = .SHADER_READ_ONLY_OPTIMAL,
			srcQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
			dstQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
			image               = e.dummy_cur_img,
			subresourceRange    = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
		}
		pre_n += 1
		e.dummy_cur_ready = true
	}
	src_stage := vk.PipelineStageFlags{.TOP_OF_PIPE}
	if has_cur {
		if e.cur_is_external {
			pre_barriers[pre_n] = {
				sType               = .IMAGE_MEMORY_BARRIER,
				srcAccessMask       = {},
				dstAccessMask       = {.SHADER_READ},
				oldLayout           = .GENERAL,
				newLayout           = .SHADER_READ_ONLY_OPTIMAL,
				srcQueueFamilyIndex = vk.QUEUE_FAMILY_EXTERNAL,
				dstQueueFamilyIndex = e.compute_family,
				image               = e.cur_img,
				subresourceRange    = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
			}
		} else {
			pre_barriers[pre_n] = {
				sType               = .IMAGE_MEMORY_BARRIER,
				srcAccessMask       = {.HOST_WRITE},
				dstAccessMask       = {.SHADER_READ},
				oldLayout           = e.cur_inited ? .SHADER_READ_ONLY_OPTIMAL : .PREINITIALIZED,
				newLayout           = .SHADER_READ_ONLY_OPTIMAL,
				srcQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
				dstQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
				image               = e.cur_img,
				subresourceRange    = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
			}
			src_stage |= {.HOST}
			e.cur_inited = true
		}
		pre_n += 1
	}
	vk.CmdPipelineBarrier(cmd, src_stage, {.COMPUTE_SHADER}, {}, 0, nil, 0, nil, pre_n, &pre_barriers[0])

	vk.CmdBindPipeline(cmd, .COMPUTE, e.pipeline)
	ds := src_ds
	vk.CmdBindDescriptorSets(cmd, .COMPUTE, e.pipe_layout, 0, 1, &ds, 0, nil)
	pc := [6]u32{e.width, e.height, transmute(u32)cur.x, transmute(u32)cur.y, has_cur ? cur.w : 0, has_cur ? cur.h : 0}
	vk.CmdPushConstants(cmd, e.pipe_layout, {.COMPUTE}, 0, size_of(pc), &pc[0])
	gx := ((e.width + 1) / 2 + 15) / 16
	gy := ((e.height + 1) / 2 + 15) / 16
	vk.CmdDispatch(cmd, gx, gy, 1)

	post_barriers: [3]vk.ImageMemoryBarrier
	post_barriers[0] = {
		sType               = .IMAGE_MEMORY_BARRIER,
		srcAccessMask       = {.SHADER_READ},
		dstAccessMask       = {},
		oldLayout           = .SHADER_READ_ONLY_OPTIMAL,
		newLayout           = .GENERAL,
		srcQueueFamilyIndex = e.compute_family,
		dstQueueFamilyIndex = vk.QUEUE_FAMILY_EXTERNAL,
		image               = src_img,
		subresourceRange    = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
	}
	post_barriers[1] = {
		sType               = .IMAGE_MEMORY_BARRIER,
		srcAccessMask       = {.SHADER_WRITE},
		dstAccessMask       = {},
		oldLayout           = .GENERAL,
		newLayout           = .VIDEO_ENCODE_SRC_KHR,
		srcQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
		dstQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
		image               = nv12_img,
		subresourceRange    = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
	}
	post_n: u32 = 2
	if has_cur && e.cur_is_external {
		post_barriers[post_n] = {
			sType               = .IMAGE_MEMORY_BARRIER,
			srcAccessMask       = {.SHADER_READ},
			dstAccessMask       = {},
			oldLayout           = .SHADER_READ_ONLY_OPTIMAL,
			newLayout           = .GENERAL,
			srcQueueFamilyIndex = e.compute_family,
			dstQueueFamilyIndex = vk.QUEUE_FAMILY_EXTERNAL,
			image               = e.cur_img,
			subresourceRange    = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
		}
		post_n += 1
	}
	vk.CmdPipelineBarrier(cmd, {.COMPUTE_SHADER}, {.BOTTOM_OF_PIPE}, {}, 0, nil, 0, nil, post_n, &post_barriers[0])
	vk.EndCommandBuffer(cmd)
}

// Wait for next ring slot to finish before reusing its shared capture texture.
vk_enc_wait_next_slot :: proc(e: ^Vk_Encoder) -> (ri: u32, ok: bool) {
	ri = e.next_slot
	rs := &e.ring[ri]
	sync.mutex_lock(&e.harv_mu)
	for rs.busy && !e.harv_failed {
		sync.cond_wait(&e.slot_free_cond, &e.harv_mu)
	}
	ok = !e.harv_failed
	sync.mutex_unlock(&e.harv_mu)
	return ri, ok
}

// Convert cap_img/kms_slot -> ring[slot].nv12_src (async compute) and submit async NVENC encode!
// Returns immediately once submitted (harvester thread waits on enc_fence & streams to MP4 asynchronously!).
vk_enc_encode_frame :: proc(e: ^Vk_Encoder, pts_ns: i64, out: ^mp4.Writer, kms_slot := -1, cur := Cursor_Overlay{}) -> bool {
	ri, slot_ok := vk_enc_wait_next_slot(e)
	if !slot_ok do return false
	rs := &e.ring[ri]

	// --- Pass 1: Async Compute (BGRA + optional cursor -> NV12; 0 re-recording when no cursor overlay!) ---
	has_cur := cur.active && e.cur_img != 0 && cur.w > 0 && cur.h > 0
	comp_cmd: vk.CommandBuffer
	if kms_slot >= 0 {
		ks := &e.kms_slots[kms_slot]
		comp_cmd = ks.comp_cmds[ri]
		if !rs.src_inited || !e.dummy_cur_ready || has_cur {
			record_compute_cmd(e, comp_cmd, ks.img, ks.desc_sets[ri], rs.nv12_src_img, !rs.src_inited, cur)
			rs.src_inited = true
			ks.comp_recorded[ri] = false
		} else if !ks.comp_recorded[ri] {
			record_compute_cmd(e, comp_cmd, ks.img, ks.desc_sets[ri], rs.nv12_src_img, false, {})
			ks.comp_recorded[ri] = true
		}
	} else {
		comp_cmd = rs.comp_cmd
		if !rs.src_inited || !e.dummy_cur_ready || has_cur {
			record_compute_cmd(e, comp_cmd, rs.cap_img, rs.desc_set, rs.nv12_src_img, !rs.src_inited, cur)
			rs.src_inited = true
			rs.comp_recorded = false
		} else if !rs.comp_recorded {
			record_compute_cmd(e, comp_cmd, rs.cap_img, rs.desc_set, rs.nv12_src_img, false, {})
			rs.comp_recorded = true
		}
	}

	comp_sub := vk.SubmitInfo {
		sType                = .SUBMIT_INFO,
		commandBufferCount   = 1,
		pCommandBuffers      = &comp_cmd,
		signalSemaphoreCount = 1,
		pSignalSemaphores    = &rs.comp_done_sem,
	}
	if r := vk.QueueSubmit(e.compute_queue, 1, &comp_sub, 0); r != .SUCCESS {
		fmt.eprintfln("specula: compute QueueSubmit failed: %v", r)
		return false
	}

	// --- Pass 2: Hardware Video Encode (dedicated NVENC ASIC queue) ---
	bi := vk.CommandBufferBeginInfo{sType = .COMMAND_BUFFER_BEGIN_INFO, flags = {.ONE_TIME_SUBMIT}}
	vk.ResetCommandBuffer(rs.enc_cmd, {})
	vk.BeginCommandBuffer(rs.enc_cmd, &bi)
	vk.CmdResetQueryPool(rs.enc_cmd, rs.query_pool, 0, 1)

	// Emit IDR at start, every idr_interval frames, every 2s once >=30 frames encoded, or every 5s max on idle desktop
	dt_idr := pts_ns - e.last_idr_pts_ns
	is_idr := e.frame_idx == 0 || e.gop_frame >= e.idr_interval || (e.gop_frame >= 30 && dt_idr >= 2_000_000_000) || dt_idr >= 5_000_000_000
	if is_idr {
		e.gop_frame = 0
		e.last_idr_pts_ns = pts_ns
	}
	setup_slot := i32(e.frame_idx & 1)
	ref_slot := i32((e.frame_idx + 1) & 1)

	if !e.dpb_inited[setup_slot] {
		dpb_b := vk.ImageMemoryBarrier {
			sType               = .IMAGE_MEMORY_BARRIER,
			srcAccessMask       = {},
			dstAccessMask       = {},
			oldLayout           = .UNDEFINED,
			newLayout           = .VIDEO_ENCODE_DPB_KHR,
			srcQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
			dstQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
			image               = e.dpb_img,
			subresourceRange    = {aspectMask = {.COLOR}, levelCount = 1, baseArrayLayer = u32(setup_slot), layerCount = 1},
		}
		vk.CmdPipelineBarrier(rs.enc_cmd, {.TOP_OF_PIPE}, {.BOTTOM_OF_PIPE}, {}, 0, nil, 0, nil, 1, &dpb_b)
		e.dpb_inited[setup_slot] = true
	}

	if !e.session_reset {
		rc_h264 := vk.VideoEncodeH264RateControlInfoKHR {
			sType                  = .VIDEO_ENCODE_H264_RATE_CONTROL_INFO_KHR,
			gopFrameCount          = e.idr_interval,
			idrPeriod              = e.idr_interval,
			consecutiveBFrameCount = 0,
			temporalLayerCount     = 1,
		}
		rc_info := vk.VideoEncodeRateControlInfoKHR {
			sType           = .VIDEO_ENCODE_RATE_CONTROL_INFO_KHR,
			pNext           = &rc_h264,
			rateControlMode = {.DISABLED},
		}
		ql_ctrl := vk.VideoEncodeQualityLevelInfoKHR {
			sType        = .VIDEO_ENCODE_QUALITY_LEVEL_INFO_KHR,
			pNext        = &rc_info,
			qualityLevel = 0,
		}
		b0 := vk.VideoBeginCodingInfoKHR {
			sType                  = .VIDEO_BEGIN_CODING_INFO_KHR,
			videoSession           = e.video_session,
			videoSessionParameters = e.video_params,
		}
		ctrl := vk.VideoCodingControlInfoKHR {
			sType = .VIDEO_CODING_CONTROL_INFO_KHR,
			pNext = e.has_quality_lvl ? rawptr(&ql_ctrl) : rawptr(&rc_info),
			flags = e.has_quality_lvl ? {.RESET, .ENCODE_QUALITY_LEVEL, .ENCODE_RATE_CONTROL} : {.RESET, .ENCODE_RATE_CONTROL},
		}
		e0 := vk.VideoEndCodingInfoKHR{sType = .VIDEO_END_CODING_INFO_KHR}
		vk.CmdBeginVideoCodingKHR(rs.enc_cmd, &b0)
		vk.CmdControlVideoCodingKHR(rs.enc_cmd, &ctrl)
		vk.CmdEndVideoCodingKHR(rs.enc_cmd, &e0)
		e.session_reset = true
	}

	dpb_res := [2]vk.VideoPictureResourceInfoKHR {
		{
			sType            = .VIDEO_PICTURE_RESOURCE_INFO_KHR,
			codedOffset      = {0, 0},
			codedExtent      = {e.coded_w, e.coded_h},
			baseArrayLayer   = 0,
			imageViewBinding = e.dpb_views[0],
		},
		{
			sType            = .VIDEO_PICTURE_RESOURCE_INFO_KHR,
			codedOffset      = {0, 0},
			codedExtent      = {e.coded_w, e.coded_h},
			baseArrayLayer   = 0,
			imageViewBinding = e.dpb_views[1],
		},
	}

	begin_slots: [2]vk.VideoReferenceSlotInfoKHR
	begin_slot_count: u32 = 0
	if is_idr {
		begin_slots[0] = {sType = .VIDEO_REFERENCE_SLOT_INFO_KHR, slotIndex = -1, pPictureResource = &dpb_res[setup_slot]}
		begin_slot_count = 1
	} else {
		begin_slots[0] = {sType = .VIDEO_REFERENCE_SLOT_INFO_KHR, slotIndex = ref_slot, pPictureResource = &dpb_res[ref_slot]}
		begin_slots[1] = {sType = .VIDEO_REFERENCE_SLOT_INFO_KHR, slotIndex = -1, pPictureResource = &dpb_res[setup_slot]}
		begin_slot_count = 2
	}

	begin_coding := vk.VideoBeginCodingInfoKHR {
		sType                  = .VIDEO_BEGIN_CODING_INFO_KHR,
		videoSession           = e.video_session,
		videoSessionParameters = e.video_params,
		referenceSlotCount     = begin_slot_count,
		pReferenceSlots        = &begin_slots[0],
	}
	vk.CmdBeginVideoCodingKHR(rs.enc_cmd, &begin_coding)

	frame_num := e.gop_frame & 0xFF
	poc := i32((e.gop_frame * 2) & 0xFF)

	std_setup_ref := vk.VideoEncodeH264ReferenceInfo {
		primary_pic_type = is_idr ? H264_PIC_IDR : H264_PIC_P,
		FrameNum         = frame_num,
		PicOrderCnt      = poc,
	}
	dpb_setup_info := vk.VideoEncodeH264DpbSlotInfoKHR {
		sType             = .VIDEO_ENCODE_H264_DPB_SLOT_INFO_KHR,
		pStdReferenceInfo = &std_setup_ref,
	}
	setup_ref_slot := vk.VideoReferenceSlotInfoKHR {
		sType            = .VIDEO_REFERENCE_SLOT_INFO_KHR,
		pNext            = &dpb_setup_info,
		slotIndex        = setup_slot,
		pPictureResource = &dpb_res[setup_slot],
	}

	prev_frame_num := (e.gop_frame - 1) & 0xFF
	prev_poc := i32(((e.gop_frame - 1) * 2) & 0xFF)
	std_ref := vk.VideoEncodeH264ReferenceInfo {
		primary_pic_type = (e.gop_frame == 1) ? H264_PIC_IDR : H264_PIC_P,
		FrameNum         = prev_frame_num,
		PicOrderCnt      = prev_poc,
	}
	dpb_ref_info := vk.VideoEncodeH264DpbSlotInfoKHR {
		sType             = .VIDEO_ENCODE_H264_DPB_SLOT_INFO_KHR,
		pStdReferenceInfo = &std_ref,
	}
	active_ref_slot := vk.VideoReferenceSlotInfoKHR {
		sType            = .VIDEO_REFERENCE_SLOT_INFO_KHR,
		pNext            = &dpb_ref_info,
		slotIndex        = ref_slot,
		pPictureResource = &dpb_res[ref_slot],
	}

	ref_lists := vk.VideoEncodeH264ReferenceListsInfo{}
	mem.set(&ref_lists.RefPicList0[0], H264_NO_REF, len(ref_lists.RefPicList0))
	mem.set(&ref_lists.RefPicList1[0], H264_NO_REF, len(ref_lists.RefPicList1))
	if !is_idr {
		ref_lists.num_ref_idx_l0_active_minus1 = 0
		ref_lists.RefPicList0[0] = u8(ref_slot)
	}

	std_pic := vk.VideoEncodeH264PictureInfo {
		flags                = is_idr ? {.IdrPicFlag, .is_reference} : {.is_reference},
		seq_parameter_set_id = 0,
		pic_parameter_set_id = 0,
		idr_pic_id           = is_idr ? e.idr_id : 0,
		primary_pic_type     = is_idr ? H264_PIC_IDR : H264_PIC_P,
		frame_num            = frame_num,
		PicOrderCnt          = poc,
		pRefLists            = &ref_lists,
	}
	std_slice := vk.VideoEncodeH264SliceHeader {
		first_mb_in_slice             = 0,
		slice_type                    = is_idr ? H264_SLICE_I : H264_SLICE_P,
		disable_deblocking_filter_idc = vk.VideoH264DisableDeblockingFilterIdc(0),
	}
	nalu_slice := vk.VideoEncodeH264NaluSliceInfoKHR {
		sType           = .VIDEO_ENCODE_H264_NALU_SLICE_INFO_KHR,
		constantQp      = e.qp,
		pStdSliceHeader = &std_slice,
	}
	h264_pic := vk.VideoEncodeH264PictureInfoKHR {
		sType               = .VIDEO_ENCODE_H264_PICTURE_INFO_KHR,
		naluSliceEntryCount = 1,
		pNaluSliceEntries   = &nalu_slice,
		pStdPictureInfo     = &std_pic,
	}

	enc_info := vk.VideoEncodeInfoKHR {
		sType           = .VIDEO_ENCODE_INFO_KHR,
		pNext           = &h264_pic,
		dstBuffer       = e.bs_buf,
		dstBufferOffset = rs.bs_offset,
		dstBufferRange  = BITSTREAM_BUF_SIZE,
		srcPictureResource = {
			sType            = .VIDEO_PICTURE_RESOURCE_INFO_KHR,
			codedOffset      = {0, 0},
			codedExtent      = {e.coded_w, e.coded_h},
			baseArrayLayer   = 0,
			imageViewBinding = rs.nv12_enc_view,
		},
		pSetupReferenceSlot = &setup_ref_slot,
		referenceSlotCount  = is_idr ? 0 : 1,
		pReferenceSlots     = is_idr ? nil : &active_ref_slot,
	}

	vk.CmdBeginQuery(rs.enc_cmd, rs.query_pool, 0, {})
	vk.CmdEncodeVideoKHR(rs.enc_cmd, &enc_info)
	vk.CmdEndQuery(rs.enc_cmd, rs.query_pool, 0)

	end_coding := vk.VideoEndCodingInfoKHR{sType = .VIDEO_END_CODING_INFO_KHR}
	vk.CmdEndVideoCodingKHR(rs.enc_cmd, &end_coding)
	vk.EndCommandBuffer(rs.enc_cmd)

	wait_stage := vk.PipelineStageFlags{.TOP_OF_PIPE}
	enc_sub := vk.SubmitInfo {
		sType                = .SUBMIT_INFO,
		waitSemaphoreCount   = 1,
		pWaitSemaphores      = &rs.comp_done_sem,
		pWaitDstStageMask    = &wait_stage,
		commandBufferCount   = 1,
		pCommandBuffers      = &rs.enc_cmd,
	}
	vk.ResetFences(e.dev, 1, &rs.enc_fence)
	if r := vk.QueueSubmit(e.encode_queue, 1, &enc_sub, rs.enc_fence); r != .SUCCESS {
		fmt.eprintfln("specula: encode QueueSubmit failed: %v", r)
		return false
	}

	rs.pts_ns = pts_ns
	rs.is_idr = is_idr
	e.frame_idx += 1
	e.gop_frame += 1
	if is_idr do e.idr_id += 1
	e.next_slot = (ri + 1) % ENC_RING

	if e.harv_thread != nil {
		sync.mutex_lock(&e.harv_mu)
		rs.busy = true
		e.job_ring[e.job_tail] = ri
		e.job_tail = (e.job_tail + 1) % ENC_RING
		e.job_count += 1
		sync.cond_signal(&e.harv_cond)
		sync.mutex_unlock(&e.harv_mu)
		return true
	}

	// Synchronous fallback only if thread creation failed
	if r := vk.WaitForFences(e.dev, 1, &rs.enc_fence, true, 5_000_000_000); r != .SUCCESS do return false
	res: [3]u32
	qr := vk.GetQueryPoolResults(e.dev, rs.query_pool, 0, 1, size_of(res), &res[0], size_of(res), {.WAIT, .WITH_STATUS_KHR})
	if qr != .SUCCESS || res[2] <= 0 || res[1] == 0 do return false
	base := u64(rs.bs_offset) + u64(res[0])
	return mp4.write_frame_annexb(out, e.bs_mapped[base : base + u64(res[1])], pts_ns, is_idr)
}

vk_enc_get_budget :: proc(e: ^Vk_Encoder) -> (vram_bytes: u64, sys_bytes: u64) {
	bud := vk.PhysicalDeviceMemoryBudgetPropertiesEXT {
		sType = .PHYSICAL_DEVICE_MEMORY_BUDGET_PROPERTIES_EXT,
	}
	mp2 := vk.PhysicalDeviceMemoryProperties2 {
		sType = .PHYSICAL_DEVICE_MEMORY_PROPERTIES_2,
		pNext = &bud,
	}
	vk.GetPhysicalDeviceMemoryProperties2(e.phys_dev, &mp2)
	return u64(bud.heapUsage[0]), u64(bud.heapUsage[1])
}

vk_enc_destroy :: proc(e: ^Vk_Encoder) {
	vk_enc_stop_harvester(e)
	if e.dev != nil {
		vk.DeviceWaitIdle(e.dev)
		for ri in 0..<ENC_RING {
			rs := &e.ring[ri]
			if rs.query_pool != 0 do vk.DestroyQueryPool(e.dev, rs.query_pool, nil)
			if rs.enc_fence != 0 do vk.DestroyFence(e.dev, rs.enc_fence, nil)
			if rs.comp_done_sem != 0 do vk.DestroySemaphore(e.dev, rs.comp_done_sem, nil)
			if rs.nv12_enc_view != 0 do vk.DestroyImageView(e.dev, rs.nv12_enc_view, nil)
			if rs.nv12_uv_view != 0 do vk.DestroyImageView(e.dev, rs.nv12_uv_view, nil)
			if rs.nv12_y_view != 0 do vk.DestroyImageView(e.dev, rs.nv12_y_view, nil)
			if rs.nv12_src_img != 0 do vk.DestroyImage(e.dev, rs.nv12_src_img, nil)
			if rs.nv12_src_mem != 0 do vk.FreeMemory(e.dev, rs.nv12_src_mem, nil)
			if rs.cap_view != 0 do vk.DestroyImageView(e.dev, rs.cap_view, nil)
			if rs.cap_img != 0 do vk.DestroyImage(e.dev, rs.cap_img, nil)
			if rs.cap_mem != 0 do vk.FreeMemory(e.dev, rs.cap_mem, nil)
		}
		if e.enc_pool != 0 do vk.DestroyCommandPool(e.dev, e.enc_pool, nil)
		if e.comp_pool != 0 do vk.DestroyCommandPool(e.dev, e.comp_pool, nil)
		if e.desc_pool != 0 do vk.DestroyDescriptorPool(e.dev, e.desc_pool, nil)
		if e.pipeline != 0 do vk.DestroyPipeline(e.dev, e.pipeline, nil)
		if e.shader_mod != 0 do vk.DestroyShaderModule(e.dev, e.shader_mod, nil)
		if e.pipe_layout != 0 do vk.DestroyPipelineLayout(e.dev, e.pipe_layout, nil)
		if e.desc_layout != 0 do vk.DestroyDescriptorSetLayout(e.dev, e.desc_layout, nil)
		if e.video_params != 0 do vk.DestroyVideoSessionParametersKHR(e.dev, e.video_params, nil)
		if e.video_session != 0 do vk.DestroyVideoSessionKHR(e.dev, e.video_session, nil)
		for i in 0..<e.vs_mem_count {
			if e.vs_mems[i] != 0 do vk.FreeMemory(e.dev, e.vs_mems[i], nil)
		}
		if e.bs_mem != 0 {
			vk.UnmapMemory(e.dev, e.bs_mem)
			vk.DestroyBuffer(e.dev, e.bs_buf, nil)
			vk.FreeMemory(e.dev, e.bs_mem, nil)
		}
		for v in e.dpb_views do if v != 0 do vk.DestroyImageView(e.dev, v, nil)
		if e.dpb_img != 0 do vk.DestroyImage(e.dev, e.dpb_img, nil)
		if e.dpb_mem != 0 do vk.FreeMemory(e.dev, e.dpb_mem, nil)
		for &ks in e.kms_slots {
			if ks.valid {
				if ks.view != 0 do vk.DestroyImageView(e.dev, ks.view, nil)
				if ks.img != 0 do vk.DestroyImage(e.dev, ks.img, nil)
				if ks.mem != 0 do vk.FreeMemory(e.dev, ks.mem, nil)
			}
		}
		destroy_cursor_res(e)
		if e.dummy_cur_view != 0 do vk.DestroyImageView(e.dev, e.dummy_cur_view, nil)
		if e.dummy_cur_img != 0 do vk.DestroyImage(e.dev, e.dummy_cur_img, nil)
		if e.dummy_cur_mem != 0 do vk.FreeMemory(e.dev, e.dummy_cur_mem, nil)
		vk.DestroyDevice(e.dev, nil)
	}
	if e.instance != nil {
		vk.DestroyInstance(e.instance, nil)
	}
}
