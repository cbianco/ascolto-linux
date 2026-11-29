#import "activity.h"
#import "theme.h"
#import "strings.h"
#include "ascolto/ai_settings.h"

static const CGFloat PageMargin = 30;
static const CGFloat PageWidth = 740;
static const CGFloat CardPad = 20;
static const CGFloat RowHeight = 68;

@interface AscoltoActivityButton : AscoltoButton
@property id representedObject;
@end
@implementation AscoltoActivityButton
@end

@interface AscoltoActivityBackground : NSView
@end
@implementation AscoltoActivityBackground
- (BOOL)isFlipped { return YES; }
- (BOOL)isOpaque { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [AscoltoTheme.surface setFill];
    NSRectFill(self.bounds);
}
@end

@interface AscoltoActivityDocument : NSView
@end
@implementation AscoltoActivityDocument
- (BOOL)isFlipped { return YES; }
@end

@interface AscoltoActivityRowView : NSView
@end
@implementation AscoltoActivityRowView
- (BOOL)isFlipped { return YES; }
@end

typedef NS_ENUM(NSInteger, AscoltoOpKind) {
    AscoltoOpKindSummary = 0,
    AscoltoOpKindTranscription,
    AscoltoOpKindTranslation,
    AscoltoOpKindRecording
};

/* One row of the list: the call's latest operation, already reduced to text.
 * Resolution runs on copied snapshot dictionaries, never on the archive. */
@interface AscoltoCallOperationInfo : NSObject
@property (nonatomic, assign) AscoltoOpKind kind;
@property (nonatomic, copy) NSString* name;
@property (nonatomic, assign) NSTimeInterval timestampSec;
@property (nonatomic, copy) NSString* statusText;
@property (nonatomic, assign) AscoltoTone tone;
@property (nonatomic, copy) NSString* symbol;
@property (nonatomic, assign) BOOL active;
@property (nonatomic, strong) NSDictionary* retryRequest;
@property (nonatomic, assign) BOOL retryIsRetranscription;
@property (nonatomic, copy) NSString* retranscriptionLanguage;
@property (nonatomic, strong) NSDictionary* cancelRequest;
@property (nonatomic, assign) BOOL cancelRequested;
@end
@implementation AscoltoCallOperationInfo
@end

@interface AscoltoActivityViewController ()
@property NSString* config;
@property NSScrollView* scroll;
@property AscoltoActivityDocument* document;
@property NSTimer* timer;
@property NSTask* reader;
@property NSString* message;
@property NSDate* lastRead;
@property NSInteger attentionCount;
@property NSDictionary* snapshot;
@property NSTask* mutation;
@property NSTask* control;
@end

@implementation AscoltoActivityViewController

