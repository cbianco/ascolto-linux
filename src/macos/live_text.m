#import "live_panel.h"

/* The live transcript model, declared in live_panel.h. The floating panel and
 * the call detail of the call being recorded read the same copied turn store
 * through this file, so neither owns a second converter. It stays out of
 * live_panel.m because the Settings and Activity preview targets render the
 * call list without linking the live runtime. */

@implementation AscoltoLiveTurn
@end

static NSString* live_text_trimmed(NSString* text) {
    return [(text ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSString* live_stored_text(const char* text) {
    if (!text || !text[0]) return @"";
    return [NSString stringWithUTF8String:text] ?: @"";
}

/* The header keeps "mm:ss" with the runtime's own rounding, derived from the
 * turn's start instead of stored in the turn. */
static NSString* live_turn_time(double seconds) {
    unsigned long total = seconds > 0 ? (unsigned long)(seconds + 0.5) : 0;
    return [NSString stringWithFormat:@"%02lu:%02lu", total / 60, total % 60];
}

NSArray<AscoltoLiveTurn*>* ascolto_live_turns_to_models(const ascolto_live_turns_t* store) {
    NSMutableArray<AscoltoLiveTurn*>* turns = [NSMutableArray array];
    if (!store) return turns;
    for (int index = 0; index < store->count; index++) {
        const ascolto_live_turn_t* stored = &store->turns[index];
        AscoltoLiveTurn* turn = [AscoltoLiveTurn new];
        turn.channel = (NSInteger)stored->channel;
        turn.mic = stored->channel == ASCOLTO_CHANNEL_MIC;
        turn.ordinal = stored->ordinal;
        turn.archiveSegment = stored->archive_segment;
        turn.translationRequested = stored->translation_state != ASCOLTO_LIVE_TRANSLATION_OFF;
        turn.translationPending = stored->translation_state == ASCOLTO_LIVE_TRANSLATION_WAITING ||
                                  stored->translation_state == ASCOLTO_LIVE_TRANSLATION_IN_FLIGHT;
        turn.startSeconds = stored->start_s + stored->recording_offset_s;
        turn.endSeconds = stored->end_s + stored->recording_offset_s;
        turn.refined = stored->state == ASCOLTO_LIVE_TURN_REFINED;
        turn.settled = stored->settled;
        turn.time = live_turn_time(turn.startSeconds);
        turn.speaker = turn.mic ? @"Io" : @"Altri";
        NSString* language = live_text_trimmed(live_stored_text(stored->language));
        turn.language = language.length ? language : nil;
        /* The display reads a turn's text as one run of words, as the old flat
         * buffer's blank-line blocks did. */
        NSString* original = live_text_trimmed(live_stored_text(stored->text));
        turn.original = [original stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        NSString* translation = stored->translated
            ? live_text_trimmed(live_stored_text(stored->translation)) : @"";
        turn.translation = translation.length ? translation : nil;
        [turns addObject:turn];
    }
    return turns;
}
