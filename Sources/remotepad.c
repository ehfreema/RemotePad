// RemotePad: use the Apple TV Siri Remote (USB-C, gen 3) as a Mac trackpad.
//
// Touch: the private MultitouchSupport framework (macOS attaches the remote's
// touch surface to an AppleMultitouchDevice, family 145) gives finger positions.
// Positions are converted to physical millimetres and run through macOS's own
// parametric trackpad acceleration (IOHIDFamily IOHIDParametricAcceleration),
// using the built-in trackpad's curves and the user's Tracking Speed, so a thumb
// movement moves the pointer exactly as the same finger movement on a trackpad.
//
// Buttons: the remote's consumer-page HID report 0xFB.
//
// Clickpad (centre or ring, one physical button): pressing the centre is the
// left mouse button (move while pressed to drag); pressing the ring is an arrow
// key (repeats while held). The remote re-reports centre/ring as the thumb
// slides, so the pad counts as one press until fully released.
#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/hid/IOHIDManager.h>
#include <IOKit/hidsystem/IOHIDLib.h>
#include <dispatch/dispatch.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "remotepad.h"

// ---- tuning ----------------------------------------------------------------
// Gain on top of the system trackpad curve (the pad is small): eases from kPrecisionBoost for slow,
// deliberate thumb movement to kPointerBoost for flicks, by filtered thumb speed (mm/s).
static const double kPrecisionBoost = 0.85, kPointerBoost = 1.7;
// Extra gain while the pad is held down (click-drag): pressing limits the thumb's travel.
static const double kDragBoost = 5.0;
static const double kPrecisionSpeed = 12.0, kFlickSpeed = 60.0;
// One Euro filter on thumb position: smooths sensor noise when slow, stays responsive when fast.
static const double kFilterMinCutoff = 3.0;  // Hz at rest
static const double kFilterBeta = 0.1;       // extra Hz per mm/s of thumb speed
static const double kFilterDCutoff = 1.0;    // Hz, for the speed estimate
static const double kClickFreeze = 0.10;     // s to ignore movement after a press or release (thumb roll)
static const double kDoubleClick = 0.40;
static const double kRepeatDelay = 0.40, kRepeatRate = 0.045;
// Edge scroll ("click wheel"): a touch that starts in the outer ring scrolls instead of
// moving the pointer -- top/bottom half rolls vertically, left/right half horizontally
// (one axis only). Finger presence is enough; no button press needed.
static const double kScrollRing = 0.75;    // outer 25% of the pad radius: touch-down beyond this fraction engages the scroll wheel
static const double kScrollScale = 10.0;   // scroll pixels per mm of thumb travel

// ---- MultitouchSupport (private) -------------------------------------------
typedef void *MTDeviceRef;
typedef struct { float x, y; } mtPoint;
typedef struct { mtPoint pos, vel; } mtReadout;
typedef struct {
  int frame; double timestamp; int identifier, state, fingerId, handId;
  mtReadout normalized; float size; int zero1; float angle, majorAxis, minorAxis;
  mtReadout mm; int zero2[2]; float density;
} Finger;
typedef int (*MTContactCallbackFunction)(MTDeviceRef, Finger *, int, double, int);
extern CFMutableArrayRef MTDeviceCreateList(void);
extern void MTRegisterContactFrameCallback(MTDeviceRef, MTContactCallbackFunction);
extern void MTUnregisterContactFrameCallback(MTDeviceRef, MTContactCallbackFunction);
extern void MTDeviceStart(MTDeviceRef, int);
extern void MTDeviceStop(MTDeviceRef);
extern int MTDeviceGetFamilyID(MTDeviceRef, int *);
extern int MTDeviceGetSensorSurfaceDimensions(MTDeviceRef, int *, int *);

// ---- macOS trackpad acceleration (port of IOHIDParametricAcceleration) ------
#define FIXED(x) ((x) / 65536.0)
static const double kFrameRate = 67.0, kCursorScale = 96.0 / 67.0;
static const double kTrackpadResolution = 400.0;  // counts per inch (HIDPointerResolution)
static const double kTrackpadReportRate = 120.0;  // HIDPointerReportRate