- (instancetype)initWithConfig:(NSString*)config {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    _config = [config copy];
    self.view = [[AscoltoActivityBackground alloc] initWithFrame:NSMakeRect(0, 0, 830, 780)];
    self.view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    _scroll = [[NSScrollView alloc] initWithFrame:self.view.bounds];
    _scroll.hasVerticalScroller = YES;
    _scroll.autohidesScrollers = YES;
    _scroll.drawsBackground = NO;
    _scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [self.view addSubview:_scroll];

    _document = [[AscoltoActivityDocument alloc] initWithFrame:NSMakeRect(0, 0, 830, 780)];
    _scroll.documentView = _document;

    _timer = [NSTimer timerWithTimeInterval:3 target:self selector:@selector(refresh:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
    [self refresh:nil];
    return self;
}

/* Board 08b shows the call title, which the worker reads with the rest of the
 * snapshot. The UI never opens the archive itself: no database or file reads on
 * the main thread, whatever the list is showing. */
- (NSString*)callTitle:(NSDictionary*)call {
    if ([call[@"title"] isKindOfClass:NSString.class] && [call[@"title"] length]) return call[@"title"];
    return ASTR(@"Unknown call");
}

static NSString* operationName(AscoltoOpKind kind) {
    BOOL italian = [AscoltoUILanguage() isEqual:@"it"];
    switch (kind) {
        case AscoltoOpKindTranscription: return ASTR(@"Transcription");
        case AscoltoOpKindTranslation: return ASTR(@"Translation");
        case AscoltoOpKindRecording: return ASTR(@"Recording");
        default: return italian ? ASTR(@"Recap") : ASTR(@"Summary");
    }
}

/* Noun agreement follows the operation: a transcription is completed, a
 * summary is completed. The status itself comes from strings.m. */
static NSString* completedText(AscoltoOpKind kind) {
    if (![AscoltoUILanguage() isEqual:@"it"]) return ASTR(@"Completed");
    return kind == AscoltoOpKindSummary ? ASTR(@"Summary completed") : ASTR(@"Transcription completed");
}

static AscoltoOpKind kindForTask(NSString* task) {
    if ([task isEqual:@"translation"]) return AscoltoOpKindTranslation;
    if ([task isEqual:@"transcription"] || [task isEqual:@"transcript"] ||
        [task isEqual:@"local_transcription"] || [task isEqual:@"local_transcript"]) return AscoltoOpKindTranscription;
    return AscoltoOpKindSummary;
}

static NSString* dayText(NSDate* date) {
    NSCalendar* calendar = NSCalendar.currentCalendar;
    if ([calendar isDateInToday:date]) return ASTR(@"today");
    if ([calendar isDateInYesterday:date]) return ASTR(@"yesterday");
    NSDateFormatter* formatter = [[NSDateFormatter alloc] init];
    formatter.dateStyle = NSDateFormatterMediumStyle;
    formatter.timeStyle = NSDateFormatterNoStyle;
    formatter.locale = [NSLocale localeWithLocaleIdentifier:[AscoltoUILanguage() isEqual:@"it"] ? @"it_IT" : @"en_US"];
    return [formatter stringFromDate:date];
}

static NSString* subtitleText(NSString* name, NSTimeInterval stampSec) {
    if (stampSec <= 0) return name ?: @"";
    NSDate* date = [NSDate dateWithTimeIntervalSince1970:stampSec];
    NSDateFormatter* time = [[NSDateFormatter alloc] init];
    time.dateFormat = @"HH:mm";
    return [NSString stringWithFormat:@"%@ · %@ %@", name, dayText(date), [time stringFromDate:date]];
}

static NSTimeInterval stampFrom(NSDictionary* value) {
    for (NSString* key in @[@"finished_at_ms", @"started_at_ms", @"queued_at_ms", @"created_at_ms"]) {
        id number = value[key];
        if ([number isKindOfClass:NSNumber.class] && [number doubleValue] > 0) return [number doubleValue] / 1000.0;
    }
    return 0;
}

/* Local re-transcription versions are the call's own transcripts: the original
 * job is version 0, later runs are children grouped under the same call. */
- (AscoltoCallOperationInfo*)localTranscriptionFor:(NSDictionary*)call {
    NSDictionary* local = [call[@"local_transcription"] isKindOfClass:NSDictionary.class] ? call[@"local_transcription"] : nil;
    NSArray* versions = [local[@"versions"] isKindOfClass:NSArray.class] ? local[@"versions"] : @[];
    NSDictionary* latest = nil;
    for (NSDictionary* version in versions) {
        if (![version isKindOfClass:NSDictionary.class] || ![version[@"job_id"] isKindOfClass:NSNumber.class]) continue;
        if (!latest || stampFrom(version) > stampFrom(latest)) latest = version;
    }
    if (!latest) return nil;
    NSString* state = [latest[@"state"] isKindOfClass:NSString.class] ? latest[@"state"] : @"";
    if (!state.length) return nil;
    AscoltoCallOperationInfo* info = [[AscoltoCallOperationInfo alloc] init];
    info.kind = AscoltoOpKindTranscription;
    info.name = operationName(AscoltoOpKindTranscription);
    info.timestampSec = stampFrom(latest);
    if ([state isEqual:@"failed"] || [state isEqual:@"cancelled"]) {
        info.statusText = ASTR(@"Failed");
        info.tone = AscoltoToneRequired;
        info.symbol = @"exclamationmark.circle.fill";
        info.retryIsRetranscription = [local[@"can_retranscribe"] boolValue];
        info.retranscriptionLanguage = [local[@"language"] isKindOfClass:NSString.class] ? local[@"language"] : @"";
    } else if ([state isEqual:@"completed"] || [state isEqual:@"ready"]) {
        info.statusText = completedText(info.kind);
        info.tone = AscoltoToneSuccess;
        info.symbol = @"checkmark.circle.fill";
    } else {
        info.statusText = [state isEqual:@"queued"] ? ASTR(@"Queued") : ASTR(@"Running");
        info.tone = AscoltoToneNeutral;
        info.symbol = [state isEqual:@"queued"] ? @"clock" : @"";
        info.active = YES;
    }
    return info;
}

/* A recorded AI attempt: recap, cloud transcription or live translation. */
- (AscoltoCallOperationInfo*)operationForAttempt:(NSDictionary*)attempt call:(NSDictionary*)call {
    if (![attempt isKindOfClass:NSDictionary.class]) return nil;
    NSString* status = [attempt[@"status"] isKindOfClass:NSString.class] ? attempt[@"status"] : @"";
    NSString* task = [attempt[@"task"] isKindOfClass:NSString.class] ? attempt[@"task"] : @"recap";
    AscoltoCallOperationInfo* info = [[AscoltoCallOperationInfo alloc] init];
    info.kind = kindForTask(task);
    info.name = operationName(info.kind);
    info.timestampSec = stampFrom(attempt);
    info.cancelRequest = [attempt[@"cancel_request"] isKindOfClass:NSDictionary.class] ? attempt[@"cancel_request"] : nil;
    info.cancelRequested = [attempt[@"cancel_requested"] boolValue];
    if ([@[@"queued", @"running", @"validating"] containsObject:status]) {
        info.statusText = [status isEqual:@"queued"] ? ASTR(@"Queued") : ASTR(@"Running");
        info.tone = AscoltoToneNeutral;
        info.symbol = [status isEqual:@"queued"] ? @"clock" : @"";
        info.active = YES;
    } else if ([status isEqual:@"failed"] || [status isEqual:@"cancelled"] || [status isEqual:@"interrupted"]) {
        info.statusText = ASTR(@"Failed");
        info.tone = AscoltoToneRequired;
        info.symbol = @"exclamationmark.circle.fill";
        if (info.kind == AscoltoOpKindSummary) {
            info.retryRequest = [call[@"retry_request"] isKindOfClass:NSDictionary.class] ? call[@"retry_request"] : nil;
        } else if (info.kind == AscoltoOpKindTranscription) {
            NSDictionary* local = [call[@"local_transcription"] isKindOfClass:NSDictionary.class] ? call[@"local_transcription"] : nil;
            info.retryIsRetranscription = [local[@"can_retranscribe"] boolValue];
            info.retranscriptionLanguage = [local[@"language"] isKindOfClass:NSString.class] ? local[@"language"] : @"";
        }
    } else if (attempt[@"output_ready"] && ![attempt[@"output_ready"] boolValue]) {
        /* Completed, but its saved output is gone: never a green row. */
        info.statusText = ASTR(@"Failed");
        info.tone = AscoltoToneRequired;
        info.symbol = @"exclamationmark.circle.fill";
    } else if ([@[@"completed", @"ready", @"ok"] containsObject:status] || !status.length) {
        info.statusText = completedText(info.kind);
        info.tone = AscoltoToneSuccess;
        info.symbol = @"checkmark.circle.fill";
    } else {
        /* An unrecognised state is never presented as success. */
        info.statusText = ASTR(@"Failed");
        info.tone = AscoltoToneRequired;
        info.symbol = @"exclamationmark.circle.fill";
    }
    return info;
}

/* Without a recorded attempt the transcript operation still describes what
 * happened to the call: saved, missing or failed while exporting. */
- (AscoltoCallOperationInfo*)transcriptOperationFor:(NSDictionary*)call {
    NSString* transcript = @"";
    for (NSDictionary* operation in call[@"operations"]) {
        if (![operation isKindOfClass:NSDictionary.class]) continue;
        NSString* task = [operation[@"task"] isKindOfClass:NSString.class] ? operation[@"task"] : @"";
        if ([task isEqual:@"transcript"] || [task isEqual:@"local_transcript"] || [task isEqual:@"local_transcription"]) {
            transcript = [operation[@"status"] isKindOfClass:NSString.class] ? operation[@"status"] : @"";
            break;
        }
    }
    if (!transcript.length) return nil;
    AscoltoCallOperationInfo* info = [[AscoltoCallOperationInfo alloc] init];
    info.kind = AscoltoOpKindTranscription;
    info.name = operationName(info.kind);
    info.timestampSec = [call[@"started_at_ms"] isKindOfClass:NSNumber.class] ? [call[@"started_at_ms"] doubleValue] / 1000.0 : 0;
    NSDictionary* local = [call[@"local_transcription"] isKindOfClass:NSDictionary.class] ? call[@"local_transcription"] : nil;
    if ([transcript isEqual:@"needs_attention"] || [transcript isEqual:@"failed"]) {
        info.statusText = ASTR(@"Failed");
        info.tone = AscoltoToneRequired;
        info.symbol = @"exclamationmark.circle.fill";
        info.retryIsRetranscription = [local[@"can_retranscribe"] boolValue];
        info.retranscriptionLanguage = [local[@"language"] isKindOfClass:NSString.class] ? local[@"language"] : @"";
    } else if ([transcript isEqual:@"running"]) {
        info.statusText = ASTR(@"Running");
        info.tone = AscoltoToneNeutral;
        info.active = YES;
    } else if ([transcript isEqual:@"ready"] || [transcript isEqual:@"completed"]) {
        info.statusText = completedText(info.kind);
        info.tone = AscoltoToneSuccess;
        info.symbol = @"checkmark.circle.fill";
    } else {
        return nil;
    }
    return info;
}

- (NSArray*)operationsForCall:(NSDictionary*)call {
    NSMutableArray<AscoltoCallOperationInfo*>* infos = [NSMutableArray array];
    AscoltoCallOperationInfo* local = [self localTranscriptionFor:call];
    if (local) [infos addObject:local];
    for (NSDictionary* attempt in call[@"attempts"]) {
        AscoltoCallOperationInfo* info = [self operationForAttempt:attempt call:call];
        if (info) [infos addObject:info];
    }
    AscoltoCallOperationInfo* transcript = [self transcriptOperationFor:call];
    if (transcript) [infos addObject:transcript];
    NSMutableArray* rows = [NSMutableArray array];
    for (AscoltoCallOperationInfo* info in infos) {
        [rows addObject:@{@"name": info.name ?: @"", @"status": info.statusText ?: @"",
                          @"tone": @(info.tone), @"symbol": info.symbol ?: @"",
                          @"active": @(info.active)}];
    }
    return rows;
}

- (AscoltoCallOperationInfo*)latestOperationForCall:(NSDictionary*)call {
    NSMutableArray<AscoltoCallOperationInfo*>* candidates = [NSMutableArray array];
    AscoltoCallOperationInfo* local = [self localTranscriptionFor:call];
    if (local) [candidates addObject:local];
    for (NSDictionary* attempt in call[@"attempts"]) {
        AscoltoCallOperationInfo* info = [self operationForAttempt:attempt call:call];
        if (info) [candidates addObject:info];
    }
    AscoltoCallOperationInfo* transcript = [self transcriptOperationFor:call];
    if (transcript) [candidates addObject:transcript];

    NSString* state = [call[@"state"] isKindOfClass:NSString.class] ? call[@"state"] : @"";
    if ([@[@"recording", @"paused", @"stopping"] containsObject:state]) {
        AscoltoCallOperationInfo* info = [[AscoltoCallOperationInfo alloc] init];
        info.kind = AscoltoOpKindRecording;
        info.name = operationName(info.kind);
        info.statusText = ASTR(@"Running");
        info.tone = AscoltoToneNeutral;
        info.active = YES;
        info.timestampSec = [call[@"started_at_ms"] isKindOfClass:NSNumber.class] ? [call[@"started_at_ms"] doubleValue] / 1000.0 : 0;
        [candidates addObject:info];
    }

    AscoltoCallOperationInfo* best = nil;
    /* Running or queued work is what the call is doing now; otherwise the last
     * recorded operation by its own timestamp. */
    for (AscoltoCallOperationInfo* info in candidates) {
        if (info.active && (!best || !best.active || info.timestampSec > best.timestampSec)) best = info;
    }
    if (!best) {
        for (AscoltoCallOperationInfo* info in candidates)
            if (!best || info.timestampSec > best.timestampSec) best = info;
    }
    if (!best) {
        best = [[AscoltoCallOperationInfo alloc] init];
        best.kind = AscoltoOpKindRecording;
        best.name = operationName(best.kind);
        best.timestampSec = [call[@"started_at_ms"] isKindOfClass:NSNumber.class] ? [call[@"started_at_ms"] doubleValue] / 1000.0 : 0;
        if ([call[@"needs_attention"] boolValue] && [call[@"retry_request"] isKindOfClass:NSDictionary.class]) {
            best.kind = AscoltoOpKindSummary;
            best.name = operationName(best.kind);
            best.statusText = ASTR(@"Failed");
            best.tone = AscoltoToneRequired;
            best.symbol = @"exclamationmark.circle.fill";
            best.retryRequest = call[@"retry_request"];
        } else if ([call[@"needs_attention"] boolValue]) {
            NSDictionary* localTranscription = [call[@"local_transcription"] isKindOfClass:NSDictionary.class] ? call[@"local_transcription"] : nil;
            best.kind = AscoltoOpKindTranscription;
            best.name = operationName(best.kind);
            best.statusText = ASTR(@"Failed");
            best.tone = AscoltoToneRequired;
            best.symbol = @"exclamationmark.circle.fill";
            best.retryIsRetranscription = [localTranscription[@"can_retranscribe"] boolValue];
            best.retranscriptionLanguage = [localTranscription[@"language"] isKindOfClass:NSString.class] ? localTranscription[@"language"] : @"";
        } else if ([call[@"turn_count"] integerValue] == 0) {
            /* Worker outcomes are English internals; the UI says its own. */
            best.statusText = ASTR(@"No speech detected");
            best.tone = AscoltoToneNeutral;
        } else {
            best.statusText = completedText(best.kind);
            best.tone = AscoltoToneSuccess;
            best.symbol = @"checkmark.circle.fill";
        }
    }
    return best;
}

/* Worker errors are codes; the sentence is the UI's own copy. */
- (NSString*)requestFailureText:(NSString*)code {
    if ([code isEqual:@"selection_changed"]) return ASTR(@"The provider or model changed. Refresh Activity and try again.");
    if ([code isEqual:@"task_busy"]) return ASTR(@"This task already has an active request.");
    if ([code isEqual:@"not_selected"] || [code isEqual:@"model_required"]) return ASTR(@"Choose an AI provider and model in Settings first.");
    return ASTR(@"The request could not be completed. Try again.");
}

- (void)retry:(AscoltoActivityButton*)sender {
    NSDictionary* request = sender.representedObject;
    if ([request[@"action"] isEqual:@"retranscription"]) {
        if (self.openRetranscription)
            self.openRetranscription([request[@"session_id"] longLongValue],
                                     [request[@"language"] isKindOfClass:NSString.class] ? request[@"language"] : @"",
                                     nil);
        return;
    }
    /* The archive snapshot's retry request is a recap request; never send it
     * for a failed transcription. */
    if (![request[@"action"] isEqual:@"recap"]) return;
    [self runRequest:request mutation:YES];
}

- (void)cancelJob:(AscoltoActivityButton*)sender {
    [self runRequest:sender.representedObject mutation:YES];
}

- (void)render {
    for (NSView* child in _document.subviews.copy) [child removeFromSuperview];

    _attentionCount = [_snapshot[@"summary"][@"needs_attention"] integerValue];
    NSArray* all = [_snapshot[@"calls"] isKindOfClass:NSArray.class] ? _snapshot[@"calls"] : @[];

    NSMutableArray<AscoltoCallOperationInfo*>* operations = [NSMutableArray array];
    for (NSDictionary* call in all) [operations addObject:[self latestOperationForCall:call]];
    CGFloat cardHeight = MAX(RowHeight, all.count * RowHeight);

    CGFloat docWidth = MAX(PageWidth + 2 * PageMargin, self.view.bounds.size.width);
    AscoltoFillView* card = [[AscoltoFillView alloc] initWithFrame:NSMakeRect(PageMargin, 16, PageWidth, cardHeight)];
    card.fillColor = AscoltoTheme.card;
    card.borderColor = AscoltoTheme.rule;
    card.borderWidth = 1;
    card.cornerRadius = 14;
    card.topLeftOrigin = YES;
    [_document addSubview:card];

    if (!all.count) {
        NSTextField* emptyLabel = [NSTextField labelWithString:ASTR(@"No calls recorded.")];
        emptyLabel.font = [AscoltoTheme captionFont];
        emptyLabel.textColor = AscoltoTheme.muted;
        emptyLabel.frame = NSMakeRect(CardPad, (RowHeight - 18) / 2, PageWidth - 2 * CardPad, 18);
        [card addSubview:emptyLabel];
    }

    CGFloat rowY = 0;
    for (NSUInteger index = 0; index < all.count; index++) {
        NSDictionary* call = all[index];
        AscoltoCallOperationInfo* operation = operations[index];
        CGFloat height = RowHeight;
        AscoltoActivityRowView* rowView = [[AscoltoActivityRowView alloc] initWithFrame:NSMakeRect(0, rowY, PageWidth, height)];
        [card addSubview:rowView];

        NSTextField* titleLabel = [NSTextField labelWithString:[self callTitle:call]];
        titleLabel.font = [AscoltoTheme semiboldFontOfSize:15];
        titleLabel.textColor = AscoltoTheme.ink;
        titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        titleLabel.frame = NSMakeRect(CardPad, 12, PageWidth - 2 * CardPad - 210, 20);
        [rowView addSubview:titleLabel];

        NSTextField* subtitleLabel = [NSTextField labelWithString:subtitleText(operation.name, operation.timestampSec)];
        subtitleLabel.font = [AscoltoTheme captionFont];
        subtitleLabel.textColor = AscoltoTheme.muted;
        subtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        subtitleLabel.frame = NSMakeRect(CardPad, 35, PageWidth - 2 * CardPad - 210, 18);
        [rowView addSubview:subtitleLabel];

        AscoltoActivityButton* actionButton = nil;
        NSString* actionTitle = nil;
        SEL actionSelector = NULL;
        id represented = nil;
        if (operation.retryIsRetranscription) {
            actionTitle = ASTR(@"Retry");
            actionSelector = @selector(retry:);
            represented = @{@"action": @"retranscription", @"session_id": call[@"id"] ?: @0,
                            @"language": operation.retranscriptionLanguage ?: @""};
        } else if (operation.retryRequest) {
            actionTitle = ASTR(@"Retry");
            actionSelector = @selector(retry:);
            represented = operation.retryRequest;
        } else if (operation.cancelRequest) {
            actionTitle = operation.cancelRequested ? ASTR(@"Cancellation requested") : ASTR(@"Cancel");
            actionSelector = @selector(cancelJob:);
            represented = operation.cancelRequest;
        }
        if (actionTitle.length) {
            actionButton = [AscoltoActivityButton title:actionTitle style:AscoltoButtonStylePlain target:self action:actionSelector];
            actionButton.representedObject = represented;
            actionButton.identifier = operation.retryIsRetranscription ? @"activityRetranscribe"
                : operation.retryRequest ? @"activityRetry" : @"activityCancel";
            actionButton.toolTip = actionTitle;
            actionButton.accessibilityLabel = actionTitle;
            actionButton.enabled = operation.cancelRequest
                ? (!_control && !operation.cancelRequested)
                : (!_mutation && (!operation.retryIsRetranscription || self.openRetranscription != nil));
            actionButton.frame = NSMakeRect(PageWidth - CardPad - 84, (RowHeight - 32) / 2, 84, 32);
            [rowView addSubview:actionButton];
        }

        CGFloat statusRight = actionButton ? NSMinX(actionButton.frame) - 14 : PageWidth - CardPad;
        NSTextField* statusLabel = [NSTextField labelWithString:operation.statusText ?: @""];
        statusLabel.font = [AscoltoTheme mediumFontOfSize:13];
        statusLabel.textColor = [AscoltoTheme toneInk:operation.tone];
        NSDictionary* attributes = @{NSFontAttributeName: statusLabel.font};
        CGFloat textWidth = ceil([statusLabel.stringValue sizeWithAttributes:attributes].width);
        CGFloat symbolWidth = operation.symbol.length ? 21 : 0;
        statusLabel.frame = NSMakeRect(statusRight - textWidth, (height - 18) / 2 + 1, textWidth + 1, 18);
        [rowView addSubview:statusLabel];
        if (operation.symbol.length) {
            NSImageView* image = [[NSImageView alloc] initWithFrame:NSMakeRect(statusRight - textWidth - symbolWidth, statusLabel.frame.origin.y, 15, 15)];
            image.image = [AscoltoTheme symbolNamed:operation.symbol pointSize:12 weight:NSFontWeightSemibold];
            image.contentTintColor = [AscoltoTheme toneInk:operation.tone];
            [rowView addSubview:image];
        }

        if (index + 1 < all.count) {
            NSView* rule = [AscoltoTheme ruleView];
            rule.frame = NSMakeRect(CardPad, height - 1, PageWidth - 2 * CardPad, 1);
            [rowView addSubview:rule];
        }
        rowY += height;
    }

    AscoltoButton* copyButton = [AscoltoButton title:ASTR(@"Copy diagnostics") style:AscoltoButtonStylePlain
        target:self action:@selector(copyAllDiagnostics:)];
    copyButton.identifier = @"activityCopyDiagnostics";
    copyButton.frame = NSMakeRect(PageMargin, NSMaxY(card.frame) + 16, 158, 32);
    copyButton.toolTip = ASTR(@"Copy diagnostics");
    copyButton.accessibilityLabel = ASTR(@"Copy diagnostics");
    [_document addSubview:copyButton];

    NSTextField* note = [NSTextField labelWithString:ASTR(@"Diagnostics contain no audio or call text (all).")];
    note.font = [AscoltoTheme captionFont];
    note.textColor = AscoltoTheme.muted;
    note.frame = NSMakeRect(PageMargin, NSMaxY(copyButton.frame) + 12, PageWidth, 18);
    [_document addSubview:note];

    CGFloat bottom = NSMaxY(note.frame);
    if (_message.length) {
        NSTextField* message = [NSTextField labelWithString:_message];
        message.font = [AscoltoTheme captionFont];
        message.textColor = AscoltoTheme.muted;
        message.lineBreakMode = NSLineBreakByTruncatingTail;
        message.frame = NSMakeRect(PageMargin, bottom + 8, PageWidth, 18);
        [_document addSubview:message];
        bottom = NSMaxY(message.frame);
    }
    _document.frame = NSMakeRect(0, 0, docWidth, MAX(200, bottom + 30));
}

- (NSString*)buildDiagnosticsReport {
    NSMutableArray* callReports = [NSMutableArray array];
    for (NSDictionary* call in _snapshot[@"calls"] ?: @[]) {
        id safe = call[@"safe_report"];
        if ([safe isKindOfClass:NSString.class]) {
            id object = [NSJSONSerialization JSONObjectWithData:[(NSString*)safe dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
            if ([object isKindOfClass:NSDictionary.class]) {
                [callReports addObject:object];
                continue;
            }
        }
        NSMutableDictionary* report = [NSMutableDictionary dictionary];
        for (NSString* key in @[@"id", @"started_at_ms", @"state", @"status", @"turn_count"])
            if (call[key]) report[key] = call[key];
        if (call[@"operations"]) report[@"operations"] = call[@"operations"];
        if (call[@"attempts"]) report[@"attempts"] = call[@"attempts"];
        if (call[@"local_transcription"]) report[@"local_transcription"] = call[@"local_transcription"];
        [callReports addObject:report];
    }
    NSMutableDictionary* full = [NSMutableDictionary dictionary];
    if (_snapshot[@"summary"]) full[@"summary"] = _snapshot[@"summary"];
    if (_snapshot[@"generated_at_ms"]) full[@"generated_at_ms"] = _snapshot[@"generated_at_ms"];
    full[@"calls"] = callReports;
    full[@"privacy_note"] = @"Diagnostic metadata contains no audio, transcript text, application titles or calendar details.";
    NSData* data = [NSJSONSerialization dataWithJSONObject:full options:NSJSONWritingPrettyPrinted error:NULL];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
}

- (void)copyAllDiagnostics:(id)sender {
    (void)sender;
    NSString* report = [self buildDiagnosticsReport];
    if (!report.length) return;
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:report forType:NSPasteboardTypeString];
    _message = ASTR(@"Diagnostics copied. No audio or call text.");
    [self render];
}

- (void)refresh:(id)sender {
    if (sender && !self.view.window.visible && _lastRead && -[_lastRead timeIntervalSinceNow] < 15) return;
    if (!_reader) [self runRequest:@{@"action": @"diagnostics"} mutation:NO];
}

- (void)runRequest:(NSDictionary*)request mutation:(BOOL)mutation {
    BOOL control = [request[@"action"] isEqual:@"cancel_job"];
    if ((control && _control) || (mutation && !control && _mutation) || (!mutation && _reader)) return;
    char script[2300], python[2300];
    if (ascolto_ai_worker_paths("ai_providers.py", script, sizeof(script), python, sizeof(python))) {
        _message = ASTR(@"The diagnostic report is unavailable in this build.");
        [self render];
        return;
    }
    NSTask* task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/env"];
    task.arguments = @[@"PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                       @"PYTHONDONTWRITEBYTECODE=1",
                       @(python), @"-B", @(script), @"--config", _config];
    NSPipe* input = [NSPipe pipe];
    NSPipe* output = [NSPipe pipe];
    task.standardInput = input;
    task.standardOutput = output;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    NSData* bytes = [NSJSONSerialization dataWithJSONObject:request options:0 error:NULL];

    if (mutation) {
        if (control) _control = task; else _mutation = task;
        _message = control ? ASTR(@"Cancellation requested. The provider may still be working.")
                           : ASTR(@"Request submitted. Progress appears as the worker reports it.");
    } else {
        _reader = task;
        _lastRead = NSDate.date;
    }

    __weak AscoltoActivityViewController* weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSData* response = nil;
        @try {
            if ([task launchAndReturnError:NULL]) {
                [input.fileHandleForWriting writeData:bytes];
                [input.fileHandleForWriting closeFile];
                response = [output.fileHandleForReading readDataToEndOfFile];
                [task waitUntilExit];
            }
        } @catch (NSException* exception) {
            (void)exception;
        }
        NSDictionary* result = response ? [NSJSONSerialization JSONObjectWithData:response options:0 error:NULL] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            AscoltoActivityViewController* owner = weakSelf;
            if (!owner || (control ? owner.control : mutation ? owner.mutation : owner.reader) != task) return;
            if (control) owner.control = nil;
            else if (mutation) owner.mutation = nil;
            else owner.reader = nil;

            if ([result[@"ok"] boolValue]) {
                if (!mutation) owner.snapshot = result[@"result"];
                if (mutation) owner.message = control
                    ? ASTR(@"Cancellation requested. The provider may still be working.") : nil;
            } else {
                /* Worker messages are English internals: the UI says its own. */
                owner.message = mutation ? [owner requestFailureText:result[@"error"]]
                                         : ASTR(@"The diagnostic report is unavailable. Try again.");
            }
            [owner render];
            if (mutation) [owner refresh:nil];
        });
    });
    if (mutation) [self render];
}

- (void)showActivity {
    [self.view layoutSubtreeIfNeeded];
    [self refresh:nil];
}

- (void)stopRefreshing {
    [_timer invalidate];
    _timer = nil;
    if (_reader.running) [_reader terminate];
    _reader = nil;
    if (_control.running) [_control terminate];
    _control = nil;
    if (_mutation.running) [_mutation terminate];
    _mutation = nil;
}

@end
