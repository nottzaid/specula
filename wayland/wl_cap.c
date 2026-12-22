#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <errno.h>
#include <wayland-client.h>
#include "ext-image-copy-capture-v1.h"
#include "ext-image-capture-source-v1.h"
#include "linux-dmabuf-v1.h"

#define MAX_MODS 32

typedef struct wl_cap {
    struct wl_display *dpy;
    struct wl_registry *reg;
    struct ext_image_copy_capture_manager_v1 *cap_mgr;
    struct ext_output_image_capture_source_manager_v1 *out_src_mgr;
    struct zwp_linux_dmabuf_v1 *dmabuf;

    char want_output[128];
    struct wl_output *target_out;
    struct wl_output *first_out;

    struct ext_image_capture_source_v1 *src;
    struct ext_image_copy_capture_session_v1 *sess;
    struct wl_buffer *buf;
    struct ext_image_copy_capture_frame_v1 *cur_frame;

    uint32_t width;
    uint32_t height;
    uint32_t refresh_hz;
    uint32_t drm_fmt;
    uint64_t mods[MAX_MODS];
    uint32_t nmods;
    int got_done;
    int stopped;

    int frame_state; // 0=pending, 1=ready, -1=failed
    uint32_t fail_reason;
    int64_t pts_ns;
} wl_cap;

static void out_geometry(void *d, struct wl_output *o, int32_t x, int32_t y, int32_t pw, int32_t ph, int32_t sp, const char *mk, const char *md, int32_t tr) {}
static void out_mode(void *d, struct wl_output *o, uint32_t fl, int32_t w, int32_t h, int32_t r) {
    wl_cap *c = d;
    if ((fl & WL_OUTPUT_MODE_CURRENT) && r > 0) {
        if (o == c->target_out || (!c->target_out && o == c->first_out) || c->refresh_hz == 0) {
            c->refresh_hz = (uint32_t)((r + 500) / 1000);
        }
    }
}
static void out_done(void *d, struct wl_output *o) {}
static void out_scale(void *d, struct wl_output *o, int32_t f) {}
static void out_name(void *d, struct wl_output *o, const char *name) {
    wl_cap *c = d;
    if (!c->first_out) c->first_out = o;
    if (c->want_output[0] && strcmp(name, c->want_output) == 0) {
        c->target_out = o;
    }
}
static void out_desc(void *d, struct wl_output *o, const char *desc) {}
static const struct wl_output_listener out_l = { out_geometry, out_mode, out_done, out_scale, out_name, out_desc };

static void reg_global(void *d, struct wl_registry *r, uint32_t id, const char *iface, uint32_t ver) {
    wl_cap *c = d;
    if (strcmp(iface, ext_image_copy_capture_manager_v1_interface.name) == 0)
        c->cap_mgr = wl_registry_bind(r, id, &ext_image_copy_capture_manager_v1_interface, 1);
    else if (strcmp(iface, ext_output_image_capture_source_manager_v1_interface.name) == 0)
        c->out_src_mgr = wl_registry_bind(r, id, &ext_output_image_capture_source_manager_v1_interface, 1);
    else if (strcmp(iface, zwp_linux_dmabuf_v1_interface.name) == 0)
        c->dmabuf = wl_registry_bind(r, id, &zwp_linux_dmabuf_v1_interface, ver < 4 ? ver : 4);
    else if (strcmp(iface, wl_output_interface.name) == 0) {
        struct wl_output *o = wl_registry_bind(r, id, &wl_output_interface, ver < 4 ? ver : 4);
        wl_output_add_listener(o, &out_l, c);
    }
}
static void reg_remove(void *d, struct wl_registry *r, uint32_t id) {}
static const struct wl_registry_listener reg_l = { reg_global, reg_remove };

