// StandByLite 插件和设置页共用的常量与工具函数。
#pragma once
#import <UIKit/UIKit.h>

#define kSLDomain CFSTR("com.local.standbylite")
#define kSLPrefsNote "com.local.standbylite/prefs"

// 时钟样式
typedef NS_ENUM(NSInteger, SLFace) {
	SLFaceClockDate = 0,  // 时钟 + 日期
	SLFaceBigClock,       // 超大时钟
	SLFaceAnalog,         // 指针时钟 + 日期
	SLFaceCalendar,       // 时钟 + 月历
	SLFaceMinimal,        // 极简细体
	SLFaceBattery,        // 电量环 + 时钟
	SLFaceCount
};

// 颜色方案
typedef NS_ENUM(NSInteger, SLColorMode) {
	SLColorWhite = 0,
	SLColorOrange,
	SLColorBlue,
	SLColorGreen,
	SLColorCustom,
};

static inline UIColor *SLColorFromHex(NSString *hex, UIColor *fallback) {
	if (![hex isKindOfClass:NSString.class]) return fallback;
	NSString *h = [[hex stringByReplacingOccurrencesOfString:@"#" withString:@""] uppercaseString];
	if (h.length != 6) return fallback;
	unsigned v = 0;
	if (![[NSScanner scannerWithString:h] scanHexInt:&v]) return fallback;
	return [UIColor colorWithRed:((v >> 16) & 0xFF) / 255.0 green:((v >> 8) & 0xFF) / 255.0 blue:(v & 0xFF) / 255.0 alpha:1];
}

static inline NSString *SLHexFromColor(UIColor *c) {
	CGFloat r = 0, g = 0, b = 0, a = 0;
	if (![c getRed:&r green:&g blue:&b alpha:&a]) {
		CGFloat w = 0;
		[c getWhite:&w alpha:&a]; r = g = b = w;
	}
	int R = (int)lround(fmin(fmax(r, 0), 1) * 255), G = (int)lround(fmin(fmax(g, 0), 1) * 255), B = (int)lround(fmin(fmax(b, 0), 1) * 255);
	return [NSString stringWithFormat:@"#%02X%02X%02X", R, G, B];
}

static inline id SLPref(NSString *key) {
	CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key, kSLDomain);
	return v ? (__bridge_transfer id)v : nil;
}

static inline void SLSetPref(NSString *key, id value) {
	CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, kSLDomain);
	CFPreferencesAppSynchronize(kSLDomain);
	CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR(kSLPrefsNote), NULL, NULL, YES);
}

// 默认值（插件和设置页必须一致）
static inline NSDictionary *SLDefaults(void) {
	return @{
		@"enabled": @YES, @"requireLock": @YES, @"keepAwake": @YES,
		@"face": @(SLFaceClockDate), @"showSeconds": @NO, @"use24h": @2, // 2 = 跟随系统
		@"colorMode": @(SLColorWhite),
		@"mainColor": @"#FFFFFF", @"accentColor": @"#34C759", @"bgColor": @"#000000",
		@"nightRed": @YES, @"nightStart": @22, @"nightEnd": @7,
		@"gestures": @YES, @"showHints": @YES, @"antiBurnIn": @YES, @"clockScale": @1.0,
		@"standbyDim": @1.0, @"nightDim": @0.35, @"siri": @YES, @"siriLandscape": @YES, @"siriAutoHide": @YES, @"siriScale": @0.5, @"showDelay": @0, @"showDuration": @0,
	};
}

static inline NSString *SLFaceName(NSInteger f) {
	NSArray *n = @[@"时钟 + 日期", @"超大时钟", @"指针时钟", @"时钟 + 月历", @"极简", @"电量"];
	return f >= 0 && f < (NSInteger)n.count ? n[f] : @"";
}

static inline NSString *SLColorName(NSInteger c) {
	NSArray *n = @[@"白", @"橙", @"蓝", @"绿", @"自定义"];
	return c >= 0 && c < (NSInteger)n.count ? n[c] : @"";
}
#define SLColorModeCount 5

static inline id SLPrefOrDefault(NSString *key) {
	id v = SLPref(key);
	return v ?: SLDefaults()[key];
}
