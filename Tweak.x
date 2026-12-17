// StandByLite — iOS 17 风格的"待机显示"，给 iOS 16 越狱 iPhone 用。
// 条件：充电中 + 横放 +（可选）锁屏 → 全屏时钟，保持常亮。

#import <UIKit/UIKit.h>
#import <CoreMotion/CoreMotion.h>
#import <AVFoundation/AVFoundation.h>
#import <notify.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "SLShared.h"

#define kLogPath @"/var/mobile/Library/Logs/StandByLite.log"

@interface SBLockScreenManager : NSObject
+ (instancetype)sharedInstance;
- (BOOL)isUILocked;
@end

static void SLLog(NSString *fmt, ...) {
	va_list ap; va_start(ap, fmt);
	NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
	va_end(ap);
	NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], s];
	NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:kLogPath];
	if (!fh) { [line writeToFile:kLogPath atomically:NO encoding:NSUTF8StringEncoding error:nil]; return; }
	[fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile];
}

#pragma mark - 设置

static BOOL gEnabled, gKeepAwake, gShowSeconds, gNightRed;
static BOOL gGestures, gShowHints, gAntiBurnIn, gSiri, gSiriLandscape, gSiriAutoHide;
static CGFloat gSiriScale;
static NSInteger gTrigger; // 触发方式：0 MagSafe 或锁屏横放充电，1 充电 + 横放，2 任何充电，3 MagSafe + 横放，4 横放即显示（无需充电）
static NSInteger gShowDelay, gShowDuration; // 接入电源后几秒显示；屏幕常亮多少分钟（0 = 一直亮）
static NSInteger gFace, gUse24h, gColorMode, gNightStart, gNightEnd;
static CGFloat gClockScale, gStandbyBrightness, gNightBrightness;
static NSInteger gNightOverride = -1; // 双击手动切换夜间模式：-1 跟随时间，0 强制关，1 强制开（退出待机后复位）
static NSString *gMainHex, *gAccentHex, *gBgHex;

// 待机画面上的调节直接写回设置（不发通知，避免来回刷新）
static void SLStorePref(NSString *key, id value) {
	CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, kSLDomain);
	CFPreferencesAppSynchronize(kSLDomain);
}

static void loadPrefs(void) {
	CFPreferencesAppSynchronize(kSLDomain);
	gEnabled = [SLPrefOrDefault(@"enabled") boolValue];
	gKeepAwake = [SLPrefOrDefault(@"keepAwake") boolValue];
	gShowSeconds = [SLPrefOrDefault(@"showSeconds") boolValue];
	gNightRed = [SLPrefOrDefault(@"nightRed") boolValue];
	gFace = MIN(MAX([SLPrefOrDefault(@"face") integerValue], 0), SLFaceCount - 1);
	gUse24h = [SLPrefOrDefault(@"use24h") integerValue];
	gColorMode = [SLPrefOrDefault(@"colorMode") integerValue];
	gNightStart = [SLPrefOrDefault(@"nightStart") integerValue];
	gNightEnd = [SLPrefOrDefault(@"nightEnd") integerValue];
	gMainHex = SLPrefOrDefault(@"mainColor");
	gAccentHex = SLPrefOrDefault(@"accentColor");
	gBgHex = SLPrefOrDefault(@"bgColor");
	gGestures = [SLPrefOrDefault(@"gestures") boolValue];
	gShowHints = [SLPrefOrDefault(@"showHints") boolValue];
	gAntiBurnIn = [SLPrefOrDefault(@"antiBurnIn") boolValue];
	gSiri = [SLPrefOrDefault(@"siri") boolValue];
	gSiriLandscape = [SLPrefOrDefault(@"siriLandscape") boolValue];
	gSiriAutoHide = [SLPrefOrDefault(@"siriAutoHide") boolValue];
	gTrigger = [SLPrefOrDefault(@"trigger") integerValue];
	gShowDelay = MAX([SLPrefOrDefault(@"showDelay") integerValue], 0);
	gShowDuration = MAX([SLPrefOrDefault(@"showDuration") integerValue], 0);
	gSiriScale = MIN(MAX([SLPrefOrDefault(@"siriScale") doubleValue], 0.4), 0.75);
	gClockScale = MIN(MAX([SLPrefOrDefault(@"clockScale") doubleValue], 0.6), 1.3);
	gStandbyBrightness = MIN(MAX([SLPrefOrDefault(@"standbyDim") doubleValue], 0.05), 1);
	gNightBrightness = MIN(MAX([SLPrefOrDefault(@"nightDim") doubleValue], 0.05), 1);
}

static BOOL SLIsNight(void) {
	if (gNightOverride >= 0) return gNightOverride == 1;
	if (!gNightRed) return NO;
	NSInteger h = [[NSCalendar currentCalendar] component:NSCalendarUnitHour fromDate:[NSDate date]];
	return gNightStart > gNightEnd ? (h >= gNightStart || h < gNightEnd) : (h >= gNightStart && h < gNightEnd);
}

#pragma mark - 充电器类型（是否 MagSafe / 无线）

// 通过 IOKit 读充电器信息：适配器详情里的 IsWireless / 描述，以及电池信息里和无线、适配器相关的字段
static NSDictionary *SLAdapterDetails(void) {
	static CFDictionaryRef (*copyDetails)(void);
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
		if (h) copyDetails = (CFDictionaryRef (*)(void))dlsym(h, "IOPSCopyExternalPowerAdapterDetails");
	});
	if (!copyDetails) return nil;
	CFDictionaryRef d = copyDetails();
	return d ? (__bridge_transfer NSDictionary *)d : nil;
}

static NSDictionary *SLBatteryChargerInfo(void) {
	typedef unsigned int io_t;
	static CFMutableDictionaryRef (*matching)(const char *);
	static io_t (*getService)(unsigned int, CFDictionaryRef);
	static int (*copyProps)(io_t, CFMutableDictionaryRef *, CFAllocatorRef, unsigned int);
	static int (*release)(io_t);
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
		if (!h) return;
		matching = dlsym(h, "IOServiceMatching");
		getService = dlsym(h, "IOServiceGetMatchingService");
		copyProps = dlsym(h, "IORegistryEntryCreateCFProperties");
		release = dlsym(h, "IOObjectRelease");
	});
	if (!matching || !getService || !copyProps || !release) return nil;
	io_t svc = getService(0, matching("AppleSmartBattery"));
	if (!svc) return nil;
	CFMutableDictionaryRef props = NULL;
	copyProps(svc, &props, kCFAllocatorDefault, 0);
	release(svc);
	if (!props) return nil;
	NSDictionary *all = (__bridge_transfer NSDictionary *)props;
	NSMutableDictionary *out = [NSMutableDictionary dictionary];
	for (NSString *k in all) {
		NSString *l = k.lowercaseString;
		if ([l containsString:@"wireless"] || [l containsString:@"inductive"] || [l containsString:@"magsafe"] ||
		    [k isEqualToString:@"AdapterDetails"] || [k isEqualToString:@"ExternalConnected"] || [k isEqualToString:@"IsCharging"])
			out[k] = all[k];
	}
	return out;
}

static BOOL SLLooksWireless(id obj) {
	if ([obj isKindOfClass:NSDictionary.class]) {
		NSDictionary *d = obj;
		for (NSString *k in @[@"IsWireless", @"isWireless", @"Wireless"])
			if ([d[k] respondsToSelector:@selector(boolValue)] && [d[k] boolValue]) return YES;
		for (NSString *k in @[@"Description", @"Name", @"Manufacturer"]) {
			NSString *v = [d[k] isKindOfClass:NSString.class] ? [d[k] lowercaseString] : nil;
			if ([v containsString:@"wireless"] || [v containsString:@"magsafe"] || [v containsString:@"qi"] || [v containsString:@"inductive"]) return YES;
		}
	}
	return NO;
}

