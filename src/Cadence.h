#pragma once
#include <math.h>
#include <stdbool.h>
#include <stdint.h>

// Capture and host clocks have different epochs. Only their deltas are comparable.
typedef struct {
    double period, phase, hz, recent[5];
    unsigned samples, slot;
    unsigned overload;
} LVCadence;
typedef struct {
    double step, fraction[2];
    int extra;
    bool reset;
} LVPlan;

// Recognize common capture intervals, including 1000/1001 clocks and
// microsecond PTS rounding. Broader jitter still uses the median below.
static inline int lvCaptureRate(double dt) {
    // Match paired capture jitter on 30/60 without changing the actual
    // duration used by the planner. Other rates use tight PTS tolerance.
    if (fabs(dt-1./30)<.0008) return 30;
    if (fabs(dt-1./60)<.0008) return 60;
    const int rates[]={24,40,45,50};
    for (unsigned i=0;i<sizeof rates/sizeof *rates;i++)
        if (fabs(dt*rates[i]-1.)<.002) return rates[i];
    return 0;
}

static inline LVPlan lvPlan(LVCadence *s, double dt, double hz, double gpu,
                            bool continuous, bool lowLatency) {
    bool validHz=hz>=30 && hz<=360;
    LVPlan p = {.step=validHz?1/hz:1./60};
    if (!validHz || !continuous || !isfinite(dt) || dt<.006 || dt>.069 ||
        !isfinite(gpu) || gpu<0 || fabs(s->hz-hz)>.5) {
        *s=(LVCadence){.hz=validHz?hz:0};
        p.reset=true;
        return p;
    }
    int rate=lvCaptureRate(dt);
    bool recurring=false;
    for (unsigned i=0;rate && i<s->samples;i++)
        if (lvCaptureRate(s->recent[i])==rate) recurring=true;
    if (s->period && dt > s->period*1.78 && !recurring) {
        // A first long interval may be a dropped source frame. Remember
        // it across that reset so recurring VFR pairs do not reset forever.
        *s=(LVCadence){.hz=hz};
        if (rate) {
            s->recent[0]=dt;
            s->samples=s->slot=1;
            s->period=dt;
        }
        p.reset=true;
        return p;
    }
    // A single late USB packet must not turn a 60 Hz source into 40 Hz.
    // Use the last five capture deltas, independently of arrival jitter.
    s->recent[s->slot]=dt;
    s->slot=(s->slot+1)%5;
    if(s->samples<5)s->samples++;
    double sorted[5];
    for(unsigned i=0;i<s->samples;i++){
        unsigned j=i;
        while(j && sorted[j-1]>s->recent[i]){sorted[j]=sorted[j-1];--j;}
        sorted[j]=s->recent[i];
    }
    double measured=sorted[s->samples/2];
    s->period=s->period && fabs(measured-s->period)<.16*s->period?
        .7*s->period+.3*measured : measured;
    // A rolling median aliases alternating capture rates. Use the actual
    // pair when PTS identifies a different cadence from the median.
    // Honor faster pairs immediately. Require a second observation
    // before overriding a faster median with a longer interval.
    if (rate && (recurring || dt<s->period) && fabs(s->period/dt-1.)>.06)
        s->period=dt;
    double fps=1/s->period;
    if(fabs(fps-30)<.8 && fabs(hz-60)<.6) { s->period=2/hz;fps=hz*.5; }
    // A very short pair is unsafe to warp even while the median catches up.
    if(dt<.64*s->period){s->phase=0;return p;}
    if (gpu > s->period*.91) s->overload=3;
    else if (s->overload) s->overload--;
    // A native slot consumes exactly one tick. Preserve the fractional
    // balance across it, e.g. alternating 40 and 60 fps on a 60 Hz panel.
    if (fabs(fps/hz-1.)<.002 && !s->overload) return p;
    if (fps >= hz*.955 || s->overload || (lowLatency && (fps > 36 || gpu > .014))) {
        s->phase=0;
        return p;
    }
    // Lock common cadences despite integer PTS rounding. Prefer an integer
    // display divisor on high refresh panels, e.g. 30->60 and 40->120.
    double slots=hz*s->period;
    int divisor=(int)fmax(1, floor(slots/1.94));
    if (slots >= 2.85 && slots <= 3.14 && !lowLatency && gpu < s->period*.69) divisor=1;
    p.step=divisor/hz;
    double ratio=fmin(lowLatency?2:3,slots/divisor);
    if (fabs(ratio-round(ratio))<.035) ratio=round(ratio);
    if (fabs(ratio-2.5)<.025) ratio=2.5;
    double before=s->phase;
    int n=(int)floor(before + ratio + .5);
    s->phase=before+ratio-n;
    p.extra=n-1;
    for(int i=0;i<p.extra;i++)
        p.fraction[i]=fmax(.10,fmin(.90,(1+i-before)/ratio));
    return p;
}

// afterMinimumDuration is a lower bound. Keep the scheduling margin below
// one refresh even when the output step spans several display refreshes.
static inline double lvMinimumSpacing(double step, double hz) {
    hz = (hz >= 30 && hz <= 360) ? hz : 60;
    return step - .28/hz;
}

// A missed refresh can leave an entire extra frame queued indefinitely
// when we submit exactly as many frames as the display consumes. Observe
// actual originals (never synthetics) and yield one interpolation slot.
// Fields are protected by the same lock as the presentation statistics.
typedef struct {
    uint64_t last, floorSeq;
    unsigned high;
} LVPresentationDelay;

static inline void lvObserveDelay(LVPresentationDelay *d, uint64_t seq,
                                  double delay, double budget) {
    if (seq < d->floorSeq || seq <= d->last) return;
    if (seq - d->last != 1) d->high = 0;
    d->last = seq;
    if (!isfinite(delay) || !isfinite(budget) || budget <= 0 || delay <= budget) d->high = 0;
    else if (d->high < 3) ++d->high;
}

// Allow rendering, the midpoint slot, compositor latency and quantization.
// Only stable two-slot output has a fixed original-to-original interval.
static inline double lvDelayBudget(LVPlan plan, double period, double gpu, bool lowLatency) {
    // Normal mode must never trade a midpoint for lower measured delay.
    if (!lowLatency || plan.reset || plan.extra!=1 || !isfinite(gpu) || gpu<=0 ||
        !isfinite(period) || !isfinite(plan.step) || plan.step<=0 ||
        fabs(period/plan.step-2.)>=.035) return 0;
    return gpu+3.*plan.step;
}

static inline bool lvYieldMidpoint(LVPresentationDelay *d, uint64_t seq,
                                   LVPlan plan, double budget, bool lowLatency) {
    if (!lowLatency || plan.reset) {
        *d = (LVPresentationDelay){.floorSeq=seq};
        return false;
    }
    if (!isfinite(budget) || budget <= 0 || plan.extra != 1 || d->high < 3 || seq <= d->last || seq - d->last > 4)
        return false;
    // Ignore feedback still in flight and limit how often we can intervene.
    d->floorSeq = seq + 16;
    d->high = 0;
    return true;
}

static inline bool lvPendingExpired(double now, double arrival, bool lowLatency) {
    return lowLatency || now - arrival > .035;
}
