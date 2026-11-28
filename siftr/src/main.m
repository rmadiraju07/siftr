// ─────────────────────────────────────────────────────────────────────────────
//  Siftr — a Spotlight-style launcher on top of the siftr C engine.
//
//  • Global ⌘Space hotkey (Carbon RegisterEventHotKey — no Accessibility
//    permission needed). ⌥Space is registered too as a fallback, because macOS
//    gives ⌘Space to Spotlight until you turn that shortcut off:
//    System Settings → Keyboard → Keyboard Shortcuts → Spotlight.
//  • Frosted-glass floating panel, spring-animated in/out, animated height,
//    light-sweep border on appear, staggered result fade-in.
//  • Live name/path/content search on a background queue; indexing never blocks the UI.
//
//  Keys:  ↑/↓ (or ⌃N/⌃P) move · ↩ open · ⌘↩ reveal in Finder · ⌥↩ copy path
//         ⌘1…⌘9 open that row · ⎋ close
//
//  Build:  make          (see Makefile)   Requires macOS 11+.
// ─────────────────────────────────────────────────────────────────────────────

#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#import <ServiceManagement/ServiceManagement.h>

#include <stdlib.h>
#include <string.h>
#include <strings.h>

#include "../include/siftr.h"

// ── Tunables ────────────────────────────────────────────────────────────────
static const CGFloat   kPanelWidth      = 700.0;
static const CGFloat   kFieldHeight     = 72.0;
static const CGFloat   kRowHeight       = 54.0;   // pitch (52 row + 2 spacing)
static const CGFloat   kFooterHeight    = 34.0;
static const CGFloat   kEmptyHeight     = 84.0;
static const CGFloat   kCorner          = 22.0;
static const NSUInteger kMaxVisibleRows = 7;
static const NSUInteger kMaxResults     = 50;
static const NSUInteger kCandidatePool  = 400;

// ── Small helpers ───────────────────────────────────────────────────────────
static CGColorRef SFCG(CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    return (CGColorRef)CFAutorelease(CGColorCreateGenericRGB(r, g, b, a));
}

