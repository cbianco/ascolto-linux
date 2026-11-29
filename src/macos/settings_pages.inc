/* Settings boards 1-4 of the redesign. Included by settings.m.
 * Cards use a top-left origin; every builder returns the card's next free y. */

static const CGFloat PageMargin = 30, PageWidth = 740, ColumnGap = 16;
static const CGFloat MainWidth = 468, SideWidth = 256, CardPad = 20;

@interface AscoltoSettingsCard : NSView
@end
@implementation AscoltoSettingsCard
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSBezierPath* path = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0.5, 0.5) xRadius:14 yRadius:14];
    [AscoltoTheme.card setFill]; [path fill];
    [AscoltoTheme.rule setStroke]; [path stroke];
}
@end

@interface AscoltoSettingsRoot : NSView
@end
@implementation AscoltoSettingsRoot
- (BOOL)isFlipped { return YES; }
@end

@implementation AscoltoSettingsWindow (Pages)

- (NSView*)beginPage:(NSString*)title {
    NSView* root = [[AscoltoSettingsRoot alloc] initWithFrame:NSMakeRect(0, 0, _page.bounds.size.width, _page.bounds.size.height)];
    [_page addSubview:root];
    [self text:ASTR(title) in:root x:PageMargin y:34 width:PageWidth size:24 weight:NSFontWeightSemibold color:AscoltoTheme.ink];
    NSView* rule = [AscoltoTheme ruleView];
    rule.frame = NSMakeRect(PageMargin, 80, PageWidth, 1);
    [root addSubview:rule];
    return root;
}

/* Breadcrumbs exist only on the two Advanced subpages. The header keeps the
   first-level title band so these pages line up with the rest of Settings. */
- (void)advancedHeader:(NSString*)title {
    NSView* header = [[AscoltoSettingsRoot alloc] initWithFrame:NSMakeRect(0, _page.bounds.size.height - AscoltoAdvancedHeaderHeight,
        _page.bounds.size.width, AscoltoAdvancedHeaderHeight)];
    _advancedHeader = header;
    [_page addSubview:header];
    NSString* parent = ASTR(@"Advanced");
    NSString* current = ASTR(title);
    NSString* trail = [NSString stringWithFormat:@"%@ › %@", parent, current];
    NSMutableAttributedString* crumb = [[NSMutableAttributedString alloc] initWithString:trail attributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: AscoltoTheme.muted}];
    [crumb addAttribute:NSForegroundColorAttributeName value:AscoltoTheme.ink
        range:NSMakeRange(parent.length + 3, current.length)];
    NSTextField* crumbLabel = [NSTextField labelWithString:trail];
    crumbLabel.attributedStringValue = crumb;
    crumbLabel.accessibilityLabel = trail;
    crumbLabel.frame = NSMakeRect(PageMargin, 16, PageWidth, 16);
    [header addSubview:crumbLabel];
    [self text:current in:header x:PageMargin y:38 width:PageWidth size:24 weight:NSFontWeightSemibold color:AscoltoTheme.ink];
    NSView* rule = [AscoltoTheme ruleView];
    rule.frame = NSMakeRect(PageMargin, 78, PageWidth, 1);
    [header addSubview:rule];
}

- (NSView*)beginSubpage:(NSString*)title {
    NSView* root = [[AscoltoSettingsRoot alloc] initWithFrame:_page.bounds];
    [_page addSubview:root];
    [self advancedHeader:title];
    return root;
}

- (void)endPage:(NSView*)root bottom:(CGFloat)bottom {
    _contentHeight = bottom + PageMargin;
    [self layoutSharedWindow];
    root.frame = _page.bounds;
}

- (NSView*)card:(NSView*)root x:(CGFloat)x y:(CGFloat)y width:(CGFloat)width {
    NSView* card = [[AscoltoSettingsCard alloc] initWithFrame:NSMakeRect(x, y, width, 0)];
    [root addSubview:card];
    return card;
}

- (CGFloat)closeCard:(NSView*)card at:(CGFloat)y {
    NSRect frame = card.frame;
    frame.size.height = y + CardPad - 8;
    card.frame = frame;
    return NSMaxY(frame);
}

- (NSTextField*)text:(NSString*)text in:(NSView*)view x:(CGFloat)x y:(CGFloat)y width:(CGFloat)width size:(CGFloat)size weight:(NSFontWeight)weight color:(NSColor*)color {
    NSTextField* label = [NSTextField wrappingLabelWithString:text ?: @""];
    label.font = [NSFont systemFontOfSize:size weight:weight];
    label.textColor = color;
    label.selectable = NO;
    CGFloat height = ceil([label.cell cellSizeForBounds:NSMakeRect(0, 0, width, 10000)].height);
    label.frame = NSMakeRect(x, y, width, height);
    [view addSubview:label];
    return label;
}

- (CGFloat)title:(NSString*)title in:(NSView*)card y:(CGFloat)y {
    return NSMaxY([self text:title in:card x:CardPad y:y width:card.frame.size.width - 2 * CardPad size:15 weight:NSFontWeightSemibold color:AscoltoTheme.ink].frame) + 6;
}

- (CGFloat)note:(NSString*)note in:(NSView*)card y:(CGFloat)y {
    return NSMaxY([self text:note in:card x:CardPad y:y width:card.frame.size.width - 2 * CardPad size:11.5 weight:NSFontWeightRegular color:AscoltoTheme.muted].frame) + 10;
}

- (AscoltoButton*)pageButton:(NSString*)title style:(AscoltoButtonStyle)style target:(id)target action:(SEL)action in:(NSView*)view frame:(NSRect)frame {
    AscoltoButton* button = [AscoltoButton title:title style:style target:target action:action];
    button.frame = frame;
    [view addSubview:button];
    return button;
}

/* Label on the left, native switch on the right. */
- (NSButton*)switchRow:(NSString*)title in:(NSView*)card y:(CGFloat*)y target:(id)target action:(SEL)action on:(BOOL)on {
    CGFloat width = card.frame.size.width - 2 * CardPad;
    NSTextField* label = [self text:title in:card x:CardPad y:*y + 3 width:width - 54 size:13 weight:NSFontWeightRegular color:AscoltoTheme.ink];
    NSSwitch* control = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    control.target = target; control.action = action;
    control.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    control.accessibilityLabel = title;
    [control sizeToFit];
    control.frame = NSMakeRect(card.frame.size.width - CardPad - control.frame.size.width, *y, control.frame.size.width, control.frame.size.height);
    [card addSubview:control];
    *y = MAX(NSMaxY(label.frame), NSMaxY(control.frame)) + 12;
    return (NSButton*)control;
}

- (NSPopUpButton*)devicePopup:(NSString*)title key:(NSString*)key in:(NSView*)card y:(CGFloat*)y {
    CGFloat width = card.frame.size.width - 2 * CardPad;
    *y = [self note:title in:card y:*y] - 6;
    NSPopUpButton* popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(CardPad, *y, width, 28) pullsDown:NO];
    popup.menu = [_options()[key] copy];
    popup.menu.delegate = self;
    popup.identifier = key;
    popup.accessibilityLabel = title;
    for (NSMenuItem* item in popup.itemArray) if (item.state == NSControlStateValueOn) [popup selectItem:item];
    [_nativePopups addObject:popup];
    [card addSubview:popup];
    *y += 40;
    return popup;
}

