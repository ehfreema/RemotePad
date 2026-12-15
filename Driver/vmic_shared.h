// vmic_shared.h - shared-memory PCM ring between RemotePad (producer) and the
// "Siri Remote" AudioServerPlugIn (consumer). Plain C, header-only, no _Atomic
// types (uses __atomic builtins) so it also imports into Swift via a bridging header.
//
// Transport: one POSIX shared-memory object (shm_open). coreaudiod's sandbox profile
// (/System/Library/Sandbox/Profiles/com.apple.audio.coreaudiod.sb) contains
// "(allow ipc-posix-shm)", and on macOS 27.3 third-party drivers run in an
// unsandboxed "Core Audio Driver (<name>.driver)" process as user _coreaudiod.
//
// Layout: [VMicRing header, 16384 bytes][float32 mono samples, capacityFrames]
// Single producer, any number of read-only consumers. Frame counters are absolute
// (monotonic since the segment was created), so readers never need to talk back.
//
// SPDX-License-Identifier: MIT
#ifndef VMIC_SHARED_H
#define VMIC_SHARED_H

#include <stdint.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <mach/mach_time.h>

#define VMIC_SHM_NAME        "/local.remotepad.vmic"  // <= 31 chars (PSHMNAMLEN)
#define VMIC_MAGIC           0x52504D63u              // 'RPMc'
#define VMIC_VERSION         1u
#define VMIC_SAMPLE_RATE     48000u                   // must match the plug-in's device rate
#define VMIC_CAPACITY        131072u                  // frames, power of 2 (2.73 s @ 48 kHz)
#define VMIC_HEADER_SIZE     16384u                   // one arm64 page; keeps the total page-aligned
#define VMIC_TOTAL_SIZE      (VMIC_HEADER_SIZE + VMIC_CAPACITY * sizeof(float))

typedef struct VMicRing {
    uint32_t magic, version, sampleRate, channels, capacityFrames, headerSize;
    uint64_t writeFrame;         // frames ever written; published with release semantics
    uint64_t sessionStartFrame;  // writeFrame when the current/last utterance began
    uint64_t sessionActive;      // 1 while Siri is held (producer is streaming)
    uint64_t lastWriteHostTime;  // mach_absolute_time() of the last write (diagnostics)
    uint64_t producerPID;
} VMicRing;

static inline int vmic_size_ok(off_t size) {
    off_t pg = (off_t)getpagesize();
    return size >= (off_t)VMIC_TOTAL_SIZE && size < (off_t)VMIC_TOTAL_SIZE + pg;
}
static inline float *vmic_samples(const VMicRing *r) { return (float *)((char *)r + VMIC_HEADER_SIZE); }
static inline uint64_t vmic_load(const uint64_t *p) { return __atomic_load_n(p, __ATOMIC_ACQUIRE); }
static inline void vmic_store(uint64_t *p, uint64_t v) { __atomic_store_n(p, v, __ATOMIC_RELEASE); }

// ---------------------------------------------------------------------------------------------
// Producer (RemotePad app or root helper). Not variadic, so Swift can call it.
// The object is created 0644 (with the default 022 umask): owner writes, _coreaudiod reads.
// ---------------------------------------------------------------------------------------------
static inline VMicRing *vmic_producer_open(void) {
    int fd = shm_open(VMIC_SHM_NAME, O_RDWR | O_CREAT, 0644);
    if (fd < 0) return NULL;
    struct stat st;
    if (fstat(fd, &st) != 0) { close(fd); return NULL; }
    // The kernel rounds shm sizes up to whole pages, so compare against a page-rounded size.
    if (st.st_size != 0 && !vmic_size_ok(st.st_size)) {
        // Wrong size from an older build: macOS can only size a shm object once, so recreate it.
        // Readers pick up the new object at their next StartIO.
        close(fd);
        shm_unlink(VMIC_SHM_NAME);
        fd = shm_open(VMIC_SHM_NAME, O_RDWR | O_CREAT | O_EXCL, 0644);
        if (fd < 0) return NULL;
        st.st_size = 0;
    }
    if (st.st_size == 0 && ftruncate(fd, (off_t)VMIC_TOTAL_SIZE) != 0) { close(fd); return NULL; }
    void *p = mmap(NULL, VMIC_TOTAL_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) return NULL;
    VMicRing *r = (VMicRing *)p;
    if (r->magic != VMIC_MAGIC || r->version != VMIC_VERSION || r->sampleRate != VMIC_SAMPLE_RATE ||
        r->capacityFrames != VMIC_CAPACITY || r->channels != 1 || r->headerSize != VMIC_HEADER_SIZE) {
        memset(p, 0, VMIC_TOTAL_SIZE);
        r->version = VMIC_VERSION; r->sampleRate = VMIC_SAMPLE_RATE; r->channels = 1;
        r->capacityFrames = VMIC_CAPACITY; r->headerSize = VMIC_HEADER_SIZE;
        __atomic_store_n(&r->magic, VMIC_MAGIC, __ATOMIC_RELEASE);
    }
    // Otherwise keep writeFrame: counters stay monotonic across producer restarts.
    vmic_store(&r->sessionActive, 0);
    vmic_store(&r->producerPID, (uint64_t)getpid());
    return r;
}

static inline void vmic_producer_close(VMicRing *r) {
    if (!r) return;
    vmic_store(&r->sessionActive, 0);
    munmap(r, VMIC_TOTAL_SIZE);
}

