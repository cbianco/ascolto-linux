#import "live_panel.h"

/* The live transcript model, declared in live_panel.h. The floating panel and
 * the call detail of the call being recorded read the same copied live text
 * through this file, so neither owns a second parser. It stays out of
 * live_panel.m because the Settings and Activity preview targets render the
 * call list without linking the live runtime. */

@implementation AscoltoLiveTurn
@end

static NSString* live_text_trimmed(NSString* text) {
    return [(text ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

NSArray<AscoltoLiveTurn*>* ascolto_parse_live_turns(NSString* text) {
    NSMutableArray<AscoltoLiveTurn*>* turns = [NSMutableArray array];
    for (NSString* block in [text ?: @"" componentsSeparatedByString:@"\n\n"]) {
        NSArray<NSString*>* lines = [block componentsSeparatedByString:@"\n"];
        if (!lines.count) continue;
        NSString* header = lines.firstObject;
        if (![header hasPrefix:@"["]) continue;
        AscoltoLiveTurn* turn = [AscoltoLiveTurn new];
        NSRange close = [header rangeOfString:@"]"];
        if (close.location != NSNotFound) {
            turn.time = live_text_trimmed([header substringWithRange:NSMakeRange(1, close.location - 1)]);
            NSString* rest = live_text_trimmed([header substringFromIndex:close.location + 1]);
            NSRange arrow = [rest rangeOfString:@"→"];
            /* Keep the speaker apart from the detected language after "·". */
            NSString* who = arrow.location == NSNotFound ? rest : [rest substringToIndex:arrow.location];
            NSArray<NSString*>* parts = [who componentsSeparatedByString:@"·"];
            turn.speaker = live_text_trimmed(parts.firstObject);
            if (parts.count > 1) turn.language = live_text_trimmed(parts[1]);
            if (arrow.location != NSNotFound)
                turn.language = live_text_trimmed([rest substringFromIndex:arrow.location + 1]);
        }
        NSMutableArray<NSString*>* body = [NSMutableArray array];
        for (NSUInteger index = 1; index < lines.count; index++) {
            NSString* line = lines[index];
            if ([line hasPrefix:@"→"]) {
                turn.translation = live_text_trimmed([line substringFromIndex:1]);
            } else if (line.length) {
                [body addObject:line];
            }
        }
        turn.original = [body componentsJoinedByString:@" "];
        [turns addObject:turn];
    }
    return turns;
}