- (CGFloat)generalRow:(NSString*)title note:(NSString*)note detail:(NSTextField**)detail control:(NSView*)control in:(NSView*)card y:(CGFloat)y {
    CGFloat width = card.frame.size.width - 2 * CardPad;
    CGFloat controlWidth = NSWidth(control.frame);
    NSTextField* heading = [self text:title in:card x:CardPad y:y + 18 width:width - controlWidth - 28 size:15 weight:NSFontWeightSemibold color:AscoltoTheme.ink];
    NSTextField* sub = [self text:note in:card x:CardPad y:NSMaxY(heading.frame) + 3 width:width - controlWidth - 28 size:12 weight:NSFontWeightRegular color:AscoltoTheme.muted];
    if (detail) *detail = sub;
    control.frame = NSMakeRect(card.frame.size.width - CardPad - controlWidth, y + (78 - NSHeight(control.frame)) / 2, controlWidth, NSHeight(control.frame));
    [card addSubview:control];
    return y + 78;
}

- (void)rowRuleIn:(NSView*)card y:(CGFloat)y {
    NSView* rule = [AscoltoTheme ruleView];
    rule.frame = NSMakeRect(CardPad, y, card.frame.size.width - 2 * CardPad, 1);
    [card addSubview:rule];
}

- (void)buildGeneral {
    NSDictionary* values = _options();
    NSView* root = [self beginPage:@"General"];
    NSView* card = [self card:root x:PageMargin y:100 width:PageWidth];
    CGFloat y = 8;

    NSPopUpButton* language = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 178, 28) pullsDown:NO];
    NSArray* languages = @[@[@"system", @"Follow system"], @[@"it", @"Italian"], @[@"en", @"English"]];
    NSString* preference = AscoltoUILanguagePreference();
    for (NSArray* entry in languages) {
        [language addItemWithTitle:ASTR(entry[1])];
        language.lastItem.representedObject = entry[0];
        if ([entry[0] isEqual:preference]) [language selectItem:language.lastItem];
    }
    language.identifier = @"interfaceLanguage";
    language.target = self;
    language.action = @selector(selectInterfaceLanguagePreference:);
    language.accessibilityLabel = ASTR(@"Language of the interface");
    y = [self generalRow:ASTR(@"Language of the interface") note:ASTR(@"Italian and English") detail:NULL control:language in:card y:y];
    [self rowRuleIn:card y:y];

    NSString* display = display_path(values[@"output"]);
    AscoltoButton* change = [AscoltoButton title:ASTR(@"Change") style:AscoltoButtonStylePlain target:_actionTarget action:@selector(onChangeOutputFolder:)];
    change.frame = NSMakeRect(0, 0, 98, 32);
    change.identifier = @"changeCallFolder";
    change.accessibilityLabel = ASTR(@"Change");
    NSTextField* folderPath = nil;
    y = [self generalRow:ASTR(@"Call folder") note:display detail:&folderPath control:change in:card y:y];
    _archiveLocation = folderPath;
    [self rowRuleIn:card y:y];

    NSSwitch* monitoring = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    monitoring.state = [values[@"automatic"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    monitoring.target = _actionTarget;
    monitoring.action = @selector(onToggleAutoTrigger:);
    monitoring.identifier = @"automaticMonitoring";
    monitoring.accessibilityLabel = ASTR(@"Automatic monitoring");
    [monitoring sizeToFit];
    _monitoring = monitoring;
    y = [self generalRow:ASTR(@"Automatic monitoring") note:ASTR(@"Starts recording when it detects a call") detail:NULL control:monitoring in:card y:y];
    [self rowRuleIn:card y:y];

    AscoltoButton* introduction = [AscoltoButton title:ASTR(@"Show") style:AscoltoButtonStylePlain target:_actionTarget action:@selector(onShowOnboarding:)];
    introduction.frame = NSMakeRect(0, 0, 98, 32);
    introduction.identifier = @"showIntroduction";
    introduction.accessibilityLabel = ASTR(@"Review the initial steps");
    y = [self generalRow:ASTR(@"Introduction") note:ASTR(@"Review the initial steps") detail:NULL control:introduction in:card y:y];
    [self endPage:root bottom:[self closeCard:card at:y + 12]];
}

- (void)permissionRow:(NSString*)name key:(NSString*)key body:(NSString*)body required:(BOOL)required selector:(SEL)selector symbol:(NSString*)symbol in:(NSView*)card y:(CGFloat*)y separator:(BOOL)separator {
    CGFloat cardWidth = card.frame.size.width;
    AscoltoFillView* tile = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(CardPad, *y + 20, 40, 40)];
    tile.fillColor = AscoltoTheme.subtle;
    tile.cornerRadius = 10;
    tile.topLeftOrigin = YES;
    NSImageView* glyph = [[NSImageView alloc] initWithFrame:NSMakeRect(11, 11, 18, 18)];
    glyph.image = [AscoltoTheme symbolNamed:symbol pointSize:16 weight:NSFontWeightMedium];
    glyph.contentTintColor = AscoltoTheme.muted;
    [tile addSubview:glyph];
    [card addSubview:tile];

    CGFloat statusX = cardWidth - CardPad - 98 - 24 - 90;
    NSFont* nameFont = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    NSTextField* title = [self text:name in:card x:76 y:*y + 18 width:statusX - 96 size:15 weight:NSFontWeightSemibold color:AscoltoTheme.ink];
    title.maximumNumberOfLines = 1;
    NSSize nameSize = [name sizeWithAttributes:@{NSFontAttributeName: nameFont}];

    NSString* need = required ? ASTR(@"Necessary") : ASTR(@"Optional");
    NSTextField* needLabel = [NSTextField labelWithString:need];
    needLabel.font = [NSFont systemFontOfSize:10.5 weight:NSFontWeightSemibold];
    needLabel.textColor = AscoltoTheme.muted;
    [needLabel sizeToFit];
    AscoltoFillView* pill = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(76 + ceil(nameSize.width) + 8, *y + 19, NSWidth(needLabel.frame) + 16, 20)];
    pill.fillColor = AscoltoTheme.subtle;
    pill.cornerRadius = 7;
    pill.topLeftOrigin = YES;
    pill.accessibilityRole = NSAccessibilityStaticTextRole;
    pill.accessibilityLabel = need;
    needLabel.frame = NSMakeRect(8, 4, NSWidth(needLabel.frame), NSHeight(needLabel.frame));
    needLabel.backgroundColor = NSColor.clearColor;
    needLabel.drawsBackground = NO;
    [pill addSubview:needLabel];
    [card addSubview:pill];

    [self text:body in:card x:76 y:NSMaxY(title.frame) + 3 width:statusX - 96 size:12 weight:NSFontWeightRegular color:AscoltoTheme.muted];

    NSTextField* statusLabel = [NSTextField labelWithString:@""];
    statusLabel.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
    statusLabel.identifier = [@"permissionStatus:" stringByAppendingString:key];
    NSImageView* statusIcon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    statusIcon.identifier = [@"permissionStatusIcon:" stringByAppendingString:key];
    [statusIcon.widthAnchor constraintEqualToConstant:16].active = YES;
    [statusIcon.heightAnchor constraintEqualToConstant:16].active = YES;
    NSStackView* status = [NSStackView stackViewWithViews:@[statusIcon, statusLabel]];
    status.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    status.alignment = NSLayoutAttributeCenterY;
    status.spacing = 6;
    status.translatesAutoresizingMaskIntoConstraints = YES;
    status.frame = NSMakeRect(statusX, *y + 29, 90, 20);
    status.accessibilityRole = NSAccessibilityStaticTextRole;
    [card addSubview:status];

    AscoltoButton* button = [self pageButton:ASTR(@"Allow") style:required ? AscoltoButtonStylePrimary : AscoltoButtonStylePlain target:_actionTarget action:selector in:card
        frame:NSMakeRect(cardWidth - CardPad - 98, *y + 24, 98, 32)];
    button.identifier = [@"permissionAction:" stringByAppendingString:key];
    button.accessibilityLabel = [NSString stringWithFormat:@"%@: %@", ASTR(@"Allow"), name];

    [_permissionRows addObject:@{@"key": key, @"required": @(required), @"status": statusLabel, @"icon": statusIcon, @"button": button}];
    if ([key isEqual:@"microphonePermission"]) _microphonePermissionButton = button;
    else if ([key isEqual:@"audioCapturePermission"]) _audioPermissionButton = button;
    else if ([key isEqual:@"accessibilityPermission"]) _accessibilityPermissionButton = button;
    else if ([key isEqual:@"calendarPermission"]) _calendarPermissionButton = button;
    if (separator) [self rowRuleIn:card y:*y + 80];
    *y += 80;
}

