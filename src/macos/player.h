#import <Foundation/Foundation.h>

@class AVAudioPCMBuffer;

/* Plays one kept call recording for the call detail's Transcript tab. Turn
 * times are offsets inside the same files, so the transcript follows the audio.
 * A call keeps its two sides as mono files (microphone and call); older calls
 * keep one stereo file with MIC left and SYS right. Either way both voices are
 * mixed to mono and heard in both ears, in sync.
 * The audio output is the one thing a test may substitute: ASCOLTO_SILENT_AUDIO=1
 * keeps the identical timeline on the wall clock without opening a device, so a
 * test archive never makes a sound. Outside that mode a file the system cannot
 * decode reports a failure instead of pretending to play. */
@interface AscoltoCallPlayer : NSObject
/* Length of the timeline: the longest decoded file's, or the duration passed in. */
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
/* One stereo archive or the two channel files, played together. */
- (instancetype)initWithPaths:(NSArray<NSString*>*)paths duration:(NSTimeInterval)duration;
- (instancetype)initWithPath:(NSString*)path duration:(NSTimeInterval)duration;
- (void)play;
- (void)pause;
- (void)toggle;
- (void)seekTo:(NSTimeInterval)seconds;
- (void)skipBy:(NSTimeInterval)seconds;
/* Releases the output and the timer; the position stays where it was. */
- (void)stop;
/* Renders frames of the same playback graph offline, at the output's
 * stereo format, without an audio device: tests check what each ear hears. */
+ (AVAudioPCMBuffer*)renderPaths:(NSArray<NSString*>*)paths from:(NSTimeInterval)seconds frames:(uint32_t)frames;
@end
