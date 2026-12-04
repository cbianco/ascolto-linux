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
    NSProgressIndicator* spinner = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    spinner.style = NSProgressIndicatorStyleSpinning;
    spinner.controlSize = NSControlSizeSmall;
    spinner.displayedWhenStopped = NO;
    spinner.hidden = YES;
    spinner.identifier = [@"permissionSpinner:" stringByAppendingString:key];
    [spinner.widthAnchor constraintEqualToConstant:16].active = YES;
    [spinner.heightAnchor constraintEqualToConstant:16].active = YES;
    NSStackView* status = [NSStackView stackViewWithViews:@[spinner, statusIcon, statusLabel]];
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

    [_permissionRows addObject:@{@"key": key, @"required": @(required), @"status": statusLabel, @"icon": statusIcon, @"spinner": spinner, @"button": button}];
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
    CGFloat top = 98;

    NSTextField* transLabel = [self text:ASTR(@"Translation") in:root x:PageMargin y:top width:PageWidth size:12 weight:NSFontWeightMedium color:AscoltoTheme.muted];
    top = NSMaxY(transLabel.frame) + 8;

    NSView* card1 = [self card:root x:PageMargin y:top width:PageWidth];
    CGFloat y = 0;

    NSSwitch* liveSwitch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    liveSwitch.state = [_options()[@"liveEnabled"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    liveSwitch.target = _actionTarget;
    liveSwitch.action = @selector(onToggleLiveTranslation:);
    liveSwitch.identifier = @"liveTranslationToggle";
    self.liveTranslationSwitch = liveSwitch;
    liveSwitch.accessibilityLabel = ASTR(@"Translate in Italian during the call");
    [liveSwitch sizeToFit];

    y = [self transcriptionRow:ASTR(@"Translate in Italian during the call") note:ASTR(@"On Mac: no text goes to the cloud") detail:NULL control:liveSwitch in:card1 y:y];
    top = [self closeCard:card1 at:y] + 20;

    NSTextField* panelLabel = [self text:ASTR(@"Live panel") in:root x:PageMargin y:top width:PageWidth size:12 weight:NSFontWeightMedium color:AscoltoTheme.muted];
    top = NSMaxY(panelLabel.frame) + 8;

    NSView* card2 = [self card:root x:PageMargin y:top width:PageWidth];
    y = 0;

    NSSegmentedControl* size = [NSSegmentedControl segmentedControlWithLabels:@[ASTR(@"Small"), ASTR(@"Medium"), ASTR(@"Large")] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(selectPanelTextSize:)];
    size.frame = NSMakeRect(0, 0, 204, 28);
    size.segmentDistribution = NSSegmentDistributionFillEqually;
    size.selectedSegment = AscoltoLivePanelTextSizeIndex();
    size.identifier = @"livePanelTextSize";
    size.accessibilityLabel = ASTR(@"Text size");
    y = [self transcriptionRow:ASTR(@"Text size") note:nil detail:NULL control:size in:card2 y:y];
    [self rowRuleIn:card2 y:y];

    NSSwitch* hideSwitch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    hideSwitch.state = AscoltoLivePanelHideOnShare() ? NSControlStateValueOn : NSControlStateValueOff;
    hideSwitch.target = self;
    hideSwitch.action = @selector(togglePanelDefaults:);
    hideSwitch.identifier = @"livePanelHideOnShare";
    hideSwitch.accessibilityLabel = ASTR(@"Keep the live panel out of screen captures when the system allows it");
    [hideSwitch sizeToFit];
    y = [self transcriptionRow:ASTR(@"Keep the panel out of screen captures")
                          note:ASTR(@"Some capture tools ignore this window flag. Close the panel before sharing anything sensitive.")
                        detail:NULL control:hideSwitch in:card2 y:y];
    [self rowRuleIn:card2 y:y];

    NSSwitch* stayOpenSwitch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    stayOpenSwitch.state = AscoltoLivePanelStayOpen() ? NSControlStateValueOn : NSControlStateValueOff;
    stayOpenSwitch.target = self;
    stayOpenSwitch.action = @selector(togglePanelDefaults:);
    stayOpenSwitch.identifier = @"livePanelStayOpen";
    stayOpenSwitch.accessibilityLabel = ASTR(@"Stay open after stop");
    [stayOpenSwitch sizeToFit];
    y = [self transcriptionRow:ASTR(@"Stay open after stop") note:nil detail:NULL control:stayOpenSwitch in:card2 y:y];
    [self rowRuleIn:card2 y:y];

    NSTextField* shortcutLabel = [NSTextField labelWithString:@"⌥⌘L"];
    shortcutLabel.font = [NSFont systemFontOfSize:14 weight:NSFontWeightRegular];
    shortcutLabel.textColor = AscoltoTheme.ink;
    shortcutLabel.alignment = NSTextAlignmentRight;
    [shortcutLabel sizeToFit];
    shortcutLabel.frame = NSMakeRect(0, 0, shortcutLabel.frame.size.width + 4, shortcutLabel.frame.size.height);
    shortcutLabel.identifier = @"livePanelShortcutLabel";
    y = [self transcriptionRow:ASTR(@"Shortcut") note:nil detail:NULL control:shortcutLabel in:card2 y:y];

    top = [self closeCard:card2 at:y];
    [self endPage:root bottom:MAX(top + 20, 620)];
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
        /* A fresh connection can return an empty speech catalog; the page told
           the user to refresh without offering the action. */
        note = NSMaxY([self text:ASTR(@"Connect OpenRouter in AI summaries and refresh its models to choose one.") in:root x:PageMargin y:note
            width:PageWidth size:11.5 weight:NSFontWeightRegular color:AscoltoTheme.muted].frame) + 4;
    }
    NSString* provider = [_settings[@"selected_provider"] isKindOfClass:NSString.class]
        ? _settings[@"selected_provider"] : @"";
    if (provider.length && !_busy) {
        AscoltoButton* refreshModels = [AscoltoButton title:ASTR(@"Refresh speech models") style:AscoltoButtonStylePlain
                                                      target:self action:@selector(refreshSpeechModels:)];
        refreshModels.identifier = @"refreshSpeechModels";
        refreshModels.accessibilityLabel = ASTR(@"Refresh speech models");
        refreshModels.toolTip = ASTR(@"Refresh speech models");
        refreshModels.frame = NSMakeRect(PageMargin, note, 200, 24);
        refreshModels.alignment = NSTextAlignmentLeft;
        [root addSubview:refreshModels];
        note = NSMaxY(refreshModels.frame) + 6;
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
    /* Progress and errors belong to the signature: a job that moves without
       changing its counters must still refresh the panel. */
    return [NSString stringWithFormat:@"%@/%@/%@/%@/%@/%@/%@/%@", queue[@"processing"], queue[@"queued"],
        queue[@"retry"], queue[@"cancel"], queue[@"model"], queue[@"progress"], queue[@"error"],
        queue[@"state"]];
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

/* The live-correction note follows the Whisper turbo package the refinement
 * worker needs. The switch is usable only once that package is READY. */
static NSString* live_correction_note(const ascolto_local_models_snapshot_t* snapshot,
                                      const ascolto_model_snapshot_t** turbo) {
    *turbo = NULL;
    for (int i = 0; i < ASCOLTO_LOCAL_MODEL_COUNT; i++) {
        if (!strcmp(snapshot->models[i].id, ASCOLTO_LIVE_REFINER_MODEL)) { *turbo = &snapshot->models[i]; break; }
    }
    if (*turbo && (*turbo)->state == ASCOLTO_MODEL_READY)
        return ASTR(@"Corrects the live transcript a few seconds later with Whisper turbo.");
    if (*turbo && ((*turbo)->state == ASCOLTO_MODEL_DOWNLOADING || (*turbo)->state == ASCOLTO_MODEL_VERIFYING)) {
        uint64_t transferred = (*turbo)->transferred;
        uint64_t total = (*turbo)->bytes ? (*turbo)->bytes : 1;
        return [NSString stringWithFormat:ASTR(@"%d of %d MB"),
            (int)round(transferred / 1e6), (int)round(total / 1e6)];
    }
    return ASTR(@"Requires Whisper turbo (574 MB)");
}

- (CGFloat)liveCorrectionRowIn:(NSView*)card y:(CGFloat*)y snapshot:(const ascolto_local_models_snapshot_t*)snapshot {
    const CGFloat actionWidth = 98, gap = 10;
    const ascolto_model_snapshot_t* turbo = NULL;
    NSString* note = live_correction_note(snapshot, &turbo);

    NSSwitch* toggle = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    toggle.target = _actionTarget;
    toggle.action = @selector(onToggleLiveCorrection:);
    toggle.identifier = @"liveCorrectionToggle";
    toggle.accessibilityLabel = ASTR(@"Correct live text");
    [toggle sizeToFit];

    NSView* controls = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, actionWidth + gap + NSWidth(toggle.frame), 32)];
    AscoltoButton* download = [AscoltoButton title:ASTR(@"Download") style:AscoltoButtonStylePlain target:self action:@selector(liveCorrectionAction:)];
    download.frame = NSMakeRect(0, 0, actionWidth, 32);
    download.identifier = @"liveCorrectionDownload";
    download.accessibilityLabel = ASTR(@"Download");
    [controls addSubview:download];
    toggle.frame = NSMakeRect(actionWidth + gap, (32 - NSHeight(toggle.frame)) / 2, NSWidth(toggle.frame), NSHeight(toggle.frame));
    [controls addSubview:toggle];

    _liveCorrectionSwitch = toggle;
    _liveCorrectionDownload = download;
    NSTextField* noteLabel = nil;
    *y = [self transcriptionRow:ASTR(@"Correct live text") note:note detail:&noteLabel
                         control:controls in:card y:*y];
    _liveCorrectionNote = noteLabel;
    [self refreshLiveCorrectionRowWithSnapshot:snapshot];
    return *y;
}

