#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>

static NSString *const ClaudeBundleID = @"com.anthropic.claudefordesktop";
static NSString *const ClaudeRecallRule = @"When my question depends on my background, work, preferences, or past decisions, use Airlock’s get_private_context tool before answering, if it is available. Search using the topic of my question. I won’t mention Airlock or name a saved memory. If the search finds nothing relevant, tell me and ask what you need.";

static NSString *ClaudeInstructionsWithRecall(NSString *original) {
    if ([original containsString:ClaudeRecallRule]) return original;
    return original.length ? [original stringByAppendingFormat:@"\n\n%@", ClaudeRecallRule] : ClaudeRecallRule;
}

static id ClaudeAttribute(id node, CFStringRef key) {
    CFTypeRef value = NULL;
    if (node && AXUIElementCopyAttributeValue((__bridge AXUIElementRef)node, key, &value) == kAXErrorSuccess)
        return CFBridgingRelease(value);
    return nil;
}

static id ClaudeFind(id root, BOOL (^matches)(id)) {
    if (!root) return nil;
    NSMutableArray *pending = [NSMutableArray arrayWithObject:root];
    for (NSUInteger i = 0; i < pending.count && i < 1800; i++) {
        id node = pending[i];
        if (matches(node)) return node;
        NSArray *children = ClaudeAttribute(node, kAXChildrenAttribute);
        if ([children isKindOfClass:NSArray.class]) [pending addObjectsFromArray:children];
    }
    return nil;
}

static id ClaudeControl(id root, NSString *role, NSArray<NSString *> *names) {
    return ClaudeFind(root, ^BOOL(id node) {
        return [ClaudeAttribute(node, kAXRoleAttribute) isEqual:role] &&
            ([names containsObject:ClaudeAttribute(node, kAXTitleAttribute) ?: @""] ||
             [names containsObject:ClaudeAttribute(node, kAXDescriptionAttribute) ?: @""]);
    });
}

static NSURL *ClaudePageURL(id value) {
    NSURL *url = [value isKindOfClass:NSURL.class] ? value :
        ([value isKindOfClass:NSString.class] ? [NSURL URLWithString:value] : nil);
    if (![url.scheme.lowercaseString isEqual:@"https"] || ![url.host.lowercaseString isEqual:@"claude.ai"] ||
        url.user || url.password || (url.port && url.port.integerValue != 443)) return nil;
    return url;
}

static BOOL ClaudeSettingsURL(id value) {
    NSURL *url = ClaudePageURL(value);
    return ([url.path isEqual:@"/settings"] || [url.path hasPrefix:@"/settings/"] ||
         [url.fragment isEqual:@"settings"] || [url.fragment hasPrefix:@"settings/"]);
}

static id ClaudeSettingsArea(id app) {
    id window = ClaudeAttribute(app, kAXFocusedWindowAttribute);
    return ClaudeFind(window, ^BOOL(id node) {
        return [ClaudeAttribute(node, kAXRoleAttribute) isEqual:@"AXWebArea"] &&
            ClaudeSettingsURL(ClaudeAttribute(node, kAXURLAttribute));
    });
}

static id ClaudeWaitFor(NSTimeInterval timeout, NSTimeInterval interval, id (^lookup)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    do {
        id result = lookup();
        if (result) return result;
        if (deadline.timeIntervalSinceNow > 0) [NSThread sleepForTimeInterval:interval];
    } while (deadline.timeIntervalSinceNow > 0);
    return nil;
}

static id ClaudeWait(id (^lookup)(void)) {
    return ClaudeWaitFor(5, 0.15, lookup);
}

static BOOL ClaudePress(id node) {
    return node && AXUIElementPerformAction((__bridge AXUIElementRef)node, kAXPressAction) == kAXErrorSuccess;
}

// Target the signed-in Claude process. Sending Paste produces a real editor
// input event; accessibility value setters alone can leave React state empty.
static BOOL ClaudeKey(pid_t pid, CGKeyCode key, CGEventFlags flags) {
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, key, true);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, key, false);
    if (down && up) {
        CGEventSetFlags(down, flags);
        CGEventSetFlags(up, flags);
        CGEventPostToPid(pid, down);
        CGEventPostToPid(pid, up);
    }
    BOOL sent = down && up;
    if (down) CFRelease(down);
    if (up) CFRelease(up);
    return sent;
}

