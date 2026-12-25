// NfbPlugin.mm — "Newfile&Browser" (NewFileBrowser) for Nextpad++, macOS.
// Original Windows plugin by Austin Young <pattazl@gmail.com> (GPL-2+,
// upstream v0.1.5; ships in the LocationNavigate source tree).
//
// Two features, ported 1:1 where the platform allows:
//   1. Up to 20 user-defined new-file templates (template%d.dat in the
//      plugins config dir; `^!` marks the cursor position; each template
//      has a display name and a language type). Creating a file copies the
//      template to a temp file with the language's extension, opens it,
//      removes the `^!` marker (undo history cleared, like Windows) and
//      sets the language. Temp files are deleted at shutdown.
//   2. An inner browser panel that previews the current file and
//      auto-refreshes it on save (AutoShow). IE/IWebBrowser2 → WKWebView.
//
// macOS adaptations / divergences (also in README):
//   * NPPM_SETCURRENTLANGTYPE is host 1.1.5+ — on 1.1.4 the call returns 0
//     and the language falls back to the temp file's extension, which the
//     template system already encodes.
//   * Panel restore metadata points at "Only show Browser" (open-only);
//     Windows pointed it at the save-and-navigate command, which would
//     save a file as a side effect of panel restore at launch.
//   * Undo collection is re-enabled after the `^!` strip (upstream left it
//     off — new template files had no undo at all).
//   * Shortcuts: ⌃⇧N / ⌃⌥⇧N for templates 1/2, ⌃⌘E for Show in Browser
//     (Windows Ctrl+E collides with ⌘E Use-Selection-for-Find on macOS).
//   * "Check for update" dropped; menu template titles refresh at next
//     launch after config changes (same as Windows).

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>

#include <fstream>
#include <map>
#include <string>
#include <vector>
#include <sys/stat.h>

static const char *PLUGIN_NAME = "Newfile&Browser";

#define TemplateMaxCount 20
#define TemplateMinCount 2

NppData nppData;
static FuncItem funcItem[TemplateMaxCount + 5];

struct NfbTemplate {
    std::string name;
    int type = 0;   // LangType value
};

// Index == LangType value; the string doubles as the temp-file extension
// (upstream behavior).
static const char *kLangTypeStr[] = {
    "TXT", "PHP", "C", "CPP", "CS", "OBJC", "JAVA", "RC", "HTML", "XML",
    "MAKEFILE", "PASCAL", "BATCH", "INI", "NFO", "USER", "ASP", "SQL", "VB",
    "JS", "CSS", "PERL", "PYTHON", "LUA", "TEX", "FORTRAN", "BASH", "FLASH",
    "NSIS", "TCL", "LISP", "SCHEME", "ASM", "DIFF", "PROPS", "PS", "RUBY",
    "SMALLTALK", "VHDL", "KIX", "AU3", "CAML", "ADA", "VERILOG", "MATLAB",
    "HASKELL", "INNO", "SEARCHRESULT", "CMAKE", "YAML", "COBOL", "GUI4CLI",
    "D", "POWERSHELL", "R", "JSP", "COFFEESCRIPT", "JSON", "JAVASCRIPT",
    "FORTRAN_77",
};
static const int kLangTypeCount = (int)(sizeof(kLangTypeStr) / sizeof(kLangTypeStr[0]));

static const char *kHTMLDefault =
    "<!DOCTYPE HTML PUBLIC \"-//W3C//DTD HTML 4.01 Transitional//EN\" "
    "\"http://www.w3.org/TR/html4/loose.dtd\">\n<html>\n <head>\n"
    "  <title> New Document </title>\n"
    "  <meta name=\"Generator\" content=\"NPP-Plugin\">\n"
    "  <meta name=\"Author\" content=\"\">\n"
    "  <meta name=\"Keywords\" content=\"\">\n"
    "  <meta name=\"Description\" content=\"\">\n"
    "  <meta charset=\"utf-8\"/>\n </head>\n <body>\n"
    "  <script type=\"text/javascript\">\n    ^!\n  </script>\n"
    " </body>\n</html>";
static const char *kJAVADefault =
    "class ^! \n{\n\tpublic static void main(String[] args) \n\t{\n"
    "\t\tSystem.out.println(\"Hello World!\");\n\t}\n}\n";

// --- state ---------------------------------------------------------------------

