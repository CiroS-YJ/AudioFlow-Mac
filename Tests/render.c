#include "../Fade.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>

enum { frames=240, rate=48000 };
static float source[2*frames], sink[2*frames];
static AudioBufferList input = {1,{{2,sizeof(source),source}}};
static AudioBufferList output = {1,{{2,sizeof(sink),sink}}};
static void run(AFFade *f) {
    AFRender(0,NULL,&input,NULL,&output,NULL,f);
    assert(!AFFailed(f));
}
#include <stdlib.h>
static void measure(unsigned hz, float amplitude, int expected, int spikes) {
    AFMeter *m = AFMeterCreate(hz);
    assert(m);
    AFFade *f = AFCreate(hz,false);
    AFUseMeter(f,m);
    // 10 ms blocks, including quiet gaps and a stopped/restarted IO client.
    unsigned size = hz/100;
    float in[960], out[960];
    AudioBufferList src = {1,{{2,size*8,in}}}, dst = {1,{{2,size*8,out}}};
    for (int j=0;j<681;j++) {
        if (j==280) {
            AFFree(f);
            f = AFCreate(hz,false);
            AFUseMeter(f,m);
        }
        for (unsigned i=0;i<size;i++) {
            double level = j<40 ? 0 : amplitude;
            if (spikes==2 && j<240) level *= 0.05;
            in[i*2]=in[i*2+1]=level*sin(6.283185307179586*1000*i/hz);
        }
        if (spikes==1 && j==100) in[0]=0.8f;
        AFRender(0,NULL,&src,NULL,&dst,NULL,f);
        if (j<639) {
            assert(AFMeterDB10(m)==AF_MEASURING);
            assert(out[2]==in[2]);
        }
    }
    int value = AFMeterDB10(m);
    printf("%u Hz, expected %d, actual %d tenths dB\n",hz,expected,value);
    assert(abs(value-expected)<=1);
    assert(fabs(20*log10(out[2]/in[2])-value*0.1)<0.06);
    for (unsigned i=0;i<size*2;i++) in[i]*=0.01;
    for (int j=0;j<800;j++) AFRender(0,NULL,&src,NULL,&dst,NULL,f);
    assert(AFMeterDB10(m)==value);
    assert(fabs(20*log10(out[2]/in[2])-value*0.1)<0.06);
    AFMeterReset(m);
    AFRender(0,NULL,&src,NULL,&dst,NULL,f);
    assert(out[2]==in[2] && AFMeterDB10(m)==AF_MEASURING);
    AFFree(f);
    AFMeterRelease(m);
}

int main(void) {
    measure(48000,0.1f,10,0);
    measure(44100,0.01f,60,0);
    measure(48000,0.01f,9,1);
    measure(48000,0.5f,-130,2);
    measure(48000,2.0f,-240,0);
    assert(!AFCreate(0,false));
    for (int i=0;i<frames;i++) {
        source[2*i]=0.05f*cos(6.283185307179586*400*i/rate);
        source[2*i+1]=0.02f*sin(6.283185307179586*600*i/rate);
    }
    AFFade *f=AFCreate(rate,false);
    run(f);
    AFTarget(f,false);
    double worst=0;
    for (int k=0;k<400;k++) {
        run(f);
        for(int i=0;i<2*frames;i++) {
            double gain=1-(k*frames+i/2+1)/(2.0*rate);
            worst=fmax(worst,fabs(sink[i]-gain*source[i]));
        }
        assert(AFReached(f,false)==(k==399));
    }
    assert(worst<1e-7 && sink[2*frames-2]==0);
    AFFree(f);
    f=AFCreate(rate,true);
    AudioBufferList empty = {0};
    for (int i=0;i<400;i++) AFRender(0,NULL,&empty,NULL,&output,NULL,f);
    assert(!AFFailed(f) && AFBlocks(f)==0 && sink[0]==0);
    run(f);
    assert(sink[0]==0);
    AFTarget(f,true);
    for (int i=0;i<200;i++) AFRender(0,NULL,&empty,NULL,&output,NULL,f);
    assert(!AFFailed(f) && AFBlocks(f)==1 && sink[0]==0);
    for (int k=0;k<200;k++) run(f);
    AFTarget(f,false);
    run(f);
    assert(fabs(sink[0]/source[0]-0.5)<0.00001);
    for (int k=1;k<400;k++) run(f);
    assert(AFReached(f,false));
    AFTarget(f,true);
    for (int k=0;k<400;k++) run(f);
    assert(AFReached(f,true) && sink[0]>0.049f);
    output.mBuffers[0].mDataByteSize-=8;
    AFRender(0,NULL,&input,NULL,&output,NULL,f);
    assert(AFFailed(f) && sink[0]==0);
    AFFree(f);
    printf("PASS: synthetic stereo 48 kHz, 96000-frame fades, max error %.3g, reversal, malformed buffers\n",worst);
}
