/* Transcript images and manual corrections of the call detail. Included by
 * calls.m inside the controller's implementation. */

#pragma mark - Images in the transcript

- (NSString*)configPath {
    return self.snapshot ? self.snapshot()[@"configPath"] : nil;
}

- (AscoltoImageRowView*)imageRowFor:(AscoltoCallImage*)image editable:(BOOL)editable {
    return [[AscoltoImageRowView alloc] initWithImage:image time:ascolto_turn_time(image.offsetMS)
                                             editable:editable target:self];
}

/* Images at or before offsetMS that are not shown yet, in order. */
- (NSView*)appendImagesUpTo:(int64_t)offsetMS from:(NSUInteger*)next toStack:(NSStackView*)stack
                      after:(NSView*)previous editable:(BOOL)editable {
    NSArray<AscoltoCallImage*>* images = self.detail.images ?: @[];
    while (*next < images.count && images[*next].offsetMS <= offsetMS) {
        AscoltoImageRowView* row = [self imageRowFor:images[*next] editable:editable];
        if (previous) [stack setCustomSpacing:6 afterView:previous];
        [stack addArrangedSubview:row];
        [stack.widthAnchor constraintEqualToAnchor:row.widthAnchor].active = YES;
        previous = row;
        (*next)++;
    }
    return previous;
}

/* The call's timeline length: where an image dropped after the last turn goes. */
- (int64_t)callEndOffset {
    AscoltoCallRecord* call = self.selected;
    int64_t end = 0;
    if (call.started && call.ended) end = (int64_t)([call.ended timeIntervalSinceDate:call.started] * 1000.0);
    else if (call.started) end = (int64_t)(-call.started.timeIntervalSinceNow * 1000.0);
    for (AscoltoCallTurn* turn in self.detail.turns) end = MAX(end, turn.endMS);
    return MAX(0, end);
}

- (void)previewImage:(AscoltoCallImage*)image {
    if (!image.path.length) return;
    if (self.previewImageHandler) { self.previewImageHandler(image.path); return; }
    self.previewURL = [NSURL fileURLWithPath:image.path];
    QLPreviewPanel* panel = [QLPreviewPanel sharedPreviewPanel];
    panel.dataSource = self;
    [panel reloadData];
    [panel makeKeyAndOrderFront:nil];
}

- (NSInteger)numberOfPreviewItemsInPreviewPanel:(QLPreviewPanel*)panel {
    (void)panel;
    return self.previewURL ? 1 : 0;
}

- (id<QLPreviewItem>)previewPanel:(QLPreviewPanel*)panel previewItemAtIndex:(NSInteger)index {
    (void)panel; (void)index;
    return self.previewURL;
}

