#import "calls.h"
#import "theme.h"
#import "strings.h"
#import "history.h"

/* Top-left origin so the list starts at the top of the scroll area. */
@interface AscoltoCallsDocument : NSView
@end
@implementation AscoltoCallsDocument
- (BOOL)isFlipped { return YES; }
@end

@interface AscoltoCallsBackground : NSView
@end
@implementation AscoltoCallsBackground
- (BOOL)isOpaque { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    [AscoltoTheme.surface setFill];
    NSRectFill(NSIntersectionRect(dirtyRect, self.bounds));
}
@end

@interface AscoltoCallRowView : NSView
@property (nonatomic, strong) AscoltoCallRecord* record;
@property (nonatomic, copy) void (^selection)(AscoltoCallRecord* record);
@property (nonatomic, assign) BOOL highlighted;
@end
@implementation AscoltoCallRowView
- (instancetype)initWithRecord:(AscoltoCallRecord*)record {
    self = [super initWithFrame:NSZeroRect];
    if (!self) return nil;
    _record = record;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.wantsLayer = YES;
    self.layer.cornerRadius = 12.0;
    NSTextField* date = [AscoltoTheme label:@"" font:[AscoltoTheme semiboldFontOfSize:10] color:AscoltoTheme.muted];
    NSDateFormatter* formatter = [NSDateFormatter new];
    formatter.dateStyle = NSDateFormatterShortStyle;
    formatter.timeStyle = NSDateFormatterShortStyle;
    date.stringValue = record.started ? [formatter stringFromDate:record.started] : @"—";
    NSTextField* title = [AscoltoTheme label:record.title font:[AscoltoTheme semiboldFontOfSize:14] color:AscoltoTheme.ink];
    title.maximumNumberOfLines = 2;
    title.lineBreakMode = NSLineBreakByTruncatingTail;
    title.cell.truncatesLastVisibleLine = YES;
    NSString* participants = record.participants == 1 ? ASTR(@"1 participant")
        : record.participants > 1 ? [NSString stringWithFormat:@"%@ %@", [record participantsText], ASTR(@"participants")]
        : @"—";
    NSTextField* meta = [AscoltoTheme label:[NSString stringWithFormat:@"%@ · %@", [record durationText], participants]
                                       font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    NSString* badge = record.recapPath.length ? ASTR(@"Recap ready") : record.translationPath.length ? ASTR(@"Translated") : record.transcriptPath.length ? ASTR(@"Transcribed") : ASTR(@"Audio only");
    AscoltoTone badgeTone = record.recapPath.length ? AscoltoToneSuccess : record.translationPath.length ? AscoltoToneSuccess : AscoltoToneNeutral;
    AscoltoStatusPill* pill = [AscoltoTheme statusPill:badge tone:badgeTone];
    [pill.widthAnchor constraintGreaterThanOrEqualToConstant:104].active = YES;

    NSStackView* text = [NSStackView stackViewWithViews:@[date, title, meta]];
    text.orientation = NSUserInterfaceLayoutOrientationVertical;
    text.alignment = NSLayoutAttributeLeading;
    text.spacing = 2;
    NSView* spacer = [[NSView alloc] initWithFrame:NSZeroRect];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView* row = [NSStackView stackViewWithViews:@[text, spacer, pill]];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.alignment = NSLayoutAttributeCenterY;
    row.spacing = 12;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:16],
        [row.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-16],
        [row.topAnchor constraintEqualToAnchor:self.topAnchor constant:12],
        [row.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-12],
    ]];
    NSClickGestureRecognizer* click = [[NSClickGestureRecognizer alloc] initWithTarget:self action:@selector(selected:)];
    [self addGestureRecognizer:click];
    return self;
}
- (void)selected:(id)sender {
    (void)sender;
    if (self.selection) self.selection(self.record);
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSBezierPath* path = [NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:12 yRadius:12];
    [[AscoltoTheme card] setFill];
    [path fill];
}
@end

@interface AscoltoCallsViewController () <NSSearchFieldDelegate>
@property (nonatomic, strong) NSStackView* listStack;
@property (nonatomic, strong) NSSearchField* search;
@property (nonatomic, strong) NSView* listContainer;
@property (nonatomic, strong) NSView* detailContainer;
@property (nonatomic, strong) NSView* emptyState;
@property (nonatomic, strong) NSTextField* hint;
@property (nonatomic, strong) NSButton* startButton;
@property (nonatomic, strong) NSArray<AscoltoCallRecord*>* calls;
@property (nonatomic, strong) AscoltoCallRecord* selected;
@property (nonatomic, assign) BOOL loading;
@property (nonatomic, assign) NSInteger detailTab;
@property (nonatomic, strong) NSNumber* detailCallID;
@end

@implementation AscoltoCallsViewController

