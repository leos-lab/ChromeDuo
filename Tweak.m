// ChromeDuo: iPhone Duo layout for Google Chrome (com.google.chrome.ios).
//
// Built against Chrome 160.8195.43 with the "chrome-next-ia" flag disabled
// and the address bar set to Bottom (Settings > Address Bar).
//
// Layouts:
//   * Rail: Duo shows its bars vertically (outer display; inner display in
//     landscape). Liquid Glass controls on the right edge: Back/Forward,
//     Reload, Share at the top; New tab/Tabs/Menu at the bottom.
//   * Top bar: inner display in portrait (hinge open, bars horizontal).
//     The same controls in a row beside the status bar at the top, and no
//     tab strip.
//   In both, Chrome's bottom button row is hidden (Chrome's own "vertical
//   sidebar" mode) and the bottom address bar becomes a floating glass pill
//   sized like Safari's on the folded Duo, shrinking to a domain-only pill
//   while scrolling down. The controls drive Chrome's own (hidden) toolbar
//   buttons, so taps, long-press history menus and enabled states are
//   Chrome's.
//
// Needs iOS 27.1+, and Chrome built with (or patched by patch-ipa.sh to)
// an SDK of 27.1 or later: before that, iOS runs Chrome in iPhone
// compatibility mode on Duo and nothing here changes the layout. Uses only the
// Objective-C runtime (no Substrate/ElleKit), so it works from
// /Library/MobileSubstrate on a jailbreak and injected into an IPA.

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/log.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <mach/mach.h>

static os_log_t CDLog;
#define CDDebug(fmt, ...) os_log(CDLog, "ChromeDuo: " fmt, ##__VA_ARGS__)

#pragma mark - Runtime helpers

static void CDHook(NSString *className, SEL sel, id (^makeBlock)(IMP orig)) {
    Class cls = NSClassFromString(className);
    Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (!m) {
        CDDebug("missing -[%{public}@ %{public}s]", className, sel_getName(sel));
        return;
    }
    IMP orig = method_getImplementation(m);
    IMP repl = imp_implementationWithBlock(makeBlock(orig));
    // Add on the class itself so an inherited implementation isn't changed
    // for sibling classes.
    if (!class_addMethod(cls, sel, repl, method_getTypeEncoding(m))) method_setImplementation(m, repl);
}

static id CDGet(id obj, NSString *key) {
    SEL sel = NSSelectorFromString(key);
    return [obj respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(obj, sel) : nil;
}

static id CDIvar(id obj, const char *name) {
    if (!obj) return nil;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    return iv ? object_getIvar(obj, iv) : nil;
}

static BOOL CDIvarBool(id obj, const char *name) {
    Ivar iv = obj ? class_getInstanceVariable(object_getClass(obj), name) : NULL;
    return iv ? *(BOOL *)((uint8_t *)(__bridge void *)obj + ivar_getOffset(iv)) : NO;
}

static UIViewController *CDOwningViewController(UIView *view) {
    UIResponder *r = view;
    while (r && ![r isKindOfClass:[UIViewController class]]) r = r.nextResponder;
    return (UIViewController *)r;
}

static UIView *CDFindView(UIView *root, Class cls) {
    if (!root || !cls) return nil;
    if ([root isKindOfClass:cls]) return root;
    for (UIView *sub in root.subviews) {
        UIView *found = CDFindView(sub, cls);
        if (found) return found;
    }
    return nil;
}

static UIView *CDFindViewWithId(UIView *root, NSString *identifier) {
    if (!root) return nil;
    if ([root.accessibilityIdentifier isEqualToString:identifier]) return root;
    for (UIView *sub in root.subviews) {
        UIView *found = CDFindViewWithId(sub, identifier);
        if (found) return found;
    }
    return nil;
}

#pragma mark - Settings store

// Everything here is on by default: the tweak as it ships. ChromeDuo
// settings (Chrome > ... > Settings) changes them; they live in Chrome's own
// defaults under "ChromeDuo.".
static NSString *const kCDPrefsChanged = @"ChromeDuoPrefsChanged";
static NSString *const kCDPrefEnabled = @"enabled";
static NSString *const kCDPrefRailFolded = @"railFolded";
static NSString *const kCDPrefRailUnfolded = @"railUnfolded";
static NSString *const kCDPrefTopBar = @"topBar";
static NSString *const kCDPrefAutoHideNav = @"autoHideBackForward";
static NSString *const kCDPrefReload = @"showReload";
static NSString *const kCDPrefNewTab = @"showNewTab";
static NSString *const kCDPrefGemini = @"showGemini";
static NSString *const kCDPrefShortDomain = @"shortDomain";
static NSString *const kCDPrefPillProgress = @"progressInPill";
static NSString *const kCDPrefGlassMenu = @"glassMenu";
static NSString *const kCDPrefTallMenu = @"tallMenu";
static NSString *const kCDPrefPageSafeArea = @"pageSafeArea";
static NSString *const kCDPrefNoNextIA = @"disableNextIA";

static NSString *CDPrefKey(NSString *name) { return [@"ChromeDuo." stringByAppendingString:name]; }

static BOOL CDPref(NSString *name) {
    id v = [NSUserDefaults.standardUserDefaults objectForKey:CDPrefKey(name)];
    return v ? [v boolValue] : YES;
}

static void CDSetPref(NSString *name, BOOL on) {
    [NSUserDefaults.standardUserDefaults setBool:on forKey:CDPrefKey(name)];
    [NSNotificationCenter.defaultCenter postNotificationName:kCDPrefsChanged object:nil];
}

static void CDResetPrefs(NSArray<NSString *> *names) {
    for (NSString *n in names) [NSUserDefaults.standardUserDefaults removeObjectForKey:CDPrefKey(n)];
    [NSNotificationCenter.defaultCenter postNotificationName:kCDPrefsChanged object:nil];
}

#pragma mark - Which layout

typedef NS_ENUM(NSInteger, CDMode) {
    CDModeNone,     // Chrome's own layout
    CDModeRail,     // controls on the right edge
    CDModeTopBar,   // controls in the top bar (unfolded portrait)
};

static BOOL CDDuoAPIsAvailable(void) {
    static BOOL has;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        has = [UITraitCollection instancesRespondToSelector:NSSelectorFromString(@"verticalBarEdge")]
              && NSClassFromString(@"UIHingeInteraction");
    });
    return has;
}

// Hinge state, from UIKit's UIHingeInteraction. There is no hinge on
// ordinary iPhones and iPads, so this also keeps the top-bar layout off an
// iPad (which is regular width with horizontal bars, like unfolded Duo).
static BOOL gCDHasHinge;
static NSInteger gCDHingeStatus;   // UIHingeStatus
static char kCDHingeKey;

static void CDRelayoutToolbars(UIWindow *window);
static void CDRefreshOmniboxPosition(void);
static void CDUpdateAppBar(UIWindow *window, CDMode mode);

static void CDObserveHinge(UIWindow *window) {
    if (!window || objc_getAssociatedObject(window, &kCDHingeKey)) return;
    if (@available(iOS 27.1, *)) {
        __weak UIWindow *weakWindow = window;
        UIHingeInteraction *hinge = [[UIHingeInteraction alloc] initWithUpdateHandler:^(UIHingeInteraction *interaction, UIHingeInteractionUpdate *update) {
            BOOL has = update.hinge != nil;
            NSInteger status = update.hinge ? update.hinge.status : 0;
            if (has == gCDHasHinge && status == gCDHingeStatus) return;
            gCDHasHinge = has;
            gCDHingeStatus = status;
            CDDebug("hinge %{public}s status %ld", has ? "present" : "absent", (long)status);
            CDRelayoutToolbars(weakWindow);
        }];
        [window addInteraction:hinge];
        objc_setAssociatedObject(window, &kCDHingeKey, hinge, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static CDMode CDDuoModeForView(UIView *view) {
    if (!CDDuoAPIsAvailable() || !view.window) return CDModeNone;
    CDObserveHinge(view.window);
    if (@available(iOS 27.1, *)) {
        UIWindowScene *scene = view.window.windowScene;
        UITraitCollection *t = scene.traitCollection ?: view.window.traitCollection;
        // UIKit reports a vertical bar edge whenever Duo lays bars out
        // vertically (even while a bar is hidden): that's the rail layout.
        if (t.verticalBarEdge != UIVerticalBarEdgeUnspecified) return CDModeRail;
        // Unfolded portrait: a hinge that isn't closed, horizontal bars, and
        // a regular-width scene (a narrow Split View window stays Chrome's).
        if (gCDHasHinge && gCDHingeStatus != UIHingeStatusClosed &&
            t.horizontalSizeClass == UIUserInterfaceSizeClassRegular) return CDModeTopBar;
    }
    return CDModeNone;
}

// The layout for where the device is, unless that one is turned off in
// ChromeDuo settings (then it's Chrome's own).
static CDMode CDModeForView(UIView *view) {
    CDMode mode = CDDuoModeForView(view);
    if (mode == CDModeNone || !CDPref(kCDPrefEnabled)) return CDModeNone;
    if (mode == CDModeTopBar) return CDPref(kCDPrefTopBar) ? mode : CDModeNone;
    BOOL folded = YES;
    if (@available(iOS 27.1, *)) folded = !gCDHasHinge || gCDHingeStatus == UIHingeStatusClosed;
    return CDPref(folded ? kCDPrefRailFolded : kCDPrefRailUnfolded) ? mode : CDModeNone;
}

#pragma mark - Controls

// Sizes measured from Safari on the folded Duo (outer display).
static const CGFloat kCDItem = 50;       // circle diameter / capsule thickness
static const CGFloat kCDGroupGap = 12;   // between capsules
static const CGFloat kCDEdgePad = 8;     // to the ends of the available area

typedef NS_ENUM(NSInteger, CDItem) {
    CDItemBack, CDItemForward, CDItemReload, CDItemShare, CDItemNewTab, CDItemTabs, CDItemMenu, CDItemAssistant, CDItemCount
};

// Leading/top groups, then trailing/bottom groups; each group is one capsule.
static NSArray<NSArray<NSNumber *> *> *CDLeadingGroups(void) {
    // No Share: the address pill has its own share button.
    return @[@[@(CDItemBack), @(CDItemForward)], @[@(CDItemReload)]];
}
static NSArray<NSArray<NSNumber *> *> *CDTrailingGroups(void) {
    // Gemini (when Chrome offers it) is its own circle above the main capsule.
    return @[@[@(CDItemAssistant)], @[@(CDItemNewTab), @(CDItemTabs), @(CDItemMenu)]];
}

static UIVisualEffect *CDGlassEffect(BOOL interactive) {
    if (@available(iOS 26.0, *)) {
        UIGlassEffect *g = [UIGlassEffect effectWithStyle:UIGlassEffectStyleRegular];
        g.interactive = interactive;
        return g;
    }
    return [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial];
}

// A glass capsule whose corners follow its size.
@interface CDCapsuleView : UIVisualEffectView
@end
@implementation CDCapsuleView
- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.cornerRadius = MIN(self.bounds.size.width, self.bounds.size.height) / 2;
}
@end

static CDCapsuleView *CDMakeCapsule(BOOL interactive) {
    CDCapsuleView *v = [[CDCapsuleView alloc] initWithEffect:CDGlassEffect(interactive)];
    v.layer.cornerCurve = kCACornerCurveContinuous;
    v.clipsToBounds = YES;
    return v;
}

static NSString *CDTabsSymbol(int count) {
    if (count > 0 && count <= 50) return [NSString stringWithFormat:@"%d.square", count];
    return @"square.on.square";
}

@interface CDControlsView : UIView
@property (nonatomic, weak) UIView *secondaryToolbar;   // SecondaryToolbarView
@property (nonatomic, weak) UIView *primaryToolbar;     // PrimaryToolbarView (hidden in this layout)
// Next IA (chrome-next-ia on): Chrome's bottom ToolbarViewController and its app bar.
@property (nonatomic, assign) BOOL nextIA;
@property (nonatomic, weak) UIViewController *toolbarVC;
@property (nonatomic, weak) UIViewController *appBarVC;
@property (nonatomic, assign) BOOL horizontal;
@property (nonatomic, assign) BOOL loading;
@property (nonatomic, strong) NSArray<UIButton *> *buttons;      // indexed by CDItem
@property (nonatomic, strong) NSArray<CDCapsuleView *> *leading;
@property (nonatomic, strong) NSArray<CDCapsuleView *> *trailing;
@property (nonatomic, assign) int tabCount;
- (void)syncFromChrome;
- (void)pointChromeGuidesBackAtChrome;
@end

@implementation CDControlsView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.accessibilityIdentifier = @"ChromeDuoControls";
        NSMutableArray *b = [NSMutableArray array];
        for (NSInteger i = 0; i < CDItemCount; i++) [b addObject:[self makeButton:(CDItem)i]];
        _buttons = b;
        _leading = [self makeCapsulesFor:CDLeadingGroups()];
        _trailing = [self makeCapsulesFor:CDTrailingGroups()];
    }
    return self;
}

- (NSArray<CDCapsuleView *> *)makeCapsulesFor:(NSArray<NSArray<NSNumber *> *> *)groups {
    NSMutableArray *caps = [NSMutableArray array];
    for (NSArray<NSNumber *> *g in groups) {
        CDCapsuleView *c = CDMakeCapsule(YES);
        for (NSNumber *item in g) [c.contentView addSubview:self.buttons[item.integerValue]];
        [self addSubview:c];
        [caps addObject:c];
    }
    return caps;
}

