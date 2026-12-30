#include "Fade.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <math.h>

// Two transposed direct-form II sections per channel. Design at the device
// rate so that 44.1 kHz and 48 kHz routes use the same K-weighting curve.
typedef struct {
    double b0,b1,b2,a1,a2,z1[2],z2[2];
} Section;

// Keep the original short measurement for ordinary non-YouTube sources.
// A separate bank preserves the program through mid-rolls.
typedef struct {
    unsigned frames, elapsed, count;
    double energy, peak;
    double levels[90], peaks[90];
    double db;
    bool adjusted, fixed;
    Section shelf, highpass;
} Segment;

struct AFMeter {
    atomic_uint refs, reset;
    atomic_int published, phase;
    atomic_bool fixed;
    unsigned generation, length, ramp;
    int current, last;
    double rate, gain, step, target;
    Segment banks[4];
};
static Section section(double rate, bool shelf) {
    const double k = tan(3.141592653589793 * (shelf ? 1681.974450955533 : 38.13547087602444) / rate);
    const double q = shelf ? 0.7071752369554196 : 0.5003270373238773;
    const double d = 1 + k/q + k*k;
    const double h = pow(10,3.999843853973347/20);
    const double m = pow(h,0.4996667741545416);
    return (Section){
        .b0 = shelf ? (h+m*k/q+k*k)/d : 1,
        .b1 = shelf ? 2*(k*k-h)/d : -2,
        .b2 = shelf ? (h-m*k/q+k*k)/d : 1,
        .a1 = 2*(k*k-1)/d, .a2 = (1-k/q+k*k)/d
    };
}

AFMeter *AFMeterCreate(double rate) {
    if (!isfinite(rate) || rate < 8000 || rate > 768000) return NULL;
    AFMeter *m = calloc(1,sizeof(*m));
    if (!m) return NULL;
    atomic_init(&m->refs,1);
    atomic_init(&m->reset,0);
    atomic_init(&m->published,AF_MEASURING);
    m->length = (unsigned)llround(rate * 0.4);
    m->rate = rate;
    m->current = m->last = -1;
    atomic_init(&m->phase,AF_NORMAL);
    atomic_init(&m->fixed,false);
    m->gain = m->target = 1;
    return m;
}
void AFMeterRetain(AFMeter *m) { atomic_fetch_add(&m->refs,1); }
void AFMeterRelease(AFMeter *m) { if (m && atomic_fetch_sub(&m->refs,1)==1) free(m); }
int AFMeterDB10(AFMeter *m) { return atomic_load(&m->published); }
void AFMeterReset(AFMeter *m) { atomic_fetch_add(&m->reset,1); }

static inline double filter(Section *s, unsigned c, double x) {
    double y = x*s->b0 + s->z1[c];
    s->z1[c] = x*s->b1 - y*s->a1 + s->z2[c];
    s->z2[c] = x*s->b2 - y*s->a2;
    return y;
}

void AFMeterPhase(AFMeter *m, int phase) {
    if (phase >= AF_NORMAL && phase <= AF_BYPASS) atomic_store(&m->phase,phase);
}
bool AFMeterFixed(AFMeter *m) { return atomic_load(&m->fixed); }

static void apply(AFMeter *m, Segment *s) {
    const double db = s && s->adjusted ? s->db : 0;
    const double target = pow(10,db/20);
    if (target != m->target) {
        m->target = target;
        m->ramp = m->length;
        m->step = (target-m->gain)/m->ramp;
    }
    atomic_store(&m->published,s && s->adjusted ? (int)lround(db*10) : AF_MEASURING);
    atomic_store(&m->fixed,s && s->fixed);
}

