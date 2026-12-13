// Virtual gamepad (Nintendo button positions) + physical controllers (GameController), handed to the host through dm_input_set and dm_pad_set_player (hle_hid.c, bit layout in dm_input.h).
//   Two layouts, three in handheld mode, picked in the in-game menu (GameMenu.swift) that the menu button at the top centre (a gear) opens; the choice is kept in NSUserDefaults (each game is its own app, so per game); the first launch uses the game profile's pad_layout (DM_GAME_PAD_LAYOUT).
//   The menu button stays while a physical controller is connected, so the menu is there in every layout and with every controller.
//   Tap (touch): no control but the menu button, every other touch goes to the game's local touch viewport; offered only while the game is in handheld mode, the only one in which it reads the touch screen (Balatro, played by touch).
//   Custom (layout 3): an editable copy of the layout it was made from, one node per control (the D-pad's four arms share a node): centre (relative to the controls rectangle), size and opacity multipliers, hidden, locked,
//     plus a global size and opacity. The in-game menu's button-layout editor drags nodes, adjusts them with sliders, and has a button test that names the control under the finger; game input pauses while it is open.
//     The custom layout and the pad preferences (floating left stick, stick sensitivity, A/B swap) persist per game (NSUserDefaults keys carry the title ID; each game is its own app besides).
//   2D (simple): top corners ZL above L (one column), ZR above R likewise, teardrops with the tip toward the screen corner; − and + side by side at the top centre; the left stick in the bottom-left corner (fixed ring, tilt measured from the ring centre, small dead zone);
//     the A (right) B (bottom) X (top) Y (left) diamond in the bottom-right corner, sliding a finger between keys switches keys. Each bottom corner holds a single control, so it sits close in (reaching halfway into the side safe-area inset).
//   3D (full, Pro Controller style): everything in 2D (left stick and diamond keep their place and size), plus a D-pad (inward of and below the left stick, 8-way), a right stick that is not drawn
//     (a touch landing in the right third of the screen on no control holds it: centred where it lands, the centre dragged along once the finger passes the stick radius) and L3 / R3 (small round keys in the top row, inward of ZL / ZR).
//     Breath of the Wild crouches with L3 and uses the scope with R3; 3D World and Breath of the Wild turn the camera with the right stick.
//   Touch-down ownership: the menu button where it is nearer than a locked key (a view of its own, DmMenuButton), locked keys next (shoulders, − / +, L3 / R3), then whichever of the diamond, the D-pad and the left stick has the smallest distance / grab radius (the left stick's grab circle borders the D-pad),
//     then in 3D the right stick for a touch in the right third.
//   Everything hugs the edges and corners to leave the picture room; controls sit over the picture, one CAShapeLayer each: a press only swaps the fill, a stick only moves its knob, nothing redraws the whole screen.
//   Touches no control takes (in 3D, those outside the right third) go to the game's touch screen when DmLayout assigns a local game viewport (pushGame; Super Mario Galaxy's pointer in handheld mode).
//   The virtual gamepad (all but the menu button) hides while a physical controller is connected and comes back when it is removed; unclaimed touches go to the game only when a local game viewport exists. Physical controllers keep every button (D-pad and right stick included) and map by position: bottom = B, right = A, left = Y, top = X (same positions as on a Switch controller); a Nintendo pad maps by its labels (pad_apple.h).
//   Each physical controller is a player of its own (local co-op), as on the Mac: the first one connected is player 1, together with the touch gamepad, the next player 2, and so on up to 8; see "Physical controllers" below.
//   Shaking the phone shakes the controller (DM_BTN_SHAKE: its six-axis sensor, hle_hid.c), whichever controls are in use; see "Shaking the phone" below.
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <CoreMotion/CoreMotion.h>
#import <CoreText/CoreText.h>
#include <pthread.h>
#include "dm.h"
#include "dm_input.h"
#include "front.h"
#include "game_profile.h"
#include "haptics_apple.h"
#include "motion_apple.h"
#include "motion_fusion.h"
#include "pad_apple.h"
#include "pad_slots.h"
#include "ctrl_prompt.h"
#include <stdatomic.h>
#import "DmLayout.h"
#import "DmGameMenu.h"

enum { B_A = 0, B_B, B_X, B_Y, B_LS, B_RS, B_L, B_R, B_ZL, B_ZR, B_PLUS, B_MINUS, B_LEFT, B_UP, B_RIGHT, B_DOWN, B_N };
enum { C_NONE = 0, C_STICK, C_DPAD, C_FACE, C_BTN, C_GAME };   // which control a touch holds; C_GAME: none, the touch goes to the game's touch screen (finger slot << 8)

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_touch_btn, g_shake_btn;
static int32_t g_touch_lx, g_touch_ly, g_touch_rx, g_touch_ry;
static void publish(void) {   // the touch gamepad and the shake; the host ORs them with player 1's controller and takes whichever stick is deflected more (hle_hid.c)
    pthread_mutex_lock(&g_mu);
    dm_input_set(g_touch_btn | g_shake_btn, g_touch_lx, g_touch_ly, g_touch_rx, g_touch_ry);
    pthread_mutex_unlock(&g_mu);
}

// ---- Shaking the phone ----
// The accelerometer at 60 Hz (no gyroscope, no permission prompt): gravity is followed by a slow low-pass (about 0.8 s), and a sample whose acceleration beyond it exceeds DM_SHAKE_G
// (1.5 G by default; Documents/env.txt overrides) is a hit. The controller is shaken until 120 ms after the last hit: a flick is one shake (the host finishes it as a whole cycle)
// and shaking on keeps it going. Holding the phone and pressing the screen stays far below the threshold. Each detected shake is logged with its peak
static CMMotionManager *g_motion;
static void motion_start(void) {
    if (g_motion) return;
    g_motion = [CMMotionManager new];
    if (!g_motion.accelerometerAvailable) { LOG("front end: no accelerometer, shaking the phone does nothing"); return; }
    const char *e = getenv("DM_SHAKE_G"); double thr = e && atof(e) > 0 ? atof(e) : 1.5;
    LOG("front end: shaking the phone shakes the controller (threshold %.2f G)", thr);
    g_motion.accelerometerUpdateInterval = 1.0 / 60;
    NSOperationQueue *q = [NSOperationQueue new]; q.maxConcurrentOperationCount = 1;
    __block double gx = 0, gy = 0, gz = 0, last = -1, peak = 0; __block BOOL init = NO;
    [g_motion startAccelerometerUpdatesToQueue:q withHandler:^(CMAccelerometerData *d, NSError *err) {
        (void)err; if (!d) return;
        CMAcceleration a = d.acceleration;
        if (!init) { gx = a.x; gy = a.y; gz = a.z; init = YES; }
        double dx = a.x - gx, dy = a.y - gy, dz = a.z - gz, g = sqrt(dx * dx + dy * dy + dz * dz);
        gx += (a.x - gx) * 0.02; gy += (a.y - gy) * 0.02; gz += (a.z - gz) * 0.02;
        if (g > thr) { if (last < 0) peak = 0; last = d.timestamp; peak = fmax(peak, g); }
        BOOL on = last >= 0 && d.timestamp - last < 0.12;
        if (!on && last >= 0) { LOG("front end: phone shaken (peak %.1f G)", peak); last = -1; }
        uint64_t want = on ? DM_BTN_SHAKE : 0;
        pthread_mutex_lock(&g_mu); BOOL changed = g_shake_btn != want; g_shake_btn = want; pthread_mutex_unlock(&g_mu);
        if (changed) publish();
    }];
}

// ---- The phone's gyro ----
// A controller mounted on the phone (Backbone One, Razer Kishi, GameSir G8) has no motion sensors of its own: the phone in the middle is the console, as a Switch in handheld.
// So the phone's device motion (gyro + accelerometer, CoreMotion's fused gravity and user acceleration, 100 Hz, no permission prompt) drives player 1's six-axis sensor, turned
// into the Switch frame for the screen's orientation (motion_phone_to_switch, motion_fusion.h): x to the right of the picture, y to its top, z toward the player.
// The host keeps phone and controller orientations separately, choosing fresh controller data in auto mode and the phone alone in forced mode.
// DM_PHONE_MOTION: auto (default) while no controller supplies fresh gyro data (a DualSense held apart from the phone uses its own, motion_apple.h), 1 always, 0 never.
// DM_MOTION=0 (all live motion off; the NSP script's --no-motion builds it in) never starts device motion.
// Which frame the samples come in: on iOS 27 and later the pad view (full screen, over the picture) is the motion body (CMMotionManager.deviceMotionBody), so Core Motion delivers
// them in that view's frame for whichever display shows it and however it is turned: x to the right of the picture, y to its top, z toward the player, the Switch frame as it is.
// Before that they come in the hardware frame, turned here by the interface orientation, which holds only where the hardware frame is the screen's portrait frame: not on iPhone
// Duo's inner display, whose picture is a quarter turn from it (up / down and left / right swapped, GitHub issue #569). Open: while the scene is not full screen (Split View on the
// inner display) Core Motion falls back to the hardware frame without saying so, and the samples are then taken as the view's frame
static _Atomic int g_iface_orient = 3;      // UIInterfaceOrientation, updated on layout
static BOOL g_motion_body;                  // samples in the body's frame (iOS 27+)
static void phone_motion_start(UIView *body) {
    const char *e = getenv("DM_MOTION");
    if (e && !atoi(e)) { LOG("front end: motion is off (DM_MOTION=0), the phone's gyro is not used"); return; }
    e = getenv("DM_PHONE_MOTION"); int mode = !e || !strcmp(e, "auto") ? -1 : atoi(e);
    if (!mode) { LOG("front end: the phone's gyro is off (DM_PHONE_MOTION=0)"); return; }
    if (!g_motion.deviceMotionAvailable) { LOG("front end: no device motion, the phone's gyro is not used"); return; }
    LOG("front end: the phone's gyro drives the controller's six-axis sensor %s", mode < 0 ? "while no controller supplies fresh motion" : "always (DM_PHONE_MOTION=1)");
    g_motion.deviceMotionUpdateInterval = 1.0 / 100;
    if (@available(iOS 27.0, *)) { g_motion.deviceMotionBody = body; g_motion_body = YES; LOG("front end: the phone's motion comes in the pad view's frame (deviceMotionBody)"); }
    NSOperationQueue *q = [NSOperationQueue new]; q.maxConcurrentOperationCount = 1;
    [g_motion startDeviceMotionUpdatesToQueue:q withHandler:^(CMDeviceMotion *d, NSError *err) {
        (void)err; if (!d) return;
        float a[3] = {(float)(d.gravity.x + d.userAcceleration.x), (float)(d.gravity.y + d.userAcceleration.y), (float)(d.gravity.z + d.userAcceleration.z)};
        float w[3] = {(float)d.rotationRate.x, (float)d.rotationRate.y, (float)d.rotationRate.z}, as[3], ws[3];
        int o = g_motion_body ? 1 : atomic_load(&g_iface_orient);   // the body's frame is already the picture's: the portrait map, which leaves it as it is
        motion_phone_to_switch(o, a, as); motion_phone_to_switch(o, w, ws);
        dm_motion_set_switch(0, as, ws);
    }];
}

// ---- Layout constants (in u; x measured from the outer edge, the right half mirrors) ----
static const CGFloat
    K_ZL_X = 44, K_ZL_Y = 40, K_ZL_R = 26,          // ZL / ZR: centre from the outer edge and the top, radius
    K_L_X = 44, K_L_Y = 108, K_L_R = 24,            // L / R: same column as ZL / ZR
    K_DROP_TIP = 1.45,                              // teardrop tip distance from the centre (times the radius)
    K_CORNER_IN = 0.5,                              // how far the bottom-corner controls reach into the side safe-area inset (in landscape there is only the rounded screen corner there; the Dynamic Island is mid-edge)
    K_FACE_X = 81, K_PAD_Y = 82,                    // diamond centre from the outer edge; diamond and stick centre from the bottom (B's lower edge about 5 above it)
    K_FACE_GAP = 50, K_FACE_R = 27,                 // diamond: key distance from the centre, key radius
    K_PILL_DX = 52, K_PILL_Y = 22, K_PILL_W = 50, K_PILL_H = 28,   // − / +: centre from the screen's midline (the middle goes to the layout button) and from the top, size
    K_MENU_R = 15,                                  // menu button: top centre, level with − / +; it takes a touch within 1.6 times this (at least 22 points, half of a 44-point target)
    K_STICK_X = 81, K_STICK_R = 77, K_KNOB_R = 30,  // left stick: mirrors the diamond, the ring as large as the whole diamond (key distance + key radius), the knob a little larger than a diamond key
    K_STICK_GRAB = 1.4,                             // how near the ring centre a touch-down grabs a stick (times the ring radius)
    K_FULL = 0.8,                                   // full tilt at this fraction of the ring radius (the knob still travels to the ring edge)
    K_DEAD = 0.1,                                   // stick dead zone (times the ring radius)
    // controls only the 3D layout has
    K_LOW_X = 231, K_LOW_Y = 64,                    // D-pad centre from the outer edge and the bottom (inward of and below the left stick, as on a Pro Controller)
    K_DPAD_R = 48, K_ARM_W = 17, K_ARM_IN = 11,     // D-pad: arm outer edge from the centre, half-width, tip from the centre
    K_DPAD_GRAB = 1.3,                              // D-pad grab radius (times the outer edge)
    K_RSTICK_R = 60,                                // right stick (not drawn): radius around its centre, the touch-down point
    K_RSWIPE = 1.0 / 3,                             // right stick area: this fraction of the screen width from the right edge (not in u)
    K_CLICK_X = 102, K_CLICK_R = 17;                // L3 / R3: centre from the outer edge (level with ZL / ZR), radius
