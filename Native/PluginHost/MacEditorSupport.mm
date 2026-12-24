#import <Cocoa/Cocoa.h>
extern "C" void vm_juce_hide_editor(void*);
@interface VMEditorActions : NSObject
@property(nonatomic,assign) void* plugin;
-(void)hideEditor:(id)sender;
@end
@implementation VMEditorActions
-(void)hideEditor:(id)sender { (void)sender; if(self.plugin)vm_juce_hide_editor(self.plugin); }
@end
static VMEditorActions* actions=nil;
// Force Touch's second stage must not steal a normal click from a plugin control.
static void configureClick(NSView* view, NSPressureConfiguration* configuration) {
    view.pressureConfiguration = configuration;
    for (NSView* child in view.subviews) configureClick(child, configuration);
}
extern "C" void vm_release_editor_commands(void* plugin) {
    if(actions.plugin==plugin)actions.plugin=nullptr;
}
// The worker is an accessory application for its whole life: its windows can be active and
// key, but it has no Dock icon, no app-switcher entry and no menu bar. A regular
// application would keep all three until it quits, one per loaded plugin. Plugins share
// this NSApplication and can change the policy, so it is checked again after each editor.
extern "C" void vm_stay_accessory(void) {
    if(NSApp.activationPolicy!=NSApplicationActivationPolicyAccessory)
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
}
// Never drawn (an accessory application has no menu bar), but key equivalents still go
// through the main menu: Cmd-W and Cmd-Q hide the editor instead of ending the plugin, and
// a plugin's native text fields and web views get cut, copy, paste and select all (a serial
// number, a preset name) only from here.
static void installMenu(void) {
    if(!actions) actions=[[VMEditorActions alloc] init];
    const char* language=getenv("AUDIOMEETER_LANGUAGE");
    const bool english=language && strcmp(language,"en")==0;
    NSMenu* menu=[[[NSMenu alloc] initWithTitle:@""] autorelease];
    NSMenuItem* root=[[[NSMenuItem alloc] initWithTitle:@"AM Plugin Worker" action:nil keyEquivalent:@""] autorelease];
    NSMenu* submenu=[[[NSMenu alloc] initWithTitle:@"AM Plugin Worker"] autorelease];
    NSString* closeTitle=english ? @"Close (Hide)" : @"閉じる（非表示）";
    for(NSString* key in @[@"w",@"q"]) {
        NSMenuItem* hide=[[[NSMenuItem alloc] initWithTitle:closeTitle action:@selector(hideEditor:) keyEquivalent:key] autorelease];
        hide.target=actions; [submenu addItem:hide];
    }
    root.submenu=submenu;[menu addItem:root];
    NSMenuItem* editRoot=[[[NSMenuItem alloc] initWithTitle:english ? @"Edit" : @"編集" action:nil keyEquivalent:@""] autorelease];
    NSMenu* edit=[[[NSMenu alloc] initWithTitle:editRoot.title] autorelease];
    [edit addItemWithTitle:english ? @"Cut" : @"カット" action:@selector(cut:) keyEquivalent:@"x"];
    [edit addItemWithTitle:english ? @"Copy" : @"コピー" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:english ? @"Paste" : @"ペースト" action:@selector(paste:) keyEquivalent:@"v"];
    [edit addItemWithTitle:english ? @"Select All" : @"すべてを選択" action:@selector(selectAll:) keyEquivalent:@"a"];
    editRoot.submenu=edit;[menu addItem:editRoot];
    NSApp.mainMenu=menu;
}
// Before the plugin is loaded, which can already show a licence or error dialog.
extern "C" void vm_configure_worker_application(void) {
    vm_stay_accessory();
    installMenu();
}
extern "C" void vm_configure_editor_clicks(void* nativeView,void* plugin) {
    NSView* view = (NSView*)nativeView;
    if (![view isKindOfClass:[NSView class]]) return;
    installMenu(); // Again: the plugin may have replaced the menu.
    actions.plugin=plugin;
    NSPressureConfiguration* configuration = [[[NSPressureConfiguration alloc] initWithPressureBehavior:NSPressureBehaviorPrimaryClick] autorelease];
    configureClick(view, configuration);
    NSWindow* window = view.window;
    // No minimise button: without a Dock icon there is nothing to bring the window back
    // from (with "minimise into application icon" it would simply be gone).
    window.styleMask = (window.styleMask | NSWindowStyleMaskClosable | NSWindowStyleMaskTitled) & ~NSWindowStyleMaskMiniaturizable;
    [window standardWindowButton:NSWindowCloseButton].hidden=NO;
    window.ignoresMouseEvents = NO;
    window.acceptsMouseMovedEvents = YES;
    window.tabbingMode = NSWindowTabbingModeDisallowed;
    // Asking for an editor left open on another Space brings it here instead of jumping there.
    if (!(window.collectionBehavior & NSWindowCollectionBehaviorCanJoinAllSpaces))
        window.collectionBehavior |= NSWindowCollectionBehaviorMoveToActiveSpace;
    vm_stay_accessory();
    if (window.miniaturized) [window deminiaturize:nil];
    [NSApp unhideWithoutActivation]; // "Hide Others" hides the worker's windows too.
    [NSApp activateIgnoringOtherApps:YES];
    [window makeKeyAndOrderFront:nil];
}

