/* Views of the transcript's images and drop placeholder. Included by calls.m
 * before the controller, so they share its theme and helpers. */

/* Pasteboard type of a thumbnail dragged inside the transcript: its image id. */
static NSPasteboardType const AscoltoCallImagePasteboardType = @"com.ascolto.call-image";

/* Thumbnails are made off the UI thread and kept only in memory. */
static NSCache<NSString*, NSImage*>* thumbnail_cache(void) {
    static NSCache* cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 200; });
    return cache;
}

static dispatch_queue_t thumbnail_queue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("ascolto.thumbnails", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

/* The thumbnail keeps the picture's proportions at 240 points wide, within
 * sensible bounds. Only the file's header is read. */
static CGFloat thumbnail_height(NSString* path) {
    CGFloat height = 150;
    CGImageSourceRef source = path.length ? CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL) : NULL;
    if (!source) return height;
    CFDictionaryRef properties = CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
    if (properties) {
        NSNumber* width = ((__bridge NSDictionary*)properties)[(NSString*)kCGImagePropertyPixelWidth];
        NSNumber* pixels = ((__bridge NSDictionary*)properties)[(NSString*)kCGImagePropertyPixelHeight];
        if (width.doubleValue > 0 && pixels.doubleValue > 0) height = 240.0 * pixels.doubleValue / width.doubleValue;
        CFRelease(properties);
    }
    CFRelease(source);
    return MIN(MAX(round(height), 60), 360);
}

/* One image of the call inside the transcript: its time above a thumbnail
 * about 240 points wide. A click opens it, the hover × and the context menu
 * remove it, and dragging it moves it to another point of the chat. */
@interface AscoltoImageRowView : NSView <NSDraggingSource>
@property (nonatomic, strong) AscoltoCallImage* image;
@property (nonatomic, weak) id target;
@property (nonatomic, strong) NSImageView* thumbnail;
@property (nonatomic, strong) NSButton* removeButton;
@property (nonatomic, assign) BOOL editable;
- (instancetype)initWithImage:(AscoltoCallImage*)image time:(NSString*)time editable:(BOOL)editable target:(id)target;
@end

@implementation AscoltoImageRowView {
    NSPoint _downPoint;
    BOOL _dragging;
    NSTrackingArea* _tracking;
}

- (instancetype)initWithImage:(AscoltoCallImage*)image time:(NSString*)time editable:(BOOL)editable target:(id)target {
    if (!(self = [super initWithFrame:NSZeroRect])) return nil;
    _image = image;
    _target = target;
    _editable = editable;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.identifier = [NSString stringWithFormat:@"imageRow:%lld", (long long)image.imageID];
    self.accessibilityRole = NSAccessibilityImageRole;
    self.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", ASTR(@"Image"), time];
    NSImageView* icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    icon.image = [AscoltoTheme symbolNamed:@"photo" pointSize:12 weight:NSFontWeightSemibold];
    icon.contentTintColor = AscoltoTheme.muted;
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField* stamp = [AscoltoTheme label:time font:[NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular]
                                       color:AscoltoTheme.muted];
    stamp.translatesAutoresizingMaskIntoConstraints = NO;
    NSImageView* thumbnail = [[NSImageView alloc] initWithFrame:NSZeroRect];
    thumbnail.identifier = [NSString stringWithFormat:@"imageThumbnail:%lld", (long long)image.imageID];
    thumbnail.imageScaling = NSImageScaleProportionallyUpOrDown;
    thumbnail.wantsLayer = YES;
    thumbnail.layer.cornerRadius = 8;
    thumbnail.layer.masksToBounds = YES;
    thumbnail.layer.borderWidth = 1;
    thumbnail.layer.borderColor = AscoltoTheme.rule.CGColor;
    thumbnail.translatesAutoresizingMaskIntoConstraints = NO;
    thumbnail.toolTip = image.path.lastPathComponent;
    _thumbnail = thumbnail;
    NSButton* remove = [NSButton buttonWithImage:[AscoltoTheme symbolNamed:@"xmark.circle.fill" pointSize:16 weight:NSFontWeightSemibold]
                                          target:self action:@selector(removePressed:)];
    remove.identifier = [NSString stringWithFormat:@"imageRemove:%lld", (long long)image.imageID];
    remove.bordered = NO;
    remove.contentTintColor = NSColor.secondaryLabelColor;
    remove.toolTip = ASTR(@"Remove");
    remove.accessibilityLabel = ASTR(@"Remove image");
    remove.hidden = YES;
    remove.translatesAutoresizingMaskIntoConstraints = NO;
    _removeButton = remove;
    for (NSView* view in @[icon, stamp, thumbnail, remove]) [self addSubview:view];
    [NSLayoutConstraint activateConstraints:@[
        [icon.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:16],
        [icon.centerYAnchor constraintEqualToAnchor:stamp.centerYAnchor],
        [icon.widthAnchor constraintEqualToConstant:16],
        [stamp.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:48],
        [stamp.topAnchor constraintEqualToAnchor:self.topAnchor constant:8],
        [thumbnail.leadingAnchor constraintEqualToAnchor:stamp.leadingAnchor],
        [thumbnail.topAnchor constraintEqualToAnchor:stamp.bottomAnchor constant:6],
        [thumbnail.widthAnchor constraintEqualToConstant:240],
        [thumbnail.heightAnchor constraintEqualToConstant:thumbnail_height(image.path)],
        [thumbnail.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-8],
        [remove.centerXAnchor constraintEqualToAnchor:thumbnail.trailingAnchor constant:-4],
        [remove.centerYAnchor constraintEqualToAnchor:thumbnail.topAnchor constant:4],
    ]];
    [self loadThumbnail];
    return self;
}