static BOOL ClaudeClickEditor(id app, id entry, pid_t pid) {
    CGPoint origin;
    CGSize size;
    id position = ClaudeAttribute(entry, kAXPositionAttribute), dimensions = ClaudeAttribute(entry, kAXSizeAttribute);
    if (!position || !dimensions ||
        !AXValueGetValue((__bridge AXValueRef)position, kAXValueCGPointType, &origin) ||
        !AXValueGetValue((__bridge AXValueRef)dimensions, kAXValueCGSizeType, &size)) return NO;
    CGPoint point = CGPointMake(origin.x + size.width/2, origin.y + size.height/2);
    AXUIElementRef hit = NULL;
    if (AXUIElementCopyElementAtPosition((__bridge AXUIElementRef)app, point.x, point.y, &hit) != kAXErrorSuccess) return NO;
    id target = CFBridgingRelease(hit);
    while (target && ![target isEqual:entry]) target = ClaudeAttribute(target, kAXParentAttribute);
    if (!target) return NO;
    for (NSNumber *type in @[@(kCGEventLeftMouseDown), @(kCGEventLeftMouseUp)]) {
        CGEventRef event = CGEventCreateMouseEvent(NULL, type.unsignedIntValue, point, kCGMouseButtonLeft);
        if (!event) return NO;
        CGEventSetIntegerValueField(event, kCGMouseEventClickState, 1);
        CGEventPostToPid(pid, event);
        CFRelease(event);
    }
    return YES;
}

// Preserve every advertised representation, including multi-item and rich
// clipboards. A simultaneous copy belongs to the user and must win.
static BOOL ClaudeWithPasteboard(NSPasteboard *board, NSString *suffix, BOOL (^paste)(void)) {
    NSInteger previous = board.changeCount;
    NSMutableArray *original = [NSMutableArray array];
    for (NSPasteboardItem *item in board.pasteboardItems) {
        NSPasteboardItem *copy = [NSPasteboardItem new];
        for (NSString *type in item.types) {
            NSData *data = [item dataForType:type];
            if (!data || ![copy setData:data forType:type]) return NO;
        }
        [original addObject:copy];
    }
    if (previous != board.changeCount) return NO;
    NSPasteboardItem *temporary = [NSPasteboardItem new];
    [temporary setString:suffix forType:NSPasteboardTypeString];
    [temporary setData:NSData.data forType:@"org.nspasteboard.TransientType"];
    [board clearContents];
    BOOL written = [board writeObjects:@[temporary]];
    NSInteger ours = board.changeCount;
    @try {
        return written && paste();
    } @finally {
        if (board.changeCount == ours) {
            [board clearContents];
            if (original.count) [board writeObjects:original];
        }
    }
}

// Electron can publish a menu and a local renderer before the signed-in web view
// can receive a Settings command. Only retry navigation, never a paste or save.
static id ClaudeOpenSettings(id app, pid_t pid) {
    id existing = ClaudeSettingsArea(app);
    if (existing) return existing;
    id page = ClaudeWaitFor(25, 0.25, ^id {
        id window = ClaudeAttribute(app, kAXFocusedWindowAttribute);
        return ClaudeFind(window, ^BOOL(id node) {
            return [ClaudeAttribute(node, kAXRoleAttribute) isEqual:@"AXWebArea"] &&
                ClaudePageURL(ClaudeAttribute(node, kAXURLAttribute)) != nil &&
                [ClaudeAttribute(node, kAXChildrenAttribute) count] > 0;
        });
    });
    if (!page) return nil;
    for (NSUInteger attempt = 0; attempt < 2; attempt++) {
        existing = ClaudeSettingsArea(app);
        if (existing) return existing;
        id menu = ClaudeControl(ClaudeAttribute(app, kAXMenuBarAttribute), @"AXMenuBarItem", @[@"Claude"]);
        id item = ClaudeControl(menu, @"AXMenuItem", @[@"Settings…", @"Settings..."]);
        if (!ClaudePress(item)) {
            if (![NSRunningApplication runningApplicationWithProcessIdentifier:pid].active) return nil;
            ClaudeKey(pid, 43, kCGEventFlagMaskCommand); // Command-comma
        }
        existing = ClaudeWaitFor(8, 0.2, ^id { return ClaudeSettingsArea(app); });
        if (existing) return existing;
    }
    return nil;
}

