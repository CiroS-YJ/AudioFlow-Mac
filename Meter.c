#include "Fade.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <math.h>

// Two transposed direct-form II sections per channel. Design at the device
// rate so that 44.1 kHz and 48 kHz routes use the same K-weighting curve.
typedef struct {
    double b0,b1,b2,a1,a2,z1[2],z2[2];
} Section;

struct AFMeter {
    atomic_uint refs, reset;
    atomic_int published;
    unsigned generation, frames, length, count, ramp;
    double energy, peak, levels[15], gain, step, target;
    Section shelf, highpass;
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
    m->shelf = section(rate,true);
    m->highpass = section(rate,false);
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

static void lockGain(AFMeter *m) {
    // Insertion-sorted energies. A 10 LU difference is a tenfold power ratio.
    double sum = 0;
    unsigned kept = 0;
    for (unsigned i=0; i<15; ++i) {
        if (m->levels[i] >= m->levels[11]*0.1) {
            sum += m->levels[i];
            ++kept;
        }
    }
    const double lufs = -0.691 + 10*log10(sum/kept);
    const double ceiling = -1 - 20*log10(m->peak);
    const double db = fmax(-24,fmin(6,fmin(-19-lufs,ceiling)));
    m->target = pow(10,db/20);
    m->ramp = m->length;
    m->step = (m->target-m->gain)/m->ramp;
    atomic_store(&m->published,(int)lround(db*10));
}

void AFMeterRender(AFMeter *m, const float *l, const float *r, unsigned src,
                   float *a, float *b, unsigned dst, unsigned n) {
    unsigned generation = atomic_load(&m->reset);
    if (generation != m->generation) {
        m->generation = generation;
        m->frames = m->count = m->ramp = 0;
        m->energy = m->peak = 0;
        m->gain = m->target = 1;
        for (unsigned c=0;c<2;c++) {
            m->shelf.z1[c] = m->shelf.z2[c] = 0;
            m->highpass.z1[c] = m->highpass.z2[c] = 0;
        }
        atomic_store(&m->published,AF_MEASURING);
    }
    for (unsigned i=0;i<n;i++) {
        double x = l[i*src], y = r[i*src];
        if (m->count < 15) {
            m->peak = fmax(m->peak,fmax(fabs(x),fabs(y)));
            double u = filter(&m->highpass,0,filter(&m->shelf,0,x));
            double v = filter(&m->highpass,1,filter(&m->shelf,1,y));
            m->energy += u*u + v*v;
            if (++m->frames == m->length) {
                double e = m->energy/m->length;
                m->energy = 0;
                m->frames = 0;
                if (e > 0 && -0.691 + 10*log10(e) > -60) {
                    unsigned j = m->count++;
                    while (j && m->levels[j-1] > e) {
                        m->levels[j] = m->levels[j-1];
                        --j;
                    }
                    m->levels[j] = e;
                    if (m->count == 15) lockGain(m);
                }
            }
        } else if (m->ramp) {
            m->gain += m->step;
            if (!--m->ramp) m->gain = m->target;
        }
        a[i*dst] = (float)(x*m->gain);
        b[i*dst] = (float)(y*m->gain);
    }
}