// 当前是否在用 MagSafe / 无线充电
static BOOL SLIsMagSafeCharging(NSString **diag) {
	NSDictionary *adapter = SLAdapterDetails();
	NSDictionary *batt = SLBatteryChargerInfo();
	BOOL wireless = SLLooksWireless(adapter) || SLLooksWireless(batt[@"AdapterDetails"]);
	for (NSString *k in batt) {
		NSString *l = k.lowercaseString;
		if (([l containsString:@"wireless"] || [l containsString:@"inductive"] || [l containsString:@"magsafe"]) &&
		    [batt[k] isKindOfClass:NSNumber.class] && [batt[k] boolValue] && ![l containsString:@"capable"] && ![l containsString:@"support"]) wireless = YES;
	}
	if (diag) {
		NSString *a = [[adapter description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
		NSString *b = [[batt description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
		*diag = [NSString stringWithFormat:@"适配器=%@ 电池=%@", a.length > 600 ? [a substringToIndex:600] : a, b.length > 900 ? [b substringToIndex:900] : b];
	}
	return wireless;
}

#pragma mark - Siri

static void SLLog(NSString *fmt, ...);

static id SLAssistant(void) {
	Class c = objc_getClass("SBAssistantController");
	return [c respondsToSelector:@selector(sharedInstance)] ? [c performSelector:@selector(sharedInstance)] : nil;
}

static BOOL SLCallBool(id target, NSString *name) {
	SEL sel = NSSelectorFromString(name);
	if (![target respondsToSelector:sel]) return NO;
	return ((BOOL (*)(id, SEL))objc_msgSend)(target, sel);
}

// Siri 界面是否正在显示（"嘿 Siri"、侧边按钮或我们自己唤起的都算）
static BOOL SLSiriVisible(void) {
	Class c = objc_getClass("SBAssistantController");
	if (!c) return NO;
	for (NSString *n in @[@"isVisible", @"isAssistantVisible"])
		if ([c respondsToSelector:NSSelectorFromString(n)] && SLCallBool(c, n)) return YES;
	id a = SLAssistant();
	for (NSString *n in @[@"isVisible", @"isAssistantVisible", @"isPresented"])
		if (SLCallBool(a, n)) return YES;
	return NO;
}

static void SLDumpSiriAPIs(void) {
	Class c = objc_getClass("SBAssistantController");
	if (!c) { SLLog(@"Siri: SBAssistantController 不存在"); return; }
	NSMutableArray *found = [NSMutableArray array];
	for (Class k in @[c, object_getClass(c)]) {
		unsigned n = 0; Method *ms = class_copyMethodList(k, &n);
		for (unsigned i = 0; i < n; i++) {
			NSString *sel = NSStringFromSelector(method_getName(ms[i]));
			NSString *l = sel.lowercaseString;
			if ([l containsString:@"visible"] || [l containsString:@"button"] || [l containsString:@"activat"] || [l containsString:@"present"])
				[found addObject:(k == c ? sel : [@"+" stringByAppendingString:sel])];
		}
		free(ms);
	}
	SLLog(@"Siri 接口: %@", [found componentsJoinedByString:@", "]);
}

#pragma mark - 配色

@interface SLPalette : NSObject
@property (nonatomic, strong) UIColor *main, *sub, *accent, *bg;
@property (nonatomic) BOOL night;
+ (instancetype)current;
@end

static UIColor *rgb(CGFloat r, CGFloat g, CGFloat b) { return [UIColor colorWithRed:r / 255.0 green:g / 255.0 blue:b / 255.0 alpha:1]; }

@implementation SLPalette
+ (instancetype)current {
	SLPalette *p = [SLPalette new];
	p.bg = UIColor.blackColor;
	if (SLIsNight()) {
		p.night = YES;
		p.main = rgb(200, 24, 18); p.accent = rgb(150, 16, 12); p.sub = rgb(120, 14, 10);
		return p;
	}
	switch (gColorMode) {
		case SLColorOrange: p.main = rgb(255, 159, 10); p.accent = rgb(255, 214, 10); break;
		case SLColorBlue:   p.main = rgb(100, 210, 255); p.accent = rgb(10, 132, 255); break;
		case SLColorGreen:  p.main = rgb(48, 209, 88); p.accent = rgb(168, 240, 184); break;
		case SLColorCustom:
			p.main = SLColorFromHex(gMainHex, UIColor.whiteColor);
			p.accent = SLColorFromHex(gAccentHex, rgb(52, 199, 89));
			p.bg = SLColorFromHex(gBgHex, UIColor.blackColor);
			break;
		default: p.main = UIColor.whiteColor; p.accent = rgb(52, 199, 89); break;
	}
	p.sub = [p.main colorWithAlphaComponent:0.6];
	return p;
}
@end

static UIFont *roundedFont(CGFloat size, UIFontWeight w) {
	UIFont *f = [UIFont monospacedDigitSystemFontOfSize:size weight:w];
	UIFontDescriptor *d = [f.fontDescriptor fontDescriptorWithDesign:UIFontDescriptorSystemDesignRounded];
	return d ? [UIFont fontWithDescriptor:d size:size] : f;
}

#pragma mark - 指针时钟

@interface SLAnalogView : UIView
@property (nonatomic, strong) SLPalette *palette;
@end

@implementation SLAnalogView
- (instancetype)initWithFrame:(CGRect)f { if ((self = [super initWithFrame:f])) { self.opaque = NO; self.backgroundColor = UIColor.clearColor; } return self; }
- (void)drawRect:(CGRect)rect {
	CGContextRef ctx = UIGraphicsGetCurrentContext();
	CGFloat side = MIN(self.bounds.size.width, self.bounds.size.height);
	CGPoint c = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
	CGFloat r = side / 2 * 0.96;
	SLPalette *p = self.palette;

	[[p.main colorWithAlphaComponent:0.08] setFill];
	CGContextFillEllipseInRect(ctx, CGRectMake(c.x - r, c.y - r, 2 * r, 2 * r));

	// 刻度
	CGContextSetLineCap(ctx, kCGLineCapRound);
	for (int i = 0; i < 60; i++) {
		BOOL hour = i % 5 == 0;
		CGFloat a = i * M_PI / 30, r1 = r * (hour ? 0.84 : 0.9), r2 = r * 0.94;
		CGContextSetStrokeColorWithColor(ctx, (hour ? p.main : p.sub).CGColor);
		CGContextSetLineWidth(ctx, hour ? r * 0.025 : r * 0.008);
		CGContextMoveToPoint(ctx, c.x + sin(a) * r1, c.y - cos(a) * r1);
		CGContextAddLineToPoint(ctx, c.x + sin(a) * r2, c.y - cos(a) * r2);
		CGContextStrokePath(ctx);
	}
	// 数字 12 3 6 9
	NSDictionary *attrs = @{ NSFontAttributeName: roundedFont(r * 0.16, UIFontWeightBold), NSForegroundColorAttributeName: p.main };
	NSArray *nums = @[@"12", @"3", @"6", @"9"];
	for (int i = 0; i < 4; i++) {
		CGFloat a = i * M_PI_2, rr = r * 0.68;
		CGSize s = [nums[i] sizeWithAttributes:attrs];
		[nums[i] drawAtPoint:CGPointMake(c.x + sin(a) * rr - s.width / 2, c.y - cos(a) * rr - s.height / 2) withAttributes:attrs];
	}

	NSDateComponents *dc = [[NSCalendar currentCalendar] components:NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond fromDate:[NSDate date]];
	CGFloat sec = dc.second, min = dc.minute + sec / 60.0, hr = (dc.hour % 12) + min / 60.0;
	void (^hand)(CGFloat, CGFloat, CGFloat, UIColor *) = ^(CGFloat angle, CGFloat len, CGFloat width, UIColor *col) {
		CGContextSetStrokeColorWithColor(ctx, col.CGColor);
		CGContextSetLineWidth(ctx, width);
		CGContextMoveToPoint(ctx, c.x - sin(angle) * r * 0.08, c.y + cos(angle) * r * 0.08);
		CGContextAddLineToPoint(ctx, c.x + sin(angle) * len, c.y - cos(angle) * len);
		CGContextStrokePath(ctx);
	};
	hand(hr * M_PI / 6, r * 0.5, r * 0.06, p.main);
	hand(min * M_PI / 30, r * 0.78, r * 0.04, p.main);
	if (gShowSeconds) hand(sec * M_PI / 30, r * 0.86, r * 0.015, p.accent);
	[p.accent setFill];
	CGContextFillEllipseInRect(ctx, CGRectMake(c.x - r * 0.045, c.y - r * 0.045, r * 0.09, r * 0.09));
}
@end

#pragma mark - 月历

@interface SLCalendarView : UIView
@property (nonatomic, strong) SLPalette *palette;
@end

@implementation SLCalendarView
- (instancetype)initWithFrame:(CGRect)f { if ((self = [super initWithFrame:f])) { self.opaque = NO; self.backgroundColor = UIColor.clearColor; } return self; }
- (void)drawRect:(CGRect)rect {
	SLPalette *p = self.palette;
	NSCalendar *cal = [NSCalendar currentCalendar];
	NSDate *now = [NSDate date];
	NSInteger today = [cal component:NSCalendarUnitDay fromDate:now];
	NSDateComponents *mc = [cal components:NSCalendarUnitYear | NSCalendarUnitMonth fromDate:now];
	NSDate *first = [cal dateFromComponents:mc];
	NSInteger days = [cal rangeOfUnit:NSCalendarUnitDay inUnit:NSCalendarUnitMonth forDate:now].length;
	NSInteger offset = ([cal component:NSCalendarUnitWeekday fromDate:first] - cal.firstWeekday + 7) % 7;
	NSInteger rows = (offset + days + 6) / 7;

	CGFloat W = self.bounds.size.width, H = self.bounds.size.height;
	CGFloat titleH = H * 0.16, headH = H * 0.11;
	CGFloat cellW = W / 7, cellH = (H - titleH - headH) / rows;
	NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new]; ps.alignment = NSTextAlignmentCenter;

	NSDateFormatter *mf = [NSDateFormatter new]; mf.locale = NSLocale.currentLocale; mf.dateFormat = @"MMMM";
	NSString *title = [[mf stringFromDate:now] uppercaseString];
	[title drawInRect:CGRectMake(cellW * 0.3, 0, W, titleH)
	   withAttributes:@{ NSFontAttributeName: roundedFont(titleH * 0.7, UIFontWeightHeavy), NSForegroundColorAttributeName: p.accent }];

	NSArray *syms = cal.veryShortStandaloneWeekdaySymbols;
	UIFont *hf = roundedFont(headH * 0.6, UIFontWeightBold);
	for (NSInteger i = 0; i < 7; i++) {
		NSString *s = syms[(cal.firstWeekday - 1 + i) % 7];
		[s drawInRect:CGRectMake(i * cellW, titleH, cellW, headH) withAttributes:@{ NSFontAttributeName: hf, NSForegroundColorAttributeName: p.sub, NSParagraphStyleAttributeName: ps }];
	}
	UIFont *df = roundedFont(MIN(cellH, cellW) * 0.5, UIFontWeightSemibold);
	for (NSInteger d = 1; d <= days; d++) {
		NSInteger idx = offset + d - 1, col = idx % 7, row = idx / 7;
		CGRect cell = CGRectMake(col * cellW, titleH + headH + row * cellH, cellW, cellH);
		UIColor *tc = p.main;
		if (d == today) {
			CGFloat s = MIN(cellW, cellH) * 0.86;
			[p.accent setFill];
			[[UIBezierPath bezierPathWithOvalInRect:CGRectMake(CGRectGetMidX(cell) - s / 2, CGRectGetMidY(cell) - s / 2, s, s)] fill];
			tc = p.bg;
		}
		NSString *n = [NSString stringWithFormat:@"%ld", (long)d];
		CGFloat th = df.lineHeight;
		[n drawInRect:CGRectMake(cell.origin.x, CGRectGetMidY(cell) - th / 2, cellW, th)
		   withAttributes:@{ NSFontAttributeName: df, NSForegroundColorAttributeName: tc, NSParagraphStyleAttributeName: ps }];
	}
}
@end

#pragma mark - 电量环

@interface SLRingView : UIView
@property (nonatomic, strong) SLPalette *palette;
@end

@implementation SLRingView
- (instancetype)initWithFrame:(CGRect)f { if ((self = [super initWithFrame:f])) { self.opaque = NO; self.backgroundColor = UIColor.clearColor; } return self; }
- (void)drawRect:(CGRect)rect {
	SLPalette *p = self.palette;
	UIDevice *dev = UIDevice.currentDevice;
	CGFloat level = MAX(dev.batteryLevel, 0);
	CGFloat side = MIN(self.bounds.size.width, self.bounds.size.height);
	CGPoint c = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
	CGFloat lw = side * 0.09, r = side / 2 - lw / 2;

	UIBezierPath *track = [UIBezierPath bezierPathWithArcCenter:c radius:r startAngle:0 endAngle:2 * M_PI clockwise:YES];
	track.lineWidth = lw; [[p.main colorWithAlphaComponent:0.15] setStroke]; [track stroke];

	UIColor *fill = p.night ? p.accent : (level < 0.2 ? rgb(255, 69, 58) : p.accent);
	UIBezierPath *arc = [UIBezierPath bezierPathWithArcCenter:c radius:r startAngle:-M_PI_2 endAngle:-M_PI_2 + 2 * M_PI * level clockwise:YES];
	arc.lineWidth = lw; arc.lineCapStyle = kCGLineCapRound; [fill setStroke]; [arc stroke];

	NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new]; ps.alignment = NSTextAlignmentCenter;
	UIFont *f = roundedFont(side * 0.24, UIFontWeightHeavy);
	NSString *pct = [NSString stringWithFormat:@"%d%%", (int)lroundf(level * 100)];
	[pct drawInRect:CGRectMake(0, c.y - f.lineHeight * 0.62, self.bounds.size.width, f.lineHeight)
	 withAttributes:@{ NSFontAttributeName: f, NSForegroundColorAttributeName: p.main, NSParagraphStyleAttributeName: ps }];
	UIFont *f2 = roundedFont(side * 0.1, UIFontWeightBold);
	NSString *st = dev.batteryState == UIDeviceBatteryStateFull ? @"已充满" : @"⚡︎ 充电中";
	[st drawInRect:CGRectMake(0, c.y + f.lineHeight * 0.42, self.bounds.size.width, f2.lineHeight)
	withAttributes:@{ NSFontAttributeName: f2, NSForegroundColorAttributeName: fill, NSParagraphStyleAttributeName: ps }];
}
@end

#pragma mark - 待机画面

@interface SLStandByView : UIView
@property (nonatomic, strong) UILabel *timeLabel, *dateLabel, *batteryLabel;
@property (nonatomic, strong) SLAnalogView *analog;
@property (nonatomic, strong) SLCalendarView *calendar;
@property (nonatomic, strong) SLRingView *ring;
@property (nonatomic, strong) SLPalette *palette;
@property (nonatomic) NSInteger face;
@end

@implementation SLStandByView
- (instancetype)initWithFrame:(CGRect)f {
	if ((self = [super initWithFrame:f])) {
		self.backgroundColor = UIColor.blackColor;
		_analog = [SLAnalogView new]; _calendar = [SLCalendarView new]; _ring = [SLRingView new];
		for (UIView *v in @[_analog, _calendar, _ring]) [self addSubview:v];
		_timeLabel = [UILabel new]; _dateLabel = [UILabel new]; _batteryLabel = [UILabel new];
		for (UILabel *l in @[_timeLabel, _dateLabel, _batteryLabel]) {
			l.adjustsFontSizeToFitWidth = YES; l.minimumScaleFactor = 0.25; l.numberOfLines = 1;
			l.baselineAdjustment = UIBaselineAdjustmentAlignCenters;
			[self addSubview:l];
		}
		_dateLabel.numberOfLines = 2;
	}
	return self;
}

- (void)layoutSubviews {
	[super layoutSubviews];
	CGFloat W = self.bounds.size.width, H = self.bounds.size.height, pad = H * 0.08;
	UILabel *t = self.timeLabel, *d = self.dateLabel, *b = self.batteryLabel;
	for (UIView *v in @[t, self.analog, self.ring]) v.transform = CGAffineTransformIdentity;
	self.analog.hidden = self.face != SLFaceAnalog;
	self.calendar.hidden = self.face != SLFaceCalendar;
	self.ring.hidden = self.face != SLFaceBattery;
	t.hidden = self.face == SLFaceAnalog;
	d.hidden = self.face == SLFaceBigClock;
	b.hidden = self.face == SLFaceBattery || self.face == SLFaceMinimal || self.face == SLFaceCalendar;
	t.textAlignment = NSTextAlignmentCenter; d.textAlignment = NSTextAlignmentLeft; b.textAlignment = NSTextAlignmentLeft;

	// 右侧"日期 + 电量"信息栏，几种样式共用
	void (^rightInfo)(CGFloat) = ^(CGFloat x) {
		d.font = roundedFont(H * 0.11, UIFontWeightBold);
		d.frame = CGRectMake(x, H * 0.22, W - x - pad, H * 0.38);
		b.font = roundedFont(H * 0.08, UIFontWeightSemibold);
		b.frame = CGRectMake(x, H * 0.62, W - x - pad, H * 0.14);
	};

	switch (self.face) {
		case SLFaceBigClock:
			t.font = roundedFont(H * 0.62, UIFontWeightHeavy);
			t.frame = CGRectMake(pad, 0, W - 2 * pad, H * 0.85);
			b.font = roundedFont(H * 0.07, UIFontWeightSemibold);
			b.textAlignment = NSTextAlignmentCenter;
			b.frame = CGRectMake(pad, H * 0.8, W - 2 * pad, H * 0.12);
			break;
		case SLFaceAnalog: {
			CGFloat side = H * 0.86;
			self.analog.frame = CGRectMake(W * 0.27 - side / 2, (H - side) / 2, side, side);
			rightInfo(W * 0.58);
			break;
		}
		case SLFaceCalendar:
			t.font = roundedFont(H * 0.34, UIFontWeightHeavy);
			t.frame = CGRectMake(pad * 0.5, H * 0.12, W * 0.5 - pad, H * 0.56);
			d.font = roundedFont(H * 0.07, UIFontWeightSemibold);
			d.numberOfLines = 1; d.textAlignment = NSTextAlignmentCenter;
			d.frame = CGRectMake(pad * 0.5, H * 0.68, W * 0.5 - pad, H * 0.12);
			self.calendar.frame = CGRectMake(W * 0.52, H * 0.1, W * 0.44, H * 0.8);
			break;
		case SLFaceMinimal:
			t.font = roundedFont(H * 0.5, UIFontWeightUltraLight);
			t.frame = CGRectMake(pad, H * 0.05, W - 2 * pad, H * 0.66);
			d.font = roundedFont(H * 0.075, UIFontWeightRegular);
			d.numberOfLines = 1; d.textAlignment = NSTextAlignmentCenter;
			d.frame = CGRectMake(pad, H * 0.72, W - 2 * pad, H * 0.12);
			break;
		case SLFaceBattery: {
			CGFloat side = H * 0.72;
			self.ring.frame = CGRectMake(W * 0.25 - side / 2, (H - side) / 2, side, side);
			t.font = roundedFont(H * 0.3, UIFontWeightHeavy);
			t.textAlignment = NSTextAlignmentLeft;
			t.frame = CGRectMake(W * 0.52, H * 0.18, W * 0.44, H * 0.4);
			d.font = roundedFont(H * 0.075, UIFontWeightSemibold);
			d.numberOfLines = 1;
			d.frame = CGRectMake(W * 0.52, H * 0.6, W * 0.44, H * 0.12);
			break;
		}
		default: // SLFaceClockDate
			t.font = roundedFont(H * 0.42, UIFontWeightHeavy);
			t.frame = CGRectMake(pad, 0, W * 0.58 - pad, H);
			rightInfo(W * 0.58 + pad * 0.5);
			break;
	}
	if (self.face == SLFaceClockDate || self.face == SLFaceAnalog) d.numberOfLines = 2;
	// 捏合缩放：只缩放时间本身（数字时钟 / 指针表盘 / 电量环）
	CGAffineTransform sc = CGAffineTransformMakeScale(gClockScale, gClockScale);
	for (UIView *v in @[t, self.analog, self.ring]) v.transform = sc;
}

- (void)refresh {
	self.palette = [SLPalette current];
	SLPalette *p = self.palette;
	self.backgroundColor = p.bg;
	self.superview.backgroundColor = p.bg;
	self.window.backgroundColor = p.bg;

	NSDate *now = [NSDate date];
	NSLocale *loc = NSLocale.currentLocale;
	BOOL is12h = gUse24h == 0 ? YES : gUse24h == 1 ? NO
		: [[NSDateFormatter dateFormatFromTemplate:@"j" options:0 locale:loc] containsString:@"a"];
	NSDateFormatter *tf = [NSDateFormatter new]; tf.locale = loc;
	NSString *fmt = is12h ? @"h:mm" : @"HH:mm";
	tf.dateFormat = gShowSeconds && self.face != SLFaceBigClock ? [fmt stringByAppendingString:@":ss"] : fmt;
	self.timeLabel.text = [tf stringFromDate:now];

	NSDateFormatter *df = [NSDateFormatter new]; df.locale = loc;
	df.dateFormat = [NSDateFormatter dateFormatFromTemplate:@"MMMMd" options:0 locale:loc];
	NSDateFormatter *wf = [NSDateFormatter new]; wf.locale = loc; wf.dateFormat = @"EEEE";
	BOOL twoLines = self.face == SLFaceClockDate || self.face == SLFaceAnalog;
	self.dateLabel.text = [NSString stringWithFormat:twoLines ? @"%@\n%@" : @"%@  %@", [wf stringFromDate:now], [df stringFromDate:now]];

	UIDevice *dev = UIDevice.currentDevice;
	int pct = (int)lroundf(MAX(dev.batteryLevel, 0) * 100);
	self.batteryLabel.text = dev.batteryState == UIDeviceBatteryStateFull ? @"⚡︎ 已充满" : [NSString stringWithFormat:@"⚡︎ %d%%", pct];

	self.timeLabel.textColor = p.main;
	self.dateLabel.textColor = self.face == SLFaceMinimal ? p.sub : p.main;
	self.batteryLabel.textColor = p.accent;
	for (id v in @[self.analog, self.calendar, self.ring]) { [v setPalette:p]; [v setNeedsDisplay]; }
}
@end

#pragma mark - 控制栏

@interface SLControlBar : UIView
@property (nonatomic, strong) UIButton *nightBtn, *secBtn, *hourBtn;
@property (nonatomic, strong) UISlider *slider;
@end

@implementation SLControlBar
- (UIButton *)button:(NSString *)symbol title:(NSString *)title {
	UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
	[b setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
	[b setTitle:[@" " stringByAppendingString:title] forState:UIControlStateNormal];
	b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
	b.layer.cornerRadius = 18;
	b.contentEdgeInsets = UIEdgeInsetsMake(0, 12, 0, 12);
	[self addSubview:b];
	return b;
}
- (instancetype)initWithFrame:(CGRect)f {
	if ((self = [super initWithFrame:f])) {
		self.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.92];
		self.layer.cornerRadius = 26;
		_nightBtn = [self button:@"moon.fill" title:@"夜间"];
		_secBtn = [self button:@"timer" title:@"秒"];
		_hourBtn = [self button:@"clock" title:@"24 小时"];
		_slider = [UISlider new];
		_slider.minimumValue = 0.05; _slider.maximumValue = 1;
		_slider.minimumValueImage = [UIImage systemImageNamed:@"sun.min"];
		_slider.maximumValueImage = [UIImage systemImageNamed:@"sun.max.fill"];
		[self addSubview:_slider];
	}
	return self;
}
- (void)layoutSubviews {
	[super layoutSubviews];
	CGFloat h = 36, y = (self.bounds.size.height - h) / 2, x = 12;
	for (UIButton *b in @[self.nightBtn, self.secBtn, self.hourBtn]) {
		if (b.hidden) continue;
		CGFloat w = [b sizeThatFits:CGSizeMake(200, h)].width + 4;
		b.frame = CGRectMake(x, y, w, h);
		x += w + 8;
	}
	self.slider.frame = CGRectMake(x + 8, y, self.bounds.size.width - x - 28, h);
}
- (void)updateWithTint:(UIColor *)tint night:(BOOL)night dim:(CGFloat)dim {
	self.tintColor = tint;
	void (^style)(UIButton *, BOOL) = ^(UIButton *b, BOOL on) {
		b.backgroundColor = on ? [tint colorWithAlphaComponent:0.25] : [UIColor colorWithWhite:1 alpha:0.08];
	};
	style(self.nightBtn, night);
	style(self.secBtn, gShowSeconds);
	BOOL is24 = gUse24h == 1 || (gUse24h == 2 && ![[NSDateFormatter dateFormatFromTemplate:@"j" options:0 locale:NSLocale.currentLocale] containsString:@"a"]);
	[self.hourBtn setTitle:is24 ? @" 24 小时" : @" 12 小时" forState:UIControlStateNormal];
	style(self.hourBtn, NO);
	self.slider.value = dim;
	[self setNeedsLayout];
}
@end

#pragma mark - 控制器

@interface SLController : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) SLStandByView *standby;
@property (nonatomic, strong) SLControlBar *bar;
@property (nonatomic, strong) UILabel *toast;
@property (nonatomic, strong) CMMotionManager *motion;
@property (nonatomic) UIDeviceOrientation orientation; // 最近一次确定的物理朝向
@property (nonatomic) BOOL snoozed, showing, started, lastNight, panBrightness, siriActive, loggedWindows;
// Siri 横屏：被旋转的 Siri 视图及其原始几何信息，Siri 收起后还原
@property (nonatomic, weak) UIView *siriView;
@property (nonatomic) CGAffineTransform siriOrigTransform;
@property (nonatomic) CGRect siriOrigBounds;
@property (nonatomic) CGPoint siriOrigCenter;
// 自动隐去：Siri 是否开过口、最近一次有声音的时间、是否已淡出
@property (nonatomic) BOOL siriSpoke, siriFaded, loggedDismissAPIs;
@property (nonatomic) CFAbsoluteTime siriLastSound;
@property (nonatomic, weak) UIWindow *siriWin;
@property (nonatomic, strong) NSTimer *siriTimer;
@property (nonatomic) NSInteger tick, toastSeq, barSeq;
@property (nonatomic) BOOL wasCharging, awakeExpired;
@property (nonatomic) UIDeviceOrientation lastLandscape;
@property (nonatomic) BOOL onMagSafe; // 本次充电是否为 MagSafe / 无线
@property (nonatomic, copy) NSString *lastAccel; // 最近一次加速度读数（诊断用）
@property (nonatomic) CFAbsoluteTime lastAccelTime;
@property (nonatomic) double gx, gy, gz; // 上一次重力读数，用来判断手机是否放稳
@property (nonatomic) CFAbsoluteTime lastMoveTime, condSince; // 最近一次晃动的时间；触发条件开始成立的时间（0 = 不成立）
@property (nonatomic) CFAbsoluteTime chargeSince, awakeSince; // 开始充电的时间；最近一次亮屏 / 操作的时间
@property (nonatomic) CGFloat dim, panStartBrightness, pinchStartScale; // dim：待机画面自身亮度 0.05–1
@property (nonatomic, strong) UIView *dimView;
@property (nonatomic) CGPoint burnOffset;
@end

@implementation SLController
+ (instancetype)shared { static SLController *c; static dispatch_once_t o; dispatch_once(&o, ^{ c = [SLController new]; }); return c; }

- (void)start {
	self.started = YES;
	UIDevice.currentDevice.batteryMonitoringEnabled = YES;
	self.orientation = UIDeviceOrientationPortrait;
	self.motion = [CMMotionManager new];
	self.motion.accelerometerUpdateInterval = 0.2;
	[NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(evaluate) userInfo:nil repeats:YES];
	[UIDevice.currentDevice beginGeneratingDeviceOrientationNotifications];
	[NSNotificationCenter.defaultCenter addObserver:self selector:@selector(deviceOrientationChanged) name:UIDeviceOrientationDidChangeNotification object:nil];
	// 屏幕重新亮起时，常亮计时从头开始
	int token = 0;
	notify_register_dispatch("com.apple.springboard.hasBlankedScreen", &token, dispatch_get_main_queue(), ^(int t) {
		uint64_t blanked = 0; notify_get_state(t, &blanked);
		if (blanked) return;
		[self restartMotion];
		if (self.showing) { SLLog(@"屏幕亮起，重新计时"); [self keepAwake]; }
		else [self evaluate];
	});
	// 插上 / 拔掉电源（包括 MagSafe）时马上判断，不用等下一秒
	[NSNotificationCenter.defaultCenter addObserverForName:UIDeviceBatteryStateDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
		[self evaluate];
		// 记录诊断：0.5 秒后（加速度计已启动）的朝向和最近一次读数
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			SLLog(@"电源状态变化: %ld，锁屏=%d，朝向=%ld，加速度 %@（%.1f 秒前），显示=%d",
				(long)UIDevice.currentDevice.batteryState, [self isLocked], (long)self.orientation,
				self.lastAccel ?: @"无", self.lastAccelTime ? CFAbsoluteTimeGetCurrent() - self.lastAccelTime : -1, self.showing);
			[self evaluate];
		});
	}];
	SLLog(@"started v0.9.0");
	SLDumpSiriAPIs();
}