static void sess_size(void *d, struct ext_image_copy_capture_session_v1 *s, uint32_t w, uint32_t h) {
    wl_cap *c = d; c->width = w; c->height = h;
}
static void sess_shm(void *d, struct ext_image_copy_capture_session_v1 *s, uint32_t fmt) {}
static void sess_dmabuf_dev(void *d, struct ext_image_copy_capture_session_v1 *s, struct wl_array *dev) {}
static void sess_dmabuf_fmt(void *d, struct ext_image_copy_capture_session_v1 *s, uint32_t fmt, struct wl_array *mods) {
    wl_cap *c = d;
    // Prefer XR24 (0x34325258), AR24 (0x34325241), XB24 (0x34324258), AB24 (0x34324241)
    int is_good = (fmt == 0x34325258 || fmt == 0x34325241 || fmt == 0x34324258 || fmt == 0x34324241);
    if (!is_good) return;
    if (c->drm_fmt == 0x34325258) return; // already got XR24
    c->drm_fmt = fmt;
    c->nmods = 0;
    uint64_t *m = mods->data;
    size_t cnt = mods->size / sizeof(uint64_t);
    for (size_t i = 0; i < cnt && c->nmods < MAX_MODS; i++) {
        c->mods[c->nmods++] = m[i];
    }
}
static void sess_done(void *d, struct ext_image_copy_capture_session_v1 *s) { ((wl_cap*)d)->got_done = 1; }
static void sess_stopped(void *d, struct ext_image_copy_capture_session_v1 *s) { ((wl_cap*)d)->stopped = 1; }
static const struct ext_image_copy_capture_session_v1_listener sess_l = {
    sess_size, sess_shm, sess_dmabuf_dev, sess_dmabuf_fmt, sess_done, sess_stopped
};

static void frame_transform(void *d, struct ext_image_copy_capture_frame_v1 *f, uint32_t t) {}
static void frame_damage(void *d, struct ext_image_copy_capture_frame_v1 *f, int32_t x, int32_t y, int32_t w, int32_t h) {}
static void frame_ptime(void *d, struct ext_image_copy_capture_frame_v1 *f, uint32_t hi, uint32_t lo, uint32_t ns) {
    wl_cap *c = d;
    uint64_t sec = ((uint64_t)hi << 32) | (uint64_t)lo;
    c->pts_ns = (int64_t)(sec * 1000000000ULL + (uint64_t)ns);
}
static void frame_ready(void *d, struct ext_image_copy_capture_frame_v1 *f) { ((wl_cap*)d)->frame_state = 1; }
static void frame_failed(void *d, struct ext_image_copy_capture_frame_v1 *f, uint32_t reason) {
    wl_cap *c = d;
    c->frame_state = -1;
    c->fail_reason = reason;
}
static const struct ext_image_copy_capture_frame_v1_listener frame_l = {
    frame_transform, frame_damage, frame_ptime, frame_ready, frame_failed
};

typedef struct wl_cap_info {
    uint32_t width;
    uint32_t height;
    uint32_t refresh_hz;
    uint32_t drm_fmt;
    uint32_t nmods;
    uint64_t mods[MAX_MODS];
} wl_cap_info;

wl_cap *wl_cap_open(const char *output_name, int paint_cursor, wl_cap_info *out_info) {
    wl_cap *c = calloc(1, sizeof(*c));
    if (!c) return NULL;
    if (output_name) snprintf(c->want_output, sizeof(c->want_output), "%s", output_name);

    c->dpy = wl_display_connect(NULL);
    if (!c->dpy) { fprintf(stderr, "specula: wl_display_connect failed\n"); free(c); return NULL; }
    c->reg = wl_display_get_registry(c->dpy);
    wl_registry_add_listener(c->reg, &reg_l, c);
    wl_display_roundtrip(c->dpy);
    wl_display_roundtrip(c->dpy);

    if (!c->cap_mgr || !c->dmabuf) {
        fprintf(stderr, "specula: missing Wayland ext-image-copy-capture or linux-dmabuf\n");
        wl_display_disconnect(c->dpy); free(c); return NULL;
    }

    struct wl_output *o = c->target_out ? c->target_out : c->first_out;
    if (!c->out_src_mgr || !o) {
        fprintf(stderr, "specula: output '%s' not found\n", c->want_output);
        wl_display_disconnect(c->dpy); free(c); return NULL;
    }
    c->src = ext_output_image_capture_source_manager_v1_create_source(c->out_src_mgr, o);

    uint32_t opts = paint_cursor ? EXT_IMAGE_COPY_CAPTURE_MANAGER_V1_OPTIONS_PAINT_CURSORS : 0;
    c->sess = ext_image_copy_capture_manager_v1_create_session(c->cap_mgr, c->src, opts);
    ext_image_copy_capture_session_v1_add_listener(c->sess, &sess_l, c);
    while (!c->got_done && !c->stopped) {
        if (wl_display_dispatch(c->dpy) < 0) break;
    }
    if (!c->got_done || c->width == 0 || c->height == 0 || c->nmods == 0) {
        fprintf(stderr, "specula: capture session init failed (w=%u h=%u nmods=%u)\n", c->width, c->height, c->nmods);
        wl_display_disconnect(c->dpy); free(c); return NULL;
    }

    out_info->width = c->width;
    out_info->height = c->height;
    out_info->refresh_hz = c->refresh_hz ? c->refresh_hz : 60;
    out_info->drm_fmt = c->drm_fmt;
    out_info->nmods = c->nmods;
    memcpy(out_info->mods, c->mods, c->nmods * sizeof(uint64_t));
    return c;
}

