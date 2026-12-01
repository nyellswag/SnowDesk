// SnowDesk for macOS — snow on your desktop.
// The physics engine (sim.cpp) is shared with Windows and Linux;
// this file is the macOS "shell": transparent overlay, menu bar icon, menu,
// hotkeys, mouse handling, settings and autostart.
//
// Requires Screen Recording permission to see other windows (for snow on window tops)
// and Accessibility permission to grab snow with the mouse outside Play Mode.
// Without them the app still runs: snow falls and piles up on the ground.

#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Carbon/Carbon.h>
#import <mach/mach_time.h>
#import <mach-o/dyld.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/un.h>
#import <unistd.h>
#import <fcntl.h>
#import <cstdio>
#import <cstdlib>
#import <cmath>
#import <cstring>
#import <string>
#import <vector>
#import <algorithm>

#include "../sim.h"

static const float INTENSITY[4] = {0.4f, 1.0f, 2.0f, 4.0f};

// ---------------------------------------------------------------- commands & strings

enum Cmd {
    C_PLAY = 100, C_PAUSE, C_INT0, C_INT1, C_INT2, C_INT3,
    C_DRIFT, C_CLEAR, C_AUTOSTART, C_FOLDER, C_UNINSTALL, C_EXIT,
    C_INTERACTIVE, C_CURSOR, C_EN, C_RU
};

enum Str {
    S_PLAY, S_PLAY_HK, S_PAUSE, S_SNOWFALL, S_INT0, S_INT1, S_INT2, S_INT3,
    S_DRIFT, S_CLEAR, S_INTERACTIVE, S_CURSOR,
    S_AUTOSTART, S_FOLDER, S_LANGUAGE, S_UNINSTALL, S_EXIT, S_HINT, S_PLAY_LABEL,
    S_COUNT
};

static const char* const STR_EN[S_COUNT] = {
    "Play Mode", "Play Mode\tCtrl+Option+S", "Pause (hide the snow)", "Snowfall",
    "Light", "Normal", "Heavy", "Blizzard",
    "Add a snowdrift", "Clear all snow", "Make snowballs without Play Mode", "Cursor pushes snow",
    "Start at login", "Open data folder", "Language", "Uninstall SnowDesk...", "Quit",
    "Ctrl+Option+M opens this menu", "Play Mode  -  Esc",
};
static const char* const STR_RU[S_COUNT] = {
    "Режим игры", "Режим игры\tCtrl+Option+S", "Пауза (снег спрятан)", "Сила снегопада",
    "Лёгкий", "Обычный", "Сильный", "Метель",
    "Насыпать сугроб", "Убрать весь снег", "Лепить снежки без режима игры", "Курсор толкает снег",
    "Запускать при входе в систему", "Открыть папку с данными", "Язык", "Удалить SnowDesk полностью...", "Выход",
    "Ctrl+Option+M открывает это меню", "Режим игры  -  Esc",
};
static bool g_ru = false;
static const char* T(Str s) { return (g_ru ? STR_RU : STR_EN)[s]; }

// ---------------------------------------------------------------- state

@class SnowView, SnowController;

struct App {
    NSWindow* win = nil;
    SnowView* view = nil;
    SnowController* controller = nil;
    NSStatusItem* item = nil;
    NSMenu* menu = nil;
    NSTimer* timer = nil;
    NSTextField* hint = nil;
    CGWindowID overlayID = 0;

    NSRect screen{}, visible{};
    int W = 0, H = 0, groundY = 0;
    float S = 1;
    std::vector<uint32_t> bits;

    World snow;
    int intensityIdx = 1;

    bool paused = false, play = false, hiddenFS = false;
    bool interactive = true, cursorPhys = true, welcomed = false;

    EventHotKeyRef hotPlay = nullptr, hotMenu = nullptr, hotEsc = nullptr;

    CFMachPortRef tap = nullptr;
    CFRunLoopSourceRef tapSrc = nullptr;
    bool replaying = false;

    bool grab = false, grabMoved = false, grabBall = false;
    double grabT = 0;
    float grabX = 0, grabY = 0;

    std::string bin, dataDir, cfgDir, ini, dat, agentPath, sockPath;
    int sock = -1;

    double lastEnum = 0, lastTop = 0, lastSave = 0, lastInput = 0, lastFrame = 0;
    mach_timebase_info_data_t tb{};
};
static App g;

static double now() {
    uint64_t n = mach_absolute_time();
    if (g.tb.denom == 0) mach_timebase_info(&g.tb);
    return (double)n * (double)g.tb.numer / (double)g.tb.denom * 1e-9;
}

static void frame();
static void runCmd(Cmd c);
static void setPaused(bool p);

// ---------------------------------------------------------------- helpers / files

static const char* homeDir() { const char* h = getenv("HOME"); return h && *h ? h : "/tmp"; }

