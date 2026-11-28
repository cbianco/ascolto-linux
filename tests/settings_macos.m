#import <Cocoa/Cocoa.h>
#import "../src/macos/settings.h"
#include <math.h>
#include "ascolto.h"
#include "ascolto/local_stt.h"

@interface AscoltoSettingsWindow (PreviewTesting)
- (void)buildPage;
@end

@interface SettingsPreviewTarget : NSObject
@end
@implementation SettingsPreviewTarget
- (void)onToggleAutoTrigger:(id)sender { (void)sender; }
@end

static void verifySignInButton(AscoltoSettingsWindow *controller, NSString *directory, NSString *theme) {
    NSButton *button = [controller valueForKey:@"connect"];
    NSCAssert([button.title isEqual:@"Continue with ChatGPT"] && button.image, @"Sign-in must retain its accessible title and official logo");
    NSCAssert(button.action == NSSelectorFromString(@"signIn:"), @"Sign-in action must remain attached");
    for (NSNumber *key in @[@YES, @NO]) {
        if (key.boolValue) [controller.window makeKeyAndOrderFront:nil];
        else [controller.window resignKeyWindow];
        for (NSNumber *enabled in @[@YES, @NO]) {
            button.enabled = enabled.boolValue;
            [button setNeedsDisplay:YES]; [controller.window displayIfNeeded];
            NSBitmapImageRep *rep = [button bitmapImageRepForCachingDisplayInRect:button.bounds];
            [button cacheDisplayInRect:button.bounds toBitmapImageRep:rep];
            NSUInteger foreground = 0, background = 0;
            for (NSInteger y = 0; y < rep.pixelsHigh; y++) for (NSInteger x = 0; x < rep.pixelsWide; x++) {
                NSColor *pixel = [[rep colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.deviceRGBColorSpace];
                CGFloat r = pixel.redComponent, g = pixel.greenComponent, b = pixel.blueComponent;
                if (r > 0.35 && g > 0.35 && b > 0.35 && fabs(r-g) < 0.03 && fabs(g-b) < 0.03) foreground++;
                if (r < 0.1 && g < 0.1 && b < 0.1) background++;
            }
            NSCAssert(foreground > 100 && background > 500, @"Text and logo must remain visible against black in every window/control state");
            NSString *name = [NSString stringWithFormat:@"chatgpt-%@-%@-%@.png", theme, key.boolValue ? @"key" : @"inactive", enabled.boolValue ? @"enabled" : @"disabled"];
            [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[directory stringByAppendingPathComponent:name] atomically:YES];
        }
    }
    button.enabled = YES;
}

/* AppKit does not cache the full-size content view of an off-screen window, so
 * compose the sidebar and the whole page from their own caches. */
static NSData *windowPNG(AscoltoSettingsWindow *controller) {
    NSView *sidebar = [controller valueForKey:@"sidebar"], *page = [controller valueForKey:@"page"];
    NSSize size = NSMakeSize(NSWidth(sidebar.bounds) + NSWidth(page.bounds), MAX(NSHeight(sidebar.bounds), NSHeight(page.bounds)));
    NSBitmapImageRep *left = [sidebar bitmapImageRepForCachingDisplayInRect:sidebar.bounds];
    [sidebar cacheDisplayInRect:sidebar.bounds toBitmapImageRep:left];
    NSBitmapImageRep *right = [page bitmapImageRepForCachingDisplayInRect:page.bounds];
    [page cacheDisplayInRect:page.bounds toBitmapImageRep:right];
    NSBitmapImageRep *out = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:size.width pixelsHigh:size.height
        bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:out];
    [[NSColor windowBackgroundColor] setFill];
    NSRectFill(NSMakeRect(0, 0, size.width, size.height));
    [left drawInRect:NSMakeRect(0, size.height - NSHeight(sidebar.bounds), NSWidth(sidebar.bounds), NSHeight(sidebar.bounds))];
    [right drawInRect:NSMakeRect(NSWidth(sidebar.bounds), size.height - NSHeight(page.bounds), NSWidth(page.bounds), NSHeight(page.bounds))
             fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
    [NSGraphicsContext restoreGraphicsState];
    return [out representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}

static BOOL containsLabel(NSView *view, NSString *text) {
    if ([view isKindOfClass:NSTextField.class] && [[(NSTextField *)view stringValue] containsString:text]) return YES;
    if ([view isKindOfClass:NSButton.class] && [[(NSButton *)view title] containsString:text]) return YES;
    for (NSView *child in view.subviews) if (containsLabel(child, text)) return YES;
    return NO;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 2) return 2;
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        NSString *directory = @(argv[1]);
        [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];
        NSMenu *(^menu)(NSString*) = ^NSMenu*(NSString *title) {
            NSMenu *result = [[NSMenu alloc] initWithTitle:title];
            NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"System default" action:nil keyEquivalent:@""];
            item.state = NSControlStateValueOn; [result addItem:item]; return result;
        };
        SettingsPreviewTarget *target = [[SettingsPreviewTarget alloc] init];
        __block ascolto_local_models_snapshot_t localModels = {0};
        snprintf(localModels.selected,sizeof(localModels.selected),"whistle");localModels.available_bytes=32000000000ULL;
        const char *ids[]={"whistle", "whisper-turbo-q5", "parakeet-v3-q8", "qwen3-asr-1.7b", "nemotron-3.5-q8", "nemotron-3.5-bf16-ssd"};
        const char *names[]={"Whistle", "Whisper large-v3-turbo Q5", "Parakeet TDT v3", "Qwen3-ASR 1.7B", "Nemotron 3.5 Transcribe Q8_0", "Nemotron 3.5 Transcribe BF16 SSD"};
        const char *descriptions[]={
    "Current baseline. Lower agreement in our sample; very lightweight.",
    "Closest to the cloud reference in our Italian sample.",
    "Good agreement in our sample, with very low processing delay.",
    "Good agreement in our sample. Uses more memory than the other options.",
    "8-bit Q8_0 decoder with F16 audio encoder and a bounded SSD expert cache. Native CPU/Metal.",
    "Original BF16 weights with a bounded SSD expert cache. Experimental: high processing delay. Installation temporarily needs about 134 GB."};
        const char *hints[]={"Default · included · 17 MB", "Best test agreement", "Speed / quality balance", "CPU option · about 7 GB memory", "Q8_0 · SSD cache 4 GiB · CPU / Metal", "BF16 · SSD cache 4 GiB · high delay"};
        for(int i=0;i<ASCOLTO_LOCAL_MODEL_COUNT;i++){snprintf(localModels.models[i].id,40,"%s",ids[i]);snprintf(localModels.models[i].name,80,"%s",names[i]);snprintf(localModels.models[i].description,160,"%s",descriptions[i]);snprintf(localModels.models[i].hint,64,"%s",hints[i]);localModels.models[i].state=i?ASCOLTO_MODEL_MISSING:ASCOLTO_MODEL_INCLUDED;localModels.models[i].selected=i==0;localModels.models[i].bytes=i==1?574041195ULL:i==2?940663680ULL:i==3?4703112789ULL:i==4?36675056006ULL:i==5?67496016428ULL:0;}
        __block NSInteger microphonePermission = ASCOLTO_PERMISSION_GRANTED;
        __block NSInteger audioPermission = ASCOLTO_PERMISSION_NOT_DETERMINED;
        AscoltoSettingsWindow *controller = [[AscoltoSettingsWindow alloc] initWithOptions:^NSDictionary* {
            return @{@"localModelsFixture":[NSData dataWithBytes:&localModels length:sizeof(localModels)], @"config": @"/tmp/ascolto-settings-preview/config.json", @"output": @"~/Documents/Ascolto", @"automatic": @YES, @"saveAudio": @YES, @"cloudRecap": @NO, @"tts": @NO, @"busy": @NO,
                     @"microphonePermission": @(microphonePermission), @"audioCapturePermission": @(audioPermission),
                     @"accessibilityPermission": @(ASCOLTO_PERMISSION_GRANTED), @"calendarPermission": @(ASCOLTO_PERMISSION_DENIED),
                     @"languageMenu": menu(@"Language"), @"speakersMenu": menu(@"Speakers"), @"micMenu": menu(@"Microphone"), @"sysMenu": menu(@"Call audio")};
        } target:target];
        NSCAssert([[controller valueForKey:@"category"] isEqual:@"Call"], @"The shared window opens on Call, not on Home");
        NSDictionary *profile = @{@"connected": @YES, @"model": @"fixture-model", @"models": @[@{@"id": @"fixture-model", @"name": @"Available model from provider"}], @"transcription_models":@[@{@"id":@"fixture-stt",@"name":@"Dedicated STT model from OpenRouter"}]};
        NSMutableDictionary *openai = [profile mutableCopy]; openai[@"account_label"] = @"person@example.com · abc123"; openai[@"account_id"] = @"fixture-account";
        NSDictionary *fixture = @{@"automatic_recaps": @NO, @"selected_provider": @"openrouter", @"language": @"Italian", @"runtime_ready": @YES,
            @"transcription": @{@"model":@"fixture-stt",@"enabled":@NO,@"cloud_audio_opt_in":@YES},
            @"profiles": @{@"opencode-zen": profile, @"opencode-go": profile, @"openrouter": profile, @"openai": openai},
            @"accounts": @[@{@"id": @"fixture-account", @"label": @"person@example.com · abc123"}]};
        [controller setValue:fixture forKey:@"settings"];
        [controller.window orderFront:nil];
        for (NSString *appearanceName in @[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]) {
            controller.window.appearance = [NSAppearance appearanceNamed:appearanceName];
            NSString *theme = [appearanceName isEqual:NSAppearanceNameAqua] ? @"light" : @"dark";
            for (NSString *category in @[@"General", @"AI providers", @"Transcription", @"Live translation", @"Recording", @"Storage"]) {
                NSArray *providers = [category isEqual:@"AI providers"] ? @[@"opencode-zen", @"opencode-go", @"openrouter", @"openai"] : @[@"opencode-zen"];
                for (NSString *provider in providers) {
                    [controller setValue:category forKey:@"category"]; [controller setValue:provider forKey:@"provider"];
                    [controller.window.appearance performAsCurrentDrawingAppearance:^{
                        [controller buildPage];
                        [controller.window.contentView layoutSubtreeIfNeeded];
                        [controller.window displayIfNeeded];
                        NSData *png = windowPNG(controller);
                        NSString *name = [NSString stringWithFormat:@"settings-%@-%@-%@.png", theme, [category stringByReplacingOccurrencesOfString:@" " withString:@"-"], provider];
                        NSCAssert([png writeToFile:[directory stringByAppendingPathComponent:name] atomically:YES], @"Native preview must render");
                        if ([provider isEqual:@"openai"]) {
                            verifySignInButton(controller, directory, theme);
                            NSMutableDictionary *disconnected = [fixture mutableCopy];
                            disconnected[@"accounts"] = @[];
                            disconnected[@"profiles"] = @{@"openai": @{@"connected": @NO}};
                            [controller setValue:disconnected forKey:@"settings"];
                            [controller buildPage];
                            verifySignInButton(controller, directory, [theme stringByAppendingString:@"-disconnected"]);
                            [controller setValue:fixture forKey:@"settings"];
                        }
                        if ([category isEqual:@"General"]) {
                            NSButton *mic = [controller valueForKey:@"microphonePermissionButton"];
                            NSButton *audio = [controller valueForKey:@"audioPermissionButton"];
                            NSButton *ax = [controller valueForKey:@"accessibilityPermissionButton"];
                            NSButton *calendar = [controller valueForKey:@"calendarPermissionButton"];
                            NSCAssert([mic.title isEqual:@"Granted"] && !mic.enabled, @"Granted microphone must be shown as allowed");
                            NSCAssert([audio.title isEqual:@"Allow…"] && audio.enabled, @"Undetermined call audio must stay actionable");
                            NSCAssert([ax.title isEqual:@"Granted"] && !ax.enabled, @"Granted accessibility must be shown as allowed");
                            NSCAssert([calendar.title isEqual:@"Open Settings…"] && calendar.enabled, @"Denied calendar must link to settings");
                            NSCAssert(mic.action == NSSelectorFromString(@"onMicrophonePrivacy:") &&
                                      audio.action == NSSelectorFromString(@"onRequestSysAudioPermission:") &&
                                      ax.action == NSSelectorFromString(@"onRequestAccessibility:") &&
                                      calendar.action == NSSelectorFromString(@"onRequestCalendar:"),
                                      @"Permission buttons must keep their native request actions");
                        }
                    }];
                }
            }
        }
        [controller setValue:@"Transcription" forKey:@"category"];
        [controller.window setContentSize:NSMakeSize(1080,820)];
        for(NSString *theme in @[@"light",@"dark"]){
            controller.window.appearance=[NSAppearance appearanceNamed:[theme isEqual:@"light"]?NSAppearanceNameAqua:NSAppearanceNameDarkAqua];
            for(NSString *state in @[@"initial",@"downloading",@"ready-retry",@"recording",@"unsupported",@"cloud",@"nemotron-ready",@"nemotron-downloading",@"bf16-ready",@"bf16-preparing",@"bf16-error",@"q8-ready",@"q8-downloading"]){
                [controller setValue:@([state isEqual:@"cloud"]?1:0) forKey:@"transcriptionTab"];
                snprintf(localModels.selected,40,"%s",[state isEqual:@"ready-retry"]?"whisper-turbo-q5":"whistle");
                localModels.models[0].selected=![state isEqual:@"ready-retry"];localModels.models[1].selected=[state isEqual:@"ready-retry"];
                localModels.models[1].state=[state isEqual:@"downloading"]?ASCOLTO_MODEL_DOWNLOADING:ASCOLTO_MODEL_READY;
                localModels.models[1].transferred=210000000;
                localModels.models[2].state=ASCOLTO_MODEL_READY;
                localModels.models[3].state=ASCOLTO_MODEL_ERROR;
                [controller setValue:@0 forKey:@"nemotronBits"];
                localModels.models[4].selected=NO; localModels.models[4].state=ASCOLTO_MODEL_MISSING;
                localModels.models[4].selected=NO;
                localModels.models[4].state=ASCOLTO_MODEL_MISSING;
                localModels.models[5].selected=NO;
                localModels.models[5].state=ASCOLTO_MODEL_MISSING;
                localModels.models[5].message[0]=0;
                snprintf(localModels.models[3].message,256,"Download interrupted. Check connection and retry.");
                if([state isEqual:@"unsupported"]){localModels.models[3].state=ASCOLTO_MODEL_UNSUPPORTED;snprintf(localModels.models[3].message,256,"Native runtime is unavailable in this build. Install a build with local model support.");}
                if([state isEqual:@"initial"]){for(int i=1;i<ASCOLTO_LOCAL_MODEL_COUNT;i++){localModels.models[i].state=ASCOLTO_MODEL_MISSING;localModels.models[i].message[0]=0;}}
                if([state hasPrefix:@"nemotron-"]){
                    localModels.models[4].state=[state isEqual:@"nemotron-ready"]?ASCOLTO_MODEL_READY:ASCOLTO_MODEL_DOWNLOADING;
                    localModels.models[4].transferred=9000000000ULL;
                    if([state isEqual:@"nemotron-ready"]){snprintf(localModels.selected,40,"nemotron-3.5-q8");localModels.models[0].selected=NO;localModels.models[1].selected=NO;localModels.models[4].selected=YES;}
                }
                if([state hasPrefix:@"bf16-"]){
                    [controller setValue:@16 forKey:@"nemotronBits"];
                    localModels.models[5].state=[state isEqual:@"bf16-ready"]?ASCOLTO_MODEL_READY:[state isEqual:@"bf16-preparing"]?ASCOLTO_MODEL_VERIFYING:ASCOLTO_MODEL_ERROR;
                    snprintf(localModels.models[5].message,256,"%s",[state isEqual:@"bf16-preparing"]?"Preparing native model files…":[state isEqual:@"bf16-error"]?"Not enough free disk space for this package. Free space and retry.":"Downloaded · verified");
                    if([state isEqual:@"bf16-ready"]){snprintf(localModels.selected,40,"nemotron-3.5-bf16-ssd");localModels.models[0].selected=NO;localModels.models[1].selected=NO;localModels.models[5].selected=YES;}
                }
                if([state hasPrefix:@"q8-"]){
                    [controller setValue:@8 forKey:@"nemotronBits"];
                    localModels.models[4].state=[state isEqual:@"q8-ready"]?ASCOLTO_MODEL_READY:ASCOLTO_MODEL_DOWNLOADING;
                    localModels.models[4].transferred=9000000000ULL;
                }
                snprintf(localModels.active,40,"%s",[state isEqual:@"recording"]?"whisper-turbo-q5":"");localModels.models[1].active=[state isEqual:@"recording"];localModels.revision++;
                [controller.window.appearance performAsCurrentDrawingAppearance:^{[controller buildPage];if([state hasPrefix:@"nemotron-"]||[state hasPrefix:@"bf16-"]||[state hasPrefix:@"q8-"]){NSView *rows=[controller valueForKey:@"localRows"];[rows scrollRectToVisible:NSMakeRect(0,0,rows.bounds.size.width,88)];} [controller.window displayIfNeeded];NSString *name=[NSString stringWithFormat:@"local-models-%@-%@.png",theme,state];NSCAssert([windowPNG(controller) writeToFile:[directory stringByAppendingPathComponent:name] atomically:YES],@"Local model preview must render");}];
            }
        }
        [controller setValue:@0 forKey:@"transcriptionTab"];
        [controller setValue:@8 forKey:@"nemotronBits"]; [controller buildPage];
        for(NSNumber* bits in @[@8,@16,@8]) {
            NSView* rows=[controller valueForKey:@"localRows"];
            NSSegmentedControl* precision=nil; int headings=0;
            for(NSView* child in rows.subviews) {
                if([child.identifier isEqual:@"nemotronPrecision"]) precision=(NSSegmentedControl*)child;
                if([child isKindOfClass:NSTextField.class] && [[(NSTextField*)child stringValue] isEqual:@"Nemotron 3.5 Transcribe"]) headings++;
            }
            NSCAssert(headings==1 && precision.segmentCount==2,@"One Nemotron card with two precisions");
            precision.selectedSegment=bits.intValue==8?0:1;
            [NSApp sendAction:precision.action to:precision.target from:precision];
            NSString* suffix=[@":" stringByAppendingString:@(ascolto_nemotron_id(bits.intValue))];
            BOOL matchingAction=NO;
            for(NSView* child in rows.subviews) if([child isKindOfClass:NSButton.class] && [child.identifier hasSuffix:suffix]) matchingAction=YES;
            NSCAssert(matchingAction,@"Actions follow the displayed precision");
            NSCAssert(!strcmp(localModels.selected,"whistle"),@"Browsing precision does not activate a model");
        }
        /* Two-destination shell: Call opens by default and only Call plus
           Settings sit at the top level; settings pages are indented below. */
        for (NSString *theme in @[@"light", @"dark"]) {
            controller.window.appearance = [NSAppearance appearanceNamed:[theme isEqual:@"light"] ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua];
            [controller setValue:@"Call" forKey:@"category"];
            [controller.window.appearance performAsCurrentDrawingAppearance:^{
                [controller buildPage];
                [controller.window.contentView layoutSubtreeIfNeeded];
                [controller.window displayIfNeeded];
                NSCAssert(controller.window.contentView.bounds.size.width > 800, @"Shell section keeps the shared window");
                NSData *png = windowPNG(controller);
                NSString *name = [NSString stringWithFormat:@"settings-%@-call.png", theme];
                NSCAssert([png writeToFile:[directory stringByAppendingPathComponent:name] atomically:YES], @"Call preview must render");
            }];
        }
        NSArray *navigation = [controller valueForKey:@"navigationButtons"];
        NSArray *identifiers = [navigation valueForKey:@"identifier"];
        NSCAssert(navigation.count == 8, @"Sidebar holds Call, Settings and the six settings pages");
        NSCAssert(![identifiers containsObject:@"Home"], @"There is no Home destination");
        NSCAssert([identifiers containsObject:@"Call"] && [identifiers containsObject:@"Settings"], @"Call and Settings are the top level");
        NSCAssert([[controller valueForKey:@"category"] isEqual:@"Call"], @"The window opens on Call");
        NSStackView *pageNavigation = [controller valueForKey:@"pageNavigation"];
        NSView *sidebar = [controller valueForKey:@"sidebar"];
        [sidebar layoutSubtreeIfNeeded];
        NSButton *callButton = navigation.firstObject;
        NSTextField *subtitleLabel = nil;
        for (NSView *view in sidebar.subviews)
            if ([view isKindOfClass:NSTextField.class] && [[(NSTextField *)view stringValue] isEqual:@"on this Mac"]) subtitleLabel = (NSTextField *)view;
        NSCAssert(subtitleLabel != nil, @"Sidebar keeps the Mac subtitle");
        NSRect callFrame = [callButton convertRect:callButton.bounds toView:sidebar];
        NSRect subtitleFrame = [subtitleLabel convertRect:subtitleLabel.bounds toView:sidebar];
        NSCAssert(!NSIntersectsRect(callFrame, subtitleFrame), @"Navigation must not overlap the brand block");
        NSCAssert(NSWidth(sidebar.bounds) > 219 && NSWidth(sidebar.bounds) < 221, @"Sidebar keeps the redesigned width");
        NSCAssert(callFrame.size.height >= 30, @"Navigation rows keep a native target");
        NSCAssert(pageNavigation.hidden, @"Settings pages stay hidden while Call is open");

        /* Required permissions: the banner and the Settings badge appear only
           while one is missing, and the badge counts required ones. */
        id calls = [controller valueForKey:@"calls"];
        NSView *banner = [calls valueForKey:@"banner"];
        NSView *settingsBadge = [controller valueForKey:@"settingsBadge"];
        NSTextField *settingsBadgeCount = [controller valueForKey:@"settingsBadgeCount"];
        NSCAssert(!banner.hidden, @"A missing required permission shows the setup banner");
        NSCAssert(!settingsBadge.hidden && settingsBadgeCount.integerValue == 1, @"The Settings badge counts one missing permission");
        NSCAssert(containsLabel(banner, @"System audio is missing"), @"The banner names the missing permission");
        microphonePermission = ASCOLTO_PERMISSION_GRANTED;
        audioPermission = ASCOLTO_PERMISSION_GRANTED;
        [controller refreshNativeValues];
        [calls performSelector:@selector(refreshSetup)];
        NSCAssert(banner.hidden && settingsBadge.hidden, @"Banner and badge disappear once required permissions are granted");
        microphonePermission = ASCOLTO_PERMISSION_NOT_DETERMINED;
        audioPermission = ASCOLTO_PERMISSION_NOT_DETERMINED;
        [controller refreshNativeValues];
        [calls performSelector:@selector(refreshSetup)];
        NSCAssert(!banner.hidden && !settingsBadge.hidden && settingsBadgeCount.integerValue == 2, @"The badge counts both missing required permissions");
        microphonePermission = ASCOLTO_PERMISSION_GRANTED;
        audioPermission = ASCOLTO_PERMISSION_NOT_DETERMINED;
        [controller refreshNativeValues];
        [calls performSelector:@selector(refreshSetup)];

        [controller setValue:@"General" forKey:@"category"];
        [controller buildPage];
        NSCAssert(!pageNavigation.hidden, @"Settings pages are indented under Settings while one is open");
        NSCAssert([[[controller valueForKey:@"brandLabel"] stringValue] isEqual:@"Ascolto"], @"The sidebar brand stays the same in Settings");
        NSCAssert([subtitleLabel.stringValue isEqual:@"on this Mac"], @"The sidebar subtitle stays the same in Settings");

        setenv("ASCOLTO_UI_LANGUAGE", "it", 1);
        [controller setValue:@"Call" forKey:@"category"];
        [controller buildPage];
        [controller.window display];
        NSTextField *search = [(id)calls valueForKey:@"search"];
        NSString *placeholder = search.placeholderAttributedString.string ?: search.placeholderString;
        NSCAssert([placeholder isEqual:@"Cerca nelle call"], @"Italian copy follows the selected interface language");
        setenv("ASCOLTO_UI_LANGUAGE", "en", 1);
        [controller buildPage];
        placeholder = search.placeholderAttributedString.string ?: search.placeholderString;
        NSCAssert([placeholder isEqual:@"Search calls"], @"English copy follows the selected interface language");
        [controller.window orderOut:nil];
        puts("Native AppKit Settings preview: PASS (all categories, provider profiles, Call shell, banner/badge, IT/EN, light/dark; no credentials or network)");
    }
    return 0;
}