typedef struct { double index, gl, gp, gc, gq, tsl, tspr; } Curve;
// Built-in trackpad curves, used if none can be read from the registry.
static const Curve kFallbackCurves[] = {
  { 0,      65536, 0,      0,     0, 484966, 1376256 }, { 8192,   64881, 32768,  5243,  0, 478413, 1310720 },
  { 32768,  64225, 43254,  6554,  0, 471859, 1245184 }, { 45056,  62915, 54395,  7864,  0, 465306, 1179648 },
  { 57344,  61604, 65536,  9830,  0, 458752, 1114112 }, { 65536,  60293, 75366,  11796, 0, 458752, 1048576 },
  { 98304,  58327, 85197,  13763, 0, 458752, 983040 },  { 131072, 56361, 95027,  15729, 0, 458752, 917504 },
  { 163840, 54395, 108790, 18350, 0, 458752, 851968 },  { 196608, 65536, 123208, 23593, 0, 458752, 786432 },
};
static Curve gCurves[16];
static int gCurveCount;
static struct { Curve c; double m0, b0, m1, b1, t0, t1; double index; } gAccel = { .index = -1 };

static double curveParam(CFDictionaryRef d, CFStringRef key) {
  CFNumberRef n = CFDictionaryGetValue(d, key);
  int64_t v = 0;
  if (n) CFNumberGetValue(n, kCFNumberSInt64Type, &v);
  return (double)v;
}

static void loadCurves(void) {
  gCurveCount = 0;
  io_iterator_t it;
  if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleMultitouchDevice"), &it) == KERN_SUCCESS) {
    io_object_t s;
    while (!gCurveCount && (s = IOIteratorNext(it))) {
      CFArrayRef a = IORegistryEntryCreateCFProperty(s, CFSTR("HIDAccelCurves"), NULL, 0);
      if (a && CFGetTypeID(a) == CFArrayGetTypeID()) {
        for (CFIndex i = 0; i < CFArrayGetCount(a) && gCurveCount < 16; i++) {
          CFDictionaryRef d = CFArrayGetValueAtIndex(a, i);
          gCurves[gCurveCount++] = (Curve){
            curveParam(d, CFSTR("HIDAccelIndex")), curveParam(d, CFSTR("HIDAccelGainLinear")),
            curveParam(d, CFSTR("HIDAccelGainParabolic")), curveParam(d, CFSTR("HIDAccelGainCubic")),
            curveParam(d, CFSTR("HIDAccelGainQuartic")), curveParam(d, CFSTR("HIDAccelTangentSpeedLinear")),
            curveParam(d, CFSTR("HIDAccelTangentSpeedParabolicRoot")) };
        }
      }
      if (a) CFRelease(a);
      IOObjectRelease(s);
    }
    IOObjectRelease(it);
  }
  if (!gCurveCount) {
    gCurveCount = sizeof kFallbackCurves / sizeof kFallbackCurves[0];
    memcpy(gCurves, kFallbackCurves, sizeof kFallbackCurves);
  }
  for (int i = 0; i < gCurveCount; i++) {  // fixed point -> double
    Curve *c = &gCurves[i];
    c->index = FIXED(c->index); c->gl = FIXED(c->gl); c->gp = FIXED(c->gp); c->gc = FIXED(c->gc);
    c->gq = FIXED(c->gq); c->tsl = FIXED(c->tsl); c->tspr = FIXED(c->tspr);
  }
}

// Same construction as IOHIDParametricAcceleration::CreateWithParameters.
static void buildAccel(double index) {
  if (index == gAccel.index) return;
  int cur = 0;
  for (int i = 0; i < gCurveCount; i++) if (index >= gCurves[i].index) cur = i;
  Curve c = gCurves[cur];
  if (gCurves[cur].index < index && cur + 1 < gCurveCount) {
    const Curve *lo = &gCurves[cur], *hi = &gCurves[cur + 1];
    double r = (index - lo->index) / (hi->index - lo->index);
    c = (Curve){ lo->index + r * (hi->index - lo->index), lo->gl + r * (hi->gl - lo->gl), lo->gp + r * (hi->gp - lo->gp),
                 lo->gc + r * (hi->gc - lo->gc), lo->gq + r * (hi->gq - lo->gq), lo->tsl + r * (hi->tsl - lo->tsl),
                 lo->tspr + r * (hi->tspr - lo->tspr) };
  }
  gAccel.c = c; gAccel.index = index;
  gAccel.t0 = gAccel.t1 = INFINITY;
  if (c.tsl != 0) {
    double x = c.tsl;
    double y0 = c.gl * x + pow(c.gp * x, 2) + pow(c.gc * x, 3) + pow(c.gq * x, 4);
    gAccel.m0 = c.gl + 2 * x * pow(c.gp, 2) + 3 * x * x * pow(c.gc, 3) + 4 * pow(x, 3) * pow(c.gq, 4);
    gAccel.b0 = y0 - gAccel.m0 * x;
    gAccel.t0 = x;
    if (c.tspr != 0) {
      double y1 = gAccel.m0 * c.tspr + gAccel.b0;
      gAccel.m1 = 2 * y1 * gAccel.m0;
      gAccel.b1 = y1 * y1 - gAccel.m1 * c.tspr;
      gAccel.t1 = c.tspr;
    }
  } else if (c.tspr != 0) {
    double x = c.tspr;
    double y0 = c.gl * x + pow(c.gp * x, 2) + pow(c.gc * x, 3) + pow(c.gq * x, 4);
    gAccel.m1 = c.gl + 2 * x * pow(c.gp, 2) + 3 * x * x * pow(c.gc, 3) + 4 * pow(x, 3) * pow(c.gq, 4);
    gAccel.b1 = y0 * y0 - gAccel.m1 * x;
    gAccel.t0 = x;
  }
}