- (BOOL)isCharging {
	UIDeviceBatteryState s = UIDevice.currentDevice.batteryState;
	return s == UIDeviceBatteryStateCharging || s == UIDeviceBatteryStateFull;
}

// 用加速度计判断物理朝向，不受"竖排方向锁定"影响；只在充电时开启以省电。
// 根据一次重力读数更新朝向；平放（几乎水平）时保持原判断
- (void)applyGravityX:(double)x y:(double)y z:(double)z {
	self.lastAccel = [NSString stringWithFormat:@"x=%.2f y=%.2f z=%.2f", x, y, z];
	CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
	// 和原版一样要求手机放稳：重力方向变化超过约 0.08g 就算在动
	double d = fabs(x - self.gx) + fabs(y - self.gy) + fabs(z - self.gz);
	if (!self.lastAccelTime || d > 0.08) self.lastMoveTime = t;
	self.gx = x; self.gy = y; self.gz = z;
	self.lastAccelTime = t;
	if (fabs(z) > 0.92) return;
	// 放宽判断：MagSafe 支架会让手机后仰，只比较横向和纵向哪个分量更大
	UIDeviceOrientation old = self.orientation;
	if (fabs(x) > fabs(y) * 1.3 && fabs(x) > 0.3) self.orientation = x < 0 ? UIDeviceOrientationLandscapeLeft : UIDeviceOrientationLandscapeRight;
	else if (fabs(y) > fabs(x) * 1.3 && fabs(y) > 0.3) self.orientation = y < 0 ? UIDeviceOrientationPortrait : UIDeviceOrientationPortraitUpsideDown;
	if (self.orientation != old) [self evaluate]; // 横过来 / 竖起来时马上判断
}