- (UIButton *)makeButton:(CDItem)item {
    static NSString *const symbols[] = {@"chevron.backward", @"chevron.forward", @"arrow.clockwise",
                                        @"square.and.arrow.up", @"plus", @"square.on.square", @"ellipsis", @"sparkle"};
    static NSString *const labels[] = {@"Back", @"Forward", @"Reload", @"Share", @"New Tab", @"Tabs", @"Menu", @"Gemini"};
    UIButtonConfiguration *c = [UIButtonConfiguration plainButtonConfiguration];
    c.image = [UIImage systemImageNamed:symbols[item]];
    c.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:19 weight:UIImageSymbolWeightRegular];
    c.baseForegroundColor = UIColor.labelColor;
    c.contentInsets = NSDirectionalEdgeInsetsZero;
    UIButton *b = [UIButton buttonWithConfiguration:c primaryAction:nil];
    b.frame = CGRectMake(0, 0, kCDItem, kCDItem);
    b.tag = item;
    b.accessibilityLabel = labels[item];
    b.largeContentTitle = labels[item];
    b.showsLargeContentViewer = YES;
    [b addInteraction:[UILargeContentViewerInteraction new]];
    b.pointerInteractionEnabled = YES;
    [b addTarget:self action:@selector(tapped:) forControlEvents:UIControlEventTouchUpInside];
    [b addTarget:self action:@selector(touchDown:) forControlEvents:UIControlEventTouchDown];
    return b;
}

- (UIView *)primary {
    if (!self.primaryToolbar) self.primaryToolbar = CDFindView(self.window, NSClassFromString(@"PrimaryToolbarView"));
    return self.primaryToolbar;
}

- (UIViewController *)appBar {
    if (!self.appBarVC) {
        Class cls = NSClassFromString(@"AppBarView");
        self.appBarVC = CDOwningViewController(CDFindView(self.window, cls));
    }
    return self.appBarVC;
}

// Next IA: the toolbar keeps (hidden) Back, Forward, Reload, Stop, Tabs and
// Menu buttons that Chrome still drives; New Tab is only on the app bar.
- (UIButton *)nextIAButtonFor:(CDItem)item {
    UIViewController *t = self.toolbarVC;
    switch (item) {
        case CDItemBack: return CDIvar(t, "_backButton");
        case CDItemForward: return CDIvar(t, "_forwardButton");
        case CDItemReload: return CDIvar(t, self.loading ? "_stopButton" : "_reloadButton");
        case CDItemMenu: return CDIvar(t, "_toolsMenuButton");
        case CDItemTabs: return CDIvar(t, "_tabGridButton") ?: CDIvar(self.appBar, "_tabGridButton");
        case CDItemNewTab: return CDIvar(self.appBar, "_openNewTabButton");
        case CDItemShare: return CDIvar(t, "_leadingShareButton") ?: CDIvar(t, "_trailingShareButton");
        case CDItemAssistant: {
            // Chrome shows Gemini on the app bar (which we hide) or on the toolbar.
            UIButton *bar = CDIvar(self.appBar, "_assistantButton"), *tool = CDIvar(t, "_assistantButton");
            if (bar && !bar.hidden) return bar;
            return tool && !tool.hidden ? tool : nil;
        }
        default: return nil;
    }
}

- (UIButton *)chromeButtonFor:(CDItem)item {
    if (self.nextIA) return [self nextIAButtonFor:item];
    UIView *tb = self.secondaryToolbar;
    switch (item) {
        case CDItemBack: return CDGet(tb, @"backButton");
        case CDItemForward: return CDGet(tb, @"forwardButton");
        case CDItemNewTab: return CDGet(tb, @"openNewTabButton");
        case CDItemTabs: return CDGet(tb, @"tabGridButton");
        case CDItemMenu: return CDGet(tb, @"toolsMenuButton");
        // The bottom toolbar has none of these; the hidden top one does.
        case CDItemReload: return CDGet(self.primary, self.loading ? @"stopButton" : @"reloadButton");
        case CDItemShare: {
            // The address bar's own share button is the one Chrome keeps live.
            UIButton *omnibox = (UIButton *)CDFindViewWithId(self.secondaryToolbar, @"kOmniboxShareButtonIdentifier");
            return omnibox ?: CDGet(self.primary, @"shareButton");
        }
        case CDItemAssistant: {
            UIButton *a = (UIButton *)(CDFindViewWithId(self.secondaryToolbar, @"kToolbarAssistantButtonIdentifier") ?:
                                       CDFindViewWithId(self.primary, @"kToolbarAssistantButtonIdentifier"));
            return [a isKindOfClass:[UIButton class]] && !a.hidden ? a : nil;
        }
        default: return nil;
    }
}

// Forward exactly the events Chrome listens for, so nothing fires twice.
static void CDForward(UIButton *target, UIControlEvents events) {
    if (![target isKindOfClass:[UIControl class]]) return;
    UIControlEvents wanted = target.allControlEvents & events;
    if (events & UIControlEventTouchUpInside)
        CDDebug("forward to %{public}@ %{public}@ events 0x%lx enabled %d", NSStringFromClass(target.class),
                target.accessibilityIdentifier, (unsigned long)wanted, target.enabled);
    if (wanted) [target sendActionsForControlEvents:wanted];
}

- (void)touchDown:(UIButton *)sender {
    UIButton *chrome = [self chromeButtonFor:(CDItem)sender.tag];
    CDForward(chrome, UIControlEventTouchDown);
    // Refresh the long-press menu (e.g. back history) before it can open.
    sender.menu = chrome.menu;
}

- (void)tapped:(UIButton *)sender {
    UIButton *chrome = [self chromeButtonFor:(CDItem)sender.tag];
    if (!chrome) return;
    [self pointChromeGuidesAtControls];
    CDForward(chrome, UIControlEventTouchUpInside | UIControlEventPrimaryActionTriggered);
}

// Chrome anchors popups (share sheet, tools menu, tab grid animation, IPH
// bubbles) to named layout guides that reference its toolbar buttons. Point
// those names at our buttons while they're shown.
- (void)pointChromeGuidesAtControls {
    for (UIButton *b in self.buttons) [self referenceGuideOf:[self chromeButtonFor:(CDItem)b.tag] item:(CDItem)b.tag withView:b];
}

- (void)pointChromeGuidesBackAtChrome {
    for (UIButton *b in self.buttons) {
        UIButton *chrome = [self chromeButtonFor:(CDItem)b.tag];
        [self referenceGuideOf:chrome item:(CDItem)b.tag withView:chrome];
    }
}

// Next IA's buttons don't carry their guide; the toolbar registers them by
// these names (Chromium's layout_guide_names).
static NSString *CDNextIAGuideName(CDItem item) {
    switch (item) {
        case CDItemBack: return @"kBackButtonGuide";
        case CDItemForward: return @"kForwardButtonGuide";
        case CDItemMenu: return @"kToolsMenuGuide";
        case CDItemTabs: return @"kTabSwitcherGuide";
        case CDItemShare: return @"kShareButtonGuide";
        case CDItemAssistant: return @"kAppBarAssistantButtonGuide";
        default: return nil;
    }
}

- (void)referenceGuideOf:(UIButton *)chrome item:(CDItem)item withView:(UIView *)view {
    NSString *name = CDIvar(chrome, "_guideName");
    id center = CDIvar(chrome, "_layoutGuideCenter");
    if (self.nextIA && ![name isKindOfClass:[NSString class]]) {
        name = CDNextIAGuideName(item);
        center = CDIvar(self.toolbarVC, "_layoutGuideCenter") ?: CDIvar(self.appBar, "_layoutGuideCenter");
    }
    SEL sel = NSSelectorFromString(@"referenceView:underName:");
    if (!view || ![name isKindOfClass:[NSString class]] || ![center respondsToSelector:sel]) return;
    ((void (*)(id, SEL, id, id))objc_msgSend)(center, sel, view, name);
}

- (void)setLoading:(BOOL)loading {
    if (_loading == loading && self.buttons[CDItemReload].configuration.image) return;
    _loading = loading;
    UIButton *b = self.buttons[CDItemReload];
    UIButtonConfiguration *c = b.configuration;
    c.image = [UIImage systemImageNamed:loading ? @"xmark" : @"arrow.clockwise"];
    b.configuration = c;
    b.accessibilityLabel = loading ? @"Stop" : @"Reload";
}

- (void)syncFromChrome {
    BOOL backWas = !self.buttons[CDItemBack].hidden, fwdWas = !self.buttons[CDItemForward].hidden;
    BOOL backNow = [self itemVisible:CDItemBack], fwdNow = [self itemVisible:CDItemForward];
    BOOL aiWas = !self.buttons[CDItemAssistant].hidden, aiNow = [self itemVisible:CDItemAssistant];
    if (backWas != backNow || fwdWas != fwdNow || aiWas != aiNow) [self setNeedsLayout];
    [self syncAssistantIcon];
    for (UIButton *b in self.buttons) {
        UIButton *chrome = [self chromeButtonFor:(CDItem)b.tag];
        switch (b.tag) {
            case CDItemBack: case CDItemForward: b.enabled = chrome.enabled; break;
            default: b.enabled = chrome != nil && chrome.enabled; break;
        }
        if (chrome.menu) b.menu = chrome.menu;
        if (b.tag == CDItemAssistant && chrome) b.showsMenuAsPrimaryAction = chrome.showsMenuAsPrimaryAction;
    }
    UIButton *chromeTabs = [self chromeButtonFor:CDItemTabs];
    int count = [chromeTabs respondsToSelector:@selector(tabCount)] ? ((int (*)(id, SEL))objc_msgSend)(chromeTabs, @selector(tabCount)) : 0;
    if (count != self.tabCount) {
        self.tabCount = count;
        UIButton *tabs = self.buttons[CDItemTabs];
        UIButtonConfiguration *c = tabs.configuration;
        c.image = [UIImage systemImageNamed:CDTabsSymbol(count)];
        tabs.configuration = c;
        // A new symbol has a different width; lay the image out again now or
        // it stays where the old one was (off-centre in the capsule).
        [tabs setNeedsLayout];
        [tabs layoutIfNeeded];
        tabs.accessibilityValue = count > 0 ? [NSString stringWithFormat:@"%d", count] : nil;
    }
}

// Back and Forward only show while they can be used (like Safari);
// everything else always shows.
- (BOOL)itemVisible:(CDItem)item {
    switch (item) {
        case CDItemBack: case CDItemForward:
            return CDPref(kCDPrefAutoHideNav) ? [self chromeButtonFor:item].enabled : YES;
        case CDItemReload: return CDPref(kCDPrefReload);
        case CDItemNewTab: return CDPref(kCDPrefNewTab);
        // Only while Chrome offers Gemini.
        case CDItemAssistant: return CDPref(kCDPrefGemini) && [self chromeButtonFor:item] != nil;
        default: return YES;
    }
}

// Gemini uses Chrome's own (coloured) logo, which Chrome swaps for states.
- (void)syncAssistantIcon {
    UIButton *chrome = [self chromeButtonFor:CDItemAssistant];
    if (!chrome) return;
    UIImageView *logo = (UIImageView *)CDFindViewWithId(chrome, @"gemini_logo");
    UIImage *src = [logo isKindOfClass:[UIImageView class]] ? logo.image : nil;
    if (!src) src = chrome.configuration.image ?: chrome.currentImage;
    UIButton *b = self.buttons[CDItemAssistant];
    if (!src || objc_getAssociatedObject(b, @selector(syncAssistantIcon)) == src) return;
    objc_setAssociatedObject(b, @selector(syncAssistantIcon), src, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIImage *img = src;
    if (!src.isSymbolImage) {
        CGFloat side = 22, scale = MIN(side / MAX(src.size.width, 1), side / MAX(src.size.height, 1));
        CGSize size = CGSizeMake(round(src.size.width * scale), round(src.size.height * scale));
        img = [[[UIGraphicsImageRenderer alloc] initWithSize:size] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [src drawInRect:(CGRect){CGPointZero, size}];
        }];
        img = [img imageWithRenderingMode:src.renderingMode];
    }
    UIButtonConfiguration *c = b.configuration;
    c.image = img;
    b.configuration = c;
    b.accessibilityLabel = chrome.accessibilityLabel ?: @"Gemini";
    [b setNeedsLayout];
}

- (NSArray<NSArray<NSNumber *> *> *)visible:(NSArray<NSArray<NSNumber *> *> *)groups {
    NSMutableArray *out = [NSMutableArray array];
    for (NSArray<NSNumber *> *g in groups) {
        NSMutableArray *v = [NSMutableArray array];
        for (NSNumber *item in g) if ([self itemVisible:(CDItem)item.integerValue]) [v addObject:item];
        [out addObject:v];
    }
    return out;
}

// Lays the capsules along the long axis: leading groups from the start,
// trailing groups from the end. Empty groups are hidden. Shrinks items if
// the space is short.
- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize s = self.bounds.size;
    CGFloat length = self.horizontal ? s.width : s.height;
    NSArray<NSArray<NSNumber *> *> *lg = [self visible:CDLeadingGroups()], *tg = [self visible:CDTrailingGroups()];
    NSInteger items = 0, groups = 0;
    for (NSArray *g in [lg arrayByAddingObjectsFromArray:tg]) if (g.count) { items += g.count; groups++; }
    CGFloat item = kCDItem, gap = kCDGroupGap;
    CGFloat needed = items * item + MAX(0, groups - 1) * gap + 16;
    if (needed > length) {
        CGFloat f = MAX(0.6, length / needed);
        item = floor(kCDItem * f);
        gap = floor(kCDGroupGap * f);
    }
    CGFloat thick = self.horizontal ? s.height : s.width;
    CGFloat cross = (thick - item) / 2;

    void (^place)(CDCapsuleView *, NSArray<NSNumber *> *, CGFloat) = ^(CDCapsuleView *cap, NSArray<NSNumber *> *g, CGFloat start) {
        cap.hidden = g.count == 0;
        CGFloat len = g.count * item;
        cap.frame = self.horizontal ? CGRectMake(start, cross, len, item) : CGRectMake(cross, start, item, len);
        for (NSUInteger i = 0; i < g.count; i++) {
            UIButton *b = self.buttons[g[i].integerValue];
            b.frame = self.horizontal ? CGRectMake(i * item, 0, item, item) : CGRectMake(0, i * item, item, item);
        }
    };
    CGFloat pos = 0;
    for (NSUInteger i = 0; i < lg.count; i++) {
        place(self.leading[i], lg[i], pos);
        if (lg[i].count) pos += lg[i].count * item + gap;
    }
    pos = length;
    for (NSInteger i = tg.count - 1; i >= 0; i--) {
        pos -= tg[i].count * item;
        place(self.trailing[i], tg[i], pos);
        if (tg[i].count) pos -= gap;
    }
    // A button shown again keeps the icon position from when it was last
    // laid out (possibly at zero size), so lay each one out now, then fade
    // newly shown ones in.
    for (UIButton *b in self.buttons) {
        BOOL show = [self itemVisible:(CDItem)b.tag];
        BOOL appearing = show && b.hidden;
        b.hidden = !show;
        if (!show) continue;
        [b setNeedsLayout];
        [b layoutIfNeeded];
        if (appearing && self.window) {
            b.alpha = 0;
            [UIView animateWithDuration:0.2 animations:^{ b.alpha = 1; }];
        }
    }
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;   // gaps between capsules pass through to the page
}

