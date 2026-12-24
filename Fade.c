#include "Fade.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

// No allocation, blocking, logging or file access on the render thread.
struct AFFade {
    AFMeter *meter;
    atomic_uint blocks;
    atomic_bool failed;
    atomic_int target, reached;
    int direction;
    unsigned duration, remaining;
    double gain, step;
};

AFFade *AFCreate(double rate, bool silent) {
    if (!isfinite(rate) || rate < 8000 || rate > 768000) return NULL;
    AFFade *f = calloc(1,sizeof(*f));
    if (!f) return NULL;
    f->duration = (unsigned)llround(2 * rate);
    f->gain = f->direction = !silent;
    atomic_init(&f->target, f->direction);
    atomic_init(&f->reached, f->direction);
    atomic_init(&f->blocks, 0);
    atomic_init(&f->failed, false);
    return f;
}
void AFUseMeter(AFFade *f, AFMeter *m) {
    AFMeterRetain(m);
    f->meter = m;
}
void AFFree(AFFade *f) { if (f) AFMeterRelease(f->meter); free(f); }
void AFTarget(AFFade *f, bool up) { atomic_store(&f->target,up); }
bool AFReached(AFFade *f, bool up) { return atomic_load(&f->reached)==up; }
unsigned AFBlocks(AFFade *f) { return atomic_load(&f->blocks); }
bool AFFailed(AFFade *f) { return atomic_load(&f->failed); }

static unsigned stereo(const AudioBufferList *list, float **left, float **right, unsigned *stride) {
    if (!list || (list->mNumberBuffers != 1 && list->mNumberBuffers != 2)) return 0;
    const AudioBuffer *b = list->mBuffers;
    unsigned channels = 2 / list->mNumberBuffers;
    if (!b->mData || b->mNumberChannels != channels || b->mDataByteSize % (4*channels)) return 0;
    if (channels == 1 && (!b[1].mData || b[1].mNumberChannels != 1 ||
        b[1].mDataByteSize != b->mDataByteSize)) return 0;
    *left = b->mData;
    *right = channels == 2 ? *left+1 : b[1].mData;
    *stride = channels;
    return b->mDataByteSize/(4*channels);
}

OSStatus AFRender(AudioObjectID device, const AudioTimeStamp *now,
                  const AudioBufferList *input, const AudioTimeStamp *inTime,
                  AudioBufferList *output, const AudioTimeStamp *outTime, void *context) {
    AFFade *f = context;
    float *l,*r,*a,*b;
    unsigned src,dst;
    unsigned n = stereo(input,&l,&r,&src);
    if (!n || stereo(output,&a,&b,&dst)!=n) {
        if (output) for (unsigned i=0;i<output->mNumberBuffers;i++) {
            AudioBuffer buf=output->mBuffers[i];
            if (buf.mData) memset(buf.mData,0,buf.mDataByteSize);
        }
        // Empty input is normal before a paused process resumes. Do not
        // advance the envelope. A stalled stream is handled off-thread.
        if (n || (input && input->mNumberBuffers && input->mBuffers[0].mData &&
                  input->mBuffers[0].mDataByteSize)) atomic_store(&f->failed,true);
        return noErr;
    }
    if (f->meter) {
        AFMeterRender(f->meter,l,r,src,a,b,dst,n);
        atomic_fetch_add(&f->blocks,1);
        return noErr;
    }
    int target = atomic_load(&f->target);
    if (target != f->direction) {
        f->direction = target;
        f->step = (target-f->gain)/f->duration;
        f->remaining = f->duration;
        atomic_store(&f->reached,-1);
    }
    for (unsigned i=0;i<n;i++) {
        if (f->remaining) {
            f->gain += f->step;
            if (!--f->remaining) f->gain = target;
        }
        a[i*dst] = l[i*src]*f->gain;
        b[i*dst] = r[i*src]*f->gain;
    }
    if (!f->remaining) atomic_store(&f->reached,target);
    atomic_fetch_add(&f->blocks,1);
    return noErr;
}