static const int k_btns[] = {B_ZL, B_L, B_ZR, B_R, B_MINUS, B_PLUS, B_LS, B_RS};   // keys locked at touch-down (L3 / R3 only in the 3D layout)
static NSString *const k_layout_key = @"DmPadLayout";   // NSUserDefaults: 0 = 2D, 1 = 3D, 2 = Tap (DM_GAME_PAD_LAYOUT's numbers), 3 = custom
// Custom layout nodes: the buttons by their B_ index (the D-pad arms share NODE_DPAD), the left stick, the D-pad
enum { NODE_STICK = B_N, NODE_DPAD = B_N + 1, NODE_N = B_N + 2 };
static const int k_nodes[] = {B_A, B_B, B_X, B_Y, B_LS, B_RS, B_L, B_R, B_ZL, B_ZR, B_PLUS, B_MINUS, NODE_STICK, NODE_DPAD};
static NSString *const k_node_keys[NODE_N] = {@"A", @"B", @"X", @"Y", @"L3", @"R3", @"L", @"R", @"ZL", @"ZR", @"PLUS", @"MINUS", @"LEFT", @"UP", @"RIGHT", @"DOWN", @"STICK", @"DPAD"};   // persistence keys, stable across enum changes
static NSString *const k_node_names[NODE_N] = {@"A", @"B", @"X", @"Y", @"L3", @"R3", @"L", @"R", @"ZL", @"ZR", @"+", @"−", @"方向键左", @"方向键上", @"方向键右", @"方向键下", @"左摇杆", @"方向键"};   // editor / button-test names
static CGFloat clampd(CGFloat v, CGFloat lo, CGFloat hi) { return fmin(fmax(v, lo), hi); }
static NSString *pad_game_id(void) {
#ifdef DM_GAME_ID
    return @DM_GAME_ID;
#else
    return @"default";   // the Duo harness fixture has no title ID
#endif
}
static NSString *pad_custom_key(void) { return [NSString stringWithFormat:@"DmPadCustom.v1.%@", pad_game_id()]; }   // NSUserDefaults: the custom layout document (versioned, see saveCustomLayout)
static NSString *pad_prefs_key(void) { return [NSString stringWithFormat:@"DmPadPrefs.v1.%@", pad_game_id()]; }   // NSUserDefaults: floating stick, sensitivity, A/B swap
int dm_opmode(void);   // hle_oe.c: 0 = handheld

@interface DmGamepad : UIView
- (void)arrange:(DmLayout)layout;
- (BOOL)menuTakes:(CGPoint)p;
- (int)padLayout; - (void)setPadLayout:(int)l; - (void)opmodeChanged; - (void)setTouchFeedback:(BOOL)on;
- (BOOL)swapAB; - (void)setSwapAB:(BOOL)on; - (BOOL)stickFloat; - (void)setStickFloat:(BOOL)on; - (void)openEditorFromMenu;
- (void)reset; - (void)refresh; - (void)applyLayout; - (void)applyABLabels;
- (void)loadPadPrefs; - (void)savePadPrefs; - (void)loadCustomLayout; - (void)saveCustomLayout; - (void)generateCustomWithBaseFull:(BOOL)baseFull;
- (int)nodeForButton:(int)b; - (CGFloat)effScale:(int)node; - (CGFloat)effOpacity:(int)node; - (BOOL)nodeHidden:(int)node;
- (CGPoint)nodePoint:(int)node; - (CGPoint)nodeCenter:(int)node; - (CGFloat)nodeRadius:(int)node; - (int)nodeAt:(CGPoint)p;
- (CGFloat)faceRFor:(int)b; - (CGFloat)faceHitRFor:(int)b; - (CGFloat)faceGrabR; - (CGFloat)clickRFor:(int)b; - (BOOL)dpadOn; - (BOOL)rightStickOn;
- (void)openEditor; - (void)closeEditor:(BOOL)save; - (void)buildEditorPanel; - (void)layoutEditorPanel; - (void)syncEditorControls; - (void)setTestText:(NSString *)s;
- (void)editTouchesBegan:(NSSet<UITouch *> *)ts; - (void)editTouchesMoved:(NSSet<UITouch *> *)ts; - (void)editTouchesEnded:(NSSet<UITouch *> *)ts;
- (void)testTouch:(UITouch *)t point:(CGPoint)p began:(BOOL)began;
@end
// The menu button: a UIButton whose menu is the in-game menu (UIKit draws it and takes the touches while it is open). Its hit circle is larger than the drawn one, and a key nearer
// to the touch wins (− / + sit beside it), so it asks the pad
@interface DmMenuButton : UIButton
@end
@implementation DmMenuButton
- (BOOL)pointInside:(CGPoint)p withEvent:(UIEvent *)e { DmGamepad *pad = (DmGamepad *)self.superview; return [pad menuTakes:[self convertPoint:p toView:pad]]; }
@end
static __weak DmGamepad *g_view;
static void pads_start(void);   // Physical controllers, below

// ---- Button layout editor controls (built in buildEditorPanel) ----
static UILabel *ed_label(NSString *s, CGFloat size, UIFontWeight w) {
    UILabel *l = [UILabel new]; l.text = s; l.font = [UIFont systemFontOfSize:size weight:w]; l.textColor = UIColor.whiteColor; return l;
}
static UIButton *ed_button(NSString *t, BOOL primary, id target, SEL a) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:t forState:UIControlStateNormal]; b.titleLabel.font = [UIFont systemFontOfSize:14 weight:primary ? UIFontWeightSemibold : UIFontWeightRegular];
    b.tintColor = UIColor.whiteColor; b.backgroundColor = primary ? UIColor.systemBlueColor : [UIColor colorWithWhite:1 alpha:0.16];
    b.layer.cornerRadius = 8; b.contentEdgeInsets = UIEdgeInsetsMake(5, 12, 5, 12);
    [b addTarget:target action:a forControlEvents:UIControlEventTouchUpInside]; return b;
}
static UISlider *ed_slider(float lo, float hi, id target, SEL a) {
    UISlider *s = [UISlider new]; s.minimumValue = lo; s.maximumValue = hi;
    [s addTarget:target action:a forControlEvents:UIControlEventValueChanged]; return s;
}
static UIStackView *ed_slider_row(NSString *title, UISlider *slider, UILabel *value) {
    UILabel *t = ed_label(title, 13, UIFontWeightRegular);
    [t.widthAnchor constraintEqualToConstant:76].active = YES;
    [value.widthAnchor constraintEqualToConstant:52].active = YES; value.textAlignment = NSTextAlignmentRight;
    [slider setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *r = [[UIStackView alloc] initWithArrangedSubviews:@[t, slider, value]];
    r.spacing = 10; r.alignment = UIStackViewAlignmentCenter; return r;
}
static UIStackView *ed_switch_row(NSString *title, UISwitch * __strong *out, id target, SEL a) {
    UISwitch *sw = [UISwitch new]; [sw addTarget:target action:a forControlEvents:UIControlEventValueChanged]; *out = sw;
    UIStackView *r = [[UIStackView alloc] initWithArrangedSubviews:@[ed_label(title, 13, UIFontWeightRegular), sw]];
    r.spacing = 6; r.alignment = UIStackViewAlignmentCenter; return r;
}

@implementation DmGamepad {
    NSMapTable<UITouch *, NSNumber *> *_owner;     // touch → control (with the key for C_BTN or the stick for C_STICK, << 8)
    UITouch *_stick[2]; CGPoint _stickNow[2];      // the touch holding each stick and where it is now (0 left, 1 right)
    CGPoint _rCentre;                              // the right stick's centre: where its touch landed, dragged along past K_RSTICK_R
    uint64_t _faceBits, _dpadBits, _btnBits;
    NSMapTable<UITouch *, NSNumber *> *_faceOf;    // which keys each touch on the diamond currently holds
    CAShapeLayer *_key[B_N]; CATextLayer *_label[B_N];   // one layer per key
    CAGradientLayer *_grad[B_N];                   // the matte skin's highlight gradient, masked to each key's path
    CAShapeLayer *_ring, *_knob, *_ticks;          // the left stick (the right one is not drawn); the knob's tick ring
    DmMenuButton *_menu;                           // opens the in-game menu (GameMenu.swift)
    UIImpactFeedbackGenerator *_touchFeedback;       // one short feedback per touch-control press edge
    unsigned _hapticSticks;
    BOOL _stickShown;                              // the left stick was held at the last refresh
    BOOL _full, _tap;                              // the 3D layout / the Tap layout is current
    CALayer *_controls;                            // holds every control layer: hidden while a physical controller is connected (the view itself stays, for game touches)
    BOOL _padOff;                                  // a physical controller is connected: every touch goes to the game
    DmLayout _layout;
    UITouch *_game[16];                            // touches on the game's touch screen by finger slot
    // Custom layout (layout 3): one node per control, centres relative to the controls rectangle
    BOOL _custom, _customFull, _hasCustom;         // custom is current; it was made from the 3D layout (the right stick area follows); a saved custom layout exists
    CGFloat _nx[NODE_N], _ny[NODE_N], _nScale[NODE_N], _nOpacity[NODE_N]; BOOL _nHidden[NODE_N], _nLocked[NODE_N];
    CGFloat _gScale, _gOpacity;                    // global size / opacity multipliers (custom layout only)
    // Pad preferences (every layout)
    BOOL _stickFloat, _swapAB; CGFloat _sensitivity; CGPoint _lCentre;   // floating left stick; A/B swap; stick curve (1 = linear); the floating centre
    // Button layout editor
    BOOL _editing, _testMode, _panelCollapsed; int _selNode; UITouch *_dragTouch; CGPoint _dragOff; uint64_t _testBits;
    UIView *_panel; UIStackView *_panelBody; UIButton *_collapseBtn; UILabel *_selLabel, *_testLabel;
    UISlider *_sNodeScale, *_sNodeOpacity, *_sGlobalScale, *_sGlobalOpacity, *_sSens;
    UILabel *_vNodeScale, *_vNodeOpacity, *_vGlobalScale, *_vGlobalOpacity, *_vSens;
    UISwitch *_swHide, *_swLock, *_swFloat, *_swSwap, *_swTest;
    int _snapLayout; BOOL _snapHadCustom, _snapFull, _snapFloat, _snapSwap; CGFloat _snapGScale, _snapGOpacity, _snapSens;   // the state 取消 restores
    CGFloat _snapNx[NODE_N], _snapNy[NODE_N], _snapScale[NODE_N], _snapOpacity[NODE_N]; BOOL _snapHidden[NODE_N], _snapLocked[NODE_N];
}

static UIColor *k_idle, *k_on, *k_line, *k_ringFill, *k_text, *k_textOn;
// The Joy-Con matte black skin (style 1): opaque near-black keys with a soft top-left highlight falling to a darker
// base (a masked gradient over the flat fill), white letters, a soft drop shadow; the stick knob is concave with a
// tick ring. The keys are opaque by default; the editor's opacity still applies on top.
static NSArray *k_grad_idle, *k_grad_on;
static CAGradientLayer *keyGradient(CALayer *parent) {
    CAGradientLayer *g = [CAGradientLayer layer];
    g.colors = k_grad_idle; g.locations = @[@0.0, @0.45, @1.0];
    g.startPoint = CGPointMake(0.30, 0.0); g.endPoint = CGPointMake(0.70, 1.0);
    CAShapeLayer *m = [CAShapeLayer layer]; m.fillColor = UIColor.blackColor.CGColor; g.mask = m;
    [parent addSublayer:g]; return g;
}
static void setGradPath(CAGradientLayer *g, CGPathRef p) {
    CGRect bb = CGPathGetBoundingBox(p);
    g.frame = bb;
    CAShapeLayer *m = (CAShapeLayer *)g.mask;
    CGMutablePathRef mp = CGPathCreateMutable();
    CGAffineTransform t = CGAffineTransformMakeTranslation(-bb.origin.x, -bb.origin.y);
    CGPathAddPath(mp, &t, p);
    m.frame = CGRectMake(0, 0, bb.size.width, bb.size.height); m.path = mp; CGPathRelease(mp);
}
static CAShapeLayer *shape(CALayer *parent) {
    CAShapeLayer *l = [CAShapeLayer layer];
    l.fillColor = k_idle.CGColor; l.strokeColor = k_line.CGColor; l.lineWidth = 1.5;
    l.shadowColor = UIColor.blackColor.CGColor; l.shadowOpacity = 0.45; l.shadowRadius = 4; l.shadowOffset = CGSizeMake(0, 2);
    [parent addSublayer:l]; return l;
}
static CATextLayer *label(CALayer *parent, NSString *s) {
    CATextLayer *t = [CATextLayer layer];
    t.string = s; t.alignmentMode = kCAAlignmentCenter; t.foregroundColor = k_text.CGColor;
    [parent addSublayer:t]; return t;
}
static BOOL fullOnly(int b) { return b == B_LS || b == B_RS || b >= B_LEFT; }   // keys shown only in the 3D layout

- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) {
        _layout = dm_layout(self.bounds, UIEdgeInsetsZero, NO, CGRectNull, DM_PICTURE_16_9);   // until the front end arranges it
        [self registerForTraitChanges:@[UITraitDisplayScale.class] withHandler:^(id<UITraitEnvironment> environment, UITraitCollection *previous) {
            [(UIView *)environment setNeedsLayout];
        }];
        self.multipleTouchEnabled = YES; self.opaque = NO; self.backgroundColor = UIColor.clearColor;
        const char *feedback = getenv("DM_TOUCH_HAPTICS");
        if (!feedback || atoi(feedback)) {
            _touchFeedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [_touchFeedback prepare];
        }
        _owner = [NSMapTable strongToStrongObjectsMapTable]; _faceOf = [NSMapTable strongToStrongObjectsMapTable];
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            // the Joy-Con matte black skin: opaque near-black keys, white letters (the editor's opacity applies per layer)
            k_idle = [UIColor colorWithWhite:0.08 alpha:1]; k_on = [UIColor colorWithWhite:0.30 alpha:1]; k_line = [UIColor colorWithWhite:0.24 alpha:1];
            k_ringFill = [UIColor colorWithWhite:0.05 alpha:0.9]; k_text = UIColor.whiteColor; k_textOn = UIColor.whiteColor;
            k_grad_idle = @[(id)[UIColor colorWithWhite:0.34 alpha:1].CGColor, (id)[UIColor colorWithWhite:0.11 alpha:1].CGColor, (id)[UIColor colorWithWhite:0.04 alpha:1].CGColor];
            k_grad_on = @[(id)[UIColor colorWithWhite:0.52 alpha:1].CGColor, (id)[UIColor colorWithWhite:0.30 alpha:1].CGColor, (id)[UIColor colorWithWhite:0.16 alpha:1].CGColor];
        });
        _controls = [CALayer layer]; [self.layer addSublayer:_controls];
        _ring = shape(_controls); _ring.fillColor = k_ringFill.CGColor;
        _knob = shape(_controls);
        CAShapeLayer *in = [CAShapeLayer layer]; in.fillColor = nil; in.strokeColor = k_line.CGColor; in.lineWidth = 1.5;   // inner ring of the knob
        [_knob addSublayer:in];
        _ticks = [CAShapeLayer layer]; _ticks.fillColor = nil; _ticks.strokeColor = [UIColor colorWithWhite:0.55 alpha:0.8].CGColor; _ticks.lineWidth = 1.5;   // the knob's grip ticks
        [_knob addSublayer:_ticks];
        static NSString *const names[B_N] = {@"A", @"B", @"X", @"Y", @"L3", @"R3", @"L", @"R", @"ZL", @"ZR", @"+", @"−", @"◀", @"▲", @"▶", @"▼"};
        for (int b = 0; b < B_N; b++) {
            _key[b] = shape(_controls);
            _grad[b] = keyGradient(_key[b]);
            _label[b] = label(_key[b], names[b]);   // white letters, the D-pad arms carry white arrows
        }
        static int skin_once; if (!skin_once++) LOG("gamepad: Joy-Con matte black skin (style 1), opaque keys above the picture fill");
        _menu = [DmMenuButton buttonWithType:UIButtonTypeCustom];
        _menu.backgroundColor = k_idle; _menu.layer.borderColor = k_line.CGColor; _menu.layer.borderWidth = 1.5;
        _menu.layer.shadowColor = UIColor.blackColor.CGColor; _menu.layer.shadowOpacity = 0.2; _menu.layer.shadowRadius = 3; _menu.layer.shadowOffset = CGSizeMake(0, 1);
        _menu.tintColor = k_text; _menu.accessibilityLabel = @"Menu";
        _menu.menu = CFBridgingRelease(dm_game_menu()); _menu.showsMenuAsPrimaryAction = YES;
        __weak DmGamepad *weakSelf = self;
        [_menu addAction:[UIAction actionWithHandler:^(UIAction *a) { (void)a; [weakSelf reset]; }] forControlEvents:UIControlEventMenuActionTriggered];   // the menu opens: release every key and touch first
        [self addSubview:_menu];
        _gScale = _gOpacity = _sensitivity = 1; _selNode = -1;
        for (int i = 0; i < (int)(sizeof k_nodes / sizeof *k_nodes); i++) { int n = k_nodes[i]; _nx[n] = _ny[n] = 0.5; _nScale[n] = _nOpacity[n] = 1; }
        [self loadPadPrefs];
        [self loadCustomLayout];
        NSNumber *saved = [NSUserDefaults.standardUserDefaults objectForKey:k_layout_key];
        int l = saved ? (int)saved.integerValue : DM_GAME_PAD_LAYOUT;
        if (l < 0 || l > 3) l = DM_GAME_PAD_LAYOUT;
        if (l == 2 && dm_opmode() != 0) l = 0;   // Tap only in handheld mode (env.txt's DM_OPMODE may have changed it)
        if (l == 3 && !_hasCustom) [self generateCustomWithBaseFull:DM_GAME_PAD_LAYOUT == 1];   // the saved custom layout is gone: rebuild it from the profile's layout
        _custom = l == 3; _full = l == 1; _tap = l == 2;
        [self applyABLabels];
        [self applyLayout];
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserver:self selector:@selector(padsChanged:) name:GCControllerDidConnectNotification object:nil];
        [nc addObserver:self selector:@selector(padsChanged:) name:GCControllerDidDisconnectNotification object:nil];
        pads_start();
        [self padsChanged:nil];
        motion_start();
        phone_motion_start(self);
    }
    return self;
}
- (void)applyLayout {   // show / hide the controls for the current layout (the editor shows hidden nodes ghosted, so they can be picked and unhidden)
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    for (int b = 0; b < B_N; b++) {
        if (_editing) _key[b].hidden = NO;
        else if (_custom) _key[b].hidden = [self nodeHidden:[self nodeForButton:b]];
        else _key[b].hidden = _tap || (fullOnly(b) && !_full);
    }
    _ring.hidden = _knob.hidden = _editing ? NO : _custom ? [self nodeHidden:NODE_STICK] : _tap;
    [CATransaction commit];
}
- (int)padLayout { return _custom ? 3 : _tap ? 2 : _full ? 1 : 0; }
- (void)setPadLayout:(int)l {   // the in-game menu's pick: release every touch first (no key stays held), save, lay out again
    if (l == 2 && dm_opmode() != 0) l = 0;
    if (l < 0 || l > 3) l = 0;
    [self reset];
    if (l == 3 && !_hasCustom) [self generateCustomWithBaseFull:_tap ? YES : _full];   // first pick: an editable copy of the current layout (from Tap, the full set)
    _custom = l == 3; _full = l == 1; _tap = l == 2;
    [NSUserDefaults.standardUserDefaults setObject:@(l) forKey:k_layout_key];
    [self applyLayout]; [self setNeedsLayout];
}
- (BOOL)swapAB { return _swapAB; }
- (void)setSwapAB:(BOOL)on { _swapAB = on; [self applyABLabels]; [self savePadPrefs]; [self refresh]; }
- (BOOL)stickFloat { return _stickFloat; }
- (void)setStickFloat:(BOOL)on { _stickFloat = on; [self savePadPrefs]; [self refresh]; }
- (void)applyABLabels { _label[B_A].string = _swapAB ? @"B" : @"A"; _label[B_B].string = _swapAB ? @"A" : @"B"; }   // the label names the button the key sends
- (void)openEditorFromMenu { dispatch_async(dispatch_get_main_queue(), ^{ [self openEditor]; }); }   // after the menu has dismissed
- (void)opmodeChanged {   // docked: the Tap layout goes (the game reads no touch screen then), unsaved, so handheld mode at the next start brings it back
    if (!_tap || dm_opmode() == 0) return;
    [self reset]; _tap = NO; _full = NO; [self applyLayout]; [self setNeedsLayout];
}
- (void)setTouchFeedback:(BOOL)on {
    if (!on) { _touchFeedback = nil; return; }
    if (!_touchFeedback) { _touchFeedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight]; [_touchFeedback prepare]; }
}