/* A confirmation card over the window, like the call delete one. */
- (void)showConfirmation:(NSString*)question body:(NSString*)text action:(NSString*)actionTitle
              identifier:(NSString*)identifier handler:(void (^)(void))handler {
    [self dismissConfirmation];
    NSView* host = self.view.window.contentView ?: self.view;
    AscoltoFillView* veil = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    veil.identifier = identifier;
    veil.fillColor = [AscoltoTheme.ink colorWithAlphaComponent:0.35];
    veil.accessibilityRole = NSAccessibilityGroupRole;
    veil.accessibilityLabel = question;
    veil.translatesAutoresizingMaskIntoConstraints = NO;
    [host addSubview:veil];
    AscoltoFillView* card = [[AscoltoFillView alloc] initWithFrame:NSZeroRect];
    card.fillColor = AscoltoTheme.card;
    card.cornerRadius = 14;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [veil addSubview:card];
    NSTextField* heading = [AscoltoTheme label:question font:[AscoltoTheme semiboldFontOfSize:17] color:AscoltoTheme.ink];
    heading.maximumNumberOfLines = 2;
    heading.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField* body = [AscoltoTheme label:text font:[NSFont systemFontOfSize:13 weight:NSFontWeightRegular] color:AscoltoTheme.muted];
    body.maximumNumberOfLines = 0;
    body.translatesAutoresizingMaskIntoConstraints = NO;
    AscoltoButton* cancel = [AscoltoButton title:ASTR(@"Cancel") style:AscoltoButtonStylePlain target:self action:@selector(cancelConfirmation:)];
    cancel.identifier = [identifier stringByAppendingString:@"Cancel"];
    AscoltoDestructiveButton* confirm = [AscoltoDestructiveButton title:actionTitle target:self action:@selector(acceptConfirmation:)];
    confirm.identifier = [identifier stringByAppendingString:@"Confirm"];
    confirm.accessibilityLabel = actionTitle;
    NSView* gap = [[NSView alloc] initWithFrame:NSZeroRect];
    [gap setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView* buttons = [NSStackView stackViewWithViews:@[gap, cancel, confirm]];
    buttons.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    buttons.spacing = 12;
    buttons.translatesAutoresizingMaskIntoConstraints = NO;
    for (NSView* view in @[heading, body, buttons]) [card addSubview:view];
    [NSLayoutConstraint activateConstraints:@[
        [veil.leadingAnchor constraintEqualToAnchor:host.leadingAnchor],
        [veil.trailingAnchor constraintEqualToAnchor:host.trailingAnchor],
        [veil.topAnchor constraintEqualToAnchor:host.topAnchor],
        [veil.bottomAnchor constraintEqualToAnchor:host.bottomAnchor],
        [card.centerXAnchor constraintEqualToAnchor:veil.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:veil.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:420],
        [heading.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:24],
        [heading.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-24],
        [heading.topAnchor constraintEqualToAnchor:card.topAnchor constant:23],
        [body.leadingAnchor constraintEqualToAnchor:heading.leadingAnchor],
        [body.trailingAnchor constraintEqualToAnchor:heading.trailingAnchor],
        [body.topAnchor constraintEqualToAnchor:heading.bottomAnchor constant:11],
        [buttons.leadingAnchor constraintEqualToAnchor:heading.leadingAnchor],
        [buttons.trailingAnchor constraintEqualToAnchor:heading.trailingAnchor],
        [buttons.topAnchor constraintEqualToAnchor:body.bottomAnchor constant:26],
        [buttons.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-21],
        [cancel.widthAnchor constraintGreaterThanOrEqualToConstant:94],
        [cancel.heightAnchor constraintEqualToConstant:40],
        [confirm.widthAnchor constraintGreaterThanOrEqualToConstant:110],
        [confirm.heightAnchor constraintEqualToConstant:40],
    ]];
    self.confirmationOverlay = veil;
    self.confirmationHandler = handler;
    [self.view.window makeFirstResponder:cancel];
}

- (void)dismissConfirmation {
    [self.confirmationOverlay removeFromSuperview];
    self.confirmationOverlay = nil;
    self.confirmationHandler = nil;
}

- (void)cancelConfirmation:(id)sender {
    (void)sender;
    [self dismissConfirmation];
}

- (void)acceptConfirmation:(id)sender {
    (void)sender;
    void (^handler)(void) = self.confirmationHandler;
    [self dismissConfirmation];
    if (handler) handler();
}

- (void)confirmRemoveImage:(AscoltoCallImage*)image {
    if (!image) return;
    __weak AscoltoCallsViewController* weakSelf = self;
    [self showConfirmation:ASTR(@"Remove this image from the call?")
                      body:ASTR(@"The call's copy is deleted. Your original file stays where it is.")
                    action:ASTR(@"Remove") identifier:@"imageRemoveConfirmation" handler:^{
        [weakSelf removeImage:image];
    }];
}

- (void)removeImage:(AscoltoCallImage*)image {
    AscoltoCallRecord* call = self.selected;
    __weak AscoltoCallsViewController* weakSelf = self;
    AscoltoRemoveCallImage([self configPath], image.imageID, ^(BOOL removed) {
        AscoltoCallsViewController* strongSelf = weakSelf;
        if (!strongSelf || strongSelf.selected.sessionID != call.sessionID) return;
        if (!removed) {
            strongSelf.actionMessage = ASTR(@"The image could not be removed.");
            [strongSelf renderDetail];
            return;
        }
        [strongSelf loadDetailFor:call];
    });
}

/* A new image of the shown call reloads its detail, so it appears at once. */
- (void)callImagesChanged:(NSNotification*)notification {
    NSNumber* session = notification.userInfo[@"sessionID"];
    AscoltoCallRecord* call = self.selected;
    if (call && session.longLongValue == call.sessionID) [self loadDetailFor:call];
}

#pragma mark - Dropping and pasting images

- (void)acceptImageDropsIn:(NSScrollView*)scroll {
    AscoltoCallsDocument* document = (AscoltoCallsDocument*)scroll.documentView;
    if (![document isKindOfClass:AscoltoCallsDocument.class]) return;
    document.dropTarget = self;
    [document registerForDraggedTypes:@[NSPasteboardTypeFileURL, AscoltoCallImagePasteboardType]];
}

- (BOOL)transcriptAcceptsImages {
    return self.selected && self.detailTab == 1 && self.transcriptStack;
}

/* Rows the placeholder can sit between: turns and images, in stack order. */
- (NSArray<NSView*>*)transcriptContentRows {
    NSMutableArray<NSView*>* rows = [NSMutableArray array];
    for (NSView* view in self.transcriptStack.arrangedSubviews)
        if ([view isKindOfClass:AscoltoTurnView.class] || [view isKindOfClass:AscoltoImageRowView.class]) [rows addObject:view];
    return rows;
}

/* The row the drop lands before, or nil for after the last one. */
- (NSView*)transcriptRowBeforePoint:(NSPoint)windowPoint {
    for (NSView* row in [self transcriptContentRows]) {
        if (row.hidden) continue;
        NSRect frame = [row convertRect:row.bounds toView:nil];
        if (windowPoint.y > NSMidY(frame)) return row;
    }
    return nil;
}

- (int64_t)offsetBeforeRow:(NSView*)row {
    if ([row isKindOfClass:AscoltoTurnView.class]) return ((AscoltoTurnView*)row).startMS;
    if ([row isKindOfClass:AscoltoImageRowView.class]) return ((AscoltoImageRowView*)row).image.offsetMS;
    return [self callEndOffset];
}

- (void)showDropPlaceholderBefore:(NSView*)row {
    NSStackView* stack = self.transcriptStack;
    if (!stack) return;
    if (self.dropPlaceholder && self.dropPlaceholderRow == row && self.dropPlaceholder.superview) return;
    [self.dropPlaceholder removeFromSuperview];
    AscoltoDropPlaceholder* placeholder = [[AscoltoDropPlaceholder alloc] initWithFrame:NSZeroRect];
    placeholder.identifier = @"imageDropPlaceholder";
    placeholder.translatesAutoresizingMaskIntoConstraints = NO;
    NSUInteger index = row ? [stack.arrangedSubviews indexOfObject:row] : stack.arrangedSubviews.count;
    if (index == NSNotFound) index = stack.arrangedSubviews.count;
    [stack insertArrangedSubview:placeholder atIndex:index];
    [placeholder.heightAnchor constraintEqualToConstant:72].active = YES;
    [stack.widthAnchor constraintEqualToAnchor:placeholder.widthAnchor].active = YES;
    self.dropPlaceholder = placeholder;
    self.dropPlaceholderRow = row;
}

- (void)endTranscriptDrop {
    [self.dropPlaceholder removeFromSuperview];
    self.dropPlaceholder = nil;
    self.dropPlaceholderRow = nil;
}

static BOOL url_is_movie(NSURL* url) {
    UTType* type = nil;
    [url getResourceValue:&type forKey:NSURLContentTypeKey error:NULL];
    return type && ([type conformsToType:UTTypeMovie] || [type conformsToType:UTTypeAudiovisualContent]);
}

static BOOL url_is_image(NSURL* url) {
    UTType* type = nil;
    [url getResourceValue:&type forKey:NSURLContentTypeKey error:NULL];
    return type && [type conformsToType:UTTypeImage];
}

/* When the picture was taken: its content date (EXIF for a photo), else the
 * file's creation date. */
static NSDate* image_capture_date(NSURL* url) {
    NSMetadataItem* item = [[NSMetadataItem alloc] initWithURL:url];
    NSDate* date = [item valueForAttribute:(NSString*)kMDItemContentCreationDate];
    if (!date) [url getResourceValue:&date forKey:NSURLCreationDateKey error:NULL];
    return date;
}

- (NSDragOperation)transcriptDraggingUpdated:(id<NSDraggingInfo>)info {
    if (![self transcriptAcceptsImages]) return NSDragOperationNone;
    NSPasteboard* pasteboard = info.draggingPasteboard;
    BOOL internal = [pasteboard.types containsObject:AscoltoCallImagePasteboardType];
    if (!internal && ![pasteboard canReadObjectForClasses:@[NSURL.class]
                                                  options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}])
        return NSDragOperationNone;
    if (!internal && [self isRecordingCall:self.selected]) return NSDragOperationNone;
    [self showDropPlaceholderBefore:[self transcriptRowBeforePoint:info.draggingLocation]];
    return internal ? NSDragOperationMove : NSDragOperationCopy;
}