static NfbTemplate NewFileType[TemplateMaxCount];
static int TemplateCount = 2;
static bool AutoShow = true;
static bool DoBrowser = false;
static std::vector<std::string> ArrTempfile;
static std::string g_configDir;
static std::string g_iniPath;
static std::string g_browserURL;   // currently shown file/url

@class NfbBrowserController;
@class NfbConfigController;
static NfbBrowserController *g_browser = nil;
static NfbConfigController *g_config = nil;
static intptr_t g_panelHandle = 0;

// --- host helpers -----------------------------------------------------------------

static intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(nppData._nppHandle, msg, w, l);
}
static NppHandle curSci() {
    int which = -1;
    npp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    if (which == 0) return nppData._scintillaMainHandle;
    if (which == 1) return nppData._scintillaSecondHandle;
    return 0;
}
static intptr_t sci(NppHandle h, uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return h ? nppData._sendMessage(h, msg, w, l) : 0;
}
static void alertBox(NSString *title, NSString *text) {
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = title;
    a.informativeText = text;
    [a runModal];
}
static bool fileExists(const std::string &p) {
    struct stat st{};
    return stat(p.c_str(), &st) == 0;
}

// --- ini ----------------------------------------------------------------------------

static std::map<std::string, std::string> g_ini;
static void iniLoad() {
    g_ini.clear();
    std::ifstream ss(g_iniPath);
    std::string line, section;
    while (std::getline(ss, line)) {
        while (!line.empty() && (line.back() == '\r' || line.back() == '\n')) line.pop_back();
        if (line.empty() || line[0] == ';') continue;
        if (line.front() == '[' && line.back() == ']') {
            section = line.substr(1, line.size() - 2);
            continue;
        }
        size_t eq = line.find('=');
        if (eq != std::string::npos && section == "Setting")
            g_ini[line.substr(0, eq)] = line.substr(eq + 1);
    }
}
static void iniFlush() {
    if (g_iniPath.empty()) return;
    std::ofstream out(g_iniPath, std::ios::trunc);
    out << "[Setting]\n";
    for (auto &kv : g_ini) out << kv.first << "=" << kv.second << "\n";
}
static int iniInt(const std::string &k, int def) {
    auto it = g_ini.find(k);
    return it == g_ini.end() ? def : atoi(it->second.c_str());
}
static std::string iniStr(const std::string &k, const std::string &def) {
    auto it = g_ini.find(k);
    return it == g_ini.end() ? def : it->second;
}

static std::string templatePath(int oneBased) {
    char name[64];
    snprintf(name, sizeof(name), "template%d.dat", oneBased);
    return g_configDir + "/" + name;
}

static void persistSettings() {
    g_ini["TemplateCount"] = std::to_string(TemplateCount);
    for (int i = 0; i < TemplateCount; i++) {
        g_ini["NewFile" + std::to_string(i + 1) + "Type"] =
            std::to_string(NewFileType[i].type);
        g_ini["NewFile" + std::to_string(i + 1) + "Name"] = NewFileType[i].name;
    }
    g_ini["AutoShow"] = AutoShow ? "1" : "0";
    iniFlush();
}

// --- browser panel --------------------------------------------------------------------

@interface NfbBrowserController : NSObject
@property(readonly) NSView *rootView;
- (void)gotoPath:(const std::string &)path;
@end

@implementation NfbBrowserController {
    NSView *_root;
    WKWebView *_web;
}
- (NSView *)rootView {
    if (_root) return _root;
    _root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 600, 300)];
    _root.translatesAutoresizingMaskIntoConstraints = YES;
    _root.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
    _web = [[WKWebView alloc] initWithFrame:_root.bounds configuration:cfg];
    _web.translatesAutoresizingMaskIntoConstraints = NO;
    [_root addSubview:_web];
    [NSLayoutConstraint activateConstraints:@[
        [_web.leadingAnchor constraintEqualToAnchor:_root.leadingAnchor],
        [_web.trailingAnchor constraintEqualToAnchor:_root.trailingAnchor],
        [_web.topAnchor constraintEqualToAnchor:_root.topAnchor],
        [_web.bottomAnchor constraintEqualToAnchor:_root.bottomAnchor],
    ]];
    return _root;
}
- (void)gotoPath:(const std::string &)path {
    (void)self.rootView;
    NSString *p = [NSString stringWithUTF8String:path.c_str()];
    if (!p) return;
    if ([p hasPrefix:@"http://"] || [p hasPrefix:@"https://"]) {
        NSURL *u = [NSURL URLWithString:p];
        if (u) [_web loadRequest:[NSURLRequest requestWithURL:u]];
        return;
    }
    NSURL *file = [NSURL fileURLWithPath:p];
    [_web loadFileURL:file
        allowingReadAccessToURL:file.URLByDeletingLastPathComponent];
}
@end