int wl_cap_attach_dmabuf(wl_cap *c, int fd, uint32_t stride, uint32_t offset, uint64_t mod) {
    struct zwp_linux_buffer_params_v1 *params = zwp_linux_dmabuf_v1_create_params(c->dmabuf);
    zwp_linux_buffer_params_v1_add(params, fd, 0, offset, stride, (uint32_t)(mod >> 32), (uint32_t)(mod & 0xffffffffu));
    c->buf = zwp_linux_buffer_params_v1_create_immed(params, c->width, c->height, c->drm_fmt, 0);
    zwp_linux_buffer_params_v1_destroy(params);
    close(fd);
    wl_display_roundtrip(c->dpy);
    return c->buf ? 0 : -1;
}

int wl_cap_request_frame(wl_cap *c) {
    if (c->cur_frame) {
        ext_image_copy_capture_frame_v1_destroy(c->cur_frame);
        c->cur_frame = NULL;
    }
    c->frame_state = 0;
    c->pts_ns = 0;
    c->cur_frame = ext_image_copy_capture_session_v1_create_frame(c->sess);
    ext_image_copy_capture_frame_v1_add_listener(c->cur_frame, &frame_l, c);
    ext_image_copy_capture_frame_v1_attach_buffer(c->cur_frame, c->buf);
    ext_image_copy_capture_frame_v1_damage_buffer(c->cur_frame, 0, 0, c->width, c->height);
    ext_image_copy_capture_frame_v1_capture(c->cur_frame);
    return wl_display_flush(c->dpy) < 0 ? -1 : 0;
}

int wl_cap_fd(wl_cap *c) {
    return wl_display_get_fd(c->dpy);
}

int wl_cap_prepare_read(wl_cap *c) {
    while (wl_display_prepare_read(c->dpy) != 0) {
        if (wl_display_dispatch_pending(c->dpy) < 0) return -1;
    }
    if (wl_display_flush(c->dpy) < 0 && errno != EAGAIN) {
        wl_display_cancel_read(c->dpy);
        return -1;
    }
    return 0;
}

void wl_cap_cancel_read(wl_cap *c) {
    wl_display_cancel_read(c->dpy);
}

int wl_cap_read_and_dispatch(wl_cap *c, int64_t *out_pts_ns, uint32_t *out_fail_reason) {
    if (wl_display_read_events(c->dpy) < 0) return -2;
    if (wl_display_dispatch_pending(c->dpy) < 0) return -2;
    if (c->stopped) return -2;
    if (c->frame_state == 1) {
        *out_pts_ns = c->pts_ns;
        return 1;
    }
    if (c->frame_state < 0) {
        *out_fail_reason = c->fail_reason;
        return -1;
    }
    return 0;
}

int wl_cap_check_pending(wl_cap *c, int64_t *out_pts_ns, uint32_t *out_fail_reason) {
    if (c->stopped) return -2;
    if (c->frame_state == 1) {
        *out_pts_ns = c->pts_ns;
        return 1;
    }
    if (c->frame_state < 0) {
        *out_fail_reason = c->fail_reason;
        return -1;
    }
    return 0;
}

void wl_cap_close(wl_cap *c) {
    if (!c) return;
    if (c->cur_frame) ext_image_copy_capture_frame_v1_destroy(c->cur_frame);
    if (c->buf) wl_buffer_destroy(c->buf);
    if (c->sess) ext_image_copy_capture_session_v1_destroy(c->sess);
    if (c->src) ext_image_capture_source_v1_destroy(c->src);
    if (c->dpy) wl_display_disconnect(c->dpy);
    free(c);
}
