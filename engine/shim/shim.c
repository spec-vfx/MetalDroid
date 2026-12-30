// Implements the rutabaga_gfx interface QEMU's virtio-gpu-rutabaga device links against, by forwarding
// to the gfxstream library that ships with Google's Android Emulator. The library is loaded at run time
// from METALDROID_GFXSTREAM, so nothing of Google's is copied or redistributed.
#include "rutabaga_gfx_ffi.h"

#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>

struct sr_param { uint64_t key, value; };
struct sr_box { uint32_t x, y, z, w, h, d; };
struct sr_fence { uint32_t flags; uint64_t fence_id; uint32_t ctx_id; uint8_t ring_idx; };
struct sr_debug { uint32_t type; const char *message; };
struct sr_create { uint32_t handle, target, format, bind, width, height, depth, array_size, last_level, nr_samples, flags; };
struct sr_command { uint32_t ctx_id, cmd_size; uint8_t *cmd; uint32_t num_in_fences; void *fences; };

#define FUNCTIONS(F)                                                                                   \
    F(int, init, (struct sr_param *, uint64_t))                                                        \
    F(void, teardown, (void))                                                                          \
    F(int, resource_create, (struct sr_create *, struct iovec *, uint32_t))                            \
    F(void, resource_unref, (uint32_t))                                                                \
    F(int, context_create, (uint32_t, uint32_t, const char *, uint32_t))                               \
    F(void, context_destroy, (uint32_t))                                                               \
    F(int, submit_cmd, (struct sr_command *))                                                          \
    F(int, transfer_read_iov, (uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, struct sr_box *,      \
                               uint64_t, struct iovec *, int))                                         \
    F(int, transfer_write_iov, (uint32_t, uint32_t, int, uint32_t, uint32_t, struct sr_box *,          \
                                uint64_t, struct iovec *, unsigned))                                   \
    F(void, get_cap_set, (uint32_t, uint32_t *, uint32_t *))                                           \
    F(void, fill_caps, (uint32_t, uint32_t, void *))                                                   \
    F(int, resource_attach_iov, (int, struct iovec *, int))                                            \
    F(void, resource_detach_iov, (int, struct iovec **, int *))                                        \
    F(void, ctx_attach_resource, (int, int))                                                           \
    F(void, ctx_detach_resource, (int, int))                                                           \
    F(int, create_blob, (uint32_t, uint32_t, const struct rutabaga_create_blob *, const struct iovec *,\
                         uint32_t, const void *))                                                      \
    F(int, export_blob, (uint32_t, struct rutabaga_handle *))                                          \
    F(int, resource_map, (uint32_t, void **, uint64_t *))                                              \
    F(int, resource_unmap, (uint32_t))                                                                 \
    F(int, resource_map_info, (uint32_t, uint32_t *))                                                  \
    F(int, create_fence, (const struct sr_fence *))

#define DECLARE(ret, name, args) static ret (*sr_##name) args;
FUNCTIONS(DECLARE)

static struct rutabaga {
    uint64_t user_data;
    rutabaga_fence_callback fence_cb;
    rutabaga_debug_callback debug_cb;
    uint32_t capsets[8], num_capsets;
} state;

// Frames are copied on their own thread, and gfxstream doesn't guard its list of resources. This lock keeps
// resources from appearing, changing or vanishing during a copy. Drawing commands only look them up.
static pthread_mutex_t resources = PTHREAD_MUTEX_INITIALIZER;
#define LOCKED(call) ({ pthread_mutex_lock(&resources); __typeof__(call) r_ = (call); pthread_mutex_unlock(&resources); r_; })
#define LOCKED_VOID(call) ({ pthread_mutex_lock(&resources); (call); pthread_mutex_unlock(&resources); })

static int load(void) {
    const char *path = getenv("METALDROID_GFXSTREAM");
    if (!path) { fprintf(stderr, "METALDROID_GFXSTREAM is not set\n"); return -ENOENT; }
    void *lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!lib) { fprintf(stderr, "Can't load gfxstream: %s\n", dlerror()); return -ENOENT; }