- (instancetype)init {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    self.view = [[AscoltoCallsBackground alloc] initWithFrame:NSMakeRect(0, 0, 800, 700)];
    [self buildInterface];
    return self;
}

- (void)viewWillAppear {
    [super viewWillAppear];
    [self reload];
}

- (void)stopLoading {
    self.loading = NO;
}

- (void)buildInterface {
    NSStackView* layout = [[NSStackView alloc] initWithFrame:NSZeroRect];
    layout.orientation = NSUserInterfaceLayoutOrientationVertical;
    layout.alignment = NSLayoutAttributeLeading;
    layout.spacing = 12;
    layout.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:layout];
    [NSLayoutConstraint activateConstraints:@[
        [layout.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:24],
        [layout.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-24],
        [layout.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:20],
        [layout.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-20],
    ]];

    NSTextField* title = [AscoltoTheme label:ASTR(@"Calls") font:[AscoltoTheme semiboldFontOfSize:24] color:AscoltoTheme.ink];
    NSView* spacer = [[NSView alloc] initWithFrame:NSZeroRect];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    self.hint = [AscoltoTheme label:ASTR(@"Newest calls first. Search filters title, date and participants.") font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    NSStackView* header = [NSStackView stackViewWithViews:@[title, spacer]];
    header.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    [layout addArrangedSubview:header];
    [header.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;

    NSView* rule = [AscoltoTheme ruleView];
    [rule.heightAnchor constraintEqualToConstant:1].active = YES;
    [layout addArrangedSubview:rule];
    [rule.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;

    self.search = [[NSSearchField alloc] initWithFrame:NSZeroRect];
    self.search.placeholderString = ASTR(@"Search by title, date or participant");
    self.search.delegate = self;
    self.search.translatesAutoresizingMaskIntoConstraints = NO;
    [layout addArrangedSubview:self.search];
    [self.search.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
    [self.search.heightAnchor constraintEqualToConstant:32].active = YES;

    self.listContainer = [[NSView alloc] initWithFrame:NSZeroRect];
    self.listContainer.translatesAutoresizingMaskIntoConstraints = NO;
    self.detailContainer = [[NSView alloc] initWithFrame:NSZeroRect];
    self.detailContainer.translatesAutoresizingMaskIntoConstraints = NO;
    self.detailContainer.hidden = YES;
    [layout addArrangedSubview:self.listContainer];
    [layout addArrangedSubview:self.detailContainer];
    [self.listContainer.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
    [self.detailContainer.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
    [self.listContainer.heightAnchor constraintGreaterThanOrEqualToConstant:400].active = YES;

    /* Empty state */
    self.emptyState = [[NSView alloc] initWithFrame:NSZeroRect];
    self.emptyState.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField* emptyTitle = [AscoltoTheme label:ASTR(@"No calls yet") font:[AscoltoTheme semiboldFontOfSize:20] color:AscoltoTheme.ink];
    NSTextField* emptyBody = [AscoltoTheme label:ASTR(@"Ascolto is listening: your first call will appear here.") font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    self.startButton = [AscoltoButton title:ASTR(@"Start manually") style:AscoltoButtonStylePrimary target:self action:@selector(start:)];
    [self.startButton.heightAnchor constraintEqualToConstant:36].active = YES;
    [self.startButton.widthAnchor constraintEqualToConstant:180].active = YES;
    NSStackView* empty = [NSStackView stackViewWithViews:@[emptyTitle, emptyBody, self.startButton]];
    empty.orientation = NSUserInterfaceLayoutOrientationVertical;
    empty.alignment = NSLayoutAttributeLeading;
    empty.spacing = 10;
    empty.translatesAutoresizingMaskIntoConstraints = NO;
    [self.emptyState addSubview:empty];
    [NSLayoutConstraint activateConstraints:@[
        [empty.leadingAnchor constraintEqualToAnchor:self.emptyState.leadingAnchor],
        [empty.trailingAnchor constraintEqualToAnchor:self.emptyState.trailingAnchor],
        [empty.topAnchor constraintEqualToAnchor:self.emptyState.topAnchor constant:40],
        [self.emptyState.heightAnchor constraintGreaterThanOrEqualToConstant:220],
    ]];

    self.listStack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    self.listStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    self.listStack.alignment = NSLayoutAttributeLeading;
    self.listStack.spacing = 8;

    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.drawsBackground = NO;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    NSView* document = [[AscoltoCallsDocument alloc] initWithFrame:NSMakeRect(0, 0, 600, 400)];
    document.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.documentView = document;
    self.listStack.translatesAutoresizingMaskIntoConstraints = NO;
    [document addSubview:self.listStack];
    [NSLayoutConstraint activateConstraints:@[
        [self.listStack.leadingAnchor constraintEqualToAnchor:document.leadingAnchor],
        [self.listStack.trailingAnchor constraintEqualToAnchor:document.trailingAnchor],
        [self.listStack.topAnchor constraintEqualToAnchor:document.topAnchor],
        [self.listStack.bottomAnchor constraintEqualToAnchor:document.bottomAnchor],
        [document.widthAnchor constraintEqualToAnchor:scroll.contentView.widthAnchor],
    ]];
    [self.listContainer addSubview:scroll];
    [self.listContainer addSubview:self.emptyState];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:self.listContainer.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.listContainer.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:self.listContainer.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.listContainer.bottomAnchor],
        [self.emptyState.leadingAnchor constraintEqualToAnchor:self.listContainer.leadingAnchor],
        [self.emptyState.trailingAnchor constraintEqualToAnchor:self.listContainer.trailingAnchor],
        [self.emptyState.topAnchor constraintEqualToAnchor:self.listContainer.topAnchor],
    ]];
    [layout addArrangedSubview:self.hint];
    [self.hint.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
}

- (void)reload {
    NSDictionary* values = self.snapshot ? self.snapshot() : @{};
    NSString* config = values[@"configPath"];
    if (!config.length) { [self renderCalls:@[]]; return; }
    self.loading = YES;
    __weak AscoltoCallsViewController* weakSelf = self;
    AscoltoLoadRecentCalls(config, 200, ^(NSArray<AscoltoCallRecord*>* calls) {
        AscoltoCallsViewController* strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.loading) return;
        strongSelf.loading = NO;
        [strongSelf renderCalls:calls];
    });
}

- (NSArray<AscoltoCallRecord*>*)filtered {
    NSString* query = [self.search.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lowercaseString;
    if (!query.length) return self.calls ?: @[];
    NSMutableArray* result = [NSMutableArray array];
    NSDateFormatter* formatter = [NSDateFormatter new];
    formatter.dateStyle = NSDateFormatterMediumStyle;
    for (AscoltoCallRecord* call in self.calls ?: @[]) {
        NSString* haystack = [NSString stringWithFormat:@"%@ %@ %@", call.title ?: @"", call.started ? [formatter stringFromDate:call.started] : @"", call.snippet ?: @""].lowercaseString;
        if ([haystack containsString:query]) [result addObject:call];
    }
    return result;
}

- (void)renderCalls:(NSArray<AscoltoCallRecord*>*)calls {
    self.calls = calls;
    [self renderList];
}

- (void)renderList {
    for (NSView* view in self.listStack.arrangedSubviews.copy) {
        [self.listStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    NSArray<AscoltoCallRecord*>* visible = [self filtered];
    self.emptyState.hidden = visible.count > 0;
    self.hint.stringValue = visible.count ? [NSString stringWithFormat:@"%@", ASTR(@"Newest calls first. Search filters title, date and participants.")] : ASTR(@"Ascolto is listening: your first call will appear here.");
    self.listContainer.hidden = self.selected != nil;
    self.detailContainer.hidden = self.selected == nil;
    for (AscoltoCallRecord* call in visible) {
        AscoltoCallRowView* row = [[AscoltoCallRowView alloc] initWithRecord:call];
        __weak AscoltoCallsViewController* weakSelf = self;
        row.selection = ^(AscoltoCallRecord* record) {
            AscoltoCallsViewController* strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.selected = record;
            [strongSelf renderList];
            [strongSelf renderDetail];
        };
        [self.listStack addArrangedSubview:row];
        [row.widthAnchor constraintEqualToAnchor:self.listStack.widthAnchor].active = YES;
    }
}

- (void)controlTextDidChange:(NSNotification*)notification {
    (void)notification;
    [self renderList];
}

- (void)start:(id)sender {
    (void)sender;
    if (self.startRecording) self.startRecording();
}

- (NSString*)detailTextFor:(AscoltoCallRecord*)call tab:(NSInteger)tab {
    if (tab == 0) return AscoltoReadPreview(call.recapPath, 12000) ?: @"";
    if (tab == 1) return AscoltoReadPreview(call.transcriptPath, 12000) ?: @"";
    if (tab == 2) {
        NSString* markdown = call.translationPath.stringByDeletingPathExtension;
        markdown = [markdown stringByAppendingPathExtension:@"md"];
        return AscoltoReadPreview(markdown, 12000) ?: AscoltoReadPreview(call.translationPath, 12000) ?: @"";
    }
    return @"";
}

- (void)renderDetail {
    for (NSView* view in self.detailContainer.subviews.copy) [view removeFromSuperview];
    AscoltoCallRecord* call = self.selected;
    if (!call) return;
    NSStackView* layout = [[NSStackView alloc] initWithFrame:NSZeroRect];
    layout.orientation = NSUserInterfaceLayoutOrientationVertical;
    layout.alignment = NSLayoutAttributeLeading;
    layout.spacing = 10;
    layout.translatesAutoresizingMaskIntoConstraints = NO;
    [self.detailContainer addSubview:layout];
    [NSLayoutConstraint activateConstraints:@[
        [layout.leadingAnchor constraintEqualToAnchor:self.detailContainer.leadingAnchor],
        [layout.trailingAnchor constraintEqualToAnchor:self.detailContainer.trailingAnchor],
        [layout.topAnchor constraintEqualToAnchor:self.detailContainer.topAnchor],
        [layout.bottomAnchor constraintEqualToAnchor:self.detailContainer.bottomAnchor],
    ]];
    NSButton* back = [NSButton buttonWithTitle:@"‹  Calls" target:self action:@selector(back:)];
    back.bezelStyle = NSBezelStyleInline;
    back.contentTintColor = AscoltoTheme.accent;
    [layout addArrangedSubview:back];
    NSTextField* title = [AscoltoTheme label:call.title font:[AscoltoTheme semiboldFontOfSize:22] color:AscoltoTheme.ink];
    [layout addArrangedSubview:title];
    NSDateFormatter* formatter = [NSDateFormatter new];
    formatter.dateStyle = NSDateFormatterMediumStyle;
    formatter.timeStyle = NSDateFormatterShortStyle;
    NSTextField* meta = [AscoltoTheme label:[NSString stringWithFormat:@"%@ · %@ · %@", call.started ? [formatter stringFromDate:call.started] : @"—", [call durationText], call.transcriptPath.lastPathComponent ?: @""] font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
    [layout addArrangedSubview:meta];

    NSSegmentedControl* tabs = [NSSegmentedControl segmentedControlWithLabels:@[ASTR(@"Recap"), @"Transcript", ASTR(@"Live translation"), ASTR(@"Activity & diagnostics")] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(changeTab:)];
    if (![self.detailCallID isEqualToNumber:@(call.sessionID)]) {
        self.detailCallID = @(call.sessionID);
        self.detailTab = call.recapPath.length ? 0 : 1;
    }
    tabs.selectedSegment = self.detailTab;
    [layout addArrangedSubview:tabs];

    NSTextView* preview = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 600, 320)];
    preview.editable = NO;
    preview.drawsBackground = NO;
    preview.font = [AscoltoTheme bodyFont];
    preview.textColor = AscoltoTheme.ink;
    preview.string = [self detailTextFor:call tab:self.detailTab] ?: @"";
    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.hasVerticalScroller = YES;
    scroll.drawsBackground = NO;
    scroll.documentView = preview;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [layout addArrangedSubview:scroll];
    [scroll.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
    [scroll.heightAnchor constraintGreaterThanOrEqualToConstant:300].active = YES;

    NSString* path = self.detailTab == 0 ? call.recapPath : self.detailTab == 1 ? call.transcriptPath : call.translationPath;
    NSView* spacer = [[NSView alloc] initWithFrame:NSZeroRect];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSButton* open = [NSButton buttonWithTitle:ASTR(@"Open transcript") target:self action:@selector(openSelected:)];
    open.bezelStyle = NSBezelStyleRounded;
    open.enabled = path.length > 0;
    NSButton* activity = [NSButton buttonWithTitle:ASTR(@"Activity & diagnostics") target:self action:@selector(activity:)];
    activity.bezelStyle = NSBezelStyleRounded;
    NSButton* folder = [NSButton buttonWithTitle:@"Show folder" target:self action:@selector(openFolder:)];
    folder.bezelStyle = NSBezelStyleRounded;
    NSStackView* actions = [NSStackView stackViewWithViews:@[open, folder, activity, spacer]];
    actions.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    actions.spacing = 8;
    [layout addArrangedSubview:actions];
    [actions.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
    [layout.widthAnchor constraintEqualToAnchor:self.detailContainer.widthAnchor].active = YES;
}

- (void)changeTab:(NSSegmentedControl*)sender {
    if (!self.selected) return;
    self.detailTab = sender.selectedSegment;
    [self renderDetail];
}

- (void)back:(id)sender {
    (void)sender;
    self.selected = nil;
    self.detailCallID = nil;
    [self renderList];
}

- (void)openSelected:(id)sender {
    (void)sender;
    if (!self.selected) return;
    NSInteger tab = self.detailTab;
    NSString* path = tab == 0 ? self.selected.recapPath : tab == 1 ? self.selected.transcriptPath : self.selected.translationPath;
    if (path.length && self.openPath) self.openPath(path);
}

- (void)openFolder:(id)sender {
    (void)sender;
    if (self.selected.folderPath.length && self.openPath) self.openPath(self.selected.folderPath);
}

- (void)activity:(id)sender {
    (void)sender;
    if (self.openActivity) self.openActivity();
}

@end
