// Ocean - water effect for Nyxian's home screen (ElleKit / TweakInject, runs inside SpringBoard).
//
//  * Water fills part of the screen (default: half) and its surface follows the gyro, with slosh/inertia.
//  * Three layered, animated waves + a deep-water gradient + a surface highlight.
//  * App icons that are in the water float: they ride the waves, bob and tilt gently.
//  * Everything is configurable from Tweak Settings (PreferenceLoader entry).
//  * No method swizzling: it only adds a view under the icons. Crash guard auto-disables after a crash.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreMotion/CoreMotion.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <notify.h>

#define kDomain   @"com.ganbi.ocean"
#define kNotify   "com.ganbi.ocean/prefs"
#define kLockName @"ocean-1.lock"
#define kMarkName @"ocean-1.reported"
#define kD        1200.0

// ---------- settings (live) ----------
static BOOL gEnabled = YES, gFloat = YES, gGyro = YES;
static double gLevel = 0.5, gWave = 1.0, gFloatStr = 1.0;
static NSInteger gTheme = 0, gFPS = 60;
static NSString *gSig = @"";
static NSString *gPrefSrc = @"(defaults, no prefs file found)";

// ---------- log / status ----------
static NSMutableString *LOGS;
static void lg(NSString *f, ...) NS_FORMAT_FUNCTION(1, 2);
static void lg(NSString *f, ...) {
    va_list a; va_start(a, f);
    NSString *s = [[NSString alloc] initWithFormat:f arguments:a];
    va_end(a);
    if (!LOGS) LOGS = [NSMutableString new];
    [LOGS appendFormat:@"%@\n", s];
}