// Claude may restore the account pane before the instructions field appears.
// Poll both controls, and never navigate away from an editor that just loaded.
static id ClaudeResolveEditor(id (^field)(void), id (^tab)(void), BOOL (^press)(id)) {
    __block id entry = nil;
    id control = ClaudeWait(^id {
        entry = field();
        return entry ?: tab();
    });
    if (entry || !control) return entry;
    entry = field();
    if (entry) return entry;
    return press(control) ? ClaudeWait(field) : field();
}

static NSString *ClaudeInstallRecall(pid_t pid) {
    id app = CFBridgingRelease(AXUIElementCreateApplication(pid));
    // Electron exposes the complete web accessibility tree on request.
    AXUIElementSetAttributeValue((__bridge AXUIElementRef)app, CFSTR("AXManualAccessibility"), kCFBooleanTrue);
    id (^field)(void) = ^id { return ClaudeControl(ClaudeSettingsArea(app), @"AXTextArea", @[@"Instructions for Claude"]); };
    id (^save)(void) = ^id { return ClaudeControl(ClaudeSettingsArea(app), @"AXButton", @[@"Save changes"]); };
    id area = ClaudeOpenSettings(app, pid);
    if (!area) return @"Sign in to Claude Desktop and open Settings, then retry.";
    id entry = ClaudeResolveEditor(field, ^id {
        id current = ClaudeSettingsArea(app);
        return ClaudeControl(current, @"AXButton", @[@"Your Claude"]) ?:
            ClaudeControl(current, @"AXButton", @[@"Account"]);
    }, ^BOOL(id tab) { return ClaudePress(tab); });
    if (!entry) return @"Open Instructions for Claude in your account settings and retry.";
    if (save()) return @"Finish saving or discarding your existing Claude edits, then retry.";
    NSString *original = ClaudeAttribute(entry, kAXValueAttribute);
    if (![original isKindOfClass:NSString.class]) return @"Airlock could not read the existing instruction field.";
    NSString *updated = ClaudeInstructionsWithRecall(original);
    if ([updated isEqual:original]) return nil;
    AXUIElementRef text = (__bridge AXUIElementRef)entry;
    BOOL (^editing)(void) = ^BOOL {
        return [NSRunningApplication runningApplicationWithProcessIdentifier:pid].active &&
            [entry isEqual:ClaudeAttribute(app, kAXFocusedUIElementAttribute)] && [entry isEqual:field()];
    };
    if (!editing() && !ClaudeClickEditor(app, entry, pid))
        AXUIElementSetAttributeValue(text, kAXFocusedAttribute, kCFBooleanTrue);
    if (!ClaudeWait(^id { return editing() ? entry : nil; })) return @"Claude’s instruction field did not receive focus.";
    if (original.length) {
        // Never replace an existing selection or any of the owner's instructions.
        CFRange end = CFRangeMake(original.length, 0);
        id selection = CFBridgingRelease(AXValueCreate(kAXValueCFRangeType, &end));
        AXUIElementSetAttributeValue(text, kAXSelectedTextRangeAttribute, (__bridge CFTypeRef)selection);
        id actual = ClaudeAttribute(entry, kAXSelectedTextRangeAttribute);
        CFRange range;
        if (!actual || !AXValueGetValue((__bridge AXValueRef)actual, kAXValueCFRangeType, &range) ||
            range.location != end.location || range.length) return @"Claude could not place the cursor after your existing instructions.";
    }
    BOOL inserted = ClaudeWithPasteboard(NSPasteboard.generalPasteboard, [updated substringFromIndex:original.length], ^BOOL {
        if (!editing() || ![ClaudeAttribute(entry, kAXValueAttribute) isEqual:original]) return NO;
        if (!ClaudeKey(pid, 9, kCGEventFlagMaskCommand)) return NO; // Command-V
        return ClaudeWait(^id {
            id current = field();
            return current && [ClaudeAttribute(current, kAXValueAttribute) isEqual:updated] ? current : nil;
        }) != nil;
    });
    if (!inserted) return @"Claude did not confirm pasting the recall instruction. Review Your Claude settings and retry.";
    id current = field();
    if ([NSRunningApplication runningApplicationWithProcessIdentifier:pid].active &&
        [current isEqual:ClaudeAttribute(app, kAXFocusedUIElementAttribute)]) ClaudeKey(pid, 48, 0); // Tab
    id button = ClaudeWait(^id {
        id candidate = save();
        return [ClaudeAttribute(candidate, kAXEnabledAttribute) boolValue] ? candidate : nil;
    });
    if (![ClaudeAttribute(field(), kAXValueAttribute) isEqual:updated] || !ClaudePress(button))
        return @"Review the instruction field in Claude and choose Save changes.";
    // The button can be temporarily disabled while Claude submits a save.
    // Wait for it to disappear with the expected value still on screen.
    __block NSDate *cleanSince = nil;
    id confirmed = ClaudeWait(^id {
        id savedField = field();
        if (![ClaudeAttribute(savedField, kAXValueAttribute) isEqual:updated] || save()) {
            cleanSince = nil;
            return nil;
        }
        if (!cleanSince) cleanSince = NSDate.date;
        return -cleanSince.timeIntervalSinceNow >= 0.8 ? savedField : nil;
    });
    return confirmed ? nil : @"Check whether Claude saved the instruction, then retry.";
}