static CGColorRef SFCGFromNSColor(NSColor *color, CGFloat alpha) {
    NSColor *s = [color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
    if (s == nil) s = [NSColor systemBlueColor];
    return SFCG(s.redComponent, s.greenComponent, s.blueComponent, alpha);
}

static NSColor *SFWhite(CGFloat a) { return [NSColor colorWithWhite:1.0 alpha:a]; }

static BOOL SFIsNoise(const char *path) {
    if (strstr(path, "/.") != NULL) return YES;                  // hidden items
    static const char *bad[] = {
        ".app/", ".framework/", ".bundle/", ".plugin/", ".xpc/", ".appex/",
        ".photoslibrary/", "/Library/Caches/", "/Library/Containers/",
        "/Library/Group Containers/", NULL
    };
    for (size_t i = 0; bad[i] != NULL; i++) {
        if (strstr(path, bad[i]) != NULL) return YES;
    }
    return NO;
}

static int SFAdjustedScore(const SiftrFile *f, int base, const char *home, size_t homeLen) {
    int s = base;
    size_t nameLen = strlen(f->name);
    if (nameLen > 4 && strcasecmp(f->name + nameLen - 4, ".app") == 0) {
        s += 400;                                  // apps first, like Spotlight
    } else if (f->is_directory) {
        s += 60;
    }
    if (strstr(f->path, "/Library/") != NULL) s -= 300;
    if (homeLen > 0 && strncmp(f->path, home, homeLen) == 0) {
        const char *rest = f->path + homeLen;
        if (strncmp(rest, "/Desktop/", 9) == 0 ||
            strncmp(rest, "/Documents/", 11) == 0 ||
            strncmp(rest, "/Downloads/", 11) == 0) {
            s += 60;
        }
    }
    int depth = 0;
    for (const char *p = f->path; *p; p++) if (*p == '/') depth++;
    return s - depth * 6;
}


/* Return a compact excerpt around the first query term. Content is only
   indexed for ordinary text/source files, and this excerpt is shown inline
   so a content result explains why it matched. */
static NSString *SFContentSnippet(const char *content, size_t length, NSString *query) {
    if (content == NULL || length == 0 || query.length == 0) return nil;

    NSString *body = [[NSString alloc] initWithBytes:content
                                             length:length
                                           encoding:NSUTF8StringEncoding];
    if (body == nil) return nil;

    NSRange match = [body rangeOfString:query options:NSCaseInsensitiveSearch];
    if (match.location == NSNotFound) {
        NSCharacterSet *separators = [NSCharacterSet whitespaceAndNewlineCharacterSet];
        for (NSString *term in [query componentsSeparatedByCharactersInSet:separators]) {
            if (term.length < 2) continue;
            match = [body rangeOfString:term options:NSCaseInsensitiveSearch];
            if (match.location != NSNotFound) break;
        }
    }
    if (match.location == NSNotFound) return nil;

    NSUInteger start = match.location > 42 ? match.location - 42 : 0;
    NSUInteger end = MIN(body.length, NSMaxRange(match) + 72);
    NSString *excerpt = [body substringWithRange:NSMakeRange(start, end - start)];

    NSMutableString *clean = [excerpt mutableCopy];
    NSCharacterSet *lineBreaks = [NSCharacterSet newlineCharacterSet];
    for (NSUInteger i = 0; i < clean.length; i++) {
        if ([lineBreaks characterIsMember:[clean characterAtIndex:i]] ||
            [clean characterAtIndex:i] == '\t') {
            [clean replaceCharactersInRange:NSMakeRange(i, 1) withString:@" "];
        }
    }

    NSString *prefix = start > 0 ? @"…" : @"";
    NSString *suffix = end < body.length ? @"…" : @"";
    return [NSString stringWithFormat:@"%@%@%@", prefix, clean, suffix];
}

static NSString *SFKind(NSString *name, BOOL isDir, uint64_t size) {
    NSString *ext = name.pathExtension;
    if ([ext.lowercaseString isEqualToString:@"app"]) return @"Application";
    if (isDir) return @"Folder";
    NSString *sz = [NSByteCountFormatter stringFromByteCount:(long long)size
                                                  countStyle:NSByteCountFormatterCountStyleFile];
    return ext.length ? [NSString stringWithFormat:@"%@ · %@", ext.uppercaseString, sz] : sz;
}

// ── Model ───────────────────────────────────────────────────────────────────
@interface SFItem : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *kind;
@property (nonatomic) BOOL isDirectory;
@property (nonatomic) int score;
@end
@implementation SFItem
@end

// ── Views ───────────────────────────────────────────────────────────────────
@interface SFPassthroughView : NSView
@end
@implementation SFPassthroughView
- (NSView *)hitTest:(NSPoint)p { return nil; }
@end

@interface SFDivider : NSView
@end
@implementation SFDivider
- (instancetype)initWithFrame:(NSRect)f {
    if ((self = [super initWithFrame:f])) {
        self.wantsLayer = YES;
        self.layer.backgroundColor = SFCG(1, 1, 1, 0.09);
    }
    return self;
}
@end

// Hairline border + glass sheen + a one-shot light sweep when the panel appears.
@interface SFDecorView : SFPassthroughView
- (void)playSweep;
@end

@implementation SFDecorView {
    CAGradientLayer *_sheen;
    CAShapeLayer *_base;
    CAGradientLayer *_sweep;
    CAShapeLayer *_sweepMask;
}

- (instancetype)initWithFrame:(NSRect)f {
    if ((self = [super initWithFrame:f])) {
        self.wantsLayer = YES;

        _sheen = [CAGradientLayer layer];
        _sheen.colors = @[(__bridge id)SFCG(1, 1, 1, 0.10), (__bridge id)SFCG(1, 1, 1, 0.0)];
        _sheen.startPoint = CGPointMake(0.5, 1.0);
        _sheen.endPoint = CGPointMake(0.5, 0.55);
        _sheen.cornerRadius = kCorner;
        _sheen.masksToBounds = YES;

        _base = [CAShapeLayer layer];
        _base.fillColor = NULL;
        _base.lineWidth = 1.0;
        _base.strokeColor = SFCG(1, 1, 1, 0.16);

        _sweepMask = [CAShapeLayer layer];
        _sweepMask.fillColor = NULL;
        _sweepMask.strokeColor = SFCG(0, 0, 0, 1);
        _sweepMask.lineWidth = 2.5;

        _sweep = [CAGradientLayer layer];
        _sweep.colors = @[(__bridge id)SFCG(1, 1, 1, 0.0),
                          (__bridge id)SFCGFromNSColor([NSColor controlAccentColor], 1.0),
                          (__bridge id)SFCG(1, 1, 1, 0.95),
                          (__bridge id)SFCGFromNSColor([NSColor controlAccentColor], 1.0),
                          (__bridge id)SFCG(1, 1, 1, 0.0)];
        _sweep.locations = @[@0.0, @0.3, @0.5, @0.7, @1.0];
        _sweep.startPoint = CGPointMake(-1.0, 1.0);
        _sweep.endPoint = CGPointMake(0.0, 0.0);
        _sweep.mask = _sweepMask;
        _sweep.opacity = 0.0;

        [self.layer addSublayer:_sheen];
        [self.layer addSublayer:_base];
        [self.layer addSublayer:_sweep];
    }
    return self;
}

- (void)setFrameSize:(NSSize)size {
    [super setFrameSize:size];
    [self updateGeometry];
}

- (void)updateGeometry {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CGRect b = self.bounds;
    CGPathRef path = CGPathCreateWithRoundedRect(CGRectInset(b, 0.5, 0.5), kCorner - 0.5, kCorner - 0.5, NULL);
    _sheen.frame = b;
    _base.frame = b;
    _base.path = path;
    _sweep.frame = b;
    _sweepMask.frame = b;
    _sweepMask.path = path;
    CGPathRelease(path);
    [CATransaction commit];
}

- (void)playSweep {
    [_sweep removeAllAnimations];

    CABasicAnimation *start = [CABasicAnimation animationWithKeyPath:@"startPoint"];
    start.fromValue = [NSValue valueWithPoint:NSMakePoint(-1.0, 1.0)];
    start.toValue = [NSValue valueWithPoint:NSMakePoint(1.0, 1.0)];

    CABasicAnimation *end = [CABasicAnimation animationWithKeyPath:@"endPoint"];
    end.fromValue = [NSValue valueWithPoint:NSMakePoint(0.0, 0.0)];
    end.toValue = [NSValue valueWithPoint:NSMakePoint(2.0, 0.0)];

    CAKeyframeAnimation *fade = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    fade.values = @[@0.0, @1.0, @1.0, @0.0];
    fade.keyTimes = @[@0.0, @0.15, @0.7, @1.0];

    CAAnimationGroup *g = [CAAnimationGroup animation];
    g.animations = @[start, end, fade];
    g.duration = 1.1;
    g.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [_sweep addAnimation:g forKey:@"sweep"];
}
@end

// Panel: borderless, non-activating (so the app you were in keeps its focus),
// but still able to take keyboard input.
@interface SFPanel : NSPanel
@property (nonatomic, copy) BOOL (^keyHandler)(NSEvent *event);
@property (nonatomic, copy) void (^didResignKey)(void);
@end
@implementation SFPanel
- (BOOL)canBecomeKeyWindow  { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
- (NSTimeInterval)animationResizeTime:(NSRect)newFrame { return 0.2; }
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if (self.keyHandler && self.keyHandler(event)) return YES;
    return [super performKeyEquivalent:event];
}
- (void)resignKeyWindow {
    [super resignKeyWindow];
    if (self.didResignKey) self.didResignKey();
}
@end

// Selection pill: accent gradient with an inner highlight.
@interface SFRowView : NSTableRowView
@end
@implementation SFRowView
- (void)drawSelectionInRect:(NSRect)dirtyRect {
    NSRect r = NSInsetRect(self.bounds, 6, 1);
    NSBezierPath *pill = [NSBezierPath bezierPathWithRoundedRect:r xRadius:13 yRadius:13];
    NSColor *accent = [NSColor controlAccentColor];
    NSGradient *g = [[NSGradient alloc] initWithStartingColor:[accent highlightWithLevel:0.18]
                                                  endingColor:[accent shadowWithLevel:0.10]];
    [g drawInBezierPath:pill angle:-90];
    [SFWhite(0.22) setStroke];
    NSBezierPath *rim = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 0.5, 0.5) xRadius:12.5 yRadius:12.5];
    rim.lineWidth = 1.0;
    [rim stroke];
}
@end

@interface SFCell : NSTableCellView
- (void)configureWithItem:(SFItem *)item query:(NSString *)query hint:(NSString *)hint selected:(BOOL)selected;
- (void)setItemSelected:(BOOL)selected;
@end

@implementation SFCell {
    NSImageView *_icon;
    NSTextField *_name;
    NSTextField *_path;
    NSTextField *_hint;
    SFItem *_item;
    NSString *_query;
    BOOL _selected;
}

- (instancetype)initWithFrame:(NSRect)f {
    if ((self = [super initWithFrame:f])) {
        _icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
        _icon.imageScaling = NSImageScaleProportionallyUpOrDown;

        _name = [NSTextField labelWithString:@""];
        _name.lineBreakMode = NSLineBreakByTruncatingTail;

        _path = [NSTextField labelWithString:@""];
        _path.lineBreakMode = NSLineBreakByTruncatingMiddle;
        _path.font = [NSFont systemFontOfSize:11.5];

        _hint = [NSTextField labelWithString:@""];
        _hint.alignment = NSTextAlignmentRight;
        _hint.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightMedium];

        [self addSubview:_icon];
        [self addSubview:_name];
        [self addSubview:_path];
        [self addSubview:_hint];
    }
    return self;
}