- (void)buildPermissions {
    NSView* root = [self beginPage:@"Permissions"];
    NSView* card = [self card:root x:PageMargin y:100 width:PageWidth];
    NSArray* definitions = @[
        @[@{@"key": @"microphonePermission", @"name": @"Microphone", @"body": @"Transcribes your voice during the call.", @"required": @YES, @"action": @"onMicrophonePrivacy:", @"symbol": @"mic.fill"},
          @{@"key": @"audioCapturePermission", @"name": @"System audio", @"body": @"Hears the other participants and tells them apart from you.", @"required": @YES, @"action": @"onRequestSysAudioPermission:", @"symbol": @"speaker.wave.2.fill"}],
        @[@{@"key": @"accessibilityPermission", @"name": @"Accessibility", @"body": @"Reads the call window title to name it.", @"required": @NO, @"action": @"onRequestAccessibility:", @"symbol": @"figure.stand"},
          @{@"key": @"calendarPermission", @"name": @"Calendar", @"body": @"Adds title and participants from your calendar to the transcript.", @"required": @NO, @"action": @"onRequestCalendar:", @"symbol": @"calendar"}]
    ];
    CGFloat y = 8;
    NSUInteger index = 0;
    for (NSArray* group in definitions) {
        for (NSDictionary* definition in group) {
            [self permissionRow:ASTR(definition[@"name"]) key:definition[@"key"] body:ASTR(definition[@"body"])
                required:[definition[@"required"] boolValue] selector:NSSelectorFromString(definition[@"action"]) symbol:definition[@"symbol"]
                in:card y:&y separator:index < 3];
            index++;
        }
    }
    [self endPage:root bottom:[self closeCard:card at:y + 12]];
}

- (void)buildLiveTranslation {
    NSView* root = [self beginPage:@"Live translation"];
    CGFloat side = PageMargin + MainWidth + ColumnGap, top = 100;

    NSView* engine = [self card:root x:PageMargin y:top width:MainWidth];
    CGFloat y = [self title:ASTR(@"Engine") in:engine y:CardPad];
    y = NSMaxY([self text:@"Apple Translation" in:engine x:CardPad y:y width:MainWidth - 2 * CardPad size:18 weight:NSFontWeightMedium color:AscoltoTheme.ink].frame) + 4;
    y = [self note:ASTR(@"On device · macOS 26 · no text to the cloud") in:engine y:y];
    y = [self note:ASTR(@"Target language") in:engine y:y + 6] - 6;
    y = NSMaxY([self text:ASTR(@"Italian") in:engine x:CardPad y:y width:MainWidth - 2 * CardPad size:14 weight:NSFontWeightRegular color:AscoltoTheme.ink].frame) + 8;
    CGFloat left = [self closeCard:engine at:y] + ColumnGap;

    NSView* sources = [self card:root x:PageMargin y:left width:MainWidth];
    y = [self title:ASTR(@"Source languages") in:sources y:CardPad];
    y = [self note:ASTR(@"Auto-detect picks the language of each turn. Language packs are managed by macOS.") in:sources y:y];
    y = [self note:ASTR(@"Missing languages do not block the original. No downloads during the call.") in:sources y:y];
    left = [self closeCard:sources at:y] + ColumnGap;
    NSTextField* privacy = [self text:ASTR(@"Only sentence text is translated. Audio never leaves the Mac.") in:root x:PageMargin y:left width:MainWidth size:11.5 weight:NSFontWeightRegular color:[AscoltoTheme toneInk:AscoltoToneSuccess]];

    NSView* toggle = [self card:root x:side y:top width:SideWidth];
    y = CardPad;
    [self switchRow:ASTR(@"Live translation") in:toggle y:&y target:_actionTarget action:@selector(onToggleLiveTranslation:) on:[_options()[@"liveEnabled"] boolValue]];
    CGFloat right = [self closeCard:toggle at:y] + ColumnGap;

    NSView* panel = [self card:root x:side y:right width:SideWidth];
    y = [self title:ASTR(@"Live panel") in:panel y:CardPad];
    y = [self note:ASTR(@"Text size") in:panel y:y] - 4;
    NSSegmentedControl* size = [NSSegmentedControl segmentedControlWithLabels:@[ASTR(@"Small"), ASTR(@"Medium"), ASTR(@"Large")] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(selectPanelTextSize:)];
    size.frame = NSMakeRect(CardPad, y, SideWidth - 2 * CardPad, 28);
    size.segmentDistribution = NSSegmentDistributionFillEqually;
    size.selectedSegment = MAX(0, MIN(2, (NSInteger)[NSUserDefaults.standardUserDefaults integerForKey:@"livePanelTextSize"]));
    [panel addSubview:size];
    y += 42;
    [self switchRow:ASTR(@"Hide while sharing") in:panel y:&y target:self action:@selector(togglePanelDefaults:) on:[NSUserDefaults.standardUserDefaults boolForKey:@"livePanelHideOnShare"]].identifier = @"livePanelHideOnShare";
    [self switchRow:ASTR(@"Stay open after stop") in:panel y:&y target:self action:@selector(togglePanelDefaults:) on:[NSUserDefaults.standardUserDefaults boolForKey:@"livePanelStayOpen"]].identifier = @"livePanelStayOpen";
    [self text:ASTR(@"Shortcut") in:panel x:CardPad y:y width:150 size:13 weight:NSFontWeightRegular color:AscoltoTheme.ink];
    [self text:@"⌥⌘L" in:panel x:SideWidth - CardPad - 44 y:y width:44 size:13 weight:NSFontWeightRegular color:AscoltoTheme.muted];
    y = [self note:ASTR(@"The panel does not steal focus from the call.") in:panel y:y + 28];
    right = [self closeCard:panel at:y];
    [self endPage:root bottom:MAX(NSMaxY(privacy.frame), right)];
}