- (void)refreshLiveCorrectionRowWithSnapshot:(const ascolto_local_models_snapshot_t*)snapshot {
    if (!_liveCorrectionSwitch) return;
    const ascolto_model_snapshot_t* turbo = NULL;
    NSString* note = live_correction_note(snapshot, &turbo);
    if (![(_liveCorrectionNote.stringValue ?: @"") isEqual:note]) _liveCorrectionNote.stringValue = note;

    ascolto_model_state_t state = turbo ? turbo->state : ASCOLTO_MODEL_MISSING;
    BOOL ready = state == ASCOLTO_MODEL_READY;
    BOOL busy = state == ASCOLTO_MODEL_DOWNLOADING || state == ASCOLTO_MODEL_VERIFYING;
    _liveCorrectionSwitch.enabled = ready;
    _liveCorrectionSwitch.state = ready && [_options()[@"liveCorrection"] boolValue]
        ? NSControlStateValueOn : NSControlStateValueOff;

    NSString* actionTitle = state == ASCOLTO_MODEL_ERROR ? ASTR(@"Retry download") : ASTR(@"Download");
    if (![_liveCorrectionDownload.title isEqual:actionTitle]) _liveCorrectionDownload.title = actionTitle;
    _liveCorrectionDownload.accessibilityLabel = [NSString stringWithFormat:@"%@: %@", actionTitle, @"Whisper turbo"];
    _liveCorrectionDownload.hidden = ready || busy;
    _liveCorrectionDownload.enabled = !busy && state != ASCOLTO_MODEL_UNSUPPORTED && state != ASCOLTO_MODEL_CHECKING;
}