- (void)layout {
    [super layout];
    CGFloat w = NSWidth(self.bounds), h = NSHeight(self.bounds);
    _icon.frame = NSMakeRect(16, (h - 34) / 2, 34, 34);
    _hint.frame = NSMakeRect(w - 16 - 44, (h - 16) / 2, 44, 16);
    CGFloat tw = w - 62 - 16 - 50;
    _name.frame = NSMakeRect(62, h / 2 - 1, tw, 20);
    _path.frame = NSMakeRect(62, h / 2 - 18, tw, 15);
}

- (void)configureWithItem:(SFItem *)item query:(NSString *)query hint:(NSString *)hint selected:(BOOL)selected {
    _item = item;
    _query = [query copy];
    _selected = selected;
    _hint.stringValue = hint ?: @"";

    NSImage *icon = [[NSWorkspace sharedWorkspace] iconForFile:item.path];
    icon.size = NSMakeSize(34, 34);
    _icon.image = icon;

    NSString *shortPath = [item.path stringByAbbreviatingWithTildeInPath];
    _path.stringValue = [NSString stringWithFormat:@"%@  —  %@", item.kind, shortPath];
    [self applyStyle];
}

- (void)setItemSelected:(BOOL)selected {
    _selected = selected;
    [self applyStyle];
}

- (void)applyStyle {
    if (_item == nil) return;
    NSColor *primary = _selected ? SFWhite(1.0)  : SFWhite(0.94);
    NSColor *second  = _selected ? SFWhite(0.78) : SFWhite(0.45);
    NSColor *third   = _selected ? SFWhite(0.70) : SFWhite(0.30);

    NSFont *regular = [NSFont systemFontOfSize:15 weight:NSFontWeightMedium];
    NSFont *bold    = [NSFont systemFontOfSize:15 weight:NSFontWeightBold];
    NSMutableAttributedString *s =
        [[NSMutableAttributedString alloc] initWithString:_item.name
                                               attributes:@{ NSFontAttributeName: regular,
                                                             NSForegroundColorAttributeName: primary }];
    if (_query.length > 0) {
        NSRange r = [_item.name rangeOfString:_query options:NSCaseInsensitiveSearch];
        if (r.location != NSNotFound) {
            NSColor *hi = _selected ? SFWhite(1.0) : [NSColor controlAccentColor];
            [s addAttributes:@{ NSFontAttributeName: bold,
                                NSForegroundColorAttributeName: hi } range:r];
        }
    }
    _name.attributedStringValue = s;
    _path.textColor = second;
    _hint.textColor = third;
}
@end

// ── Controller ──────────────────────────────────────────────────────────────
typedef NS_ENUM(NSInteger, SFMode) { SFModeNone, SFModeEmpty, SFModeResults };

@interface SFController : NSObject <NSApplicationDelegate, NSTextFieldDelegate,
                                    NSTableViewDataSource, NSTableViewDelegate>
- (void)togglePanel;
@end

static OSStatus SFHotKeyHandler(EventHandlerCallRef next, EventRef event, void *userData) {
    SFController *c = (__bridge SFController *)userData;
    dispatch_async(dispatch_get_main_queue(), ^{ [c togglePanel]; });
    return noErr;
}

@implementation SFController {
    // UI
    SFPanel *_panel;
    NSVisualEffectView *_container;
    SFDecorView *_decor;
    NSImageView *_searchIcon;
    NSTextField *_field;
    NSView *_statusDot;
    NSTextField *_statusLabel;
    SFDivider *_divider;
    NSScrollView *_scroll;
    NSTableView *_table;
    NSTextField *_emptyLabel;
    SFDivider *_footerDivider;
    NSTextField *_footerLeft;
    NSTextField *_footerRight;
    NSStatusItem *_statusItem;

    // State
    NSArray<SFItem *> *_items;
    NSString *_query;
    BOOL _noResults;
    BOOL _visible;
    BOOL _anchorCentered;
    CGPoint _origAnchor;
    NSUInteger _animToken;
    NSUInteger _layoutToken;

    // Engine (the index is only ever touched on _engine)
    dispatch_queue_t _engine;
    SiftrIndex *_index;
    NSUInteger _searchGen;
    BOOL _indexing;
    NSUInteger _indexCount;

    EventHotKeyRef _hotKeyCmd;
    EventHotKeyRef _hotKeyAlt;
    id _globalMonitor;
    id _localMonitor;
    BOOL _chordArmed;
}

#pragma mark Lifecycle

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    _items = @[];
    _query = @"";
    _engine = dispatch_queue_create("siftr.engine", DISPATCH_QUEUE_SERIAL);

    [self buildMainMenu];
    [self buildStatusItem];
    [self buildPanel];
    [self registerHotKeys];
    [self refreshStatus];
    [self reindex];

    NSLog(@"Siftr running. Menu-bar magnifier = Siftr. Hotkeys: press ⌘+⌥ together (needs Accessibility permission), or ⌥Space.");
    // Open once at launch so you can see it's alive.
    dispatch_async(dispatch_get_main_queue(), ^{ [self showPanel]; });
}

- (void)applicationWillTerminate:(NSNotification *)note {
    if (_hotKeyCmd) UnregisterEventHotKey(_hotKeyCmd);
    if (_hotKeyAlt) UnregisterEventHotKey(_hotKeyAlt);
}

#pragma mark Menus