- (void)buildRecording {
    NSDictionary* values = _options();
    NSView* root = [self beginPage:@"Recording"];
    CGFloat side = PageMargin + MainWidth + ColumnGap, top = 100;

    NSView* audio = [self card:root x:PageMargin y:top width:MainWidth];
    CGFloat y = [self title:ASTR(@"Call audio") in:audio y:CardPad];
    y = [self note:ASTR(@"Keeps a stereo copy of each call. The transcript stays even without audio.") in:audio y:y];
    _saveAudio = [self switchRow:ASTR(@"Keep call audio after transcription") in:audio y:&y target:_actionTarget action:@selector(onToggleSaveAudio:) on:[values[@"saveAudio"] boolValue]];
    y = [self note:ASTR(@"M4A · left is the microphone, right is the call · about 21 MB/hour.") in:audio y:y];
    y = [self note:ASTR(@"Temporary local audio uses about 461 MB/hour until transcription finishes. Failed or cancelled jobs retain audio for retry.") in:audio y:y];
    CGFloat left = [self closeCard:audio at:y] + ColumnGap;

    NSView* devices = [self card:root x:PageMargin y:left width:MainWidth];
    y = [self title:ASTR(@"Audio sources") in:devices y:CardPad];
    [self devicePopup:ASTR(@"Microphone") key:@"micMenu" in:devices y:&y];
    [self devicePopup:ASTR(@"Call audio") key:@"sysMenu" in:devices y:&y];
    y = [self note:ASTR(@"Changes apply to the next session.") in:devices y:y];
    left = [self closeCard:devices at:y] + ColumnGap;

    NSView* diagnostics = [self card:root x:side y:top width:SideWidth];
    y = [self title:ASTR(@"Diagnostics") in:diagnostics y:CardPad];
    y = [self note:ASTR(@"Transcription, recap and translation status. No audio or text in the log.") in:diagnostics y:y];
    [self pageButton:ASTR(@"Open Activity") style:AscoltoButtonStylePlain target:_actionTarget action:@selector(onActivity:) in:diagnostics frame:NSMakeRect(CardPad, y, 150, 30)];
    CGFloat right = [self closeCard:diagnostics at:y + 38];

    [self endPage:root bottom:MAX(left, right)];
}

/* Advanced: keywords plus two rare subpages. All rows configure; recovery
   actions stay in the Activity subpage and the call detail. */
- (NSButton*)advancedRow:(NSString*)title note:(NSString*)note status:(NSString*)status subpage:(NSString*)subpage in:(NSView*)card y:(CGFloat)y {
    CGFloat width = card.frame.size.width - 2 * CardPad;
    NSTextField* heading = [self text:title in:card x:CardPad y:y + 12 width:width - 150 size:15 weight:NSFontWeightSemibold color:AscoltoTheme.ink];
    [self text:note in:card x:CardPad y:NSMaxY(heading.frame) + 3 width:width - 150 size:12 weight:NSFontWeightRegular color:AscoltoTheme.muted];
    if (status.length) {
        NSTextField* label = [NSTextField labelWithString:status];
        label.font = [NSFont systemFontOfSize:12 weight:NSFontWeightRegular];
        label.textColor = AscoltoTheme.muted;
        [label sizeToFit];
        label.frame = NSMakeRect(card.frame.size.width - CardPad - 26 - NSWidth(label.frame), y + 24, NSWidth(label.frame), NSHeight(label.frame));
        [card addSubview:label];
    }
    NSImageView* chevron = [[NSImageView alloc] initWithFrame:NSMakeRect(card.frame.size.width - CardPad - 12, y + 25, 12, 14)];
    chevron.image = [AscoltoTheme symbolNamed:@"chevron.right" pointSize:12 weight:NSFontWeightSemibold];
    chevron.contentTintColor = AscoltoTheme.muted;
    chevron.accessibilityElement = NO;
    [card addSubview:chevron];
    /* The whole row opens the subpage; the transparent button carries the
       title for VoiceOver and for the tooltip. */
    NSButton* hit = [NSButton buttonWithTitle:@"" target:self action:@selector(openAdvancedPage:)];
    hit.identifier = subpage;
    hit.bordered = NO; hit.transparent = YES;
    hit.frame = NSMakeRect(0, y, card.frame.size.width, 64);
    hit.accessibilityLabel = title;
    hit.toolTip = title;
    [card addSubview:hit];
    return hit;
}

- (NSSwitch*)cloudSwitch:(SEL)action label:(NSString*)label on:(BOOL)on in:(NSView*)card {
    NSSwitch* control = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    control.target = self; control.action = action;
    control.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    control.accessibilityLabel = label;
    [control sizeToFit];
    [card addSubview:control];
    return control;
}

- (NSDictionary*)transcriptionPreferences {
    return [_settings[@"transcription"] isKindOfClass:NSDictionary.class] ? _settings[@"transcription"] : @{};
}

- (void)buildAdvanced {
    if ([_advancedPage isEqual:@"Cloud transcription"]) { [self buildCloudTranscription]; return; }
    if ([_advancedPage isEqual:@"Activity & diagnostics"]) { [self buildAdvancedActivity]; return; }

    NSView* root = [self beginPage:@"Advanced"];
    NSView* card = [self card:root x:PageMargin y:100 width:PageWidth];
    CGFloat width = PageWidth - 2 * CardPad;
    CGFloat y = 8;

    NSTextField* heading = [self text:ASTR(@"Keywords") in:card x:CardPad y:y + 12 width:width - 380 size:15 weight:NSFontWeightSemibold color:AscoltoTheme.ink];
    [self text:ASTR(@"Names and terms to recognise better") in:card x:CardPad y:NSMaxY(heading.frame) + 3 width:width - 380 size:12 weight:NSFontWeightRegular color:AscoltoTheme.muted];
    AscoltoButton* save = [self pageButton:ASTR(@"Save") style:AscoltoButtonStylePlain target:self action:@selector(saveKeywords:) in:card
        frame:NSMakeRect(card.frame.size.width - CardPad - 76, y + 16, 76, 32)];
    save.identifier = @"saveKeywords";
    save.accessibilityLabel = ASTR(@"Save keywords");
    _keywords = [NSTextField textFieldWithString:_settings[@"keywords"] ?: @""];
    _keywords.frame = NSMakeRect(NSMinX(save.frame) - 12 - 270, y + 18, 270, 28);
    _keywords.placeholderString = ASTR(@"e.g. Ascolto, rollback, Whistle");
    _keywords.identifier = @"keywords";
    _keywords.accessibilityLabel = ASTR(@"Keywords");
    [card addSubview:_keywords];
    y += 66;
    [self rowRuleIn:card y:y];
    y += 1;

    BOOL cloud = [[self transcriptionPreferences][@"enabled"] boolValue];
    [self advancedRow:ASTR(@"Cloud transcription") note:ASTR(@"Optional: uploads saved audio to OpenRouter")
        status:ASTR(cloud ? @"Enabled" : @"Disabled") subpage:@"advancedCloud" in:card y:y];
    y += 64;
    [self rowRuleIn:card y:y];
    y += 1;
    [self advancedRow:ASTR(@"Activity & diagnostics") note:ASTR(@"Status of transcriptions, summaries and translations")
        status:nil subpage:@"advancedActivity" in:card y:y];
    y += 64;
    [self endPage:root bottom:[self closeCard:card at:y]];
}