@end

#pragma mark - Placement

static char kCDControlsKey, kCDModeKey, kCDProgressKey, kCDEditingKey;

// Area for the controls in `host` (the view holding Chrome's toolbars).
// Apple's custom-bar layout region gives the space a bar on that edge should
// use; on Duo that's beside the vertical status bar (rail) or beside the
// status bar along the top (top bar).
static CGRect CDRegionRect(UIView *host, UIRectEdge edge, CGFloat extent) {
    if (@available(iOS 27.1, *)) {
        UIViewLayoutRegion *region = [UIViewLayoutRegion layoutRegionForBarOnEdge:edge extent:extent];
        CGRect r = UIEdgeInsetsInsetRect(host.bounds, [host edgeInsetsForLayoutRegion:region]);
        if (r.size.width > 0 && r.size.height > 0) return r;
    }
    return CGRectNull;
}

static CGRect CDRailFrame(UIView *host) {
    UIEdgeInsets safe = host.safeAreaInsets;
    CGRect b = host.bounds;
    CGRect frame = CDRegionRect(host, UIRectEdgeRight, kCDItem);
    if (CGRectIsNull(frame)) {
        CGFloat w = MAX(safe.right, kCDItem + 16);
        frame = CGRectMake(b.size.width - w, safe.top, w, b.size.height - safe.top - safe.bottom);
    }
    CGFloat x = MIN(CGRectGetMidX(frame) - kCDItem / 2, b.size.width - kCDItem - 4);
    CGFloat top = MAX(frame.origin.y, safe.top) + kCDEdgePad;
    CGFloat bottom = MIN(CGRectGetMaxY(frame), b.size.height - safe.bottom) - kCDEdgePad;
    return CGRectMake(x, top, kCDItem, MAX(0, bottom - top));
}

// Unfolded portrait: a row in the status-bar band at the top, left of the
// status icons.
static CGRect CDTopBarFrame(UIView *host) {
    UIEdgeInsets safe = host.safeAreaInsets;
    CGRect b = host.bounds;
    CGRect frame = CDRegionRect(host, UIRectEdgeTop, kCDItem);
    // Fallback: the status-bar band, keeping clear of the status icons in
    // the top trailing corner.
    if (CGRectIsNull(frame)) frame = CGRectMake(safe.left, 0, b.size.width - safe.left - safe.right - 140, MAX(safe.top, kCDItem + 8));
    CGFloat left = MAX(frame.origin.x, safe.left) + 16;
    CGFloat right = CGRectGetMaxX(frame) - 12;
    CGFloat y = CGRectGetMidY(frame) - kCDItem / 2;
    return CGRectMake(left, MAX(0, y), MAX(0, right - left), kCDItem);
}

static NSString *CDRegistrableDomain(NSString *text);

#pragma mark - Glass address pill

// Geometry from Safari's address field on the folded Duo: expanded it's
// 48pt tall with 24pt side margins, centred in the content area and sitting
// on the bottom safe area; scrolled away it's a ~132x34pt pill near the
// bottom edge showing just the domain.
static const CGFloat kCDPillHeight = 48, kCDPillMiniHeight = 34;
static const CGFloat kCDPillMargin = 24, kCDPillMaxWidth = 440, kCDPillMiniWidth = 132;

static char kCDPillStateKey;
static char kCDTapsOutsideKey;   // on the toolbar view: the pill hangs below it

@interface CDPillState : NSObject
@property (nonatomic, strong) CDCapsuleView *glass;
@property (nonatomic, strong) NSMutableArray<NSLayoutConstraint *> *lowered;   // Chrome's, made optional
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *mine;              // centerX, width, height, bottom
@property (nonatomic, strong) NSArray<NSLayoutConstraint *> *progressMine;      // leading, trailing, bottom, height
@property (nonatomic, strong) NSMutableArray<NSLayoutConstraint *> *progressLowered;   // Chrome's for the bar
@property (nonatomic) BOOL progressAutoresizing;
@property (nonatomic, weak) UIView *progressBar;
@property (nonatomic) CGFloat progressRadius;
@property (nonatomic) BOOL progressClips;
@property (nonatomic, strong) UIColor *contentColor, *containerColor;
@property (nonatomic, strong) NSMapTable<UIView *, UIColor *> *clearedFills;
@property (nonatomic, strong) NSMapTable<UIView *, NSNumber *> *hiddenByUs;      // Next IA: view -> was hidden
@property (nonatomic, strong) UIVisualEffect *barGlassEffect;                     // Next IA bar's own glass
@property (nonatomic) BOOL barGlassSaved;
@property (nonatomic) BOOL barGlassClipped;   // Chrome's value, while barGlassSaved
@end
@implementation CDPillState
@end

static BOOL CDIsInside(id item, UIView *container) {
    if ([item isKindOfClass:[UIView class]]) return [(UIView *)item isDescendantOfView:container] && item != container;
    if ([item isKindOfClass:[UILayoutGuide class]]) return [(UILayoutGuide *)item owningView] == container ||
                                                         [[(UILayoutGuide *)item owningView] isDescendantOfView:container];
    return NO;
}

// Makes Chrome's own constraints that place or size the location bar
// container optional, so ours win without conflicts. Chrome's internal ones
// (its content to the container) stay as they are.
static void CDLowerChromeConstraints(UIView *container, UIView *host, CDPillState *st, NSMutableArray *into) {
    NSMutableSet *mine = [NSMutableSet setWithArray:st.mine ?: @[]];
    [mine addObjectsFromArray:st.progressMine ?: @[]];
    for (UIView *v = container; v; v = v.superview) {
        for (NSLayoutConstraint *c in v.constraints) {
            if (!c.active || [mine containsObject:c] || c.priority < UILayoutPriorityRequired) continue;
            id other;
            if (c.firstItem == container) other = c.secondItem;
            else if (c.secondItem == container) other = c.firstItem;
            else continue;
            if (other && CDIsInside(other, container)) continue;
            c.active = NO;
            c.priority = UILayoutPriorityDefaultLow;
            c.active = YES;
            [into addObject:c];
        }
        if (v == host) break;
    }
}

static void CDRaiseConstraints(NSMutableArray<NSLayoutConstraint *> *list) {
    for (NSLayoutConstraint *c in list) {
        BOOL wasActive = c.active;
        c.active = NO;
        c.priority = UILayoutPriorityRequired;
        c.active = wasActive;
    }
    [list removeAllObjects];
}

// Chrome's loading bar back where Chrome puts it.
static void CDRestorePillProgress(CDPillState *st) {
    UIView *bar = st.progressBar;
    if (!bar || ![st.progressMine.firstObject isActive]) return;
    [NSLayoutConstraint deactivateConstraints:st.progressMine];
    bar.layer.cornerRadius = st.progressRadius;
    bar.clipsToBounds = st.progressClips;
    bar.translatesAutoresizingMaskIntoConstraints = st.progressAutoresizing;
    CDRaiseConstraints(st.progressLowered);
}

static void CDRestoreChromeConstraints(CDPillState *st) {
    [NSLayoutConstraint deactivateConstraints:st.mine ?: @[]];
    CDRestorePillProgress(st);
    CDRaiseConstraints(st.lowered);
}

static void CDSetConstant(NSLayoutConstraint *c, CGFloat v) {
    if (fabs(c.constant - v) > 0.25) c.constant = v;
}

// Chrome's loading bar normally runs across the top of the toolbar, which
// now sits just above the pill. Put it inside the pill instead: a thin line
// along its straight bottom edge, between the rounded ends.
static const CGFloat kCDPillProgressHeight = 2.5, kCDPillProgressLift = 3;

static void CDLayoutPillProgress(UIView *toolbar, UIView *container, UIView *host, CDPillState *st, CGFloat pillH) {
    UIView *bar = st.progressBar;
    if (!bar) {
        bar = CDGet(toolbar, @"progressBar");
        Class pb = NSClassFromString(@"ToolbarProgressBar");
        if (!bar && pb) bar = CDFindView(toolbar, pb);
        if (!bar || bar.superview != container.superview) return;   // only a sibling can be pinned to it
        st.progressBar = bar;
        st.progressRadius = bar.layer.cornerRadius;
        st.progressClips = bar.clipsToBounds;
        st.progressAutoresizing = bar.translatesAutoresizingMaskIntoConstraints;
    }
    if (bar.superview != container.superview) return;
    CGFloat inset = round(pillH / 2);
    if (!st.progressMine) {
        st.progressMine = @[[bar.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:inset],
                            [bar.trailingAnchor constraintEqualToAnchor:container.trailingAnchor constant:-inset],
                            [bar.bottomAnchor constraintEqualToAnchor:container.bottomAnchor constant:-kCDPillProgressLift],
                            [bar.heightAnchor constraintEqualToConstant:kCDPillProgressHeight]];
    }
    CDSetConstant(st.progressMine[0], inset);
    CDSetConstant(st.progressMine[1], -inset);
    if (![st.progressMine.firstObject isActive]) [NSLayoutConstraint activateConstraints:st.progressMine];
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    CDLowerChromeConstraints(bar, host, st, st.progressLowered);
    bar.layer.cornerRadius = kCDPillProgressHeight / 2;
    bar.clipsToBounds = YES;
    if ([bar.superview.subviews indexOfObject:bar] < [bar.superview.subviews indexOfObject:container])
        [bar.superview bringSubviewToFront:bar];
}

static BOOL CDIsNextIAToolbar(UIViewController *vc) {
    static Class cls;
    if (!cls) cls = NSClassFromString(@"ToolbarViewController");
    return cls && [vc isKindOfClass:cls];
}

// Next IA's bottom bar is a full-width glass panel holding a Share button,
// the address bar and a Menu button. In our layouts only the address bar
// stays (Share and Menu are on the rail / pill), and the panel's own glass
// goes, so the address bar can float as the pill.
static void CDNextIABar(UIViewController *vc, CDPillState *st, BOOL ours) {
    if (!CDIsNextIAToolbar(vc)) return;
    NSArray<NSString *> *hide = @[@"_leadingStackView", @"_trailingStackView", @"_innerSeparator",
                                  @"_outerSeparator", @"_glassBackgroundOverlay"];
    for (NSString *name in hide) {
        UIView *v = CDIvar(vc, name.UTF8String);
        if (![v isKindOfClass:[UIView class]]) continue;
        if (ours) {
            if (![st.hiddenByUs objectForKey:v]) [st.hiddenByUs setObject:@(v.hidden) forKey:v];
            v.hidden = YES;
        } else if ([st.hiddenByUs objectForKey:v]) {
            v.hidden = [[st.hiddenByUs objectForKey:v] boolValue];
        }
    }
    UIVisualEffectView *glass = CDIvar(vc, "_glassBackgroundView");
    if ([glass isKindOfClass:[UIVisualEffectView class]]) {
        if (ours) {
            if (!st.barGlassSaved) {
                st.barGlassEffect = glass.effect;
                st.barGlassClipped = glass.clipsToBounds;
                st.barGlassSaved = YES;
            }
            if (glass.effect) glass.effect = nil;
            // The pill is taller than Chrome's bar; don't cut its top off.
            if (glass.clipsToBounds) glass.clipsToBounds = NO;
        } else if (st.barGlassSaved) {
            glass.effect = st.barGlassEffect;
            glass.clipsToBounds = st.barGlassClipped;
            st.barGlassSaved = NO;
        }
    }
    if (!ours) [st.hiddenByUs removeAllObjects];
}