static NSString *docsDir(void) { return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"]; }

static void writeAll(NSString *name, NSString *s) {
    NSMutableArray *paths = [NSMutableArray arrayWithObjects:
        [docsDir() stringByAppendingPathComponent:name],
        [NSTemporaryDirectory() stringByAppendingPathComponent:name], nil];
    NSString *hd = NSHomeDirectory();
    NSRange r = [hd rangeOfString:@"/Library/Boot/"];
    if (r.location != NSNotFound) [paths addObject:[[[hd substringToIndex:r.location] stringByAppendingString:@"/Documents/"] stringByAppendingString:name]];
    for (NSString *p in paths) [s writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

// ---------- reading Tweak Settings (PreferenceLoader) values ----------
static NSArray *prefPaths(void) {
    NSString *fn = [kDomain stringByAppendingString:@".plist"];
    NSMutableArray *a = [NSMutableArray array];
    [a addObject:[[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences"] stringByAppendingPathComponent:fn]];
    for (NSString *base in @[NSBundle.mainBundle.executablePath ?: @"", NSHomeDirectory()]) {
        NSRange r = [base rangeOfString:@"/Library/Boot/"];
        if (r.location == NSNotFound) continue;
        NSString *boot = [base substringToIndex:r.location + 14];
        NSString *root = [boot stringByAppendingString:@"org.emexlabs.procursus.jailed.root/Documents/rootfs"];
        [a addObject:[NSString stringWithFormat:@"%@/var/mobile/Library/Preferences/%@", root, fn]];
        [a addObject:[NSString stringWithFormat:@"%@/opt/procursus/var/mobile/Library/Preferences/%@", root, fn]];
    }
    return a;
}

static NSDictionary *readPrefs(void) {
    NSDictionary *best = nil; NSDate *bestD = nil;
    for (NSString *p in prefPaths()) {
        NSDictionary *at = [NSFileManager.defaultManager attributesOfItemAtPath:p error:nil];
        if (!at) continue;
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
        if (!d) continue;
        NSDate *m = at.fileModificationDate;
        if (!bestD || [m compare:bestD] == NSOrderedDescending) { best = d; bestD = m; gPrefSrc = p; }
    }
    if (!best) {
        NSDictionary *d = [[[NSUserDefaults alloc] initWithSuiteName:kDomain] dictionaryRepresentation];
        if (d[@"enabled"] || d[@"level"] || d[@"theme"] || d[@"wave"]) { best = d; gPrefSrc = @"NSUserDefaults"; }
    }
    return best;
}

static BOOL boolFrom(id v, BOOL def) { return v ? [v boolValue] : def; }
static double numFrom(id v, double def) { return (v && [v respondsToSelector:@selector(doubleValue)]) ? [v doubleValue] : def; }
static double clampd(double v, double lo, double hi) { return MAX(lo, MIN(hi, v)); }

// returns YES if effective settings changed
static BOOL loadPrefs(void) {
    NSDictionary *d = readPrefs();
    BOOL en = boolFrom(d[@"enabled"], YES);
    double level = clampd(numFrom(d[@"level"], 0.5), 0.15, 0.85);
    double wave = clampd(numFrom(d[@"wave"], 1.0), 0.2, 2.5);
    NSInteger theme = (NSInteger)clampd(numFrom(d[@"theme"], 0), 0, 5);
    BOOL fl = boolFrom(d[@"floatIcons"], YES);
    double fs = clampd(numFrom(d[@"floatStrength"], 1.0), 0, 2.5);
    NSInteger fps = numFrom(d[@"fps"], 60) <= 30 ? 30 : 60;
    BOOL gyro = boolFrom(d[@"gyro"], YES);
    NSString *sig = [NSString stringWithFormat:@"%d|%.3f|%.3f|%ld|%d|%.3f|%ld|%d", en, level, wave, (long)theme, fl, fs, (long)fps, gyro];
    if ([sig isEqualToString:gSig]) return NO;
    gSig = sig;
    gEnabled = en; gLevel = level; gWave = wave; gTheme = theme; gFloat = fl; gFloatStr = fs; gFPS = fps; gGyro = gyro;
    lg(@"prefs: enabled=%d level=%.2f wave=%.2f theme=%ld floatIcons=%d floatStr=%.2f fps=%ld gyro=%d src=%@",
       en, level, wave, (long)theme, fl, fs, (long)fps, gyro, gPrefSrc);
    return YES;
}

// ---------- water math ----------
static double waveH(double x, double t, double amp, double ph, double sm) {
    return amp * (sin(x * 0.011 + t * 1.6 * sm + ph)
                + 0.55 * sin(x * 0.023 - t * 1.1 * sm + ph * 1.7)
                + 0.25 * sin(x * 0.047 + t * 2.3 * sm + ph * 0.6)) / 1.8;
}

// wavy surface line at local y = surfY; filled down to the bottom unless `open`
static CGPathRef makeWave(double surfY, double amp, double t, double ph, double sm, BOOL open) {
    CGMutablePathRef p = CGPathCreateMutable();
    const double step = 12;
    BOOL first = YES;
    for (double x = -step; x <= kD + step; x += step) {
        double y = surfY + waveH(x, t, amp, ph, sm);
        if (first) { CGPathMoveToPoint(p, NULL, x, y); first = NO; }
        else CGPathAddLineToPoint(p, NULL, x, y);
    }
    if (!open) {
        CGPathAddLineToPoint(p, NULL, kD + step, kD + 10);
        CGPathAddLineToPoint(p, NULL, -step, kD + 10);
        CGPathCloseSubpath(p);
    }
    return p;
}

static NSArray *themeColors(NSInteger t) {
    #define C(r, g, b, a) [UIColor colorWithRed:r green:g blue:b alpha:a]
    switch (t) {
        case 1:  return @[C(0.60, 1.00, 0.95, 0.28), C(0.20, 0.85, 0.85, 0.32), C(0.00, 0.60, 0.70, 0.38), C(0.00, 0.30, 0.40, 0.55)];
        case 2:  return @[C(0.30, 0.50, 0.90, 0.30), C(0.10, 0.30, 0.70, 0.38), C(0.05, 0.20, 0.55, 0.45), C(0.00, 0.05, 0.25, 0.65)];
        case 3:  return @[C(0.60, 1.00, 0.80, 0.28), C(0.20, 0.80, 0.50, 0.32), C(0.05, 0.60, 0.35, 0.38), C(0.00, 0.25, 0.15, 0.55)];
        case 4:  return @[C(1.00, 0.80, 0.50, 0.28), C(1.00, 0.55, 0.35, 0.32), C(0.90, 0.30, 0.40, 0.38), C(0.35, 0.05, 0.30, 0.55)];
        case 5:  return @[C(1.00, 0.75, 0.90, 0.28), C(0.90, 0.50, 0.85, 0.32), C(0.65, 0.30, 0.80, 0.38), C(0.20, 0.05, 0.40, 0.55)];
        default: return @[C(0.55, 0.85, 1.00, 0.28), C(0.25, 0.65, 0.95, 0.32), C(0.05, 0.40, 0.80, 0.38), C(0.00, 0.15, 0.45, 0.55)];
    }
    #undef C
}

static double phaseOf(UIView *v) {
    uintptr_t a = (uintptr_t)(__bridge void *)v;
    return (double)((a >> 4) % 628) / 100.0;
}

// ---------- the engine ----------
@interface OceanEngine : NSObject
@property (nonatomic, weak) UIView *home;
@property (nonatomic, strong) UIView *container;
@property (nonatomic, strong) CAGradientLayer *deep;
@property (nonatomic, strong) CAShapeLayer *wBack, *wMid, *wFront, *foam;
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic, strong) CMMotionManager *mm;
@property (nonatomic, strong) NSHashTable *icons;
@property (nonatomic, assign) double phi, omega, gx, gy, t, offY, offV, lastTS, nextRefresh, nextVis;
@property (nonatomic, assign) BOOL gyroOK, visible, wasEnabled;
@end

@implementation OceanEngine

- (instancetype)init {
    if ((self = [super init])) { _gy = 1; _visible = YES; _wasEnabled = YES; _icons = [NSHashTable weakObjectsHashTable]; }
    return self;
}

- (void)build {
    UIView *c = [[UIView alloc] initWithFrame:CGRectMake(0, 0, kD, kD)];
    c.userInteractionEnabled = NO;
    c.backgroundColor = nil;
    self.container = c;

    CAGradientLayer *g = [CAGradientLayer layer];
    g.startPoint = CGPointMake(0.5, 0); g.endPoint = CGPointMake(0.5, 1);
    g.frame = CGRectMake(0, kD / 2, kD, 700);
    [c.layer addSublayer:g];
    self.deep = g;

    NSArray *names = @[@"wBack", @"wMid", @"wFront"];
    for (NSString *n in names) {
        CAShapeLayer *s = [CAShapeLayer layer];
        s.frame = CGRectMake(0, 0, kD, kD);
        [c.layer addSublayer:s];
        [self setValue:s forKey:n];
    }
    CAShapeLayer *f = [CAShapeLayer layer];
    f.frame = CGRectMake(0, 0, kD, kD);
    f.fillColor = nil;
    f.lineWidth = 2.5;
    f.lineJoin = kCALineJoinRound;
    [c.layer addSublayer:f];
    self.foam = f;
}

- (void)applyTheme {
    NSArray *c = themeColors(gTheme);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.wBack.fillColor = ((UIColor *)c[0]).CGColor;
    self.wMid.fillColor = ((UIColor *)c[1]).CGColor;
    self.wFront.fillColor = ((UIColor *)c[2]).CGColor;
    UIColor *deep = c[3];
    self.deep.colors = @[(id)[deep colorWithAlphaComponent:0].CGColor, (id)deep.CGColor];
    self.foam.strokeColor = [UIColor colorWithWhite:1 alpha:0.55].CGColor;
    [CATransaction commit];
}

- (void)ensureAttached {
    UIView *home = self.home;
    if (!home || !self.container) return;
    if (self.container.superview != home) {
        NSUInteger idx = MIN((NSUInteger)1, home.subviews.count);   // above the wallpaper, below the icons
        [home insertSubview:self.container atIndex:idx];
    }
}

- (void)attachTo:(UIView *)home {
    self.home = home;
    if (!self.container) [self build];
    [self applyTheme];
    [self ensureAttached];

    if (!self.mm) {
        self.mm = [CMMotionManager new];
        if (self.mm.deviceMotionAvailable) {
            self.mm.deviceMotionUpdateInterval = 1.0 / 60.0;
            [self.mm startDeviceMotionUpdates];
            self.gyroOK = YES;
        }
    }
    if (!self.link) {
        self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
        self.link.preferredFramesPerSecond = gFPS;
        [self.link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
}

- (void)prefsChanged {
    if (!self.container) return;
    [self applyTheme];
    self.link.preferredFramesPerSecond = gFPS;
    self.container.hidden = !gEnabled;
    if (!gEnabled || !gFloat) [self resetIcons];
}

- (BOOL)homeVisible {
    UIView *home = self.home;
    if (!home || !home.window || home.window.hidden || home.hidden || home.alpha < 0.05) return NO;
    for (UIView *s in home.subviews) {
        if ([NSStringFromClass(s.class) isEqualToString:@"SBFolderContainerView"]) {
            CALayer *pl = s.layer.presentationLayer ?: s.layer;
            if (s.hidden || pl.opacity < 0.05) return NO;
        }
    }
    return YES;
}

- (void)collect:(UIView *)v into:(NSHashTable *)t cls:(Class)c depth:(int)d {
    if (d > 14 || v == self.container) return;
    if ([v isKindOfClass:c]) { [t addObject:v]; return; }
    for (UIView *s in v.subviews) [self collect:s into:t cls:c depth:d + 1];
}

- (void)refreshIcons {
    NSHashTable *t = [NSHashTable weakObjectsHashTable];
    Class ic = NSClassFromString(@"SBIconView");
    if (ic && self.home) [self collect:self.home into:t cls:ic depth:0];
    self.icons = t;
}

- (void)resetIcons {
    for (UIView *v in self.icons.allObjects)
        if (!CATransform3DIsIdentity(v.layer.sublayerTransform)) v.layer.sublayerTransform = CATransform3DIdentity;
}

- (void)updateIconsSurfOff:(double)surfOff dx:(double)dx dy:(double)dy amp:(double)amp {
    if (self.t >= self.nextRefresh) { [self refreshIcons]; self.nextRefresh = self.t + 0.7; }
    UIView *home = self.home;
    double cx = home.bounds.size.width / 2, cy = home.bounds.size.height / 2;
    double tx = -dy, ty = dx;   // unit vector along the surface (perpendicular to "down")
    for (UIView *v in self.icons.allObjects) {
        UIView *sp = v.superview;
        if (!sp || !v.window) continue;
        CGPoint c = [sp convertPoint:v.center toView:home];
        double rx = c.x - cx, ry = c.y - cy;
        double depth = rx * dx + ry * dy - surfOff;    // > 0 means below the surface
        double u = rx * tx + ry * ty;                  // position along the surface
        double q = clampd((depth + 30.0) / 80.0, 0, 1);
        double sf = q * q * (3 - 2 * q);               // smoothstep
        if (!gFloat || sf < 0.001) {
            if (!CATransform3DIsIdentity(v.layer.sublayerTransform)) v.layer.sublayerTransform = CATransform3DIdentity;
            continue;
        }
        double x = kD / 2 + u;
        double h = waveH(x, self.t, amp * 0.85, 2.1, 1.0);
        double h2 = waveH(x + 5, self.t, amp * 0.85, 2.1, 1.0);
        double slope = (h2 - h) / 5.0;
        double ph = phaseOf(v);
        double s = gFloatStr * sf;
        double up = s * (-0.8 * h + 4.5 * sin(self.t * 1.2 + ph));
        double side = s * 3.0 * sin(self.t * 0.7 + ph * 1.9);
        double tX = -dx * up + tx * side;
        double tY = -dy * up + ty * side;
        double ang = clampd(s * (0.05 * sin(self.t * 0.9 + ph * 0.7) + 0.5 * atan(slope)), -0.25, 0.25);
        v.layer.sublayerTransform = CATransform3DConcat(CATransform3DMakeRotation(ang, 0, 0, 1), CATransform3DMakeTranslation(tX, tY, 0));
    }
}

- (void)tick:(CADisplayLink *)l {
    UIView *home = self.home;
    if (!home) return;
    if (self.container.superview != home) [self ensureAttached];

    double now = l.timestamp;
    double dt = self.lastTS > 0 ? clampd(now - self.lastTS, 0.001, 0.05) : 1.0 / 60.0;
    self.lastTS = now;
    self.t += dt;
    if (self.t >= self.nextVis) { self.visible = [self homeVisible]; self.nextVis = self.t + 0.25; }

    if (!gEnabled) {
        if (self.wasEnabled) { self.container.hidden = YES; [self resetIcons]; self.wasEnabled = NO; }
        return;
    }
    if (!self.wasEnabled) { self.container.hidden = NO; self.wasEnabled = YES; }
    if (!self.visible) return;

    // ----- gravity direction in screen coordinates (x right, y down) -----
    double gxT = 0, gyT = 1, along = 0;
    CMDeviceMotion *dm = (gGyro && self.gyroOK) ? self.mm.deviceMotion : nil;
    if (dm) {
        double gx = dm.gravity.x, gy = -dm.gravity.y;
        double m = hypot(gx, gy);
        if (m > 0.12) { gxT = gx / m; gyT = gy / m; } else { gxT = self.gx; gyT = self.gy; }
        self.gx = gxT; self.gy = gyT;
        double ax = dm.userAcceleration.x, ay = -dm.userAcceleration.y;
        along = ax * gxT + ay * gyT;
    } else {
        double a = 0.12 * sin(self.t * 0.6);     // calm idle sway when there is no gyro
        gxT = sin(a); gyT = cos(a);
    }

    // ----- spring: the surface angle follows gravity with inertia (slosh) -----
    double phiT = atan2(-gxT, gyT);
    double d = phiT - self.phi;
    while (d > M_PI) d -= 2 * M_PI;
    while (d < -M_PI) d += 2 * M_PI;
    self.omega += (55.0 * d - 7.5 * self.omega) * dt;
    self.phi += self.omega * dt;
    while (self.phi > M_PI) self.phi -= 2 * M_PI;
    while (self.phi < -M_PI) self.phi += 2 * M_PI;

    // vertical slosh when the phone is shaken along gravity
    self.offV += (-120.0 * self.offY - 9.0 * self.offV + along * 1500.0) * dt;
    self.offY = clampd(self.offY + self.offV * dt, -80, 80);

    double W = home.bounds.size.width, H = home.bounds.size.height;
    double dx = -sin(self.phi), dy = cos(self.phi);           // unit "down" vector in screen coordinates
    double surfOff = H * (0.5 - gLevel) + self.offY;
    double surfY = kD / 2 + surfOff;
    double amp = 9.0 * gWave * (1.0 + MIN(1.5, fabs(self.omega) * 0.45));

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.container.center = CGPointMake(W / 2, H / 2);
    self.container.transform = CGAffineTransformMakeRotation(self.phi);
    self.deep.frame = CGRectMake(0, surfY + 24, kD, 700);

    CGPathRef p0 = makeWave(surfY - 6, amp * 1.0, self.t, 0.0, 0.8, NO);
    CGPathRef p1 = makeWave(surfY,     amp * 0.85, self.t, 2.1, 1.0, NO);
    CGPathRef p2 = makeWave(surfY + 5, amp * 0.70, self.t, 4.2, 1.25, NO);
    CGPathRef p3 = makeWave(surfY + 5, amp * 0.70, self.t, 4.2, 1.25, YES);
    self.wBack.path = p0; self.wMid.path = p1; self.wFront.path = p2; self.foam.path = p3;
    CGPathRelease(p0); CGPathRelease(p1); CGPathRelease(p2); CGPathRelease(p3);
    [CATransaction commit];

    [self updateIconsSurfOff:surfOff dx:dx dy:dy amp:amp];
}

@end

// ---------- finding the home screen ----------
static OceanEngine *gEngine;
static BOOL gAttached = NO, gReported = NO;

static void walkVC(UIViewController *vc, int d, NSMutableArray *homes) {
    if (!vc || d > 14) return;
    if ([NSStringFromClass(vc.class) rangeOfString:@"HomeScreen"].location != NSNotFound) [homes addObject:vc];
    for (UIViewController *c in vc.childViewControllers) walkVC(c, d + 1, homes);
    UIViewController *p = vc.presentedViewController;
    if (p && p.presentingViewController == vc) walkVC(p, d + 1, homes);
}

static NSArray *allWindows(void) {
    NSMutableArray *a = [NSMutableArray array];
    UIApplication *app = [UIApplication sharedApplication];
    for (UIScene *s in app.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class]) [a addObjectsFromArray:((UIWindowScene *)s).windows];
    if (!a.count && app.windows) [a addObjectsFromArray:app.windows];
    return a;
}

static void report(NSString *why, UIView *host) {
    if (gReported) return;
    gReported = YES;
    lg(@"Ocean 1.0.0 status: %@", why);
    lg(@"gyro available: %d", gEngine.gyroOK);
    if (host) {
        lg(@"home bounds=%@ container frame=%@ subviews=%lu", NSStringFromCGRect(host.bounds),
           NSStringFromCGRect(gEngine.container.frame), (unsigned long)host.subviews.count);
        lg(@"icons found=%lu", (unsigned long)gEngine.icons.allObjects.count);
    }
    lg(@"prefs source: %@", gPrefSrc);
    NSString *out = [LOGS copy];
    writeAll(@"ocean-status.txt", out);
    NSString *mark = [docsDir() stringByAppendingPathComponent:kMarkName];
    if (![NSFileManager.defaultManager fileExistsAtPath:mark]) {
        [@"1" writeToFile:mark atomically:YES encoding:NSUTF8StringEncoding error:nil];
        UIPasteboard.generalPasteboard.string = out;
        if (host) {
            UILabel *l = [UILabel new];
            l.text = @"  Ocean active (status copied to clipboard)  ";
            l.textColor = UIColor.whiteColor;
            l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.75];
            l.font = [UIFont boldSystemFontOfSize:13];
            l.layer.cornerRadius = 10; l.clipsToBounds = YES;
            [l sizeToFit];
            l.frame = CGRectMake((host.bounds.size.width - l.bounds.size.width - 8) / 2, 60, l.bounds.size.width + 8, 30);
            [host addSubview:l];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [l removeFromSuperview]; });
        }
    }
}

static void findHome(int n) {
    if (gAttached) return;
    UIViewController *h = nil;
    for (UIWindow *w in allWindows()) {
        NSMutableArray *a = [NSMutableArray array];
        walkVC(w.rootViewController, 1, a);
        if (a.count) { h = a.firstObject; break; }
    }
    if (h && h.isViewLoaded) {
        gAttached = YES;
        if (!gEngine) gEngine = [OceanEngine new];
        [gEngine attachTo:h.view];
        lg(@"attached to %@", NSStringFromClass(h.class));
        __weak UIView *wh = h.view;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ report(@"water attached", wh); });
        return;
    }
    if (n < 60) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ findHome(n + 1); });
    } else {
        report(@"home screen NOT found after 60s", nil);
    }
}

// ---------- live settings: Darwin notification + light polling ----------
static void onPrefsMaybeChanged(void) {
    if (loadPrefs()) [gEngine prefsChanged];
}

static void pollPrefs(void) {
    onPrefsMaybeChanged();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ pollPrefs(); });
}

__attribute__((constructor)) static void init(void) {
    NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"";
    if (![bid isEqualToString:@"com.apple.springboard"] && ![NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"]) return;

    // crash guard: if a previous launch died within the first seconds, stay disabled
    NSString *lock = [docsDir() stringByAppendingPathComponent:kLockName];
    if ([NSFileManager.defaultManager fileExistsAtPath:lock]) return;
    [@"1" writeToFile:lock atomically:YES encoding:NSUTF8StringEncoding error:nil];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [NSFileManager.defaultManager removeItemAtPath:lock error:nil];
    });

    loadPrefs();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        findHome(0);
        int token = 0;
        notify_register_dispatch(kNotify, &token, dispatch_get_main_queue(), ^(int t) { onPrefsMaybeChanged(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ pollPrefs(); });
    });
}
