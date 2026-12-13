// "设置 → 待机显示" 页面。
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSTableCell.h>
#import "../SLShared.h"
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

#pragma mark - 系统"嘿 Siri"开关（直接读写系统设置，所以和"Siri 与搜索"天然同步）

static void SLPrefsLog(NSString *s) {
	NSString *path = @"/var/mobile/Library/Logs/StandByLite.log";
	NSString *line = [NSString stringWithFormat:@"%@ [设置] %@\n", [NSDate date], s];
	NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
	if (!fh) { [line writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil]; return; }
	[fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile];
}

static id SLVoiceTriggerPrefs(void) {
	static id vt;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		dlopen("/System/Library/PrivateFrameworks/VoiceTrigger.framework/VoiceTrigger", RTLD_LAZY);
		Class c = NSClassFromString(@"VTPreferences");
		if ([c respondsToSelector:@selector(sharedPreferences)]) vt = [c performSelector:@selector(sharedPreferences)];
		NSMutableArray *found = [NSMutableArray array];
		unsigned n = 0; Method *ms = c ? class_copyMethodList(c, &n) : NULL;
		for (unsigned i = 0; i < n; i++) {
			NSString *sel = NSStringFromSelector(method_getName(ms[i]));
			if ([sel.lowercaseString containsString:@"voicetriggerenabled"]) [found addObject:sel];
		}
		free(ms);
		SLPrefsLog([NSString stringWithFormat:@"VTPreferences=%@ 接口: %@", vt ? @"有" : @"无", [found componentsJoinedByString:@", "]]);
	});
	return vt;
}

static BOOL SLHeySiriEnabled(void) {
	id vt = SLVoiceTriggerPrefs();
	for (NSString *n in @[@"voiceTriggerEnabled", @"isVoiceTriggerEnabled"]) {
		SEL sel = NSSelectorFromString(n);
		if ([vt respondsToSelector:sel]) return ((BOOL (*)(id, SEL))objc_msgSend)(vt, sel);
	}
	CFPreferencesAppSynchronize(CFSTR("com.apple.voicetrigger"));
	CFPropertyListRef v = CFPreferencesCopyAppValue(CFSTR("VoiceTrigger Enabled"), CFSTR("com.apple.voicetrigger"));
	return v ? [(__bridge_transfer id)v boolValue] : NO;
}

static BOOL SLSetHeySiriEnabled(BOOL on) {
	id vt = SLVoiceTriggerPrefs();
	SEL s2 = NSSelectorFromString(@"setVoiceTriggerEnabled:sender:");
	SEL s1 = NSSelectorFromString(@"setVoiceTriggerEnabled:");
	if ([vt respondsToSelector:s2]) { ((void (*)(id, SEL, BOOL, id))objc_msgSend)(vt, s2, on, nil); return YES; }
	if ([vt respondsToSelector:s1]) { ((void (*)(id, SEL, BOOL))objc_msgSend)(vt, s1, on); return YES; }
	SLPrefsLog(@"找不到设置“嘿 Siri”的接口");
	return NO;
}

#pragma mark - 颜色行：右侧显示色块和色值

@interface SLColorCell : PSTableCell
@end

@implementation SLColorCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid specifier:(PSSpecifier *)spec {
	if ((self = [super initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:rid specifier:spec])) {
		UIView *swatch = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 28, 28)];
		swatch.layer.cornerRadius = 14;
		swatch.layer.borderWidth = 1;
		swatch.layer.borderColor = UIColor.separatorColor.CGColor;
		self.accessoryView = swatch;
	}
	return self;
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)spec {
	[super refreshCellContentsWithSpecifier:spec];
	NSString *hex = SLPrefOrDefault([spec propertyForKey:@"key"]);
	self.accessoryView.backgroundColor = SLColorFromHex(hex, UIColor.whiteColor);
	self.textLabel.textColor = UIColor.labelColor;
	self.detailTextLabel.text = hex;
}
@end

#pragma mark - 主页面

@interface SLRootListController : PSListController <UIColorPickerViewControllerDelegate>
@property (nonatomic, copy) NSString *pickingKey;
@end

@implementation SLRootListController

- (NSArray *)specifiers {
	if (!_specifiers) _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
	return _specifiers;
}

- (id)readPreferenceValue:(PSSpecifier *)spec {
	NSString *key = [spec propertyForKey:@"key"];
	if ([key isEqualToString:@"heySiri"]) return @(SLHeySiriEnabled());
	return SLPrefOrDefault(key) ?: [spec propertyForKey:@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)spec {
	NSString *key = [spec propertyForKey:@"key"];
	if ([key isEqualToString:@"heySiri"]) {
		BOOL want = [value boolValue];
		SLSetHeySiriEnabled(want);
		// 稍等系统生效后再读回真实状态（比如没录过声音时系统可能不允许打开）
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			BOOL now = SLHeySiriEnabled();
			SLPrefsLog([NSString stringWithFormat:@"嘿 Siri：请求 %@，实际 %@", want ? @"开" : @"关", now ? @"开" : @"关"]);
			[self reloadSpecifier:spec animated:YES];
			if (want && !now) {
				UIAlertController *a = [UIAlertController alertControllerWithTitle:@"没能打开“嘿 Siri”"
					message:@"可能需要先录入声音。请到 设置 → Siri 与搜索 中打开“用‘嘿 Siri’唤醒”，按提示完成设置。" preferredStyle:UIAlertControllerStyleAlert];
				[a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
				[self presentViewController:a animated:YES completion:nil];
			}
		});
		return;
	}
	SLSetPref(key, value);
}

- (void)viewWillAppear:(BOOL)animated {
	[super viewWillAppear:animated];
	[self reloadSpecifiers]; // 待机画面上切换过样式时，这里同步显示
}

- (void)pickColor:(PSSpecifier *)spec {
	self.pickingKey = [spec propertyForKey:@"key"];
	UIColorPickerViewController *picker = [UIColorPickerViewController new];
	picker.title = spec.name;
	picker.supportsAlpha = NO;
	picker.selectedColor = SLColorFromHex(SLPrefOrDefault(self.pickingKey), UIColor.whiteColor);
	picker.delegate = self;
	[self presentViewController:picker animated:YES completion:nil];
}

- (void)saveColorFrom:(UIColorPickerViewController *)picker {
	if (!self.pickingKey) return;
	SLSetPref(self.pickingKey, SLHexFromColor(picker.selectedColor));
	// 选了颜色却没切到"自定义"会看不出效果，这里自动切过去
	if ([SLPrefOrDefault(@"colorMode") integerValue] != SLColorCustom) SLSetPref(@"colorMode", @(SLColorCustom));
	[self reloadSpecifiers];
}

- (void)colorPickerViewController:(UIColorPickerViewController *)picker didSelectColor:(UIColor *)color continuously:(BOOL)continuously API_AVAILABLE(ios(15.0)) {
	if (!continuously) [self saveColorFrom:picker];
}

- (void)colorPickerViewControllerDidFinish:(UIColorPickerViewController *)picker {
	[self saveColorFrom:picker];
	self.pickingKey = nil;
}

- (void)resetColors:(PSSpecifier *)spec {
	NSDictionary *d = SLDefaults();
	for (NSString *k in @[@"mainColor", @"accentColor", @"bgColor"]) SLSetPref(k, d[k]);
	[self reloadSpecifiers];
}
@end