// ---- Layout (points; computed inside the safe area) ----
- (void)arrange:(DmLayout)layout {
    if (CGRectEqualToRect(_layout.controls, layout.controls) && CGRectEqualToRect(_layout.game, layout.game) && _layout.separated == layout.separated && _layout.topSafeOnly == layout.topSafeOnly) return;
    [self reset];   // A finger held across a pose change must not leave a key or game touch stuck.
    _layout = layout;
    [self setNeedsLayout];
}
- (CGRect)safe { return CGRectIntersection(_layout.controls, UIEdgeInsetsInsetRect(self.bounds, dm_game_safe_insets(self.bounds, self.safeAreaInsets, _layout.topSafeOnly))); }
- (CGRect)corner { if (_layout.separated) return self.safe; UIEdgeInsets i = self.safeAreaInsets; i.left *= K_CORNER_IN; i.right *= K_CORNER_IN; return UIEdgeInsetsInsetRect(self.bounds, i); }   // the rectangle the bottom-corner controls use
- (CGFloat)u { if (_layout.separated) { CGRect s = self.safe; return MIN(MIN(s.size.height / 430.0, s.size.width / 700.0), 1.3); } return MIN(self.bounds.size.height / 430.0, 1.3); }   // 1 = 430 points tall (iPhone Pro Max landscape)
static CGPoint side(CGRect s, int right, CGFloat dx, CGFloat y) { return CGPointMake(right ? CGRectGetMaxX(s) - dx : CGRectGetMinX(s) + dx, y); }
- (BOOL)portraitControls { return _layout.separated && self.bounds.size.height > self.bounds.size.width; }
- (CGPoint)portraitThumbCenter:(BOOL)right {
    CGRect s = self.safe;
    return CGPointMake(CGRectGetMinX(s) + s.size.width * (right ? 0.72 : 0.28),
                       CGRectGetMinY(s) + s.size.height * 0.58);
}
- (CGPoint)faceCenter { if (_custom) { CGPoint s = CGPointZero; for (int b = B_A; b <= B_Y; b++) { CGPoint p = [self facePos:b]; s.x += p.x; s.y += p.y; } return CGPointMake(s.x / 4, s.y / 4); }   // the four keys' centroid
    CGRect s = self.corner; CGFloat u = self.u;
    if (self.portraitControls) return [self portraitThumbCenter:YES];
    CGFloat edge = _layout.separated ? self.faceGap + self.faceHitR : 0;
    return side(s, 1, MAX(K_FACE_X * u, edge), CGRectGetMaxY(s) - MAX(K_PAD_Y * u, edge)); }
- (CGFloat)faceGap { return K_FACE_GAP * self.u; }
- (CGFloat)faceR { return K_FACE_R * self.u; }
- (CGFloat)faceRFor:(int)b { return K_FACE_R * self.u * [self effScale:b]; }
- (CGFloat)faceHitR { return MAX(self.faceR * 1.25, _layout.separated ? 22 : 0); }
- (CGFloat)faceHitRFor:(int)b { return MAX([self faceRFor:b] * 1.25, _layout.separated ? 22 : 0); }
- (CGPoint)facePos:(int)b { if (_custom) return [self nodePoint:b];
    CGPoint c = self.faceCenter; CGFloat g = self.faceGap;
    switch (b) { case B_A: return CGPointMake(c.x + g, c.y); case B_B: return CGPointMake(c.x, c.y + g); case B_X: return CGPointMake(c.x, c.y - g); default: return CGPointMake(c.x - g, c.y); } }
- (CGPoint)stickHome {
    if (_custom) return [self nodePoint:NODE_STICK];
    if (self.portraitControls) {
        CGPoint p = [self portraitThumbCenter:NO];
        if (_full) p.x -= self.dpadR + 6 * self.u;
        return p;
    }
    CGRect s = self.corner;
    return side(s, 0, K_STICK_X * self.u, CGRectGetMaxY(s) - K_PAD_Y * self.u);
}
- (CGPoint)stickCentre:(int)i { return i ? _rCentre : (_stickFloat && _stick[0] ? _lCentre : self.stickHome); }   // floating: centred where the finger landed
- (CGFloat)stickR:(int)i { return (i ? K_RSTICK_R : K_STICK_R) * self.u * (i ? 1 : [self effScale:NODE_STICK]); }
- (BOOL)inRightArea:(CGPoint)p { CGRect b = _layout.controls; return p.x >= CGRectGetMaxX(b) - b.size.width * K_RSWIPE; }
- (CGPoint)dpadCenter {
    if (_custom) return [self nodePoint:NODE_DPAD];
    if (self.portraitControls) {
        CGPoint p = [self portraitThumbCenter:NO];
        p.x += [self stickR:0] + 6 * self.u;
        return p;
    }
    CGRect s = self.corner; CGFloat u = self.u;
    return side(s, 0, K_LOW_X * u, CGRectGetMaxY(s) - K_LOW_Y * u);
}
- (CGFloat)dpadR { return K_DPAD_R * self.u * [self effScale:NODE_DPAD]; }
- (BOOL)dpadOn { return _custom ? ![self nodeHidden:NODE_DPAD] : _full; }
- (BOOL)rightStickOn { return _custom ? _customFull : _full; }   // the right stick's area follows the layout the custom one was made from
static BOOL isDrop(int b) { return b == B_ZL || b == B_L || b == B_ZR || b == B_R; }
static BOOL isClick(int b) { return b == B_LS || b == B_RS; }
- (CGPoint)dropCenter:(int)b { if (_custom) return [self nodePoint:b];
    CGRect s = self.safe; CGFloat u = self.u; BOOL z = b == B_ZL || b == B_ZR;
    CGFloat edge = _layout.separated ? 22 : 0;
    return side(s, b == B_ZR || b == B_R, MAX((z ? K_ZL_X : K_L_X) * u, edge), CGRectGetMinY(s) + MAX((z ? K_ZL_Y : K_L_Y) * u, edge)); }
- (CGFloat)dropR:(int)b { return (b == B_ZL || b == B_ZR ? K_ZL_R : K_L_R) * self.u * [self effScale:b]; }
- (CGPoint)clickCenter:(int)b { if (_custom) return [self nodePoint:b];
    CGRect s = self.safe; CGFloat u = self.u; CGFloat edge = _layout.separated ? 22 : 0;
    return side(s, b == B_RS, MAX(K_CLICK_X * u, edge), CGRectGetMinY(s) + MAX(K_ZL_Y * u, edge)); }
- (CGFloat)clickRFor:(int)b { return K_CLICK_R * self.u * [self effScale:b]; }
- (CGRect)pillRect:(int)b { CGFloat u = self.u, w = K_PILL_W * u * [self effScale:b], h = K_PILL_H * u * [self effScale:b];
    if (_custom) { CGPoint c = [self nodePoint:b]; return CGRectMake(c.x - w / 2, c.y - h / 2, w, h); }
    CGRect s = self.safe;
    CGPoint c = CGPointMake(CGRectGetMidX(s) + (b == B_PLUS ? K_PILL_DX : -K_PILL_DX) * u, CGRectGetMinY(s) + MAX(K_PILL_Y * u, _layout.separated ? 14 : 0));   // − on the left, + on the right
    return CGRectMake(c.x - w / 2, c.y - h / 2, w, h); }