// 加速度计只在充电时开着以省电。拔电时不再把朝向重置成竖放：
// 锁屏熄屏时系统可能暂停推送加速度数据，保留最后的判断，再吸上 MagSafe 时姿势没变就能立刻显示。
- (void)updateMotionWanted:(BOOL)wanted {
	if (wanted && !self.motion.accelerometerActive && self.motion.accelerometerAvailable) {
		[self.motion startAccelerometerUpdatesToQueue:NSOperationQueue.mainQueue withHandler:^(CMAccelerometerData *d, NSError *e) {
			if (d) [self applyGravityX:d.acceleration.x y:d.acceleration.y z:d.acceleration.z];
		}];
	} else if (!wanted && self.motion.accelerometerActive) {
		[self.motion stopAccelerometerUpdates];
	}
}

// 亮屏时重启加速度计，确保拿到新数据
- (void)restartMotion {
	if (!self.motion.accelerometerActive) return;
	[self.motion stopAccelerometerUpdates];
	[self updateMotionWanted:YES];
}

// 第二个朝向来源：系统的设备方向通知（加速度计没数据时也能判断）
- (void)deviceOrientationChanged {
	UIDeviceOrientation o = UIDevice.currentDevice.orientation;
	if (!UIDeviceOrientationIsValidInterfaceOrientation(o)) return; // 平放 / 未知：保持原判断
	if (o != self.orientation) { self.orientation = o; SLLog(@"系统方向通知: %ld", (long)o); [self evaluate]; }
}

