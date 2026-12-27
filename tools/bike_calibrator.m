//
// bike_calibrator.m - Native macOS AppKit + CoreBluetooth calibration UI
// for Garmin Speed Sensor 2 (BLE CSC 0x1816 / 0x2A5B).
//
// Lets you pedal at each effort level and capture what Easy / Faster /
// Aggressive / Max feels like (using a smoothed 3-second average RPM),
// fine-tune thresholds on a live scrolling chart, save bike-calibration.cfg,
// and sync bike_rpm_tier1..4 directly into Woof!'s woof.cfg.
//

#import <Cocoa/Cocoa.h>
#import <CoreBluetooth/CoreBluetooth.h>

#include <arpa/inet.h>
#include <math.h>
#include <netinet/in.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#define HISTORY_LEN 120 // 30 seconds at 4 Hz
#define AVG_WINDOW_SEC 3.0
#define DEFAULT_UDP_PORT 47291
#define DEFAULT_WHEEL_MM 2105

typedef struct {
    double time;
    double rpm;
} RpmSample;

static double now_sec(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + (double)tv.tv_usec / 1e6;
}

static NSColor *tierColor(int tier) {
    switch (tier) {
        case 1: return [NSColor colorWithCalibratedRed:0.20 green:0.78 blue:0.45 alpha:1.0]; // Easy - green
        case 2: return [NSColor colorWithCalibratedRed:0.95 green:0.72 blue:0.15 alpha:1.0]; // Faster - amber
        case 3: return [NSColor colorWithCalibratedRed:0.96 green:0.42 blue:0.18 alpha:1.0]; // Aggressive - orange
        case 4: return [NSColor colorWithCalibratedRed:0.92 green:0.22 blue:0.30 alpha:1.0]; // Max - red
        default: return [NSColor colorWithCalibratedRed:0.45 green:0.50 blue:0.58 alpha:1.0]; // Idle - slate
    }
}

static NSString *tierName(int tier) {
    switch (tier) {
        case 1: return @"EASY";
        case 2: return @"FASTER";
        case 3: return @"AGGRESSIVE";
        case 4: return @"MAX";
        default: return @"IDLE";
    }
}

// ============================================================================
// Live RPM Sparkline Chart View
// ============================================================================

@interface RpmChartView : NSView
@property (nonatomic, strong) NSMutableArray<NSNumber *> *history;
@property (nonatomic, assign) double tier1;
@property (nonatomic, assign) double tier2;
@property (nonatomic, assign) double tier3;
@property (nonatomic, assign) double tier4;
@end

@implementation RpmChartView

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _history = [NSMutableArray arrayWithCapacity:HISTORY_LEN];
        for (int i = 0; i < HISTORY_LEN; i++) {
            [_history addObject:@0.0];
        }
        _tier1 = 20.0;
        _tier2 = 60.0;
        _tier3 = 120.0;
        _tier4 = 180.0;
    }
    return self;
}

- (void)pushRpm:(double)rpm {
    [self.history addObject:@(rpm)];
    while (self.history.count > HISTORY_LEN) {
        [self.history removeObjectAtIndex:0];
    }
    [self setNeedsDisplay:YES];
}