- (void)buildMainMenu {
    // An accessory app has no visible menu bar, but ⌘C/⌘V/⌘A/⌘Q still need menu items to work.
    NSMenu *main = [[NSMenu alloc] init];

    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    NSMenu *appMenu = [[NSMenu alloc] init];
    [appMenu addItemWithTitle:@"Quit Siftr" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;
    [main addItem:appItem];

    NSMenuItem *editItem = [[NSMenuItem alloc] init];
    NSMenu *edit = [[NSMenu alloc] initWithTitle:@"Edit"];
    [edit addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
    [edit addItem:[NSMenuItem separatorItem]];
    [edit addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [edit addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    editItem.submenu = edit;
    [main addItem:editItem];

    [NSApp setMainMenu:main];
}

- (void)buildStatusItem {
    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSImage *img = [NSImage imageWithSystemSymbolName:@"magnifyingglass" accessibilityDescription:@"Siftr"];
    img.template = YES;
    _statusItem.button.image = img;

    NSMenu *menu = [[NSMenu alloc] init];
    NSMenuItem *open = [menu addItemWithTitle:@"Open Siftr" action:@selector(togglePanel) keyEquivalent:@""];
    open.target = self;
    NSMenuItem *re = [menu addItemWithTitle:@"Re-index Files" action:@selector(reindex) keyEquivalent:@""];
    re.target = self;
    NSMenuItem *login = [menu addItemWithTitle:@"Launch at Login" action:@selector(toggleLaunchAtLogin:) keyEquivalent:@""];
    login.target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Quit Siftr" action:@selector(terminate:) keyEquivalent:@"q"];
    _statusItem.menu = menu;
}

#pragma mark Launch at login (macOS 13+, only works from a .app bundle)

- (void)toggleLaunchAtLogin:(NSMenuItem *)item {
    if (@available(macOS 13.0, *)) {
        SMAppService *svc = [SMAppService mainAppService];
        NSError *err = nil;
        if (svc.status == SMAppServiceStatusEnabled) [svc unregisterAndReturnError:&err];
        else [svc registerAndReturnError:&err];
        if (err) NSLog(@"Siftr: launch-at-login change failed: %@", err);
    }
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(toggleLaunchAtLogin:)) {
        if (@available(macOS 13.0, *)) {
            item.state = ([SMAppService mainAppService].status == SMAppServiceStatusEnabled) ? NSControlStateValueOn : NSControlStateValueOff;
            return YES;
        }
        return NO;
    }
    return YES;
}

#pragma mark Hotkeys

- (void)registerHotKeys {
    EventTypeSpec spec = { kEventClassKeyboard, kEventHotKeyPressed };
    InstallApplicationEventHandler(&SFHotKeyHandler, 1, &spec, (__bridge void *)self, NULL);

    // ⌘+⌥ chord (modifier-only, so it can't use RegisterEventHotKey). Watches modifier keys globally;
    // macOS requires Accessibility / Input Monitoring permission for that.
    NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
    BOOL trusted = AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
    if (!CGPreflightListenEventAccess()) CGRequestListenEventAccess();
    NSLog(@"Siftr: Accessibility trusted = %d (needed for the ⌘+⌥ shortcut; grant it to your terminal app, then relaunch)", trusted);

    __weak SFController *ws = self;
    NSEventMask mask = NSEventMaskFlagsChanged | NSEventMaskKeyDown;
    _globalMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:mask handler:^(NSEvent *e) {
        [ws handleModifierEvent:e];
    }];
    _localMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent *(NSEvent *e) {
        [ws handleModifierEvent:e];
        return e;
    }];

    EventHotKeyID altID = { 0x53465452, 2 };
    OSStatus s2 = RegisterEventHotKey(kVK_Space, optionKey, altID, GetApplicationEventTarget(), 0, &_hotKeyAlt);
    if (s2 != noErr) NSLog(@"Siftr: could not claim ⌥Space (status %d).", (int)s2);
}

// Fires when you press ⌘ and ⌥ together and release them without touching any other key.
- (void)handleModifierEvent:(NSEvent *)e {
    if (e.type == NSEventTypeKeyDown) { _chordArmed = NO; return; }   // part of some other shortcut
    NSEventModifierFlags relevant = NSEventModifierFlagCommand | NSEventModifierFlagOption |
                                    NSEventModifierFlagControl | NSEventModifierFlagShift;
    NSEventModifierFlags want = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    NSEventModifierFlags m = e.modifierFlags & relevant;
    if (m == want) {
        _chordArmed = YES;
    } else if (_chordArmed && (m & want) != want) {
        _chordArmed = NO;
        [self togglePanel];
    }
}

#pragma mark Panel construction

- (void)buildPanel {
    NSRect frame = NSMakeRect(0, 0, kPanelWidth, kFieldHeight);

    _panel = [[SFPanel alloc] initWithContentRect:frame
                                        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                          backing:NSBackingStoreBuffered
                                            defer:NO];
    _panel.level = NSPopUpMenuWindowLevel;
    _panel.opaque = NO;
    _panel.backgroundColor = [NSColor clearColor];
    _panel.hasShadow = YES;
    _panel.movableByWindowBackground = YES;
    _panel.hidesOnDeactivate = NO;
    _panel.releasedWhenClosed = NO;
    _panel.animationBehavior = NSWindowAnimationBehaviorNone;
    _panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    _panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                NSWindowCollectionBehaviorFullScreenAuxiliary |
                                NSWindowCollectionBehaviorIgnoresCycle;

    __weak SFController *weakSelf = self;
    _panel.didResignKey = ^{ [weakSelf hidePanel]; };
    _panel.keyHandler = ^BOOL(NSEvent *e) { return [weakSelf handleKeyEquivalent:e]; };

    NSView *content = [[NSView alloc] initWithFrame:frame];
    content.wantsLayer = YES;
    _panel.contentView = content;

    // Frosted glass, masked to a rounded rect (so the window shadow follows the shape too).
    _container = [[NSVisualEffectView alloc] initWithFrame:frame];
    _container.material = NSVisualEffectMaterialHUDWindow;
    _container.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    _container.state = NSVisualEffectStateActive;
    _container.wantsLayer = YES;
    _container.autoresizesSubviews = NO;
    _container.autoresizingMask = NSViewMinYMargin;   // stay pinned to the top while the window resizes
    _container.maskImage = [self roundedMaskImage];
    [content addSubview:_container];

    // Search icon
    _searchIcon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    NSImage *mag = [NSImage imageWithSystemSymbolName:@"magnifyingglass" accessibilityDescription:nil];
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:22 weight:NSFontWeightLight];
    _searchIcon.image = [mag imageWithSymbolConfiguration:cfg];
    _searchIcon.contentTintColor = SFWhite(0.55);
    [_container addSubview:_searchIcon];

    // Text field
    _field = [[NSTextField alloc] initWithFrame:NSZeroRect];
    _field.bordered = NO;
    _field.bezeled = NO;
    _field.drawsBackground = NO;
    _field.focusRingType = NSFocusRingTypeNone;
    _field.font = [NSFont systemFontOfSize:28 weight:NSFontWeightLight];
    _field.textColor = SFWhite(0.96);
    _field.cell.usesSingleLineMode = YES;
    _field.cell.scrollable = YES;
    _field.placeholderAttributedString =
        [[NSAttributedString alloc] initWithString:@"Search files, contents & apps"
                                        attributes:@{ NSFontAttributeName: [NSFont systemFontOfSize:28 weight:NSFontWeightLight],
                                                      NSForegroundColorAttributeName: SFWhite(0.28) }];
    _field.delegate = self;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(controlTextDidChange:)
                                                 name:NSControlTextDidChangeNotification
                                               object:_field];
    [_container addSubview:_field];

    // Index status (dot + label)
    _statusDot = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 7, 7)];
    _statusDot.wantsLayer = YES;
    _statusDot.layer.cornerRadius = 3.5;
    [_container addSubview:_statusDot];

    _statusLabel = [NSTextField labelWithString:@""];
    _statusLabel.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    _statusLabel.textColor = SFWhite(0.38);
    _statusLabel.alignment = NSTextAlignmentRight;
    [_container addSubview:_statusLabel];

    _divider = [[SFDivider alloc] initWithFrame:NSZeroRect];
    [_container addSubview:_divider];

    // Results table
    _table = [[NSTableView alloc] initWithFrame:NSZeroRect];
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"main"];
    col.resizingMask = NSTableColumnAutoresizingMask;
    [_table addTableColumn:col];
    _table.headerView = nil;
    _table.rowHeight = kRowHeight - 2;
    _table.intercellSpacing = NSMakeSize(0, 2);
    _table.backgroundColor = [NSColor clearColor];
    _table.style = NSTableViewStylePlain;
    _table.selectionHighlightStyle = NSTableViewSelectionHighlightStyleRegular;
    _table.allowsMultipleSelection = NO;
    _table.allowsEmptySelection = NO;
    _table.focusRingType = NSFocusRingTypeNone;
    _table.refusesFirstResponder = YES;        // keep the cursor in the search field
    _table.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    _table.dataSource = self;
    _table.delegate = self;
    _table.target = self;
    _table.action = @selector(rowClicked:);

    _scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    _scroll.drawsBackground = NO;
    _scroll.hasVerticalScroller = YES;
    _scroll.autohidesScrollers = YES;
    _scroll.scrollerStyle = NSScrollerStyleOverlay;
    _scroll.borderType = NSNoBorder;
    _scroll.documentView = _table;
    _scroll.hidden = YES;
    [_container addSubview:_scroll];

    _emptyLabel = [NSTextField labelWithString:@""];
    _emptyLabel.font = [NSFont systemFontOfSize:14 weight:NSFontWeightRegular];
    _emptyLabel.textColor = SFWhite(0.42);
    _emptyLabel.alignment = NSTextAlignmentCenter;
    _emptyLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _emptyLabel.hidden = YES;
    [_container addSubview:_emptyLabel];

    // Footer
    _footerDivider = [[SFDivider alloc] initWithFrame:NSZeroRect];
    _footerDivider.hidden = YES;
    [_container addSubview:_footerDivider];

    NSFont *small = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    _footerLeft = [NSTextField labelWithString:@"↩ Open     ⌘↩ Reveal     ⌥↩ Copy path     ⎋ Close"];
    _footerLeft.font = small;
    _footerLeft.textColor = SFWhite(0.34);
    _footerLeft.hidden = YES;
    [_container addSubview:_footerLeft];

    _footerRight = [NSTextField labelWithString:@""];
    _footerRight.font = small;
    _footerRight.textColor = SFWhite(0.34);
    _footerRight.alignment = NSTextAlignmentRight;
    _footerRight.hidden = YES;
    [_container addSubview:_footerRight];

    // Border / sheen on top of everything (ignores mouse)
    _decor = [[SFDecorView alloc] initWithFrame:NSZeroRect];
    [_container addSubview:_decor];

    [self updateLayoutAnimated:NO];
}