- (CGPoint)menuCenter { CGRect s = self.safe; return CGPointMake(CGRectGetMidX(s), CGRectGetMinY(s) + MAX(K_PILL_Y * self.u, _layout.separated ? 14 : 0)); }

static CGFloat dist(CGPoint a, CGPoint b) { return hypot(a.x - b.x, a.y - b.y); }
// ---- Custom layout nodes ----
- (int)nodeForButton:(int)b { return b >= B_LEFT ? NODE_DPAD : b; }
- (CGFloat)effScale:(int)node { return _custom ? _nScale[node] * _gScale : 1; }   // node size × global size; the built-in layouts keep their sizes
- (CGFloat)effOpacity:(int)node { return _custom ? clampd(_nOpacity[node] * _gOpacity, 0.05, 1) : 1; }
- (BOOL)nodeHidden:(int)node { return _custom && _nHidden[node]; }
- (CGPoint)nodePoint:(int)node { CGRect c = _layout.controls; return CGPointMake(CGRectGetMinX(c) + _nx[node] * c.size.width, CGRectGetMinY(c) + _ny[node] * c.size.height); }
- (CGPoint)nodeCenter:(int)node {
    if (node == NODE_STICK) return self.stickHome;
    if (node == NODE_DPAD) return self.dpadCenter;
    if (node >= B_A && node <= B_Y) return [self facePos:node];
    if (isDrop(node)) return [self dropCenter:node];
    if (isClick(node)) return [self clickCenter:node];
    CGRect r = [self pillRect:node]; return CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
}
- (CGFloat)nodeRadius:(int)node {
    if (node == NODE_STICK) return [self stickR:0];
    if (node == NODE_DPAD) return self.dpadR;
    if (node >= B_A && node <= B_Y) return [self faceRFor:node];
    if (isDrop(node)) return [self dropR:node];
    if (isClick(node)) return [self clickRFor:node];
    CGRect r = [self pillRect:node]; return MAX(r.size.width, r.size.height) / 2;
}
- (int)nodeAt:(CGPoint)p {   // the editor's pick: the nearest node centre within its grab radius
    int best = -1; CGFloat bd = CGFLOAT_MAX;
    for (int i = 0; i < (int)(sizeof k_nodes / sizeof *k_nodes); i++) { int n = k_nodes[i];
        CGFloat d = dist(p, [self nodeCenter:n]);
        if (d <= MAX([self nodeRadius:n] * 1.3, 22) && d < bd) { bd = d; best = n; }
    }
    return best;
}
- (CGFloat)faceGrabR {   // the diamond's grab radius around its centre
    if (!_custom) return self.faceGap + MAX(self.faceR * 1.6, self.faceHitR);
    CGFloat m = 0; CGPoint c = self.faceCenter;
    for (int b = B_A; b <= B_Y; b++) if (![self nodeHidden:b]) m = MAX(m, dist(c, [self facePos:b]) + [self faceHitRFor:b]);
    return MAX(m, 1);
}
- (CGFloat)buttonDistance:(int)b point:(CGPoint)p {
    CGFloat u = self.u;
    if ([self nodeHidden:[self nodeForButton:b]]) return CGFLOAT_MAX;
    if (isDrop(b)) return dist(p, [self dropCenter:b]) / MAX([self dropR:b] * 1.35, _layout.separated ? 22 : 0);
    if (isClick(b)) return dist(p, [self clickCenter:b]) / MAX([self clickRFor:b] * 1.35, _layout.separated ? 22 : 0);
    CGRect r = CGRectInset([self pillRect:b], -8 * u, -8 * u);
    if (!_layout.separated && !CGRectContainsPoint(r, p)) return CGFLOAT_MAX;
    CGFloat w = MAX(r.size.width, _layout.separated ? 28 : 0), h = MAX(r.size.height, _layout.separated ? 28 : 0);
    return MAX(fabs(p.x - CGRectGetMidX(r)) / (w / 2), fabs(p.y - CGRectGetMidY(r)) / (h / 2));
}
- (int)btnAt:(CGPoint)p {   // Locked at touch-down; nearest normalized target wins overlapping separated-layout hits.
    int best = -1; CGFloat distance = 1;
    for (int i = 0; i < (int)(sizeof k_btns / sizeof *k_btns); i++) { int b = k_btns[i];
        if (!_custom && fullOnly(b) && !_full) continue;   // in the custom layout a node's hidden flag decides
        CGFloat d = [self buttonDistance:b point:p];
        if (d <= 1 && (best < 0 || d < distance)) {
            best = b; distance = d;
            if (!_layout.separated) return b;
        }
    }
    return best;
}
- (CGFloat)menuDistance:(CGPoint)p { return dist(p, self.menuCenter) / MAX(K_MENU_R * self.u * 1.6, 22); }
- (BOOL)menuTakes:(CGPoint)p {   // the menu button takes a touch in its hit circle unless a locked key's target is nearer (the drawn keys are hidden in Tap and with a controller)
    CGFloat d = [self menuDistance:p]; if (d > 1) return NO;
    if (_tap || _padOff || (_layout.separated && !CGRectContainsPoint(_layout.controls, p))) return YES;
    int hit = [self btnAt:p];
    return hit < 0 || d < [self buttonDistance:hit point:p];
}
- (uint64_t)faceAt:(CGPoint)p {   // keys under the finger in the diamond (between two keys both count)
    uint64_t m = 0;
    for (int b = B_A; b <= B_Y; b++) if (![self nodeHidden:b] && dist(p, [self facePos:b]) <= [self faceHitRFor:b]) m |= 1ull << b;
    return m;
}
- (uint64_t)dpadAt:(CGPoint)p {   // 8 directions: 45° each, diagonals press two keys; a small centre circle counts as none
    CGPoint c = self.dpadCenter; CGFloat dx = p.x - c.x, dy = p.y - c.y;
    if (hypot(dx, dy) < self.dpadR * 0.25) return 0;
    double a = atan2(-dy, dx) * 180 / M_PI; uint64_t m = 0;
    if (a > -67.5 && a < 67.5) m |= 1ull << B_RIGHT;
    if (a > 22.5 && a < 157.5) m |= 1ull << B_UP;
    if (a > 112.5 || a < -112.5) m |= 1ull << B_LEFT;
    if (a < -22.5 && a > -157.5) m |= 1ull << B_DOWN;
    return m;
}
- (CGPoint)knobOffset:(int)i {   // knob offset from the stick centre (clamped to the stick radius)
    if (!_stick[i]) return CGPointZero;
    CGPoint h = [self stickCentre:i]; CGFloat dx = _stickNow[i].x - h.x, dy = _stickNow[i].y - h.y, d = hypot(dx, dy), R = [self stickR:i];
    if (d > R) { dx *= R / d; dy *= R / d; }
    return CGPointMake(dx, dy);
}

// ---- Touch ----
- (void)recompute {
    if (_editing) {   // the editor has the touches: the game gets nothing, the button test highlights through _testBits
        _faceBits = _dpadBits = _btnBits = 0;
        pthread_mutex_lock(&g_mu); g_touch_btn = 0; g_touch_lx = g_touch_ly = g_touch_rx = g_touch_ry = 0; pthread_mutex_unlock(&g_mu);
        publish(); [self refresh]; return;
    }
    uint64_t face = 0; for (UITouch *t in _faceOf) face |= [_faceOf objectForKey:t].unsignedLongLongValue;
    uint64_t btn = 0, dpad = 0;
    for (UITouch *t in _owner) { uint64_t v = [_owner objectForKey:t].unsignedLongLongValue; int c = (int)(v & 0xff);
        if (c == C_BTN) btn |= 1ull << (v >> 8);
        else if (c == C_DPAD) dpad |= [self dpadAt:[t locationInView:self]]; }
    int32_t ax[4] = {0};
    for (int i = 0; i < 2; i++) {
        CGPoint o = [self knobOffset:i]; CGFloat R = [self stickR:i], d = hypot(o.x, o.y), dz = R * K_DEAD;
        if (d <= dz) continue;
        CGFloat t = pow(fmin((d - dz) / (R * K_FULL - dz), 1), 1.0 / _sensitivity);   // outside the dead zone: 0 rising to full at the full-tilt radius, bent by the sensitivity curve
        CGFloat m = t / d;
        ax[i * 2] = (int32_t)lrint(o.x * m * 32767); ax[i * 2 + 1] = (int32_t)lrint(-o.y * m * 32767);   // host: up is positive; rounded so full tilt is exactly 32767
    }
    BOOL changed = face != _faceBits || dpad != _dpadBits || btn != _btnBits;
    uint64_t pressed = (face | dpad | btn) & ~(_faceBits | _dpadBits | _btnBits);
    unsigned gripping = (_stick[0] ? 1u : 0) | (_stick[1] ? 2u : 0);
    if (pressed || (gripping & ~_hapticSticks)) {
        [_touchFeedback impactOccurredWithIntensity:0.6]; [_touchFeedback prepare];
    }
    _hapticSticks = gripping;
    _faceBits = face; _dpadBits = dpad; _btnBits = btn;
    uint64_t outFace = face;   // A/B swap changes what the game gets, not which key lights up
    if (_swapAB) { BOOL a = face & (1ull << B_A), b = face & (1ull << B_B); outFace &= ~((1ull << B_A) | (1ull << B_B)); if (a) outFace |= 1ull << B_B; if (b) outFace |= 1ull << B_A; }
    pthread_mutex_lock(&g_mu);
    g_touch_btn = outFace | dpad | btn; g_touch_lx = ax[0]; g_touch_ly = ax[1]; g_touch_rx = ax[2]; g_touch_ry = ax[3];
    pthread_mutex_unlock(&g_mu);
    publish();
    BOOL stick = _stick[0] != nil;   // only the left stick is drawn: the right one needs no refresh
    if (changed || stick || _stickShown) [self refresh];   // also refresh on the stick release so the knob returns to the centre
    _stickShown = stick;
}
// Touches no control takes go to the game's touch screen, normalized on front_ios.m's actual 16:9 viewport (including portrait and tabletop splits, and the cropped Fill picture): Super Mario Galaxy's pointer in handheld mode (profile op_mode). The host reports them only in handheld mode, as on the Switch (hle_hid.c touch_read)
- (void)pushGame {
    CGRect b = _layout.game;
    if (b.size.width <= 0 || b.size.height <= 0) { dm_touch_set(NULL, 0); return; }
    dm_touch t[16]; int n = 0;
    for (int i = 0; i < 16; i++) if (_game[i]) {
        CGPoint p = dm_game_touch_point(b, [_game[i] locationInView:self]);   // with Fill the game rectangle is larger than the view (DmLayout.h)
        t[n++] = (dm_touch){(uint32_t)i, (float)p.x, (float)p.y};
    }
    dm_touch_set(t, n);
}
- (BOOL)gameBegin:(UITouch *)t {
    if (CGRectIsEmpty(_layout.game) || (_layout.separated && !CGRectContainsPoint(_layout.game, [t locationInView:self]))) return NO;
    for (int i = 0; i < 16; i++) if (!_game[i]) { _game[i] = t; [_owner setObject:@(C_GAME | (uint64_t)i << 8) forKey:t]; return YES; }
    return NO;
}
// While an offline HTML page is shown over the picture (web_apple.m front_web_touch), a touch no control would take goes to the page instead of the game's touch screen:
// the gamepad lets it through. The same tests as touchesBegan
int front_web_touch(void);
- (BOOL)controlAt:(CGPoint)p {
    if (_editing) return YES;   // the editor takes every touch
    if (_padOff || (_layout.separated && !CGRectContainsPoint(_layout.controls, p))) return NO;
    if (_tap) return NO;
    if ([self btnAt:p] >= 0) return YES;
    if (dist(p, self.faceCenter) / self.faceGrabR <= 1) return YES;
    if ([self dpadOn] && dist(p, self.dpadCenter) / MAX(self.dpadR * K_DPAD_GRAB, _layout.separated ? 22 : 0) < 1) return YES;
    if (!_stick[0] && ![self nodeHidden:NODE_STICK] && dist(p, self.stickHome) / MAX([self stickR:0] * K_STICK_GRAB, _layout.separated ? 22 : 0) < 1) return YES;
    if (_stickFloat && !_stick[0] && ![self nodeHidden:NODE_STICK] && p.x < CGRectGetMidX(_layout.controls)) return YES;   // the floating stick's half
    return [self rightStickOn] && !_stick[1] && [self inRightArea:p];
}
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e {
    UIView *v = [super hitTest:p withEvent:e];
    return v == self && front_web_touch() && ![self controlAt:p] ? nil : v;
}
- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    if (_editing) { [self editTouchesBegan:ts]; return; }
    BOOL game = NO;
    for (UITouch *t in ts) {
        if (_padOff) { game |= [self gameBegin:t]; continue; }
        CGPoint p = [t locationInView:self];
        if (_layout.separated && !CGRectContainsPoint(_layout.controls, p)) { game |= [self gameBegin:t]; continue; }
        int hit = _tap ? -1 : [self btnAt:p];   // the menu button took its own touches (menuTakes)
        if (hit >= 0) { [_owner setObject:@(C_BTN | (uint64_t)hit << 8) forKey:t]; continue; }
        if (_tap) { game |= [self gameBegin:t]; continue; }
        // diamond, D-pad, left stick: take the one with the smallest distance / grab radius, if it is <= 1
        CGFloat best = 1; int kind = C_NONE, idx = 0;
        CGFloat f = dist(p, self.faceCenter) / self.faceGrabR; if (f <= best) { best = f; kind = C_FACE; }
        if ([self dpadOn]) { CGFloat d = dist(p, self.dpadCenter) / MAX(self.dpadR * K_DPAD_GRAB, _layout.separated ? 22 : 0); if (d < best) { best = d; kind = C_DPAD; } }
        if (!_stick[0] && ![self nodeHidden:NODE_STICK]) { CGFloat s = dist(p, self.stickHome) / MAX([self stickR:0] * K_STICK_GRAB, _layout.separated ? 22 : 0); if (s < best) { best = s; kind = C_STICK; } }
        if (kind == C_NONE && _stickFloat && !_stick[0] && ![self nodeHidden:NODE_STICK] && p.x < CGRectGetMidX(_layout.controls)) kind = C_STICK;   // floating: anywhere in the left half
        if (kind == C_NONE && [self rightStickOn] && !_stick[1] && [self inRightArea:p]) { kind = C_STICK; idx = 1; _rCentre = p; }   // the right stick: centred where the touch lands
        if (kind == C_FACE) { [_owner setObject:@(C_FACE) forKey:t]; [_faceOf setObject:@([self faceAt:p]) forKey:t]; }
        else if (kind == C_DPAD) [_owner setObject:@(C_DPAD) forKey:t];
        else if (kind == C_STICK) { [_owner setObject:@(C_STICK | (uint64_t)idx << 8) forKey:t]; _stick[idx] = t; _stickNow[idx] = p; if (idx == 0 && _stickFloat) _lCentre = p; }
        else game |= [self gameBegin:t];
    }
    if (game) [self pushGame];
    [self recompute];
}
- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    if (_editing) { [self editTouchesMoved:ts]; return; }
    BOOL game = NO;
    for (UITouch *t in ts) {
        uint64_t v = [_owner objectForKey:t].unsignedLongLongValue; int c = (int)(v & 0xff); CGPoint p = [t locationInView:self];
        if (c == C_FACE) [_faceOf setObject:@([self faceAt:p]) forKey:t];
        else if (c == C_STICK) { _stickNow[v >> 8] = p;
            if ((v >> 8) == 1) { CGFloat d = dist(p, _rCentre), R = [self stickR:1];   // the right stick's centre follows a finger past its radius, so turning back responds at once
                if (d > R) _rCentre = CGPointMake(p.x - (p.x - _rCentre.x) * R / d, p.y - (p.y - _rCentre.y) * R / d); }
            else if (_stickFloat) { CGFloat d = dist(p, _lCentre), R = [self stickR:0];   // the floating centre follows the same way
                if (d > R) _lCentre = CGPointMake(p.x - (p.x - _lCentre.x) * R / d, p.y - (p.y - _lCentre.y) * R / d); } }
        else if (c == C_GAME) game = YES;
    }
    if (game) [self pushGame];
    [self recompute];
}
- (void)endTouches:(NSSet<UITouch *> *)ts tapped:(BOOL)ended {
    if (_editing) { [self editTouchesEnded:ts]; return; }
    BOOL game = NO;
    for (UITouch *t in ts) {
        uint64_t v = [_owner objectForKey:t].unsignedLongLongValue;
        if ((v & 0xff) == C_GAME && (v >> 8) < 16) { _game[v >> 8] = nil; game = YES; }
        [_owner removeObjectForKey:t]; [_faceOf removeObjectForKey:t]; for (int i = 0; i < 2; i++) if (t == _stick[i]) _stick[i] = nil;
    }
    if (game) [self pushGame];
    [self recompute];
}
- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self endTouches:ts tapped:YES]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self endTouches:ts tapped:NO]; }
- (void)reset { [_owner removeAllObjects]; [_faceOf removeAllObjects]; _stick[0] = _stick[1] = nil; _dragTouch = nil; _testBits = 0; for (int i = 0; i < 16; i++) _game[i] = nil; [self pushGame]; [self recompute]; }