// --- commands --------------------------------------------------------------------------

static void OnlyShowBrowser() {
    if (!g_browser) g_browser = [[NfbBrowserController alloc] init];
    if (!g_panelHandle) {
        g_panelHandle = npp(NPPM_DMM_REGISTERPANEL, (uintptr_t)g_browser.rootView,
                            (intptr_t)"Inner Browser");
        if (g_panelHandle) {
            NppPanelInfo info{};
            info.moduleName = "NewFileBrowser";
            info.cmdIndex = (int32_t)(TemplateCount + 1);   // "Only show Browser"
            npp(NPPM_DMM_SETPANELINFO, (uintptr_t)g_panelHandle, (intptr_t)&info);
        }
    }
    npp(NPPM_DMM_SHOWPANEL, (uintptr_t)g_panelHandle);
}

static void ShowBrowser() {
    OnlyShowBrowser();
    char path[2048] = {0};
    npp(NPPM_GETFULLCURRENTPATH, sizeof(path), (intptr_t)path);
    if (!fileExists(path)) return;   // unsaved/new document
    DoBrowser = true;
    npp(NPPM_SAVECURRENTFILE);
    g_browserURL = path;
    [g_browser gotoPath:g_browserURL];
    DoBrowser = false;
}

// Ports CreateNewFile.
static void CreateNewFile(int flag) {
    std::string tpl = templatePath(flag);
    if (!fileExists(tpl)) {
        alertBox(@"No Template", @"No template file, please set first in option!");
        return;
    }
    if (flag < 1 || flag > TemplateMaxCount) return;
    int toSetLangType = NewFileType[flag - 1].type;
    const char *ext = (toSetLangType >= 0 && toSetLangType < kLangTypeCount)
                          ? kLangTypeStr[toSetLangType] : "TXT";

    // Temp file with the language's extension.
    NSString *tmpDir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"NPPPlugin"];
    [[NSFileManager defaultManager] createDirectoryAtPath:tmpDir
                              withIntermediateDirectories:YES attributes:nil error:nil];
    char tmpName[128];
    snprintf(tmpName, sizeof(tmpName), "NFB%04X.%s",
             (unsigned)(arc4random() & 0xFFFF), ext);
    std::string tmpPath = std::string(tmpDir.UTF8String) + "/" + tmpName;
    {
        std::ifstream in(tpl, std::ios::binary);
        std::ofstream out(tmpPath, std::ios::binary | std::ios::trunc);
        out << in.rdbuf();
    }
    if (!fileExists(tmpPath)) {
        alertBox(@"", @"Create Temp file fail!");
        return;
    }
    ArrTempfile.push_back(tmpPath);
    npp(NPPM_DOOPEN, 0, (intptr_t)tmpPath.c_str());

    // Strip the ^! cursor marker; clear undo history like Windows, but
    // re-enable undo collection afterwards (upstream left it off).
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NppHandle h = curSci();
        if (!h) return;
        sci(h, SCI_SETTARGETSTART, 0);
        sci(h, SCI_SETTARGETEND, (uintptr_t)sci(h, SCI_GETLENGTH));
        sci(h, SCI_SETSEARCHFLAGS, SCFIND_MATCHCASE);
        const char *marker = "^!";
        intptr_t pos = sci(h, SCI_SEARCHINTARGET, 2, (intptr_t)marker);
        if (pos >= 0) {
            sci(h, SCI_SETSEL, (uintptr_t)pos, pos + 2);
            sci(h, SCI_SETUNDOCOLLECTION, 0);
            sci(h, SCI_REPLACESEL, 0, (intptr_t)"");
            sci(h, SCI_EMPTYUNDOBUFFER);
            sci(h, SCI_SETUNDOCOLLECTION, 1);
        }
        // Host 1.1.5+; on 1.1.4 the extension already picked the language.
        npp(NPPM_SETCURRENTLANGTYPE, 0, toSetLangType);
    });
}

