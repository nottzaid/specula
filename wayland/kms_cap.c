#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <sys/ioctl.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

typedef struct kms_cap {
    int fd;
    uint32_t crtc_id;
    uint32_t crtc_idx;
    uint32_t plane_id;
    uint32_t width;
    uint32_t height;
    uint32_t refresh_hz;
    uint32_t drm_fmt;
    uint64_t modifier;
} kms_cap;

typedef struct kms_info {
    uint32_t width;
    uint32_t height;
    uint32_t refresh_hz;
    uint32_t drm_fmt;
    uint64_t modifier;
} kms_info;

typedef struct kms_fb_export {
    uint32_t fb_id;
    uint32_t width;
    uint32_t height;
    uint32_t drm_fmt;
    uint64_t modifier;
    uint32_t pitch;
    uint32_t offset;
    int dmabuf_fd;
} kms_fb_export;

static const char *conn_type_name(uint32_t type) {
    switch (type) {
    case DRM_MODE_CONNECTOR_VGA:         return "VGA";
    case DRM_MODE_CONNECTOR_DVII:        return "DVI-I";
    case DRM_MODE_CONNECTOR_DVID:        return "DVI-D";
    case DRM_MODE_CONNECTOR_DVIA:        return "DVI-A";
    case DRM_MODE_CONNECTOR_DisplayPort: return "DP";
    case DRM_MODE_CONNECTOR_HDMIA:       return "HDMI-A";
    case DRM_MODE_CONNECTOR_HDMIB:       return "HDMI-B";
    case DRM_MODE_CONNECTOR_eDP:         return "eDP";
    case DRM_MODE_CONNECTOR_DSI:         return "DSI";
    default:                             return "Unknown";
    }
}

static void close_gem_handle(int fd, uint32_t handle) {
    if (!handle) return;
    struct drm_gem_close arg = { .handle = handle };
    ioctl(fd, DRM_IOCTL_GEM_CLOSE, &arg);
}

static int plane_is_primary(int fd, uint32_t plane_id) {
    drmModeObjectProperties *props = drmModeObjectGetProperties(fd, plane_id, DRM_MODE_OBJECT_PLANE);
    if (!props) return 0;
    int is_primary = 0;
    for (uint32_t j = 0; j < props->count_props && !is_primary; j++) {
        drmModePropertyRes *pr = drmModeGetProperty(fd, props->props[j]);
        if (!pr) continue;
        if (strcmp(pr->name, "type") == 0 && props->prop_values[j] == DRM_PLANE_TYPE_PRIMARY) {
            is_primary = 1;
        }
        drmModeFreeProperty(pr);
    }
    drmModeFreeObjectProperties(props);
    return is_primary;
}

static uint32_t discover_primary_plane_id(int fd, uint32_t crtc_id, uint32_t crtc_idx) {
    drmModePlaneRes *pres = drmModeGetPlaneResources(fd);
    if (!pres) return 0;
    uint32_t found_plane = 0;
    uint32_t crtc_bit = 1u << crtc_idx;
    for (uint32_t i = 0; i < pres->count_planes && !found_plane; i++) {
        drmModePlane *p = drmModeGetPlane(fd, pres->planes[i]);
        if (!p) continue;
        int eligible = (p->possible_crtcs & crtc_bit) && (p->crtc_id == crtc_id || p->crtc_id == 0);
        if (eligible && plane_is_primary(fd, p->plane_id)) {
            found_plane = p->plane_id;
        }
        drmModeFreePlane(p);
    }
    drmModeFreePlaneResources(pres);
    return found_plane;
}

static uint32_t find_primary_plane_fb(int fd, uint32_t crtc_id, uint32_t *out_plane_id) {
    // Raw stack ioctl: 0 malloc/free calls per vblank (vs drmModeGetCrtc heap churn 60x/sec)!
    struct drm_mode_crtc crtc;
    memset(&crtc, 0, sizeof(crtc));
    crtc.crtc_id = crtc_id;
    if (ioctl(fd, DRM_IOCTL_MODE_GETCRTC, &crtc) == 0 && crtc.fb_id != 0) {
        return crtc.fb_id;
    }
    if (out_plane_id && *out_plane_id) {
        struct drm_mode_get_plane plane;
        memset(&plane, 0, sizeof(plane));
        plane.plane_id = *out_plane_id;
        if (ioctl(fd, DRM_IOCTL_MODE_GETPLANE, &plane) == 0 && plane.fb_id != 0) {
            return plane.fb_id;
        }
    }
    return 0;
}

static int find_active_crtc(int fd, drmModeRes *res, const char *want_output,
                            uint32_t *out_crtc, uint32_t *out_idx,
                            uint32_t *out_w, uint32_t *out_h, uint32_t *out_hz) {
    for (int ci = 0; ci < res->count_connectors; ci++) {
        drmModeConnector *conn = drmModeGetConnector(fd, res->connectors[ci]);
        if (!conn) continue;

        int connected = (conn->connection == DRM_MODE_CONNECTED && conn->encoder_id != 0);
        uint32_t enc_id = conn->encoder_id;
        char cname[64];
        snprintf(cname, sizeof(cname), "%s-%u", conn_type_name(conn->connector_type), conn->connector_type_id);
        drmModeFreeConnector(conn);
        if (!connected) continue;
        if (want_output && want_output[0] && strcmp(cname, want_output) != 0) continue;

        drmModeEncoder *enc = drmModeGetEncoder(fd, enc_id);
        if (!enc) continue;
        uint32_t crtc_id = enc->crtc_id;
        drmModeFreeEncoder(enc);
        if (!crtc_id) continue;

        for (int k = 0; k < res->count_crtcs; k++) {
            if (res->crtcs[k] != crtc_id) continue;
            drmModeCrtc *crtc = drmModeGetCrtc(fd, crtc_id);
            if (!crtc) break;
            int valid = crtc->mode_valid;
            if (valid) {
                *out_crtc = crtc_id;
                *out_idx = (uint32_t)k;
                *out_w = crtc->width;
                *out_h = crtc->height;
                *out_hz = crtc->mode.vrefresh ? crtc->mode.vrefresh : 60;
            }
            drmModeFreeCrtc(crtc);
            if (valid) return 1;
            break;
        }
    }
    return 0;
}