// ---- Shapes ----
static CGPathRef circlePath(CGPoint c, CGFloat r) { return CGPathCreateWithEllipseInRect(CGRectMake(c.x - r, c.y - r, 2 * r, 2 * r), NULL); }
static CGPathRef dropPath(CGPoint c, CGFloat r, CGFloat tipAngle, CGFloat round) {   // teardrop: circle + two tangents meeting at the tip, tip slightly rounded
    CGFloat d = r * K_DROP_TIP, th = acos(r / d);
    CGPoint tip = CGPointMake(c.x + d * cos(tipAngle), c.y + d * sin(tipAngle));
    CGPoint p1 = CGPointMake(c.x + r * cos(tipAngle + th), c.y + r * sin(tipAngle + th)), p2 = CGPointMake(c.x + r * cos(tipAngle - th), c.y + r * sin(tipAngle - th));
    CGMutablePathRef p = CGPathCreateMutable();
    CGPathMoveToPoint(p, NULL, p2.x, p2.y);
    CGPathAddArcToPoint(p, NULL, tip.x, tip.y, p1.x, p1.y, round);
    CGPathAddArc(p, NULL, c.x, c.y, r, tipAngle + th, tipAngle - th + 2 * M_PI, false);
    CGPathCloseSubpath(p); return p;
}
static CGPathRef armPath(CGPoint c, CGFloat R, CGFloat w, CGFloat in, CGFloat angle, CGFloat round) {   // one D-pad arm: an upward pentagon (tip toward the centre) rotated by angle around the centre
    CGPoint v[5] = {{-w, -R}, {w, -R}, {w, -(in + w)}, {0, -in}, {-w, -(in + w)}};
    CGFloat cs = cos(angle), sn = sin(angle);
    for (int i = 0; i < 5; i++) v[i] = CGPointMake(c.x + v[i].x * cs - v[i].y * sn, c.y + v[i].x * sn + v[i].y * cs);
    CGMutablePathRef p = CGPathCreateMutable();
    CGPathMoveToPoint(p, NULL, (v[4].x + v[0].x) / 2, (v[4].y + v[0].y) / 2);
    for (int i = 0; i < 5; i++) CGPathAddArcToPoint(p, NULL, v[i].x, v[i].y, v[(i + 1) % 5].x, v[(i + 1) % 5].y, round);
    CGPathCloseSubpath(p); return p;
}
static void setPath(CAShapeLayer *l, CGPathRef p) { l.path = p; l.shadowPath = p; CGPathRelease(p); }
static void setKeyPath(CAShapeLayer *l, CAGradientLayer *g, CGPathRef p) { l.path = p; l.shadowPath = p; setGradPath(g, p); CGPathRelease(p); }
static void placeLabel(CATextLayer *t, CGPoint c, CGFloat fs) {
    CTFontRef f = CTFontCreateUIFontForLanguage(kCTFontUIFontEmphasizedSystem, fs, NULL);
    t.font = f; t.fontSize = fs;
    CGFloat h = CTFontGetAscent(f) + CTFontGetDescent(f) + CTFontGetLeading(f), w = fs * 3;
    t.frame = CGRectMake(c.x - w / 2, c.y - h / 2, w, h);
    CFRelease(f);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    UIWindowScene *ws = self.window.windowScene; if (ws) atomic_store(&g_iface_orient, (int)ws.effectiveGeometry.interfaceOrientation);
    CGFloat u = self.u;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    CGFloat scale = MAX(self.traitCollection.displayScale, 1);
    for (int b = 0; b < B_N; b++) if (_label[b] && _label[b].contentsScale != scale) {
        _label[b].contentsScale = scale; [_label[b] setNeedsDisplay];
    }
    _controls.frame = self.layer.bounds;
    for (int b = B_A; b <= B_Y; b++) { CGPoint c = [self facePos:b]; setKeyPath(_key[b], _grad[b], circlePath(c, [self faceRFor:b])); placeLabel(_label[b], c, clampd(20 * u * [self effScale:b], 10, 40)); }
    for (int i = 0; i < (int)(sizeof k_btns / sizeof *k_btns); i++) { int b = k_btns[i];
        if (isDrop(b)) {
            BOOL right = b == B_ZR || b == B_R; CGPoint c = [self dropCenter:b];
            setKeyPath(_key[b], _grad[b], dropPath(c, [self dropR:b], right ? -M_PI_4 : -3 * M_PI_4, 4 * u)); placeLabel(_label[b], c, clampd(16 * u * [self effScale:b], 9, 36));   // tip toward the near top corner
        } else if (isClick(b)) {
            CGPoint c = [self clickCenter:b]; setKeyPath(_key[b], _grad[b], circlePath(c, [self clickRFor:b])); placeLabel(_label[b], c, clampd(13 * u * [self effScale:b], 8, 30));
        } else {
            CGRect rc = [self pillRect:b];
            setKeyPath(_key[b], _grad[b], CGPathCreateWithRoundedRect(rc, rc.size.height / 2, rc.size.height / 2, NULL)); placeLabel(_label[b], CGPointMake(CGRectGetMidX(rc), CGRectGetMidY(rc)), clampd(18 * u * [self effScale:b], 9, 36));
        }
    }
    static const struct { int b; CGFloat angle; } arms[] = {{B_UP, 0}, {B_RIGHT, M_PI_2}, {B_DOWN, M_PI}, {B_LEFT, -M_PI_2}};   // the same arm in 90° steps
    for (int i = 0; i < 4; i++) { setKeyPath(_key[arms[i].b], _grad[arms[i].b], armPath(self.dpadCenter, self.dpadR, K_ARM_W * u * [self effScale:NODE_DPAD], K_ARM_IN * u * [self effScale:NODE_DPAD], arms[i].angle, 6 * u));
        CGPoint dc = self.dpadCenter; CGFloat dr = self.dpadR * 0.66;   // the arm's white arrow, two thirds out
        placeLabel(_label[arms[i].b], CGPointMake(dc.x + dr * sin(arms[i].angle), dc.y - dr * cos(arms[i].angle)), clampd(13 * u * [self effScale:NODE_DPAD], 8, 30)); }
    CGFloat mr = K_MENU_R * u; CGPoint mc = self.menuCenter;
    _menu.frame = CGRectMake(mc.x - mr, mc.y - mr, 2 * mr, 2 * mr); _menu.layer.cornerRadius = mr;
    _menu.layer.shadowPath = [UIBezierPath bezierPathWithOvalInRect:_menu.bounds].CGPath;
    [_menu setImage:[UIImage systemImageNamed:@"gearshape.fill" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:13 * u weight:UIImageSymbolWeightSemibold]] forState:UIControlStateNormal];
    setPath(_ring, circlePath(self.stickHome, [self stickR:0]));   // at the home; refresh offsets the layer while the floating stick is held
    CGFloat k = K_KNOB_R * u * [self effScale:NODE_STICK]; _knob.bounds = CGRectMake(0, 0, 2 * k, 2 * k);
    setPath(_knob, circlePath(CGPointMake(k, k), k));
    CAShapeLayer *in = (CAShapeLayer *)_knob.sublayers.firstObject; CGPathRef ip = circlePath(CGPointMake(k, k), k * 0.62);
    in.frame = _knob.bounds; in.path = ip; CGPathRelease(ip);
    CGMutablePathRef tp = CGPathCreateMutable();   // the knob's grip ticks: 24 short marks on its rim
    for (int i = 0; i < 24; i++) { CGFloat an = i * 2 * M_PI / 24;
        CGPathMoveToPoint(tp, NULL, k + cos(an) * k * 0.86, k + sin(an) * k * 0.86);
        CGPathAddLineToPoint(tp, NULL, k + cos(an) * k * 0.96, k + sin(an) * k * 0.96); }
    _ticks.frame = _knob.bounds; _ticks.path = tp; CGPathRelease(tp);
    [CATransaction commit];
    [self refresh];
    if (_editing) [self layoutEditorPanel];
}
- (void)safeAreaInsetsDidChange { [super safeAreaInsetsDidChange]; [self setNeedsLayout]; }
- (void)refresh {   // pressed state → fill, sticks → knob position; opacity and the editor's selection / hidden ghosting
    uint64_t all = _editing ? _testBits : (_faceBits | _dpadBits | _btnBits);
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    for (int b = 0; b < B_N; b++) { BOOL on = (all >> b) & 1; int node = [self nodeForButton:b]; BOOL sel = _editing && node == _selNode, ghost = _editing && [self nodeHidden:node];
        _key[b].fillColor = (on ? k_on : k_idle).CGColor; _label[b].foregroundColor = (on ? k_textOn : k_text).CGColor;
        _grad[b].colors = on ? k_grad_on : k_grad_idle; _grad[b].opacity = ghost ? 0.25 : [self effOpacity:node];
        _key[b].strokeColor = (sel ? UIColor.systemCyanColor : k_line).CGColor; _key[b].lineWidth = sel ? 3 : 1.5;
        _key[b].lineDashPattern = ghost ? @[@4, @3] : nil;
        _key[b].opacity = ghost ? 0.25 : [self effOpacity:node]; }
    CGPoint h = [self stickCentre:0], o = [self knobOffset:0];
    BOOL ssel = _editing && _selNode == NODE_STICK, sghost = _editing && [self nodeHidden:NODE_STICK];
    CGPoint home = self.stickHome; _ring.position = CGPointMake(h.x - home.x, h.y - home.y); _ring.opacity = sghost ? 0.25 : [self effOpacity:NODE_STICK];
    _ring.strokeColor = (ssel ? UIColor.systemCyanColor : k_line).CGColor; _ring.lineWidth = ssel ? 3 : 1.5; _ring.lineDashPattern = sghost ? @[@4, @3] : nil;
    _knob.position = CGPointMake(h.x + o.x, h.y + o.y); _knob.fillColor = (_stick[0] ? k_on : k_idle).CGColor; _knob.opacity = _ring.opacity;
    _knob.strokeColor = _ring.strokeColor; _knob.lineWidth = _ring.lineWidth;
    [CATransaction commit];
}