- (NSImage *)roundedMaskImage {
    CGFloat edge = kCorner * 2 + 1;
    NSImage *mask = [NSImage imageWithSize:NSMakeSize(edge, edge) flipped:NO drawingHandler:^BOOL(NSRect r) {
        [[NSColor blackColor] set];
        [[NSBezierPath bezierPathWithRoundedRect:r xRadius:kCorner yRadius:kCorner] fill];
        return YES;
    }];
    mask.capInsets = NSEdgeInsetsMake(kCorner, kCorner, kCorner, kCorner);
    mask.resizingMode = NSImageResizingModeStretch;
    return mask;
}

#pragma mark Layout (top-anchored; the window grows downward)

- (void)updateLayoutAnimated:(BOOL)animated {
    NSUInteger n = _items.count;
    SFMode mode = n > 0 ? SFModeResults : (_noResults ? SFModeEmpty : SFModeNone);
    NSUInteger rows = MIN(n, kMaxVisibleRows);

    CGFloat areaH = 0, footerH = 0;
    if (mode == SFModeResults) { areaH = rows * kRowHeight + 12; footerH = kFooterHeight; }
    if (mode == SFModeEmpty)   { areaH = kEmptyHeight; }

    CGFloat areaTop = kFieldHeight + 1;
    CGFloat total = (mode == SFModeNone) ? kFieldHeight : areaTop + areaH + footerH;

    CGFloat contentH = NSHeight(_panel.contentView.bounds);
    CGFloat H = MAX(total, contentH);   // during a shrink the container stays tall until the window catches up

    [self restoreAnchor];
    _container.frame = NSMakeRect(0, contentH - H, kPanelWidth, H);
    [self layoutSubviewsHeight:H mode:mode areaTop:areaTop areaH:areaH footerH:footerH rows:rows];

    NSRect wf = _panel.frame;
    NSRect target = NSMakeRect(wf.origin.x, NSMaxY(wf) - total, kPanelWidth, total);
    NSUInteger token = ++_layoutToken;

    void (^settle)(void) = ^{
        if (token != self->_layoutToken) return;
        CGFloat ch = NSHeight(self->_panel.contentView.bounds);
        [self restoreAnchor];
        self->_container.frame = NSMakeRect(0, ch - total, kPanelWidth, total);
        [self layoutSubviewsHeight:total mode:mode areaTop:areaTop areaH:areaH footerH:footerH rows:rows];
        [self->_panel invalidateShadow];
    };

    if (!animated || !_visible || NSEqualRects(wf, target)) {
        [_panel setFrame:target display:YES];
        settle();
        return;
    }

    [_panel setFrame:target display:YES animate:YES];   // standard AppKit resize animation (see animationResizeTime:)
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), settle);
}

