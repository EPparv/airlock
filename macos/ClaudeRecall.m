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

// Look only for named controls in Claude's own window or its application menu.
static id ClaudeControl(id root, NSString *role, NSArray<NSString *> *names) {
    if (!root) return nil;
    NSMutableArray *pending = [NSMutableArray arrayWithObject:root];
    for (NSUInteger i = 0; i < pending.count && i < 1800; i++) {
        id node = pending[i];
        if ([ClaudeAttribute(node, kAXRoleAttribute) isEqual:role] &&
            ([names containsObject:ClaudeAttribute(node, kAXTitleAttribute) ?: @""] ||
             [names containsObject:ClaudeAttribute(node, kAXDescriptionAttribute) ?: @""])) return node;
        NSArray *children = ClaudeAttribute(node, kAXChildrenAttribute);
        if ([children isKindOfClass:NSArray.class]) [pending addObjectsFromArray:children];
    }
    return nil;
}

static id ClaudeWait(id (^lookup)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
    do {
        id result = lookup();
        if (result) return result;
        [NSThread sleepForTimeInterval:0.15];
    } while (deadline.timeIntervalSinceNow > 0);
    return nil;
}

static BOOL ClaudePress(id node) {
    return node && AXUIElementPerformAction((__bridge AXUIElementRef)node, kAXPressAction) == kAXErrorSuccess;
}

static NSString *ClaudeInstallRecall(pid_t pid) {
    id app = CFBridgingRelease(AXUIElementCreateApplication(pid));
    // Electron exposes the complete web accessibility tree on request.
    AXUIElementSetAttributeValue((__bridge AXUIElementRef)app, CFSTR("AXManualAccessibility"), kCFBooleanTrue);
    id (^window)(void) = ^id { return ClaudeAttribute(app, kAXFocusedWindowAttribute); };
    id (^field)(void) = ^id { return ClaudeControl(window(), @"AXTextArea", @[@"Instructions for Claude"]); };
    id (^save)(void) = ^id { return ClaudeControl(window(), @"AXButton", @[@"Save changes"]); };
    id entry = field();
    if (!entry) {
        id menu = ClaudeAttribute(app, kAXMenuBarAttribute);
        id appMenu = ClaudeControl(menu, @"AXMenuBarItem", @[@"Claude"]);
        id (^settingsItem)(void) = ^id { return ClaudeControl(appMenu, @"AXMenuItem", @[@"Settings…", @"Settings..."]); };
        id settings = settingsItem();
        if (!settings && ClaudePress(appMenu)) settings = ClaudeWait(settingsItem);
        if (!ClaudePress(settings)) return @"Open Settings in Claude Desktop and retry.";
        id tab = ClaudeWait(^id { return ClaudeControl(window(), @"AXButton", @[@"Your Claude"]); });
        if (!ClaudePress(tab) || !(entry = ClaudeWait(field))) return @"Open Your Claude in Claude Desktop settings and retry.";
    }
    if (save()) return @"Finish saving or discarding your existing Claude edits, then retry.";
    NSString *original = ClaudeAttribute(entry, kAXValueAttribute);
    if (![original isKindOfClass:NSString.class]) return @"Airlock could not read the existing instruction field.";
    NSString *updated = ClaudeInstructionsWithRecall(original);
    if ([updated isEqual:original]) return nil;
    // Insert only at the end; a concurrent user edit must never be overwritten.
    CFRange end = CFRangeMake(original.length, 0);
    id selection = CFBridgingRelease(AXValueCreate(kAXValueCFRangeType, &end));
    AXUIElementRef text = (__bridge AXUIElementRef)entry;
    if (AXUIElementSetAttributeValue(text, kAXFocusedAttribute, kCFBooleanTrue) != kAXErrorSuccess ||
        AXUIElementSetAttributeValue(text, kAXSelectedTextRangeAttribute, (__bridge CFTypeRef)selection) != kAXErrorSuccess ||
        ![ClaudeAttribute(entry, kAXValueAttribute) isEqual:original] ||
        AXUIElementSetAttributeValue(text, kAXSelectedTextAttribute, (__bridge CFStringRef)[updated substringFromIndex:original.length]) != kAXErrorSuccess)
        return @"Claude could not accept the instruction automatically.";
    id button = ClaudeWait(save);
    if (![ClaudeAttribute(entry, kAXValueAttribute) isEqual:updated] || !ClaudePress(button))
        return @"Review the instruction field in Claude and choose Save changes.";
    id confirmed = ClaudeWait(^id {
        id current = field();
        return current && [ClaudeAttribute(current, kAXValueAttribute) isEqual:updated] && !save() ? current : nil;
    });
    return confirmed ? nil : @"Check whether Claude saved the instruction, then retry.";
}

static void ConfigureClaudeRecall(void (^finish)(NSString *)) {
    if (!AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt:@YES})) {
        finish(@"Allow Airlock in macOS Accessibility settings, then retry, or copy the instruction below.");
        return;
    }
    NSURL *url = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:ClaudeBundleID];
    if (!url) { finish(@"Install Claude Desktop before setting up automatic recall."); return; }
    [NSWorkspace.sharedWorkspace openApplicationAtURL:url configuration:[NSWorkspaceOpenConfiguration configuration]
        completionHandler:^(NSRunningApplication *app, NSError *error) {
            if (error || ![app.bundleIdentifier isEqual:ClaudeBundleID]) { finish(@"Claude Desktop could not open."); return; }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSString *message = ClaudeInstallRecall(app.processIdentifier);
                dispatch_async(dispatch_get_main_queue(), ^{ finish(message); });
            });
        }];
}