- (void)transcriptDraggingExited {
    [self endTranscriptDrop];
}

- (BOOL)transcriptPerformDrag:(id<NSDraggingInfo>)info {
    NSView* row = self.dropPlaceholder ? self.dropPlaceholderRow : [self transcriptRowBeforePoint:info.draggingLocation];
    int64_t dropOffset = [self offsetBeforeRow:row];
    [self endTranscriptDrop];
    NSPasteboard* pasteboard = info.draggingPasteboard;
    NSString* moved = [pasteboard stringForType:AscoltoCallImagePasteboardType];
    if (moved.length) {
        [self moveImage:moved.longLongValue to:dropOffset];
        return YES;
    }
    NSArray<NSURL*>* urls = [pasteboard readObjectsForClasses:@[NSURL.class]
                                                      options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    return [self addImageFiles:urls dropOffset:dropOffset source:@"dropped"];
}

- (void)moveImage:(int64_t)imageID to:(int64_t)offsetMS {
    AscoltoCallRecord* call = self.selected;
    __weak AscoltoCallsViewController* weakSelf = self;
    AscoltoMoveCallImage([self configPath], imageID, offsetMS, ^(BOOL saved) {
        AscoltoCallsViewController* strongSelf = weakSelf;
        if (!strongSelf || strongSelf.selected.sessionID != call.sessionID) return;
        if (!saved) strongSelf.actionMessage = ASTR(@"The image could not be moved.");
        [strongSelf loadDetailFor:call];
    });
}

/* Images whose time falls inside the call go to that time, the others to
 * where they were dropped. Videos are refused with a short message. */
- (BOOL)addImageFiles:(NSArray<NSURL*>*)urls dropOffset:(int64_t)dropOffset source:(NSString*)source {
    AscoltoCallRecord* call = self.selected;
    if (!call || !urls.count) return NO;
    NSString* config = [self configPath];
    int64_t end = [self callEndOffset];
    NSInteger rejected = 0;
    NSMutableArray<NSArray*>* accepted = [NSMutableArray array];
    for (NSURL* url in urls) {
        if (url_is_movie(url) || !url_is_image(url)) { rejected++; continue; }
        NSDate* date = image_capture_date(url);
        int64_t offset = dropOffset;
        if (date && call.started) {
            int64_t candidate = (int64_t)([date timeIntervalSinceDate:call.started] * 1000.0);
            if (candidate >= 0 && candidate <= end) offset = candidate;
        }
        [accepted addObject:@[url.path, @(offset), date ?: (id)NSNull.null]];
    }
    [self clearActionMessage];
    if (rejected) [self showTransientMessage:ASTR(@"Videos and other files can't be added, only images.")];
    if (!accepted.count) return NO;
    __block NSUInteger pending = accepted.count;
    __weak AscoltoCallsViewController* weakSelf = self;
    for (NSArray* entry in accepted) {
        NSDate* date = [entry[2] isKindOfClass:NSDate.class] ? entry[2] : nil;
        AscoltoAddCallImage(config, call.sessionID, entry[0], [entry[1] longLongValue], source, date, ^(int64_t imageID) {
            AscoltoCallsViewController* strongSelf = weakSelf;
            if (!strongSelf) return;
            if (!imageID) strongSelf.actionMessage = ASTR(@"An image could not be added.");
            if (--pending == 0 && strongSelf.selected.sessionID == call.sessionID) [strongSelf loadDetailFor:call];
        });
    }
    return YES;
}

/* ⌘V in the call's transcript: the clipboard image at the moment it was
 * copied during the call, else at the player position. */
- (BOOL)pasteImageFromPasteboard:(NSPasteboard*)pasteboard {
    if (![self transcriptAcceptsImages] || !pasteboard) return NO;
    AscoltoCallRecord* call = self.selected;
    int64_t fallback = self.player ? (int64_t)(self.player.position * 1000.0) : 0;
    NSArray<NSURL*>* files = [pasteboard readObjectsForClasses:@[NSURL.class]
                                                       options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (files.count) return [self addImageFiles:files dropOffset:fallback source:@"pasted"];
    NSData* png = [pasteboard dataForType:NSPasteboardTypePNG];
    if (!png) {
        NSData* tiff = [pasteboard dataForType:NSPasteboardTypeTIFF];
        png = tiff ? [[NSBitmapImageRep imageRepWithData:tiff] representationUsingType:NSBitmapImageFileTypePNG properties:@{}] : nil;
    }
    if (!png.length) return NO;
    NSDate* copied = AscoltoClipboardChangeDate(pasteboard.changeCount);
    int64_t offset = fallback;
    if (copied && call.started) {
        int64_t candidate = (int64_t)([copied timeIntervalSinceDate:call.started] * 1000.0);
        if (candidate >= 0 && candidate <= [self callEndOffset]) offset = candidate;
    }
    NSString* folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString* path = [folder stringByAppendingPathComponent:@"Pasted image.png"];
    if (![png writeToFile:path atomically:YES]) return NO;
    __weak AscoltoCallsViewController* weakSelf = self;
    AscoltoAddCallImage([self configPath], call.sessionID, path, offset, @"pasted", copied, ^(int64_t imageID) {
        [NSFileManager.defaultManager removeItemAtPath:folder error:NULL];
        AscoltoCallsViewController* strongSelf = weakSelf;
        if (!strongSelf || strongSelf.selected.sessionID != call.sessionID) return;
        if (!imageID) strongSelf.actionMessage = ASTR(@"An image could not be added.");
        [strongSelf loadDetailFor:call];
    });
    return YES;
}

/* ⌘V reaches the transcript through a local key monitor: the menu bar app has
 * no Edit menu, and text fields keep their own paste. */
- (void)installPasteMonitor {
    if (self.pasteMonitor) return;
    __weak AscoltoCallsViewController* weakSelf = self;
    self.pasteMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent*(NSEvent* event) {
        AscoltoCallsViewController* strongSelf = weakSelf;
        if (!strongSelf || event.window != strongSelf.view.window) return event;
        NSEventModifierFlags flags = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
        if (flags != NSEventModifierFlagCommand || ![event.charactersIgnoringModifiers isEqualToString:@"v"]) return event;
        if ([event.window.firstResponder isKindOfClass:NSText.class]) return event;
        return [strongSelf pasteImageFromPasteboard:NSPasteboard.generalPasteboard] ? nil : event;
    }];
}

#pragma mark - Manual corrections

- (BOOL)turnsEditable {
    return self.selected && ![self isRecordingCall:self.selected];
}

- (AscoltoCallTurn*)turnAtIndex:(NSInteger)index {
    NSArray<AscoltoCallTurn*>* turns = self.detail.turns ?: @[];
    return index >= 0 && index < (NSInteger)turns.count ? turns[(NSUInteger)index] : nil;
}

/* "Ultima modifica: Tu · 3 dic 16:40" for the corrected mark. */
- (NSString*)lastEditText:(AscoltoCallTurn*)turn {
    NSString* author = [turn.lastEditAuthor isEqual:@"user"] ? ASTR(@"You")
        : [self transcriptionModelName:turn.lastEditAuthor] ?: turn.lastEditAuthor ?: @"";
    return [NSString stringWithFormat:ASTR(@"Last change: %@ · %@"), author, [self dayAndTime:turn.lastEditDate]];
}

- (NSMenu*)contextMenuForTurnRow:(AscoltoTurnView*)row {
    AscoltoCallTurn* turn = [self turnAtIndex:row.turnIndex];
    if (!turn || !turn.utteranceID || ![self turnsEditable]) return nil;
    NSMenu* menu = [[NSMenu alloc] initWithTitle:@""];
    NSMenuItem* edit = [menu addItemWithTitle:ASTR(@"Correct") action:@selector(beginTurnEditFromMenu:) keyEquivalent:@""];
    edit.target = self;
    edit.tag = row.turnIndex;
    NSMenuItem* move = [menu addItemWithTitle:ASTR(@"Move to speaker") action:nil keyEquivalent:@""];
    move.submenu = [self speakerMenuForTurn:turn index:row.turnIndex];
    [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem* history = [menu addItemWithTitle:ASTR(@"History…") action:@selector(showTurnHistory:) keyEquivalent:@""];
    history.target = self;
    history.tag = row.turnIndex;
    history.enabled = turn.lastEditAuthor != nil;
    if (turn.corrected) {
        NSMenuItem* restore = [menu addItemWithTitle:ASTR(@"Restore original") action:@selector(restoreOriginal:) keyEquivalent:@""];
        restore.target = self;
        restore.tag = row.turnIndex;
    }
    menu.autoenablesItems = NO;
    return menu;
}

/* The other speakers of the turn's channel, then a new one. */
- (NSArray<NSString*>*)otherSpeakersForTurn:(AscoltoCallTurn*)turn {
    NSMutableArray<NSString*>* labels = [NSMutableArray array];
    NSArray<NSString*>* all = self.detail.speakerLabels ?: @[];
    NSArray<NSString*>* channels = self.detail.speakerChannels ?: @[];
    for (NSUInteger index = 0; index < all.count && index < channels.count; index++)
        if ([channels[index] isEqual:turn.channel] && ![all[index] isEqual:turn.speakerLabel]) [labels addObject:all[index]];
    return labels;
}

- (NSMenu*)speakerMenuForTurn:(AscoltoCallTurn*)turn index:(NSInteger)index {
    NSMenu* menu = [[NSMenu alloc] initWithTitle:@""];
    for (NSString* label in [self otherSpeakersForTurn:turn]) {
        NSMenuItem* item = [menu addItemWithTitle:AscoltoSpeakerName(label) action:@selector(moveTurnToSpeaker:) keyEquivalent:@""];
        item.target = self;
        item.tag = index;
        item.representedObject = label;
    }
    if (menu.numberOfItems) [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem* fresh = [menu addItemWithTitle:ASTR(@"New speaker") action:@selector(moveTurnToSpeaker:) keyEquivalent:@""];
    fresh.target = self;
    fresh.tag = index;
    fresh.representedObject = @"";
    return menu;
}

- (void)moveTurnToSpeaker:(id)sender {
    NSInteger index = [sender tag];
    NSString* label = [sender isKindOfClass:NSMenuItem.class] ? [sender representedObject]
        : [sender respondsToSelector:@selector(identifier)] ? [[sender identifier] stringByReplacingOccurrencesOfString:@"turnMove:" withString:@""] : nil;
    AscoltoCallTurn* turn = [self turnAtIndex:index];
    if (!turn.utteranceID) return;
    [self dismissSpeakerEditor];
    AscoltoCallRecord* call = self.selected;
    __weak AscoltoCallsViewController* weakSelf = self;
    AscoltoMoveTurnSpeaker([self configPath], turn.utteranceID, label, ^(BOOL saved, NSString* createdLabel) {
        (void)createdLabel;
        AscoltoCallsViewController* strongSelf = weakSelf;
        if (!strongSelf || strongSelf.selected.sessionID != call.sessionID) return;
        if (!saved) strongSelf.actionMessage = ASTR(@"The turn could not be moved.");
        [strongSelf loadDetailFor:call];
    });
}

- (void)beginTurnEditFromMenu:(NSMenuItem*)sender {
    [self beginEditingTurnAtIndex:sender.tag atPoint:NSZeroPoint];
}

- (void)turnDoubleClicked:(NSClickGestureRecognizer*)gesture {
    if (![gesture.view isKindOfClass:AscoltoTurnView.class]) return;
    AscoltoTurnView* row = (AscoltoTurnView*)gesture.view;
    [self beginEditingTurnAtIndex:row.turnIndex atPoint:[gesture locationInView:nil]];
}

/* The turn's words become an editor in place, the caret where the user
 * double-clicked. Return saves, Shift-Return breaks the line, Escape leaves
 * the archive alone, and leaving the field saves. */
- (void)beginEditingTurnAtIndex:(NSInteger)index atPoint:(NSPoint)windowPoint {
    if (![self turnsEditable]) return;
    AscoltoCallTurn* turn = [self turnAtIndex:index];
    if (!turn.utteranceID || index >= (NSInteger)self.turnViews.count) return;
    [self finishTurnEdit:YES];
    AscoltoTurnView* row = self.turnViews[(NSUInteger)index];
    NSTextField* body = row.bodyField;
    if (!body) return;
    NSTextView* editor = [[NSTextView alloc] initWithFrame:body.frame];
    editor.identifier = @"turnEditor";
    editor.string = turn.text ?: @"";
    editor.font = body.font;
    editor.textColor = AscoltoTheme.ink;
    editor.drawsBackground = YES;
    editor.backgroundColor = AscoltoTheme.card;
    editor.richText = NO;
    editor.allowsUndo = YES;
    editor.textContainerInset = NSMakeSize(0, 0);
    editor.textContainer.lineFragmentPadding = 2;
    editor.wantsLayer = YES;
    editor.layer.borderColor = AscoltoTheme.accent.CGColor;
    editor.layer.borderWidth = 1.5;
    editor.layer.cornerRadius = 6;
    editor.delegate = self;
    editor.accessibilityLabel = ASTR(@"Correct");
    editor.translatesAutoresizingMaskIntoConstraints = NO;
    editor.verticallyResizable = YES;
    editor.horizontallyResizable = NO;
    [row addSubview:editor];
    NSLayoutConstraint* height = [editor.heightAnchor constraintGreaterThanOrEqualToAnchor:body.heightAnchor];
    [NSLayoutConstraint activateConstraints:@[
        [editor.leadingAnchor constraintEqualToAnchor:body.leadingAnchor constant:-4],
        [editor.trailingAnchor constraintEqualToAnchor:body.trailingAnchor constant:4],
        [editor.topAnchor constraintEqualToAnchor:body.topAnchor constant:-2],
        height,
    ]];
    body.alphaValue = 0;
    self.turnEditor = editor;
    self.editingTurnIndex = index;
    [self.view.window makeFirstResponder:editor];
    [row layoutSubtreeIfNeeded];
    NSUInteger caret = editor.string.length;
    if (!NSEqualPoints(windowPoint, NSZeroPoint)) {
        NSPoint local = [editor convertPoint:windowPoint fromView:nil];
        NSUInteger found = [editor characterIndexForInsertionAtPoint:local];
        if (found != NSNotFound && found <= editor.string.length) caret = found;
    }
    editor.selectedRange = NSMakeRange(caret, 0);
}

- (BOOL)textView:(NSTextView*)textView doCommandBySelector:(SEL)command {
    if (textView != self.turnEditor) return NO;
    if (command == @selector(insertNewline:)) {
        if (NSApp.currentEvent.modifierFlags & NSEventModifierFlagShift) {
            [textView insertText:@"\n" replacementRange:textView.selectedRange];
            return YES;
        }
        [self finishTurnEdit:YES];
        return YES;
    }
    if (command == @selector(cancelOperation:)) {
        [self finishTurnEdit:NO];
        return YES;
    }
    return NO;
}

- (void)textDidEndEditing:(NSNotification*)notification {
    if (notification.object == self.turnEditor) [self finishTurnEdit:YES];
}

/* An unchanged or empty text leaves the turn as it was. */
- (void)finishTurnEdit:(BOOL)save {
    NSTextView* editor = self.turnEditor;
    if (!editor) return;
    NSInteger index = self.editingTurnIndex;
    self.turnEditor = nil;
    NSString* text = [editor.string stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    AscoltoTurnView* row = index >= 0 && index < (NSInteger)self.turnViews.count ? self.turnViews[(NSUInteger)index] : nil;
    row.bodyField.alphaValue = 1;
    editor.delegate = nil;
    [editor removeFromSuperview];
    AscoltoCallTurn* turn = [self turnAtIndex:index];
    if (!save || !turn || !text.length || [text isEqual:turn.text]) return;
    row.bodyField.stringValue = text;
    AscoltoCallRecord* call = self.selected;
    __weak AscoltoCallsViewController* weakSelf = self;
    AscoltoCorrectTurnText([self configPath], turn.utteranceID, text, ^(BOOL saved) {
        AscoltoCallsViewController* strongSelf = weakSelf;
        if (!strongSelf || strongSelf.selected.sessionID != call.sessionID) return;
        if (!saved) strongSelf.actionMessage = ASTR(@"The correction could not be saved.");
        [strongSelf loadDetailFor:call];
    });
}

- (void)restoreOriginal:(NSMenuItem*)sender {
    AscoltoCallTurn* turn = [self turnAtIndex:sender.tag];
    if (!turn.utteranceID) return;
    AscoltoCallRecord* call = self.selected;
    NSString* config = [self configPath];
    __weak AscoltoCallsViewController* weakSelf = self;
    AscoltoLoadTurnHistory(config, turn.utteranceID, nil, ^(NSArray<AscoltoTurnEdit*>* edits) {
        NSString* text = nil;
        NSString* speaker = nil;
        for (AscoltoTurnEdit* edit in edits) {
            if ([edit.field isEqual:@"text"] && !text) text = edit.value;
            if ([edit.field isEqual:@"speaker"] && !speaker) speaker = edit.value;
        }
        [weakSelf applyTurnText:text speaker:speaker turn:turn call:call];
    });
}

/* A restore is one more correction toward an earlier value. */
- (void)applyTurnText:(NSString*)text speaker:(NSString*)speaker turn:(AscoltoCallTurn*)turn call:(AscoltoCallRecord*)call {
    NSString* config = [self configPath];
    __weak AscoltoCallsViewController* weakSelf = self;
    void (^reload)(void) = ^{
        AscoltoCallsViewController* strongSelf = weakSelf;
        if (strongSelf && strongSelf.selected.sessionID == call.sessionID) [strongSelf loadDetailFor:call];
    };
    void (^moveSpeaker)(void) = ^{
        if (speaker.length && ![speaker isEqual:turn.speakerLabel])
            AscoltoMoveTurnSpeaker(config, turn.utteranceID, speaker, ^(BOOL saved, NSString* created) { (void)saved; (void)created; reload(); });
        else reload();
    };
    if (text.length && ![text isEqual:turn.text])
        AscoltoCorrectTurnText(config, turn.utteranceID, text, ^(BOOL saved) { (void)saved; moveSpeaker(); });
    else moveSpeaker();
}

#pragma mark - Correction history

- (void)showTurnHistory:(NSMenuItem*)sender {
    NSInteger index = sender.tag;
    AscoltoCallTurn* turn = [self turnAtIndex:index];
    if (!turn.utteranceID || index >= (NSInteger)self.turnViews.count) return;
    NSString* model = self.detail.transcriptionModelID.length ? self.detail.transcriptionModelID : ASTR(@"Transcription model");
    __weak AscoltoCallsViewController* weakSelf = self;
    AscoltoLoadTurnHistory([self configPath], turn.utteranceID, model, ^(NSArray<AscoltoTurnEdit*>* edits) {
        [weakSelf presentHistory:edits forTurn:turn index:index];
    });
}

- (void)presentHistory:(NSArray<AscoltoTurnEdit*>*)edits forTurn:(AscoltoCallTurn*)turn index:(NSInteger)index {
    if (index >= (NSInteger)self.turnViews.count || !edits.count) return;
    NSStackView* list = [[NSStackView alloc] initWithFrame:NSZeroRect];
    list.orientation = NSUserInterfaceLayoutOrientationVertical;
    list.alignment = NSLayoutAttributeLeading;
    list.spacing = 10;
    list.edgeInsets = NSEdgeInsetsMake(14, 16, 14, 16);
    list.identifier = @"turnHistory";
    NSTextField* heading = [AscoltoTheme label:ASTR(@"Turn history") font:[AscoltoTheme semiboldFontOfSize:14] color:AscoltoTheme.ink];
    [list addArrangedSubview:heading];
    self.historySteps = edits;
    self.historyTurn = turn;
    for (NSUInteger step = 0; step < edits.count; step++) {
        AscoltoTurnEdit* edit = edits[step];
        NSString* author = [edit.author isEqual:@"user"] ? ASTR(@"You") : ([self transcriptionModelName:edit.author] ?: edit.author);
        NSString* when = edit.date ? [self dayAndTime:edit.date] : ASTR(@"Original");
        NSTextField* meta = [AscoltoTheme label:[NSString stringWithFormat:@"%@ · %@", author, when]
                                           font:[AscoltoTheme captionFont] color:AscoltoTheme.muted];
        NSString* valueText = [edit.field isEqual:@"speaker"]
            ? [NSString stringWithFormat:@"%@ %@", ASTR(@"Speaker:"), AscoltoSpeakerName(edit.value)] : edit.value;
        NSTextField* value = [AscoltoTheme label:valueText font:[AscoltoTheme bodyFont] color:AscoltoTheme.ink];
        value.maximumNumberOfLines = 3;
        value.preferredMaxLayoutWidth = 300;
        BOOL current = [edit.field isEqual:@"speaker"] ? [edit.value isEqual:turn.speakerLabel] : [edit.value isEqual:turn.text];
        NSButton* restore = [NSButton buttonWithTitle:ASTR(@"Restore") target:self action:@selector(restoreHistoryStep:)];
        restore.identifier = [NSString stringWithFormat:@"historyRestore:%lu", (unsigned long)step];
        restore.tag = (NSInteger)step;
        restore.controlSize = NSControlSizeSmall;
        restore.enabled = !current;
        NSView* spacer = [[NSView alloc] initWithFrame:NSZeroRect];
        [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
        NSStackView* top = [NSStackView stackViewWithViews:@[meta, spacer, restore]];
        top.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        [top.widthAnchor constraintEqualToConstant:300].active = YES;
        NSStackView* entry = [NSStackView stackViewWithViews:@[top, value]];
        entry.orientation = NSUserInterfaceLayoutOrientationVertical;
        entry.alignment = NSLayoutAttributeLeading;
        entry.spacing = 3;
        [list addArrangedSubview:entry];
    }
    NSViewController* content = [NSViewController new];
    content.view = list;
    NSPopover* popover = [NSPopover new];
    popover.behavior = NSPopoverBehaviorTransient;
    popover.contentViewController = content;
    self.historyPopover = popover;
    AscoltoTurnView* row = self.turnViews[(NSUInteger)index];
    [popover showRelativeToRect:row.bounds ofView:row preferredEdge:NSRectEdgeMaxX];
}

- (void)restoreHistoryStep:(NSButton*)sender {
    NSArray<AscoltoTurnEdit*>* edits = self.historySteps;
    AscoltoCallTurn* turn = self.historyTurn;
    [self.historyPopover close];
    self.historyPopover = nil;
    if (sender.tag < 0 || sender.tag >= (NSInteger)edits.count || !turn) return;
    AscoltoTurnEdit* edit = edits[(NSUInteger)sender.tag];
    BOOL speaker = [edit.field isEqual:@"speaker"];
    [self applyTurnText:speaker ? nil : edit.value speaker:speaker ? edit.value : nil turn:turn call:self.selected];
}

#pragma mark - Revealing an image

- (void)openSession:(int64_t)sessionID revealImage:(int64_t)imageID {
    self.revealImageID = imageID;
    self.revealImageSession = sessionID;
    if (self.selected.sessionID == sessionID && self.detail) {
        [self loadDetailFor:self.selected];
        return;
    }
    [self openSession:sessionID];
}

/* After the detail loads: the Transcript tab, scrolled to the image. */
- (void)revealPendingImage {
    int64_t imageID = self.revealImageID;
    if (imageID <= 0 || self.selected.sessionID != self.revealImageSession) return;
    self.revealImageID = 0;
    BOOL present = NO;
    for (AscoltoCallImage* image in self.detail.images) present = present || image.imageID == imageID;
    if (!present) return;
    if (self.detailTab != 1) {
        self.detailTab = 1;
        [self renderDetail];
    }
    NSString* identifier = [NSString stringWithFormat:@"imageRow:%lld", (long long)imageID];
    NSView* row = nil;
    for (NSView* view in self.transcriptStack.arrangedSubviews)
        if ([view.identifier isEqual:identifier]) row = view;
    NSView* document = self.transcriptScroll.documentView;
    if (!row || !document) return;
    [document layoutSubtreeIfNeeded];
    NSRect target = [row convertRect:row.bounds toView:document];
    self.following = NO;
    self.adjustingScroll = YES;
    [document scrollRectToVisible:NSInsetRect(target, 0, -16)];
    [self.transcriptScroll reflectScrolledClipView:self.transcriptScroll.contentView];
    self.adjustingScroll = NO;
}

/* A short notice that goes away by itself, unless another replaced it. */
- (void)showTransientMessage:(NSString*)message {
    self.actionMessage = message;
    [self renderDetail];
    [self.actionMessageTimer invalidate];
    __weak AscoltoCallsViewController* weakSelf = self;
    self.actionMessageTimer = [NSTimer scheduledTimerWithTimeInterval:6 repeats:NO block:^(NSTimer* timer) {
        (void)timer;
        AscoltoCallsViewController* strongSelf = weakSelf;
        if (!strongSelf || ![strongSelf.actionMessage isEqual:message]) return;
        [strongSelf clearActionMessage];
        [strongSelf renderDetail];
    }];
}
