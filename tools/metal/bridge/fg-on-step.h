// WINMAC_METALFX_FG_ON_STEP=1 (off unless set; needs WINMAC_MTL4_PRESENT_WHEN_DONE=1): with a frame-rate limit the made
// pictures keep their step of the screen. A made picture is shown when it is ready, at the screen's next step. The limit and
// the screen run alike (33.3 ms are four steps of 120 Hz), so frames that are ready close to a step stay close to it: one
// catches it, the next one just misses it, and pictures stand 8 and 25 ms in place of 16.7 for the whole drive. Which drive
// gets that is chance.
// Here a made picture goes up a whole frame after the last one though it was ready sooner. One that is later than that moves
// the step back. It moves forward again when several frames in a row had a step to spare, and a millisecond.
#pragma once
#include <math.h>

#define ON_STEP (1.0 / 120)
enum { ON_STEP_FRAMES = 4 };
typedef struct {
    double slot;   // when the last made picture was to be on the screen, or was
    double least;  // the shortest time from ready to the screen, lately
    int early;     // frames in a row that could have been a step earlier
    int ahead;     // a picture asked for in the middle of a step comes so many whole steps after the next (plus 1; 0: not known)
    int off;       // held pictures that came a step beside the one meant, lately: later above 0, earlier below
    unsigned long long frame;
} OnStep;

// Steps of a frame at the rate asked for; 0: its frames are no whole number of steps, or not known.
static int on_step_steps(double frame_s)
{
    double steps = frame_s / ON_STEP, whole = rint(steps);
    return whole >= 2 && whole <= 12 && fabs(steps - whole) < 0.12 ? (int)whole : 0;
}

// The made picture of `frame` is ready at `now`. The moment to ask for, 0: as soon as it can. It lies in the middle between
// two steps. A MacBook's own screen shows a picture not at the step after that, but at the one after it (12.5 ms after the
// moment in 660 of 662, macOS 27, M5 Pro); on_step_shown corrects it where it is otherwise.
static double on_step_at(OnStep *s, unsigned long long frame, double now, double frame_s)
{
    int steps = on_step_steps(frame_s);
    double next = s->slot + steps * ON_STEP;
    int follows = frame == s->frame + 1;
    s->frame = frame;
    if (!steps || !follows || !(s->slot > 0) || !(s->least > 0) || fabs(next - now) > 0.1) {
        s->early = 0;
        s->slot = 0; // the screen tells it (on_step_shown)
        return 0;
    }
    double room = next - (now + s->least);
    if (room < 0) { // too late for it: the next step it can come at
        s->early = 0;
        s->slot = next + ceil(-room / ON_STEP) * ON_STEP;
        return 0;
    }
    s->early = room >= ON_STEP + 0.001 ? s->early + 1 : 0;
    if (s->early >= ON_STEP_FRAMES) {
        s->early = 0;
        next -= ON_STEP;
    }
    s->slot = next;
    return next - (0.5 + (s->ahead ? s->ahead - 1 : 1)) * ON_STEP;
}

// The made picture of `frame`, ready at `ready`, came on the screen at `time`; `held`: it was asked to wait.
static void on_step_shown(OnStep *s, unsigned long long frame, double ready, double time, int held)
{
    double took = time - ready;
    if (!(time > 0) || !(took > 0 && took < 0.06)) return;
    if (held && frame == s->frame) {
        double beside = rint((time - s->slot) / ON_STEP);
        if (beside > 0) s->least = fmax(s->least, took - ON_STEP); // was thought in time
        // Again and again the same way: this screen counts otherwise. One that comes late may just have been late; one that
        // was held and comes early cannot, so that does not fade.
        s->off += beside > 0 ? 2 : beside < 0 ? -2 : s->off > 0 ? -1 : 0;
        if (s->off >= 6 || s->off <= -6) {
            int now = (s->ahead ? s->ahead - 1 : 1) + (s->off > 0 ? 1 : -1);
            s->ahead = 1 + (now < 0 ? 0 : now > 2 ? 2 : now);
            s->off = 0;
        }
    }
    // Follows a longer way slowly, a shorter one at once.
    if (!held) s->least = s->least > 0 && took > s->least ? s->least + 0.02 * fmin(took - s->least, ON_STEP) : took;
    if (frame == s->frame) s->slot = time;
    else if (frame + 1 == s->frame && s->slot > 0) s->slot += remainder(time - s->slot, ON_STEP); // only where the steps lie
}