/* Downloads the refinement package through the model row's own action without
 * selecting it: downloads never change the post-call engine. */
- (void)liveCorrectionAction:(id)sender {
    (void)sender;
    void (^perform)(NSString*, NSString*) = _options()[@"localModelAction"];
    if (perform) {
        perform(@"download", @(ASCOLTO_LIVE_REFINER_MODEL));
    } else {
        ascolto_local_models_t* manager = [self localModels];
        if (manager) ascolto_local_models_download(manager, ASCOLTO_LIVE_REFINER_MODEL);
    }
    ascolto_local_models_snapshot_t snapshot; ascolto_local_models_snapshot([self localModels], &snapshot);
    NSData* fixture = _options()[@"localModelsFixture"];
    if (fixture.length == sizeof(snapshot)) memcpy(&snapshot, fixture.bytes, sizeof(snapshot));
    [self refreshLiveCorrectionRowWithSnapshot:&snapshot];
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
    y = [self liveCorrectionRowIn:card1 y:&y snapshot:&snapshot];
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

    /* Images join the call's transcript at the moment they were taken. */
    NSTextField* imagesLabel = [self text:ASTR(@"Image settings for the next call") in:root x:PageMargin y:top + 24 width:PageWidth size:12 weight:NSFontWeightMedium color:AscoltoTheme.muted];
    top = NSMaxY(imagesLabel.frame) + 8;
    NSView* card3 = [self card:root x:PageMargin y:top width:PageWidth];
    y = 0;
    _imageToggles = [NSMapTable strongToStrongObjectsMapTable];
    NSArray<NSArray<NSString*>*>* imageRows = @[
        @[@"imageScreenshots", @"Add screenshots taken during the call", @"They appear in the transcript at the moment you took them.", @"onToggleImageScreenshots:"],
        @[@"imageClipboard", @"Add images copied during the call", @"Includes screenshots copied to the clipboard.", @"onToggleImageClipboard:"],
        @[@"imageNotifications", @"Notify when an image is added", @"", @"onToggleImageNotifications:"],
    ];
    for (NSUInteger index = 0; index < imageRows.count; index++) {
        NSArray<NSString*>* row = imageRows[index];
        NSSwitch* toggle = [[NSSwitch alloc] initWithFrame:NSZeroRect];
        toggle.state = [values[row[0]] ?: @YES boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
        toggle.target = _actionTarget;
        toggle.action = NSSelectorFromString(row[3]);
        toggle.identifier = row[0];
        toggle.accessibilityLabel = ASTR(row[1]);
        [toggle sizeToFit];
        NSView* controls = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 132 + NSWidth(toggle.frame), 24)];
        NSTextField* status = [self text:ASTR(@"Off for this call") in:controls x:0 y:2 width:124 size:12 weight:NSFontWeightRegular color:AscoltoTheme.muted];
        status.alignment = NSTextAlignmentRight;
        [toggle setFrameOrigin:NSMakePoint(132, (NSHeight(controls.frame) - NSHeight(toggle.frame)) / 2)];
        [controls addSubview:toggle];
        [_imageToggles setObject:status forKey:toggle];
        if (index) [self rowRuleIn:card3 y:y];
        y = [self transcriptionRow:ASTR(row[1]) note:row[2].length ? ASTR(row[2]) : nil detail:NULL control:controls in:card3 y:y];
    }
    top = [self closeCard:card3 at:y];
    [self endPage:root bottom:MAX(top + 20, 620)];
}