#define RESOLVE(ret, name, args)                                                                       \
    if (!(sr_##name = (ret(*) args)dlsym(lib, "stream_renderer_" #name))) {                            \
        fprintf(stderr, "gfxstream has no stream_renderer_" #name "\n");                               \
        return -ENOSYS;                                                                                \
    }
    FUNCTIONS(RESOLVE)
    return 0;
}

static void on_fence(void *user, struct sr_fence *f) {
    struct rutabaga *r = user;
    struct rutabaga_fence out = {f->flags, f->fence_id, f->ctx_id, f->ring_idx};
    r->fence_cb(r->user_data, &out);
}

static void on_debug(void *user, struct sr_debug *d) {
    struct rutabaga *r = user;
    struct rutabaga_debug out = {d->type > RUTABAGA_DEBUG_INFO ? RUTABAGA_DEBUG_INFO : d->type, d->message};
    if (r->debug_cb && d->type <= RUTABAGA_DEBUG_INFO) r->debug_cb(r->user_data, &out);
}

static struct sr_box box_of(const struct rutabaga_transfer *t) {
    return (struct sr_box){t->x, t->y, t->z, t->w, t->h, t->d};
}

int32_t rutabaga_init(const struct rutabaga_builder *b, struct rutabaga **out) {
    int err = load();
    if (err) return err;
    state = (struct rutabaga){.user_data = b->user_data, .fence_cb = b->fence_cb, .debug_cb = b->debug_cb};
    static const uint32_t known[] = {RUTABAGA_CAPSET_GFXSTREAM_VULKAN, RUTABAGA_CAPSET_GFXSTREAM_GLES,
                                     RUTABAGA_CAPSET_GFXSTREAM_COMPOSER};
    for (size_t i = 0; i < sizeof known / sizeof *known; i++)
        if (b->capset_mask >> known[i] & 1) state.capsets[state.num_capsets++] = known[i];

    enum { SURFACELESS = 1 << 3, GLES = 1 << 4, VULKAN = 1 << 5 };
    uint64_t flags = SURFACELESS;
    if (b->capset_mask >> RUTABAGA_CAPSET_GFXSTREAM_GLES & 1) flags |= GLES;
    if (b->capset_mask >> RUTABAGA_CAPSET_GFXSTREAM_VULKAN & 1) flags |= VULKAN;
    const char *w = getenv("METALDROID_WIDTH"), *h = getenv("METALDROID_HEIGHT"), *features = getenv("METALDROID_FEATURES");
    /* Apple's Vulkan driver exposes one queue per family, but Android's UI renderer needs two. */
    if (!features) features = "VulkanVirtualQueue:enabled";
    struct sr_param params[] = {
        {1, (uint64_t)&state},   {2, flags}, {3, (uint64_t)on_fence}, {4, w ? strtoull(w, 0, 10) : 1080},
        {5, h ? strtoull(h, 0, 10) : 2424}, {6, (uint64_t)on_debug}, {11, (uint64_t)features},
    };
    err = sr_init(params, 7);
    if (!err) *out = &state;
    return err;
}

int32_t rutabaga_finish(struct rutabaga **r) { sr_teardown(); *r = NULL; return 0; }

int32_t rutabaga_get_num_capsets(struct rutabaga *r, uint32_t *n) { *n = r->num_capsets; return 0; }

int32_t rutabaga_get_capset_info(struct rutabaga *r, uint32_t i, uint32_t *id, uint32_t *version, uint32_t *size) {
    if (i >= r->num_capsets) return -EINVAL;
    *id = r->capsets[i]; *version = *size = 0;
    sr_get_cap_set(*id, version, size);
    return 0;
}

int32_t rutabaga_get_capset(struct rutabaga *r, uint32_t id, uint32_t version, uint8_t *caps, uint32_t size) {
    uint32_t v = 0, need = 0;
    sr_get_cap_set(id, &v, &need);
    if (need > size) return -EINVAL;
    sr_fill_caps(id, version, caps);
    return 0;
}

int32_t rutabaga_context_create(struct rutabaga *r, uint32_t ctx, uint32_t init, const char *name, uint32_t len) {
    return LOCKED(sr_context_create(ctx, len, name, init));
}
int32_t rutabaga_context_destroy(struct rutabaga *r, uint32_t ctx) { LOCKED_VOID(sr_context_destroy(ctx)); return 0; }
int32_t rutabaga_context_attach_resource(struct rutabaga *r, uint32_t ctx, uint32_t res) { LOCKED_VOID(sr_ctx_attach_resource(ctx, res)); return 0; }
int32_t rutabaga_context_detach_resource(struct rutabaga *r, uint32_t ctx, uint32_t res) { LOCKED_VOID(sr_ctx_detach_resource(ctx, res)); return 0; }

int32_t rutabaga_resource_create_3d(struct rutabaga *r, uint32_t res, const struct rutabaga_create_3d *c) {
    struct sr_create a = {res, c->target, c->format, c->bind, c->width, c->height, c->depth, c->array_size,
                          c->last_level, c->nr_samples, c->flags};
    return LOCKED(sr_resource_create(&a, NULL, 0));
}
int32_t rutabaga_resource_create_blob(struct rutabaga *r, uint32_t ctx, uint32_t res, const struct rutabaga_create_blob *b,
                                      const struct rutabaga_iovecs *v, const struct rutabaga_handle *handle) {
    return LOCKED(sr_create_blob(ctx, res, b, v ? v->iovecs : NULL, v ? (uint32_t)v->num_iovecs : 0, handle));
}
int32_t rutabaga_resource_attach_backing(struct rutabaga *r, uint32_t res, const struct rutabaga_iovecs *v) {
    return LOCKED(sr_resource_attach_iov(res, v->iovecs, (int)v->num_iovecs));
}
int32_t rutabaga_resource_detach_backing(struct rutabaga *r, uint32_t res) {
    struct iovec *iov = NULL; int n = 0;
    LOCKED_VOID(sr_resource_detach_iov(res, &iov, &n));
    return 0;
}
int32_t rutabaga_resource_transfer_read(struct rutabaga *r, uint32_t ctx, uint32_t res, const struct rutabaga_transfer *t,
                                        const struct iovec *iov) {
    struct sr_box box = box_of(t);
    return LOCKED(sr_transfer_read_iov(res, ctx, t->level, t->stride, t->layer_stride, &box, t->offset, (struct iovec *)iov, iov ? 1 : 0));
}
int32_t rutabaga_resource_transfer_write(struct rutabaga *r, uint32_t ctx, uint32_t res, const struct rutabaga_transfer *t) {
    struct sr_box box = box_of(t);
    return sr_transfer_write_iov(res, ctx, t->level, t->stride, t->layer_stride, &box, t->offset, NULL, 0);
}
int32_t rutabaga_resource_unref(struct rutabaga *r, uint32_t res) { LOCKED_VOID(sr_resource_unref(res)); return 0; }
int32_t rutabaga_resource_export_blob(struct rutabaga *r, uint32_t res, struct rutabaga_handle *h) { return sr_export_blob(res, h); }
int32_t rutabaga_resource_map(struct rutabaga *r, uint32_t res, struct rutabaga_mapping *m) { return sr_resource_map(res, &m->ptr, &m->size); }
int32_t rutabaga_resource_unmap(struct rutabaga *r, uint32_t res) { return sr_resource_unmap(res); }
int32_t rutabaga_resource_map_info(struct rutabaga *r, uint32_t res, uint32_t *info) { return sr_resource_map_info(res, info); }

int32_t rutabaga_submit_command(struct rutabaga *r, struct rutabaga_command *c) {
    struct sr_command cmd = {.ctx_id = c->ctx_id, .cmd_size = c->cmd_size, .cmd = c->cmd};
    return sr_submit_cmd(&cmd);
}
int32_t rutabaga_create_fence(struct rutabaga *r, const struct rutabaga_fence *f) {
    // Ring 1 only orders the guest's own work, so it is done as soon as it is seen.
    if ((f->flags & RUTABAGA_FLAG_INFO_RING_IDX) && f->ring_idx == 1) { r->fence_cb(r->user_data, f); return 0; }
    struct sr_fence fence = {f->flags, f->fence_id, f->ctx_id, (uint8_t)f->ring_idx};
    return sr_create_fence(&fence);
}