- (void)buildCloudTranscription {
    NSView* root = [self beginSubpage:@"Cloud transcription"];
    NSDictionary* preference = [self transcriptionPreferences];
    NSString* savedModel = [preference[@"model"] isKindOfClass:NSString.class] ? preference[@"model"] : @"";
    BOOL consentOn = [preference[@"cloud_audio_opt_in"] boolValue];
    NSArray* models = _settings[@"profiles"][@"openrouter"][@"transcription_models"];

    NSView* card = [self card:root x:PageMargin y:100 width:PageWidth];
    CGFloat width = PageWidth - 2 * CardPad;
    CGFloat y = 8;

    NSTextField* heading = [self text:ASTR(@"Transcription model") in:card x:CardPad y:y + 12 width:width - 280 size:15 weight:NSFontWeightSemibold color:AscoltoTheme.ink];
    [self text:ASTR(@"OpenRouter models only") in:card x:CardPad y:NSMaxY(heading.frame) + 3 width:width - 280 size:12 weight:NSFontWeightRegular color:AscoltoTheme.muted];
    _transcriptionModel = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(card.frame.size.width - CardPad - 243, y + 17, 243, 28) pullsDown:NO];
    [_transcriptionModel addItemWithTitle:ASTR(@"None")];
    _transcriptionModel.lastItem.representedObject = @"";
    BOOL foundSaved = savedModel.length == 0;
    for (NSDictionary* model in models) {
        [_transcriptionModel addItemWithTitle:model[@"name"] ?: model[@"id"] ?: @""];
        _transcriptionModel.lastItem.representedObject = model[@"id"] ?: @"";
        if ([model[@"id"] isEqual:savedModel]) { [_transcriptionModel selectItem:_transcriptionModel.lastItem]; foundSaved = YES; }
    }
    /* A saved model that vanished from the catalog must not read as None while
       its automatic switch stays available. */
    if (!foundSaved) {
        [_transcriptionModel addItemWithTitle:savedModel];
        _transcriptionModel.lastItem.representedObject = savedModel;
        [_transcriptionModel selectItem:_transcriptionModel.lastItem];
    }
    _transcriptionModel.target = self;
    _transcriptionModel.action = @selector(selectCloudTranscriptionModel:);
    _transcriptionModel.identifier = @"cloudTranscriptionModel";
    _transcriptionModel.accessibilityLabel = ASTR(@"Transcription model");
    _transcriptionModel.enabled = !_busy;
    [card addSubview:_transcriptionModel];
    y += 66;
    [self rowRuleIn:card y:y];
    y += 1;

    NSTextField* consentHeading = [self text:ASTR(@"Allow audio upload") in:card x:CardPad y:y + 12 width:width - 90 size:15 weight:NSFontWeightSemibold color:AscoltoTheme.ink];
    [self text:ASTR(@"Saved microphone and call audio is sent") in:card x:CardPad y:NSMaxY(consentHeading.frame) + 3 width:width - 90 size:12 weight:NSFontWeightRegular color:AscoltoTheme.muted];
    _audioConsent = (NSButton*)[self cloudSwitch:@selector(toggleCloudAudioConsent:) label:ASTR(@"Allow audio upload") on:consentOn in:card];
    _audioConsent.frame = NSMakeRect(card.frame.size.width - CardPad - NSWidth(_audioConsent.frame), y + 26, NSWidth(_audioConsent.frame), NSHeight(_audioConsent.frame));
    _audioConsent.enabled = !_busy;
    y += 66;

    BOOL automaticAvailable = savedModel.length > 0 && consentOn;
    if (automaticAvailable) {
        [self rowRuleIn:card y:y];
        y += 1;
        NSTextField* automaticHeading = [self text:ASTR(@"Automatic transcription") in:card x:CardPad y:y + 12 width:width - 90 size:15 weight:NSFontWeightSemibold color:AscoltoTheme.ink];
        [self text:ASTR(@"After each call, saved audio is uploaded") in:card x:CardPad y:NSMaxY(automaticHeading.frame) + 3 width:width - 90 size:12 weight:NSFontWeightRegular color:AscoltoTheme.muted];
        _autoTranscription = (NSButton*)[self cloudSwitch:@selector(toggleAutomaticCloudTranscription:) label:ASTR(@"Automatic transcription") on:[preference[@"enabled"] boolValue] in:card];
        _autoTranscription.frame = NSMakeRect(card.frame.size.width - CardPad - NSWidth(_autoTranscription.frame), y + 26, NSWidth(_autoTranscription.frame), NSHeight(_autoTranscription.frame));
        _autoTranscription.enabled = !_busy;
        y += 66;
    }

    CGFloat note = [self closeCard:card at:y] + 12;
    if (!models.count) {
        note = NSMaxY([self text:ASTR(@"Connect OpenRouter in AI summaries and refresh its models to choose one.") in:root x:PageMargin y:note
            width:PageWidth size:11.5 weight:NSFontWeightRegular color:AscoltoTheme.muted].frame) + 4;
    }
    note = NSMaxY([self text:_message ?: ASTR(@"Automatic transcription appears after choosing a model and allowing upload.") in:root
        x:PageMargin y:note width:PageWidth size:11.5 weight:NSFontWeightRegular color:AscoltoTheme.muted].frame) + 4;
    note = NSMaxY([self text:ASTR(@"Off by default. When it is on, saved audio leaves the Mac.") in:root
        x:PageMargin y:note width:PageWidth size:11.5 weight:NSFontWeightRegular color:AscoltoTheme.muted].frame);
    [self endPage:root bottom:note];
}

- (void)buildAdvancedActivity {
    NSDictionary* queue = [self localQueueSnapshot];
    BOOL showQueue = [queue[@"processing"] boolValue] || [queue[@"queued"] integerValue] > 0 ||
                     [queue[@"retry"] integerValue] > 0;
    _advancedActivityInset = showQueue ? 84 : 0;
    _localQueueSignature = [self localQueueSignature:queue];
    [_page addSubview:_activity.view];
    if (showQueue) [self buildLocalQueuePanel:queue];
    [self advancedHeader:@"Activity & diagnostics"];
    [self layoutSharedWindow];
}

/* The local transcription queue loses its menu entry: its state and the two
   recovery actions live beside the activity of all calls. */