- (int)tierForRpm:(double)rpm {
    if (rpm >= self.tier4) return 4;
    if (rpm >= self.tier3) return 3;
    if (rpm >= self.tier2) return 2;
    if (rpm >= self.tier1) return 1;
    return 0;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect b = self.bounds;

    // Dark rounded card background
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:b xRadius:10 yRadius:10];
    [[NSColor colorWithCalibratedRed:0.09 green:0.11 blue:0.15 alpha:1.0] setFill];
    [bg fill];
    [[NSColor colorWithCalibratedRed:0.20 green:0.24 blue:0.32 alpha:1.0] setStroke];
    bg.lineWidth = 1.0;
    [bg stroke];

    [NSGraphicsContext saveGraphicsState];
    [bg addClip];

    double padL = 44.0, padR = 14.0, padT = 16.0, padB = 18.0;
    NSRect plot = NSMakeRect(padL, padB, b.size.width - padL - padR, b.size.height - padT - padB);

    double maxRpm = MAX(self.tier4 * 1.25, 100.0);
    for (NSNumber *n in self.history) {
        if (n.doubleValue * 1.15 > maxRpm) {
            maxRpm = n.doubleValue * 1.15;
        }
    }
    maxRpm = ceil(maxRpm / 20.0) * 20.0;

    // Helper block to map RPM -> Y coordinate
    double (^rpmToY)(double) = ^double(double r) {
        double frac = fmin(fmax(r / maxRpm, 0.0), 1.0);
        return plot.origin.y + frac * plot.size.height;
    };

    // Draw subtle tinted zone bands
    double thresholds[5] = {self.tier1, self.tier2, self.tier3, self.tier4, maxRpm};
    for (int t = 1; t <= 4; t++) {
        double y0 = rpmToY(thresholds[t - 1]);
        double y1 = rpmToY(t == 4 ? maxRpm : thresholds[t]);
        if (y1 > y0) {
            [[tierColor(t) colorWithAlphaComponent:0.07] setFill];
            NSRectFillUsingOperation(NSMakeRect(plot.origin.x, y0, plot.size.width, y1 - y0),
                                     NSCompositingOperationSourceOver);
        }
    }

    // Draw dashed threshold lines + labels
    NSDictionary *labelAttrs = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:10 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:0.72 alpha:1.0]
    };
    CGFloat dash[2] = {4.0, 4.0};
    for (int t = 1; t <= 4; t++) {
        double val = thresholds[t - 1];
        double y = rpmToY(val);
        NSBezierPath *line = [NSBezierPath bezierPath];
        [line setLineDash:dash count:2 phase:0];
        line.lineWidth = 1.0;
        [line moveToPoint:NSMakePoint(plot.origin.x, y)];
        [line lineToPoint:NSMakePoint(NSMaxX(plot), y)];
        [[tierColor(t) colorWithAlphaComponent:0.75] setStroke];
        [line stroke];

        NSString *lbl = [NSString stringWithFormat:@"%d", (int)llround(val)];
        NSDictionary *tAttrs = @{
            NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:10 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName: [tierColor(t) colorWithAlphaComponent:0.95]
        };
        [lbl drawAtPoint:NSMakePoint(8, y - 6) withAttributes:tAttrs];
    }

    // Zero baseline label
    [@"0" drawAtPoint:NSMakePoint(16, plot.origin.y - 6) withAttributes:labelAttrs];
    [@"30s ago" drawAtPoint:NSMakePoint(plot.origin.x, 3) withAttributes:labelAttrs];
    [@"now" drawAtPoint:NSMakePoint(NSMaxX(plot) - 24, 3) withAttributes:labelAttrs];

    // Draw RPM curve + soft fill
    NSUInteger count = self.history.count;
    if (count > 1) {
        NSBezierPath *curve = [NSBezierPath bezierPath];
        NSBezierPath *fill = [NSBezierPath bezierPath];
        double stepX = plot.size.width / (double)(HISTORY_LEN - 1);

        double lastRpm = self.history.lastObject.doubleValue;
        NSColor *activeColor = tierColor([self tierForRpm:lastRpm]);

        for (NSUInteger i = 0; i < count; i++) {
            double x = plot.origin.x + (double)i * stepX;
            double y = rpmToY(self.history[i].doubleValue);
            if (i == 0) {
                [curve moveToPoint:NSMakePoint(x, y)];
                [fill moveToPoint:NSMakePoint(x, plot.origin.y)];
                [fill lineToPoint:NSMakePoint(x, y)];
            } else {
                [curve lineToPoint:NSMakePoint(x, y)];
                [fill lineToPoint:NSMakePoint(x, y)];
            }
        }
        [fill lineToPoint:NSMakePoint(plot.origin.x + (double)(count - 1) * stepX, plot.origin.y)];
        [fill closePath];

        [[activeColor colorWithAlphaComponent:0.18] setFill];
        [fill fill];

        curve.lineWidth = 2.5;
        curve.lineJoinStyle = NSLineJoinStyleRound;
        [activeColor setStroke];
        [curve stroke];

        // Current point dot
        double cx = plot.origin.x + (double)(count - 1) * stepX;
        double cy = rpmToY(lastRpm);
        NSBezierPath *dot = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - 4.5, cy - 4.5, 9, 9)];
        [activeColor setFill];
        [dot fill];
        [[NSColor whiteColor] setStroke];
        dot.lineWidth = 1.5;
        [dot stroke];
    }

    [NSGraphicsContext restoreGraphicsState];
}

@end

// ============================================================================
// Main Application Delegate (Window + CoreBluetooth + UDP + Config I/O)
// ============================================================================

@interface BikeCalibratorApp : NSObject <NSApplicationDelegate, CBCentralManagerDelegate, CBPeripheralDelegate, NSWindowDelegate> {
    struct sockaddr_in _udpAddr;
    int _tierRpm[4];
    NSSlider *_tierSliders[4];
    NSTextField *_tierValueLabels[4];
}
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) CBCentralManager *central;
@property (nonatomic, strong) CBPeripheral *peripheral;
@property (nonatomic, strong) NSTimer *tickTimer;

@property (nonatomic, strong) NSString *calFilePath;
@property (nonatomic, strong) NSString *woofCfgPath;
@property (nonatomic, assign) int udpPort;
@property (nonatomic, assign) int udpFd;
@property (nonatomic, assign) int wheelMm;

// BLE wheel tracking
@property (nonatomic, assign) BOOL hasPrevWheel;
@property (nonatomic, assign) uint32_t prevWheelRevs;
@property (nonatomic, assign) uint16_t prevWheelTime;
@property (nonatomic, assign) double lastRevWallTime;
@property (nonatomic, assign) double liveRpm;
@property (nonatomic, assign) double simRpm;
@property (nonatomic, assign) BOOL useSimulation;
@property (nonatomic, assign) BOOL connected;
@property (nonatomic, strong) NSString *sensorName;
@property (nonatomic, strong) NSMutableArray<NSValue *> *recentSamples;

// UI Controls
@property (nonatomic, strong) NSTextField *connLabel;
@property (nonatomic, strong) NSTextField *rpmBigLabel;
@property (nonatomic, strong) NSTextField *avgLabel;
@property (nonatomic, strong) NSTextField *mphLabel;
@property (nonatomic, strong) NSTextField *zoneBadge;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) RpmChartView *chartView;
@property (nonatomic, strong) NSSlider *simSlider;
@property (nonatomic, strong) NSTextField *simValueLabel;
@property (nonatomic, strong) NSButton *simCheckbox;
@property (nonatomic, strong) NSTextField *wheelField;
@property (nonatomic, strong) id keyMonitor;
@end

