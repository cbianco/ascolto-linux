#import <Foundation/Foundation.h>

/* Plays one kept call recording for the call detail's Transcript tab. Turn
 * times are offsets inside the same file, so the transcript follows the audio.
 * The audio output is the one thing a test may substitute: ASCOLTO_SILENT_AUDIO=1
 * keeps the identical timeline on the wall clock without opening a device, so a
 * test archive never makes a sound. Outside that mode a file the system cannot
 * decode reports a failure instead of pretending to play. */
@interface AscoltoCallPlayer : NSObject
/* Length of the timeline: the decoded file's, or the duration passed in. */
@property (nonatomic, readonly) NSTimeInterval duration;
/* Where playback is now, in seconds from the start of the recording. */
@property (nonatomic, readonly) NSTimeInterval position;
@property (nonatomic, readonly) BOOL playing;
/* 1, 1.5 or 2. Set while playing without losing the current position. */
@property (nonatomic, assign) double rate;
/* YES when no audio device is used: the test substitution. */
@property (nonatomic, readonly) BOOL silent;
/* Set when the recording could not be decoded or played: the timeline stays
 * where it was instead of pretending to advance. */
@property (nonatomic, readonly) BOOL failed;
/* Called on the main queue on every tick while playing and when it ends. */
@property (nonatomic, copy) void (^onTick)(void);
- (instancetype)initWithPath:(NSString*)path duration:(NSTimeInterval)duration;
- (void)play;
- (void)pause;
- (void)toggle;
- (void)seekTo:(NSTimeInterval)seconds;
- (void)skipBy:(NSTimeInterval)seconds;
/* Releases the output and the timer; the position stays where it was. */
- (void)stop;
@end