// One thunk per template slot (upstream macro parity).
#define NFB_FUN(n) static void CreateNewFile##n() { CreateNewFile(n); }
NFB_FUN(1) NFB_FUN(2) NFB_FUN(3) NFB_FUN(4) NFB_FUN(5)
NFB_FUN(6) NFB_FUN(7) NFB_FUN(8) NFB_FUN(9) NFB_FUN(10)
NFB_FUN(11) NFB_FUN(12) NFB_FUN(13) NFB_FUN(14) NFB_FUN(15)
NFB_FUN(16) NFB_FUN(17) NFB_FUN(18) NFB_FUN(19) NFB_FUN(20)
typedef void (*NewFileFun)();
static NewFileFun CreateNewFileFuns[TemplateMaxCount] = {
    CreateNewFile1, CreateNewFile2, CreateNewFile3, CreateNewFile4, CreateNewFile5,
    CreateNewFile6, CreateNewFile7, CreateNewFile8, CreateNewFile9, CreateNewFile10,
    CreateNewFile11, CreateNewFile12, CreateNewFile13, CreateNewFile14, CreateNewFile15,
    CreateNewFile16, CreateNewFile17, CreateNewFile18, CreateNewFile19, CreateNewFile20,
};

// --- config dialog ---------------------------------------------------------------------

@interface NfbConfigController : NSObject
- (void)show;
@end

@implementation NfbConfigController {
    NSPanel *_panel;
    NSPopUpButton *_countPopup, *_slotPopup, *_typePopup;
    NSTextField *_nameField;
    NSButton *_autoShowCk;
    NfbTemplate _edit[TemplateMaxCount];
    int _editCount;
    int _curSlot;
}

- (void)buildIfNeeded {
    if (_panel) return;
    NSTextField *countLbl = [NSTextField labelWithString:@"Template count:"];
    _countPopup = [[NSPopUpButton alloc] init];
    for (int i = TemplateMinCount; i <= TemplateMaxCount; i++)
        [_countPopup addItemWithTitle:[NSString stringWithFormat:@"%d", i]];
    _countPopup.target = self;
    _countPopup.action = @selector(countChanged:);

    NSTextField *slotLbl = [NSTextField labelWithString:@"Template:"];
    _slotPopup = [[NSPopUpButton alloc] init];
    _slotPopup.target = self;
    _slotPopup.action = @selector(slotChanged:);

    NSTextField *nameLbl = [NSTextField labelWithString:@"Name:"];
    _nameField = [NSTextField textFieldWithString:@""];
    [_nameField.widthAnchor constraintEqualToConstant:200].active = YES;

    NSTextField *typeLbl = [NSTextField labelWithString:@"Type:"];
    _typePopup = [[NSPopUpButton alloc] init];
    for (int i = 0; i < kLangTypeCount; i++)
        [_typePopup addItemWithTitle:[NSString stringWithUTF8String:kLangTypeStr[i]]];

    NSButton *editBtn = [NSButton buttonWithTitle:@"Edit template file"
                                           target:self action:@selector(editTemplate:)];
    _autoShowCk = [NSButton checkboxWithTitle:@"Auto show in browser when saved"
                                       target:nil action:nil];
    NSButton *saveBtn = [NSButton buttonWithTitle:@"Save" target:self action:@selector(saveClicked:)];
    saveBtn.keyEquivalent = @"\r";
    NSButton *closeBtn = [NSButton buttonWithTitle:@"Close" target:self action:@selector(closeClicked:)];

    NSStackView *r1 = [NSStackView stackViewWithViews:@[ countLbl, _countPopup ]];
    NSStackView *r2 = [NSStackView stackViewWithViews:@[ slotLbl, _slotPopup, editBtn ]];
    NSStackView *r3 = [NSStackView stackViewWithViews:@[ nameLbl, _nameField ]];
    NSStackView *r4 = [NSStackView stackViewWithViews:@[ typeLbl, _typePopup ]];
    NSStackView *r5 = [NSStackView stackViewWithViews:@[ closeBtn, saveBtn ]];
    NSTextField *hint = [NSTextField wrappingLabelWithString:
        @"^! in a template marks the initial cursor position. Menu titles "
        @"refresh at the next launch."];
    hint.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    hint.textColor = [NSColor secondaryLabelColor];
    [hint.widthAnchor constraintLessThanOrEqualToConstant:340].active = YES;

    NSStackView *stack = [NSStackView stackViewWithViews:@[ r1, r2, r3, r4, _autoShowCk, hint, r5 ]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 10;
    stack.edgeInsets = NSEdgeInsetsMake(16, 16, 16, 16);

    _panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 400, 300)
                                        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                          backing:NSBackingStoreBuffered
                                            defer:NO];
    _panel.title = @"Newfile&Browser Options";
    _panel.releasedWhenClosed = NO;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [_panel.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:_panel.contentView.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:_panel.contentView.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:_panel.contentView.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:_panel.contentView.bottomAnchor],
    ]];
    [_panel setContentSize:stack.fittingSize];
}

