// Exercise the shipping Cocoa delegate and WebKit view inside a disposable app bundle.
#define main airlock_application_main
#import "../macos/Portable.m"
#undef main

static BOOL waitFor(BOOL (^condition)(void), NSTimeInterval timeout) {
    NSDate *deadline=[NSDate dateWithTimeIntervalSinceNow:timeout];
    do {
        if (condition()) return YES;
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.04]];
    } while (deadline.timeIntervalSinceNow>0);
    return NO;
}
static id javascript(WKWebView *view, NSString *source) {
    __block BOOL done=NO; __block id result=nil; __block NSError *error=nil;
    [view evaluateJavaScript:source completionHandler:^(id value,NSError *problem){result=value;error=problem;done=YES;}];
    if (!waitFor(^BOOL{return done;},7) || error) return nil;
    return result;
}
static void require(BOOL value, NSString *label) {
    if (!value) { fprintf(stderr,"Window check failed: %s\n",label.UTF8String); exit(1); }
}

// A headless test host can build and run this check without a WindowServer
// or a pasteboard service. The clipboard items themselves are AppKit objects.
@interface RecallFixturePasteboard : NSObject
@property (copy) NSArray<NSPasteboardItem *> *pasteboardItems;
@property NSInteger changeCount;
@end
@implementation RecallFixturePasteboard
- (NSInteger)clearContents {
    self.pasteboardItems = @[];
    return ++_changeCount;
}
- (BOOL)writeObjects:(NSArray<NSPasteboardItem *> *)items {
    self.pasteboardItems = items;
    ++_changeCount;
    return YES;
}
@end
static void pageHas(WKWebView *view,NSString *expression) {
    require(waitFor(^BOOL{return [javascript(view,expression) isEqual:@YES];},12), expression);
}