- (void)layoutSubviewsHeight:(CGFloat)H mode:(SFMode)mode areaTop:(CGFloat)areaTop
                       areaH:(CGFloat)areaH footerH:(CGFloat)footerH rows:(NSUInteger)rows {
    CGFloat W = kPanelWidth;
    CGFloat (^Y)(CGFloat, CGFloat) = ^CGFloat(CGFloat top, CGFloat h) { return H - top - h; };

    // Header row
    _searchIcon.frame = NSMakeRect(24, Y((kFieldHeight - 26) / 2, 26), 26, 26);

    CGFloat labelW = ceil(_statusLabel.intrinsicContentSize.width) + 2;
    CGFloat labelX = W - 24 - labelW;
    _statusLabel.frame = NSMakeRect(labelX, Y((kFieldHeight - 16) / 2, 16), labelW, 16);
    _statusDot.frame = NSMakeRect(labelX - 13, Y((kFieldHeight - 7) / 2, 7), 7, 7);
    CGFloat fieldX = 64;
    _field.frame = NSMakeRect(fieldX, Y((kFieldHeight - 40) / 2, 40), labelX - 22 - fieldX, 40);

    // Body
    BOOL hasBody = (mode != SFModeNone);
    _divider.hidden = !hasBody;
    _divider.frame = NSMakeRect(18, Y(kFieldHeight, 1), W - 36, 1);

    _scroll.hidden = (mode != SFModeResults);
    _table.tableColumns.firstObject.width = W - 16;
    _scroll.frame = NSMakeRect(8, Y(areaTop + 6, rows * kRowHeight), W - 16, rows * kRowHeight);

    _emptyLabel.hidden = (mode != SFModeEmpty);
    _emptyLabel.frame = NSMakeRect(24, Y(areaTop + (areaH - 20) / 2, 20), W - 48, 20);

    BOOL hasFooter = (mode == SFModeResults);
    _footerDivider.hidden = !hasFooter;
    _footerLeft.hidden = !hasFooter;
    _footerRight.hidden = !hasFooter;
    CGFloat footerTop = areaTop + areaH;
    _footerDivider.frame = NSMakeRect(18, Y(footerTop, 1), W - 36, 1);
    _footerLeft.frame = NSMakeRect(22, Y(footerTop + (footerH - 14) / 2, 14), 400, 14);
    _footerRight.frame = NSMakeRect(W - 22 - 160, Y(footerTop + (footerH - 14) / 2, 14), 160, 14);

    _decor.frame = NSMakeRect(0, 0, W, H);
}

#pragma mark Show / hide with animation

- (void)togglePanel {
    if (_visible && _panel.isKeyWindow) [self hidePanel];
    else [self showPanel];
}

- (void)centerAnchor {
    if (_anchorCentered) return;
    CALayer *l = _container.layer;
    _origAnchor = l.anchorPoint;
    NSRect f = _container.frame;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    l.anchorPoint = CGPointMake(0.5, 0.5);
    l.position = CGPointMake(NSMidX(f), NSMidY(f));
    [CATransaction commit];
    _anchorCentered = YES;
}

- (void)restoreAnchor {
    if (!_anchorCentered) return;
    CALayer *l = _container.layer;
    NSRect f = _container.frame;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [l removeAllAnimations];
    l.transform = CATransform3DIdentity;
    l.anchorPoint = _origAnchor;
    l.position = CGPointMake(f.origin.x + _origAnchor.x * f.size.width,
                             f.origin.y + _origAnchor.y * f.size.height);
    [CATransaction commit];
    _anchorCentered = NO;
}

- (NSScreen *)screenUnderMouse {
    NSPoint m = [NSEvent mouseLocation];
    for (NSScreen *s in [NSScreen screens]) {
        if (NSMouseInRect(m, s.frame, NO)) return s;
    }
    return [NSScreen mainScreen];
}

- (void)showPanel {
    if (_visible) { [_panel makeKeyAndOrderFront:nil]; [_panel makeFirstResponder:_field]; return; }
    _visible = YES;
    NSUInteger token = ++_animToken;

    // Fresh state
    _field.stringValue = @"";
    _query = @"";
    _items = @[];
    _noResults = NO;
    __atomic_add_fetch(&_searchGen, 1, __ATOMIC_RELAXED);
    [_table reloadData];
    [self restoreAnchor];

    // Position: horizontally centred on the screen under the cursor, upper third.
    NSRect vis = [self screenUnderMouse].visibleFrame;
    CGFloat x = NSMidX(vis) - kPanelWidth / 2;
    CGFloat top = NSMaxY(vis) - NSHeight(vis) * 0.20;
    [_panel setFrame:NSMakeRect(x, top - kFieldHeight, kPanelWidth, kFieldHeight) display:NO];
    [self updateLayoutAnimated:NO];

    _panel.alphaValue = 0.0;
    [NSApp activateIgnoringOtherApps:YES];
    [_panel makeKeyAndOrderFront:nil];
    [_panel makeFirstResponder:_field];
    NSTextView *editor = (NSTextView *)[_panel fieldEditor:YES forObject:_field];
    editor.insertionPointColor = [NSColor controlAccentColor];

    // Spring: slide up + scale in around the centre.
    [self centerAnchor];
    CALayer *layer = _container.layer;
    CATransform3D from = CATransform3DScale(CATransform3DMakeTranslation(0, -18, 0), 0.92, 0.92, 1.0);

    CASpringAnimation *spring = [CASpringAnimation animationWithKeyPath:@"transform"];
    spring.fromValue = [NSValue valueWithCATransform3D:from];
    spring.toValue = [NSValue valueWithCATransform3D:CATransform3DIdentity];
    spring.mass = 1.0;
    spring.stiffness = 420.0;
    spring.damping = 24.0;
    spring.initialVelocity = 0.0;
    spring.duration = spring.settlingDuration;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.transform = CATransform3DIdentity;
    [CATransaction commit];
    [layer addAnimation:spring forKey:@"appear"];

    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.16;
        ctx.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        [[self->_panel animator] setAlphaValue:1.0];
    } completionHandler:nil];

    [_decor playSweep];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((spring.duration + 0.05) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (token == self->_animToken && self->_visible) [self restoreAnchor];
    });
}

- (void)hidePanel {
    if (!_visible) return;
    _visible = NO;
    NSUInteger token = ++_animToken;
    __atomic_add_fetch(&_searchGen, 1, __ATOMIC_RELAXED);

    [self centerAnchor];
    CALayer *layer = _container.layer;
    CATransform3D to = CATransform3DScale(CATransform3DMakeTranslation(0, -8, 0), 0.965, 0.965, 1.0);
    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"transform"];
    a.fromValue = [NSValue valueWithCATransform3D:layer.transform];
    a.toValue = [NSValue valueWithCATransform3D:to];
    a.duration = 0.14;
    a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
    a.fillMode = kCAFillModeForwards;
    a.removedOnCompletion = NO;
    [layer addAnimation:a forKey:@"disappear"];

    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.14;
        ctx.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
        [[self->_panel animator] setAlphaValue:0.0];
    } completionHandler:^{
        if (token != self->_animToken || self->_visible) return;   // re-opened mid-fade
        [self->_panel orderOut:nil];
        [NSApp hide:nil];   // hand focus back to the app you were in
        [self restoreAnchor];
        self->_panel.alphaValue = 1.0;
    }];
}

#pragma mark Indexing