- (void)reloadSlotPopup {
    [_slotPopup removeAllItems];
    for (int i = 0; i < _editCount; i++)
        [_slotPopup addItemWithTitle:[NSString stringWithFormat:@"%d — %s", i + 1,
                                      _edit[i].name.c_str()]];
    if (_curSlot >= _editCount) _curSlot = 0;
    [_slotPopup selectItemAtIndex:_curSlot];
}

- (void)loadSlotFields {
    _nameField.stringValue = [NSString stringWithUTF8String:_edit[_curSlot].name.c_str()] ?: @"";
    int t = _edit[_curSlot].type;
    [_typePopup selectItemAtIndex:(t >= 0 && t < kLangTypeCount) ? t : 0];
}

- (void)storeSlotFields {
    _edit[_curSlot].name = _nameField.stringValue.UTF8String ?: "";
    _edit[_curSlot].type = (int)_typePopup.indexOfSelectedItem;
}

- (void)show {
    [self buildIfNeeded];
    _editCount = TemplateCount;
    for (int i = 0; i < TemplateMaxCount; i++) _edit[i] = NewFileType[i];
    _curSlot = 0;
    [_countPopup selectItemAtIndex:TemplateCount - TemplateMinCount];
    _autoShowCk.state = AutoShow ? NSControlStateValueOn : NSControlStateValueOff;
    [self reloadSlotPopup];
    [self loadSlotFields];
    [_panel center];
    [_panel makeKeyAndOrderFront:nil];
}

- (void)countChanged:(id)sender {
    [self storeSlotFields];
    _editCount = (int)_countPopup.indexOfSelectedItem + TemplateMinCount;
    [self reloadSlotPopup];
    [self loadSlotFields];
}

- (void)slotChanged:(id)sender {
    [self storeSlotFields];
    _curSlot = (int)_slotPopup.indexOfSelectedItem;
    [self loadSlotFields];
}

- (void)editTemplate:(id)sender {
    [self storeSlotFields];
    std::string tpl = templatePath(_curSlot + 1);
    if (!fileExists(tpl)) {
        std::ofstream out(tpl);   // create empty so DOOPEN works
    }
    npp(NPPM_DOOPEN, 0, (intptr_t)tpl.c_str());
}

- (void)saveClicked:(id)sender {
    [self storeSlotFields];
    TemplateCount = _editCount;
    for (int i = 0; i < TemplateMaxCount; i++) NewFileType[i] = _edit[i];
    AutoShow = _autoShowCk.state == NSControlStateValueOn;
    persistSettings();
    [_panel orderOut:nil];
}

- (void)closeClicked:(id)sender { [_panel orderOut:nil]; }
@end

static void SetConfig() {
    if (!g_config) g_config = [[NfbConfigController alloc] init];
    [g_config show];
}

static void AboutThis() {
    alertBox(@"About Newfile&Browser",
             @"Create new files from up to 20 self-defined templates "
             @"(⌃⇧N / ⌃⌥⇧N for templates 1 and 2). In a template, ^! marks "
             @"the initial cursor position; the template also sets the "
             @"language.\n\nThe inner browser previews the current file "
             @"(⌃⌘E saves and shows it) and can auto-refresh on save "
             @"(HTML workflows).\n\nOriginal Windows plugin v0.1.5 by "
             @"Austin Young (GPL-2+)\nmacOS port v1.0.0 (WebKit browser)");
}

// --- exports -------------------------------------------------------------------------------

