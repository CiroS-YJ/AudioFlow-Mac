#include "../Fade.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
static float in[480], out[480];
static void blocks(AFMeter *m,int phase,int count,float amplitude) {
    AFMeterPhase(m,phase);
    for (int i=0;i<480;i++) in[i]=amplitude*sin(6.283185307179586*1000*i/48000);
    for(int i=0;i<40*count;i++)
        AFMeterRender(m,in,in,1,out,out,1,480);
}
static int program(int ads) {
    AFMeter *m=AFMeterCreate(48000);
    if (ads) {
        blocks(m,AF_AD,ads,0.5);
        if (ads>=15) assert(AFMeterDB10(m)<-120);
        blocks(m,AF_HOLD,3,0.7);
    }
    blocks(m,AF_PROGRAM,14,0.1);
    assert(AFMeterDB10(m)==AF_MEASURING);
    blocks(m,AF_PROGRAM,1,0.1);
    int fast=AFMeterDB10(m);
    assert(abs(fast-10)<=1 && !AFMeterFixed(m));
    blocks(m,AF_HOLD,80,0.7);
    assert(AFMeterDB10(m)==fast && !AFMeterFixed(m));
    if (ads) {
        blocks(m,AF_AD,16,0.01);
        assert(AFMeterDB10(m)==60);
        blocks(m,AF_BYPASS,2,0.1);
        assert(fabs(out[1]-in[1])<1e-7);
    }
    blocks(m,AF_PROGRAM,59,0.2);
    assert(AFMeterDB10(m)==fast && !AFMeterFixed(m));
    blocks(m,AF_PROGRAM,1,0.2);
    assert(AFMeterFixed(m));
    int final=AFMeterDB10(m);
    assert(final<0);
    blocks(m,AF_PROGRAM,16,0.01);
    assert(AFMeterDB10(m)==final);
    AFMeterRelease(m);
    return final;
}
int main(void) {
    int direct=program(0);
    assert(program(5)==direct && program(40)==direct && program(90)==direct);
    printf("PASS direct/skip/continuous ads/midroll/hold/bypass, final %.1f dB\n",direct/10.);
    for(int i=0;i<2;i++){
        AFMeter *m=AFMeterCreate(48000);
        float end=i?0.5:0.03;
        blocks(m,AF_FALLBACK,70,i?0.03:0.5);
        int fast=AFMeterDB10(m);
        blocks(m,AF_FALLBACK,5,end);
        assert(!AFMeterFixed(m) && AFMeterDB10(m)==fast);
        blocks(m,AF_FALLBACK,9,end);
        assert(!AFMeterFixed(m));
        blocks(m,AF_FALLBACK,1,end);
        assert(AFMeterFixed(m) && abs(AFMeterDB10(m)-(i?-130:60))<=1);
        AFMeterRelease(m);
    }
    AFMeter *m=AFMeterCreate(48000);
    blocks(m,AF_FALLBACK,70,0.1);
    blocks(m,AF_FALLBACK,1,0.6);
    blocks(m,AF_FALLBACK,4,0.1);
    assert(AFMeterFixed(m));
    AFMeterRelease(m);
    puts("PASS 28s both directions fixed at 34s, short peak fixed at 30s");
}