// 判断充电器类型；MagSafe 握手需要一点时间，前 6 秒内每秒再确认一次
- (void)checkCharger {
	self.onMagSafe = NO;
	for (int i = 0; i <= 6; i++) {
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			if (![self isCharging]) return;
			NSString *diag = nil;
			BOOL mag = SLIsMagSafeCharging(&diag);
			if (mag != self.onMagSafe || i == 0 || i == 6) SLLog(@"充电器检测(%d 秒): MagSafe=%d %@", i, mag, diag);
			if (mag != self.onMagSafe) { self.onMagSafe = mag; [self evaluate]; }
		});
	}
}

- (BOOL)isLocked {
	Class c = objc_getClass("SBLockScreenManager");
	SBLockScreenManager *m = [c respondsToSelector:@selector(sharedInstance)] ? [c sharedInstance] : nil;
	return [m respondsToSelector:@selector(isUILocked)] ? [m isUILocked] : YES;
}

// 解锁状态下是否有 App 在前台（在主屏幕时为 NO）
- (BOOL)appInForeground {
	UIApplication *app = UIApplication.sharedApplication;
	SEL s = NSSelectorFromString(@"_accessibilityFrontMostApplication");
	return [app respondsToSelector:s] && [app performSelector:s] != nil;
}

- (void)evaluate {
	if (!self.started) return;
	BOOL charging = [self isCharging];
	BOOL noCharge = gTrigger == 4; // 横放即显示：不需要充电
	[self updateMotionWanted:(gEnabled && (charging || noCharge))];
	BOOL landscape = UIDeviceOrientationIsLandscape(self.orientation);
	// 长按暂时关闭后，拔掉电源再接上才会恢复（横放即显示：竖起来再横过去就恢复）
	if (noCharge ? !landscape : !charging) self.snoozed = NO;
	CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
	if (charging && !self.wasCharging) {
		self.chargeSince = now;
		self.lastMoveTime = now; // 刚插上 / 吸上时手机多半在动，从这一刻起算放稳时间
		[self checkCharger];
	}
	self.wasCharging = charging;
	BOOL trigger;
	switch (gTrigger) {
		case 1: trigger = charging && landscape; break;                                  // 充电 + 横放
		case 2: trigger = charging; break;                                               // 任何充电
		case 3: trigger = charging && self.onMagSafe && landscape; break;                // MagSafe + 横放
		case 4: trigger = landscape && ([self isLocked] || ![self appInForeground]); break; // 横放即显示（App 里横屏不弹）
		default: trigger = charging && (self.onMagSafe || (landscape && [self isLocked])); // MagSafe / 锁屏横放
	}
	// 显示时机参考原版：条件成立并且手机放稳不动满 N 秒后才出现；已经显示时不受晃动影响
	BOOL cond = gEnabled && !self.snoozed && trigger;
	if (!cond) self.condSince = 0;
	else if (!self.condSince) self.condSince = now;
	BOOL want;
	if (self.showing) want = cond;
	else {
		CFAbsoluteTime readyAt = MAX(self.condSince, self.lastMoveTime) + gShowDelay;
		want = cond && now >= readyAt;
		// 计时器每秒判断一次；还差不到一秒时补一次准时判断
		if (cond && !want && readyAt - now < 1.0)
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((readyAt - now + 0.02) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self evaluate]; });
	}

	if (want && !self.showing) [self show];
	else if (!want && self.showing) [self hide];

	if (self.showing) {
		BOOL night = SLIsNight();
		if (night != self.lastNight) { self.lastNight = night; [self applyAutoBrightness]; }
		if (gAntiBurnIn && self.tick % 60 == 59) {
			self.burnOffset = CGPointMake((CGFloat)arc4random_uniform(11) - 5, (CGFloat)arc4random_uniform(11) - 5);
		} else if (!gAntiBurnIn) self.burnOffset = CGPointZero;
		[self applyOrientation];
		[self.standby refresh];
		// 常亮时长：到时间后不再重置自动锁定计时，屏幕按系统设置熄灭（待机画面不退出）
		BOOL expired = gShowDuration > 0 && now - self.awakeSince > gShowDuration * 60;
		if (expired && !self.awakeExpired) SLLog(@"到达常亮时长 %ld 分钟，允许息屏", (long)gShowDuration);
		self.awakeExpired = expired;
		if (gKeepAwake && !expired && (self.tick % 5 == 0)) [self resetIdleTimer];
		self.tick++;
	}
}