extern "C" {

NPP_EXPORT void setInfo(struct NppData data) {
    nppData = data;
    char buf[2048] = {0};
    npp(NPPM_GETPLUGINSCONFIGDIR, sizeof(buf), (intptr_t)buf);
    g_configDir = buf;
    if (!g_configDir.empty()) {
        g_iniPath = g_configDir + "/NewfileBrowser.ini";
        iniLoad();
    }
    // Seed the two default templates when missing (upstream parity).
    if (!g_configDir.empty()) {
        if (!fileExists(templatePath(1))) {
            std::ofstream out(templatePath(1));
            out << kHTMLDefault;
        }
        if (!fileExists(templatePath(2))) {
            std::ofstream out(templatePath(2));
            out << kJAVADefault;
        }
    }
    TemplateCount = iniInt("TemplateCount", TemplateMinCount);
    if (TemplateCount < TemplateMinCount || TemplateCount > TemplateMaxCount)
        TemplateCount = 2;
    for (int i = 0; i < TemplateCount; i++) {
        int defType = 0; // L_TEXT
        if (i == 0) defType = 8;   // L_HTML
        if (i == 1) defType = 6;   // L_JAVA
        NewFileType[i].type =
            iniInt("NewFile" + std::to_string(i + 1) + "Type", defType);
        NewFileType[i].name =
            iniStr("NewFile" + std::to_string(i + 1) + "Name", "");
    }
    AutoShow = iniInt("AutoShow", 1) == 1;
}

NPP_EXPORT const char *getName(void) {
    return PLUGIN_NAME;
}

NPP_EXPORT FuncItem *getFuncsArray(int *nbF) {
    static ShortcutKey key1{}, key2{}, keyBrowser{};
    key1._isCtrl = true; key1._isShift = true; key1._key = 'N';
    key2._isCtrl = true; key2._isAlt = true; key2._isShift = true; key2._key = 'N';
    keyBrowser._isCtrl = true; keyBrowser._isCmd = true; keyBrowser._key = 'E';

    auto set = [](int i, const char *name, PFUNCPLUGINCMD fn, ShortcutKey *sk) {
        memset(&funcItem[i], 0, sizeof(FuncItem));
        snprintf(funcItem[i]._itemName, sizeof(funcItem[i]._itemName), "%s", name);
        funcItem[i]._pFunc = fn;
        funcItem[i]._pShKey = sk;
    };
    for (int i = 0; i < TemplateCount; i++) {
        const char *typeName = (NewFileType[i].type >= 0 &&
                                NewFileType[i].type < kLangTypeCount)
                                   ? kLangTypeStr[NewFileType[i].type] : "TXT";
        char title[64];
        snprintf(title, sizeof(title), "Create %s file %d, %s", typeName, i + 1,
                 NewFileType[i].name.c_str());
        set(i, title, CreateNewFileFuns[i],
            i == 0 ? &key1 : (i == 1 ? &key2 : nullptr));
    }
    set(TemplateCount + 0, "Show in Browser", ShowBrowser, &keyBrowser);
    set(TemplateCount + 1, "Only show Browser", OnlyShowBrowser, nullptr);
    set(TemplateCount + 2, "Option", SetConfig, nullptr);
    set(TemplateCount + 3, "About Newfile&&Browser", AboutThis, nullptr);
    *nbF = TemplateCount + 4;
    return funcItem;
}

NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n) return;
    switch (n->nmhdr.code) {
    case NPPN_FILESAVED: {
        char path[2048] = {0};
        npp(NPPM_GETFULLCURRENTPATH, sizeof(path), (intptr_t)path);
        for (auto &t : ArrTempfile) {
            if (t == path && !DoBrowser) {
                alertBox(@"Warning",
                         @"File is saved to temporary path, it will be removed "
                         @"when exit, pls save as to another!");
                break;
            }
        }
        if (!DoBrowser && AutoShow && !g_browserURL.empty() && g_browserURL == path)
            [g_browser gotoPath:g_browserURL];
        break;
    }
    case NPPN_SHUTDOWN:
        persistSettings();
        // Our own temp copies only.
        for (auto &t : ArrTempfile) unlink(t.c_str());
        if (g_panelHandle) {
            npp(NPPM_DMM_UNREGISTERPANEL, (uintptr_t)g_panelHandle);
            g_panelHandle = 0;
        }
        break;
    default:
        break;
    }
}

NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) {
    return 1;
}

} // extern "C"
