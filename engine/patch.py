#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Adds MetalDroid's frame ring and refresh rate to QEMU's virtio-gpu-rutabaga device. Usage: patch.py <qemu source>"""
import sys, pathlib
root = pathlib.Path(sys.argv[1])

def edit(path, *pairs):
    f = root / path
    s = f.read_text()
    for old, new in pairs:
        if s.count(old) != 1:
            sys.exit(f"{path}: expected one match, found {s.count(old)}:\n{old}")
        s = s.replace(old, new)
    f.write_text(s)

edit("include/hw/virtio/virtio-gpu.h", ("    struct rutabaga *rutabaga;\n};", """    struct rutabaga *rutabaga;
    char *frames;
    uint32_t refresh_hz;
    void *ring;
};"""))

edit("hw/display/virtio-gpu-rutabaga.c",
("#include <rutabaga_gfx/rutabaga_gfx_ffi.h>\n", '#include <rutabaga_gfx/rutabaga_gfx_ffi.h>\n#include <rutabaga_gfx/frame_ring.h>\n#include "qemu/thread.h"\n'),

("static void\nrutabaga_cmd_resource_flush(", """/*
 * Copies finished frames into shared memory, where MetalDroid draws from them.
 * A copy takes a few milliseconds, so it has its own thread and Android's CPUs
 * and GPU commands carry on meanwhile.
 */
typedef struct FrameCopier {
    VirtIOGPURutabaga *vr;
    frame_ring *ring;
    QemuThread thread;
    QemuMutex lock;
    QemuCond changed;
    bool busy;
    uint32_t resource_id, width, height, format;
} FrameCopier;

static void rutabaga_copy_frame(FrameCopier *c)
{
    frame_ring *ring = c->ring;
    struct rutabaga_transfer transfer = { .w = c->width, .h = c->height, .d = 1 };
    uint64_t size = (uint64_t)c->width * c->height * 4;
    uint32_t slot = frame_ring_free_slot(ring);
    struct iovec iov = { frame_ring_pixels(ring, slot), size };
    int64_t start = get_clock();

    if (size > ring->slot_size) {
        error_report_once("The %ux%u screen doesn't fit in the frame ring",
                          c->width, c->height);
        return;
    }
    if (rutabaga_resource_transfer_read(c->vr->rutabaga, 0, c->resource_id,
                                        &transfer, &iov)) {
        error_report_once("Can't read frames back from the GPU");
        return;
    }
    ring->frame[slot].width = c->width;
    ring->frame[slot].height = c->height;
    ring->frame[slot].stride = c->width * 4;
    ring->frame[slot].rgba = c->format == VIRTIO_GPU_FORMAT_R8G8B8A8_UNORM ||
                             c->format == VIRTIO_GPU_FORMAT_R8G8B8X8_UNORM;
    atomic_fetch_add(&ring->copy_ns, get_clock() - start);
    frame_ring_publish(ring, slot);
}

static void *rutabaga_copier_main(void *opaque)
{
    FrameCopier *c = opaque;

    qemu_mutex_lock(&c->lock);
    for (;;) {
        while (!c->busy) {
            qemu_cond_wait(&c->changed, &c->lock);
        }
        qemu_mutex_unlock(&c->lock);
        rutabaga_copy_frame(c);
        qemu_mutex_lock(&c->lock);
        c->busy = false;
        qemu_cond_signal(&c->changed);
    }
    return NULL;
}

static FrameCopier *rutabaga_copier_new(VirtIOGPURutabaga *vr, frame_ring *ring)
{
    FrameCopier *c = g_new0(FrameCopier, 1);

    c->vr = vr;
    c->ring = ring;
    qemu_mutex_init(&c->lock);
    qemu_cond_init(&c->changed);
    qemu_thread_create(&c->thread, "frame-copy", rutabaga_copier_main, c,
                       QEMU_THREAD_DETACHED);
    return c;
}

/*
 * Android reuses a buffer only after the frame that follows it was shown.
 * Waiting here for the previous copy therefore keeps frames whole.
 */
static void rutabaga_ring_frame(FrameCopier *c,
                                struct virtio_gpu_simple_resource *res)
{
    qemu_mutex_lock(&c->lock);
    while (c->busy) {
        qemu_cond_wait(&c->changed, &c->lock);
    }
    c->resource_id = res->resource_id;
    c->width = res->width;
    c->height = res->height;
    c->format = res->format;
    c->busy = true;
    qemu_cond_signal(&c->changed);
    qemu_mutex_unlock(&c->lock);
}

static void
rutabaga_cmd_resource_flush("""),

("""    transfer.x = 0;
    transfer.y = 0;
    transfer.z = 0;
    transfer.w = res->width;
    transfer.h = res->height;
    transfer.d = 1;

    transfer_iovec.iov_base = pixman_image_get_data(res->image);""", """    if (vr->ring) {
        rutabaga_ring_frame(vr->ring, res);
        return;
    }

    transfer.x = 0;
    transfer.y = 0;
    transfer.z = 0;
    transfer.w = res->width;
    transfer.h = res->height;
    transfer.d = 1;

    transfer_iovec.iov_base = pixman_image_get_data(res->image);"""),

("""    if (!res->image) {
        pixman_format_code_t pformat;""", """    if (vr->ring) {
        vb->enable = 1;
        scanout->resource_id = ss.resource_id;
        return;
    }

    if (!res->image) {
        pixman_format_code_t pformat;"""),

("""    if (!virtio_gpu_rutabaga_init(gpudev, errp)) {
        goto fail;
    }
""", """    VirtIOGPURutabaga *vr = VIRTIO_GPU_RUTABAGA(qdev);
    if (vr->frames) {
        frame_ring *ring = frame_ring_open(vr->frames);
        if (ring) {
            vr->ring = rutabaga_copier_new(vr, ring);
        } else {
            error_setg(errp, "Can't open the frame ring %s", vr->frames);
            goto fail;
        }
    }

    if (!virtio_gpu_rutabaga_init(gpudev, errp)) {
        goto fail;
    }
"""),

("""    virtio_gpu_device_realize(qdev, errp);
    if (!*errp) {
        return;""", """    virtio_gpu_device_realize(qdev, errp);
    if (!*errp) {
        /* Reaches the guest through EDID. */
        bdev->req_state[0].refresh_rate = vr->refresh_hz * 1000;
        return;"""),

("""    DEFINE_PROP_STRING("wsi", VirtIOGPURutabaga, wsi),
""", """    DEFINE_PROP_STRING("wsi", VirtIOGPURutabaga, wsi),
    DEFINE_PROP_STRING("frames", VirtIOGPURutabaga, frames),
    DEFINE_PROP_UINT32("refresh", VirtIOGPURutabaga, refresh_hz, 0),
"""))

