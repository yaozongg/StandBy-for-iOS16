// 在"设置"主菜单（显示与亮度下面）放一个"待机显示"入口，而不是放进插件分组。
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/runtime.h>

@interface PSSpecifier : NSObject
+ (instancetype)preferenceSpecifierNamed:(NSString *)name target:(id)target set:(SEL)set get:(SEL)get detail:(Class)detail cell:(NSInteger)cell edit:(Class)edit;
@property (nonatomic, retain) NSString *identifier;
@property (nonatomic, retain) NSString *name;
- (void)setProperty:(id)value forKey:(NSString *)key;
@end

@interface PSListController : UIViewController
@end

#define kEntryID @"STANDBYLITE"
#define kLogPath @"/var/mobile/Library/Logs/StandByLite.log"
static const NSInteger PSLinkCell = 2;

static void SELog(NSString *s) {
	NSString *line = [NSString stringWithFormat:@"%@ [设置] %@\n", [NSDate date], s];
	NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:kLogPath];
	if (!fh) { [line writeToFile:kLogPath atomically:NO encoding:NSUTF8StringEncoding error:nil]; return; }
	[fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile];
}

// RootHide 的越狱根目录是随机路径，用本 dylib 自己所在的位置推算设置包的位置。
static NSBundle *prefsBundle(void) {
	static NSBundle *bundle;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		Dl_info info;
		if (!dladdr((const void *)&prefsBundle, &info) || !info.dli_fname) return;
		NSString *dylib = @(info.dli_fname);
		// 越狱根目录：RootHide 下是 ".../.jbroot-XXXX"，其他情况按已知的注入目录截掉后缀
		NSString *root = nil;
		NSRange jb = [dylib rangeOfString:@"/.jbroot-"];
		if (jb.location != NSNotFound) {
			NSRange slash = [dylib rangeOfString:@"/" options:0 range:NSMakeRange(NSMaxRange(jb), dylib.length - NSMaxRange(jb))];
			root = slash.location == NSNotFound ? dylib : [dylib substringToIndex:slash.location];
		} else {
			for (NSString *suffix in @[@"/Library/MobileSubstrate/DynamicLibraries/", @"/usr/lib/TweakInject/"]) {
				NSRange r = [dylib rangeOfString:suffix];
				if (r.location != NSNotFound) { root = [dylib substringToIndex:r.location]; break; }
			}
		}
		if (!root) { SELog([@"无法定位 dylib: " stringByAppendingString:dylib]); return; }
		NSString *path = [root stringByAppendingPathComponent:@"Library/PreferenceBundles/StandByLitePrefs.bundle"];
		bundle = [NSBundle bundleWithPath:path];
		if (![bundle load]) { SELog([@"设置包加载失败: " stringByAppendingString:path]); bundle = nil; }
	});
	return bundle;
}

static PSSpecifier *makeEntry(id target) {
	NSBundle *b = prefsBundle();
	Class detail = b ? NSClassFromString(@"SLRootListController") : Nil;
	if (!detail) return nil;
	PSSpecifier *s = [objc_getClass("PSSpecifier") preferenceSpecifierNamed:@"待机显示" target:target set:nil get:nil detail:detail cell:PSLinkCell edit:nil];
	s.identifier = kEntryID;
	UIImage *icon = [UIImage imageNamed:@"icon" inBundle:b compatibleWithTraitCollection:nil];
	if (icon) [s setProperty:icon forKey:@"iconImage"];
	[s setProperty:@YES forKey:@"enabled"];
	return s;
}

// 找插入位置：显示与亮度之后；找不到就放在"电池"之后；再找不到就放在最后。
static NSUInteger insertIndex(NSArray *specs) {
	NSArray *anchors = @[@"DISPLAY", @"DISPLAY_AND_BRIGHTNESS", @"BATTERY_USAGE", @"WALLPAPER"];
	for (NSString *a in anchors)
		for (NSUInteger i = 0; i < specs.count; i++)
			if ([[specs[i] identifier] isEqualToString:a]) return i + 1;
	for (NSUInteger i = 0; i < specs.count; i++)
		if ([[specs[i] name] isEqualToString:@"显示与亮度"]) return i + 1;
	return specs.count;
}

%group SettingsHooks
%hook PSUIPrefsListController
- (NSMutableArray *)specifiers {
	NSMutableArray *specs = (NSMutableArray *)%orig;
	if (!specs.count) return specs;
	for (PSSpecifier *s in specs) if ([s.identifier isEqualToString:kEntryID]) return specs;

	PSSpecifier *entry = makeEntry(self);
	if (!entry) return specs;
	NSUInteger idx = insertIndex(specs);
	if ([specs isKindOfClass:NSMutableArray.class]) {
		[specs insertObject:entry atIndex:idx];
	} else {
		NSMutableArray *m = [specs mutableCopy];
		[m insertObject:entry atIndex:idx];
		Ivar iv = class_getInstanceVariable(objc_getClass("PSListController"), "_specifiers");
		if (iv) object_setIvar(self, iv, m);
		specs = m;
	}
	static BOOL logged;
	if (!logged) { logged = YES; SELog([NSString stringWithFormat:@"已插入主菜单，位置 %lu，前一项 %@", (unsigned long)idx, idx ? [specs[idx - 1] identifier] : @"-"]); }
	return specs;
}
%end
%end

void SLInitSettingsEntry(void) {
	%init(SettingsHooks);
}