- (void)reindex {
    if (_indexing) return;
    _indexing = YES;
    [self refreshStatus];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        // Phase 1: apps only (fast) so search works almost immediately.
        // Phase 2: apps + your home folder.
        NSArray<NSArray<NSString *> *> *phases = @[
            @[@"/Applications", @"/System/Applications"],
            @[@"/Applications", @"/System/Applications", NSHomeDirectory()]
        ];
        for (NSUInteger p = 0; p < phases.count; p++) {
            SiftrIndex *fresh = calloc(1, sizeof(SiftrIndex));
            if (fresh == NULL) break;
            siftr_index_init(fresh);
            for (NSString *root in phases[p]) {
                SiftrCrawlStats stats;
                siftr_crawl(fresh, root.fileSystemRepresentation, &stats);   // partial failures are fine
            }
            BOOL last = (p == phases.count - 1);
            dispatch_async(self->_engine, ^{
                SiftrIndex *old = self->_index;
                self->_index = fresh;
                size_t count = fresh->count;
                if (old != NULL) { siftr_index_free(old); free(old); }
                dispatch_async(dispatch_get_main_queue(), ^{
                    self->_indexCount = (NSUInteger)count;
                    if (last) self->_indexing = NO;
                    [self refreshStatus];
                    if (self->_query.length > 0) [self runSearch];
                });
            });
        }
    });
}

- (void)refreshStatus {
    NSString *text;
    CGColorRef dot;
    if (_indexing) {
        text = _indexCount == 0 ? @"Indexing…" : [NSString stringWithFormat:@"%@ items · refreshing",
                [NSNumberFormatter localizedStringFromNumber:@(_indexCount) numberStyle:NSNumberFormatterDecimalStyle]];
        dot = SFCG(1.0, 0.72, 0.20, 1.0);
    } else {
        text = [NSString stringWithFormat:@"%@ items",
                [NSNumberFormatter localizedStringFromNumber:@(_indexCount) numberStyle:NSNumberFormatterDecimalStyle]];
        dot = SFCG(0.30, 0.85, 0.50, 1.0);
    }
    _statusLabel.stringValue = text;
    _statusDot.layer.backgroundColor = dot;

    [_statusDot.layer removeAnimationForKey:@"pulse"];
    if (_indexing) {
        CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"opacity"];
        pulse.fromValue = @1.0;
        pulse.toValue = @0.25;
        pulse.duration = 0.7;
        pulse.autoreverses = YES;
        pulse.repeatCount = HUGE_VALF;
        pulse.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [_statusDot.layer addAnimation:pulse forKey:@"pulse"];
    }
    if (_panel != nil) [self updateLayoutAnimated:NO];
}

#pragma mark Searching

- (void)controlTextDidChange:(NSNotification *)note {
    NSString *q = [_field.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if ([q isEqualToString:_query]) return;
    _query = [q copy];
    [self runSearch];
}

- (void)runSearch {
    NSString *q = [_query copy];
    NSUInteger gen = __atomic_add_fetch(&_searchGen, 1, __ATOMIC_RELAXED);

    if (q.length == 0) {
        _noResults = NO;
        [self presentItems:@[]];
        return;
    }

    NSLog(@"Siftr: typed \"%@\" (index ready: %d, %lu items)", q, !_indexing || _indexCount > 0, (unsigned long)_indexCount);
    dispatch_async(_engine, ^{
        if (gen != __atomic_load_n(&self->_searchGen, __ATOMIC_RELAXED)) return;   // already stale
        NSArray<SFItem *> *items = [self queryIndex:q];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gen != __atomic_load_n(&self->_searchGen, __ATOMIC_RELAXED)) return;
            self->_noResults = (items.count == 0);
            [self presentItems:items];
        });
    });
}

// Runs on _engine. Wraps siftr_search(), then re-ranks the top of its output:
// apps first, hidden/bundle-internal paths dropped, "~/Library" demoted, shallow paths preferred.
- (NSArray<SFItem *> *)queryIndex:(NSString *)q {
    if (_index == NULL || _index->count == 0) return @[];

    SiftrResult *res = NULL;
    size_t n = 0;
    int rc = siftr_search(_index, q.UTF8String, &res, &n);
    NSLog(@"Siftr: search \"%@\" -> rc=%d, %zu raw matches in %zu indexed items", q, rc, n, _index->count);
    if (rc != 0 || n == 0) {
        free(res);
        return @[];
    }

    const char *home = NSHomeDirectory().fileSystemRepresentation;
    size_t homeLen = strlen(home);

    NSMutableArray<SFItem *> *cands = [NSMutableArray arrayWithCapacity:kCandidatePool];
    for (size_t i = 0; i < n && cands.count < kCandidatePool; i++) {
        const SiftrFile *f = &_index->files[res[i].index];
        if (SFIsNoise(f->path)) continue;
        NSString *name = [NSString stringWithUTF8String:f->name];
        NSString *path = [NSString stringWithUTF8String:f->path];
        if (name == nil || path == nil) continue;

        SFItem *it = [[SFItem alloc] init];
        it.name = name;
        it.path = path;
        it.isDirectory = f->is_directory != 0;
        it.score = SFAdjustedScore(f, res[i].score, home, homeLen);
        it.kind = SFKind(name, it.isDirectory, f->size);
        if (res[i].content_score > 0 && f->content != NULL) {
            NSString *snippet = SFContentSnippet(f->content, f->content_length, q);
            if (snippet.length > 0) {
                it.kind = [NSString stringWithFormat:@"Match · %@", snippet];
            }
        }
        [cands addObject:it];
    }
    free(res);

    [cands sortUsingComparator:^NSComparisonResult(SFItem *a, SFItem *b) {
        if (a.score != b.score) return a.score > b.score ? NSOrderedAscending : NSOrderedDescending;
        if (a.path.length != b.path.length) return a.path.length < b.path.length ? NSOrderedAscending : NSOrderedDescending;
        return NSOrderedSame;
    }];

    if (cands.count > kMaxResults) [cands removeObjectsInRange:NSMakeRange(kMaxResults, cands.count - kMaxResults)];
    return cands;
}

- (void)presentItems:(NSArray<SFItem *> *)items {
    BOOL wasEmpty = (_items.count == 0);
    _items = items;
    [_table reloadData];

    if (items.count > 0) {
        [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
        [_table scrollRowToVisible:0];
        _footerRight.stringValue = [NSString stringWithFormat:@"%lu result%@", (unsigned long)items.count,
                                    items.count == 1 ? @"" : @"s"];
    }
    if (_noResults) {
        _emptyLabel.stringValue = (_indexing && _indexCount == 0)
            ? @"Still indexing your files…"
            : [NSString stringWithFormat:@"No results for “%@”  ·  %lu items indexed", _query, (unsigned long)_indexCount];
    }

    [self updateLayoutAnimated:YES];
    if (wasEmpty && items.count > 0) [self staggerRows];
}

- (void)staggerRows {
    __block NSInteger order = 0;
    [_table enumerateAvailableRowViewsUsingBlock:^(NSTableRowView *rv, NSInteger row) {
        rv.alphaValue = 0.0;
        NSTimeInterval delay = 0.03 + 0.028 * (order++);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
                ctx.duration = 0.22;
                rv.animator.alphaValue = 1.0;
            } completionHandler:nil];
        });
    }];
}