static NSURL *fixtureURLReceipt(NSBundle *bundle) {
    return [bundle.bundleURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"fixture-url.txt"];
}
@interface DesktopFixtureDelegate : NSObject <NSApplicationDelegate>
@end
@implementation DesktopFixtureDelegate
- (void)application:(NSApplication *)application openURLs:(NSArray<NSURL *> *)urls {
    NSString *received=[[urls valueForKey:@"absoluteString"] componentsJoinedByString:@"\n"];
    [received writeToURL:fixtureURLReceipt(NSBundle.mainBundle) atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}
@end

static void click(WKWebView *view, NSString *label) {
    NSString *button=[NSString stringWithFormat:@"Array.from(document.querySelectorAll('button')).find(b=>(b.getAttribute('aria-label')||b.textContent.trim())==='%@' && !b.disabled && b.getClientRects().length)",label];
    pageHas(view,[NSString stringWithFormat:@"Boolean(%@)",button]);
    require([javascript(view,[NSString stringWithFormat:@"(%@).click();true",button]) isEqual:@YES],label);
}

static void checkShortPairingDialog(PrivacyLauncher *launcher, NSString *pairURL) {
    NSRect originalFrame=launcher.window.frame;
    WKWebView *view=launcher.panel.view;
    pageHas(view,@"document.querySelectorAll('#app.home nav button').length===3");
    click(view,@"Privacy & connections");
    click(view,@"Pair iPhone");
    click(view,@"Unlock workspace");
    pageHas(view,@"location.pathname==='/workspace/personal' && [...document.querySelectorAll('#app button')].some(b=>b.textContent==='Create pairing link')");
    [launcher.window setContentSize:NSMakeSize(400,320)];
    pageHas(view,@"innerWidth<=405 && innerHeight<=325");
    NSString *setup=[NSString stringWithFormat:
        @"(() => {"
         "const f=modal('Connect your iPhone');"
         "note(f,'Scan with Camera, then return to this Mac to approve.');"
         "const qr=el('div',null,'pair-qr'); f.append(qr); void phoneQR(qr,'%@');"
         "const actions=el('div',null,'buttons');"
         "actions.append(button('Copy pairing link',()=>{}),button('Cancel pairing',()=>{}));"
         "f.append(actions); return true;"
         "})()",pairURL];
    require([javascript(view,setup) isEqual:@YES],@"open pairing-sized sheet in short window");
    pageHas(view,@"document.querySelector('dialog .pair-code')?.naturalWidth>0");
    javascript(view,@"document.querySelector('dialog .buttons button:last-child').scrollIntoView({block:'end'}); true");
    pageHas(view,
        @"(() => {"
         "const d=document.querySelector('dialog'), controls=d.querySelectorAll('.buttons button');"
         "const [first,last]=Array.from(controls,b=>b.getBoundingClientRect());"
         "const c=d.querySelector('#close').getBoundingClientRect(), box=d.getBoundingClientRect();"
         "const hit=r=>document.elementFromPoint(r.left+r.width/2,r.top+r.height/2);"
         "return box.top>=0 && box.bottom<=innerHeight+1 && box.left>=0 && box.right<=innerWidth+1"
         " && hit(c)===d.querySelector('#close') && hit(last)===controls[1]"
         " && Math.max(last.left-first.right,last.top-first.bottom)>=6;"
         "})()");
    click(view,@"Close");
    [launcher.window setFrame:originalFrame display:YES];
}

static void checkClientLaunch(PrivacyLauncher *launcher, NSBundle *fixture, NSString *name) {
    WKWebView *view=launcher.panel.view;
    NSString *client=[name lowercaseString];
    NSString *bundleID=[client isEqual:@"codex"] ? @"com.openai.codex" : @"com.todesktop.230313mzl4w4u92";
    require([fixture.bundleIdentifier isEqual:bundleID],@"expected fixture bundle ID");
    NSArray *(^instances)(void)=^{return [NSRunningApplication runningApplicationsWithBundleIdentifier:bundleID];};
    require(instances().count==0,@"fixture initially closed");
    pageHas(view,@"document.querySelectorAll('#app.home nav button').length===3");
    click(view,@"Connect agent");
    require(instances().count==0,@"opening the picker does not open an app");
    click(view,name);
    pageHas(view,@"Array.from(document.querySelectorAll('#app label')).some(l=>l.textContent.includes('use my shareable memories'))");
    require(instances().count==0,@"agent waits for the memory access choice");
    NSString *submit=javascript(view,@"Array.from(document.querySelectorAll('#app button')).find(b=>/^(Connect|Save) & open /.test(b.textContent))?.textContent");
    require([submit hasSuffix:name],@"save access for the intended agent");
    click(view,submit);
    require(waitFor(^BOOL{return instances().count==1;},25),@"saving access launched the desktop fixture");
    NSRunningApplication *first=instances().firstObject;
    require([first.bundleURL.URLByResolvingSymlinksInPath.path isEqual:fixture.bundleURL.URLByResolvingSymlinksInPath.path],@"launched the intended fixture bundle");
    NSString *expected=[client isEqual:@"codex"]?@"codex://threads/new":@"cursor://anysphere.cursor-deeplink/prompt";
    NSString *param=[client isEqual:@"codex"]?@"prompt":@"text";
    BOOL (^receivedPrompt)(void)=^BOOL{
        NSString *raw=[NSString stringWithContentsOfURL:fixtureURLReceipt(fixture) encoding:NSUTF8StringEncoding error:NULL];
        if(!raw)return NO;
        NSURLComponents *components=[NSURLComponents componentsWithString:raw];
        NSArray<NSURLQueryItem *> *query=components.queryItems;
        components.query=nil;
        if (![components.string isEqual:expected]) return NO;
        NSMutableDictionary *values=[NSMutableDictionary dictionary];
        for (NSURLQueryItem *item in query) {
            if (!item.value || values[item.name]) return NO;
            values[item.name]=item.value;
        }
        if (![values[param] isEqual:@"Call only the Airlock privacy_status tool and report whether it responds."]) return NO;
        if ([client isEqual:@"cursor"]) return query.count==1;
        NSString *folder=[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/Airlock Agent Checks/codex"];
        if (query.count!=2 || ![values[@"path"] isEqual:folder]) return NO;
        NSDictionary *attrs=[NSFileManager.defaultManager attributesOfItemAtPath:folder error:nil];
        NSArray *contents=[NSFileManager.defaultManager contentsOfDirectoryAtPath:folder error:nil];
        return [attrs[NSFileType] isEqual:NSFileTypeDirectory] && [attrs[NSFilePosixPermissions] unsignedIntegerValue]==0700 && contents && !contents.count;
    };
    require(waitFor(receivedPrompt,12),@"the app received its documented compose URL and only the fixed status prompt");
    pageHas(view,@"[...document.querySelectorAll('#app button')].some(b=>b.textContent==='Manage access' && b.getClientRects().length)");
    require([javascript(view,@"!document.querySelector('dialog[open]') && !document.querySelector('#app').innerText.includes('Copy test request')") isEqual:@YES],@"no manual settings dialog");
    click(view,@"Manage access");
    pageHas(view,@"[...document.querySelectorAll('#app button')].some(b=>b.textContent==='Save access' && b.getClientRects().length)");
    require([[NSFileManager defaultManager] removeItemAtURL:fixtureURLReceipt(fixture) error:NULL],@"clear the first draft receipt");
    [view loadRequest:[NSURLRequest requestWithURL:launcher.url]];
    pageHas(view,@"document.querySelectorAll('#app.home nav button').length===3");
    click(view,@"Connect agent");click(view,name);
    pageHas(view,@"[...document.querySelectorAll('#app button')].some(b=>b.textContent==='Manage access' && b.getClientRects().length)");
    require(waitFor(receivedPrompt,12),@"the running app received the second status draft");
    require(instances().count==1 && !first.terminated && ((NSRunningApplication *)instances().firstObject).processIdentifier==first.processIdentifier,@"second open reused the same PID");
    // Terminate only the unique disposable fixture that this test created.
    kill(first.processIdentifier,SIGTERM); require(waitFor(^BOOL{return instances().count==0;},8),@"fixture closed");
    [launcher.panel detach];
}
int main(int argc,const char *argv[]) {
    @autoreleasepool {
        umask(0077);
        require(ClaudeSettingsURL([NSURL URLWithString:@"https://claude.ai/new#settings/personalization"]),@"new Claude settings recognized");
        require(ClaudeSettingsURL(@"https://claude.ai/settings/account"),@"account settings recognized");
        require(!ClaudeSettingsURL(@"https://claude.ai/chat/abc") && !ClaudeSettingsURL(@"https://claude.ai.example/settings") &&
                !ClaudeSettingsURL(@"https://example.org/#settings/personalization") && !ClaudeSettingsURL(@"https://claude.ai:8443/settings") &&
                !ClaudeSettingsURL(nil),@"only Claude settings may be edited");
        NSString *existingPreferences=@"Use short paragraphs.\nKeep my formatting.";
        NSString *appended=ClaudeInstructionsWithRecall(existingPreferences);
        require([appended isEqual:[existingPreferences stringByAppendingFormat:@"\n\n%@",ClaudeRecallRule]],@"recall setup preserves existing instructions");
        require([ClaudeInstructionsWithRecall(appended) isEqual:appended],@"recall setup is idempotent");
        require([ClaudeInstructionsWithRecall(@"") isEqual:ClaudeRecallRule],@"recall setup handles empty preferences");
        NSDate *launch = [NSDate dateWithTimeIntervalSince1970:100];
        require(ClaudeNeedsConfigReload(launch, [launch dateByAddingTimeInterval:1]), @"running Claude needs newly written registration");
        require(!ClaudeNeedsConfigReload(launch, launch) && !ClaudeNeedsConfigReload(launch, [launch dateByAddingTimeInterval:-1]) &&
                !ClaudeNeedsConfigReload(nil, launch) && !ClaudeNeedsConfigReload(launch, nil), @"current and closed clients need no restart");
        require(!ClaudePageURL(@"file:///local/renderer") && ClaudePageURL(@"https://claude.ai/new"), @"wait for the hosted renderer before opening Settings");
        __block NSUInteger trustChecks = 0;
        require(ClaudeWaitFor(1, 0.001, ^id { return ++trustChecks == 2 ? @YES : nil; }) != nil && trustChecks == 2,
                @"an asynchronous Accessibility grant resumes the original setup");
        require(ClaudeWaitFor(0, 0, ^id { return nil; }) == nil,@"an ungranted permission expires without starting setup");
        // Restoring the prior pane can expose the editor late, without any tab.
        __block NSUInteger editorPolls = 0, tabPresses = 0;
        id editor = [NSObject new], accountTab = [NSObject new];
        BOOL (^selectAccount)(id) = ^BOOL(id tab) { tabPresses++; return tab == accountTab; };
        id resolved = ClaudeResolveEditor(^id { return ++editorPolls >= 2 ? editor : nil; },
                                          ^id { return nil; }, selectAccount);
        require(resolved == editor && tabPresses == 0, @"delayed account editor without navigation");
        editorPolls = 0;
        resolved = ClaudeResolveEditor(^id { return ++editorPolls >= 2 ? editor : nil; },
                                       ^id { return accountTab; }, selectAccount);
        require(resolved == editor && tabPresses == 0, @"editor appeared while finding account tab");
        resolved = ClaudeResolveEditor(^id { return tabPresses ? editor : nil; },
                                       ^id { return accountTab; }, selectAccount);
        require(resolved == editor && tabPresses == 1, @"switch to account tab only once");
        RecallFixturePasteboard *isolatedClipboard=[RecallFixturePasteboard new];
        NSPasteboardItem *rich=[NSPasteboardItem new], *second=[NSPasteboardItem new];
        [rich setString:@"Owner text" forType:NSPasteboardTypeString];
        NSData *custom=[@"owner metadata" dataUsingEncoding:NSUTF8StringEncoding];
        [rich setData:custom forType:@"dev.airlock.fixture"];
        [second setString:@"Second item" forType:NSPasteboardTypeString];
        [isolatedClipboard writeObjects:@[rich,second]];
        require(ClaudeWithPasteboard((id)isolatedClipboard,ClaudeRecallRule,^BOOL {
            return [ClaudeRecallRule isEqual:[isolatedClipboard.pasteboardItems.firstObject stringForType:NSPasteboardTypeString]];
        }),@"only the recall instruction is provided for Paste");
        NSArray<NSPasteboardItem *> *restored=isolatedClipboard.pasteboardItems;
        require(restored.count==2 && [[restored[0] stringForType:NSPasteboardTypeString] isEqual:@"Owner text"] &&
                [[restored[0] dataForType:@"dev.airlock.fixture"] isEqual:custom] &&
                [[restored[1] stringForType:NSPasteboardTypeString] isEqual:@"Second item"],@"restore all owner clipboard representations");
        require(!ClaudeWithPasteboard((id)isolatedClipboard,ClaudeRecallRule,^BOOL {
            NSPasteboardItem *fresh=[NSPasteboardItem new];
            [fresh setString:@"New user copy" forType:NSPasteboardTypeString];
            [isolatedClipboard clearContents];
            [isolatedClipboard writeObjects:@[fresh]]; return NO;
        }) && [[isolatedClipboard.pasteboardItems.firstObject stringForType:NSPasteboardTypeString] isEqual:@"New user copy"],@"a concurrent copy survives failed insertion");
        if ([NSProcessInfo.processInfo.arguments containsObject:@"--test-recall-instruction"]) return 0;
        NSApplication *app=NSApplication.sharedApplication;
        if ([[NSBundle.mainBundle objectForInfoDictionaryKey:@"AirlockDisposableLaunchFixture"] boolValue]) {
            if ([NSProcessInfo.processInfo.arguments containsObject:@"--register-disposable-fixture"]) {
                [app finishLaunching];
                return 0;
            }
            static DesktopFixtureDelegate *delegate;
            delegate=[DesktopFixtureDelegate new];
            app.delegate=delegate;
            [app setActivationPolicy:NSApplicationActivationPolicyRegular];
            NSWindow *window=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,250,180) styleMask:NSWindowStyleMaskTitled
                                      backing:NSBackingStoreBuffered defer:NO];
            window.title=@"Airlock test client";
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,90*NSEC_PER_SEC),dispatch_get_main_queue(),^{ [NSApp terminate:nil]; });
            [window makeKeyAndOrderFront:nil]; [app run]; return 0;
        }
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [app finishLaunching];
        NSString *sample=@"https://airlock.example.test/phone#pair=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
        NSData *png=AirlockPhonePairingPNG(sample);
        require(png.length>100,@"pairing QR generated on Mac");
        CIDetector *scanner=[CIDetector detectorOfType:CIDetectorTypeQRCode context:nil options:@{CIDetectorAccuracy:CIDetectorAccuracyHigh}];
        NSArray *codes=[scanner featuresInImage:[CIImage imageWithData:png]];
        require(codes.count==1 && [[(CIQRCodeFeature *)codes.firstObject messageString] isEqual:sample],@"camera-readable complete pairing URL");
        NSArray *options=NSProcessInfo.processInfo.arguments;
        NSUInteger lookup=[options indexOfObject:@"--find-installed-bundle"];
        if (lookup!=NSNotFound) {
            NSString *identifier=options[lookup+1];
            NSURL *installed=[NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:identifier];
            if (installed) puts(installed.path.UTF8String);
            return 0;
        }
        PrivacyLauncher *launcher=[PrivacyLauncher new];
        [launcher applicationDidFinishLaunching:nil];
        require(waitFor(^BOOL{return launcher.panel!=nil;},25),@"authenticated native window");
        NSArray *args=NSProcessInfo.processInfo.arguments;
        if ([args containsObject:@"--test-pairing-layout"]) {
            checkShortPairingDialog(launcher,sample);
            [launcher.panel detach];
            puts("Native pairing QR and compact window controls passed.");
            return 0;
        }
        NSUInteger fixtureIndex=[args indexOfObject:@"--test-client"];
        if (fixtureIndex!=NSNotFound) {
            NSBundle *fixture=[NSBundle bundleWithPath:args[fixtureIndex+1]];
            require([[fixture objectForInfoDictionaryKey:@"AirlockDisposableLaunchFixture"] boolValue],@"isolated desktop fixture");
            checkClientLaunch(launcher,fixture,args[fixtureIndex+2]);
            puts("One-click connection launched the expected desktop client and reused its running process.");
            return 0;
        }
        WKWebView *view=launcher.panel.view;
        require(launcher.window.contentView==view && launcher.window.visible,@"Airlock owns the visible workspace");
        pageHas(view,@"document.querySelectorAll('#app.home nav button').length===3");
        NSArray *buttons=javascript(view,@"Array.from(document.querySelectorAll('nav button'), b=>b.textContent)");
        require([buttons isEqual:@[@"Connect agent",@"Context & memory",@"Privacy & connections"]],@"home controls");
        javascript(view,@"document.querySelectorAll('nav button')[0].click();true");
        pageHas(view,@"document.querySelector('h1')?.textContent==='Connect agent' && document.querySelectorAll('#app .agent-option').length===15");
        NSArray *picker=javascript(view,@"Array.from(document.querySelectorAll('#app button:not(.back),#app a[href],#app summary')).filter(b=>b.getClientRects().length).map(b=>b.getAttribute('aria-label')||b.textContent.trim())");
        for (NSString *label in @[@"Codex",@"Cursor",@"Claude Desktop",@"Claude Code",@"Meta Muse",@"OpenClaw",@"VS Code · GitHub Copilot",@"Gemini CLI",@"ChatGPT",@"Dot"])
            require([picker containsObject:label],[NSString stringWithFormat:@"%@ is directly selectable",label]);
        require(![picker containsObject:@"Other agents"],@"no extra directory click");
        require([javascript(view,@"!document.querySelector('dialog').open && location.pathname==='/workspace' && !sessionStorage.getItem('private-ai-owner')") isEqual:@YES],@"choosing Connect agent preserves the locked workspace");
        javascript(view,@"document.querySelector('.back').click();true");
        pageHas(view,@"document.querySelectorAll('nav button').length===3");
        javascript(view,@"document.querySelectorAll('nav button')[1].click();true");
        pageHas(view,@"Array.from(document.querySelectorAll('.menu-row')).some(b=>b.textContent==='Memories')");
        javascript(view,@"document.querySelector('.back').click();document.querySelectorAll('nav button')[2].click();true");
        pageHas(view,@"Array.from(document.querySelectorAll('.menu-row')).some(b=>b.textContent==='Data protection')");
        javascript(view,@"Array.from(document.querySelectorAll('.menu-row')).find(b=>b.textContent==='App settings').click();true");
        pageHas(view,@"Array.from(document.querySelectorAll('button')).some(b=>b.textContent==='Check for updates')");
        require([javascript(view,@"location.hash==='' && sessionStorage.getItem('private-ai-owner')===null") isEqual:@YES],@"owner session stays locked");
        [launcher.window orderOut:nil];[launcher openPanel:nil];
        require(waitFor(^BOOL{return !launcher.preparing;},10),@"Dock service check completed");
        require(launcher.window.visible && launcher.panel.view==view,@"a healthy Dock reopen preserves navigation");
        pageHas(view,@"document.querySelector('h1')?.textContent==='App settings'");
        NSURLComponents *stale=[NSURLComponents componentsWithURL:launcher.url resolvingAgainstBaseURL:NO];
        stale.query=@"view=connect";
        stale.fragment=@"expired-fixture-owner";
        [view loadRequest:[NSURLRequest requestWithURL:stale.URL]];
        pageHas(view,@"document.querySelector('.workspace-recovery h2')?.textContent==='Open Airlock again'");
        click(view,@"Reconnect Airlock");
        require(waitFor(^BOOL{return launcher.panel && launcher.panel.view!=view;},20),@"reconnect replaced stale web view");
        WKWebView *fresh=launcher.panel.view;
        pageHas(fresh,@"document.querySelectorAll('#app.home nav button').length===3");
        click(fresh,@"Connect agent");
        pageHas(fresh,@"document.querySelectorAll('.agent-option').length===15 && !document.querySelector('.workspace-recovery')");
        require([javascript(fresh,@"location.hash==='' && !sessionStorage.getItem('private-ai-owner')") isEqual:@YES],@"recovery authenticates the locked entry only");
        [launcher.panel detach];
        puts("Packaged native window, three navigation paths, unlock boundary, settings bridge and reopen passed.");
    }
    return 0;
}
