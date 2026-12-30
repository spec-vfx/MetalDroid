// Three guest frames in POSIX shared memory, written by QEMU and read by MetalDroid's Metal view.
// QEMU's device includes this same file, so both sides always agree on the layout.
#ifndef METALDROID_FRAME_RING_H
#define METALDROID_FRAME_RING_H

#include <fcntl.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define FRAME_RING_MAGIC 0x4d44465231ull // "MDFR1"
#define FRAME_RING_HEADER 16384 // One Apple Silicon page, so slots can back Metal buffers.
#define FRAME_RING_SLOTS 3
#define FRAME_RING_NONE 3u

typedef struct { uint32_t width, height, stride, rgba; } frame_info;

typedef struct {
    uint64_t magic, slot_size;
    // Sequence number << 2 | slot. FRAME_RING_NONE in the low bits until there is a frame.
    _Atomic uint64_t latest;
    _Atomic uint32_t reading;
    // Totals since start, for measuring the cost of getting frames off the GPU.
    _Atomic uint64_t copy_ns;
    frame_info frame[FRAME_RING_SLOTS];
} frame_ring;

static inline size_t frame_ring_bytes(uint64_t slot_size) { return FRAME_RING_HEADER + FRAME_RING_SLOTS * (size_t)slot_size; }
static inline uint8_t *frame_ring_pixels(frame_ring *r, uint32_t slot) { return (uint8_t *)r + FRAME_RING_HEADER + slot * r->slot_size; }

/// Creates the ring for the reader. `slot_size` must be a multiple of the page size.
static inline frame_ring *frame_ring_create(const char *name, uint64_t slot_size) {
    int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
    if (fd < 0) return NULL;
    frame_ring *r = NULL;
    if (ftruncate(fd, (off_t)frame_ring_bytes(slot_size)) == 0) {
        void *p = mmap(NULL, frame_ring_bytes(slot_size), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (p != MAP_FAILED) r = (frame_ring *)p;
    }
    close(fd);
    if (!r) { shm_unlink(name); return NULL; }
    r->slot_size = slot_size;
    atomic_store(&r->latest, FRAME_RING_NONE);
    atomic_store(&r->reading, FRAME_RING_NONE);
    r->magic = FRAME_RING_MAGIC;
    return r;
}

/// Opens an existing ring for the writer.
static inline frame_ring *frame_ring_open(const char *name) {
    int fd = shm_open(name, O_RDWR, 0);
    if (fd < 0) return NULL;
    struct stat st;
    void *p = MAP_FAILED;
    if (fstat(fd, &st) == 0 && st.st_size > (off_t)FRAME_RING_HEADER) p = mmap(NULL, (size_t)st.st_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) return NULL;
    frame_ring *r = (frame_ring *)p;
    if (r->magic == FRAME_RING_MAGIC && frame_ring_bytes(r->slot_size) <= (size_t)st.st_size) return r;
    munmap(p, (size_t)st.st_size);
    return NULL;
}

static inline void frame_ring_close(frame_ring *r) { munmap(r, frame_ring_bytes(r->slot_size)); }
static inline void frame_ring_unlink(const char *name) { shm_unlink(name); }

/// A slot that is neither shown nor waiting to be shown. Writer only.
static inline uint32_t frame_ring_free_slot(frame_ring *r) {
    uint32_t latest = atomic_load(&r->latest) & 3, reading = atomic_load(&r->reading), s = 0;
    while (s == latest || s == reading) s++;
    return s;
}
static inline void frame_ring_publish(frame_ring *r, uint32_t slot) {
    atomic_store(&r->latest, ((atomic_load(&r->latest) >> 2) + 1) << 2 | slot);
}

/// Claims the newest frame until the next call. Returns its slot, or FRAME_RING_NONE. Reader only.
static inline uint32_t frame_ring_acquire(frame_ring *r, uint64_t *sequence) {
    for (;;) {
        uint64_t l = atomic_load(&r->latest);
        atomic_store(&r->reading, (uint32_t)(l & 3));
        // If a newer frame arrived in between, the writer may already be reusing this slot.
        if (atomic_load(&r->latest) == l) { *sequence = l >> 2; return (uint32_t)(l & 3); }
    }
}
static inline frame_info frame_ring_get_info(frame_ring *r, uint32_t slot) { return r->frame[slot]; }
static inline void frame_ring_set_info(frame_ring *r, uint32_t slot, frame_info i) { r->frame[slot] = i; }
static inline uint64_t frame_ring_sequence(frame_ring *r) { return atomic_load(&r->latest) >> 2; }
static inline uint64_t frame_ring_copy_ns(frame_ring *r) { return atomic_load(&r->copy_ns); }

#endif