static std::string xmlEscape(const std::string& s) {
    std::string out;
    for (char c : s) {
        switch (c) {
            case '&': out += "&amp;"; break;
            case '<': out += "&lt;"; break;
            case '>': out += "&gt;"; break;
            case '"': out += "&quot;"; break;
            case '\'': out += "&apos;"; break;
            default: out += c; break;
        }
    }
    return out;
}

static void mkdirs(const std::string& p) {
    std::string cur;
    for (size_t i = 0; i < p.size(); i++) {
        cur += p[i];
        if (p[i] == '/' && cur.size() > 1) mkdir(cur.c_str(), 0700);
    }
    mkdir(p.c_str(), 0700);
}

static bool readFile(const std::string& p, std::vector<uint8_t>& out) {
    FILE* f = fopen(p.c_str(), "rb");
    if (!f) return false;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (n < 0 || n > 64 * 1024 * 1024) { fclose(f); return false; }
    out.resize((size_t)n);
    bool ok = n == 0 || fread(out.data(), 1, (size_t)n, f) == (size_t)n;
    fclose(f);
    return ok;
}

static bool writeFileAtomic(const std::string& p, const void* data, size_t n) {
    std::string tmp = p + ".tmp";
    FILE* f = fopen(tmp.c_str(), "wb");
    if (!f) return false;
    bool ok = fwrite(data, 1, n, f) == n;
    ok = (fclose(f) == 0) && ok;
    if (!ok) { unlink(tmp.c_str()); return false; }
    return rename(tmp.c_str(), p.c_str()) == 0;
}

static void initPaths() {
    std::string h = homeDir();
    g.dataDir = h + "/Library/Application Support/SnowDesk";
    g.cfgDir = g.dataDir;
    g.ini = g.dataDir + "/settings.ini";
    g.dat = g.dataDir + "/snow.dat";
    g.agentPath = h + "/Library/LaunchAgents/com.snowdesk.plist";
    g.sockPath = "/tmp/snowdesk-" + std::to_string(getuid()) + ".sock";
}

static void saveSnow() {
    mkdirs(g.dataDir);
    auto d = g.snow.save();
    writeFileAtomic(g.dat, d.data(), d.size());
    g.lastSave = now();
}

static void loadSnow() {
    std::vector<uint8_t> d;
    if (readFile(g.dat, d)) g.snow.load(d);
}

static void saveSettings() {
    mkdirs(g.dataDir);
    char buf[512];
    int n = snprintf(buf, sizeof(buf),
                     "intensity=%d\ninteractive=%d\ncursor=%d\nlanguage=%s\nwelcomed=%d\n",
                     g.intensityIdx, g.interactive ? 1 : 0, g.cursorPhys ? 1 : 0,
                     g_ru ? "ru" : "en", g.welcomed ? 1 : 0);
    writeFileAtomic(g.ini, buf, (size_t)n);
}

static void loadSettings() {
    std::vector<uint8_t> d;
    if (!readFile(g.ini, d)) return;
    std::string s(d.begin(), d.end()), key, val;
    size_t pos = 0;
    while (pos < s.size()) {
        size_t e = s.find('\n', pos);
        if (e == std::string::npos) e = s.size();
        std::string line = s.substr(pos, e - pos);
        pos = e + 1;
        size_t eq = line.find('=');
        if (eq == std::string::npos) continue;
        key = line.substr(0, eq);
        val = line.substr(eq + 1);
        if (key == "intensity") g.intensityIdx = std::max(0, std::min(3, atoi(val.c_str())));
        else if (key == "interactive") g.interactive = atoi(val.c_str()) != 0;
        else if (key == "cursor") g.cursorPhys = atoi(val.c_str()) != 0;
        else if (key == "language") g_ru = val == "ru";
        else if (key == "welcomed") g.welcomed = atoi(val.c_str()) != 0;
    }
}

static void launchctl(const char* verb, const std::string& path, bool force) {
    @autoreleasepool {
        NSTask* t = [[NSTask alloc] init];
        t.launchPath = @"/bin/launchctl";
        NSMutableArray* args = [NSMutableArray arrayWithObject:@(verb)];
        if (force) [args addObject:@"-w"];
        if (!path.empty()) [args addObject:@(path.c_str())];
        t.arguments = args;
        @try { [t launch]; [t waitUntilExit]; }
        @catch (NSException*) { /* launchctl is optional */ }
    }
}

static bool autostartOn() { return access(g.agentPath.c_str(), F_OK) == 0; }

static void setAutostart(bool on) {
    if (!on) {
        launchctl("unload", g.agentPath, false);
        unlink(g.agentPath.c_str());
        return;
    }
    mkdirs(homeDir() + std::string("/Library/LaunchAgents"));
    std::string plist =
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        "<plist version=\"1.0\"><dict>"
        "<key>Label</key><string>com.snowdesk</string>"
        "<key>ProgramArguments</key><array><string>" + xmlEscape(g.bin) + "</string></array>"
        "<key>RunAtLoad</key><true/><key>KeepAlive</key><false/>"
        "</dict></plist>\n";
    if (writeFileAtomic(g.agentPath, plist.data(), plist.size())) launchctl("load", g.agentPath, true);
}