// ---- Custom layout persistence ----
// The custom layout document (NSUserDefaults, pad_custom_key): {version: 1, baseFull, globalScale, globalOpacity,
//   nodes: {<k_node_keys>: {x, y, scale, opacity, hidden, locked}}} — x/y are the node's centre relative to the controls rectangle.
// An unknown version or a malformed document is ignored (the custom layout is rebuilt from the profile's layout on demand).
- (void)loadPadPrefs {
    NSDictionary *d = [NSUserDefaults.standardUserDefaults dictionaryForKey:pad_prefs_key()];
    if (!d) return;
    NSNumber *f = d[@"stickFloat"], *se = d[@"sensitivity"], *sw = d[@"swapAB"];
    if ([f isKindOfClass:NSNumber.class]) _stickFloat = f.boolValue;
    if ([se isKindOfClass:NSNumber.class]) _sensitivity = clampd(se.doubleValue, 0.5, 2);
    if ([sw isKindOfClass:NSNumber.class]) _swapAB = sw.boolValue;
}
- (void)savePadPrefs {
    [NSUserDefaults.standardUserDefaults setObject:@{@"stickFloat": @(_stickFloat), @"sensitivity": @(_sensitivity), @"swapAB": @(_swapAB)} forKey:pad_prefs_key()];
}
- (void)loadCustomLayout {
    NSDictionary *d = [NSUserDefaults.standardUserDefaults dictionaryForKey:pad_custom_key()];
    NSNumber *v = d[@"version"];
    if (![v isKindOfClass:NSNumber.class] || v.integerValue != 1) return;
    NSDictionary *nodes = d[@"nodes"];
    if (![nodes isKindOfClass:NSDictionary.class]) return;
    NSNumber *bf = d[@"baseFull"], *gs = d[@"globalScale"], *go = d[@"globalOpacity"];
    if ([bf isKindOfClass:NSNumber.class]) _customFull = bf.boolValue;
    if ([gs isKindOfClass:NSNumber.class]) _gScale = clampd(gs.doubleValue, 0.6, 1.6);
    if ([go isKindOfClass:NSNumber.class]) _gOpacity = clampd(go.doubleValue, 0.2, 1);
    for (int i = 0; i < (int)(sizeof k_nodes / sizeof *k_nodes); i++) { int n = k_nodes[i];
        NSDictionary *nd = nodes[k_node_keys[n]];
        if (![nd isKindOfClass:NSDictionary.class]) continue;
        NSNumber *x = nd[@"x"], *y = nd[@"y"], *sc = nd[@"scale"], *op = nd[@"opacity"], *hi = nd[@"hidden"], *lo = nd[@"locked"];
        if ([x isKindOfClass:NSNumber.class]) _nx[n] = clampd(x.doubleValue, 0, 1);
        if ([y isKindOfClass:NSNumber.class]) _ny[n] = clampd(y.doubleValue, 0, 1);
        if ([sc isKindOfClass:NSNumber.class]) _nScale[n] = clampd(sc.doubleValue, 0.5, 2);
        if ([op isKindOfClass:NSNumber.class]) _nOpacity[n] = clampd(op.doubleValue, 0.1, 1);
        if ([hi isKindOfClass:NSNumber.class]) _nHidden[n] = hi.boolValue;
        if ([lo isKindOfClass:NSNumber.class]) _nLocked[n] = lo.boolValue;
    }
    _hasCustom = YES;
}
- (void)saveCustomLayout {
    NSMutableDictionary *nodes = [NSMutableDictionary dictionary];
    for (int i = 0; i < (int)(sizeof k_nodes / sizeof *k_nodes); i++) { int n = k_nodes[i];
        nodes[k_node_keys[n]] = @{@"x": @(_nx[n]), @"y": @(_ny[n]), @"scale": @(_nScale[n]), @"opacity": @(_nOpacity[n]), @"hidden": @(_nHidden[n]), @"locked": @(_nLocked[n])};
    }
    NSDictionary *d = @{@"version": @1, @"baseFull": @(_customFull), @"globalScale": @(_gScale), @"globalOpacity": @(_gOpacity), @"nodes": nodes};
    [NSUserDefaults.standardUserDefaults setObject:d forKey:pad_custom_key()];
}
- (void)generateCustomWithBaseFull:(BOOL)baseFull {   // an editable copy of a built-in layout: read its geometry with the custom layout off, then save
    BOOL oc = _custom, of = _full, ot = _tap;
    _custom = NO; _full = baseFull; _tap = NO;
    CGRect c = _layout.controls; CGFloat w = MAX(c.size.width, 1), h = MAX(c.size.height, 1);
    for (int i = 0; i < (int)(sizeof k_nodes / sizeof *k_nodes); i++) { int n = k_nodes[i];
        CGPoint p = [self nodeCenter:n];
        _nx[n] = clampd((p.x - CGRectGetMinX(c)) / w, 0, 1); _ny[n] = clampd((p.y - CGRectGetMinY(c)) / h, 0, 1);
        _nScale[n] = _nOpacity[n] = 1; _nLocked[n] = NO;
        _nHidden[n] = (n == NODE_DPAD || n == B_LS || n == B_RS) ? !baseFull : NO;   // the 3D-only controls start hidden on a 2D base; the editor can unhide them
    }
    _gScale = _gOpacity = 1; _customFull = baseFull; _hasCustom = YES;
    _custom = oc; _full = of; _tap = ot;
    [self saveCustomLayout];
}

// ---- Button layout editor ----
// Opened from the in-game menu (dm_pad_editor_open). Dragging a node moves it live; the panel's sliders and switches adjust the selected node, the globals,
// the stick and the A/B swap; 按键测试 names the control under the finger instead of dragging. 完成 saves, 取消 restores the snapshot taken on entry, 恢复默认
// rebuilds the nodes from the layout the custom one was made from. A locked node can be selected (to unlock it) but not dragged or resized.
- (void)openEditor {
    if (_editing) return;
    [self reset];
    _snapLayout = [self padLayout]; _snapHadCustom = _hasCustom; _snapFull = _customFull;
    _snapGScale = _gScale; _snapGOpacity = _gOpacity; _snapFloat = _stickFloat; _snapSens = _sensitivity; _snapSwap = _swapAB;
    memcpy(_snapNx, _nx, sizeof _nx); memcpy(_snapNy, _ny, sizeof _ny); memcpy(_snapScale, _nScale, sizeof _nScale);
    memcpy(_snapOpacity, _nOpacity, sizeof _nOpacity); memcpy(_snapHidden, _nHidden, sizeof _nHidden); memcpy(_snapLocked, _nLocked, sizeof _nLocked);
    if (!_custom) [self setPadLayout:3];
    _editing = YES; _selNode = -1; _testMode = NO; _testBits = 0; _panelCollapsed = NO;
    _menu.hidden = YES; _controls.hidden = NO;   // the controls stay visible for editing even with a physical controller connected
    [self buildEditorPanel]; _panel.hidden = NO;
    [self applyLayout]; [self setNeedsLayout]; [self syncEditorControls]; [self setTestText:@"触控：—"];
}
- (void)closeEditor:(BOOL)save {
    if (!_editing) return;
    [self reset];
    if (save) { [self saveCustomLayout]; [self savePadPrefs]; }
    else {
        memcpy(_nx, _snapNx, sizeof _nx); memcpy(_ny, _snapNy, sizeof _ny); memcpy(_nScale, _snapScale, sizeof _nScale);
        memcpy(_nOpacity, _snapOpacity, sizeof _nOpacity); memcpy(_nHidden, _snapHidden, sizeof _nHidden); memcpy(_nLocked, _snapLocked, sizeof _nLocked);
        _gScale = _snapGScale; _gOpacity = _snapGOpacity; _customFull = _snapFull;
        _stickFloat = _snapFloat; _sensitivity = _snapSens; _swapAB = _snapSwap; [self applyABLabels];
        _hasCustom = _snapHadCustom;
        if (_snapHadCustom) [self saveCustomLayout];   // 恢复默认 saved on the way: put the snapshot back
        else [NSUserDefaults.standardUserDefaults removeObjectForKey:pad_custom_key()];
        _custom = _snapLayout == 3; _full = _snapLayout == 1; _tap = _snapLayout == 2;
        [NSUserDefaults.standardUserDefaults setObject:@(_snapLayout) forKey:k_layout_key];
    }
    _editing = NO; _testMode = NO; _testBits = 0; _selNode = -1; _dragTouch = nil;
    _panel.hidden = YES; _menu.hidden = NO; _controls.hidden = _padOff;
    [self applyLayout]; [self setNeedsLayout]; [self refresh];
}
- (void)buildEditorPanel {
    if (_panel) return;
    _panel = [[UIView alloc] initWithFrame:CGRectZero];
    _panel.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.92];
    _panel.layer.cornerRadius = 16; _panel.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.25].CGColor; _panel.layer.borderWidth = 1;
    [self addSubview:_panel];
    _collapseBtn = ed_button(@"收起", NO, self, @selector(edToggleCollapse));
    UIStackView *top = [[UIStackView alloc] initWithArrangedSubviews:@[ed_label(@"按钮布局", 17, UIFontWeightSemibold), _collapseBtn,
        ed_button(@"恢复默认", NO, self, @selector(edResetDefault)), ed_button(@"取消", NO, self, @selector(edCancel)), ed_button(@"完成", YES, self, @selector(edDone))]];
    top.spacing = 10; top.alignment = UIStackViewAlignmentCenter;
    _selLabel = ed_label(@"当前按键：未选中", 14, UIFontWeightRegular);
    _testLabel = ed_label(@"触控：—", 14, UIFontWeightRegular);
    UIStackView *info = [[UIStackView alloc] initWithArrangedSubviews:@[_selLabel, _testLabel]];
    info.spacing = 16; info.alignment = UIStackViewAlignmentCenter;
    _sNodeScale = ed_slider(0.5f, 2.0f, self, @selector(edNodeScale:)); _vNodeScale = ed_label(@"", 13, UIFontWeightRegular);
    _sNodeOpacity = ed_slider(0.1f, 1.0f, self, @selector(edNodeOpacity:)); _vNodeOpacity = ed_label(@"", 13, UIFontWeightRegular);
    _sGlobalScale = ed_slider(0.6f, 1.6f, self, @selector(edGlobalScale:)); _vGlobalScale = ed_label(@"", 13, UIFontWeightRegular);
    _sGlobalOpacity = ed_slider(0.2f, 1.0f, self, @selector(edGlobalOpacity:)); _vGlobalOpacity = ed_label(@"", 13, UIFontWeightRegular);
    _sSens = ed_slider(0.5f, 2.0f, self, @selector(edSensitivity:)); _vSens = ed_label(@"", 13, UIFontWeightRegular);
    UIStackView *toggles1 = [[UIStackView alloc] initWithArrangedSubviews:@[ed_switch_row(@"隐藏按键", &_swHide, self, @selector(edHide:)), ed_switch_row(@"锁定按键", &_swLock, self, @selector(edLock:)), ed_switch_row(@"按键测试", &_swTest, self, @selector(edTest:))]];
    toggles1.spacing = 18; toggles1.alignment = UIStackViewAlignmentCenter;
    UIStackView *toggles2 = [[UIStackView alloc] initWithArrangedSubviews:@[ed_switch_row(@"摇杆浮动", &_swFloat, self, @selector(edFloat:)), ed_switch_row(@"A/B 交换", &_swSwap, self, @selector(edSwap:))]];
    toggles2.spacing = 18; toggles2.alignment = UIStackViewAlignmentCenter;
    _panelBody = [[UIStackView alloc] initWithArrangedSubviews:@[info,
        ed_slider_row(@"按键大小", _sNodeScale, _vNodeScale), ed_slider_row(@"按键透明度", _sNodeOpacity, _vNodeOpacity),
        ed_slider_row(@"全局大小", _sGlobalScale, _vGlobalScale), ed_slider_row(@"全局透明度", _sGlobalOpacity, _vGlobalOpacity),
        ed_slider_row(@"摇杆灵敏度", _sSens, _vSens), toggles1, toggles2]];
    _panelBody.axis = UILayoutConstraintAxisVertical; _panelBody.spacing = 6;
    UIStackView *root = [[UIStackView alloc] initWithArrangedSubviews:@[top, _panelBody]];
    root.axis = UILayoutConstraintAxisVertical; root.spacing = 8; root.translatesAutoresizingMaskIntoConstraints = NO;
    [_panel addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:_panel.leadingAnchor constant:14], [root.trailingAnchor constraintEqualToAnchor:_panel.trailingAnchor constant:-14],
        [root.topAnchor constraintEqualToAnchor:_panel.topAnchor constant:10], [root.bottomAnchor constraintLessThanOrEqualToAnchor:_panel.bottomAnchor constant:-10]]];
}
- (void)layoutEditorPanel {
    if (!_panel || _panel.hidden) return;
    CGRect b = self.bounds; CGFloat w = MIN(b.size.width - 16, 640), h = _panelCollapsed ? 56 : MIN(360, b.size.height - 16);
    _panel.frame = CGRectMake((b.size.width - w) / 2, b.size.height - h - 8, w, h);
    _panelBody.hidden = _panelCollapsed;
    [_collapseBtn setTitle:_panelCollapsed ? @"展开" : @"收起" forState:UIControlStateNormal];
}
- (void)syncEditorControls {
    BOOL has = _selNode >= 0, locked = has && _nLocked[_selNode];
    _selLabel.text = has ? [NSString stringWithFormat:@"当前按键：%@%@", k_node_names[_selNode], locked ? @"（已锁定）" : @""] : @"当前按键：未选中（点按一个按键）";
    _sNodeScale.enabled = has && !locked; _sNodeOpacity.enabled = has && !locked; _swHide.enabled = has; _swLock.enabled = has;
    if (has) { _sNodeScale.value = (float)_nScale[_selNode]; _sNodeOpacity.value = (float)_nOpacity[_selNode]; _swHide.on = _nHidden[_selNode]; _swLock.on = _nLocked[_selNode]; }
    _vNodeScale.text = has ? [NSString stringWithFormat:@"%.2f×", _nScale[_selNode]] : @"—";
    _vNodeOpacity.text = has ? [NSString stringWithFormat:@"%.0f%%", _nOpacity[_selNode] * 100] : @"—";
    _sGlobalScale.value = (float)_gScale; _vGlobalScale.text = [NSString stringWithFormat:@"%.2f×", _gScale];
    _sGlobalOpacity.value = (float)_gOpacity; _vGlobalOpacity.text = [NSString stringWithFormat:@"%.0f%%", _gOpacity * 100];
    _sSens.value = (float)_sensitivity; _vSens.text = [NSString stringWithFormat:@"%.2f×", _sensitivity];
    _swFloat.on = _stickFloat; _swSwap.on = _swapAB; _swTest.on = _testMode;
}
- (void)setTestText:(NSString *)s { _testLabel.text = s; }
- (void)edNodeScale:(UISlider *)s { if (_selNode < 0) return; _nScale[_selNode] = s.value; [self setNeedsLayout]; [self syncEditorControls]; }
- (void)edNodeOpacity:(UISlider *)s { if (_selNode < 0) return; _nOpacity[_selNode] = s.value; [self refresh]; [self syncEditorControls]; }
- (void)edGlobalScale:(UISlider *)s { _gScale = s.value; [self setNeedsLayout]; [self syncEditorControls]; }
- (void)edGlobalOpacity:(UISlider *)s { _gOpacity = s.value; [self refresh]; [self syncEditorControls]; }
- (void)edSensitivity:(UISlider *)s { _sensitivity = s.value; [self syncEditorControls]; }
- (void)edHide:(UISwitch *)sw { if (_selNode < 0) return; _nHidden[_selNode] = sw.on; [self applyLayout]; [self setNeedsLayout]; [self syncEditorControls]; }
- (void)edLock:(UISwitch *)sw { if (_selNode < 0) return; _nLocked[_selNode] = sw.on; [self syncEditorControls]; [self refresh]; }
- (void)edFloat:(UISwitch *)sw { _stickFloat = sw.on; [self refresh]; }
- (void)edSwap:(UISwitch *)sw { _swapAB = sw.on; [self applyABLabels]; [self refresh]; }
- (void)edTest:(UISwitch *)sw { _testMode = sw.on; _testBits = 0; _dragTouch = nil; _stick[0] = nil; [self setTestText:sw.on ? @"触控：按住任意按键" : @"触控：—"]; [self refresh]; }
- (void)edResetDefault { [self generateCustomWithBaseFull:_customFull]; _selNode = -1; [self applyLayout]; [self setNeedsLayout]; [self syncEditorControls]; }
- (void)edCancel { [self closeEditor:NO]; }
- (void)edDone { [self closeEditor:YES]; }
- (void)edToggleCollapse { _panelCollapsed = !_panelCollapsed; [self layoutEditorPanel]; }
- (void)editTouchesBegan:(NSSet<UITouch *> *)ts {
    for (UITouch *t in ts) { CGPoint p = [t locationInView:self];
        if (_testMode) { [self testTouch:t point:p began:YES]; continue; }
        int n = [self nodeAt:p];
        [self setTestText:[NSString stringWithFormat:@"触控：%@", n >= 0 ? k_node_names[n] : @"—"]];
        if (n < 0) continue;
        _selNode = n; [self syncEditorControls]; [self refresh];
        if (!_nLocked[n]) { _dragTouch = t; CGPoint c = [self nodeCenter:n]; _dragOff = CGPointMake(p.x - c.x, p.y - c.y); }
    }
}
- (void)editTouchesMoved:(NSSet<UITouch *> *)ts {
    for (UITouch *t in ts) { CGPoint p = [t locationInView:self];
        if (_testMode) { [self testTouch:t point:p began:NO]; continue; }
        if (t != _dragTouch || _selNode < 0) continue;
        CGRect c = _layout.controls; CGPoint np = CGPointMake(p.x - _dragOff.x, p.y - _dragOff.y);
        _nx[_selNode] = clampd((np.x - CGRectGetMinX(c)) / MAX(c.size.width, 1), 0, 1);
        _ny[_selNode] = clampd((np.y - CGRectGetMinY(c)) / MAX(c.size.height, 1), 0, 1);
        [self setNeedsLayout];   // live preview: layoutSubviews redraws every control at its node
    }
}
- (void)editTouchesEnded:(NSSet<UITouch *> *)ts {
    for (UITouch *t in ts) {
        if (t == _dragTouch) _dragTouch = nil;
        if (_testMode) { if (t == _stick[0]) _stick[0] = nil; _testBits = 0; [self setTestText:@"触控：按住任意按键"]; [self refresh]; }
    }
}
- (void)testTouch:(UITouch *)t point:(CGPoint)p began:(BOOL)began {   // the button test: name and light up what the finger holds, without sending it to the game
    NSMutableArray<NSString *> *names = [NSMutableArray array]; uint64_t bits = 0;
    int hit = [self btnAt:p];
    if (hit >= 0) { bits |= 1ull << hit; [names addObject:k_node_names[[self nodeForButton:hit]]]; }
    uint64_t f = [self faceAt:p];
    if (f) { bits |= f; for (int b = B_A; b <= B_Y; b++) if (f & (1ull << b)) [names addObject:k_node_names[b]]; }
    if ([self dpadOn] && dist(p, self.dpadCenter) <= MAX(self.dpadR * K_DPAD_GRAB, 22)) { uint64_t d = [self dpadAt:p]; bits |= d;
        if (d & (1ull << B_UP)) [names addObject:@"方向键上"]; if (d & (1ull << B_DOWN)) [names addObject:@"方向键下"];
        if (d & (1ull << B_LEFT)) [names addObject:@"方向键左"]; if (d & (1ull << B_RIGHT)) [names addObject:@"方向键右"]; }
    if (![self nodeHidden:NODE_STICK]) {
        BOOL grab = _stickFloat ? p.x < CGRectGetMidX(_layout.controls) : dist(p, self.stickHome) <= MAX([self stickR:0] * K_STICK_GRAB, 22);
        if (began && grab && !_stick[0]) { _stick[0] = t; _stickNow[0] = p; if (_stickFloat) _lCentre = p; }
        if (_stick[0] == t) { _stickNow[0] = p;
            if (_stickFloat) { CGFloat d = dist(p, _lCentre), R = [self stickR:0]; if (d > R) _lCentre = CGPointMake(p.x - (p.x - _lCentre.x) * R / d, p.y - (p.y - _lCentre.y) * R / d); }
            CGPoint o = [self knobOffset:0]; [names addObject:[NSString stringWithFormat:@"左摇杆 %.0f%%", MIN(hypot(o.x, o.y) / [self stickR:0], 1) * 100]]; }
    }
    if ([self rightStickOn] && [self inRightArea:p] && !f && hit < 0) [names addObject:@"右摇杆"];
    if (_swapAB && (bits & ((1ull << B_A) | (1ull << B_B)))) [names addObject:@"（A/B 已交换）"];
    _testBits = bits;
    [self setTestText:[NSString stringWithFormat:@"触控：%@", names.count ? [names componentsJoinedByString:@" + "] : @"—"]];
    [self refresh];
}