static void CDLayoutPill(UIViewController *vc, CDMode mode, CGRect railFrame) {
    UIView *toolbar = vc.view, *host = toolbar.superview;
    BOOL nextIA = CDIsNextIAToolbar(vc);
    UIView *container = nextIA ? CDIvar(vc, "_locationBarContainer") : CDGet(toolbar, @"locationBarContainer");
    UIView *content = nextIA ? CDIvar(vc, "_glassBackgroundContainer") : CDIvar(toolbar, "_contentView");
    if (!container || !content || !host) return;
    CDPillState *st = objc_getAssociatedObject(vc, &kCDPillStateKey);
    BOOL editing = [objc_getAssociatedObject(vc, &kCDEditingKey) boolValue];

    if (mode == CDModeNone) {
        if (!st) return;
        CDRestoreChromeConstraints(st);
        [st.glass removeFromSuperview];
        content.backgroundColor = st.contentColor;
        container.backgroundColor = st.containerColor;
        for (UIView *v in st.clearedFills) v.backgroundColor = [st.clearedFills objectForKey:v];
        for (NSString *k in @[@"separator", @"bottomSeparator"]) [CDGet(toolbar, k) setHidden:NO];
        CDNextIABar(vc, st, NO);
        container.layer.shadowOpacity = 0;
        objc_setAssociatedObject(toolbar, &kCDTapsOutsideKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(vc, &kCDPillStateKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }

    if (!st) {
        st = [CDPillState new];
        st.lowered = [NSMutableArray array];
        st.progressLowered = [NSMutableArray array];
        st.clearedFills = [NSMapTable weakToStrongObjectsMapTable];
        st.hiddenByUs = [NSMapTable weakToStrongObjectsMapTable];
        st.contentColor = content.backgroundColor;
        st.containerColor = container.backgroundColor;
        st.glass = CDMakeCapsule(YES);
        st.glass.userInteractionEnabled = NO;
        st.glass.accessibilityIdentifier = @"ChromeDuoPillGlass";
        st.glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        st.mine = @[[container.centerXAnchor constraintEqualToAnchor:host.leftAnchor],
                    [container.widthAnchor constraintEqualToConstant:200],
                    [container.heightAnchor constraintEqualToConstant:kCDPillHeight],
                    [container.bottomAnchor constraintEqualToAnchor:host.bottomAnchor]];
        objc_setAssociatedObject(vc, &kCDPillStateKey, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    objc_setAssociatedObject(toolbar, &kCDTapsOutsideKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    // Glass look (Chrome repaints its fills on theme changes, so redo it).
    if (st.glass.superview != container) [container insertSubview:st.glass atIndex:0];
    st.glass.frame = container.bounds;
    content.backgroundColor = UIColor.clearColor;
    container.backgroundColor = UIColor.clearColor;
    for (UIView *sub in container.subviews) {
        if (sub == st.glass || !sub.backgroundColor || CGColorGetAlpha(sub.backgroundColor.CGColor) == 0) continue;
        if (![st.clearedFills objectForKey:sub]) [st.clearedFills setObject:sub.backgroundColor forKey:sub];
        sub.backgroundColor = UIColor.clearColor;
    }
    for (NSString *k in @[@"separator", @"bottomSeparator"]) [CDGet(toolbar, k) setHidden:YES];
    CDNextIABar(vc, st, YES);
    container.layer.shadowColor = UIColor.blackColor.CGColor;
    container.layer.shadowRadius = 12;
    container.layer.shadowOffset = CGSizeMake(0, 4);

    // While typing, Chrome lays the omnibox out itself (above the keyboard).
    if (editing) {
        if (st.lowered.count || [st.mine.firstObject isActive]) CDRestoreChromeConstraints(st);
        container.layer.shadowOpacity = 0.10;
        return;
    }

    // Content area: the width left of the rail (or the whole width).
    UIEdgeInsets safe = host.safeAreaInsets;
    CGFloat left = safe.left;
    CGFloat right = host.bounds.size.width - safe.right;
    if (mode == CDModeRail && !CGRectIsEmpty(railFrame)) right = MIN(right, railFrame.origin.x - 4);
    right = MAX(right, left + 160);
    CGFloat available = right - left;
    CGFloat p = [objc_getAssociatedObject(vc, &kCDProgressKey) ?: @1 doubleValue];
    p = MAX(0, MIN(1, p));

    CGFloat fullW = MIN(available - 2 * kCDPillMargin, kCDPillMaxWidth);
    // Mini pill: just wide enough for the domain at Chrome's shrunk size.
    // Chrome shrinks the text to ~0.8 and still keeps 44pt each side for
    // its (hidden) icons.
    UILabel *label = (UILabel *)CDFindView(container, UILabel.class);
    NSString *miniText = CDPref(kCDPrefShortDomain) ? CDRegistrableDomain(label.text) : label.text;
    CGFloat textW = miniText.length ? [miniText sizeWithAttributes:@{NSFontAttributeName: label.font}].width : 0;
    CGFloat miniW = MIN(fullW, MAX(kCDPillMiniWidth, ceil(textW * 0.8) + 2 * 44 + 12));
    CGFloat fullBottom = MAX(safe.bottom, 12);
    CGFloat miniBottom = MAX(safe.bottom * 0.4, 6);

    NSLayoutConstraint *cx = st.mine[0], *w = st.mine[1], *h = st.mine[2], *b = st.mine[3];
    CDSetConstant(cx, round(left + available / 2));
    CDSetConstant(w, round(miniW + (fullW - miniW) * p));
    CDSetConstant(h, round(kCDPillMiniHeight + (kCDPillHeight - kCDPillMiniHeight) * p));
    CDSetConstant(b, -round(miniBottom + (fullBottom - miniBottom) * p));
    if (![cx isActive]) [NSLayoutConstraint activateConstraints:st.mine];
    CDLowerChromeConstraints(container, host, st, st.lowered);   // also catches any Chrome added since
    container.layer.shadowOpacity = 0.10 * p + 0.04;
    if (CDPref(kCDPrefPillProgress)) CDLayoutPillProgress(toolbar, container, host, st, h.constant);
    else CDRestorePillProgress(st);
}

#pragma mark - Applying the layout

static CDMode CDActiveMode(UIViewController *vc) {
    return [objc_getAssociatedObject(vc, &kCDModeKey) integerValue];
}

// Chrome sizes the page itself: CRWWebViewContentView passes WebKit a layout
// size of its bounds minus the toolbars and the left/right safe area
// (_overrideLayoutParametersWithMinimumLayoutSize:...), but only when its
// safe area changes. On a launch straight into a Duo layout the web view is
// made inside the rail's safe area, which then never changes, so the page
// stayed full width, under the rail, until the next hinge move.
static void CDRefreshWebSafeArea(UIView *inside) {
    __weak UIWindow *weakWin = inside.window;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIWindow *win = weakWin;
        Class cls = NSClassFromString(@"CRWWebViewContentView");
        if (!win || !cls) return;
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:win];
        NSUInteger n = 0;
        while (stack.count) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            if (![v isKindOfClass:cls]) { [stack addObjectsFromArray:v.subviews]; continue; }
            // Its safe area comes from where it sits under the rail's column:
            // one point narrower is a real change (right inset 83), and back
            // again another, so Chrome works the layout size out with it.
            CGRect f = v.frame;
            if (f.size.width < 2) continue;
            v.frame = CGRectMake(f.origin.x, f.origin.y, f.size.width - 1, f.size.height);
            [v.superview layoutIfNeeded];
            v.frame = f;
            [v.superview layoutIfNeeded];
            n++;
        }
        if (n) CDDebug("refreshed safe area of %lu web view(s)", (unsigned long)n);
    });
}

static void CDApply(UIViewController *vc) {
    if (!vc.isViewLoaded) return;
    UIView *toolbar = vc.view;
    UIView *host = toolbar.superview;
    CDMode mode = host ? CDModeForView(toolbar) : CDModeNone;
    CDMode was = CDActiveMode(vc);
    CDControlsView *controls = objc_getAssociatedObject(vc, &kCDControlsKey);

    if (mode != was) {
        CDDebug("mode %ld -> %ld (window %{public}@)", (long)was, (long)mode, NSStringFromCGRect(toolbar.window.bounds));
        objc_setAssociatedObject(vc, &kCDModeKey, @(mode), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if ((was == CDModeNone) != (mode == CDModeNone)) CDRefreshOmniboxPosition();
        if (toolbar.window) CDRefreshWebSafeArea(toolbar);
        SEL hide = NSSelectorFromString(@"setControlButtonsHiddenForVerticalSidebar:");
        if ([vc respondsToSelector:hide]) ((void (*)(id, SEL, BOOL))objc_msgSend)(vc, hide, mode != CDModeNone);
        if (mode == CDModeNone) {
            [controls pointChromeGuidesBackAtChrome];
            [controls removeFromSuperview];
        }
    }

    CGRect barFrame = CGRectZero;
    if (mode != CDModeNone) {
        if (!controls) {
            controls = [[CDControlsView alloc] initWithFrame:CGRectZero];
            objc_setAssociatedObject(vc, &kCDControlsKey, controls, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        controls.secondaryToolbar = toolbar;
        controls.toolbarVC = vc;
        controls.nextIA = CDIsNextIAToolbar(vc);
        if (controls.nextIA) controls.loading = CDIvarBool(vc, "_isLoading");
        if (controls.superview != host || [host.subviews indexOfObject:controls] < [host.subviews indexOfObject:toolbar])
            [host insertSubview:controls aboveSubview:toolbar];
        controls.horizontal = mode == CDModeTopBar;
        barFrame = mode == CDModeRail ? CDRailFrame(host) : CDTopBarFrame(host);
        if (!CGRectEqualToRect(controls.frame, barFrame)) {
            controls.frame = barFrame;
            [controls setNeedsLayout];
        }
        controls.hidden = toolbar.hidden || toolbar.alpha < 0.01;
        [controls syncFromChrome];
    }
    CDLayoutPill(vc, mode, mode == CDModeRail ? barFrame : CGRectZero);
    if (CDIsNextIAToolbar(vc)) CDUpdateAppBar(toolbar.window, mode);
}

static UIView *CDBottomToolbarView(UIWindow *window) {
    return CDFindView(window, NSClassFromString(@"SecondaryToolbarView")) ?:
           CDFindViewWithId(window, @"kSecondaryToolbarViewIdentifier");
}

static void CDRelayoutToolbars(UIWindow *window) {
    UIView *tb = CDBottomToolbarView(window);
    [tb setNeedsLayout];
    [window.rootViewController.view setNeedsLayout];
}

static CDControlsView *CDControlsForWindow(UIWindow *window) {
    UIViewController *vc = CDOwningViewController(CDBottomToolbarView(window));
    return vc ? objc_getAssociatedObject(vc, &kCDControlsKey) : nil;
}

// Next IA: our rail replaces Chrome's app bar in the browser. The tab grid
// still uses the app bar (Done, New Tab), so it shows there.
static char kCDAppBarHiddenKey;

static void CDUpdateAppBar(UIWindow *window, CDMode mode) {
    if (!window) return;
    UIView *container = CDFindView(window, NSClassFromString(@"AppBarContainerView"));
    if (!container) return;
    UIViewController *appBar = CDOwningViewController(CDFindView(container, NSClassFromString(@"AppBarView")));
    BOOL grid = CDIvarBool(appBar, "_isTabGridVisible");
    BOOL hide = mode != CDModeNone && !grid;
    BOOL ours = [objc_getAssociatedObject(container, &kCDAppBarHiddenKey) boolValue];
    if (hide && !container.hidden) {
        container.hidden = YES;
        objc_setAssociatedObject(container, &kCDAppBarHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (!hide && ours) {
        container.hidden = NO;
        objc_setAssociatedObject(container, &kCDAppBarHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void CDInstallSecondaryToolbarHooks(void) {
    NSString *const kVC = @"SecondaryToolbarViewController";

    CDHook(kVC, @selector(viewDidLayoutSubviews), ^id(IMP orig) {
        return ^(UIViewController *self) {
            ((void (*)(id, SEL))orig)(self, @selector(viewDidLayoutSubviews));
            CDApply(self);
        };
    });

    // The host view resizes on fold, unfold and rotation; the toolbar may
    // not relayout on its own then.
    CDHook(kVC, @selector(viewWillTransitionToSize:withTransitionCoordinator:), ^id(IMP orig) {
        return ^(UIViewController *self, CGSize size, id<UIViewControllerTransitionCoordinator> coordinator) {
            ((void (*)(id, SEL, CGSize, id))orig)(self, @selector(viewWillTransitionToSize:withTransitionCoordinator:), size, coordinator);
            __weak UIViewController *weakSelf = self;
            [coordinator animateAlongsideTransition:nil completion:^(id ctx) { CDApply(weakSelf); }];
        };
    });

    // Chrome toggles this for its own reasons; keep the row hidden while our
    // controls are shown.
    SEL hide = NSSelectorFromString(@"setControlButtonsHiddenForVerticalSidebar:");
    CDHook(kVC, hide, ^id(IMP orig) {
        return ^(UIViewController *self, BOOL hidden) {
            BOOL ours = self.isViewLoaded && CDModeForView(self.view) != CDModeNone;
            ((void (*)(id, SEL, BOOL))orig)(self, hide, hidden || ours);
        };
    });

    // Chrome repaints the location bar's fill on theme/trait changes.
    for (NSString *s in @[@"updateBackgroundColor", @"makeOpaque", @"makeTranslucent"]) {
        SEL sel = NSSelectorFromString(s);
        CDHook(kVC, sel, ^id(IMP orig) {
            return ^(UIViewController *self) {
                ((void (*)(id, SEL))orig)(self, sel);
                if (CDActiveMode(self) != CDModeNone) [self.view setNeedsLayout];
            };
        });
    }

    // Safari-style collapse: Chrome reports fullscreen progress 1 (bars
    // shown) to 0 (scrolled away).
    CDHook(kVC, @selector(updateForFullscreenProgress:), ^id(IMP orig) {
        return ^(UIViewController *self, CGFloat progress) {
            ((void (*)(id, SEL, CGFloat))orig)(self, @selector(updateForFullscreenProgress:), progress);
            objc_setAssociatedObject(self, &kCDProgressKey, @(progress), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            CDMode mode = CDActiveMode(self);
            if (mode != CDModeNone) {
                CDLayoutPill(self, mode, mode == CDModeRail ? CDRailFrame(self.view.superview) : CGRectZero);
                [self.view.superview layoutIfNeeded];
            }
        };
    });

    // Omnibox focus: hand layout back to Chrome while typing.
    for (NSString *s in @[@"expandLocationBar", @"contractLocationBar"]) {
        SEL sel = NSSelectorFromString(s);
        BOOL expand = [s hasPrefix:@"expand"];
        CDHook(kVC, sel, ^id(IMP orig) {
            return ^(UIViewController *self) {
                objc_setAssociatedObject(self, &kCDEditingKey, @(expand), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (CDActiveMode(self) != CDModeNone) CDLayoutPill(self, CDActiveMode(self), CDRailFrame(self.view.superview));
                ((void (*)(id, SEL))orig)(self, sel);
                if (!expand && CDActiveMode(self) != CDModeNone) [self.view setNeedsLayout];
            };
        });
    }

    // State Chrome pushes to its toolbars: mirror it on our controls. Hooked
    // on the shared superclass, as Chrome may send it to either toolbar.
    for (NSString *s in @[@"setCanGoBack:", @"setCanGoForward:", @"setTabCount:addedInBackground:",
                          @"setLoadingState:", @"setIsNTP:", @"setShareMenuEnabled:"]) {
        SEL sel = NSSelectorFromString(s);
        BOOL twoArgs = [s hasSuffix:@"addedInBackground:"];
        BOOL loading = [s isEqualToString:@"setLoadingState:"];
        CDHook(@"AdaptiveToolbarViewController", sel, ^id(IMP orig) {
            if (twoArgs) return ^(UIViewController *self, int a, BOOL b) {
                ((void (*)(id, SEL, int, BOOL))orig)(self, sel, a, b);
                [CDControlsForWindow(self.viewIfLoaded.window) syncFromChrome];
            };
            return ^(UIViewController *self, BOOL a) {
                ((void (*)(id, SEL, BOOL))orig)(self, sel, a);
                CDControlsView *c = CDControlsForWindow(self.viewIfLoaded.window);
                if (loading) c.loading = a;
                [c syncFromChrome];
            };
        });
    }
}

#pragma mark - Popovers from the controls

// Chrome opens some menus (Next IA's overflow menu) as popovers that point
// up or down at the button. From the rail that leaves no room; open them
// beside the rail (or below the top bar) instead.
// The direction for a popover that comes from our controls, or 0 if it doesn't.
static UIPopoverArrowDirection CDControlsArrow(UIPopoverPresentationController *pop) {
    UIView *src = [pop.sourceItem isKindOfClass:[UIView class]] ? (UIView *)pop.sourceItem : pop.sourceView;
    if (!src) return 0;
    for (UIView *v = src; v; v = v.superview) {
        if ([v isKindOfClass:[CDControlsView class]])
            return ((CDControlsView *)v).horizontal ? UIPopoverArrowDirectionUp : UIPopoverArrowDirectionRight;
    }
    return 0;
}

static BOOL CDIsOverflowMenu(UIViewController *vc) {
    return vc && strstr(class_getName(object_getClass(vc)), "OverflowMenuHostingController") != NULL;
}

// The size for the overflow menu's popover: as tall as the screen allows
// when it opens from our controls, otherwise what Chrome asked for.
static CGSize CDOverflowMenuSize(UIViewController *menu, CGSize asked) {
    if (!CDPref(kCDPrefTallMenu) || menu.modalPresentationStyle != UIModalPresentationPopover) return asked;
    UIPopoverPresentationController *pop = menu.popoverPresentationController;
    if (!pop || !CDControlsArrow(pop)) return asked;
    UIView *src = [pop.sourceItem isKindOfClass:[UIView class]] ? (UIView *)pop.sourceItem : pop.sourceView;
    UIWindow *win = src.window;
    if (!win || win.traitCollection.horizontalSizeClass != UIUserInterfaceSizeClassRegular) return asked;
    CGFloat room = CGRectGetHeight(win.safeAreaLayoutGuide.layoutFrame) - 2 * 12;
    if (room <= asked.height) return asked;
    return CGSizeMake(asked.width, room);
}

#pragma mark - Page padding after rotating

// Chrome pads the page by the bars' heights, but only re-reads them when
// the bars move. After a rotation into a layout without a top bar (unfolded
// portrait -> landscape) the old top padding stays until the first scroll.
// Re-apply it once the rotation has finished.
static void CDInstallViewportRefreshHook(void) {
    SEL sel = @selector(viewWillTransitionToSize:withTransitionCoordinator:);
    SEL update = NSSelectorFromString(@"updateBrowserViewportForFullscreenProgress:");
    Class bvc = NSClassFromString(@"BrowserViewController");
    if (!bvc || ![bvc instancesRespondToSelector:update]) return;
    CDHook(@"BrowserViewController", sel, ^id(IMP orig) {
        return ^(UIViewController *self, CGSize size, id<UIViewControllerTransitionCoordinator> coord) {
            ((void (*)(id, SEL, CGSize, id))orig)(self, sel, size, coord);
            __weak UIViewController *weakSelf = self;
            void (^refresh)(void) = ^{
                UIViewController *s = weakSelf;
                if (!s.viewIfLoaded.window || CDModeForView(s.view) == CDModeNone) return;
                ((void (*)(id, SEL, CGFloat))objc_msgSend)(s, update, 1.0);
                CDDebug("re-applied page padding after rotation");
            };
            if (coord) [coord animateAlongsideTransition:nil completion:^(id ctx) { dispatch_async(dispatch_get_main_queue(), refresh); }];
            else dispatch_async(dispatch_get_main_queue(), refresh);
        };
    });
}

// Next IA's overflow menu sizes its popover to the room below the button,
// which at the bottom of the rail is only the destinations row. Beside the
// rail there's room for the whole height of the screen. Its class is a
// Swift generic made on first use, so hook it when it's first presented.
// The overflow menu from our controls (popover or sheet) is Liquid Glass: Chrome's opaque
// fills (the panel, the list and its section backgrounds) are cleared and a
// glass layer goes behind them.
static const void *kCDMenuGlassKey = &kCDMenuGlassKey;

static BOOL CDInGlassMenu(UIView *v) {
    for (UIView *s = v; s; s = s.superview)
        if (objc_getAssociatedObject(s, kCDMenuGlassKey)) return YES;
    return NO;
}

static BOOL CDIsMenuFill(UIView *v) {
    if ([v isKindOfClass:[UICollectionView class]]) return YES;
    const char *n = class_getName(object_getClass(v));
    return strstr(n, "SectionBackgroundColorDecorationView") || strstr(n, "OverflowMenuContainerView");
}

static void CDHookClearFill(Class cls) {
    static NSMutableSet *done;
    if (!done) done = [NSMutableSet set];
    NSString *name = NSStringFromClass(cls);
    if ([done containsObject:name]) return;
    [done addObject:name];
    SEL sel = @selector(setBackgroundColor:);
    CDHook(name, sel, ^id(IMP orig) {
        return ^(UIView *self, UIColor *c) {
            if (c && CDIsMenuFill(self) && CDInGlassMenu(self)) c = UIColor.clearColor;
            ((void (*)(id, SEL, UIColor *))orig)(self, sel, c);
        };
    });
}

static void CDClearMenuFills(UIView *v, int depth) {
    if (depth > 14) return;
    if (CDIsMenuFill(v)) {
        CDHookClearFill(object_getClass(v));
        if (v.backgroundColor && CGColorGetAlpha(v.backgroundColor.CGColor) > 0) v.backgroundColor = UIColor.clearColor;
    }
    for (UIView *s in v.subviews) CDClearMenuFills(s, depth + 1);
}

// SwiftUI paints the menu's fills as plain layers and keeps resetting their
// colours, but leaves hidden and opacity alone: the full-size panel fill is
// hidden and the tiles and row cards are made translucent.
static BOOL CDIsSwiftUILayer(CALayer *l) {
    id d = l.delegate;
    return d && strstr(class_getName(object_getClass(d)), "SwiftUILayerDelegate") != NULL;
}

static void CDGlassLayers(CALayer *l, CGSize box, int depth) {
    if (depth > 30) return;
    CGColorRef c = l.backgroundColor;
    if (c && CGColorGetAlpha(c) > 0.9 && CDIsSwiftUILayer(l)) {
        CGSize sz = l.bounds.size;
        if (sz.width >= box.width * 0.9 && sz.height >= box.height * 0.9) l.hidden = YES;
        else if (sz.width >= 40 && sz.height >= 40) l.opacity = 0.35;
    }
    for (CALayer *s in l.sublayers) CDGlassLayers(s, box, depth + 1);
}

static void CDRefreshGlassMenu(UIView *box) {
    UIView *host = nil;
    for (UIView *v in box.subviews)
        if (strstr(class_getName(object_getClass(v)), "OverflowMenuContainerView")) host = v;
    if (!host) return;
    CDClearMenuFills(host, 0);
    CDGlassLayers(host.layer, box.bounds.size, 0);
}

// Rows and tiles made while scrolling get the same treatment.
static void CDHookGlassRelayout(Class cls) {
    static NSMutableSet *done;
    if (!done) done = [NSMutableSet set];
    NSString *name = NSStringFromClass(cls);
    if ([done containsObject:name]) return;
    [done addObject:name];
    SEL sel = @selector(layoutSubviews);
    CDHook(name, sel, ^id(IMP orig) {
        return ^(UIView *self) {
            ((void (*)(id, SEL))orig)(self, sel);
            for (UIView *s = self.superview; s; s = s.superview)
                if (objc_getAssociatedObject(s, kCDMenuGlassKey)) { CDRefreshGlassMenu(s); break; }
        };
    });
}

static void CDHookScrollers(UIView *v, int depth) {
    if (depth > 14) return;
    if ([v isKindOfClass:[UIScrollView class]]) CDHookGlassRelayout(object_getClass(v));
    for (UIView *s in v.subviews) CDHookScrollers(s, depth + 1);
}

static void CDApplyMenuGlass(UIViewController *menu) {
    if (!CDPref(kCDPrefGlassMenu) || menu.modalPresentationStyle != UIModalPresentationPopover) return;
    UIPopoverPresentationController *pop = menu.popoverPresentationController;
    UIView *host = menu.viewIfLoaded, *box = host.superview;
    if (!pop || !CDControlsArrow(pop) || !box) return;
    // Unfolded it's a popover beside the controls; folded it's a sheet. Both
    // get the glass: the host sits in a plain container either way.
    UIVisualEffectView *glass = objc_getAssociatedObject(box, kCDMenuGlassKey);
    if (!glass) {
        glass = [[UIVisualEffectView alloc] initWithEffect:CDGlassEffect(NO)];
        glass.userInteractionEnabled = NO;
        glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        glass.layer.cornerCurve = kCACornerCurveContinuous;
        objc_setAssociatedObject(box, kCDMenuGlassKey, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [box insertSubview:glass atIndex:0];
        CDDebug("overflow menu: glass");
    }
    CGFloat radius = 0;
    for (UIView *s = box; s && radius <= 0; s = s.superview) radius = s.layer.cornerRadius;
    glass.layer.cornerRadius = radius > 0 ? radius : 26;
    glass.frame = box.bounds;
    CDRefreshGlassMenu(box);
    CDHookScrollers(host, 0);
    // SwiftUI commits its layers after this layout pass.
    __weak UIView *weakBox = box;
    for (NSNumber *t in @[@0, @0.1, @0.35]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(t.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIView *b = weakBox;
            if (b.window) CDRefreshGlassMenu(b);
        });
    }
}

static void CDHookOverflowMenuClass(Class cls) {
    static NSMutableSet *done;
    if (!done) done = [NSMutableSet set];
    NSString *name = NSStringFromClass(cls);
    if ([done containsObject:name]) return;
    [done addObject:name];
    SEL size = @selector(setPreferredContentSize:);
    CDHook(name, size, ^id(IMP orig) {
        return ^(UIViewController *self, CGSize s) {
            CGSize want = CDOverflowMenuSize(self, s);
            if (!CGSizeEqualToSize(want, s)) CDDebug("overflow menu popover %.0fx%.0f -> %.0fx%.0f", s.width, s.height, want.width, want.height);
            ((void (*)(id, SEL, CGSize))orig)(self, size, want);
        };
    });
    SEL layout = @selector(viewDidLayoutSubviews);
    CDHook(name, layout, ^id(IMP orig) {
        return ^(UIViewController *self) {
            ((void (*)(id, SEL))orig)(self, layout);
            CDApplyMenuGlass(self);
        };
    });
}

static void CDInstallPopoverHooks(void) {
    // The menu's class exists once Chrome first makes one; hook it as it's
    // presented (folded it's a sheet, which never runs the popover hooks).
    SEL present = @selector(presentViewController:animated:completion:);
    CDHook(@"UIViewController", present, ^id(IMP orig) {
        return ^(UIViewController *self, UIViewController *vc, BOOL animated, id completion) {
            if (CDIsOverflowMenu(vc)) CDHookOverflowMenuClass(object_getClass(vc));
            ((void (*)(id, SEL, id, BOOL, id))orig)(self, present, vc, animated, completion);
        };
    });
    SEL set = @selector(setPermittedArrowDirections:);
    CDHook(@"UIPopoverPresentationController", set, ^id(IMP orig) {
        return ^(UIPopoverPresentationController *self, UIPopoverArrowDirection dirs) {
            UIPopoverArrowDirection ours = CDControlsArrow(self);
            ((void (*)(id, SEL, UIPopoverArrowDirection))orig)(self, set, ours ?: dirs);
        };
    });
    // Also when Chrome never sets a direction (the default is any).
    SEL begin = @selector(presentationTransitionWillBegin);
    CDHook(@"UIPopoverPresentationController", begin, ^id(IMP orig) {
        return ^(UIPopoverPresentationController *self) {
            UIPopoverArrowDirection ours = CDControlsArrow(self);
            if (ours && self.permittedArrowDirections != ours) {
                self.permittedArrowDirections = ours;
                CDDebug("popover from the controls: arrow %{public}s", ours == UIPopoverArrowDirectionUp ? "up" : "right");
            }
            ((void (*)(id, SEL))orig)(self, begin);
            // Re-apply the menu's size now that the popover knows its source.
            UIViewController *menu = self.presentedViewController;
            if (ours && CDIsOverflowMenu(menu)) {
                CDHookOverflowMenuClass(object_getClass(menu));
                menu.preferredContentSize = menu.preferredContentSize;
            }
        };
    });
}

#pragma mark - Next IA toolbar

// Chrome's Next IA toolbar (ToolbarViewController, one for the top and one
// for the bottom). Only the bottom one becomes the pill.
static BOOL CDIsBottomNextIA(UIViewController *vc) {
    return vc.isViewLoaded && !CDIvarBool(vc, "_topPosition");
}

// The pill is placed from the bottom of the window, but Chrome's bottom
// toolbar ends above that (with Next IA it leaves 68pt for its app bar), and
// UIKit only hit-tests inside a view's bounds: taps on the lower part of the
// pill and the Share button fell through to the page. In a Duo layout, a
// tap outside the toolbar goes to whichever of its visible controls is
// drawn there.
static UIView *CDHitOutsideBounds(UIView *view, CGPoint point, UIEvent *event) {
    for (UIView *sub in view.subviews.reverseObjectEnumerator) {
        if (sub.hidden || sub.alpha < 0.01 || !sub.userInteractionEnabled) continue;
        CGPoint q = [view convertPoint:point toView:sub];
        if ([sub pointInside:q withEvent:event]) {
            UIView *hit = [sub hitTest:q withEvent:event];
            if (hit) return hit;
        }
        UIView *deeper = CDHitOutsideBounds(sub, q, event);
        if (deeper) return deeper;
    }
    return nil;
}

static void CDInstallToolbarTapHooks(void) {
    SEL sel = @selector(hitTest:withEvent:);
    for (NSString *cls in @[@"ToolbarView", @"SecondaryToolbarView"]) {
        CDHook(cls, sel, ^id(IMP orig) {
            return ^UIView *(UIView *self, CGPoint point, UIEvent *event) {
                UIView *hit = ((UIView *(*)(id, SEL, CGPoint, UIEvent *))orig)(self, sel, point, event);
                if (hit || [self pointInside:point withEvent:event]) return hit;
                if (self.hidden || self.alpha < 0.01 || !self.userInteractionEnabled) return hit;
                if (![objc_getAssociatedObject(self, &kCDTapsOutsideKey) boolValue]) return hit;
                return CDHitOutsideBounds(self, point, event);
            };
        });
    }
}

static void CDInstallNextIAToolbarHooks(void) {
    NSString *const kVC = @"ToolbarViewController";
    if (!NSClassFromString(kVC)) return;

    CDHook(kVC, @selector(viewDidLayoutSubviews), ^id(IMP orig) {
        return ^(UIViewController *self) {
            ((void (*)(id, SEL))orig)(self, @selector(viewDidLayoutSubviews));
            if (CDIsBottomNextIA(self)) CDApply(self);
        };
    });

    CDHook(kVC, @selector(viewWillTransitionToSize:withTransitionCoordinator:), ^id(IMP orig) {
        return ^(UIViewController *self, CGSize size, id<UIViewControllerTransitionCoordinator> coordinator) {
            ((void (*)(id, SEL, CGSize, id))orig)(self, @selector(viewWillTransitionToSize:withTransitionCoordinator:), size, coordinator);
            if (!CDIsBottomNextIA(self)) return;
            __weak UIViewController *weakSelf = self;
            [coordinator animateAlongsideTransition:nil completion:^(id ctx) { CDApply(weakSelf); }];
        };
    });

    // Chrome shows and hides the bar's buttons as state changes; keep them
    // hidden while the pill is ours.
    for (NSString *s in @[@"updateToolbarElementsVisibility", @"updateBackgroundColors", @"updateSeparatorVisibility"]) {
        SEL sel = NSSelectorFromString(s);
        CDHook(kVC, sel, ^id(IMP orig) {
            return ^(UIViewController *self) {
                ((void (*)(id, SEL))orig)(self, sel);
                if (CDIsBottomNextIA(self) && CDActiveMode(self) != CDModeNone) [self.view setNeedsLayout];
            };
        });
    }

    // On the new tab page Next IA hides the bottom toolbar (its fakebox is
    // the address bar there). Keep it, so the rail and pill stay, as in
    // Chrome's classic layout.
    SEL hideSel = NSSelectorFromString(@"shouldHideToolbar");
    CDHook(kVC, hideSel, ^id(IMP orig) {
        return ^BOOL(UIViewController *self) {
            BOOL hide = ((BOOL (*)(id, SEL))orig)(self, hideSel);
            if (hide && CDIsBottomNextIA(self) && CDModeForView(self.view) != CDModeNone &&
                CDIvarBool(self, "_NTPVisible")) return NO;
            return hide;
        };
    });

    // ... and it fades the toolbar in as the new tab page scrolls; keep it shown.
    for (NSString *n in @[@"setNTPScrollProgress:", @"setNTPScrollProgressForToolbar:", @"setNTPScrollProgressForOmnibox:"]) {
        SEL sel = NSSelectorFromString(n);
        CDHook(kVC, sel, ^id(IMP orig) {
            return ^(UIViewController *self, double progress) {
                BOOL ours = CDIsBottomNextIA(self) && CDModeForView(self.view) != CDModeNone;
                ((void (*)(id, SEL, double))orig)(self, sel, ours ? 1.0 : progress);
            };
        });
    }

    CDHook(kVC, @selector(updateForFullscreenProgress:), ^id(IMP orig) {
        return ^(UIViewController *self, CGFloat progress) {
            ((void (*)(id, SEL, CGFloat))orig)(self, @selector(updateForFullscreenProgress:), progress);
            if (!CDIsBottomNextIA(self)) return;
            objc_setAssociatedObject(self, &kCDProgressKey, @(progress), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            CDMode mode = CDActiveMode(self);
            if (mode != CDModeNone) {
                CDLayoutPill(self, mode, mode == CDModeRail ? CDRailFrame(self.view.superview) : CGRectZero);
                [self.view.superview layoutIfNeeded];
            }
        };
    });

    // State Chrome pushes to the toolbar: mirror it on our controls.
    NSArray<NSString *> *oneBool = @[@"setCanGoBack:", @"setCanReload:", @"setCanStop:", @"setShareEnabled:",
                                     @"setNewTabEnabled:"];
    for (NSString *s in oneBool) {
        SEL sel = NSSelectorFromString(s);
        CDHook(kVC, sel, ^id(IMP orig) {
            return ^(UIViewController *self, BOOL a) {
                ((void (*)(id, SEL, BOOL))orig)(self, sel, a);
                CDControlsView *c = CDControlsForWindow(self.viewIfLoaded.window);
                if (c.nextIA) { c.loading = CDIvarBool(c.toolbarVC, "_isLoading"); [c syncFromChrome]; }
            };
        });
    }
    SEL fwd = NSSelectorFromString(@"setCanGoForward:animated:");
    CDHook(kVC, fwd, ^id(IMP orig) {
        return ^(UIViewController *self, BOOL a, BOOL b) {
            ((void (*)(id, SEL, BOOL, BOOL))orig)(self, fwd, a, b);
            [CDControlsForWindow(self.viewIfLoaded.window) syncFromChrome];
        };
    });
    SEL tabs = NSSelectorFromString(@"updateTabCount:");
    CDHook(kVC, tabs, ^id(IMP orig) {
        return ^(UIViewController *self, unsigned long long n) {
            ((void (*)(id, SEL, unsigned long long))orig)(self, tabs, n);
            [CDControlsForWindow(self.viewIfLoaded.window) syncFromChrome];
        };
    });
    SEL ntp = NSSelectorFromString(@"setNTPVisible:isLoading:loadingProgress:");
    CDHook(kVC, ntp, ^id(IMP orig) {
        return ^(UIViewController *self, BOOL visible, BOOL loading, double progress) {
            ((void (*)(id, SEL, BOOL, BOOL, double))orig)(self, ntp, visible, loading, progress);
            CDControlsView *c = CDControlsForWindow(self.viewIfLoaded.window);
            if (c.nextIA && CDIsBottomNextIA(self)) { c.loading = loading; [c syncFromChrome]; }
        };
    });

    // The app bar shows in the tab grid only.
    SEL grid = NSSelectorFromString(@"setTabGridVisible:");
    CDHook(@"AppBarViewController", grid, ^id(IMP orig) {
        return ^(UIViewController *self, BOOL visible) {
            ((void (*)(id, SEL, BOOL))orig)(self, grid, visible);
            UIWindow *w = self.viewIfLoaded.window;
            UIViewController *tb = CDOwningViewController(CDBottomToolbarView(w));
            CDUpdateAppBar(w, tb ? CDActiveMode(tb) : CDModeNone);
        };
    });
}

#pragma mark - Collapsed pill shows the registrable domain

// "en.wikipedia.org" -> "wikipedia.org", "news.bbc.co.uk" -> "bbc.co.uk".
// A short list of common second-level labels under two-letter country TLDs
// stands in for the full public suffix list. Anything that isn't a plain
// host name (search terms, IPs, chrome:// pages) is left as it is.
static NSString *CDRegistrableDomain(NSString *text) {
    if (text.length == 0 || [text rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@" /:"]].location != NSNotFound)
        return text;
    NSArray<NSString *> *labels = [text.lowercaseString componentsSeparatedByString:@"."];
    if (labels.count <= 2) return text;
    if ([[labels componentsJoinedByString:@""] rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location == NSNotFound)
        return text;   // IPv4 address
    static NSSet *slds;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        slds = [NSSet setWithArray:@[@"co", @"com", @"org", @"net", @"ac", @"gov", @"edu", @"ltd", @"plc",
                                     @"me", @"sch", @"nhs", @"police", @"mod", @"ne", @"or", @"go", @"gob", @"nic"]];
    });
    NSUInteger keep = (labels.lastObject.length == 2 && [slds containsObject:labels[labels.count - 2]]) ? 3 : 2;
    if (labels.count <= keep) return text;
    NSArray *orig = [text componentsSeparatedByString:@"."];
    return [[orig subarrayWithRange:NSMakeRange(orig.count - keep, keep)] componentsJoinedByString:@"."];
}

static char kCDFullLabelKey, kCDCollapsedKey;

static void CDInstallLocationLabelHooks(void) {
    NSString *const kSteady = @"LocationBarSteadyView";
    SEL setText = NSSelectorFromString(@"setLocationLabelText:clipTail:");
    __block IMP origSetText = NULL;

    void (^show)(UIView *) = ^(UIView *steady) {
        id full = objc_getAssociatedObject(steady, &kCDFullLabelKey);
        if (!full || !origSetText) return;
        BOOL collapsed = [objc_getAssociatedObject(steady, &kCDCollapsedKey) boolValue] && CDModeForView(steady) != CDModeNone;
        NSString *plain = [full isKindOfClass:[NSAttributedString class]] ? [full string] : full;
        id text = full;
        if (collapsed && CDPref(kCDPrefShortDomain) && [plain isKindOfClass:[NSString class]]) {
            NSString *shortText = CDRegistrableDomain(plain);
            if (![shortText isEqualToString:plain]) text = shortText;
        }
        ((void (*)(id, SEL, id, BOOL))origSetText)(steady, setText, text, NO);
    };

    CDHook(kSteady, setText, ^id(IMP orig) {
        origSetText = orig;
        return ^(UIView *self, id text, BOOL clipTail) {
            objc_setAssociatedObject(self, &kCDFullLabelKey, text, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            BOOL collapsed = [objc_getAssociatedObject(self, &kCDCollapsedKey) boolValue] && CDModeForView(self) != CDModeNone;
            if (collapsed) show(self);
            else ((void (*)(id, SEL, id, BOOL))orig)(self, setText, text, clipTail);
        };
    });

    SEL collapse = NSSelectorFromString(@"setFullScreenCollapsedMode:");
    CDHook(kSteady, collapse, ^id(IMP orig) {
        return ^(UIView *self, BOOL collapsed) {
            ((void (*)(id, SEL, BOOL))orig)(self, collapse, collapsed);
            BOOL was = [objc_getAssociatedObject(self, &kCDCollapsedKey) boolValue];
            objc_setAssociatedObject(self, &kCDCollapsedKey, @(collapsed), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (was != collapsed) show(self);
        };
    });
}

#pragma mark - Phone layout on the inner display

// On the inner display Chrome sees a regular width and uses its iPad layout
// (tab strip, every button in a top toolbar, address bar at the top). In
// both our layouts, present Chrome's scene a compact width instead, so it
// uses its phone layout: bottom address bar (per its setting) and no tab
// strip.
static void CDUpdateSizeClassOverride(UIViewController *vc) {
    if (@available(iOS 17.0, *)) {
        UIWindowScene *scene = vc.view.window.windowScene;
        if (!scene) return;
        BOOL regular = scene.traitCollection.horizontalSizeClass == UIUserInterfaceSizeClassRegular;
        BOOL want = regular && CDModeForView(vc.view) != CDModeNone;
        BOOL has = [vc.traitOverrides containsTrait:UITraitHorizontalSizeClass.class];
        if (want == has) return;
        CDDebug("compact width override %{public}s", want ? "on" : "off");
        if (want) vc.traitOverrides.horizontalSizeClass = UIUserInterfaceSizeClassCompact;
        else [vc.traitOverrides removeTrait:UITraitHorizontalSizeClass.class];
    }
}

static void CDInstallSceneHooks(void) {
    CDHook(@"SceneViewController", @selector(viewWillLayoutSubviews), ^id(IMP orig) {
        return ^(UIViewController *self) {
            CDUpdateSizeClassOverride(self);
            ((void (*)(id, SEL))orig)(self, @selector(viewWillLayoutSubviews));
        };
    });
}

#pragma mark - Out of the box: default flags and address bar on top

// Chrome's defaults put the address bar on top. Make that work without the
// user changing anything.

// Address bar: in the Duo layouts Chrome is told the bottom position is on
// (the user's saved setting isn't changed), so the address bar becomes the
// bottom pill. Back in Chrome's own layout it follows the setting again.
static NSHashTable *gCDToolbarMediators;

static BOOL CDAnyWindowInDuoLayout(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows)
            if (CDModeForView(w) != CDModeNone) return YES;
    }
    return NO;
}

static void CDRefreshOmniboxPosition(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        SEL sel = NSSelectorFromString(@"updateToolbarPosition");
        for (id m in gCDToolbarMediators.allObjects)
            if ([m respondsToSelector:sel]) ((void (*)(id, SEL))objc_msgSend)(m, sel);
    });
}

static void CDInstallOmniboxPositionHooks(void) {
    gCDToolbarMediators = [NSHashTable weakObjectsHashTable];
    SEL sel = NSSelectorFromString(@"isBottomOmniboxPrefEnabled");
    CDHook(@"MainToolbarMediator", sel, ^id(IMP orig) {
        return ^BOOL(id self) {
            [gCDToolbarMediators addObject:self];
            if (CDAnyWindowInDuoLayout()) return YES;
            return ((BOOL (*)(id, SEL))orig)(self, sel);
        };
    });
}

#pragma mark - Page content within the safe area

// WebKit lays a page out inside the safe area already (382pt wide when
// folded, left of the column), but still tells it the column is there:
// env(safe-area-inset-right) is 84. Pages that honour safe areas
// (viewport-fit=cover: YouTube, ...) then inset by another 84pt and use
// only 298pt. In our layouts, report no left/right safe area to the page;
// top and bottom stay as WebKit works them out (safe area minus what the
// toolbars already cover).
static const void *kCDUnobscuredKey = &kCDUnobscuredKey;

static void CDUpdateWebSafeArea(UIView *web) {
    SEL setSel = NSSelectorFromString(@"_setUnobscuredSafeAreaInsets:");
    if (![web respondsToSelector:setSel]) return;
    BOOL ours = web.window && CDModeForView(web) != CDModeNone && CDPref(kCDPrefPageSafeArea);
    BOOL wasSet = [objc_getAssociatedObject(web, kCDUnobscuredKey) boolValue];
    if (!ours && !wasSet) return;
    UIEdgeInsets safe = web.safeAreaInsets;
    UIEdgeInsets obscured = UIEdgeInsetsZero;
    SEL obsSel = NSSelectorFromString(@"_obscuredInsets");
    if ([web respondsToSelector:obsSel])
        obscured = ((UIEdgeInsets (*)(id, SEL))objc_msgSend)(web, obsSel);
    UIEdgeInsets u = UIEdgeInsetsMake(MAX(0, safe.top - obscured.top), 0,
                                      MAX(0, safe.bottom - obscured.bottom), 0);
    if (!ours) {
        // Back to Chrome's own layout: hand the safe area back to WebKit.
        SEL resetSel = NSSelectorFromString(@"_resetUnobscuredSafeAreaInsets");
        objc_setAssociatedObject(web, kCDUnobscuredKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if ([web respondsToSelector:resetSel]) {
            ((void (*)(id, SEL))objc_msgSend)(web, resetSel);
            return;
        }
        u.left = MAX(0, safe.left - obscured.left);
        u.right = MAX(0, safe.right - obscured.right);
    } else {
        objc_setAssociatedObject(web, kCDUnobscuredKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    ((void (*)(id, SEL, UIEdgeInsets))objc_msgSend)(web, setSel, u);
}

static void CDUpdateAllWebSafeAreas(void) {
    Class wk = NSClassFromString(@"WKWebView");
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:w];
            while (stack.count) {
                UIView *v = stack.lastObject;
                [stack removeLastObject];
                if ([v isKindOfClass:wk]) CDUpdateWebSafeArea(v);
                else [stack addObjectsFromArray:v.subviews];
            }
        }
    }
}

static void CDInstallWebSafeAreaHooks(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:kCDPrefsChanged object:nil queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *n) { CDUpdateAllWebSafeAreas(); }];
    Class wk = NSClassFromString(@"WKWebView");
    CDDebug("WebKit safe area: set %d reset %d obscured %d",
            [wk instancesRespondToSelector:NSSelectorFromString(@"_setUnobscuredSafeAreaInsets:")],
            [wk instancesRespondToSelector:NSSelectorFromString(@"_resetUnobscuredSafeAreaInsets")],
            [wk instancesRespondToSelector:NSSelectorFromString(@"_obscuredInsets")]);
    SEL safeSel = @selector(safeAreaInsetsDidChange);
    CDHook(@"WKWebView", safeSel, ^id(IMP orig) {
        return ^(UIView *self) {
            ((void (*)(id, SEL))orig)(self, safeSel);
            CDUpdateWebSafeArea(self);
        };
    });
    SEL moveSel = @selector(didMoveToWindow);
    CDHook(@"WKWebView", moveSel, ^id(IMP orig) {
        return ^(UIView *self) {
            ((void (*)(id, SEL))orig)(self, moveSel);
            CDUpdateWebSafeArea(self);
        };
    });
    // The toolbars change how much of the bottom they cover as they
    // collapse and expand.
    SEL obsSel = NSSelectorFromString(@"_setObscuredInsets:");
    CDHook(@"WKWebView", obsSel, ^id(IMP orig) {
        return ^(UIView *self, UIEdgeInsets in) {
            ((void (*)(id, SEL, UIEdgeInsets))orig)(self, obsSel, in);
            CDUpdateWebSafeArea(self);
        };
    });
}

// The new tab page centres its modules (shortcuts, Magic Stack, Discover
// cards) in the safe area but sizes them from the page's full width, so
// with the right-hand column they were 48pt too wide and cut off at both
// edges. Size them from the safe width instead.
static void CDInstallNewTabPageHooks(void) {
    SEL sel = @selector(updateModuleWidthWithWidth:);
    CDHook(@"NewTabPageViewController", sel, ^id(IMP orig) {
        return ^(UIViewController *self, CGFloat width) {
            UIView *v = self.isViewLoaded ? self.view : nil;
            if (v && CDModeForView(v) != CDModeNone) {
                UIEdgeInsets safe = v.safeAreaInsets;
                width = MAX(0, MIN(width, v.bounds.size.width) - safe.left - safe.right);
            }
            ((void (*)(id, SEL, CGFloat))orig)(self, sel, width);
        };
    });
}

// The Discover feed below the modules sizes its cards from the window
// (+defaultCardWidthForSize:), so it had the same problem. Ask it for the
// width at the feed's own size, which already leaves out the column.
static void CDInstallFeedHooks(void) {
    Class cls = NSClassFromString(@"DSCContentCollectionView");
    SEL sizeSel = NSSelectorFromString(@"defaultCardWidthForSize:");
    Method cm = cls ? class_getClassMethod(cls, sizeSel) : NULL;
    const char *enc = cm ? method_getTypeEncoding(cm) : NULL;
    BOOL takesSize = enc && strstr(enc, "{CGSize=dd}") && enc[0] == 'd';
    if (!takesSize) CDDebug("feed card width hook: +defaultCardWidthForSize: is %{public}s", enc ?: "missing");
    SEL sel = NSSelectorFromString(@"getDefaultCardWidth");
    CDHook(@"DSCContentCollectionView", sel, ^id(IMP orig) {
        return ^CGFloat(UIView *self) {
            CGFloat w = ((CGFloat (*)(id, SEL))orig)(self, sel);
            UIWindow *win = self.window;
            if (!win || CDModeForView(self) == CDModeNone) return w;
            CGFloat avail = self.bounds.size.width;
            if (avail <= 0 || avail >= win.bounds.size.width) return w;
            CGFloat fit;
            if (takesSize)
                fit = ((CGFloat (*)(id, SEL, CGSize))objc_msgSend)(cls, sizeSel, self.bounds.size);
            else
                fit = w - (win.bounds.size.width - avail);
            fit = MIN(w, MAX(0, fit));
            if (fit != w) CDDebug("feed card width %.1f -> %.1f (feed %.1f wide)", w, fit, avail);
            return fit;
        };
    });
}

// The Magic Stack is a sideways carousel whose next card peeks out past
// the safe area, behind the controls. Mask the feed (which doesn't scroll
// itself) at the safe area's sides only, so the page still runs under the
// address pill down to the screen edge.
static const void *kCDFeedMaskKey = &kCDFeedMaskKey;

static void CDInstallFeedMaskHooks(void) {
    SEL sel = @selector(viewDidLayoutSubviews);
    CDHook(@"FeedWrapperViewController", sel, ^id(IMP orig) {
        return ^(UIViewController *self) {
            ((void (*)(id, SEL))orig)(self, sel);
            UIView *v = self.view;
            CALayer *mask = objc_getAssociatedObject(self, kCDFeedMaskKey);
            UIEdgeInsets safe = v.safeAreaInsets;
            BOOL want = CDModeForView(v) != CDModeNone && (safe.left > 0 || safe.right > 0);
            if (!want) {
                if (mask && v.layer.mask == mask) v.layer.mask = nil;
                return;
            }
            if (!mask) {
                mask = [CALayer layer];
                mask.backgroundColor = UIColor.blackColor.CGColor;
                objc_setAssociatedObject(self, kCDFeedMaskKey, mask, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            CGRect b = v.bounds;
            mask.frame = CGRectMake(safe.left, 0, MAX(0, b.size.width - safe.left - safe.right), b.size.height);
            v.layer.mask = mask;
            [CATransaction commit];
        };
    });
}

#pragma mark - Sideloading

// A re-signed Chrome usually has no App Group entitlement (wildcard
// profiles can't carry one), and Chrome CHECK-fails at launch when its
// shared container is nil. Give it a private folder in its own container
// instead. Only Chrome itself uses it then; its extensions can't share data.
static void CDInstallAppGroupFallback(void) {
    SEL sel = @selector(containerURLForSecurityApplicationGroupIdentifier:);
    CDHook(@"NSFileManager", sel, ^id(IMP orig) {
        return ^NSURL *(NSFileManager *self, NSString *group) {
            NSURL *url = ((NSURL *(*)(id, SEL, NSString *))orig)(self, sel, group);
            if (url || group.length == 0) return url;
            NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:
                              [@"Library/AppGroups" stringByAppendingPathComponent:group]];
            [self createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
            static dispatch_once_t once;
            dispatch_once(&once, ^{ CDDebug("no app group container; using %{public}@", path); });
            return [NSURL fileURLWithPath:path isDirectory:YES];
        };
    });
}

#pragma mark - Chrome's Next IA flag

// The ChromeDuo layouts are made for Chrome's classic toolbars. Next IA
// (chrome://flags#chrome-next-ia, on by default) replaces them with a layout
// that varies by device and Chrome version. chrome://flags keeps its choices
// in Local State (browser.enabled_labs_experiments, "chrome-next-ia@2" is
// Disabled). This runs before Chrome reads that file, so the choice applies
// to this launch. Turning the setting off puts the flag back to Default, if
// it was ChromeDuo that set it.
static NSString *const kCDNextIAFlag = @"chrome-next-ia";
static NSString *const kCDNextIAForcedKey = @"ChromeDuo.forcedNextIAOff";

static void CDApplyNextIAFlag(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    BOOL want = CDPref(kCDPrefEnabled) && CDPref(kCDPrefNoNextIA);
    BOOL forced = [d boolForKey:kCDNextIAForcedKey];
    if (!want && !forced) return;

    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Google/Chrome"];
    NSString *path = [dir stringByAppendingPathComponent:@"Local State"];
    NSMutableDictionary *root = nil;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data) {
        id json = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
        if (![json isKindOfClass:NSMutableDictionary.class]) { CDDebug("Local State unreadable; Next IA left as is"); return; }
        root = json;
    } else {
        if (!want) { [d removeObjectForKey:kCDNextIAForcedKey]; return; }
        root = [NSMutableDictionary dictionary];   // first launch: Chrome merges its defaults in
    }
    NSMutableDictionary *browser = [root[@"browser"] isKindOfClass:NSDictionary.class] ? [root[@"browser"] mutableCopy] : [NSMutableDictionary dictionary];
    NSArray *old = [browser[@"enabled_labs_experiments"] isKindOfClass:NSArray.class] ? browser[@"enabled_labs_experiments"] : @[];
    NSMutableArray *flags = [NSMutableArray array];
    for (id f in old) {
        if ([f isKindOfClass:NSString.class] && [(NSString *)f hasPrefix:[kCDNextIAFlag stringByAppendingString:@"@"]]) continue;
        [flags addObject:f];
    }
    if (want) [flags addObject:[kCDNextIAFlag stringByAppendingString:@"@2"]];
    if ([flags isEqualToArray:old]) {
        if (want) [d setBool:YES forKey:kCDNextIAForcedKey]; else [d removeObjectForKey:kCDNextIAForcedKey];
        return;
    }
    browser[@"enabled_labs_experiments"] = flags;
    root[@"browser"] = browser;
    NSData *out = [NSJSONSerialization dataWithJSONObject:root options:0 error:nil];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    if (out && [out writeToFile:path options:NSDataWritingAtomic error:nil]) {
        if (want) [d setBool:YES forKey:kCDNextIAForcedKey]; else [d removeObjectForKey:kCDNextIAForcedKey];
        CDDebug("Next IA flag %{public}s", want ? "set to Disabled" : "back to Default");
    }
}

#pragma mark - Launching without the extended address space

// Chrome's allocator (PartitionAlloc) reserves a very large address range
// as Chrome starts, which needs the extended-virtual-addressing
// entitlement. A re-signed sideload doesn't have it, and Chrome stops itself
// before main (SIGTRAP). Chromium reserves much less for its test-runner
// apps, which it spots by the executable path ending in "Runner"
// (PartitionAddressSpace's IsIOSTestProcess, via _NSGetExecutablePath).
// This constructor runs before Chrome's own static initializers, so point
// Chrome's import of _NSGetExecutablePath at a version that adds "Runner"
// to the path, and put the real one back once the app's run loop starts.
// patch-ipa.sh can instead rename the executable; then this isn't needed.
static int (*gCDRealGetExePath)(char *, uint32_t *);
static void **gCDExePathSlot;

static int CDGetExePath(char *buf, uint32_t *size) {
    static const char kSuffix[] = "Runner";
    const uint32_t extra = sizeof(kSuffix) - 1;
    int rv = gCDRealGetExePath(buf, size);
    if (rv != 0) { *size += extra; return rv; }   // caller asked for the size
    size_t n = strlen(buf);
    if (n < 7 || strcmp(buf + n - 7, "/Chrome") != 0) return rv;
    if (n + extra + 1 > *size) { *size = (uint32_t)(n + extra + 1); return -1; }
    memcpy(buf + n, kSuffix, extra + 1);
    return rv;
}

static void **CDFindImport(const struct mach_header_64 *mh, intptr_t slide, const char *name) {
    const struct load_command *lc = (const void *)(mh + 1);
    const struct segment_command_64 *linkedit = NULL;
    const struct symtab_command *symtab = NULL;
    const struct dysymtab_command *dysymtab = NULL;
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
        if (lc->cmd == LC_SEGMENT_64 && !strcmp(((const struct segment_command_64 *)lc)->segname, SEG_LINKEDIT))
            linkedit = (const void *)lc;
        else if (lc->cmd == LC_SYMTAB) symtab = (const void *)lc;
        else if (lc->cmd == LC_DYSYMTAB) dysymtab = (const void *)lc;
    }
    if (!linkedit || !symtab || !dysymtab || !dysymtab->nindirectsyms) return NULL;
    uintptr_t base = slide + linkedit->vmaddr - linkedit->fileoff;
    const struct nlist_64 *syms = (const void *)(base + symtab->symoff);
    const char *strs = (const char *)(base + symtab->stroff);
    const uint32_t *indirect = (const uint32_t *)(base + dysymtab->indirectsymoff);
    lc = (const void *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
        if (lc->cmd != LC_SEGMENT_64) continue;
        const struct segment_command_64 *seg = (const void *)lc;
        const struct section_64 *sect = (const void *)(seg + 1);
        for (uint32_t j = 0; j < seg->nsects; j++, sect++) {
            uint32_t type = sect->flags & SECTION_TYPE;
            if (type != S_NON_LAZY_SYMBOL_POINTERS && type != S_LAZY_SYMBOL_POINTERS) continue;
            void **slots = (void **)(slide + sect->addr);
            for (uint64_t k = 0; k < sect->size / sizeof(void *); k++) {
                uint32_t idx = indirect[sect->reserved1 + k];
                if (idx & (INDIRECT_SYMBOL_ABS | INDIRECT_SYMBOL_LOCAL) || idx >= symtab->nsyms) continue;
                if (!strcmp(strs + syms[idx].n_un.n_strx, name)) return &slots[k];
            }
        }
    }
    return NULL;
}

static BOOL CDWriteSlot(void **slot, void *value) {
    vm_address_t page = (vm_address_t)slot & ~(vm_address_t)(vm_page_size - 1);
    if (vm_protect(mach_task_self(), page, vm_page_size, false,
                   VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS) return NO;
    *slot = value;
    vm_protect(mach_task_self(), page, vm_page_size, false, VM_PROT_READ);
    return YES;
}

static void CDUseSmallAddressSpace(void) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const struct mach_header *h = _dyld_get_image_header(i);
        if (h->filetype != MH_EXECUTE || h->magic != MH_MAGIC_64) continue;
        void **slot = CDFindImport((const void *)h, _dyld_get_image_vmaddr_slide(i), "__NSGetExecutablePath");
        if (!slot || !*slot) { CDDebug("no _NSGetExecutablePath import to redirect"); return; }
        gCDRealGetExePath = *slot;
        if (!CDWriteSlot(slot, (void *)CDGetExePath)) { CDDebug("couldn't redirect _NSGetExecutablePath"); return; }
        gCDExePathSlot = slot;
        CDDebug("executable path ends in Runner until launch (small allocator reservation)");
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gCDExePathSlot && *gCDExePathSlot == (void *)CDGetExePath)
                CDWriteSlot(gCDExePathSlot, (void *)gCDRealGetExePath);
        });
        return;
    }
}

#pragma mark - ChromeDuo settings (in Chrome's Settings)

#ifndef CD_VERSION
#define CD_VERSION "dev"
#endif

@interface CDSettingsViewController : UITableViewController
@end

@implementation CDSettingsViewController {
    NSArray<NSDictionary *> *_sections;   // title, footer, rows: [@[key, title]]
}

+ (NSArray<NSString *> *)allKeys {
    return @[kCDPrefEnabled, kCDPrefRailFolded, kCDPrefRailUnfolded, kCDPrefTopBar, kCDPrefAutoHideNav,
             kCDPrefReload, kCDPrefNewTab, kCDPrefGemini, kCDPrefShortDomain, kCDPrefPillProgress,
             kCDPrefGlassMenu, kCDPrefTallMenu, kCDPrefPageSafeArea, kCDPrefNoNextIA];
}

- (instancetype)init {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        self.title = @"ChromeDuo";
        _sections = @[
            @{@"rows": @[@[kCDPrefEnabled, @"ChromeDuo layout"]],
              @"footer": @"Off: Chrome uses its own layout on both screens."},
            @{@"title": @"Layouts",
              @"rows": @[@[kCDPrefRailFolded, @"Folded: side rail"],
                         @[kCDPrefRailUnfolded, @"Unfolded landscape: side rail"],
                         @[kCDPrefTopBar, @"Unfolded portrait: top bar"]],
              @"footer": @"Where a layout is off, Chrome uses its own layout there."},
            @{@"title": @"Controls",
              @"rows": @[@[kCDPrefAutoHideNav, @"Hide Back and Forward until usable"],
                         @[kCDPrefReload, @"Reload"],
                         @[kCDPrefNewTab, @"New Tab"],
                         @[kCDPrefGemini, @"Gemini"]],
              @"footer": @"Tabs and the menu always show. Gemini shows only while Chrome offers it."},
            @{@"title": @"Address Bar",
              @"rows": @[@[kCDPrefShortDomain, @"Just the domain when collapsed"],
                         @[kCDPrefPillProgress, @"Loading bar inside the address bar"]],
              @"footer": @"Collapsed, en.wikipedia.org shows as wikipedia.org."},
            @{@"title": @"Menu",
              @"rows": @[@[kCDPrefGlassMenu, @"Liquid Glass menu"],
                         @[kCDPrefTallMenu, @"Full-height menu when unfolded"]]},
            @{@"title": @"Pages",
              @"rows": @[@[kCDPrefPageSafeArea, @"Don't pad pages twice for the rail"]],
              @"footer": @"Pages already stay clear of the rail. With this on, pages that add their own safe-area padding (YouTube and others) don't lose more width beside it."},
            @{@"title": @"Chrome",
              @"rows": @[@[kCDPrefNoNextIA, @"Turn off Chrome's Next IA layout"]],
              @"footer": @"ChromeDuo's layouts are made for Chrome's classic toolbars. This sets chrome://flags#chrome-next-ia to Disabled. Applies the next time Chrome starts."},
            @{@"rows": @[@[@"", @"Reset to Defaults"]],
              @"footer": [NSString stringWithFormat:@"ChromeDuo %s", CD_VERSION]},
        ];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self.tableView registerClass:UITableViewCell.class forCellReuseIdentifier:@"row"];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(prefsChanged) name:kCDPrefsChanged object:nil];
}

- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }

- (void)prefsChanged {
    for (UITableViewCell *cell in self.tableView.visibleCells) {
        NSIndexPath *ip = [self.tableView indexPathForCell:cell];
        if (ip) [self configure:cell at:ip];
    }
}

- (NSArray *)rowAt:(NSIndexPath *)ip { return _sections[ip.section][@"rows"][ip.row]; }

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return _sections.count; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return [_sections[s][@"rows"] count]; }
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s { return _sections[s][@"title"]; }
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s { return _sections[s][@"footer"]; }

- (void)configure:(UITableViewCell *)cell at:(NSIndexPath *)ip {
    NSArray *row = [self rowAt:ip];
    NSString *key = row[0];
    UIListContentConfiguration *c = cell.defaultContentConfiguration;
    c.text = row[1];
    if (key.length == 0) {
        c.textProperties.color = self.view.tintColor;
        cell.accessoryView = nil;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.contentConfiguration = c;
        return;
    }
    BOOL dependent = ![key isEqualToString:kCDPrefEnabled];
    BOOL usable = !dependent || CDPref(kCDPrefEnabled);
    c.textProperties.color = usable ? UIColor.labelColor : UIColor.secondaryLabelColor;
    cell.contentConfiguration = c;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    UISwitch *sw = [cell.accessoryView isKindOfClass:UISwitch.class] ? (UISwitch *)cell.accessoryView : nil;
    if (!sw) {
        sw = [UISwitch new];
        [sw addTarget:self action:@selector(switched:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    }
    sw.accessibilityIdentifier = key;
    sw.on = CDPref(key);
    sw.enabled = usable;
    cell.accessibilityLabel = row[1];
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"row" forIndexPath:ip];
    [self configure:cell at:ip];
    return cell;
}

- (void)switched:(UISwitch *)sw {
    CDSetPref(sw.accessibilityIdentifier, sw.on);
}

- (NSIndexPath *)tableView:(UITableView *)tv willSelectRowAtIndexPath:(NSIndexPath *)ip {
    return [[self rowAt:ip][0] length] == 0 ? ip : nil;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Reset ChromeDuo settings?"
                                                               message:@"Every option goes back to on."
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Reset" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
        CDResetPrefs(CDSettingsViewController.allKeys);
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

// Chrome's settings navigation asks its pages these when it closes.
- (void)reportDismissalUserAction {}
- (void)reportBackUserAction {}
- (void)settingsWillBeDismissed {}

@end

// A "ChromeDuo settings" row in its own section near the top of Chrome's
// Settings. Its identifiers are far above Chrome's own enums.
static const NSInteger kCDSettingsSection = 0x43440, kCDSettingsItem = 0x43441;

static void CDInstallChromeSettingsRow(void) {
    Class item = NSClassFromString(@"TableViewDetailIconItem");
    Protocol *proto = objc_getProtocol("SettingsControllerProtocol");
    if (proto) class_addProtocol(CDSettingsViewController.class, proto);
    if (!item) { CDDebug("no settings item class"); return; }

    SEL load = NSSelectorFromString(@"loadModel");
    CDHook(@"SettingsTableViewController", load, ^id(IMP orig) {
        return ^(UITableViewController *self) {
            ((void (*)(id, SEL))orig)(self, load);
            id model = CDGet(self, @"tableViewModel");
            SEL has = NSSelectorFromString(@"hasSectionForSectionIdentifier:");
            if (!model || ![model respondsToSelector:has]) return;
            if (((BOOL (*)(id, SEL, NSInteger))objc_msgSend)(model, has, kCDSettingsSection)) return;
            NSInteger count = ((NSInteger (*)(id, SEL))objc_msgSend)(model, NSSelectorFromString(@"numberOfSections"));
            ((void (*)(id, SEL, NSInteger, NSUInteger))objc_msgSend)(model, NSSelectorFromString(@"insertSectionWithIdentifier:atIndex:"),
                                                                    kCDSettingsSection, (NSUInteger)MIN(count, 1));
            id row = ((id (*)(id, SEL, NSInteger))objc_msgSend)([item alloc], NSSelectorFromString(@"initWithType:"), kCDSettingsItem);
            [row setValue:@"ChromeDuo settings" forKey:@"text"];
            UIImage *icon = [UIImage systemImageNamed:@"rectangle.split.2x1.fill"
                                    withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightMedium]];
            [row setValue:icon forKey:@"iconImage"];
            [row setValue:UIColor.systemIndigoColor forKey:@"iconBackgroundColor"];
            [row setValue:UIColor.whiteColor forKey:@"iconTintColor"];
            [row setValue:@(UITableViewCellAccessoryDisclosureIndicator) forKey:@"accessoryType"];
            [row setValue:@"ChromeDuoSettingsRow" forKey:@"accessibilityIdentifier"];
            ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(model, NSSelectorFromString(@"addItem:toSectionWithIdentifier:"),
                                                            row, kCDSettingsSection);
        };
    });

    SEL select = @selector(tableView:didSelectRowAtIndexPath:);
    CDHook(@"SettingsTableViewController", select, ^id(IMP orig) {
        return ^(UITableViewController *self, UITableView *tv, NSIndexPath *ip) {
            id model = CDGet(self, @"tableViewModel");
            SEL sec = NSSelectorFromString(@"sectionIdentifierForSectionIndex:");
            if (model && [model respondsToSelector:sec] &&
                ((NSInteger (*)(id, SEL, NSInteger))objc_msgSend)(model, sec, ip.section) == kCDSettingsSection) {
                [tv deselectRowAtIndexPath:ip animated:YES];
                [self.navigationController pushViewController:[CDSettingsViewController new] animated:YES];
                return;
            }
            ((void (*)(id, SEL, id, id))orig)(self, select, tv, ip);
        };
    });
}

// A changed setting takes effect at once: lay the toolbars out again (which
// re-picks the layout) in every window.
static void CDInstallPrefsObserver(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:kCDPrefsChanged object:nil queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *n) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                CDRelayoutToolbars(w);
                [CDControlsForWindow(w) setNeedsLayout];
            }
        }
        CDRefreshOmniboxPosition();
    }];
}