// ---------------------------------------------------------------- single instance (unix socket)

static bool sendToRunning(const char* cmd) {
    int fd = socket(AF_UNIX, SOCK_DGRAM, 0);
    if (fd < 0) return false;
    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, g.sockPath.c_str(), sizeof(addr.sun_path) - 1);
    bool ok = sendto(fd, cmd, strlen(cmd), 0, (sockaddr*)&addr, sizeof(addr)) == (ssize_t)strlen(cmd);
    close(fd);
    return ok;
}

static void listenSocket() {
    unlink(g.sockPath.c_str());
    g.sock = socket(AF_UNIX, SOCK_DGRAM, 0);
    if (g.sock < 0) return;
    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, g.sockPath.c_str(), sizeof(addr.sun_path) - 1);
    if (bind(g.sock, (sockaddr*)&addr, sizeof(addr)) != 0) { close(g.sock); g.sock = -1; return; }
    int flags = fcntl(g.sock, F_GETFL, 0);
    fcntl(g.sock, F_SETFL, flags | O_NONBLOCK);
}

static void handleCommand(const std::string& cmd) {
    if (cmd == "menu") [g.item.button performClick:nil];
    else if (cmd == "play") runCmd(C_PLAY);
    else if (cmd == "quit") runCmd(C_EXIT);
}

static void pollSocket() {
    if (g.sock < 0) return;
    char buf[64];
    sockaddr_un from{};
    socklen_t flen = sizeof(from);
    ssize_t n = recvfrom(g.sock, buf, sizeof(buf) - 1, 0, (sockaddr*)&from, &flen);
    if (n > 0) { buf[n] = 0; handleCommand(buf); }
}

// ---------------------------------------------------------------- screen / windows

static void queryMonitor() {
    NSScreen* s = [NSScreen mainScreen];
    if (!s) return;
    g.screen = s.frame;
    g.visible = s.visibleFrame;
    g.S = (float)[s backingScaleFactor];
    if (g.S < 1) g.S = 1;
    g.W = (int)lround(g.screen.size.width * g.S);
    g.H = (int)lround(g.screen.size.height * g.S);
    // visibleFrame is bottom-left based: its MIN Y is the top of the Dock.
    // Convert that to top-left engine coordinates (where y grows downward).
    g.groundY = (int)lround((NSMaxY(g.screen) - NSMinY(g.visible)) * g.S);
    if (g.groundY <= g.H / 2) g.groundY = g.H;
}

// NSScreen frames use bottom-left coordinates; CGWindow/CGEvent uses top-left.
// Quartz's global origin is the top of the primary display, so convert through it.
static CGFloat quartzGlobalTop() {
    NSArray* screens = [NSScreen screens];
    return screens.count ? NSMaxY(((NSScreen*)screens[0]).frame) : NSHeight(g.screen);
}

static NSRect quartzScreenFrame() {
    NSRect f = g.screen;
    CGFloat top = quartzGlobalTop();
    return NSMakeRect(NSMinX(f), top - NSMaxY(f), NSWidth(f), NSHeight(f));
}

static inline bool pointOnScreen(CGPoint p) {
    NSRect f = quartzScreenFrame();
    return p.x >= NSMinX(f) && p.x < NSMaxX(f) &&
           p.y >= NSMinY(f) && p.y < NSMaxY(f);
}

static inline bool pointOnScreenCocoa(NSPoint p) {
    NSRect f = g.screen;
    return p.x >= NSMinX(f) && p.x < NSMaxX(f) &&
           p.y >= NSMinY(f) && p.y < NSMaxY(f);
}

static inline id winVal(NSDictionary* d, CFStringRef key) { return d[(__bridge id)key]; }

static std::vector<WinRect> enumWindows(bool& fullscreen) {
    std::vector<WinRect> out;
    fullscreen = false;
    CFArrayRef arr = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (!arr) return out;
    for (NSDictionary* d in (__bridge NSArray*)arr) {
        int layer = [winVal(d, kCGWindowLayer) intValue];
        if (layer != kCGNormalWindowLevel) continue;
        CGWindowID wid = [winVal(d, kCGWindowNumber) unsignedIntValue];
        if (wid == g.overlayID || [winVal(d, kCGWindowOwnerPID) intValue] == getpid()) continue;
        CGRect r;
        CFDictionaryRef bd = (__bridge CFDictionaryRef)winVal(d, kCGWindowBounds);
        if (!bd || !CGRectMakeWithDictionaryRepresentation(bd, &r)) continue;
        // CG bounds are global, top-left origin; convert to local top-left points.
        NSRect qf = quartzScreenFrame();
        NSRect l = NSMakeRect(CGRectGetMinX(r) - NSMinX(qf), CGRectGetMinY(r) - NSMinY(qf),
                              r.size.width, r.size.height);
        if (NSMaxX(l) <= 0 || NSMinX(l) >= g.screen.size.width ||
            NSMaxY(l) <= 0 || NSMinY(l) >= g.screen.size.height) continue;
        bool full = NSWidth(l) >= g.screen.size.width * 0.98 &&
                    NSHeight(l) >= g.screen.size.height * 0.98;
        if (full) fullscreen = true;
        bool pile = !full && NSWidth(l) >= 150 && NSHeight(l) >= 80;
        WinRect wr;
        wr.id = (uint64_t)wid;
        wr.l = (int)lround(NSMinX(l) * g.S);
        wr.t = (int)lround(NSMinY(l) * g.S);
        wr.r = (int)lround(NSMaxX(l) * g.S);
        wr.b = (int)lround(NSMaxY(l) * g.S);
        wr.pileable = pile;
        out.push_back(wr);
    }
    CFRelease(arr);
    return out;
}