- (void)prefsChanged {
	if (self.standby) { self.standby.face = gFace; [self.standby setNeedsLayout]; }
	if (self.showing) [self applyAutoBrightness];
	[self evaluate];
}

#pragma mark 亮度（只作用于待机画面，不改手机亮度）

- (void)setBrightness:(CGFloat)b {
	self.dim = MIN(MAX(b, 0.05), 1);
	self.dimView.alpha = 1 - self.dim;
}

// 进入待机 / 进出夜间时段时，切换到对应的画面亮度
- (void)applyAutoBrightness {
	[self setBrightness:SLIsNight() ? gNightBrightness : gStandbyBrightness];
}

// 记住手动调的亮度：夜间时段记到"夜间亮度"，否则记到"待机亮度"
- (void)rememberBrightness {
	CGFloat b = self.dim;
	if (SLIsNight()) { gNightBrightness = b; SLStorePref(@"nightDim", @(b)); }
	else { gStandbyBrightness = b; SLStorePref(@"standbyDim", @(b)); }
}

#pragma mark 窗口

- (void)buildWindow {
	if (self.window) return;
	UIWindowScene *scene = nil;
	for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
		if ([s isKindOfClass:UIWindowScene.class]) { scene = (UIWindowScene *)s; break; }
	CGRect screen = UIScreen.mainScreen.bounds;
	self.window = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [[UIWindow alloc] initWithFrame:screen];
	self.window.frame = screen;
	self.window.windowLevel = UIWindowLevelAlert + 50;
	self.window.backgroundColor = UIColor.blackColor;
	UIViewController *vc = [UIViewController new];
	vc.view.backgroundColor = UIColor.blackColor;
	self.window.rootViewController = vc;

	self.standby = [[SLStandByView alloc] initWithFrame:CGRectMake(0, 0, screen.size.height, screen.size.width)];
	self.standby.face = gFace;
	[vc.view addSubview:self.standby];

	self.dimView = [UIView new];
	self.dimView.backgroundColor = UIColor.blackColor;
	self.dimView.userInteractionEnabled = NO;
	self.dimView.alpha = 0;
	[self.standby addSubview:self.dimView];

	self.toast = [UILabel new];
	self.toast.textAlignment = NSTextAlignmentCenter;
	self.toast.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
	self.toast.textColor = UIColor.whiteColor;
	self.toast.backgroundColor = [UIColor colorWithWhite:0.15 alpha:0.9];
	self.toast.layer.cornerRadius = 20; self.toast.clipsToBounds = YES;
	self.toast.numberOfLines = 0;
	self.toast.alpha = 0;
	[self.standby addSubview:self.toast];

	self.bar = [SLControlBar new];
	self.bar.alpha = 0; self.bar.hidden = YES;
	[self.bar.nightBtn addTarget:self action:@selector(toggleNight) forControlEvents:UIControlEventTouchUpInside];
	[self.bar.secBtn addTarget:self action:@selector(toggleSeconds) forControlEvents:UIControlEventTouchUpInside];
	[self.bar.hourBtn addTarget:self action:@selector(toggle24h) forControlEvents:UIControlEventTouchUpInside];
	[self.bar.slider addTarget:self action:@selector(sliderMoved:) forControlEvents:UIControlEventValueChanged];
	[self.bar.slider addTarget:self action:@selector(sliderDone) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside];
	[self.standby addSubview:self.bar];

	UITapGestureRecognizer *dbl = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleNight)];
	dbl.numberOfTapsRequired = 2;
	UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleBar)];
	[tap requireGestureRecognizerToFail:dbl];
	UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(panned:)];
	pan.maximumNumberOfTouches = 1;
	UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(pinched:)];
	UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(longPressed:)];
	lp.minimumPressDuration = 0.8;
	for (UIGestureRecognizer *g in @[dbl, tap, pan, pinch, lp]) { g.delegate = self; [self.standby addGestureRecognizer:g]; }
}

// 控制栏上的按钮、滑块自己处理触摸，不交给手势
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)touch {
	if ([touch.view isDescendantOfView:self.bar] && !self.bar.hidden) return NO;
	if (!gGestures && ![g isKindOfClass:UILongPressGestureRecognizer.class] && ![g isKindOfClass:UITapGestureRecognizer.class]) return NO;
	return YES;
}

// SpringBoard 在 iPhone 上固定竖屏，这里手动把横向内容旋转过来。
- (void)applyOrientation {
	CGRect screen = UIScreen.mainScreen.bounds;
	// 朝向只决定画面往哪边转：横放时跟着手机，竖放 / 平放时沿用上次的横向方向
	if (UIDeviceOrientationIsLandscape(self.orientation)) self.lastLandscape = self.orientation;
	CGFloat angle = self.lastLandscape == UIDeviceOrientationLandscapeRight ? -M_PI_2 : M_PI_2;
	self.standby.transform = CGAffineTransformIdentity;
	self.standby.bounds = CGRectMake(0, 0, screen.size.height, screen.size.width);
	self.standby.center = CGPointMake(CGRectGetMidX(screen) + self.burnOffset.x, CGRectGetMidY(screen) + self.burnOffset.y);
	self.standby.transform = CGAffineTransformMakeRotation(angle);
	CGFloat W = self.standby.bounds.size.width, H = self.standby.bounds.size.height;
	CGFloat bw = MIN(W - 80, 560);
	self.bar.frame = CGRectMake((W - bw) / 2, H - 76, bw, 56);
	self.dimView.frame = CGRectInset(self.standby.bounds, -20, -20);
	[self.standby bringSubviewToFront:self.dimView];
	[self.standby bringSubviewToFront:self.bar];
	[self.standby bringSubviewToFront:self.toast];
}

- (void)show {
	[self buildWindow];
	self.showing = YES;
	self.tick = 0;
	self.siriActive = NO; self.window.windowLevel = UIWindowLevelAlert + 50;
	[self startSiriWatch];
	self.lastNight = SLIsNight();
	[self applyAutoBrightness];
	[self applyOrientation];
	[self.standby refresh];
	self.window.alpha = 0;
	self.window.hidden = NO;
	[UIView animateWithDuration:0.35 animations:^{ self.window.alpha = 1; }];
	[self keepAwake];
	if (gShowHints && gGestures) [self showToast:@"左右滑：样式　上下滑：颜色\n右侧边缘上下拖：亮度　单击：控制栏" duration:3];
	SLLog(@"show face=%ld", (long)self.standby.face);
}

- (void)hide {
	self.showing = NO;
	[self.siriTimer invalidate]; self.siriTimer = nil;
	[self restoreSiriView];
	[self unfadeSiri];
	self.siriActive = NO; self.window.windowLevel = UIWindowLevelAlert + 50;
	[self setBarVisible:NO];
	gNightOverride = -1;
	[UIView animateWithDuration:0.25 animations:^{ self.window.alpha = 0; } completion:^(BOOL f) {
		if (!self.showing) self.window.hidden = YES;
	}];
	SLLog(@"hide");
}

#pragma mark Siri

// 找到 Siri 的窗口（类名带 Siri / Assistant），用来把待机画面放到它下面
- (UIWindow *)siriWindow {
	NSArray *wins = nil;
	SEL sel = NSSelectorFromString(@"allWindowsIncludingInternalWindows:onlyVisibleWindows:");
	if ([UIWindow respondsToSelector:sel]) wins = ((NSArray *(*)(id, SEL, BOOL, BOOL))objc_msgSend)(UIWindow.class, sel, YES, YES);
	if (!wins) {
		NSMutableArray *m = [NSMutableArray array];
		for (UIScene *sc in UIApplication.sharedApplication.connectedScenes)
			if ([sc isKindOfClass:UIWindowScene.class]) [m addObjectsFromArray:((UIWindowScene *)sc).windows];
		wins = m;
	}
	UIWindow *best = nil;
	NSMutableArray *desc = [NSMutableArray array];
	for (UIWindow *w in wins) {
		if (w == self.window || w.hidden) continue;
		NSString *cls = NSStringFromClass(w.class);
		[desc addObject:[NSString stringWithFormat:@"%@(%.0f)", cls, w.windowLevel]];
		if (([cls rangeOfString:@"Siri" options:NSCaseInsensitiveSearch].location != NSNotFound ||
		     [cls rangeOfString:@"Assistant" options:NSCaseInsensitiveSearch].location != NSNotFound) &&
		    (!best || w.windowLevel > best.windowLevel)) best = w;
	}
	if (!self.loggedWindows) { self.loggedWindows = YES; SLLog(@"Siri 出现时的窗口: %@", [desc componentsJoinedByString:@", "]); }
	return best;
}