#pragma mark Table

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv { return (NSInteger)_items.count; }

- (NSTableRowView *)tableView:(NSTableView *)tv rowViewForRow:(NSInteger)row {
    return [[SFRowView alloc] init];
}

- (NSView *)tableView:(NSTableView *)tv viewForTableColumn:(NSTableColumn *)col row:(NSInteger)row {
    SFCell *cell = [tv makeViewWithIdentifier:@"cell" owner:self];
    if (cell == nil) {
        cell = [[SFCell alloc] initWithFrame:NSMakeRect(0, 0, 100, kRowHeight - 2)];
        cell.identifier = @"cell";
    }
    NSString *hint = row < 9 ? [NSString stringWithFormat:@"⌘%ld", (long)row + 1] : @"";
    [cell configureWithItem:_items[(NSUInteger)row] query:_query hint:hint selected:(row == tv.selectedRow)];
    return cell;
}

- (void)tableViewSelectionDidChange:(NSNotification *)note {
    [_table enumerateAvailableRowViewsUsingBlock:^(NSTableRowView *rv, NSInteger row) {
        NSView *v = [rv viewAtColumn:0];
        if ([v isKindOfClass:[SFCell class]]) {
            [(SFCell *)v setItemSelected:(row == self->_table.selectedRow)];
        }
    }];
}

- (void)rowClicked:(id)sender {
    NSInteger row = _table.clickedRow;
    if (row >= 0 && (NSUInteger)row < _items.count) [self activateItem:_items[(NSUInteger)row] mode:0];
}

#pragma mark Keyboard

- (void)moveSelectionBy:(NSInteger)delta {
    if (_items.count == 0) return;
    NSInteger cur = _table.selectedRow < 0 ? 0 : _table.selectedRow;
    NSInteger next = MAX(0, MIN((NSInteger)_items.count - 1, cur + delta));
    [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)next] byExtendingSelection:NO];
    [_table scrollRowToVisible:next];
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)tv doCommandBySelector:(SEL)sel {
    if (sel == @selector(moveDown:) || sel == @selector(insertTab:)) { [self moveSelectionBy:1]; return YES; }
    if (sel == @selector(moveUp:) || sel == @selector(insertBacktab:)) { [self moveSelectionBy:-1]; return YES; }
    if (sel == @selector(insertNewline:)) {
        [self openSelectedWithModifiers:[NSEvent modifierFlags]];
        return YES;
    }
    if (sel == @selector(cancelOperation:)) { [self hidePanel]; return YES; }
    return NO;
}

- (BOOL)handleKeyEquivalent:(NSEvent *)e {
    NSEventModifierFlags mods = e.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;

    if ((e.keyCode == kVK_Return || e.keyCode == kVK_ANSI_KeypadEnter) &&
        (mods & (NSEventModifierFlagCommand | NSEventModifierFlagOption))) {
        [self openSelectedWithModifiers:mods];
        return YES;
    }
    if (mods == NSEventModifierFlagCommand) {
        NSString *c = e.charactersIgnoringModifiers;
        if (c.length == 1) {
            unichar ch = [c characterAtIndex:0];
            if (ch >= '1' && ch <= '9') {
                NSUInteger idx = (NSUInteger)(ch - '1');
                if (idx < _items.count) { [self activateItem:_items[idx] mode:0]; return YES; }
            }
        }
    }
    return NO;
}

- (void)openSelectedWithModifiers:(NSEventModifierFlags)mods {
    NSInteger row = _table.selectedRow;
    if (row < 0 || (NSUInteger)row >= _items.count) return;
    int mode = 0;                                                  // open
    if (mods & NSEventModifierFlagCommand) mode = 1;               // reveal
    else if (mods & NSEventModifierFlagOption) mode = 2;           // copy path
    [self activateItem:_items[(NSUInteger)row] mode:mode];
}

- (void)activateItem:(SFItem *)item mode:(int)mode {
    NSURL *url = [NSURL fileURLWithPath:item.path];
    [self hidePanel];
    switch (mode) {
        case 1:
            [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[url]];
            break;
        case 2: {
            NSPasteboard *pb = [NSPasteboard generalPasteboard];
            [pb clearContents];
            [pb setString:item.path forType:NSPasteboardTypeString];
            break;
        }
        default:
            [[NSWorkspace sharedWorkspace] openURL:url];
            break;
    }
}
@end

// ── Entry point ─────────────────────────────────────────────────────────────
// Headless self-test:  ./build/siftr --search <query> [root]
// Crawls (apps + home, or just [root]), searches, prints timings and the top hits. No UI.
static int SFRunCLISearch(int argc, const char *argv[]) {
    const char *query = argv[2];
    SiftrIndex index;
    siftr_index_init(&index);

    NSArray<NSString *> *roots = (argc >= 4)
        ? @[[NSString stringWithUTF8String:argv[3]]]
        : @[@"/Applications", @"/System/Applications", NSHomeDirectory()];

    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    for (NSString *root in roots) {
        SiftrCrawlStats st;
        int rc = siftr_crawl(&index, root.fileSystemRepresentation, &st);
        printf("crawl %s rc=%d files=%zu dirs=%zu skipped=%zu errors=%zu\n", root.UTF8String, rc,
               st.files_indexed, st.directories_indexed, st.entries_skipped, st.errors_encountered);
    }
    printf("indexed %zu items in %.2fs\n", index.count, CFAbsoluteTimeGetCurrent() - t0);

    SiftrResult *res = NULL;
    size_t n = 0;
    CFAbsoluteTime t1 = CFAbsoluteTimeGetCurrent();
    int rc = siftr_search(&index, query, &res, &n);
    printf("search \"%s\" rc=%d -> %zu matches in %.3fs\n", query, rc, n, CFAbsoluteTimeGetCurrent() - t1);
    for (size_t i = 0; i < n && i < 10; i++) {
        printf("  %4d  %s\n", res[i].score, index.files[res[i].index].path);
    }
    free(res);
    siftr_index_free(&index);
    return 0;
}

int main(int argc, const char *argv[]) {
    if (argc >= 3 && strcmp(argv[1], "--search") == 0) {
        @autoreleasepool { return SFRunCLISearch(argc, argv); }
    }
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        SFController *controller = [[SFController alloc] init];
        app.delegate = controller;
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];   // no Dock icon
        [app run];
    }
    return 0;
}