// Siri down: everything written from now on is one utterance. A reader that starts IO late
// (Dictation needs a few hundred ms to open the mic) rewinds to here, so the first word survives.
static inline void vmic_session_begin(VMicRing *r) {
    vmic_store(&r->sessionStartFrame, vmic_load(&r->writeFrame));
    vmic_store(&r->sessionActive, 1);
}
static inline void vmic_session_end(VMicRing *r) { vmic_store(&r->sessionActive, 0); }

// Append mono float32 PCM at VMIC_SAMPLE_RATE. Never blocks; old audio is overwritten.
static inline void vmic_write(VMicRing *r, const float *src, uint32_t n) {
    if (!r || !src || n == 0) return;
    if (n > VMIC_CAPACITY) { src += n - VMIC_CAPACITY; n = VMIC_CAPACITY; }
    uint64_t w = r->writeFrame;  // only the producer writes it
    float *buf = vmic_samples(r);
    uint32_t pos = (uint32_t)(w & (VMIC_CAPACITY - 1));
    uint32_t first = VMIC_CAPACITY - pos < n ? VMIC_CAPACITY - pos : n;
    memcpy(buf + pos, src, first * sizeof(float));
    if (n > first) memcpy(buf, src + first, (n - first) * sizeof(float));
    vmic_store(&r->lastWriteHostTime, mach_absolute_time());
    vmic_store(&r->writeFrame, w + n);
}

// ---------------------------------------------------------------------------------------------
// Consumer (the plug-in's IO thread). Real-time safe: atomics + memcpy only.
// ---------------------------------------------------------------------------------------------
typedef struct VMicReader {
    uint64_t readFrame;
    uint64_t seenSession;  // sessionStartFrame we already rewound to (UINT64_MAX = none yet)
    int playing;           // 0 = priming/idle (emit silence), 1 = streaming
    uint64_t underruns, overruns;
} VMicReader;

enum {
    VMIC_PRIME_FRAMES   = VMIC_SAMPLE_RATE / 25,       // 40 ms jitter buffer (BLE delivers 20 ms packets in bursts)
    VMIC_MAX_PREROLL    = VMIC_SAMPLE_RATE * 3 / 2,    // rewind at most 1.5 s into an active utterance
    VMIC_GUARD_FRAMES   = 8192,                        // never read within this distance of the writer's lap
};

static inline void vmic_reader_reset(VMicReader *rd, const VMicRing *r) {
    rd->readFrame = r ? vmic_load(&r->writeFrame) : 0;
    rd->seenSession = UINT64_MAX;
    rd->playing = 0;
}

// Fills exactly n frames of out (mono float32). Silence whenever there is nothing to play.
static inline void vmic_read(VMicReader *rd, const VMicRing *r, float *out, uint32_t n) {
    if (!r) { memset(out, 0, n * sizeof(float)); return; }
    uint64_t w = vmic_load(&r->writeFrame);
    uint64_t oldest = w > (VMIC_CAPACITY - VMIC_GUARD_FRAMES) ? w - (VMIC_CAPACITY - VMIC_GUARD_FRAMES) : 0;
    if (rd->readFrame > w) { rd->readFrame = w; rd->playing = 0; }  // producer segment was reset

    if (!rd->playing) {
        uint64_t active = vmic_load(&r->sessionActive);
        uint64_t s = vmic_load(&r->sessionStartFrame);
        if (active && s != rd->seenSession && s <= w) {
            // New utterance: start at its beginning (bounded), even if IO started late.
            rd->seenSession = s;
            uint64_t start = s;
            if (w - start > VMIC_MAX_PREROLL) start = w - VMIC_MAX_PREROLL;
            if (start < oldest) start = oldest;
            rd->readFrame = start;
        } else if (rd->readFrame < oldest) {
            rd->readFrame = w;  // stale cursor and nothing new to rewind to
        }
        uint64_t avail = w - rd->readFrame;
        if (avail >= VMIC_PRIME_FRAMES || (!active && avail > 0)) rd->playing = 1;
        else { memset(out, 0, n * sizeof(float)); return; }
    }

    if (rd->readFrame < oldest) { rd->readFrame = oldest; rd->overruns++; }
    uint64_t avail = w - rd->readFrame;
    uint32_t take = avail < n ? (uint32_t)avail : n;
    const float *buf = vmic_samples(r);
    uint32_t pos = (uint32_t)(rd->readFrame & (VMIC_CAPACITY - 1));
    uint32_t first = VMIC_CAPACITY - pos < take ? VMIC_CAPACITY - pos : take;
    memcpy(out, buf + pos, first * sizeof(float));
    if (take > first) memcpy(out + first, buf, (take - first) * sizeof(float));
    if (take < n) {
        memset(out + take, 0, (n - take) * sizeof(float));
        rd->playing = 0;  // ran dry: re-prime before resuming
        if (vmic_load(&r->sessionActive)) rd->underruns++;
    }
    rd->readFrame += take;
}

// Validates a mapped segment (consumer side).
static inline int vmic_header_ok(const VMicRing *r, off_t size) {
    return vmic_size_ok(size) && __atomic_load_n(&r->magic, __ATOMIC_ACQUIRE) == VMIC_MAGIC &&
           r->version == VMIC_VERSION && r->sampleRate == VMIC_SAMPLE_RATE && r->channels == 1 &&
           r->capacityFrames == VMIC_CAPACITY && r->headerSize == VMIC_HEADER_SIZE;
}

#endif
