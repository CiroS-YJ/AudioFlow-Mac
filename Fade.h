#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>

typedef struct AFFade AFFade;
AFFade *AFCreate(double rate, bool silent);
void AFFree(AFFade *fade);
void AFTarget(AFFade *fade, bool up);
bool AFReached(AFFade *fade, bool up);
unsigned AFBlocks(AFFade *fade);
bool AFFailed(AFFade *fade);
OSStatus AFRender(AudioObjectID device, const AudioTimeStamp *now,
                  const AudioBufferList *input, const AudioTimeStamp *inTime,
                  AudioBufferList *output, const AudioTimeStamp *outTime, void *context);

typedef struct AFMeter AFMeter;
#define AF_MEASURING 1000
AFMeter *AFMeterCreate(double rate);
void AFMeterRetain(AFMeter *meter);
void AFMeterRelease(AFMeter *meter);
void AFMeterReset(AFMeter *meter);
int AFMeterDB10(AFMeter *meter);
void AFUseMeter(AFFade *fade, AFMeter *meter);
void AFMeterRender(AFMeter *m, const float *l, const float *r, unsigned src,
                   float *a, float *b, unsigned dst, unsigned n);

// PlaybackPhase raw values. Only the render thread mutates measurement history.
enum { AF_NORMAL, AF_PROGRAM, AF_AD, AF_FALLBACK, AF_HOLD, AF_BYPASS };
void AFMeterPhase(AFMeter *meter, int phase);
bool AFMeterFixed(AFMeter *meter);