- (void)buildProviders {
    NSView* root = [self beginPage:@"AI summaries"];
    NSDictionary* profile = _settings[@"profiles"][_provider] ?: @{};
    BOOL openai = [_provider isEqual:@"openai"];
    BOOL connected = [profile[@"connected"] boolValue];
    /* The account sign-in is one card of the shared page, not the whole page:
       the OpenAI branch used to return here and lose the service picker, the
       model and Disconnect. */
    CGFloat sharedTop = 0;

    if (openai) {
        CGFloat width = PageWidth - 2 * CardPad;
        NSView* account = [self card:root x:PageMargin y:100 width:PageWidth];
        CGFloat y = [self title:ASTR(@"Connect OpenAI") in:account y:CardPad] + 4;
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
        _connect.enabled = !_busy;
        /* A browser sign-in can take a while: it is cancellable here, and the
           result or error reaches the page through the shared message line. */
        if (_busy && _worker) {
            AscoltoButton* cancelSignIn = [AscoltoButton title:ASTR(@"Cancel sign-in") style:AscoltoButtonStylePlain
                                                        target:self action:@selector(cancelRequest:)];
            cancelSignIn.identifier = @"cancelSignIn";
            cancelSignIn.accessibilityLabel = ASTR(@"Cancel sign-in");
            cancelSignIn.frame = NSMakeRect(PageWidth - CardPad - 160, y, 160, 32);
            [account addSubview:cancelSignIn];
        }
        if (_message.length) {
            y = [self note:_message in:account y:y + 32];
        }
        sharedTop = [self closeCard:account at:y] + ColumnGap;
    }

    CGFloat top = sharedTop > 0 ? sharedTop : 98;
    NSTextField* provLabel = [self text:ASTR(@"Provider") in:root x:PageMargin y:top width:PageWidth size:12 weight:NSFontWeightMedium color:AscoltoTheme.muted];
    top = NSMaxY(provLabel.frame) + 8;

    NSView* card1 = [self card:root x:PageMargin y:top width:PageWidth];
    CGFloat y = 0;

    NSPopUpButton* servicePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 204, 28) pullsDown:NO];
    [servicePopup addItemWithTitle:@"OpenRouter"];
    servicePopup.lastItem.representedObject = @"openrouter";
    [servicePopup addItemWithTitle:@"OpenCode Zen"];
    servicePopup.lastItem.representedObject = @"opencode-zen";
    /* Go and Zen are separate connections: one item bound to Zen made an
       existing Go connection unreachable here. */
    [servicePopup addItemWithTitle:@"OpenCode Go"];
    servicePopup.lastItem.representedObject = @"opencode-go";
    [servicePopup addItemWithTitle:@"OpenAI"];
    servicePopup.lastItem.representedObject = @"openai";
    if ([_provider isEqual:@"opencode-go"]) [servicePopup selectItemWithTitle:@"OpenCode Go"];
    else if ([_provider hasPrefix:@"opencode"]) [servicePopup selectItemWithTitle:@"OpenCode Zen"];
    else if ([_provider isEqual:@"openai"]) [servicePopup selectItemWithTitle:@"OpenAI"];
    else [servicePopup selectItemWithTitle:@"OpenRouter"];
    servicePopup.target = self;
    servicePopup.action = @selector(selectServicePopup:);
    servicePopup.identifier = @"servicePopup";
    servicePopup.accessibilityLabel = ASTR(@"Service");
    servicePopup.enabled = !_busy;
    y = [self transcriptionRow:ASTR(@"Service") note:nil detail:NULL control:servicePopup in:card1 y:y];
    [self rowRuleIn:card1 y:y];

    if (connected) {
        NSView* statusContainer = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 220, 32)];
        NSImageView* check = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 8, 16, 16)];
        check.image = [AscoltoTheme symbolNamed:@"checkmark.circle.fill" pointSize:15 weight:NSFontWeightSemibold];
        check.contentTintColor = [AscoltoTheme toneInk:AscoltoToneSuccess];
        [statusContainer addSubview:check];

        NSTextField* connLabel = [self text:ASTR(@"Connected") in:statusContainer x:22 y:8 width:85 size:14 weight:NSFontWeightMedium color:[AscoltoTheme toneInk:AscoltoToneSuccess]];
        (void)connLabel;

        AscoltoButton* discBtn = [AscoltoButton title:ASTR(@"Disconnect") style:AscoltoButtonStylePlain target:self action:@selector(confirmDisconnect:)];
        discBtn.frame = NSMakeRect(114, 0, 96, 32);
        discBtn.identifier = @"disconnectProvider";
        discBtn.accessibilityLabel = ASTR(@"Disconnect");
        discBtn.enabled = !_busy;
        [statusContainer addSubview:discBtn];

        y = [self transcriptionRow:ASTR(@"Connection") note:nil detail:NULL control:statusContainer in:card1 y:y];
        top = [self closeCard:card1 at:y] + 20;

        NSTextField* summaryLabel = [self text:ASTR(@"Recap") in:root x:PageMargin y:top width:PageWidth size:12 weight:NSFontWeightMedium color:AscoltoTheme.muted];
        top = NSMaxY(summaryLabel.frame) + 8;

        NSView* card2 = [self card:root x:PageMargin y:top width:PageWidth];
        CGFloat y2 = 0;

        NSPopUpButton* modelPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 204, 28) pullsDown:NO];
        _model = modelPopup;
        NSArray* models = profile[@"models"];
        if (models.count > 0) {
            for (NSDictionary* m in models) {
                [modelPopup addItemWithTitle:m[@"name"] ?: m[@"id"]];
                modelPopup.lastItem.representedObject = m[@"id"];
                if ([m[@"id"] isEqual:profile[@"model"]]) [modelPopup selectItem:modelPopup.lastItem];
            }
        } else {
            NSString* mName = profile[@"model"] ?: @"openrouter/auto";
            [modelPopup addItemWithTitle:mName];
            modelPopup.lastItem.representedObject = mName;
        }
        modelPopup.identifier = @"summaryModelPopup";
        modelPopup.accessibilityLabel = ASTR(@"Model");
        modelPopup.target = self;
        modelPopup.action = @selector(summaryModelChanged:);
        modelPopup.enabled = !_busy;
        y2 = [self transcriptionRow:ASTR(@"Model") note:nil detail:NULL control:modelPopup in:card2 y:y2];
        [self rowRuleIn:card2 y:y2];

        NSPopUpButton* langPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 204, 28) pullsDown:NO];
        _language = langPopup;
        NSArray* langs = @[@[@"Italian", @"Italiano"], @[@"English", @"Inglese"], @[@"German", @"Tedesco"], @[@"French", @"Francese"], @[@"Spanish", @"Spagnolo"]];
        NSString* currentLang = _settings[@"language"] ?: @"Italian";
        for (NSArray* pair in langs) {
            NSString* title = AscoltoUILanguage() && [AscoltoUILanguage() isEqual:@"it"] ? pair[1] : pair[0];
            [langPopup addItemWithTitle:title];
            langPopup.lastItem.representedObject = pair[0];
            if ([pair[0] isEqual:currentLang]) [langPopup selectItem:langPopup.lastItem];
        }
        langPopup.identifier = @"summaryLanguagePopup";
        langPopup.accessibilityLabel = ASTR(@"Summary language");
        langPopup.target = self;
        langPopup.action = @selector(summaryLanguageChanged:);
        langPopup.enabled = !_busy;
        y2 = [self transcriptionRow:ASTR(@"Summary language") note:nil detail:NULL control:langPopup in:card2 y:y2];
        [self rowRuleIn:card2 y:y2];

        NSSwitch* autoSwitch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
        _automatic = (NSButton*)autoSwitch;
        autoSwitch.state = [_settings[@"automatic_recaps"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
        autoSwitch.target = self;
        autoSwitch.action = @selector(toggleAutomaticSummaries:);
        autoSwitch.identifier = @"automaticSummariesSwitch";
        autoSwitch.accessibilityLabel = ASTR(@"Summarize automatically");
        autoSwitch.enabled = !_busy;
        [autoSwitch sizeToFit];
        y2 = [self transcriptionRow:ASTR(@"Summarize automatically") note:ASTR(@"At the end of every call") detail:NULL control:autoSwitch in:card2 y:y2];

        /* Which route the switch actually uses, named from the committed state so
           the page cannot imply that a merely browsed provider is active. */
        NSDictionary* route = [_settings[@"automatic_route"] isKindOfClass:NSDictionary.class]
            ? _settings[@"automatic_route"] : nil;
        if (!route) {
            /* A worker that predates automatic_route still names its selection. */
            NSString* selected = [_settings[@"selected_provider"] isKindOfClass:NSString.class]
                ? _settings[@"selected_provider"] : @"";
            NSDictionary* active = selected.length ? _settings[@"profiles"][selected] : nil;
            route = @{@"provider": selected, @"model": active[@"model"] ?: @""};
        }
        NSString* routeText = @"";
        if (route[@"provider"] && [route[@"provider"] length]) {
            NSString* name = route[@"provider"];
            NSDictionary* active = _settings[@"profiles"][route[@"provider"]];
            NSArray* models = active[@"models"];
            for (NSDictionary* model in models)
                if ([model[@"id"] isEqual:route[@"model"]]) name = [NSString stringWithFormat:@"%@ / %@", route[@"provider"], model[@"name"] ?: model[@"id"]];
            if ([name isEqual:route[@"provider"]] && [route[@"model"] length])
                name = [NSString stringWithFormat:@"%@ / %@", route[@"provider"], route[@"model"]];
            routeText = [NSString stringWithFormat:ASTR(@"Automatic summaries use %@"), name];
        } else {
            routeText = ASTR(@"No provider is selected for automatic summaries");
        }
        NSTextField* routeLabel = [self text:routeText in:card2 x:CardPad y:y2 + 2 width:card2.frame.size.width - 2 * CardPad size:11 weight:NSFontWeightRegular color:AscoltoTheme.muted];
        routeLabel.identifier = @"automaticSummariesRoute";
        [routeLabel sizeToFit];
        y2 = NSMaxY(routeLabel.frame) + 12;

        top = [self closeCard:card2 at:y2] + 16;

        NSTextField* quietNote = [self text:ASTR(@"Only transcript text is sent. Audio stays on the Mac.") in:root x:PageMargin y:top width:PageWidth size:12.5 weight:NSFontWeightRegular color:AscoltoTheme.muted];
        top = NSMaxY(quietNote.frame) + 16;
        [self endPage:root bottom:MAX(top, 620)];
    } else {
        NSView* statusContainer = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 160, 32)];
        NSImageView* minus = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 8, 16, 16)];
        minus.image = [AscoltoTheme symbolNamed:@"minus.circle.fill" pointSize:15 weight:NSFontWeightSemibold];
        minus.contentTintColor = [AscoltoTheme toneInk:AscoltoToneOptional];
        [statusContainer addSubview:minus];

        NSTextField* connLabel = [self text:ASTR(@"Not connected") in:statusContainer x:22 y:8 width:130 size:14 weight:NSFontWeightMedium color:[AscoltoTheme toneInk:AscoltoToneOptional]];
        (void)connLabel;

        y = [self transcriptionRow:ASTR(@"Connection") note:nil detail:NULL control:statusContainer in:card1 y:y];
        [self rowRuleIn:card1 y:y];

        _secureKey = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(0, 0, 330, 32)];
        _plainKey = [[NSTextField alloc] initWithFrame:_secureKey.frame];
        _secureKey.placeholderString = ASTR(@"Paste your API key");
        _plainKey.placeholderString = _secureKey.placeholderString;
        _plainKey.hidden = YES;
        _secureKey.identifier = @"providerApiKeyField";
        _secureKey.accessibilityLabel = ASTR(@"API key");
        _secureKey.enabled = !_busy;
        y = [self transcriptionRow:ASTR(@"API key") note:ASTR(@"Saved in Keychain") detail:NULL control:_secureKey in:card1 y:y];

        CGFloat btnY = y + 16;
        AscoltoButton* getKey = [AscoltoButton title:ASTR(@"Get an API key ↗") style:AscoltoButtonStyleText target:self action:@selector(getAPIKey:)];
        getKey.frame = NSMakeRect(CardPad, btnY + 2, 180, 32);
        getKey.identifier = @"getApiKeyButton";
        getKey.accessibilityLabel = ASTR(@"Get an API key ↗");
        getKey.alignment = NSTextAlignmentLeft;
        [card1 addSubview:getKey];

        AscoltoButton* verifyBtn = [AscoltoButton title:ASTR(@"Verify and connect") style:AscoltoButtonStylePrimary target:self action:@selector(connectKey:)];
        /* The ChatGPT sign-in button stays the page's sign-in affordance on the
           OpenAI page, where this API-key card does not apply. */
        if (!openai) _connect = verifyBtn;
        verifyBtn.frame = NSMakeRect(card1.frame.size.width - CardPad - 156, btnY, 156, 36);
        verifyBtn.identifier = @"verifyAndConnectButton";
        verifyBtn.accessibilityLabel = ASTR(@"Verify and connect");
        verifyBtn.enabled = !_busy;
        [card1 addSubview:verifyBtn];

        top = [self closeCard:card1 at:btnY + 36 + 20] + 16;

        NSString* quietText = [NSString stringWithFormat:@"%@\n%@",
            ASTR(@"Summaries are optional: without a provider, calls are still transcribed."),
            ASTR(@"Only transcript text is sent. Audio stays on the Mac.")];
        NSTextField* quietNote = [self text:quietText in:root x:PageMargin y:top width:PageWidth size:12.5 weight:NSFontWeightRegular color:AscoltoTheme.muted];
        top = NSMaxY(quietNote.frame) + 16;
        [self endPage:root bottom:MAX(top, 620)];
    }
}

@end