// ---- Physical controllers ----
// Each supported controller is a player of its own, as on the Mac (front_mac.m): it holds a slot (pad_slots.h: player 1 first, a reconnected controller
// gets its player back) and goes to dm_pad_set_player, and hle_hid.c reports player n on its own npad while the slot is held (dm_pad_players). Player 1's controller is ORed
// with the touch gamepad; a one-player game that supports only No1 / Handheld still sees every controller as player 1 (hle_hid.c). Each player has its controller's rumble and
// gyro; the phone's gyro is player 1's. With DM_PAD_MERGE=1 every controller is player 1, as before (the last one moved wins). With DM_PAD_PRESS_TO_JOIN=1 a controller is
// no player until one of its buttons is pressed, then it is the lowest player free (pad_slot_take_lowest), as on the Mac: the players choose their order
static pad_slots g_slots;
static GCController *g_held[DM_PLAYERS];   // the controller of each slot, kept alive while it holds it (the slot table keys on its pointer)
static int g_merge, g_press_to_join;
static int32_t axis(float v) { return (int32_t)(fmaxf(-1.f, fminf(1.f, v)) * 32767); }
static const char *pad_name(GCController *c);
static void npad_name(int p, char *out, size_t cap);
static int cp_poll(void);
static void pad_report(GCController *c, uint64_t m, float lx, float ly, float rx, float ry) {
    int p = g_merge ? 0 : pad_slot_of(&g_slots, (__bridge const void *)c); if (p < 0 && !g_press_to_join) return;
    if (p < 0) {   // DM_PAD_PRESS_TO_JOIN=1: it joins at its first button, a press the game also gets
        char nb[16];
        if (!m) return;
        if ((p = pad_slot_take_lowest(&g_slots, (__bridge const void *)c, pad_name(c))) < 0) { LOG("controller '%s': a button pressed, but all %d players are taken", pad_name(c), DM_PLAYERS); return; }
        g_held[p] = c; dm_motion_attach(c, p); dm_pad_players(pad_slot_mask(&g_slots));
        npad_name(p, nb, sizeof nb); LOG("controller '%s': a button pressed: player %d (npad %s)", pad_name(c), p + 1, nb);
    }
    if (cp_poll()) return;   // the controller applet's prompt has the controllers (front_ctrl_support)
    dm_haptics_apple_controller(p, c);
    dm_pad_set_player(p, m, axis(lx), axis(ly), axis(rx), axis(ry));
}
// iOS presents a lone Joy-Con sideways through live input, with no extended gamepad (#2971).
// Its direction pad is the stick and the face buttons go by position, as in SDL's Apple mapping.
static GCControllerLiveInput *pad_live_input(GCController *c) {
    NSString *category = c.productCategory;
    if ([category isEqualToString:@"Nintendo Switch Joy-Con (L)"] || [category isEqualToString:@"Nintendo Switch Joy-Con (R)"]) return c.input;
    return nil;
}
static id<GCDirectionPadElement> pad_live_stick(GCControllerLiveInput *input) {
    return input.dpads[GCInputLeftThumbstick] ?: input.dpads[GCInputDirectionPad];
}
static BOOL pad_usable(GCController *c) {
    if (c.extendedGamepad) return YES;
    GCControllerLiveInput *input = pad_live_input(c);
    return pad_live_stick(input) || input.buttons[GCInputButtonA] || input.buttons[GCInputButtonX];
}
static uint64_t pad_live_buttons(GCControllerLiveInput *input) {
    uint64_t m = 0;
    #define K(name, bit) if (input.buttons[name].pressedInput.pressed) m |= 1ull << bit
    K(GCInputButtonX, B_A); K(GCInputButtonA, B_B); K(GCInputButtonY, B_X); K(GCInputButtonB, B_Y);
    K(GCInputLeftShoulder, B_L); K(GCInputRightShoulder, B_R); K(GCInputLeftTrigger, B_ZL); K(GCInputRightTrigger, B_ZR);
    K(GCInputButtonMenu, B_PLUS); K(GCInputButtonOptions, B_MINUS); K(GCInputLeftThumbstickButton, B_LS);
    #undef K
    return m;
}
static void read_pad(GCController *c) {
    GCExtendedGamepad *g = c.extendedGamepad;
    if (!g) {
        GCControllerLiveInput *input = pad_live_input(c);
        if (!input) return;
        id<GCDirectionPadElement> stick = pad_live_stick(input);
        pad_report(c, pad_live_buttons(input), stick.xAxis.value, stick.yAxis.value, 0, 0);
        return;
    }
    _Static_assert(DM_BTN_A == 1u << B_A && DM_BTN_B == 1u << B_B && DM_BTN_X == 1u << B_X && DM_BTN_Y == 1u << B_Y, "face button bits");
    uint64_t m = dm_pad_face(g);   // by position, a Nintendo pad by its labels
    #define K(btn, bit) if (btn.isPressed) m |= 1ull << bit
    K(g.leftShoulder, B_L); K(g.rightShoulder, B_R); K(g.leftTrigger, B_ZL); K(g.rightTrigger, B_ZR);
    K(g.buttonMenu, B_PLUS); if (g.buttonOptions) K(g.buttonOptions, B_MINUS);
    if (g.leftThumbstickButton) K(g.leftThumbstickButton, B_LS); if (g.rightThumbstickButton) K(g.rightThumbstickButton, B_RS);
    K(g.dpad.left, B_LEFT); K(g.dpad.up, B_UP); K(g.dpad.right, B_RIGHT); K(g.dpad.down, B_DOWN);
    #undef K
    pad_report(c, m, g.leftThumbstick.xAxis.value, g.leftThumbstick.yAxis.value, g.rightThumbstick.xAxis.value, g.rightThumbstick.yAxis.value);
}
// Returns YES on first registration, so a controller waiting to join is logged once.
static BOOL pad_listen(GCController *c) {
    GCExtendedGamepad *g = c.extendedGamepad;
    if (g) {
        for (NSString *b in @[GCInputButtonHome, GCInputButtonShare]) c.physicalInputProfile.buttons[b].preferredSystemGestureState = GCSystemGestureStateDisabled;
        if (g.valueChangedHandler) return NO;
        g.valueChangedHandler = ^(GCExtendedGamepad *profile, GCControllerElement *el) {
            (void)el;
            if (profile.valueChangedHandler) read_pad(profile.controller);
        };
    } else {
        // The system keeps Home and Capture for a lone Joy-Con, as before it had a game input route.
        GCControllerLiveInput *input = c.input;
        if (input.elementValueDidChangeHandler) return NO;
        __weak GCController *weak = c;
        input.elementValueDidChangeHandler = ^(id<GCDevicePhysicalInput> state, id<GCPhysicalInputElement> el) {
            (void)el;
            GCController *controller = weak;
            if (controller && state.elementValueDidChangeHandler) read_pad(controller);
        };
    }
    return YES;
}
static void pad_unlisten(GCController *c) {
    if (c.extendedGamepad) c.extendedGamepad.valueChangedHandler = nil;
    else pad_live_input(c).elementValueDidChangeHandler = nil;
}
static const char *pad_name(GCController *c) { return c.vendorName.UTF8String ?: "?"; }
static void npad_name(int p, char *out, size_t cap) { uint32_t id = dm_player_npad(p); if (id == 0x20) snprintf(out, cap, "handheld"); else snprintf(out, cap, "%u", id); }
static void pads_start(void) {
    const char *e = getenv("DM_PAD_MERGE"); g_merge = e && atoi(e);
    e = getenv("DM_PAD_PRESS_TO_JOIN"); g_press_to_join = !g_merge && e && atoi(e);
    LOG("front end: %s", g_merge ? "every controller is player 1 (DM_PAD_MERGE)" : "each controller is a player of its own, the touch gamepad plays with player 1");
    if (g_press_to_join) LOG("front end: a controller becomes a player at its first button press, the lowest player free (DM_PAD_PRESS_TO_JOIN)");
}
// Called at start and on every connect / disconnect (gone: the controller that was just removed, nil otherwise); returns whether a controller is in use
static BOOL pads_merged(GCController *gone) {
    if (gone) dm_motion_detach(gone, 0);
    BOOL any = NO; int motion = 0;
    for (GCController *c in GCController.controllers) if (c != gone && pad_usable(c)) {
        if (c.motion.hasRotationRate) motion = 1;
        any = YES; pad_listen(c);
        dm_motion_attach(c, 0);   // every controller is player 1: the last one moved drives its six-axis sensor
        read_pad(c);
    }
    if (!any || !motion) dm_motion_clear(0);   // the phone's gyro (if on) takes over from its next sample
    if (!any) { dm_haptics_apple_controller(0, nil); dm_pad_set(0, 0, 0, 0, 0); }
    return any;
}
static BOOL pads_slotted(GCController *gone) {
    NSArray<GCController *> *now = GCController.controllers; char nb[16]; BOOL waiting = NO;
    for (int p = 0; p < DM_PLAYERS; p++) if (g_held[p] && (g_held[p] == gone || ![now containsObject:g_held[p]])) {
        npad_name(p, nb, sizeof nb); LOG("controller '%s' disconnected: player %d (npad %s) is free", pad_name(g_held[p]), p + 1, nb);
        pad_unlisten(g_held[p]);
        dm_motion_detach(g_held[p], p);   // player 1's: the phone's gyro (if on) takes over from its next sample
        dm_haptics_apple_controller(p, nil);
        pad_slot_free(&g_slots, (__bridge const void *)g_held[p]); g_held[p] = nil;
        dm_pad_set_player(p, 0, 0, 0, 0, 0);   // nothing stays pressed
    }
    for (GCController *c in now) if (c != gone && pad_usable(c) && pad_slot_of(&g_slots, (__bridge const void *)c) < 0) {
        if (g_press_to_join) {   // a player at its first button (read_pad)
            waiting = YES;
            if (pad_listen(c)) LOG("controller '%s' connected: press a button to play (DM_PAD_PRESS_TO_JOIN)", pad_name(c));
            continue;
        }
        int p = pad_slot_take(&g_slots, (__bridge const void *)c, pad_name(c));
        if (p < 0) { LOG("controller '%s' connected: all %d players are taken, not used", pad_name(c), DM_PLAYERS); continue; }
        g_held[p] = c; pad_listen(c);
        dm_motion_attach(c, p);
        npad_name(p, nb, sizeof nb); LOG("controller '%s' connected: player %d (npad %s)%s", pad_name(c), p + 1, nb, c.motion.hasRotationRate ? ", with motion (gyro)" : "");
        read_pad(c);
    }
    dm_pad_players(pad_slot_mask(&g_slots));
    dispatch_async(dispatch_get_main_queue(), ^{ cp_poll(); });   // a controller came or went while the controller applet's prompt is up
    return waiting || pad_slot_mask(&g_slots) != 0;   // a controller waiting for its first press hides the touch gamepad too
}
- (void)padsChanged:(NSNotification *)note {
    GCController *c = note.object, *gone = [note.name isEqual:GCControllerDidDisconnectNotification] ? c : nil;
    if (gone) pad_unlisten(gone);   // even a controller still waiting for its first press can have a handler
    if (c) {
        BOOL usable = pad_usable(c);
        if (!usable || g_merge) LOG("controller %s: %s%s", gone ? "disconnected" : "connected", pad_name(c), usable ? "" : " (no supported gamepad profile: not used)");
    }
    BOOL any = g_merge ? pads_merged(gone) : pads_slotted(gone);
    dispatch_async(dispatch_get_main_queue(), ^{ self->_padOff = any; self->_controls.hidden = any && !self->_editing; [self reset]; });   // the touch gamepad hides while any controller is in use (the editor keeps it visible)
}
@end