@implementation BikeCalibratorApp

- (instancetype)initWithCalPath:(NSString *)calPath {
    self = [super init];
    if (self) {
        _calFilePath = calPath;
        _woofCfgPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/woof/woof.cfg"];
        _udpPort = DEFAULT_UDP_PORT;
        _udpFd = -1;
        _wheelMm = DEFAULT_WHEEL_MM;
        _tierRpm[0] = 20;
        _tierRpm[1] = 60;
        _tierRpm[2] = 120;
        _tierRpm[3] = 180;
        _recentSamples = [NSMutableArray array];
        _sensorName = @"";
        [self loadCalibration];
        [self openUdp];
    }
    return self;
}

- (void)openUdp {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd >= 0) {
        memset(&_udpAddr, 0, sizeof(_udpAddr));
        _udpAddr.sin_family = AF_INET;
        _udpAddr.sin_port = htons((uint16_t)_udpPort);
        inet_pton(AF_INET, "127.0.0.1", &_udpAddr.sin_addr);
        _udpFd = fd;
    }
}

- (void)sendUdpRpm:(double)rpm {
    if (_udpFd < 0) return;
    char buf[64];
    int len = snprintf(buf, sizeof(buf), "RPM %.2f\n", rpm < 0.0 ? 0.0 : rpm);
    if (len > 0) {
        sendto(_udpFd, buf, (size_t)len, 0, (const struct sockaddr *)&_udpAddr, sizeof(_udpAddr));
    }
}