// Siri 出现时：把待机画面放到 Siri 窗口下面，待机画面保持显示，Siri 浮在上面；
// 找不到 Siri 窗口时先临时藏起来，下一轮再找。Siri 收起后恢复原来的层级。
- (void)checkSiri {
	if (!self.showing) return;
	BOOL visible = gSiri && SLSiriVisible();
	if (visible) {
		if (!self.siriActive) {
			self.siriActive = YES; [self setBarVisible:NO]; SLLog(@"Siri 出现");
			self.siriSpoke = NO; self.siriFaded = NO; self.siriLastSound = 0;
		}
		UIWindow *sw = self.siriWindow;
		if (sw) {
			UIWindowLevel lv = sw.windowLevel - 1;
			if (self.window.windowLevel != lv) { self.window.windowLevel = lv; SLLog(@"待机画面放到 Siri 下面，层级 %.0f", lv); }
			if (self.window.hidden) { self.window.hidden = NO; self.window.alpha = 1; }
			if (gSiriLandscape) [self rotateSiriWindow:sw];
			self.siriWin = sw;
			[self checkSiriSpeech:sw];
		} else if (!self.window.hidden) {
			self.window.hidden = YES;
		}
		[self keepAwake];
	} else if (self.siriActive) {
		self.siriActive = NO;
		[self restoreSiriView];
		[self unfadeSiri];
		self.window.windowLevel = UIWindowLevelAlert + 50;
		if (self.window.hidden) {
			self.window.alpha = 0; self.window.hidden = NO;
			[UIView animateWithDuration:0.3 animations:^{ self.window.alpha = 1; }];
		}
		[self keepAwake];
		SLLog(@"Siri 收起");
	}
}

// 把 Siri 窗口的内容按待机画面同样的方向转成横屏。
// SpringBoard 可能会重新布局 Siri 视图，所以每次检查时发现被改回就再转一次。
// Siri 小窗：保持 Siri 原本的竖屏排版（这样答案卡片不会跑出屏幕），
// 整体按待机方向转正、等比缩小到屏幕高度，靠在待机画面右侧；时钟留在左边。
// SpringBoard 可能会重新布局 Siri 视图，所以每次检查时发现被改回就再设一次。
- (void)rotateSiriWindow:(UIWindow *)sw {
	UIView *v = sw.rootViewController.view ?: sw.subviews.firstObject;
	if (!v) return;
	if (self.siriView != v) {
		[self restoreSiriView];
		self.siriView = v;
		self.siriOrigTransform = v.transform;
		self.siriOrigBounds = v.bounds;
		self.siriOrigCenter = v.center;
		SLLog(@"Siri 小窗：%@ %@", NSStringFromClass(v.class), NSStringFromCGRect(v.bounds));
	}
	CGRect screen = sw.bounds;                       // 竖屏坐标，例如 375×812
	CGSize P = self.siriOrigBounds.size;             // Siri 原始排版尺寸
	CGFloat W = screen.size.height, H = screen.size.width; // 横屏下的宽、高
	// Siri 内容上方约 50pt 是状态栏、下方约 30pt 是横条，都是空白，可以放到屏幕外，
	// 所以默认比例 0.5 时有效内容正好占满横屏高度；比例可在设置里调
	CGFloat scale = gSiriScale * (P.height > 0 ? 812.0 / P.height : 1) * (H / 375.0);
	CGFloat colW = P.width * scale;
	CGFloat angle = self.lastLandscape == UIDeviceOrientationLandscapeRight ? -M_PI_2 : M_PI_2;

	// 横屏坐标里小窗中心：靠右，上下居中；再换算回竖屏窗口坐标
	CGFloat dx = (W / 2 - colW / 2 - 16), dy = 0;
	CGPoint c = CGPointMake(CGRectGetMidX(screen) + dx * cos(angle) - dy * sin(angle),
	                        CGRectGetMidY(screen) + dx * sin(angle) + dy * cos(angle));
	CGAffineTransform t = CGAffineTransformScale(CGAffineTransformMakeRotation(angle), scale, scale);

	if (CGAffineTransformEqualToTransform(v.transform, t) && CGRectEqualToRect(v.bounds, self.siriOrigBounds)
	    && fabs(v.center.x - c.x) < 0.5 && fabs(v.center.y - c.y) < 0.5) return;
	v.transform = CGAffineTransformIdentity;
	v.bounds = self.siriOrigBounds;
	v.center = c;
	v.transform = t;
}

// 诊断：把 Siri 窗口的视图树写进日志（类名、frame、bounds、transform 是否非单位）
- (void)dumpView:(UIView *)v depth:(NSInteger)d into:(NSMutableString *)out {
	if (d > 9) return;
	NSString *pad = [@"" stringByPaddingToLength:d * 2 withString:@" " startingAtIndex:0];
	[out appendFormat:@"%@%@ f=%@ b=%@%@%@\n", pad, NSStringFromClass(v.class), NSStringFromCGRect(v.frame), NSStringFromCGSize(v.bounds.size),
		CGAffineTransformIsIdentity(v.transform) ? @"" : @" T", v.hidden ? @" hidden" : @""];
	for (UIView *c in v.subviews) [self dumpView:c depth:d + 1 into:out];
}

- (void)dumpSiriWindow:(NSString *)tag {
	UIWindow *sw = self.siriWindow;
	if (!sw) return;
	NSMutableString *out = [NSMutableString string];
	[out appendFormat:@"window %@ rootVC=%@\n", NSStringFromCGRect(sw.frame), NSStringFromClass(sw.rootViewController.class)];
	[self dumpView:sw depth:0 into:out];
	SLLog(@"Siri 视图树（%@）:\n%@", tag, out);
}

- (void)restoreSiriView {
	UIView *v = self.siriView;
	if (!v) return;
	v.transform = CGAffineTransformIdentity;
	v.bounds = self.siriOrigBounds;
	v.center = self.siriOrigCenter;
	v.transform = self.siriOrigTransform;
	[v setNeedsLayout];
	self.siriView = nil;
}

// 用"有没有别的声音在播放"判断 Siri 是否在说话：说过话、然后安静 1.5 秒，就算回答完了。
// 这时先尝试正式关闭 Siri；不管成不成功，都把 Siri 对话框淡出，露出完整的待机画面。
// 如果之后又有声音（追问、新的回答），再把对话框显示回来。
- (void)checkSiriSpeech:(UIWindow *)sw {
	if (!gSiriAutoHide) { [self unfadeSiri]; return; }
	AVAudioSession *as = AVAudioSession.sharedInstance;
	BOOL sound = as.isOtherAudioPlaying || as.secondaryAudioShouldBeSilencedHint;
	CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
	if (sound) {
		if (!self.siriSpoke) SLLog(@"Siri 开始说话");
		self.siriSpoke = YES;
		self.siriLastSound = now;
		if (self.siriFaded) [self unfadeSiri];
		return;
	}
	if (self.siriSpoke && !self.siriFaded && now - self.siriLastSound > 1.5) {
		SLLog(@"Siri 说完，自动隐去");
		[self dismissSiri];
		self.siriFaded = YES;
		[UIView animateWithDuration:0.4 animations:^{ sw.alpha = 0; }];
	}
}

- (void)unfadeSiri {
	if (!self.siriFaded) return;
	self.siriFaded = NO;
	UIWindow *w = self.siriWin;
	[UIView animateWithDuration:0.25 animations:^{ w.alpha = 1; }];
}

// 尝试 SpringBoard 里已知的几种关闭 Siri 的方法；第一次时把可用的方法写进日志
- (void)dismissSiri {
	id a = SLAssistant();
	if (!a) return;
	if (!self.loggedDismissAPIs) {
		self.loggedDismissAPIs = YES;
		NSMutableArray *found = [NSMutableArray array];
		unsigned n = 0; Method *ms = class_copyMethodList(object_getClass(a), &n);
		for (unsigned i = 0; i < n; i++) {
			NSString *sel = NSStringFromSelector(method_getName(ms[i]));
			if ([sel.lowercaseString containsString:@"dismiss"]) [found addObject:sel];
		}
		free(ms);
		SLLog(@"Siri 关闭接口: %@", [found componentsJoinedByString:@", "]);
	}
	// iOS 16.2 上实际存在的是 dismissAssistantViewInEverySceneIfNecessary（见日志）
	for (NSString *n in @[@"dismissAssistantViewInEverySceneIfNecessary", @"dismissAssistantViewIfNecessary"]) {
		SEL sel = NSSelectorFromString(n);
		if ([a respondsToSelector:sel]) { ((void (*)(id, SEL))objc_msgSend)(a, sel); SLLog(@"调用 %@", n); return; }
	}
	SEL withAnim = NSSelectorFromString(@"dismissAssistantViewIfNecessaryWithAnimation:");
	if ([a respondsToSelector:withAnim]) { ((void (*)(id, SEL, long long))objc_msgSend)(a, withAnim, 1); SLLog(@"调用 dismissAssistantViewIfNecessaryWithAnimation:"); }
}