- (NSDictionary*)localQueueSnapshot {
    NSDictionary* (^queue)(void) = _options()[@"localQueue"];
    NSDictionary* snapshot = queue ? queue() : nil;
    return [snapshot isKindOfClass:NSDictionary.class] ? snapshot : nil;
}

- (NSString*)localQueueSignature:(NSDictionary*)queue {
    if (!queue) return @"";
    return [NSString stringWithFormat:@"%@/%@/%@/%@/%@", queue[@"processing"], queue[@"queued"], queue[@"retry"],
        queue[@"cancel"], queue[@"model"]];
}

- (void)buildLocalQueuePanel:(NSDictionary*)queue {
    NSView* strip = [[AscoltoSettingsRoot alloc] initWithFrame:NSMakeRect(0,
        _page.bounds.size.height - AscoltoAdvancedHeaderHeight - _advancedActivityInset, _page.bounds.size.width, _advancedActivityInset)];
    _advancedQueue = strip;
    [_page addSubview:strip];
    NSView* card = [[AscoltoSettingsCard alloc] initWithFrame:NSMakeRect(PageMargin, 4, PageWidth, _advancedActivityInset - 12)];
    [strip addSubview:card];
    CGFloat width = PageWidth - 2 * CardPad;
    NSString* model = [queue[@"model"] isKindOfClass:NSString.class] ? queue[@"model"] : @"";
    NSTextField* heading = [self text:ASTR(@"Local transcription") in:card x:CardPad y:14 width:width - 240 size:15 weight:NSFontWeightSemibold color:AscoltoTheme.ink];
    NSString* note;
    if ([queue[@"processing"] boolValue])
        note = [NSString stringWithFormat:ASTR(@"Running · %.0f%% · %@"), [queue[@"progress"] doubleValue], model];
    else if ([queue[@"queued"] integerValue] > 0)
        note = [NSString stringWithFormat:ASTR(@"%d queued · %d failed"), [queue[@"queued"] intValue], [queue[@"failed"] intValue]];
    else
        note = ASTR(@"A local transcription failed. Resume or cancel it.");
    NSString* error = [queue[@"error"] isKindOfClass:NSString.class] ? queue[@"error"] : @"";
    if (error.length) note = [note stringByAppendingFormat:@" · %@", [error stringByReplacingOccurrencesOfString:@"_" withString:@" "]];
    _localQueueNote = [self text:note in:card x:CardPad y:NSMaxY(heading.frame) + 3 width:width - 240 size:12 weight:NSFontWeightRegular color:AscoltoTheme.muted];
    _localQueueCancel = [self pageButton:ASTR(@"Cancel") style:AscoltoButtonStylePlain target:self action:@selector(localQueueAction:) in:card
        frame:NSMakeRect(PageWidth - CardPad - 184, 20, 88, 30)];
    _localQueueCancel.identifier = @"localQueueCancel";
    _localQueueCancel.tag = [queue[@"cancel"] integerValue];
    _localQueueCancel.enabled = [queue[@"cancel"] integerValue] > 0;
    _localQueueCancel.accessibilityLabel = ASTR(@"Cancel local transcription");
    _localQueueResume = [self pageButton:ASTR(@"Resume") style:AscoltoButtonStylePrimary target:self action:@selector(localQueueAction:) in:card
        frame:NSMakeRect(PageWidth - CardPad - 88, 20, 88, 30)];
    _localQueueResume.identifier = @"localQueueResume";
    _localQueueResume.tag = [queue[@"retry"] integerValue];
    _localQueueResume.enabled = [queue[@"retry"] integerValue] > 0;
    _localQueueResume.accessibilityLabel = ASTR(@"Resume local transcription");
    _localQueueCancel.hidden = YES; /* Cancel is offered once a job is running. */
    if ([queue[@"cancel"] integerValue] > 0) _localQueueCancel.hidden = NO;
}

- (CGFloat)transcriptionRow:(NSString*)title note:(NSString*)note detail:(NSTextField**)detail control:(NSView*)control in:(NSView*)card y:(CGFloat)y {
    CGFloat width = card.frame.size.width - 2 * CardPad;
    CGFloat controlWidth = NSWidth(control.frame);
    if (note.length) {
        NSTextField* heading = [self text:title in:card x:CardPad y:y + 14 width:width - controlWidth - 28 size:15 weight:NSFontWeightSemibold color:AscoltoTheme.ink];
        NSTextField* sub = [self text:note in:card x:CardPad y:NSMaxY(heading.frame) + 3 width:width - controlWidth - 28 size:12 weight:NSFontWeightRegular color:AscoltoTheme.muted];
        if (detail) *detail = sub;
        control.frame = NSMakeRect(card.frame.size.width - CardPad - controlWidth, y + (68 - NSHeight(control.frame)) / 2, controlWidth, NSHeight(control.frame));
        [card addSubview:control];
        return y + 68;
    } else {
        NSTextField* heading = [self text:title in:card x:CardPad y:y + (52 - 20) / 2 width:width - controlWidth - 28 size:15 weight:NSFontWeightSemibold color:AscoltoTheme.ink];
        if (detail) *detail = heading;
        control.frame = NSMakeRect(card.frame.size.width - CardPad - controlWidth, y + (52 - NSHeight(control.frame)) / 2, controlWidth, NSHeight(control.frame));
        [card addSubview:control];
        return y + 52;
    }
}