- (void)loadCalibration {
    NSError *err = nil;
    NSString *text = [NSString stringWithContentsOfFile:self.calFilePath encoding:NSUTF8StringEncoding error:&err];
    if (!text) return;

    for (NSString *rawLine in [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (line.length == 0 || [line hasPrefix:@"#"]) continue;
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *key = [[line substringToIndex:eq.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *val = [[line substringFromIndex:eq.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];

        if ([key isEqualToString:@"bike_rpm_tier1"]) _tierRpm[0] = MAX(1, MIN(500, val.intValue));
        else if ([key isEqualToString:@"bike_rpm_tier2"]) _tierRpm[1] = MAX(1, MIN(500, val.intValue));
        else if ([key isEqualToString:@"bike_rpm_tier3"]) _tierRpm[2] = MAX(1, MIN(500, val.intValue));
        else if ([key isEqualToString:@"bike_rpm_tier4"]) _tierRpm[3] = MAX(1, MIN(500, val.intValue));
        else if ([key isEqualToString:@"wheel_mm"]) _wheelMm = MAX(500, MIN(3500, val.intValue));
        else if ([key isEqualToString:@"udp_port"]) {
            int p = val.intValue;
            if (p >= 1024 && p <= 65535) _udpPort = p;
        }
    }
}

- (BOOL)saveCalibrationFile {
    NSMutableString *out = [NSMutableString string];
    [out appendString:@"# Bike Speed Sensor Calibration Profile\n"];
    [out appendString:@"# Saved by bike_calibrator\n"];
    if (self.sensorName.length > 0) {
        [out appendFormat:@"sensor_name = %@\n", self.sensorName];
    }
    [out appendFormat:@"udp_port = %d\n", self.udpPort];
    [out appendFormat:@"wheel_mm = %d\n", self.wheelMm];
    [out appendString:@"\n# Effort / Speed Zone Thresholds (wheel RPM)\n"];
    [out appendFormat:@"bike_rpm_tier1 = %d\n", _tierRpm[0]];
    [out appendFormat:@"bike_rpm_tier2 = %d\n", _tierRpm[1]];
    [out appendFormat:@"bike_rpm_tier3 = %d\n", _tierRpm[2]];
    [out appendFormat:@"bike_rpm_tier4 = %d\n", _tierRpm[3]];

    NSError *err = nil;
    return [out writeToFile:self.calFilePath atomically:YES encoding:NSUTF8StringEncoding error:&err];
}

- (BOOL)syncWoofCfg {
    NSDictionary<NSString *, NSNumber *> *updates = @{
        @"bike_rpm_tier1": @(_tierRpm[0]),
        @"bike_rpm_tier2": @(_tierRpm[1]),
        @"bike_rpm_tier3": @(_tierRpm[2]),
        @"bike_rpm_tier4": @(_tierRpm[3]),
    };

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = [self.woofCfgPath stringByDeletingLastPathComponent];
    if (![fm fileExistsAtPath:dir]) {
        return NO;
    }

    NSError *err = nil;
    NSString *existing = [NSString stringWithContentsOfFile:self.woofCfgPath encoding:NSUTF8StringEncoding error:&err];
    NSMutableArray<NSString *> *lines = existing
        ? [[existing componentsSeparatedByString:@"\n"] mutableCopy]
        : [NSMutableArray array];

    NSMutableSet<NSString *> *found = [NSMutableSet set];
    for (NSUInteger i = 0; i < lines.count; i++) {
        NSString *line = lines[i];
        NSString *trimmed = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        for (NSString *key in updates) {
            if ([trimmed hasPrefix:[key stringByAppendingString:@" "]] ||
                [trimmed hasPrefix:[key stringByAppendingString:@"\t"]] ||
                [trimmed hasPrefix:[key stringByAppendingString:@"="]]) {
                lines[i] = [NSString stringWithFormat:@"%@ %d", key, updates[key].intValue];
                [found addObject:key];
                break;
            }
        }
    }

    NSArray<NSString *> *ordered = @[@"bike_rpm_tier1", @"bike_rpm_tier2", @"bike_rpm_tier3", @"bike_rpm_tier4"];
    for (NSString *key in ordered) {
        if (![found containsObject:key]) {
            if (lines.count > 0 && lines.lastObject.length == 0) {
                [lines insertObject:[NSString stringWithFormat:@"%@ %d", key, updates[key].intValue] atIndex:lines.count - 1];
            } else {
                [lines addObject:[NSString stringWithFormat:@"%@ %d", key, updates[key].intValue]];
            }
        }
    }

    NSString *merged = [lines componentsJoinedByString:@"\n"];
    return [merged writeToFile:self.woofCfgPath atomically:YES encoding:NSUTF8StringEncoding error:&err];
}

- (double)activeRpm {
    return self.useSimulation ? self.simRpm : self.liveRpm;
}

- (double)rollingAverageRpm {
    double now = now_sec();
    double sum = 0.0;
    int count = 0;
    for (NSValue *v in self.recentSamples) {
        RpmSample s;
        [v getValue:&s];
        if ((now - s.time) <= AVG_WINDOW_SEC) {
            sum += s.rpm;
            count++;
        }
    }
    return count > 0 ? (sum / count) : [self activeRpm];
}

- (double)rpmToMph:(double)rpm {
    return (rpm * ((double)self.wheelMm / 1000.0) * 60.0) / 1609.344;
}

- (int)currentTier:(double)rpm {
    if (rpm >= _tierRpm[3]) return 4;
    if (rpm >= _tierRpm[2]) return 3;
    if (rpm >= _tierRpm[1]) return 2;
    if (rpm >= _tierRpm[0]) return 1;
    return 0;
}

- (void)enforceOrderingAroundIndex:(int)changedIdx {
    int val = _tierRpm[changedIdx];
    for (int i = changedIdx - 1; i >= 0; i--) {
        if (_tierRpm[i] >= _tierRpm[i + 1]) {
            _tierRpm[i] = MAX(1, _tierRpm[i + 1] - 1);
        }
    }
    (void)val;
    for (int i = changedIdx + 1; i < 4; i++) {
        if (_tierRpm[i] <= _tierRpm[i - 1]) {
            _tierRpm[i] = MIN(500, _tierRpm[i - 1] + 1);
        }
    }
}

- (void)refreshTierControls {
    for (int i = 0; i < 4; i++) {
        _tierSliders[i].integerValue = _tierRpm[i];
        _tierValueLabels[i].stringValue = [NSString stringWithFormat:@"%3d RPM  (%4.1f mph)",
                                               _tierRpm[i], [self rpmToMph:_tierRpm[i]]];
    }
    self.chartView.tier1 = _tierRpm[0];
    self.chartView.tier2 = _tierRpm[1];
    self.chartView.tier3 = _tierRpm[2];
    self.chartView.tier4 = _tierRpm[3];
    [self.chartView setNeedsDisplay:YES];
}

- (void)setStatus:(NSString *)msg color:(NSColor *)color {
    self.statusLabel.stringValue = msg;
    self.statusLabel.textColor = color;
}

- (void)captureTier:(int)idx {
    if (idx < 0 || idx > 3) return;
    double avg = [self rollingAverageRpm];
    int captured = (int)llround(avg);
    if (captured < 5) {
        [self setStatus:@"Start pedaling first (need at least 5 RPM to capture)."
                  color:[NSColor colorWithCalibratedRed:0.95 green:0.65 blue:0.20 alpha:1.0]];
        return;
    }
    _tierRpm[idx] = MAX(1, MIN(500, captured));
    [self enforceOrderingAroundIndex:idx];
    [self refreshTierControls];
    [self setStatus:[NSString stringWithFormat:@"Captured %@ = %d RPM (3s avg). Press Save to write to Woof!",
                     tierName(idx + 1), _tierRpm[idx]]
              color:tierColor(idx + 1)];
}

// Button / Control Actions
- (void)onCaptureButton:(NSButton *)sender {
    [self captureTier:(int)sender.tag];
}

- (void)onTierSliderChanged:(NSSlider *)sender {
    int idx = (int)sender.tag;
    _tierRpm[idx] = (int)llround(sender.doubleValue);
    [self enforceOrderingAroundIndex:idx];
    [self refreshTierControls];
}

- (void)onSimCheckboxChanged:(NSButton *)sender {
    self.useSimulation = (sender.state == NSControlStateValueOn);
    self.simSlider.enabled = self.useSimulation;
    [self.recentSamples removeAllObjects];
    [self setStatus:self.useSimulation
        ? @"Simulation mode enabled — drag the slider to test effort zones."
        : @"Live BLE sensor mode active."
              color:[NSColor colorWithCalibratedWhite:0.78 alpha:1.0]];
}

- (void)onSimSliderChanged:(NSSlider *)sender {
    self.simRpm = sender.doubleValue;
    self.simValueLabel.stringValue = [NSString stringWithFormat:@"%.0f RPM", self.simRpm];
}

- (void)onWheelChanged:(NSTextField *)sender {
    int val = sender.intValue;
    if (val >= 500 && val <= 3500) {
        self.wheelMm = val;
        [self refreshTierControls];
    }
}

- (void)onResetDefaults:(id)sender {
    (void)sender;
    _tierRpm[0] = 20;
    _tierRpm[1] = 60;
    _tierRpm[2] = 120;
    _tierRpm[3] = 180;
    [self refreshTierControls];
    [self setStatus:@"Reset effort thresholds to defaults (20 / 60 / 120 / 180 RPM)."
              color:[NSColor colorWithCalibratedWhite:0.80 alpha:1.0]];
}

- (void)onSave:(id)sender {
    (void)sender;
    BOOL savedCal = [self saveCalibrationFile];
    BOOL savedWoof = [self syncWoofCfg];
    if (savedCal && savedWoof) {
        [self setStatus:@"Saved bike-calibration.cfg and updated woof.cfg (bike_rpm_tier1..4)!"
                  color:[NSColor colorWithCalibratedRed:0.25 green:0.85 blue:0.50 alpha:1.0]];
    } else if (savedCal) {
        [self setStatus:@"Saved bike-calibration.cfg (woof.cfg not found / not updated)."
                  color:[NSColor colorWithCalibratedRed:0.95 green:0.72 blue:0.15 alpha:1.0]];
    } else {
        [self setStatus:@"Error saving calibration file."
                  color:[NSColor colorWithCalibratedRed:0.95 green:0.30 blue:0.30 alpha:1.0]];
    }
}

- (void)buildUI {
    NSRect frame = NSMakeRect(0, 0, 860, 650);
    NSUInteger style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable;
    self.window = [[NSWindow alloc] initWithContentRect:frame
                                              styleMask:style
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.title = @"Doom Bike Effort Calibrator";
    self.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    self.window.backgroundColor = [NSColor colorWithCalibratedRed:0.06 green:0.07 blue:0.10 alpha:1.0];
    self.window.delegate = self;

    NSView *cv = self.window.contentView;

    // Header
    NSTextField *title = [NSTextField labelWithString:@"Bike Effort & Speed Calibrator"];
    title.frame = NSMakeRect(24, 602, 480, 30);
    title.font = [NSFont systemFontOfSize:22 weight:NSFontWeightBold];
    title.textColor = [NSColor whiteColor];
    [cv addSubview:title];

    self.connLabel = [NSTextField labelWithString:@"Scanning for BLE Speed Sensor 2 (0x1816)..."];
    self.connLabel.frame = NSMakeRect(500, 608, 336, 20);
    self.connLabel.alignment = NSTextAlignmentRight;
    self.connLabel.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    self.connLabel.textColor = [NSColor colorWithCalibratedRed:0.95 green:0.72 blue:0.15 alpha:1.0];
    [cv addSubview:self.connLabel];

    NSTextField *subtitle = [NSTextField labelWithString:@"Pedal at each effort level and press 1 / 2 / 3 / 4 (or click Set) to capture your 3-second average RPM."];
    subtitle.frame = NSMakeRect(24, 580, 800, 18);
    subtitle.font = [NSFont systemFontOfSize:12];
    subtitle.textColor = [NSColor colorWithCalibratedWhite:0.65 alpha:1.0];
    [cv addSubview:subtitle];

    // Live readout card
    NSView *card = [[NSView alloc] initWithFrame:NSMakeRect(24, 486, 812, 82)];
    card.wantsLayer = YES;
    card.layer.backgroundColor = [NSColor colorWithCalibratedRed:0.09 green:0.11 blue:0.15 alpha:1.0].CGColor;
    card.layer.cornerRadius = 10.0;
    card.layer.borderColor = [NSColor colorWithCalibratedRed:0.20 green:0.24 blue:0.32 alpha:1.0].CGColor;
    card.layer.borderWidth = 1.0;
    [cv addSubview:card];

    self.rpmBigLabel = [NSTextField labelWithString:@"0.0"];
    self.rpmBigLabel.frame = NSMakeRect(20, 14, 185, 56);
    self.rpmBigLabel.font = [NSFont monospacedDigitSystemFontOfSize:48 weight:NSFontWeightBold];
    self.rpmBigLabel.textColor = [NSColor whiteColor];
    [card addSubview:self.rpmBigLabel];

    NSTextField *rpmUnit = [NSTextField labelWithString:@"RPM"];
    rpmUnit.frame = NSMakeRect(206, 22, 60, 22);
    rpmUnit.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    rpmUnit.textColor = [NSColor colorWithCalibratedWhite:0.58 alpha:1.0];
    [card addSubview:rpmUnit];

    self.avgLabel = [NSTextField labelWithString:@"3s Avg: 0.0 RPM"];
    self.avgLabel.frame = NSMakeRect(278, 44, 210, 22);
    self.avgLabel.font = [NSFont monospacedDigitSystemFontOfSize:15 weight:NSFontWeightSemibold];
    self.avgLabel.textColor = [NSColor colorWithCalibratedWhite:0.86 alpha:1.0];
    [card addSubview:self.avgLabel];

    self.mphLabel = [NSTextField labelWithString:@"Est Speed: 0.0 mph"];
    self.mphLabel.frame = NSMakeRect(278, 18, 210, 20);
    self.mphLabel.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightRegular];
    self.mphLabel.textColor = [NSColor colorWithCalibratedWhite:0.62 alpha:1.0];
    [card addSubview:self.mphLabel];

    self.zoneBadge = [NSTextField labelWithString:@"IDLE"];
    self.zoneBadge.frame = NSMakeRect(560, 19, 232, 44);
    self.zoneBadge.alignment = NSTextAlignmentCenter;
    self.zoneBadge.font = [NSFont systemFontOfSize:24 weight:NSFontWeightHeavy];
    self.zoneBadge.textColor = [NSColor whiteColor];
    self.zoneBadge.wantsLayer = YES;
    self.zoneBadge.layer.backgroundColor = tierColor(0).CGColor;
    self.zoneBadge.layer.cornerRadius = 8.0;
    [card addSubview:self.zoneBadge];

    // Scrolling chart
    self.chartView = [[RpmChartView alloc] initWithFrame:NSMakeRect(24, 300, 812, 174)];
    [cv addSubview:self.chartView];

    // 4 Tier Rows
    NSArray<NSString *> *titles = @[
        @"1. Easy / Slow",
        @"2. Faster",
        @"3. Aggressive",
        @"4. Max / Sprint"
    ];
    NSArray<NSString *> *descs = @[
        @"Trickle charge up to 75%",
        @"Faster charge up to 75%",
        @"Overcharge to 150% HP / 90% ammo",
        @"Full max: 200% HP / 100% ammo"
    ];

    for (int i = 0; i < 4; i++) {
        CGFloat y = 240 - i * 44;

        NSView *swatch = [[NSView alloc] initWithFrame:NSMakeRect(24, y + 8, 12, 24)];
        swatch.wantsLayer = YES;
        swatch.layer.backgroundColor = tierColor(i + 1).CGColor;
        swatch.layer.cornerRadius = 3.0;
        [cv addSubview:swatch];

        NSTextField *tl = [NSTextField labelWithString:titles[i]];
        tl.frame = NSMakeRect(44, y + 19, 180, 18);
        tl.font = [NSFont systemFontOfSize:13 weight:NSFontWeightBold];
        tl.textColor = [NSColor whiteColor];
        [cv addSubview:tl];

        NSTextField *dl = [NSTextField labelWithString:descs[i]];
        dl.frame = NSMakeRect(44, y + 3, 215, 15);
        dl.font = [NSFont systemFontOfSize:10.5];
        dl.textColor = [NSColor colorWithCalibratedWhite:0.58 alpha:1.0];
        [cv addSubview:dl];

        NSSlider *slider = [NSSlider sliderWithValue:_tierRpm[i]
                                            minValue:1
                                            maxValue:400
                                              target:self
                                              action:@selector(onTierSliderChanged:)];
        slider.frame = NSMakeRect(262, y + 10, 260, 20);
        slider.tag = i;
        slider.continuous = YES;
        [cv addSubview:slider];
        _tierSliders[i] = slider;

        NSTextField *vl = [NSTextField labelWithString:@""];
        vl.frame = NSMakeRect(532, y + 11, 156, 18);
        vl.font = [NSFont monospacedDigitSystemFontOfSize:12.5 weight:NSFontWeightSemibold];
        vl.textColor = tierColor(i + 1);
        [cv addSubview:vl];
        _tierValueLabels[i] = vl;

        NSButton *btn = [NSButton buttonWithTitle:[NSString stringWithFormat:@"Set Current (%d)", i + 1]
                                           target:self
                                           action:@selector(onCaptureButton:)];
        btn.frame = NSMakeRect(694, y + 4, 142, 32);
        btn.bezelStyle = NSBezelStyleRounded;
        btn.tag = i;
        [cv addSubview:btn];
    }

    // Bottom utility bar (simulate + wheel mm)
    NSBox *sep = [[NSBox alloc] initWithFrame:NSMakeRect(24, 94, 812, 1)];
    sep.boxType = NSBoxSeparator;
    [cv addSubview:sep];

    self.simCheckbox = [NSButton checkboxWithTitle:@"Simulate RPM:"
                                            target:self
                                            action:@selector(onSimCheckboxChanged:)];
    self.simCheckbox.frame = NSMakeRect(24, 62, 120, 22);
    [cv addSubview:self.simCheckbox];

    self.simSlider = [NSSlider sliderWithValue:0
                                      minValue:0
                                      maxValue:300
                                        target:self
                                        action:@selector(onSimSliderChanged:)];
    self.simSlider.frame = NSMakeRect(146, 62, 200, 20);
    self.simSlider.enabled = NO;
    self.simSlider.continuous = YES;
    [cv addSubview:self.simSlider];

    self.simValueLabel = [NSTextField labelWithString:@"0 RPM"];
    self.simValueLabel.frame = NSMakeRect(354, 63, 72, 18);
    self.simValueLabel.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
    self.simValueLabel.textColor = [NSColor colorWithCalibratedWhite:0.75 alpha:1.0];
    [cv addSubview:self.simValueLabel];

    NSTextField *wheelLbl = [NSTextField labelWithString:@"Wheel (mm):"];
    wheelLbl.frame = NSMakeRect(438, 63, 82, 18);
    wheelLbl.font = [NSFont systemFontOfSize:12];
    wheelLbl.textColor = [NSColor colorWithCalibratedWhite:0.70 alpha:1.0];
    [cv addSubview:wheelLbl];

    self.wheelField = [NSTextField textFieldWithString:[NSString stringWithFormat:@"%d", self.wheelMm]];
    self.wheelField.frame = NSMakeRect(522, 61, 62, 22);
    self.wheelField.target = self;
    self.wheelField.action = @selector(onWheelChanged:);
    [cv addSubview:self.wheelField];

    NSButton *resetBtn = [NSButton buttonWithTitle:@"Reset Defaults"
                                            target:self
                                            action:@selector(onResetDefaults:)];
    resetBtn.frame = NSMakeRect(598, 56, 114, 32);
    resetBtn.bezelStyle = NSBezelStyleRounded;
    [cv addSubview:resetBtn];

    NSButton *saveBtn = [NSButton buttonWithTitle:@"Save (S)"
                                           target:self
                                           action:@selector(onSave:)];
    saveBtn.frame = NSMakeRect(718, 56, 118, 32);
    saveBtn.bezelStyle = NSBezelStyleRounded;
    saveBtn.keyEquivalent = @"";
    [cv addSubview:saveBtn];

    self.statusLabel = [NSTextField labelWithString:@"Spin your bike wheel to connect. Also streams live RPM to Woof! on UDP 47291."];
    self.statusLabel.frame = NSMakeRect(24, 18, 812, 24);
    self.statusLabel.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    self.statusLabel.textColor = [NSColor colorWithCalibratedWhite:0.70 alpha:1.0];
    [cv addSubview:self.statusLabel];

    [self refreshTierControls];
    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
}

- (void)installKeyShortcuts {
    __weak BikeCalibratorApp *weakSelf = self;
    self.keyMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                                            handler:^NSEvent *(NSEvent *event) {
        BikeCalibratorApp *s = weakSelf;
        if (!s) return event;
        // Ignore shortcuts while editing the wheel mm text field
        if ([s.window.firstResponder isKindOfClass:[NSTextView class]]) {
            return event;
        }
        NSString *ch = event.charactersIgnoringModifiers.lowercaseString;
        if ([ch isEqualToString:@"1"]) { [s captureTier:0]; return nil; }
        if ([ch isEqualToString:@"2"]) { [s captureTier:1]; return nil; }
        if ([ch isEqualToString:@"3"]) { [s captureTier:2]; return nil; }
        if ([ch isEqualToString:@"4"]) { [s captureTier:3]; return nil; }
        if ([ch isEqualToString:@"s"]) { [s onSave:nil]; return nil; }
        if ([ch isEqualToString:@"r"]) { [s onResetDefaults:nil]; return nil; }
        return event;
    }];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    [self buildUI];
    [self installKeyShortcuts];
    [NSApp activateIgnoringOtherApps:YES];

    self.central = [[CBCentralManager alloc] initWithDelegate:self queue:nil];
    self.tickTimer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                                      target:self
                                                    selector:@selector(onTick:)
                                                    userInfo:nil
                                                     repeats:YES];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return YES;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    [self sendUdpRpm:0.0];
    if (self.keyMonitor) {
        [NSEvent removeMonitor:self.keyMonitor];
        self.keyMonitor = nil;
    }
    if (self.peripheral) {
        [self.central cancelPeripheralConnection:self.peripheral];
    }
    if (_udpFd >= 0) {
        close(_udpFd);
        _udpFd = -1;
    }
}

- (void)onTick:(NSTimer *)timer {
    (void)timer;
    double now = now_sec();

    if (!self.useSimulation && self.liveRpm > 0.0 && (now - self.lastRevWallTime) > 2.5) {
        self.liveRpm = 0.0;
    }

    double rpm = [self activeRpm];
    RpmSample sample = {now, rpm};
    [self.recentSamples addObject:[NSValue valueWithBytes:&sample objCType:@encode(RpmSample)]];
    while (self.recentSamples.count > 0) {
        RpmSample first;
        [self.recentSamples.firstObject getValue:&first];
        if ((now - first.time) > (AVG_WINDOW_SEC + 0.5)) {
            [self.recentSamples removeObjectAtIndex:0];
        } else {
            break;
        }
    }

    double avg = [self rollingAverageRpm];
    int tier = [self currentTier:rpm];

    self.rpmBigLabel.stringValue = [NSString stringWithFormat:@"%.1f", rpm];
    self.avgLabel.stringValue = [NSString stringWithFormat:@"3s Avg: %.1f RPM", avg];
    self.mphLabel.stringValue = [NSString stringWithFormat:@"Est Speed: %.1f mph", [self rpmToMph:rpm]];
    self.zoneBadge.stringValue = tierName(tier);
    self.zoneBadge.layer.backgroundColor = tierColor(tier).CGColor;

    [self.chartView pushRpm:rpm];
    [self sendUdpRpm:rpm];
}

// ============================================================================
// CoreBluetooth Delegate
// ============================================================================

- (void)startScanning {
    if (self.central.state != CBManagerStatePoweredOn) return;
    CBUUID *csc = [CBUUID UUIDWithString:@"1816"];
    [self.central scanForPeripheralsWithServices:@[csc]
                                         options:@{CBCentralManagerScanOptionAllowDuplicatesKey: @NO}];
    self.connLabel.stringValue = @"Scanning for BLE Speed Sensor 2 (spin wheel)...";
    self.connLabel.textColor = [NSColor colorWithCalibratedRed:0.95 green:0.72 blue:0.15 alpha:1.0];
}

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    switch (central.state) {
        case CBManagerStatePoweredOn:
            [self startScanning];
            break;
        case CBManagerStateUnauthorized:
            self.connLabel.stringValue = @"Bluetooth permission denied";
            self.connLabel.textColor = [NSColor colorWithCalibratedRed:0.95 green:0.30 blue:0.30 alpha:1.0];
            break;
        case CBManagerStatePoweredOff:
            self.connLabel.stringValue = @"Bluetooth is turned off";
            self.connLabel.textColor = [NSColor colorWithCalibratedRed:0.95 green:0.30 blue:0.30 alpha:1.0];
            break;
        default:
            break;
    }
}

- (void)centralManager:(CBCentralManager *)central
 didDiscoverPeripheral:(CBPeripheral *)peripheral
     advertisementData:(NSDictionary<NSString *, id> *)advertisementData
                  RSSI:(NSNumber *)RSSI {
    (void)RSSI;
    NSString *name = peripheral.name ?: advertisementData[CBAdvertisementDataLocalNameKey] ?: @"CSC Sensor";
    self.sensorName = name;
    [central stopScan];
    self.peripheral = peripheral;
    self.peripheral.delegate = self;
    self.connLabel.stringValue = [NSString stringWithFormat:@"Connecting to %@...", name];
    [central connectPeripheral:peripheral options:nil];
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
    (void)central;
    self.connected = YES;
    self.hasPrevWheel = NO;
    self.liveRpm = 0.0;
    NSString *name = peripheral.name ?: self.sensorName ?: @"CSC Sensor";
    self.sensorName = name;
    self.connLabel.stringValue = [NSString stringWithFormat:@"Connected: %@", name];
    self.connLabel.textColor = [NSColor colorWithCalibratedRed:0.25 green:0.85 blue:0.50 alpha:1.0];
    [peripheral discoverServices:@[[CBUUID UUIDWithString:@"1816"]]];
}

- (void)centralManager:(CBCentralManager *)central
didFailToConnectPeripheral:(CBPeripheral *)peripheral
                 error:(NSError *)error {
    (void)central; (void)peripheral; (void)error;
    self.connected = NO;
    self.peripheral = nil;
    [self startScanning];
}

- (void)centralManager:(CBCentralManager *)central
didDisconnectPeripheral:(CBPeripheral *)peripheral
                 error:(NSError *)error {
    (void)central; (void)peripheral; (void)error;
    self.connected = NO;
    self.hasPrevWheel = NO;
    self.liveRpm = 0.0;
    self.peripheral = nil;
    [self startScanning];
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(NSError *)error {
    if (error) return;
    for (CBService *svc in peripheral.services) {
        if ([svc.UUID.UUIDString isEqualToString:@"1816"]) {
            [peripheral discoverCharacteristics:@[[CBUUID UUIDWithString:@"2A5B"]] forService:svc];
        }
    }
}

- (void)peripheral:(CBPeripheral *)peripheral
didDiscoverCharacteristicsForService:(CBService *)service
             error:(NSError *)error {
    if (error) return;
    for (CBCharacteristic *ch in service.characteristics) {
        if ([ch.UUID.UUIDString isEqualToString:@"2A5B"]) {
            [peripheral setNotifyValue:YES forCharacteristic:ch];
        }
    }
}

- (void)peripheral:(CBPeripheral *)peripheral
didUpdateValueForCharacteristic:(CBCharacteristic *)characteristic
             error:(NSError *)error {
    (void)peripheral;
    if (error || !characteristic.value) return;
    const uint8_t *bytes = (const uint8_t *)characteristic.value.bytes;
    if (characteristic.value.length < 7 || !(bytes[0] & 0x01)) return;

    uint32_t wheelRevs = (uint32_t)bytes[1]
                       | ((uint32_t)bytes[2] << 8)
                       | ((uint32_t)bytes[3] << 16)
                       | ((uint32_t)bytes[4] << 24);
    uint16_t wheelTime = (uint16_t)bytes[5]
                       | ((uint16_t)bytes[6] << 8);

    double now = now_sec();
    if (self.hasPrevWheel) {
        uint32_t dRevs = wheelRevs - self.prevWheelRevs;
        uint16_t dTime = (uint16_t)(wheelTime - self.prevWheelTime);
        if (dRevs > 0 && dTime > 0) {
            double rpm = ((double)dRevs / ((double)dTime / 1024.0)) * 60.0;
            self.liveRpm = (self.liveRpm > 0.0) ? (self.liveRpm * 0.35 + rpm * 0.65) : rpm;
            self.lastRevWallTime = now;
        }
    }
    self.hasPrevWheel = YES;
    self.prevWheelRevs = wheelRevs;
    self.prevWheelTime = wheelTime;
}

@end

int main(int argc, char **argv) {
    NSString *calPath = @"bike-calibration.cfg";
    if (argc > 1 && argv[1][0] != '-') {
        calPath = [NSString stringWithUTF8String:argv[1]];
    }

    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        BikeCalibratorApp *delegate = [[BikeCalibratorApp alloc] initWithCalPath:calPath];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