# Android can map GPU memory in 4 KB steps, but QEMU silently skips mappings that don't fit the Mac's 16 KB
# pages. macOS 26 and later can use 4 KB for the guest; older versions get a warning in the log instead.
edit("accel/hvf/hvf-all.c",
("static void do_hv_vm_protect(", """uint64_t hvf_page_size;

static uint64_t hvf_granule(void)
{
    return hvf_page_size ? hvf_page_size : qemu_real_host_page_size();
}

static void do_hv_vm_protect("""),
("    intptr_t page_mask = qemu_real_host_page_mask();\n", "    intptr_t page_mask = -(intptr_t)hvf_granule();\n"),
("    uint64_t page_size = qemu_real_host_page_size();\n    uint64_t gpa", "    uint64_t page_size = hvf_granule();\n    uint64_t gpa"),
("""        /* Not page aligned, so we can not map as RAM */
""", """        /* Not page aligned, so we can not map as RAM */
        if (add) {
            warn_report_once("Memory at 0x%" PRIx64 " isn't page aligned, "
                             "so the guest can't use it", gpa);
        }
"""))
edit("target/arm/hvf/hvf.c",
("hv_return_t hvf_arch_vm_create(MachineState *ms, uint32_t pa_range)\n{", """extern uint64_t hvf_page_size;

hv_return_t hvf_arch_vm_create(MachineState *ms, uint32_t pa_range)
{"""),
("    chosen_ipa_bit_size = pa_range;\n\n", """    chosen_ipa_bit_size = pa_range;

    if (__builtin_available(macOS 26.0, *)) {
        if (hv_vm_config_set_ipa_granule(config, HV_IPA_GRANULE_4KB) == HV_SUCCESS) {
            hvf_page_size = 4096;
        }
    }

"""))
# Upstream reuses the region without releasing it, which leaks a RAM block for every mapping.
edit("hw/display/virtio-gpu-rutabaga.c",
("        memory_region_del_subregion(&vb->hostmem, mr);\n", "        memory_region_del_subregion(&vb->hostmem, mr);\n        object_unparent(OBJECT(mr));\n"))