#pragma mark - Init

__attribute__((constructor)) static void CDInit(void) {
    CDLog = os_log_create("uk.co.leoleung.chromeduo", "tweak");
    NSBundle *main = NSBundle.mainBundle;
    if (![main.bundlePath.pathExtension isEqualToString:@"app"]) return;   // not in extensions
    // patch-ipa.sh renames the executable to ChromeRunner (see there).
    NSString *exe = main.executablePath.lastPathComponent;
    if (![exe isEqualToString:@"Chrome"] && ![exe isEqualToString:@"ChromeRunner"]) return;
    if ([exe isEqualToString:@"Chrome"]) CDUseSmallAddressSpace();

    CDInstallAppGroupFallback();
    CDApplyNextIAFlag();
    CDInstallOmniboxPositionHooks();

    CDInstallSecondaryToolbarHooks();
    CDInstallNextIAToolbarHooks();
    CDInstallToolbarTapHooks();
    CDInstallPopoverHooks();
    CDInstallViewportRefreshHook();
    CDInstallSceneHooks();
    CDInstallLocationLabelHooks();
    CDInstallWebSafeAreaHooks();
    CDInstallNewTabPageHooks();
    CDInstallFeedHooks();
    CDInstallFeedMaskHooks();
    CDInstallChromeSettingsRow();
    CDInstallPrefsObserver();
    CDDebug("loaded; Duo APIs %{public}s", CDDuoAPIsAvailable() ? "yes" : "no");
}