// ---------------------------------------------------------------- drawing / view

@interface SnowView : NSView
@end

@implementation SnowView
- (BOOL)isFlipped { return YES; }

- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    if (g.bits.empty() || g.W <= 0 || g.H <= 0) return;
    CGDataProviderRef provider = CGDataProviderCreateWithData(nullptr, g.bits.data(), g.bits.size() * 4, nullptr);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGImageRef img = CGImageCreate((size_t)g.W, (size_t)g.H, 8, 32, (size_t)g.W * 4, cs,
                                   (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst),
                                   provider, nullptr, false, kCGRenderingIntentDefault);
    CGColorSpaceRelease(cs);
    CGDataProviderRelease(provider);
    if (!img) return;
    NSImage* ni = [[NSImage alloc] initWithCGImage:img
                                              size:NSMakeSize(g.screen.size.width, g.screen.size.height)];
    CGImageRelease(img);
    [ni drawInRect:self.bounds];
}

static inline void localPoint(NSEvent* e, float& x, float& y) {
    NSPoint p = [e locationInWindow];
    x = (float)(p.x * g.S);
    y = (float)((g.screen.size.height - p.y) * g.S);
}

- (void)mouseDown:(NSEvent*)e {
    float x, y; localPoint(e, x, y);
    g.lastInput = now();
    g.snow.mouseDown(x, y, g.lastInput);
}
- (void)mouseDragged:(NSEvent*)e {
    float x, y; localPoint(e, x, y);
    g.lastInput = now();
    g.snow.mouseMove(x, y, g.lastInput);
}
- (void)mouseUp:(NSEvent*)e {
    float x, y; localPoint(e, x, y);
    g.lastInput = now();
    g.snow.mouseUp(x, y, g.lastInput);
}
- (void)mouseMoved:(NSEvent*)e {
    float x, y; localPoint(e, x, y);
    g.lastInput = now();
    g.snow.setCursor(x, y, g.lastInput, true);
}
@end

static NSImage* makeSnowIcon() {
    // The menu bar needs a transparent monochrome silhouette. src/snow.ico is a
    // nearly solid coloured square (~95% opaque), so as a template it becomes a
    // black blob. The app/Dock icon still comes from snow.ico; this one is drawn.
    NSSize s = NSMakeSize(18, 18);
    NSImage* im = [[NSImage alloc] initWithSize:s];
    [im lockFocus];
    [[NSColor blackColor] setStroke];
    for (int i = 0; i < 6; i++) {
        double a = i * M_PI / 3.0;
        NSPoint c = NSMakePoint(9, 9);
        NSPoint e = NSMakePoint(9 + 7 * cos(a), 9 + 7 * sin(a));
        NSBezierPath* p = [NSBezierPath bezierPath];
        [p moveToPoint:c]; [p lineToPoint:e];
        [p setLineWidth:1.4]; [p stroke];
        for (int k = -1; k <= 1; k += 2) {
            double b = a + k * 0.65;
            NSPoint m = NSMakePoint(9 + 4.5 * cos(a), 9 + 4.5 * sin(a));
            NSPoint t = NSMakePoint(m.x + 2.2 * cos(b), m.y + 2.2 * sin(b));
            NSBezierPath* q = [NSBezierPath bezierPath];
            [q moveToPoint:m]; [q lineToPoint:t];
            [q setLineWidth:1.1]; [q stroke];
        }
    }
    [im unlockFocus];
    [im setTemplate:YES];
    return im;
}

// ---------------------------------------------------------------- menu controller

@interface SnowController : NSObject <NSApplicationDelegate, NSMenuDelegate>
- (void)buildMenu;
- (void)refreshMenu;
@end

static void addItem(NSMenu* m, NSString* title, Cmd tag, bool enabled, NSCellStateValue state) {
    NSMenuItem* it = [[NSMenuItem alloc] initWithTitle:title
                                                action:@selector(menuAction:)
                                         keyEquivalent:@""];
    it.target = g.controller;
    it.tag = tag;
    it.enabled = enabled;
    it.state = state;
    [m addItem:it];
}