static void OpenClaudeForRecall(NSURL *url, void (^finish)(NSString *)) {
    NSWorkspaceOpenConfiguration *configuration = [NSWorkspaceOpenConfiguration configuration];
    configuration.activates = YES;
    [NSWorkspace.sharedWorkspace openApplicationAtURL:url configuration:configuration
        completionHandler:^(NSRunningApplication *app, NSError *error) {
            if (error || ![app.bundleIdentifier isEqual:ClaudeBundleID]) {
                dispatch_async(dispatch_get_main_queue(), ^{ finish(@"Claude Desktop could not open."); });
                return;
            }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSString *message = ClaudeInstallRecall(app.processIdentifier);
                dispatch_async(dispatch_get_main_queue(), ^{ finish(message); });
            });
        }];
}

static BOOL ClaudeNeedsConfigReload(NSDate *launch, NSDate *configChange) {
    return launch && configChange && [configChange compare:launch] == NSOrderedDescending;
}

static void StartClaudeRecall(NSURL *url, void (^finish)(NSString *)) {
    NSRunningApplication *running = [NSRunningApplication runningApplicationsWithBundleIdentifier:ClaudeBundleID].firstObject;
    NSString *config = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Claude/claude_desktop_config.json"];
    NSDate *changed = [[NSFileManager.defaultManager attributesOfItemAtPath:config error:nil] fileModificationDate];
    if (!ClaudeNeedsConfigReload(running.launchDate, changed)) {
        OpenClaudeForRecall(url, finish);
        return;
    }
    // A normal quit allows Claude to present its own unsaved-work dialog.
    // Never kill the process or dismiss that dialog on the user's behalf.
    if (![running terminate]) {
        finish(@"Claude is still using its previous connector settings. Finish any open work and quit Claude to continue.");
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        id stopped = ClaudeWaitFor(45, 0.25, ^id { return running.terminated ? @YES : nil; });
        dispatch_async(dispatch_get_main_queue(), ^{
            if (stopped) OpenClaudeForRecall(url, finish);
            else finish(@"Claude is still open. Finish any open work or respond to its quit dialog, then retry.");
        });
    });
}

static void ConfigureClaudeRecall(void (^finish)(NSString *)) {
    NSURL *url = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:ClaudeBundleID];
    if (!url) { finish(@"Install Claude Desktop before setting up automatic recall."); return; }
    if (AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt:@YES})) {
        StartClaudeRecall(url, finish);
        return;
    }
    // The first trust check returns before macOS displays its permission dialog.
    // Keep the user's original Connect action alive while they grant access.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        id granted = ClaudeWaitFor(120, 0.5, ^id { return AXIsProcessTrusted() ? @YES : nil; });
        dispatch_async(dispatch_get_main_queue(), ^{
            if (granted) { StartClaudeRecall(url, finish); return; }
            NSString *path = [NSBundle.mainBundle.bundlePath stringByAbbreviatingWithTildeInPath];
            finish([NSString stringWithFormat:@"In System Settings → Privacy & Security → Accessibility, allow the copy at %@. If an older Airlock entry is already on, remove that entry and add this copy, then retry.", path]);
        });
    });
}