// The controller applet's prompt (front.h front_ctrl_support, ctrl_prompt.h; GitHub issue #1640), as the Mac's (front_mac.m): the game asked for more players than it sees, and
// the game's thread waits while a card is up over the game. A controller that joins meanwhile is a player at once (its first button with DM_PAD_PRESS_TO_JOIN, its connection
// without) and the count follows. A and B are GameController's buttonA and buttonB on an extended pad, or the mapped A and B of a lone Joy-Con (the joining press does not count); the card's
// Done and Cancel buttons take touches, and its scrim keeps every other touch from the game and the touch gamepad. The game gets no controller input while it is up, nor
// until the A or B that closed it is let go. A front end passes the texts in the player's language as DM_CTRL_PROMPT_TEXT (cp_text). Main thread
static ctrl_prompt g_cp; static int g_cp_confirm, g_cp_cancel, g_cp_ok;
static UIView *g_cp_view; static UILabel *g_cp_count; static UIButton *g_cp_done_btn; static dispatch_semaphore_t g_cp_done;
@interface DmCtrlPrompt : NSObject @end
@implementation DmCtrlPrompt
- (void)done { g_cp_confirm = 1; cp_poll(); }
- (void)cancel { g_cp_cancel = 1; cp_poll(); }
@end
static DmCtrlPrompt *g_cp_target;
static void cp_buttons(int *a, int *b) {
    *a = *b = 0;
    for (GCController *c in GCController.controllers) {
        GCExtendedGamepad *g = c.extendedGamepad;
        if (g) { *a |= g.buttonA.isPressed; *b |= g.buttonB.isPressed; }
        else if (pad_usable(c)) {
            uint64_t m = pad_live_buttons(c.input);
            *a |= (m & DM_BTN_A) != 0; *b |= (m & DM_BTN_B) != 0;
        }
    }
}
static int cp_waiting(void) {   // connected controllers that are no player yet
    int n = 0;
    if (!g_merge) for (GCController *c in GCController.controllers) if (pad_usable(c) && pad_slot_of(&g_slots, (__bridge const void *)c) < 0) n++;
    return n;
}
static UILabel *cp_label(const char *text, CGFloat size, UIFontWeight w, CGFloat alpha) {
    UILabel *l = [UILabel new]; l.text = @(text); l.font = [UIFont systemFontOfSize:size weight:w]; l.textColor = [UIColor colorWithWhite:1 alpha:alpha];
    l.numberOfLines = 0; l.textAlignment = NSTextAlignmentCenter; return l;
}
static UIButton *cp_button(const char *title, SEL action, int primary) {
    UIButtonConfiguration *cfg = primary ? UIButtonConfiguration.filledButtonConfiguration : UIButtonConfiguration.grayButtonConfiguration;
    cfg.title = @(title); cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule; cfg.buttonSize = UIButtonConfigurationSizeLarge;
    UIButton *b = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    [b addTarget:g_cp_target action:action forControlEvents:UIControlEventTouchUpInside]; return b;
}
static void cp_show(void) {   // the card once per prompt; its count and its Done button follow each step
    const char *env = getenv("DM_CTRL_PROMPT_TEXT"); char t[CP_TEXTS][256];
    for (int i = 0; i < CP_TEXTS; i++) cp_text(env, i, &g_cp, t[i], sizeof t[i]);
    if (!g_cp_view) {
        UIWindow *w = g_view.window;
        if (!w) for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) if ([sc isKindOfClass:UIWindowScene.class]) for (UIWindow *x in ((UIWindowScene *)sc).windows) if (x.isKeyWindow) w = x;
        if (!w) return;
        if (!g_cp_target) g_cp_target = [DmCtrlPrompt new];
        UIView *scrim = [[UIView alloc] initWithFrame:w.bounds]; scrim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        scrim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.6];
        g_cp_count = cp_label(t[CP_TEXT_COUNT], 20, UIFontWeightSemibold, 0.9);
        g_cp_done_btn = cp_button(t[CP_TEXT_DONE], @selector(done), 1);
        UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[g_cp_done_btn, cp_button(t[CP_TEXT_CANCEL], @selector(cancel), 0)]];
        actions.spacing = 16; actions.distribution = UIStackViewDistributionFillEqually;
        UIStackView *card = [[UIStackView alloc] initWithArrangedSubviews:@[cp_label(t[CP_TEXT_TITLE], 26, UIFontWeightBold, 1), cp_label(t[CP_TEXT_HINT], 17, UIFontWeightRegular, 0.6), g_cp_count, actions]];
        card.axis = UILayoutConstraintAxisVertical; card.spacing = 14; [card setCustomSpacing:28 afterView:g_cp_count];
        card.layoutMargins = UIEdgeInsetsMake(32, 36, 28, 36); card.layoutMarginsRelativeArrangement = YES;
        card.backgroundColor = [UIColor colorWithRed:0.10 green:0.10 blue:0.11 alpha:1]; card.layer.cornerRadius = 28;
        card.translatesAutoresizingMaskIntoConstraints = NO;
        [scrim addSubview:card];
        NSLayoutConstraint *wide = [card.widthAnchor constraintEqualToConstant:520]; wide.priority = UILayoutPriorityDefaultHigh;   // narrower on a narrow screen
        [NSLayoutConstraint activateConstraints:@[[card.centerXAnchor constraintEqualToAnchor:scrim.centerXAnchor], [card.centerYAnchor constraintEqualToAnchor:scrim.centerYAnchor],
            [card.widthAnchor constraintLessThanOrEqualToAnchor:scrim.widthAnchor constant:-32], wide]];
        [w addSubview:scrim]; g_cp_view = scrim;
    }
    g_cp_count.text = @(t[CP_TEXT_COUNT]);
    g_cp_done_btn.enabled = cp_can_confirm(&g_cp);
}
// One step of the prompt (a button, a touch on the card, a controller joining, coming or going); returns whether it keeps the game's input
static int cp_poll(void) {
    if (g_cp.phase == CP_IDLE) return 0;
    int a, b, joined = dm_players_reported(); cp_buttons(&a, &b);
    int confirm = g_cp_confirm, cancel = g_cp_cancel; g_cp_confirm = g_cp_cancel = 0;
    cp_phase was = g_cp.phase, ph = cp_step(&g_cp, joined, cp_waiting(), a, b, confirm, cancel);
    if (was == CP_OPEN && ph == CP_OPEN) cp_show();
    if (was == CP_OPEN && ph != CP_OPEN) {
        [g_cp_view removeFromSuperview]; g_cp_view = nil; g_cp_count = nil; g_cp_done_btn = nil;
        LOG("front end: controller prompt closed: %d players (%s)", joined, g_cp.ok ? "done" : "canceled");
        g_cp_ok = g_cp.ok; dispatch_semaphore_signal(g_cp_done);
        ph = cp_step(&g_cp, joined, 0, a, b, 0, 0);   // nothing held: the game has its input at once
    }
    if (ph == CP_IDLE) { for (int p = 0; p < DM_PLAYERS; p++) if (g_held[p]) read_pad(g_held[p]); return 0; }   // each controller read as it is now
    return 1;
}
int front_ctrl_support(int min, int max) {
    if (!front_metal_layer()) return -1;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        [g_view reset]; dm_touch_set(NULL, 0);   // nothing the game held stays pressed while the prompt has the input
        if (g_merge) dm_pad_set(0, 0, 0, 0, 0); else for (int p = 0; p < DM_PLAYERS; p++) if (g_held[p]) dm_pad_set_player(p, 0, 0, 0, 0, 0);
        int a, b; cp_buttons(&a, &b);
        g_cp_done = done; cp_open(&g_cp, min, max, dm_players_reported(), a, b);
        LOG("front end: controller prompt open: %d to %d players wanted, %d in, %d controllers waiting to join", min, max, g_cp.joined, cp_waiting());
        cp_show(); cp_poll();
    });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return g_cp_ok;
}

UIView *dm_gamepad_view(CGRect frame) { DmGamepad *v = [[DmGamepad alloc] initWithFrame:frame]; g_view = v; return v; }
void dm_gamepad_arrange(UIView *view, DmLayout layout) { [(DmGamepad *)view arrange:layout]; }
void dm_gamepad_opmode_changed(void) { [g_view opmodeChanged]; }
void dm_gamepad_touch_feedback(bool on) { [g_view setTouchFeedback:on]; }
int dm_pad_layout(void) { return g_view ? [g_view padLayout] : 0; }
bool dm_pad_layout_offered(int layout) { return layout == 0 || layout == 1 || layout == 3 || (layout == 2 && dm_opmode() == 0); }
void dm_pad_layout_set(int layout) { [g_view setPadLayout:layout]; }
void dm_pad_editor_open(void) { [g_view openEditorFromMenu]; }
bool dm_pad_swap_ab(void) { return g_view ? [g_view swapAB] : false; }
void dm_pad_swap_ab_set(bool on) { [g_view setSwapAB:on]; }
bool dm_pad_stick_float(void) { return g_view ? [g_view stickFloat] : false; }
void dm_pad_stick_float_set(bool on) { [g_view setStickFloat:on]; }
void dm_gamepad_active(void) { dispatch_async(dispatch_get_main_queue(), ^{ for (GCController *c in GCController.controllers) dm_motion_rearm(c); }); }   // On become active: motion_apple.h
void dm_gamepad_reset(void) {   // On resign active: release everything (a key held while switching away and released in background gets no "release")
    dispatch_async(dispatch_get_main_queue(), ^{ [g_view reset]; });
    pthread_mutex_lock(&g_mu); g_shake_btn = 0; pthread_mutex_unlock(&g_mu); publish();
    if (g_merge) dm_pad_set(0, 0, 0, 0, 0);
    else for (int p = 0; p < DM_PLAYERS; p++) if (g_held[p]) dm_pad_set_player(p, 0, 0, 0, 0, 0);
}