static NSMenuItem* addSubmenu(NSMenu* parent, NSString* title, NSInteger tag) {
    NSMenuItem* it = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
    it.submenu = [[NSMenu alloc] initWithTitle:title];
    it.tag = tag;
    [parent addItem:it];
    return it;
}

static NSMenuItem* findItem(NSMenu* m, NSInteger tag) {
    for (NSMenuItem* it in m.itemArray) {
        if (it.tag == tag) return it;
        if (it.submenu) {
            NSMenuItem* f = findItem(it.submenu, tag);
            if (f) return f;
        }
    }
    return nil;
}

static void setItem(NSInteger tag, NSString* title, bool enabled, NSCellStateValue state) {
    NSMenuItem* it = findItem(g.menu, tag);
    if (!it) return;
    it.title = title;
    it.enabled = enabled;
    it.state = state;
}

@implementation SnowController
- (void)buildMenu {
    if (g.menu) return;
    NSMenu* m = [[NSMenu alloc] initWithTitle:@"SnowDesk"];
    addItem(m, @(T(S_PLAY_HK)), C_PLAY, true, NSOffState);
    addItem(m, @(T(S_PAUSE)), C_PAUSE, true, NSOffState);
    [m addItem:[NSMenuItem separatorItem]];

    NSMenuItem* inten = addSubmenu(m, @(T(S_SNOWFALL)), 201);
    for (int i = 0; i < 4; i++)
        addItem(inten.submenu, @(T((Str)(S_INT0 + i))), (Cmd)(C_INT0 + i), true, NSOffState);

    addItem(m, @(T(S_DRIFT)), C_DRIFT, true, NSOffState);
    addItem(m, @(T(S_CLEAR)), C_CLEAR, true, NSOffState);
    [m addItem:[NSMenuItem separatorItem]];
    addItem(m, @(T(S_INTERACTIVE)), C_INTERACTIVE, true, NSOffState);
    addItem(m, @(T(S_CURSOR)), C_CURSOR, true, NSOffState);
    addItem(m, @(T(S_AUTOSTART)), C_AUTOSTART, true, NSOffState);

    NSMenuItem* lang = addSubmenu(m, @(T(S_LANGUAGE)), 202);
    addItem(lang.submenu, @"English", C_EN, true, NSOffState);
    addItem(lang.submenu, @"Русский", C_RU, true, NSOffState);

    [m addItem:[NSMenuItem separatorItem]];
    addItem(m, @(T(S_FOLDER)), C_FOLDER, true, NSOffState);
    addItem(m, @(T(S_UNINSTALL)), C_UNINSTALL, true, NSOffState);
    addItem(m, @(T(S_EXIT)), C_EXIT, true, NSOffState);

    m.delegate = self;
    g.menu = m;
    g.item.menu = m;
    [self refreshMenu];
}

- (void)refreshMenu {
    if (!g.menu) return;
    setItem(C_PLAY, @(T(S_PLAY_HK)), !g.paused, g.play ? NSOnState : NSOffState);
    setItem(C_PAUSE, @(T(S_PAUSE)), true, g.paused ? NSOnState : NSOffState);
    setItem(201, @(T(S_SNOWFALL)), true, NSOffState);
    for (int i = 0; i < 4; i++)
        setItem(C_INT0 + i, @(T((Str)(S_INT0 + i))), true,
                i == g.intensityIdx ? NSOnState : NSOffState);
    setItem(C_DRIFT, @(T(S_DRIFT)), true, NSOffState);
    setItem(C_CLEAR, @(T(S_CLEAR)), true, NSOffState);
    setItem(C_INTERACTIVE, @(T(S_INTERACTIVE)), true, g.interactive ? NSOnState : NSOffState);
    setItem(C_CURSOR, @(T(S_CURSOR)), true, g.cursorPhys ? NSOnState : NSOffState);
    setItem(C_AUTOSTART, @(T(S_AUTOSTART)), true, autostartOn() ? NSOnState : NSOffState);
    setItem(202, @(T(S_LANGUAGE)), true, NSOffState);
    setItem(C_EN, @"English", true, g_ru ? NSOffState : NSOnState);
    setItem(C_RU, @"Русский", true, g_ru ? NSOnState : NSOffState);
    setItem(C_FOLDER, @(T(S_FOLDER)), true, NSOffState);
    setItem(C_UNINSTALL, @(T(S_UNINSTALL)), true, NSOffState);
    setItem(C_EXIT, @(T(S_EXIT)), true, NSOffState);
}

- (void)menuWillOpen:(NSMenu*)menu { (void)menu; [self refreshMenu]; }

- (void)menuAction:(NSMenuItem*)sender { runCmd((Cmd)sender.tag); }

- (void)applicationDidFinishLaunching:(NSNotification*)n { (void)n; }
@end

// ---------------------------------------------------------------- state changes