// IOHIDParametricAcceleration::multiplier
static double accelOut(double value) {
  value /= kTrackpadResolution / kFrameRate;
  const Curve *c = &gAccel.c;
  double y;
  if (value <= gAccel.t0) y = c->gl * value + pow(c->gp * value, 2) + pow(c->gc * value, 3) + pow(c->gq * value, 4);
  else if (value <= gAccel.t1 && gAccel.t0 == c->tsl) y = gAccel.m0 * value + gAccel.b0;
  else y = sqrt(gAccel.m1 * value + gAccel.b1);
  return y * kCursorScale;
}

static double trackingSpeed(void) {
  CFPreferencesAppSynchronize(kCFPreferencesAnyApplication);
  CFPropertyListRef v = CFPreferencesCopyValue(CFSTR("com.apple.trackpad.scaling"), kCFPreferencesAnyApplication,
                                               kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
  double d = 1.0;
  if (v && CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue(v, kCFNumberDoubleType, &d);
  if (v) CFRelease(v);
  return d;
}

// ---- shared state ----------------------------------------------------------
enum { PRESS_IDLE, PRESS_CLICK, PRESS_KEY };
static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static int gPress = PRESS_IDLE;
static int gPressKey = -1;  // arrow key code if the press started on the ring, else -1
static int gScrollMode;     // 0 none, 1 vertical, 2 horizontal, 3 both (locked at touch-down)
static bool gScrolling;
static double gScrollAccX, gScrollAccY;  // sub-pixel scroll remainders
static double gScrollStartNx, gScrollStartNy;  // touch-down position, for inward-roll signs
static double gWheelAngle;  // finger angle around pad centre at previous frame (screen coords, y down)
static bool gWheelOn;
static bool gTouchActive;   // finger is down; scroll mode is classified once, at first contact
static double gFreezeUntil;
static bool gBaseline;
static double gLastX, gLastY, gLastTs;  // mm, s
static bool gFiltOn;
static double gFX, gFY, gFDx, gFDy, gFTs;
static double gSurfaceW = 27.75, gSurfaceH = 27.75;   // mm
static CFMutableArrayRef gDevices;
static volatile bool gEnabled = true;
static bool gReverseScroll = false;  // wheel direction: normal by default; reverse flips it
static bool gVerticalOnly = true;    // ring scrolls vertically only; off: left/right halves scroll horizontally
static bool gConnected;
static rp_connection_handler gConnHandler;
static rp_siri_handler gSiriHandler;

static double now(void) { return CFAbsoluteTimeGetCurrent(); }

static CGPoint cursorPos(void) {
  CGEventRef e = CGEventCreate(NULL);
  CGPoint p = CGEventGetLocation(e);
  CFRelease(e);
  return p;
}

static CGPoint clampToDisplays(CGPoint p) {
  uint32_t n = 0;
  CGDirectDisplayID d;
  if (CGGetDisplaysWithPoint(p, 1, &d, &n) == kCGErrorSuccess && n > 0) return p;
  CGDirectDisplayID ids[16];
  CGGetActiveDisplayList(16, ids, &n);
  CGPoint best = p; double bestDist = INFINITY;
  for (uint32_t i = 0; i < n; i++) {
    CGRect r = CGDisplayBounds(ids[i]);
    CGPoint c = { fmin(fmax(p.x, CGRectGetMinX(r)), CGRectGetMaxX(r) - 1),
                  fmin(fmax(p.y, CGRectGetMinY(r)), CGRectGetMaxY(r) - 1) };
    double dist = hypot(c.x - p.x, c.y - p.y);
    if (dist < bestDist) { bestDist = dist; best = c; }
  }
  return best;
}

static void moveCursor(double dx, double dy, bool drag) {
  CGPoint cur = cursorPos();
  CGPoint p = clampToDisplays(CGPointMake(cur.x + dx, cur.y + dy));
  CGEventRef e = CGEventCreateMouseEvent(NULL, drag ? kCGEventLeftMouseDragged : kCGEventMouseMoved, p, kCGMouseButtonLeft);
  CGEventSetIntegerValueField(e, kCGMouseEventDeltaX, (int64_t)lround(dx));
  CGEventSetIntegerValueField(e, kCGMouseEventDeltaY, (int64_t)lround(dy));
  CGEventPost(kCGHIDEventTap, e);
  CFRelease(e);
}

static void scrollWheel(int dxPx, int dyPx, int phase) {
  CGEventRef e = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, dyPx, dxPx, 0);
  if (!e) return;
  CGEventSetIntegerValueField(e, kCGScrollWheelEventIsContinuous, 1);
  CGEventSetIntegerValueField(e, kCGScrollWheelEventScrollPhase, phase);
  CGEventSetIntegerValueField(e, kCGScrollWheelEventDeltaAxis1, dyPx);
  CGEventSetIntegerValueField(e, kCGScrollWheelEventDeltaAxis2, dxPx);
  CGEventSetDoubleValueField(e, kCGScrollWheelEventFixedPtDeltaAxis1, dyPx);
  CGEventSetDoubleValueField(e, kCGScrollWheelEventFixedPtDeltaAxis2, dxPx);
  CGEventPost(kCGHIDEventTap, e);
  CFRelease(e);
}

// The pad is a circle: classify by radius and by the angle of the touch-down point.
// Top/bottom half scrolls vertically, left/right half horizontally: one axis only.
static int scrollModeFor(double x, double y) {
  double dx = x - gSurfaceW / 2, dy = y - gSurfaceH / 2;
  double r = hypot(dx, dy);
  if (r < kScrollRing * gSurfaceW / 2) return 0;
  if (gVerticalOnly) return 1;
  return fabs(dy) >= fabs(dx) ? 1 : 2;
}

static void mouseButton(CGEventType type, CGMouseButton b, int clicks) {
  CGEventRef e = CGEventCreateMouseEvent(NULL, type, cursorPos(), b);
  CGEventSetIntegerValueField(e, kCGMouseEventClickState, clicks);
  CGEventPost(kCGHIDEventTap, e);
  CFRelease(e);
}

// ---- touch -------------------------------------------------------------------
static int gClickCount;
static double gLastClickTime;
static CGPoint gLastClickPos;

static int nextClickCount(void) {
  double t = now();
  CGPoint p = cursorPos();
  gClickCount = (t - gLastClickTime < kDoubleClick && hypot(p.x - gLastClickPos.x, p.y - gLastClickPos.y) < 6) ? gClickCount + 1 : 1;
  gLastClickTime = t; gLastClickPos = p;
  return gClickCount;
}

static int touchCallback(MTDeviceRef dev, Finger *f, int n, double ts, int frame) {
  (void)dev; (void)frame;
  double sx = 0, sy = 0;
  int touching = 0;
  for (int i = 0; i < n; i++) {
    if (f[i].state < 3 || f[i].state > 5) continue;  // 3 make, 4 touching, 5 break
    sx += f[i].normalized.pos.x; sy += f[i].normalized.pos.y;
    touching++;
  }

  pthread_mutex_lock(&gLock);
  if (!touching) {
    gBaseline = false; gFiltOn = false;
    bool wasScrolling = gScrolling;
    gScrolling = false; gScrollMode = 0; gScrollAccX = gScrollAccY = 0; gWheelOn = false; gTouchActive = false;
    pthread_mutex_unlock(&gLock);
    if (wasScrolling) scrollWheel(0, 0, kCGScrollPhaseEnded);
    return 0;
  }
  double x = sx / touching * gSurfaceW, y = sy / touching * gSurfaceH;  // mm, y grows upward
  if (!gFiltOn) {
    gFX = x; gFY = y; gFDx = gFDy = 0; gFTs = ts; gFiltOn = true;
  } else {
    double dt = ts - gFTs;
    if (dt <= 0 || dt > 0.1) dt = 1.0 / 120;
    gFTs = ts;
    double ad = 1.0 / (1.0 + 1.0 / (2 * M_PI * kFilterDCutoff * dt));
    gFDx += ad * ((x - gFX) / dt - gFDx);
    gFDy += ad * ((y - gFY) / dt - gFDy);
    double cutoff = kFilterMinCutoff + kFilterBeta * hypot(gFDx, gFDy);
    double a = 1.0 / (1.0 + 1.0 / (2 * M_PI * cutoff * dt));
    gFX += a * (x - gFX);
    gFY += a * (y - gFY);
  }
  x = gFX; y = gFY;

  if (!gBaseline || ts - gLastTs > 0.1) {
    bool freshTouch = !gBaseline;
    if (freshTouch) {
      gAccel.index = -2;  // re-read Tracking Speed at each touch-down
      // iPod wheel: track the finger's angle around the pad centre (screen coords, y down).
      double wrx = x - gSurfaceW / 2, wry = -(y - gSurfaceH / 2);
      gWheelAngle = atan2(wry, wrx); gWheelOn = hypot(wrx, wry) > 1.0;
      if (!gTouchActive) {
        // Classified once, at first contact only: edge presence there engages
        // scroll for this whole touch; starting in the centre never scrolls,
        // however far the finger later drags. (A press already in progress
        // means click/drag wins.)
        gScrollStartNx = x / gSurfaceW; gScrollStartNy = y / gSurfaceH;
        gScrollMode = gPress == PRESS_IDLE ? scrollModeFor(x, y) : 0;
        gScrollAccX = gScrollAccY = 0;
        gTouchActive = true;
      }
    }
    gBaseline = true; gLastX = x; gLastY = y; gLastTs = ts;
    pthread_mutex_unlock(&gLock);
    if (gAccel.index == -2) buildAccel(trackingSpeed());
    return 0;
  }
  double dxmm = x - gLastX, dymm = y - gLastY, dtms = (ts - gLastTs) * 1000.0;
  gLastX = x; gLastY = y; gLastTs = ts;
  bool frozen = now() < gFreezeUntil || !gEnabled;
  bool drag = gPress == PRESS_CLICK;
  double speed = hypot(gFDx, gFDy);
  // iPod-wheel scroll: drive comes from the angle swept around the pad centre
  // (rolling in a circle keeps one direction) plus any inward roll toward the
  // centre. Clockwise/inward scrolls down/right (natural-trackpad direction).
  int scrollMode = gPress == PRESS_IDLE ? gScrollMode : 0;
  int scrollPx = 0, scrollPy = 0;
  bool scrollBegan = false;
  if (scrollMode && !frozen) {
    double wrx = x - gSurfaceW / 2, wry = -(y - gSurfaceH / 2);
    double wr = hypot(wrx, wry);
    double drive = 0;  // mm of wheel roll, + = clockwise / inward
    if (gWheelOn && wr > 1.0) {
      double ang = atan2(wry, wrx);
      double dth = ang - gWheelAngle;
      while (dth > M_PI) dth -= 2 * M_PI;
      while (dth < -M_PI) dth += 2 * M_PI;
      gWheelAngle = ang;
      double arc = wr * dth;                                        // tangential travel
      double radialOut = (wrx * dxmm + wry * (-dymm)) / wr;         // outward travel
      drive = arc - radialOut;
    } else if (wr > 1.0) {
      gWheelAngle = atan2(wry, wrx); gWheelOn = true;
    }
    double sgn = gReverseScroll ? 1.0 : -1.0;
    if (scrollMode & 1) gScrollAccY += sgn * drive * kScrollScale;
    if (scrollMode & 2) gScrollAccX += sgn * drive * kScrollScale;
    scrollPx = (int)lround(gScrollAccX); scrollPy = (int)lround(gScrollAccY);
    gScrollAccX -= scrollPx; gScrollAccY -= scrollPy;
    if ((scrollPx || scrollPy) && !gScrolling) { gScrolling = true; scrollBegan = true; }
  }
  pthread_mutex_unlock(&gLock);
  if (frozen) return 0;
  if (scrollMode) {
    if (scrollBegan) scrollWheel(0, 0, kCGScrollPhaseBegan);
    if (scrollPx || scrollPy) scrollWheel(scrollPx, scrollPy, kCGScrollPhaseChanged);
    return 0;
  }

  // mm -> trackpad counts, then IOHIDPointerAccelerator::accelerate.
  double cx = dxmm / 25.4 * kTrackpadResolution, cy = -dymm / 25.4 * kTrackpadResolution;
  double period = 1000.0 / kTrackpadReportRate;
  double rateMul = period / fmax(dtms, period);
  double velocity = hypot(cx, cy) * rateMul;  // continuous (Apple floors integer counts; ours are fractional)
  if (velocity < FIXED(1)) velocity = FIXED(1);
  double mult = accelOut(velocity) / velocity;
  double t = fmin(fmax((speed - kPrecisionSpeed) / (kFlickSpeed - kPrecisionSpeed), 0), 1);
  double boost = kPrecisionBoost + (kPointerBoost - kPrecisionBoost) * t * t * (3 - 2 * t);
  if (drag) boost *= kDragBoost;
  moveCursor(cx * mult * boost, cy * mult * boost, drag);
  return 0;
}

static void attachTouch(void) {
  pthread_mutex_lock(&gLock);
  if (gDevices) {
    for (CFIndex i = 0; i < CFArrayGetCount(gDevices); i++) {
      MTDeviceRef d = (MTDeviceRef)CFArrayGetValueAtIndex(gDevices, i);
      int fam = 0; MTDeviceGetFamilyID(d, &fam);
      if (fam == 145) { MTUnregisterContactFrameCallback(d, touchCallback); MTDeviceStop(d); }
    }
    CFRelease(gDevices);
  }
  gDevices = MTDeviceCreateList();
  int found = 0;
  for (CFIndex i = 0; i < CFArrayGetCount(gDevices); i++) {
    MTDeviceRef d = (MTDeviceRef)CFArrayGetValueAtIndex(gDevices, i);
    int fam = 0; MTDeviceGetFamilyID(d, &fam);
    if (fam != 145) continue;
    int w = 0, h = 0;
    if (MTDeviceGetSensorSurfaceDimensions(d, &w, &h) == 0 && w > 0 && h > 0) { gSurfaceW = w / 100.0; gSurfaceH = h / 100.0; }
    MTRegisterContactFrameCallback(d, touchCallback);
    MTDeviceStart(d, 0);
    found++;
  }
  gBaseline = false;
  pthread_mutex_unlock(&gLock);
  fprintf(stderr, "remotepad: touch surfaces attached: %d (%.2f x %.2f mm)\n", found, gSurfaceW, gSurfaceH);
}

static void touchArrived(void *ctx, io_iterator_t it) {
  (void)ctx;
  bool any = false;
  io_object_t o;
  while ((o = IOIteratorNext(it))) { any = true; IOObjectRelease(o); }
  if (any) attachTouch();
}

// ---- buttons ---------------------------------------------------------------
enum {
  B1_TV = 0x01, B1_VOLUP = 0x02, B1_VOLDN = 0x04, B1_SELECT = 0x08,
  B1_POWER = 0x10, B1_SIRI = 0x20, B1_BACK = 0x40, B1_MUTE = 0x80,
  B2_PLAY = 0x01, B2_UP = 0x02, B2_RIGHT = 0x04, B2_DOWN = 0x08, B2_LEFT = 0x10,
};
static uint8_t gB1, gB2;
static CFRunLoopTimerRef gRepeatTimer;
static CGKeyCode gRepeatKey;

static void postKey(CGKeyCode k, bool down) {
  CGEventRef e = CGEventCreateKeyboardEvent(NULL, k, down);
  CGEventSetFlags(e, CGEventGetFlags(e) & ~(kCGEventFlagMaskCommand | kCGEventFlagMaskShift | kCGEventFlagMaskAlternate | kCGEventFlagMaskControl));
  CGEventPost(kCGHIDEventTap, e);
  CFRelease(e);
}

static void repeatFire(CFRunLoopTimerRef t, void *ctx) { (void)t; (void)ctx; postKey(gRepeatKey, true); }

static void stopRepeat(void) {
  if (gRepeatTimer) { CFRunLoopTimerInvalidate(gRepeatTimer); CFRelease(gRepeatTimer); gRepeatTimer = NULL; }
}

static void startRepeat(CGKeyCode k) {
  stopRepeat();
  gRepeatKey = k;
  gRepeatTimer = CFRunLoopTimerCreate(NULL, now() + kRepeatDelay, kRepeatRate, 0, 0, repeatFire, NULL);
  CFRunLoopAddTimer(CFRunLoopGetMain(), gRepeatTimer, kCFRunLoopCommonModes);
}

static void pressBegan(int key) {
  pthread_mutex_lock(&gLock);
  gPress = key >= 0 ? PRESS_KEY : PRESS_CLICK;
  gPressKey = key;
  gFreezeUntil = now() + kClickFreeze;
  gBaseline = false;
  pthread_mutex_unlock(&gLock);
  if (key >= 0) {
    postKey((CGKeyCode)key, true);
    startRepeat((CGKeyCode)key);
  } else {
    mouseButton(kCGEventLeftMouseDown, kCGMouseButtonLeft, nextClickCount());
  }
}

static void pressEnded(void) {
  pthread_mutex_lock(&gLock);
  int was = gPress, key = gPressKey;
  gPress = PRESS_IDLE;
  gBaseline = false;
  gFreezeUntil = now() + kClickFreeze;
  pthread_mutex_unlock(&gLock);
  if (was == PRESS_KEY) {
    stopRepeat();
    postKey((CGKeyCode)key, false);
  } else if (was == PRESS_CLICK) {
    mouseButton(kCGEventLeftMouseUp, kCGMouseButtonLeft, gClickCount);
  }
}

// TV button: tap = Mission Control, hold (0.5 s) = Notification Center (Globe+N).
static CFRunLoopTimerRef gTVTimer;
static bool gTVHeld, gTVFired;

static void toggleNotificationCenter(void) {
  for (int d = 1; d >= 0; d--) {
    CGEventRef e = CGEventCreateKeyboardEvent(NULL, 45, d);  // N
    CGEventSetFlags(e, kCGEventFlagMaskSecondaryFn);
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
  }
}

static void tvHoldFire(CFRunLoopTimerRef t, void *ctx) {
  (void)t; (void)ctx;
  if (gTVHeld && !gTVFired) {
    gTVFired = true;
    toggleNotificationCenter();
  }
}

static void handleButtons(uint8_t b1, uint8_t b2) {
  const uint8_t dirs = B2_UP | B2_RIGHT | B2_DOWN | B2_LEFT;
  bool padWas = (gB1 & B1_SELECT) || (gB2 & dirs), padNow = (b1 & B1_SELECT) || (b2 & dirs);
  uint8_t down1 = b1 & ~gB1, up1 = gB1 & ~b1;
  gB1 = b1; gB2 = b2;

  // Clickpad: one button from first press until fully released.
  if (padNow && !padWas) {
    int key = -1;
    if (!(b1 & B1_SELECT)) key = (b2 & B2_UP) ? 126 : (b2 & B2_DOWN) ? 125 : (b2 & B2_LEFT) ? 123 : 124;
    pressBegan(key);
  }
  if (!padNow && padWas && gPress != PRESS_IDLE) pressEnded();

  // Back -> right click.
  if (down1 & B1_BACK) mouseButton(kCGEventRightMouseDown, kCGMouseButtonRight, 1);
  if (up1 & B1_BACK) mouseButton(kCGEventRightMouseUp, kCGMouseButtonRight, 1);

  // Siri -> dictation (handled by the app).
  if ((down1 & B1_SIRI) && gSiriHandler) gSiriHandler(true);
  if ((up1 & B1_SIRI) && gSiriHandler) gSiriHandler(false);

  // Power -> Control Center (Globe+C).
  if (down1 & B1_POWER) {
    for (int d = 1; d >= 0; d--) {
      CGEventRef e = CGEventCreateKeyboardEvent(NULL, 8, d);
      CGEventSetFlags(e, kCGEventFlagMaskSecondaryFn);
      CGEventPost(kCGHIDEventTap, e);
      CFRelease(e);
    }
  }

  // TV button: tap -> Mission Control; hold 0.5 s -> Notification Center.
  if (down1 & B1_TV) {
    gTVHeld = true; gTVFired = false;
    if (gTVTimer) { CFRunLoopTimerInvalidate(gTVTimer); CFRelease(gTVTimer); }
    gTVTimer = CFRunLoopTimerCreate(NULL, now() + 0.5, 0, 0, 0, tvHoldFire, NULL);
    CFRunLoopAddTimer(CFRunLoopGetMain(), gTVTimer, kCFRunLoopCommonModes);
  }
  if (up1 & B1_TV) {
    gTVHeld = false;
    if (gTVTimer) { CFRunLoopTimerInvalidate(gTVTimer); CFRelease(gTVTimer); gTVTimer = NULL; }
    if (!gTVFired) system("/usr/bin/open -a 'Mission Control' &");
    gTVFired = false;
  }
}

static void reportCallback(void *ctx, IOReturn r, void *sender, IOHIDReportType type, uint32_t id, uint8_t *rep, CFIndex len) {
  (void)ctx; (void)r; (void)sender; (void)type;
  if (getenv("REMOTEPAD_DEBUG") && len >= 3) fprintf(stderr, "buttons %02x %02x %02x press=%d\n", rep[0], rep[1], rep[2], gPress);
  if (id == 0xFB && len >= 3) handleButtons(gEnabled ? rep[1] : 0, gEnabled ? rep[2] : 0);
}

static void deviceMatched(void *ctx, IOReturn r, void *sender, IOHIDDeviceRef dev) {
  (void)ctx; (void)r; (void)sender;
  uint8_t *buf = malloc(64);
  IOHIDDeviceRegisterInputReportCallback(dev, buf, 64, reportCallback, NULL);
  fprintf(stderr, "remotepad: buttons attached\n");
  gConnected = true;
  if (gConnHandler) gConnHandler(true);
}

static void deviceRemoved(void *ctx, IOReturn r, void *sender, IOHIDDeviceRef dev) {
  (void)ctx; (void)r; (void)sender; (void)dev;
  handleButtons(0, 0);  // release anything held
  fprintf(stderr, "remotepad: remote disconnected\n");
  gConnected = false;
  if (gConnHandler) gConnHandler(false);
}

static CFDictionaryRef matchFor(int pid) {
  CFMutableDictionaryRef m = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  int vid = 76, page = 12, usage = 1;
  CFNumberRef nv = CFNumberCreate(NULL, kCFNumberIntType, &vid), np = CFNumberCreate(NULL, kCFNumberIntType, &pid),
              ng = CFNumberCreate(NULL, kCFNumberIntType, &page), nu = CFNumberCreate(NULL, kCFNumberIntType, &usage);
  CFDictionarySetValue(m, CFSTR(kIOHIDVendorIDKey), nv);
  CFDictionarySetValue(m, CFSTR(kIOHIDProductIDKey), np);
  CFDictionarySetValue(m, CFSTR(kIOHIDPrimaryUsagePageKey), ng);
  CFDictionarySetValue(m, CFSTR(kIOHIDPrimaryUsageKey), nu);
  CFRelease(nv); CFRelease(np); CFRelease(ng); CFRelease(nu);
  return m;
}

// ---- public API ------------------------------------------------------------
void rp_set_enabled(bool on) { gEnabled = on; if (!on) handleButtons(0, 0); }
void rp_set_reverse_scroll(bool on) {
  pthread_mutex_lock(&gLock);
  gReverseScroll = on;
  pthread_mutex_unlock(&gLock);
}
void rp_set_vertical_only(bool on) {
  pthread_mutex_lock(&gLock);
  gVerticalOnly = on;
  pthread_mutex_unlock(&gLock);
}
void rp_set_siri_handler(rp_siri_handler h) { gSiriHandler = h; }
void rp_set_connection_handler(rp_connection_handler h) { gConnHandler = h; if (h) h(gConnected); }

bool rp_input_monitoring_granted(void) {
  return IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted;
}

void rp_start(void) {
  setvbuf(stderr, NULL, _IOLBF, 0);
  const void *keys[] = { kAXTrustedCheckOptionPrompt };
  const void *vals[] = { kCFBooleanTrue };
  CFDictionaryRef opts = CFDictionaryCreate(NULL, keys, vals, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  if (!AXIsProcessTrustedWithOptions(opts))
    fprintf(stderr, "remotepad: needs Accessibility permission (System Settings > Privacy & Security > Accessibility)\n");
  CFRelease(opts);

  loadCurves();
  buildAccel(trackingSpeed());
  fprintf(stderr, "remotepad: %d acceleration curves, tracking speed %.2f\n", gCurveCount, gAccel.index);

  // Buttons.
  IOHIDManagerRef mgr = IOHIDManagerCreate(NULL, kIOHIDOptionsTypeNone);
  CFDictionaryRef ms[] = { matchFor(788), matchFor(789), matchFor(790) };
  CFArrayRef arr = CFArrayCreate(NULL, (const void **)ms, 3, &kCFTypeArrayCallBacks);
  IOHIDManagerSetDeviceMatchingMultiple(mgr, arr);
  IOHIDManagerRegisterDeviceMatchingCallback(mgr, deviceMatched, NULL);
  IOHIDManagerRegisterDeviceRemovalCallback(mgr, deviceRemoved, NULL);
  // Common modes: while the app's own menu is open the main run loop is in event-tracking mode,
  // and button reports must still be delivered then.
  IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), kCFRunLoopCommonModes);
  IOReturn r = IOHIDManagerOpen(mgr, kIOHIDOptionsTypeNone);
  if (r) {
    fprintf(stderr, "remotepad: HID open failed 0x%x, requesting Input Monitoring\n", r);
    IOHIDRequestAccess(kIOHIDRequestTypeListenEvent);
  }

  // Touch, re-attached whenever the remote (re)connects.
  IONotificationPortRef port = IONotificationPortCreate(kIOMainPortDefault);
  CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port), kCFRunLoopCommonModes);
  io_iterator_t it;
  IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, IOServiceMatching("AppleEmbeddedBluetoothTouch"), touchArrived, NULL, &it);
  touchArrived(NULL, it);
  attachTouch();

  fprintf(stderr, "remotepad: running\n");
}