kms_cap *kms_cap_open(const char *want_output, kms_info *out_info) {
    char devpath[64];
    for (int card = 0; card < 8; card++) {
        snprintf(devpath, sizeof(devpath), "/dev/dri/card%d", card);
        int fd = open(devpath, O_RDONLY | O_CLOEXEC);
        if (fd < 0) continue;

        drmSetClientCap(fd, DRM_CLIENT_CAP_UNIVERSAL_PLANES, 1);
        drmSetClientCap(fd, DRM_CLIENT_CAP_ATOMIC, 1);

        drmModeRes *res = drmModeGetResources(fd);
        if (!res) { close(fd); continue; }

        uint32_t chosen_crtc = 0, chosen_idx = 0;
        uint32_t chosen_w = 0, chosen_h = 0, chosen_hz = 60;
        int found = find_active_crtc(fd, res, want_output, &chosen_crtc, &chosen_idx, &chosen_w, &chosen_h, &chosen_hz);
        drmModeFreeResources(res);

        if (!found) { close(fd); continue; }

        uint32_t primary_plane = discover_primary_plane_id(fd, chosen_crtc, chosen_idx);

        // Test if we actually have CAP_SYS_ADMIN + PRIME export on this CRTC's FB!
        uint32_t fb_id = find_primary_plane_fb(fd, chosen_crtc, &primary_plane);
        if (!fb_id) { close(fd); continue; }

        drmModeFB2 *fb2 = drmModeGetFB2(fd, fb_id);
        if (!fb2 || fb2->handles[0] == 0) {
            if (fb2) {
                // Hardware CRTC exists, only CAP_SYS_ADMIN is missing!
                out_info->width = chosen_w;
                out_info->height = chosen_h;
                out_info->refresh_hz = chosen_hz;
                out_info->drm_fmt = 0xFFFFFFFFu; // sentinel: needs CAP_SYS_ADMIN
                drmModeFreeFB2(fb2);
            }
            close(fd);
            return NULL;
        }

        int test_fd = -1;
        int pr = drmPrimeHandleToFD(fd, fb2->handles[0], O_CLOEXEC, &test_fd);
        close_gem_handle(fd, fb2->handles[0]);
        if (pr != 0 || test_fd < 0) {
            drmModeFreeFB2(fb2);
            close(fd);
            return NULL;
        }
        close(test_fd);

        kms_cap *c = calloc(1, sizeof(*c));
        c->fd = fd;
        c->crtc_id = chosen_crtc;
        c->crtc_idx = chosen_idx;
        c->plane_id = primary_plane;
        c->width = chosen_w;
        c->height = chosen_h;
        c->refresh_hz = chosen_hz;
        c->drm_fmt = fb2->pixel_format;
        c->modifier = (fb2->flags & DRM_MODE_FB_MODIFIERS) ? fb2->modifier : 0;
        drmModeFreeFB2(fb2);

        out_info->width = c->width;
        out_info->height = c->height;
        out_info->refresh_hz = c->refresh_hz;
        out_info->drm_fmt = c->drm_fmt;
        out_info->modifier = c->modifier;
        return c;
    }
    return NULL;
}

uint32_t kms_cap_current_fb_id(kms_cap *c) {
    return find_primary_plane_fb(c->fd, c->crtc_id, &c->plane_id);
}

int kms_cap_export_fb(kms_cap *c, uint32_t fb_id, kms_fb_export *out) {
    drmModeFB2 *fb2 = drmModeGetFB2(c->fd, fb_id);
    if (!fb2 || fb2->handles[0] == 0) {
        if (fb2) drmModeFreeFB2(fb2);
        return -1;
    }
    int dmabuf_fd = -1;
    int pr = drmPrimeHandleToFD(c->fd, fb2->handles[0], O_CLOEXEC, &dmabuf_fd);
    close_gem_handle(c->fd, fb2->handles[0]);
    if (pr != 0 || dmabuf_fd < 0) {
        drmModeFreeFB2(fb2);
        return -1;
    }
    out->fb_id = fb_id;
    out->width = fb2->width;
    out->height = fb2->height;
    out->drm_fmt = fb2->pixel_format;
    out->modifier = (fb2->flags & DRM_MODE_FB_MODIFIERS) ? fb2->modifier : 0;
    out->pitch = fb2->pitches[0];
    out->offset = fb2->offsets[0];
    out->dmabuf_fd = dmabuf_fd;
    drmModeFreeFB2(fb2);
    return 0;
}

int kms_cap_wait_vblank(kms_cap *c) {
    drmVBlank vbl;
    memset(&vbl, 0, sizeof(vbl));
    vbl.request.type = DRM_VBLANK_RELATIVE;
    if (c->crtc_idx == 1) {
        vbl.request.type |= DRM_VBLANK_SECONDARY;
    } else if (c->crtc_idx > 1) {
        vbl.request.type |= (c->crtc_idx << DRM_VBLANK_HIGH_CRTC_SHIFT) & DRM_VBLANK_HIGH_CRTC_MASK;
    }
    vbl.request.sequence = 1;
    return drmWaitVBlank(c->fd, &vbl);
}

void kms_cap_close(kms_cap *c) {
    if (!c) return;
    if (c->fd >= 0) close(c->fd);
    free(c);
}