static void installTimer() {
    if (g.timer) [g.timer invalidate];
    double interval = g.paused ? 0.2 : (g.play ? 1.0 / 60.0 : 1.0 / 30.0);
    g.timer = [NSTimer scheduledTimerWithTimeInterval:interval
                                              repeats:YES
                                                block:^(NSTimer*) { frame(); }];
    [[NSRunLoop currentRunLoop] addTimer:g.timer forMode:NSRunLoopCommonModes];
}

static void registerEsc(bool on) {
    if (on) {
        if (g.hotEsc) return;
        EventHotKeyID id{};
        id.signature = 'SNWE'; id.id = 3;
        RegisterEventHotKey(kVK_Escape, 0, id, GetApplicationEventTarget(), 0, &g.hotEsc);
    } else if (g.hotEsc) {
        UnregisterEventHotKey(g.hotEsc);
        g.hotEsc = nullptr;
    }
}

static void setPlay(bool on) {
    if (on && g.paused) setPaused(false);
    if (on == g.play) return;
    if (g.grab) { g.grab = false; g.snow.cancelHold(); }
    g.play = on;
    [g.win setIgnoresMouseEvents:!on];
    [g.win setAcceptsMouseMovedEvents:on];
    [g.hint setHidden:!on];
    registerEsc(on);
    if (on) g.lastInput = now();
    installTimer();
}

static void setPaused(bool p) {
    if (p == g.paused) return;
    if (p) {
        setPlay(false);
        if (g.grab) { g.grab = false; g.snow.cancelHold(); }
        g.paused = true;
        installTimer();  // slow timer keeps CLI commands reachable while paused
        [g.win orderOut:nil];
        saveSnow();
    } else {
        g.paused = false;
        g.lastFrame = now();
        installTimer();
    }
}

static void uninstallNow() {
    launchctl("unload", g.agentPath, false);
    unlink(g.dat.c_str());
    unlink(g.ini.c_str());
    unlink(g.sockPath.c_str());
    unlink(g.agentPath.c_str());
    @autoreleasepool {
        NSAlert* a = [[NSAlert alloc] init];
        a.messageText = @"SnowDesk removed";
        a.informativeText = @"Settings and saved snow are gone. SnowDesk will quit.";
        [a runModal];
    }
    [NSApp terminate:nil];
}

static void runCmd(Cmd c) {
    switch (c) {
        case C_PLAY: setPlay(!g.play); break;
        case C_PAUSE: setPaused(!g.paused); break;
        case C_INT0: case C_INT1: case C_INT2: case C_INT3:
            g.intensityIdx = c - C_INT0;
            g.snow.setIntensity(INTENSITY[g.intensityIdx]);
            saveSettings();
            break;
        case C_DRIFT: g.snow.addDrift(); break;
        case C_CLEAR: g.snow.clearSnow(); saveSnow(); break;
        case C_INTERACTIVE: g.interactive = !g.interactive; saveSettings(); break;
        case C_CURSOR:
            g.cursorPhys = !g.cursorPhys;
            g.snow.setCursorPhysics(g.cursorPhys);
            saveSettings();
            break;
        case C_AUTOSTART: setAutostart(!autostartOn()); break;
        case C_FOLDER:
            mkdirs(g.dataDir);
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:@(g.dataDir.c_str())]];
            break;
        case C_EN: case C_RU:
            g_ru = c == C_RU;
            g.hint.stringValue = @(T(S_PLAY_LABEL));
            g.item.button.toolTip = @(T(S_PLAY));
            saveSettings();
            break;
        case C_UNINSTALL: {
            @autoreleasepool {
                NSAlert* a = [[NSAlert alloc] init];
                a.messageText = @"Uninstall SnowDesk completely?";
                a.informativeText = @"This removes settings, saved snow and the login entry. The app itself is left alone.";
                [a addButtonWithTitle:@"Uninstall"];
                [a addButtonWithTitle:@"Cancel"];
                if ([a runModal] == NSAlertFirstButtonReturn) uninstallNow();
            }
            break;
        }
        case C_EXIT: saveSnow(); [NSApp terminate:nil]; break;
        default: return;
    }
}

// ---------------------------------------------------------------- global mouse tap

static void replayClick(CGPoint p) {
    CGEventRef down = CGEventCreateMouseEvent(nullptr, kCGEventLeftMouseDown, p, kCGMouseButtonLeft);
    CGEventRef up = CGEventCreateMouseEvent(nullptr, kCGEventLeftMouseUp, p, kCGMouseButtonLeft);
    g.replaying = true;
    CGEventPost(kCGSessionEventTap, down);
    CGEventPost(kCGSessionEventTap, up);
    g.replaying = false;
    CFRelease(down);
    CFRelease(up);
}