// True while the main thread runs a nested AppKit loop: a modal session (a plugin's own
// NSAlert -runModal, an open or save panel), a sheet on one of the worker's windows, or a
// menu or mouse-tracking loop. The plugin's code may then be on the stack below the loop,
// so its editor must not be deleted from a timer that fires inside it.
extern "C" int vm_main_loop_nested(void) {
    if (NSApp.modalWindow != nil) return 1;
    for (NSWindow* window in NSApp.windows) if (window.attachedSheet != nil) return 1;
    CFRunLoopMode mode = CFRunLoopCopyCurrentMode(CFRunLoopGetMain());
    const bool nested = mode != nullptr && !CFEqual(mode, kCFRunLoopDefaultMode);
    if (mode) CFRelease(mode);
    return nested ? 1 : 0;
}

// Why macOS refuses to load a bundle (architecture, missing library, signature...), in the
// system's words. Returns 0, leaving `out` empty, when it finds nothing wrong.
extern "C" int vm_bundle_load_error(const char* path, char* out, int size) {
    if (size>0) out[0]=0;
    NSURL* url=[NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
    NSBundle* bundle=[NSBundle bundleWithURL:url];
    NSError* error=nil;
    if (bundle && [bundle preflightAndReturnError:&error] && (bundle.loaded || [bundle loadAndReturnError:&error])) return 0;
    if (size>0 && error) strlcpy(out,(error.localizedFailureReason ?: error.localizedDescription).UTF8String,(size_t)size);
    return 1;
}
// True while macOS asks the application to quit because the user logs out, restarts or
// shuts down, as opposed to a quit aimed at the worker alone.
extern "C" int vm_quitting_for_logout(void) {
    NSAppleEventDescriptor* reason=[NSAppleEventManager.sharedAppleEventManager.currentAppleEvent attributeDescriptorForKeyword:kAEQuitReason];
    switch (reason.typeCodeValue ?: reason.enumCodeValue) {
        case kAELogOut: case kAEReallyLogOut: case kAEShutDown: case kAERestart:
        case kAEShowRestartDialog: case kAEShowShutdownDialog: return 1;
        default: return 0;
    }
}
// Only when the worker is the active application: an editor closed while the user is
// working elsewhere must not pull the mixer in front of that.
extern "C" void vm_return_focus_to_parent(int pid) {
    if (!NSApp.isActive) return;
    NSRunningApplication* parent=[NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (!parent) return;
    [NSApp yieldActivationToApplication:parent];
    [parent activateWithOptions:0];
}