static double estimate(Segment *s, unsigned start) {
    double sorted[90], peak = 0, sum = 0;
    unsigned n = 0, kept = 0;
    for (unsigned i=start;i<s->count;i++) {
        unsigned j = n++;
        const double e = s->levels[i];
        while (j && sorted[j-1] > e) {
            sorted[j] = sorted[j-1];
            j--;
        }
        sorted[j] = e;
        peak = fmax(peak,s->peaks[i]);
    }
    for (unsigned i=0;i<n;i++) {
        if (sorted[i] >= sorted[n*3/4]*0.1) {
            sum += sorted[i];
            kept++;
        }
    }
    const double lufs = -0.691 + 10*log10(sum/kept);
    return fmax(-24,fmin(6,fmin(-19-lufs,-1-20*log10(peak))));
}

// B: compare the tail with the preceding five blocks. Require at least
// three consecutive blocks on the same side of a 6 dB change. Only extend
// the original deadline; never start another 30-second window.
static unsigned tailStart(Segment *s) {
    unsigned n = s->count;
    if (n < 8) return 0;
    unsigned first = n > 15 ? n-15 : 5;
    for (unsigned j=first;j+3<=n;j++) {
        double base = 0;
        for (unsigned k=j-5;k<j;k++) base += log(s->levels[k])/5;
        double ratio = exp(base);
        bool louder = true, quieter = true;
        for (unsigned k=j;k<n;k++) {
            louder &= s->levels[k] >= 4*ratio;
            quieter &= s->levels[k] <= ratio/4;
        }
        if (louder || quieter) return j;
    }
    return 0;
}

static void finishBlock(AFMeter *m, Segment *s) {
    double e = s->energy/m->length;
    s->frames = 0;
    s->energy = 0;
    s->elapsed++;
    if (e > 0 && -0.691 + 10*log10(e) > -60 && s->count < 90) {
        s->levels[s->count] = e;
        s->peaks[s->count++] = s->peak;
        s->peak = 0;
    }
    if (s->count < 15) return;
    if (!s->adjusted) {
        s->adjusted = true;
        s->db = estimate(s,0);
        s->fixed = m->current == AF_NORMAL;
        apply(m,s);
    }
    if (!s->fixed && s->elapsed >= 75) {
        unsigned start = m->current == AF_FALLBACK ? tailStart(s) : 0;
        if (start && s->count-start < 15 && s->count < 90) return;
        s->fixed = true;
        s->db = estimate(s,start);
        apply(m,s);
    }
}

static void change(AFMeter *m, int phase) {
    m->current = phase;
    if (phase == AF_HOLD) return;
    if (phase == AF_BYPASS) { apply(m,NULL); return; }
    Segment *s = &m->banks[phase];
    if (phase == AF_AD && m->last != AF_AD) *s = (Segment){0};
    if (!s->shelf.b0) {
        s->shelf = section(m->rate,true);
        s->highpass = section(m->rate,false);
    }
    m->last = phase;
    apply(m,s);
}

void AFMeterRender(AFMeter *m, const float *l, const float *r, unsigned src,
                   float *a, float *b, unsigned dst, unsigned n) {
    unsigned generation = atomic_load(&m->reset);
    if (generation != m->generation) {
        m->generation = generation;
        for (unsigned i=0;i<4;i++) m->banks[i] = (Segment){0};
        m->current = m->last = -1;
        m->ramp = 0;
        m->gain = m->target = 1;
        apply(m,NULL);
    }
    int phase = atomic_load(&m->phase);
    if (phase != m->current) change(m,phase);
    Segment *s = phase < AF_HOLD ? &m->banks[phase] : NULL;
    for (unsigned i=0;i<n;i++) {
        double x = l[i*src], y = r[i*src];
        if (m->ramp) {
            m->gain += m->step;
            if (!--m->ramp) m->gain = m->target;
        }
        if (s && !s->fixed) {
            s->peak = fmax(s->peak,fmax(fabs(x),fabs(y)));
            double u = filter(&s->highpass,0,filter(&s->shelf,0,x));
            double v = filter(&s->highpass,1,filter(&s->shelf,1,y));
            s->energy += u*u + v*v;
            if (++s->frames == m->length) finishBlock(m,s);
        }
        a[i*dst] = (float)(x*m->gain);
        b[i*dst] = (float)(y*m->gain);
    }
}