static CGEventRef mouseTap(CGEventTapProxy, CGEventType type, CGEventRef event, void*) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (g.tap) CGEventTapEnable(g.tap, true);
        return event;
    }
    if (g.replaying || !g.interactive || g.play || g.paused || g.hiddenFS) return event;
    CGPoint p = CGEventGetLocation(event);
    if (!pointOnScreen(p)) return event;
    NSRect qf = quartzScreenFrame();
    float x = (float)((p.x - NSMinX(qf)) * g.S);
    float y = (float)((p.y - NSMinY(qf)) * g.S);

    if (type == kCGEventLeftMouseDown) {
        if (g.grab) return event;
        int hit = g.snow.hitTest(x, y);
        if (!hit) return event;
        g.grab = true;
        g.grabMoved = false;
        g.grabBall = hit == 1;
        g.grabT = now();
        g.grabX = x;
        g.grabY = y;
        g.lastInput = g.grabT;
        g.snow.mouseDown(x, y, g.grabT);
        return nullptr;
    }
    if (type == kCGEventLeftMouseDragged && g.grab) {
        g.lastInput = now();
        g.snow.mouseMove(x, y, g.lastInput);
        float dx = x - g.grabX, dy = y - g.grabY;
        if (dx * dx + dy * dy > 25.0f * g.S * g.S) g.grabMoved = true;
        return nullptr;
    }
    if (type == kCGEventLeftMouseUp && g.grab) {
        g.grab = false;
        double t = now();
        bool quick = !g.grabMoved && (t - g.grabT) < 0.25;
        g.snow.mouseUp(x, y, t);
        if (quick && !g.grabBall) replayClick(p);
        return nullptr;
    }
    return event;
}

static void installTap() {
    if (g.tap) return;
    NSDictionary* opts = @{(__bridge id)kAXTrustedCheckOptionPrompt: @YES};
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
    CGEventMask mask = CGEventMaskBit(kCGEventLeftMouseDown) |
                       CGEventMaskBit(kCGEventLeftMouseDragged) |
                       CGEventMaskBit(kCGEventLeftMouseUp);
    g.tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                             mask, mouseTap, nullptr);
    if (!g.tap) return;  // no Accessibility permission: Play Mode still works
    g.tapSrc = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, g.tap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), g.tapSrc, kCFRunLoopCommonModes);
    CGEventTapEnable(g.tap, true);
}

// ---------------------------------------------------------------- hotkeys

static OSStatus hotKeyHandler(EventHandlerCallRef, EventRef e, void*) {
    EventHotKeyID hk{};
    GetEventParameter(e, kEventParamDirectObject, typeEventHotKeyID, nullptr, sizeof(hk), nullptr, &hk);
    UInt32 id = hk.id;
    if (id == 1) runCmd(C_PLAY);
    else if (id == 2) [g.item.button performClick:nil];
    else if (id == 3) setPlay(false);
    return noErr;
}

static void installHotkeys() {
    EventTypeSpec spec{kEventClassKeyboard, kEventHotKeyPressed};
    InstallEventHandler(GetApplicationEventTarget(), NewEventHandlerUPP(hotKeyHandler),
                        1, &spec, nullptr, nullptr);
    EventHotKeyID ids[2];
    ids[0].signature = ids[1].signature = 'SNWH';
    ids[0].id = 1; ids[1].id = 2;
    RegisterEventHotKey(kVK_ANSI_S, controlKey | optionKey, ids[0], GetApplicationEventTarget(), 0, &g.hotPlay);
    RegisterEventHotKey(kVK_ANSI_M, controlKey | optionKey, ids[1], GetApplicationEventTarget(), 0, &g.hotMenu);
}

// ---------------------------------------------------------------- frame loop

static void present() { [g.view display]; }

// Dock auto-hide changes NSScreen.visibleFrame without changing the screen frame.
// Move the snow's ground line to the Dock's current top edge (or screen bottom
// when hidden), without clearing the accumulated piles like resize() would.
static void updateDockGround() {
    NSScreen* s = [NSScreen mainScreen];
    if (!s) return;
    int gy = (int)lround((NSMaxY(s.frame) - NSMinY(s.visibleFrame)) * g.S);
    if (gy < g.H / 2) gy = g.H;
    if (gy == g.groundY) return;
    g.groundY = gy;
    g.snow.setGroundY(gy);
}

static void frame() {
    double t = now();
    float dt = (float)std::min(0.05, std::max(0.0, t - g.lastFrame));
    g.lastFrame = t;
    pollSocket();
    updateDockGround();
    if (g.paused) return;

    if (t - g.lastEnum > 0.1) {
        g.lastEnum = t;
        bool fs = false;
        std::vector<WinRect> ws = enumWindows(fs);
        g.hiddenFS = fs;
        if (fs) setPlay(false);
        else g.snow.setWindows(ws);
    }
    if (g.hiddenFS) { [g.win orderOut:nil]; return; }

    NSPoint mp = [NSEvent mouseLocation];
    bool ok = pointOnScreenCocoa(mp);
    g.snow.setCursor((float)((mp.x - NSMinX(g.screen)) * g.S),
                    (float)((NSMaxY(g.screen) - mp.y) * g.S), t, ok);

    g.snow.step(dt);
    if (g.play) std::fill(g.bits.begin(), g.bits.end(), 0x01000000u);
    else std::fill(g.bits.begin(), g.bits.end(), 0u);
    g.snow.render(g.bits.data());
    present();
    [g.win orderFrontRegardless];

    if (t - g.lastTop > 2) {
        g.lastTop = t;
        [g.win setLevel:kCGFloatingWindowLevel];
    }
    if (t - g.lastSave > 60) saveSnow();
    if (g.play && t - g.lastInput > 60) setPlay(false);
}