- (void)loadThumbnail {
    NSString* path = self.image.path;
    NSImage* cached = [thumbnail_cache() objectForKey:path];
    if (cached) { self.thumbnail.image = cached; return; }
    __weak AscoltoImageRowView* weakSelf = self;
    dispatch_async(thumbnail_queue(), ^{
        NSImage* source = [[NSImage alloc] initWithContentsOfFile:path];
        NSImage* thumbnail = nil;
        if (source.size.width > 0 && source.size.height > 0) {
            CGFloat scale = MIN(1.0, 480.0 / source.size.width);
            NSSize size = NSMakeSize(round(source.size.width * scale), round(source.size.height * scale));
            thumbnail = [NSImage imageWithSize:size flipped:NO drawingHandler:^BOOL(NSRect rect) {
                [source drawInRect:rect];
                return YES;
            }];
            /* Draw once now, off the main thread, instead of on every display. */
            NSBitmapImageRep* bitmap = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                pixelsWide:(NSInteger)size.width pixelsHigh:(NSInteger)size.height bitsPerSample:8 samplesPerPixel:4
                hasAlpha:YES isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
            NSGraphicsContext* context = [NSGraphicsContext graphicsContextWithBitmapImageRep:bitmap];
            if (context) {
                [NSGraphicsContext saveGraphicsState];
                NSGraphicsContext.currentContext = context;
                [source drawInRect:NSMakeRect(0, 0, size.width, size.height)];
                [NSGraphicsContext restoreGraphicsState];
                thumbnail = [[NSImage alloc] initWithSize:size];
                [thumbnail addRepresentation:bitmap];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (thumbnail) [thumbnail_cache() setObject:thumbnail forKey:path];
            AscoltoImageRowView* row = weakSelf;
            if (row && [row.image.path isEqual:path]) row.thumbnail.image = thumbnail;
        });
    });
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_tracking) [self removeTrackingArea:_tracking];
    _tracking = [[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect owner:self userInfo:nil];
    [self addTrackingArea:_tracking];
}

- (void)mouseEntered:(NSEvent*)event { (void)event; self.removeButton.hidden = !self.editable; }
- (void)mouseExited:(NSEvent*)event { (void)event; self.removeButton.hidden = YES; }

- (void)removePressed:(id)sender {
    (void)sender;
    if ([self.target respondsToSelector:@selector(confirmRemoveImage:)])
        [self.target performSelector:@selector(confirmRemoveImage:) withObject:self.image];
}

- (void)openImage {
    if ([self.target respondsToSelector:@selector(previewImage:)])
        [self.target performSelector:@selector(previewImage:) withObject:self.image];
}

- (void)mouseDown:(NSEvent*)event {
    _downPoint = [self convertPoint:event.locationInWindow fromView:nil];
    _dragging = NO;
}

- (void)mouseDragged:(NSEvent*)event {
    if (_dragging || !self.editable) return;
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    if (hypot(point.x - _downPoint.x, point.y - _downPoint.y) < 4) return;
    _dragging = YES;
    NSPasteboardItem* item = [NSPasteboardItem new];
    [item setString:[NSString stringWithFormat:@"%lld", (long long)self.image.imageID] forType:AscoltoCallImagePasteboardType];
    NSDraggingItem* dragging = [[NSDraggingItem alloc] initWithPasteboardWriter:item];
    NSRect frame = self.thumbnail.frame;
    [dragging setDraggingFrame:frame contents:self.thumbnail.image ?: [NSImage imageWithSystemSymbolName:@"photo" accessibilityDescription:nil]];
    [self beginDraggingSessionWithItems:@[dragging] event:event source:self];
}

- (void)mouseUp:(NSEvent*)event {
    (void)event;
    if (!_dragging) [self openImage];
    _dragging = NO;
}

- (NSDragOperation)draggingSession:(NSDraggingSession*)session sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
    (void)session;
    return context == NSDraggingContextWithinApplication ? NSDragOperationMove : NSDragOperationNone;
}

- (void)draggingSession:(NSDraggingSession*)session endedAtPoint:(NSPoint)point operation:(NSDragOperation)operation {
    (void)session; (void)point; (void)operation;
    if ([self.target respondsToSelector:@selector(endTranscriptDrop)])
        [self.target performSelector:@selector(endTranscriptDrop)];
}

- (NSMenu*)menuForEvent:(NSEvent*)event {
    (void)event;
    NSMenu* menu = [[NSMenu alloc] initWithTitle:@""];
    [menu addItemWithTitle:ASTR(@"Open") action:@selector(openImage) keyEquivalent:@""].target = self;
    if (self.editable) {
        [menu addItem:NSMenuItem.separatorItem];
        [menu addItemWithTitle:ASTR(@"Remove…") action:@selector(removePressed:) keyEquivalent:@""].target = self;
    }
    return menu;
}
@end

/* The gap a dragged image would land in: a dashed outline between turns. */
@interface AscoltoDropPlaceholder : NSView
@end

@implementation AscoltoDropPlaceholder
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSBezierPath* path = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 12, 4) xRadius:10 yRadius:10];
    CGFloat dashes[] = {6, 4};
    [path setLineDash:dashes count:2 phase:0];
    path.lineWidth = 1.5;
    [[AscoltoTheme.accent colorWithAlphaComponent:0.08] setFill];
    [path fill];
    [AscoltoTheme.accent setStroke];
    [path stroke];
}
@end