- (void)startSiriWatch {
	[self.siriTimer invalidate];
	self.siriTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 target:self selector:@selector(checkSiri) userInfo:nil repeats:YES];
}

#pragma mark 提示气泡

- (void)showToast:(NSString *)text duration:(NSTimeInterval)dur {
	if (!gShowHints) return;
	self.toast.text = text;
	CGSize s = [self.toast sizeThatFits:CGSizeMake(self.standby.bounds.size.width * 0.8, 200)];
	CGFloat w = s.width + 36, h = s.height + 18;
	self.toast.frame = CGRectMake((self.standby.bounds.size.width - w) / 2, 18, w, h);
	self.toast.layer.cornerRadius = MIN(20, h / 2);
	[self.standby bringSubviewToFront:self.toast];
	NSInteger seq = ++self.toastSeq;
	[UIView animateWithDuration:0.15 animations:^{ self.toast.alpha = 1; }];
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(dur * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		if (seq != self.toastSeq) return;
		[UIView animateWithDuration:0.3 animations:^{ self.toast.alpha = 0; }];
	});
}
- (void)showToast:(NSString *)text { [self showToast:text duration:1.2]; }

#pragma mark 控制栏

- (void)setBarVisible:(BOOL)visible {
	if (visible) {
		[self.bar updateWithTint:self.standby.palette.main ?: UIColor.whiteColor night:SLIsNight() dim:self.dim];
		self.bar.hidden = NO;
		[self.standby bringSubviewToFront:self.bar];
		[self touchBar];
	}
	[UIView animateWithDuration:0.2 animations:^{ self.bar.alpha = visible ? 1 : 0; } completion:^(BOOL f) {
		if (!visible) self.bar.hidden = YES;
	}];
}
- (void)toggleBar { [self setBarVisible:self.bar.hidden]; [self keepAwake]; }
// 5 秒没操作就自动收起
- (void)touchBar {
	NSInteger seq = ++self.barSeq;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		if (seq == self.barSeq && !self.bar.slider.tracking) [self setBarVisible:NO];
	});
}
- (void)refreshBarIfVisible { if (!self.bar.hidden) { [self.bar updateWithTint:self.standby.palette.main night:SLIsNight() dim:self.dim]; [self touchBar]; } }

- (void)toggleNight {
	gNightOverride = SLIsNight() ? 0 : 1;
	[self.standby refresh];
	self.lastNight = SLIsNight(); [self applyAutoBrightness];
	[self showToast:SLIsNight() ? @"🌙 夜间模式 开" : @"☀︎ 夜间模式 关"];
	[self refreshBarIfVisible];
	[self keepAwake];
}
- (void)toggleSeconds {
	gShowSeconds = !gShowSeconds; SLStorePref(@"showSeconds", @(gShowSeconds));
	[self.standby refresh];
	[self showToast:gShowSeconds ? @"显示秒" : @"隐藏秒"];
	[self refreshBarIfVisible];
}
- (void)toggle24h {
	BOOL is24 = gUse24h == 1 || (gUse24h == 2 && ![[NSDateFormatter dateFormatFromTemplate:@"j" options:0 locale:NSLocale.currentLocale] containsString:@"a"]);
	gUse24h = is24 ? 0 : 1; SLStorePref(@"use24h", @(gUse24h));
	[self.standby refresh];
	[self showToast:gUse24h == 1 ? @"24 小时制" : @"12 小时制"];
	[self refreshBarIfVisible];
}
- (void)sliderMoved:(UISlider *)s {
	[self setBrightness:s.value];
	[self showToast:[NSString stringWithFormat:@"☀︎ 画面亮度 %d%%", (int)lroundf(self.dim * 100)]];
	[self touchBar];
}
- (void)sliderDone { [self rememberBrightness]; [self touchBar]; [self keepAwake]; }

#pragma mark 手势

- (void)setFace:(NSInteger)face {
	face = (face % SLFaceCount + SLFaceCount) % SLFaceCount;
	self.standby.face = face;
	gFace = face;
	[UIView transitionWithView:self.standby duration:0.25 options:UIViewAnimationOptionTransitionCrossDissolve animations:^{
		[self.standby setNeedsLayout]; [self.standby layoutIfNeeded]; [self.standby refresh];
	} completion:nil];
	SLStorePref(@"face", @(face)); // 记住上次的样式，设置页里同步显示
	[self showToast:[NSString stringWithFormat:@"样式：%@", SLFaceName(face)]];
	[self keepAwake];
}

- (void)setColorMode:(NSInteger)mode {
	mode = (mode % SLColorModeCount + SLColorModeCount) % SLColorModeCount;
	gColorMode = mode;
	SLStorePref(@"colorMode", @(mode));
	if (gNightOverride == 1 || SLIsNight()) gNightOverride = 0; // 夜间模式下切颜色时先退出红色，不然看不出变化
	[UIView transitionWithView:self.standby duration:0.25 options:UIViewAnimationOptionTransitionCrossDissolve animations:^{
		[self.standby refresh];
	} completion:nil];
	[self showToast:[NSString stringWithFormat:@"颜色：%@", SLColorName(mode)]];
	[self refreshBarIfVisible];
	[self keepAwake];
}

- (void)panned:(UIPanGestureRecognizer *)g {
	UIView *v = self.standby;
	CGFloat W = v.bounds.size.width, H = v.bounds.size.height;
	CGPoint t = [g translationInView:v];
	switch (g.state) {
		case UIGestureRecognizerStateBegan: {
			CGPoint start = CGPointMake([g locationInView:v].x - t.x, [g locationInView:v].y - t.y);
			self.panBrightness = start.x > W * 0.82; // 右侧边缘：调亮度
			self.panStartBrightness = self.dim;
			break;
		}
		case UIGestureRecognizerStateChanged:
			if (self.panBrightness) {
				[self setBrightness:self.panStartBrightness - t.y / (H * 0.8)];
				[self showToast:[NSString stringWithFormat:@"☀︎ 画面亮度 %d%%", (int)lroundf(self.dim * 100)]];
			}
			break;
		case UIGestureRecognizerStateEnded: {
			if (self.panBrightness) { [self rememberBrightness]; [self keepAwake]; break; }
			CGPoint vel = [g velocityInView:v];
			BOOL horiz = fabs(t.x) > fabs(t.y);
			if (horiz && (fabs(t.x) > 50 || fabs(vel.x) > 500)) [self setFace:self.standby.face + (t.x < 0 ? 1 : -1)];
			else if (!horiz && (fabs(t.y) > 40 || fabs(vel.y) > 500)) [self setColorMode:gColorMode + (t.y < 0 ? 1 : -1)];
			break;
		}
		default: break;
	}
}

- (void)pinched:(UIPinchGestureRecognizer *)g {
	if (g.state == UIGestureRecognizerStateBegan) self.pinchStartScale = gClockScale;
	if (g.state == UIGestureRecognizerStateChanged) {
		gClockScale = MIN(MAX(self.pinchStartScale * g.scale, 0.6), 1.3);
		[self.standby setNeedsLayout]; [self.standby layoutIfNeeded];
		[self showToast:[NSString stringWithFormat:@"时钟大小 %d%%", (int)lround(gClockScale * 100)]];
	}
	if (g.state == UIGestureRecognizerStateEnded) { SLStorePref(@"clockScale", @(gClockScale)); [self keepAwake]; }
}

- (void)longPressed:(UILongPressGestureRecognizer *)g {
	if (g.state != UIGestureRecognizerStateBegan) return;
	self.snoozed = YES; [self hide];
}

// 重置系统自动锁定计时器，让屏幕保持亮着（0.1.1 实测有效）。
- (void)keepAwake {
	// 用户操作 / 亮屏 / 进入待机：常亮计时从头开始
	self.awakeSince = CFAbsoluteTimeGetCurrent();
	self.awakeExpired = NO;
	[self resetIdleTimer];
}

- (void)resetIdleTimer {
	Class c = objc_getClass("SBIdleTimerGlobalCoordinator");
	id coord = [c respondsToSelector:@selector(sharedInstance)] ? [c performSelector:@selector(sharedInstance)] : nil;
	if ([coord respondsToSelector:@selector(resetIdleTimer)]) [coord performSelector:@selector(resetIdleTimer)];
}
@end

static void prefsChanged(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef u) {
	loadPrefs();
	dispatch_async(dispatch_get_main_queue(), ^{ [[SLController shared] prefsChanged]; });
}

%group SBHooks
%hook SpringBoard
- (void)applicationDidFinishLaunching:(id)app {
	%orig;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		[[SLController shared] start];
	});
}
%end
%end

extern void SLInitSettingsEntry(void);

%ctor {
	NSString *bid = NSBundle.mainBundle.bundleIdentifier;
	if ([bid isEqualToString:@"com.apple.springboard"]) {
		loadPrefs();
		CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, prefsChanged,
			CFSTR(kSLPrefsNote), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
		%init(SBHooks);
	} else if ([bid isEqualToString:@"com.apple.Preferences"]) {
		SLInitSettingsEntry();
	}
}