// ---------------------------------------------------------------- startup

static void setupWindow() {
    g.view = [[SnowView alloc] initWithFrame:g.screen];
    g.win = [[NSWindow alloc] initWithContentRect:g.screen
                                        styleMask:NSWindowStyleMaskBorderless
                                          backing:NSBackingStoreBuffered
                                            defer:NO];
    [g.win setContentView:g.view];
    [g.win setLevel:kCGFloatingWindowLevel];              // above apps, below menu bar & Dock
    [g.win setOpaque:NO];
    [g.win setBackgroundColor:[NSColor clearColor]];
    [g.win setIgnoresMouseEvents:YES];                    // click-through by default
    [g.win setCollectionBehavior:NSWindowCollectionBehaviorCanJoinAllSpaces |
                                 NSWindowCollectionBehaviorStationary |
                                 NSWindowCollectionBehaviorFullScreenAuxiliary];
    g.overlayID = (CGWindowID)[g.win windowNumber];

    g.hint = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 8, g.screen.size.width, 26)];
    g.hint.stringValue = @(T(S_PLAY_LABEL));
    g.hint.alignment = NSTextAlignmentCenter;
    g.hint.textColor = [NSColor whiteColor];
    g.hint.font = [NSFont boldSystemFontOfSize:15];
    g.hint.drawsBackground = NO;
    g.hint.bezeled = NO;
    g.hint.selectable = NO;
    g.hint.editable = NO;
    g.hint.refusesFirstResponder = YES;
    [g.hint setHidden:YES];
    [g.view addSubview:g.hint];

    g.controller = [[SnowController alloc] init];
    g.item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    g.item.button.image = makeSnowIcon();
    g.item.button.toolTip = @(T(S_PLAY));
    g.item.menu = nil;
    [NSApp setDelegate:g.controller];
}

static void usage() {
    printf("SnowDesk - snow on your desktop (macOS)\n\n"
           "  SnowDesk            start (or open the menu of the running SnowDesk)\n"
           "  SnowDesk --menu     open the menu\n"
           "  SnowDesk --play     toggle Play Mode\n"
           "  SnowDesk --quit     quit the running SnowDesk\n\n"
           "Shortcuts: Ctrl+Option+M menu, Ctrl+Option+S Play Mode, Esc leaves Play Mode.\n"
           "Permissions: Screen Recording for snow on windows, Accessibility for mouse grabs.\n");
}

int main(int argc, char** argv) {
    @autoreleasepool {
        std::string cmd;
        for (int i = 1; i < argc; i++) {
            std::string a = argv[i];
            if (a == "--help" || a == "-h") { usage(); return 0; }
            else if (a == "--menu") cmd = "menu";
            else if (a == "--play") cmd = "play";
            else if (a == "--quit") cmd = "quit";
        }

        initPaths();
        char exe[4096];
        uint32_t exeLen = sizeof(exe);
        if (_NSGetExecutablePath(exe, &exeLen) == 0) g.bin = exe;
        if (g.bin.empty()) g.bin = argv[0];

        if (sendToRunning(cmd.empty() ? "menu" : cmd.c_str())) {
            printf("SnowDesk is already running - command sent.\n");
            return 0;
        }
        if (cmd == "quit") { printf("SnowDesk isn't running.\n"); return 0; }

        loadSettings();
        g.snow.setIntensity(INTENSITY[g.intensityIdx]);
        g.snow.setCursorPhysics(g.cursorPhys);

        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        queryMonitor();
        g.bits.assign((size_t)g.W * (size_t)g.H, 0);
        g.snow.init(g.W, g.H, g.groundY, g.S);
        loadSnow();

        setupWindow();
        [g.controller buildMenu];
        listenSocket();
        installHotkeys();
        installTap();

        if (__builtin_available(macOS 10.15, *)) {
            CGRequestScreenCaptureAccess();  // asks once for window info permission
        }

        if (!g.welcomed) {
            g.welcomed = true;
            saveSettings();
            dispatch_async(dispatch_get_main_queue(), ^{
                NSAlert* a = [[NSAlert alloc] init];
                a.messageText = @"SnowDesk is running";
                a.informativeText = @(T(S_HINT));
                [a runModal];
                [g.item.button performClick:nil];
            });
        }

        g.lastFrame = now();
        installTimer();
        [NSApp run];
    }
    return 0;
}