- (void)buildTranscription {
    NSDictionary* values = _options();
    NSView* root = [self beginPage:@"Transcription"];

    ascolto_local_models_snapshot_t snapshot;
    ascolto_local_models_snapshot([self localModels], &snapshot);
    NSData* fixture = values[@"localModelsFixture"];
    if (fixture.length == sizeof(snapshot)) memcpy(&snapshot, fixture.bytes, sizeof(snapshot));
    NSString* selectedName = @"Whistle";
    for (int i = 0; i < ASCOLTO_LOCAL_MODEL_COUNT; i++) {
        if (!strcmp(snapshot.models[i].id, snapshot.selected)) {
            selectedName = @(snapshot.models[i].name);
            break;
        }
    }
    if ([selectedName isEqual:@"Whisper large-v3-turbo Q5"]) selectedName = @"Whisper large-v3-turbo";

    CGFloat top = 98;

    NSTextField* sttLabel = [self text:ASTR(@"Transcription") in:root x:PageMargin y:top width:PageWidth size:12 weight:NSFontWeightMedium color:AscoltoTheme.muted];
    top = NSMaxY(sttLabel.frame) + 8;

    NSView* card1 = [self card:root x:PageMargin y:top width:PageWidth];
    CGFloat y = 0;

    AscoltoButton* changeBtn = [AscoltoButton title:ASTR(@"Change") style:AscoltoButtonStylePlain target:self action:@selector(openModelSheet:)];
    changeBtn.frame = NSMakeRect(0, 0, 88, 32);
    changeBtn.identifier = @"changeTranscriptionModel";
    changeBtn.accessibilityLabel = ASTR(@"Change transcription model");
    changeBtn.toolTip = ASTR(@"Change transcription model");

    NSString* modelSubtitle = [NSString stringWithFormat:@"%@ · %@", selectedName, ASTR(@"on this Mac")];
    NSTextField* modelSub = nil;
    y = [self transcriptionRow:ASTR(@"Model in use") note:modelSubtitle detail:&modelSub control:changeBtn in:card1 y:y];
    _currentModelSub = modelSub;
    [self rowRuleIn:card1 y:y];

    NSPopUpButton* langPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 196, 28) pullsDown:NO];
    langPopup.menu = [values[@"languageMenu"] copy];
    langPopup.menu.delegate = self;
    langPopup.identifier = @"languageMenu";
    langPopup.accessibilityLabel = ASTR(@"Call language");
    for (NSMenuItem* item in langPopup.itemArray) if (item.state == NSControlStateValueOn) [langPopup selectItem:item];
    [_nativePopups addObject:langPopup];
    y = [self transcriptionRow:ASTR(@"Call language") note:nil detail:NULL control:langPopup in:card1 y:y];
    [self rowRuleIn:card1 y:y];

    NSPopUpButton* spkPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 196, 28) pullsDown:NO];
    spkPopup.menu = [values[@"speakersMenu"] copy];
    spkPopup.menu.delegate = self;
    spkPopup.identifier = @"speakersMenu";
    spkPopup.accessibilityLabel = ASTR(@"Speaker recognition");
    for (NSMenuItem* item in spkPopup.itemArray) if (item.state == NSControlStateValueOn) [spkPopup selectItem:item];
    [_nativePopups addObject:spkPopup];
    y = [self transcriptionRow:ASTR(@"Speaker recognition") note:nil detail:NULL control:spkPopup in:card1 y:y];

    top = [self closeCard:card1 at:y] + 20;

    NSTextField* audioLabel = [self text:ASTR(@"Audio") in:root x:PageMargin y:top width:PageWidth size:12 weight:NSFontWeightMedium color:AscoltoTheme.muted];
    top = NSMaxY(audioLabel.frame) + 8;

    NSView* card2 = [self card:root x:PageMargin y:top width:PageWidth];
    y = 0;

    NSPopUpButton* micPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 196, 28) pullsDown:NO];
    micPopup.menu = [values[@"micMenu"] copy];
    micPopup.menu.delegate = self;
    micPopup.identifier = @"micMenu";
    micPopup.accessibilityLabel = ASTR(@"Microphone");
    for (NSMenuItem* item in micPopup.itemArray) if (item.state == NSControlStateValueOn) [micPopup selectItem:item];
    [_nativePopups addObject:micPopup];
    y = [self transcriptionRow:ASTR(@"Microphone") note:nil detail:NULL control:micPopup in:card2 y:y];
    [self rowRuleIn:card2 y:y];

    NSPopUpButton* sysPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 196, 28) pullsDown:NO];
    sysPopup.menu = [values[@"sysMenu"] copy];
    sysPopup.menu.delegate = self;
    sysPopup.identifier = @"sysMenu";
    sysPopup.accessibilityLabel = ASTR(@"Call audio");
    for (NSMenuItem* item in sysPopup.itemArray) if (item.state == NSControlStateValueOn) [sysPopup selectItem:item];
    [_nativePopups addObject:sysPopup];
    y = [self transcriptionRow:ASTR(@"Call audio") note:nil detail:NULL control:sysPopup in:card2 y:y];
    [self rowRuleIn:card2 y:y];

    NSSwitch* saveAudio = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    saveAudio.state = [values[@"saveAudio"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    saveAudio.target = _actionTarget;
    saveAudio.action = @selector(onToggleSaveAudio:);
    saveAudio.identifier = @"saveAudio";
    saveAudio.accessibilityLabel = ASTR(@"Keep call audio after transcription");
    [saveAudio sizeToFit];
    _saveAudio = (NSButton*)saveAudio;

    y = [self transcriptionRow:ASTR(@"Keep call audio after transcription") note:ASTR(@"About 21 MB/hour") detail:NULL control:saveAudio in:card2 y:y];

    top = [self closeCard:card2 at:y];
    [self endPage:root bottom:MAX(top + 20, 620)];
}

- (void)buildProviders {
    NSView* root = [self beginPage:@"AI providers"];
    CGFloat width = PageWidth - 2 * CardPad;
    NSDictionary* profile = _settings[@"profiles"][_provider] ?: @{};
    BOOL openai = [_provider isEqual:@"openai"], opencode = [_provider hasPrefix:@"opencode"];
    BOOL connected = [profile[@"connected"] boolValue];

    NSView* chooser = [self card:root x:PageMargin y:100 width:PageWidth];
    CGFloat y = [self note:ASTR(@"Only transcript text is sent. Audio stays on the Mac.") in:chooser y:CardPad];
    NSArray* names = @[@"OpenCode\nZen / Go · API key", @"OpenRouter\nAPI key", @"OpenAI\nYour ChatGPT plan"];
    NSArray* ids = @[@"opencode", @"openrouter", @"openai"];
    CGFloat column = (width - 16) / 3;
    for (NSUInteger index = 0; index < 3; index++) {
        NSString* key = ids[index];
        BOOL selected = [_settings[@"selected_provider"] hasPrefix:key];
        BOOL linked = [key isEqual:@"opencode"] ? ([_settings[@"profiles"][@"opencode-zen"][@"connected"] boolValue] || [_settings[@"profiles"][@"opencode-go"][@"connected"] boolValue]) : [_settings[@"profiles"][key][@"connected"] boolValue];
        NSString* title = [ASTR(names[index]) stringByAppendingFormat:@"\n%@", selected ? ASTR(@"✓ Selected for recaps") : linked ? ASTR(@"Connected") : ASTR(@"Not connected")];
        AscoltoButtonStyle style = [_provider hasPrefix:key] ? AscoltoButtonStylePrimary : AscoltoButtonStylePlain;
        [self pageButton:title style:style target:self action:@selector(selectProvider:) in:chooser frame:NSMakeRect(CardPad + index * (column + 8), y, column, 70)].identifier = key;
    }
    CGFloat top = [self closeCard:chooser at:y + 78] + ColumnGap;

    NSView* account = [self card:root x:PageMargin y:top width:PageWidth];
    y = [self title:ASTR(openai ? @"Connect OpenAI" : opencode ? @"Connect OpenCode" : @"Connect OpenRouter") in:account y:CardPad] + 4;
    AscoltoButton* disconnect = [self pageButton:ASTR(@"Disconnect…") style:AscoltoButtonStylePlain target:self action:@selector(disconnectProvider:) in:account frame:NSMakeRect(PageWidth - CardPad - 140, CardPad - 6, 140, 28)];
    disconnect.enabled = connected && !_busy;
    if (opencode) {
        NSSegmentedControl* plan = [NSSegmentedControl segmentedControlWithLabels:@[ASTR(@"Zen · pay as you go"), ASTR(@"Go · subscription")] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(selectPlan:)];
        plan.frame = NSMakeRect(CardPad, y, 420, 28); plan.selectedSegment = [_provider isEqual:@"opencode-go"] ? 1 : 0; plan.enabled = !_busy; [account addSubview:plan];
        y += 40;
    }
    if (openai) {
        _account = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(CardPad, y, width, 28) pullsDown:NO];
        [_account addItemWithTitle:ASTR(@"Add another ChatGPT account")];
        _account.lastItem.representedObject = @"";
        for (NSDictionary* entry in _settings[@"accounts"]) {
            [_account addItemWithTitle:entry[@"label"]]; _account.lastItem.representedObject = entry[@"id"];
            if ([entry[@"id"] isEqual:profile[@"account_id"]]) [_account selectItem:_account.lastItem];
        }
        _account.enabled = !_busy; [account addSubview:_account];
        y += 40;
        _connect = [AscoltoChatGPTButton buttonWithTitle:@"Continue with ChatGPT" target:self action:@selector(signIn:)];
        _connect.bordered = NO;
        _connect.frame = NSMakeRect(CardPad, y, 290, 32);
        NSString* logoPath = [[NSBundle mainBundle] pathForResource:@"chatgpt-logo" ofType:@"svg"];
        if (!logoPath) {
            NSString* executable = [NSProcessInfo processInfo].arguments.firstObject;
            logoPath = [[executable stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"../assets/chatgpt-logo.svg"];
        }
        NSImage* logo = [[NSImage alloc] initWithContentsOfFile:logoPath];
        logo.size = NSMakeSize(20, 20); logo.template = NO;
        _connect.image = logo; _connect.imagePosition = NSImageLeft;
        [account addSubview:_connect];
        [self pageButton:ASTR(@"Manage usage ↗") style:AscoltoButtonStylePlain target:self action:@selector(manageUsage:) in:account frame:NSMakeRect(PageWidth - CardPad - 200, y, 200, 32)];
        y += 44;
        y = [self note:connected ? [ASTR(@"Using ChatGPT plan · ") stringByAppendingString:profile[@"account_label"] ?: @""] : ASTR(@"Use an eligible personal ChatGPT plan (Plus / Pro). Your browser opens for secure sign-in.") in:account y:y];
    } else {
        _secureKey = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(CardPad, y + 2, width - 280, 26)];
        _plainKey = [[NSTextField alloc] initWithFrame:_secureKey.frame];
        _secureKey.placeholderString = ASTR(connected ? @"Enter a replacement API key" : @"Paste your API key");
        _plainKey.placeholderString = _secureKey.placeholderString; _plainKey.hidden = YES;
        [account addSubview:_secureKey]; [account addSubview:_plainKey];
        NSButton* reveal = [NSButton checkboxWithTitle:ASTR(@"Show") target:self action:@selector(revealKey:)];
        reveal.frame = NSMakeRect(CardPad + width - 270, y + 3, 80, 24); [account addSubview:reveal];
        _connect = [self pageButton:ASTR(connected ? @"Verify replacement" : @"Verify & connect") style:AscoltoButtonStylePlain target:self action:@selector(connectKey:) in:account frame:NSMakeRect(PageWidth - CardPad - 180, y, 180, 30)];
        y += 40;
        [self pageButton:ASTR(@"Get an API key ↗") style:AscoltoButtonStylePlain target:self action:@selector(getAPIKey:) in:account frame:NSMakeRect(CardPad, y, 190, 30)];
        y += 40;
        y = [self note:ASTR(connected ? @"Connected · Key stored in Keychain. An invalid replacement keeps the existing connection." : @"Your key is masked and stored in the system credential manager.") in:account y:y];
        if ([_provider isEqual:@"opencode-go"]) y = [self note:ASTR(@"Go is intended for coding agents. Confirm provider support before using it for call recaps.") in:account y:y];
    }
    _connect.enabled = !_busy;
    top = [self closeCard:account at:y] + ColumnGap;

    NSView* recaps = [self card:root x:PageMargin y:top width:PageWidth];
    y = [self title:ASTR(@"Recap preferences") in:recaps y:CardPad] + 4;
    _model = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(CardPad, y, width - 270, 28) pullsDown:NO];
    [_model addItemWithTitle:ASTR(connected ? @"Choose a model" : @"Connect a provider to load models")];
    _model.lastItem.representedObject = @"";
    for (NSDictionary* model in profile[@"models"]) {
        [_model addItemWithTitle:model[@"name"]]; _model.lastItem.representedObject = model[@"id"];
        if ([model[@"id"] isEqual:profile[@"model"]]) [_model selectItem:_model.lastItem];
    }
    _model.enabled = connected && !_busy; _model.target = self; _model.action = @selector(modelChanged:); [recaps addSubview:_model];
    [self pageButton:ASTR(@"Refresh") style:AscoltoButtonStylePlain target:self action:@selector(refreshModels:) in:recaps frame:NSMakeRect(CardPad + width - 260, y - 1, 90, 30)].enabled = connected && !_busy;
    /* Item titles are the stored recap language values and stay in English. */
    _language = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(CardPad + width - 160, y, 160, 28) pullsDown:NO];
    [_language addItemsWithTitles:@[@"Italian", @"English", @"German", @"French", @"Spanish", @"Dutch", @"Polish"]];
    [_language selectItemWithTitle:_settings[@"language"] ?: @"Italian"];
    _language.target = self; _language.action = @selector(updatePreferences:); _language.enabled = !_busy; [recaps addSubview:_language];
    y += 40;
    _useProvider = [self pageButton:ASTR(@"Use for recaps") style:AscoltoButtonStylePrimary target:self action:@selector(useForRecaps:) in:recaps frame:NSMakeRect(CardPad, y, 200, 30)];
    _useProvider.enabled = connected && !_busy && [_model.selectedItem.representedObject length];
    y += 40;
    NSString* selected = _settings[@"selected_provider"] ?: @"";
    y = [self note:[selected isEqual:_provider] ? ASTR(@"Selected for recaps") : selected.length ? [ASTR(@"Current recap provider: ") stringByAppendingString:selected] : ASTR(@"No provider selected. Recaps are off by default.") in:recaps y:y];
    _automatic = [self switchRow:ASTR(@"Generate a recap after each session") in:recaps y:&y target:self action:@selector(updatePreferences:) on:[_settings[@"automatic_recaps"] boolValue]];
    _automatic.enabled = selected.length && !_busy;
    NSString* help = ASTR([_settings[@"runtime_ready"] boolValue] ? @"Only transcript text is sent. On-device transcription and audio archives are unchanged." : @"AI dependencies are missing. Run make recap-deps and rebuild the app bundle.");
    _notice = [self text:_message ?: _settings[@"secure_store_message"] ?: help in:recaps x:CardPad y:y width:width size:11.5 weight:NSFontWeightRegular color:[AscoltoTheme toneInk:AscoltoToneOptional]];
    y = NSMaxY(_notice.frame) + 8;
    if (_busy) {
        [self pageButton:ASTR(@"Cancel") style:AscoltoButtonStylePlain target:self action:@selector(cancelRequest:) in:recaps frame:NSMakeRect(CardPad, y, 100, 30)];
        y += 38;
    }
    [self endPage:root bottom:[self closeCard:recaps at:y]];
}

@end
