#import "player.h"
#import <AVFoundation/AVFoundation.h>
#include <mach/mach_time.h>
#include <stdlib.h>
#include <string.h>

/* 10 updates a second: smooth enough for the timeline, cheap enough for the UI. */
static const NSTimeInterval kAscoltoPlayerTick = 0.1;

/* The playback graph shared by the device and the offline test render: every
 * file feeds one mixer whose mono output carries both voices (a stereo
 * archive is downmixed there), then the rate changes in a time-pitch unit and
 * the main mixer spreads the mono signal to both ears. */
@interface AscoltoPlaybackGraph : NSObject
@property (nonatomic, strong) AVAudioEngine* engine;
@property (nonatomic, strong) NSArray<AVAudioFile*>* files;
@property (nonatomic, strong) NSArray<AVAudioPlayerNode*>* nodes;
@property (nonatomic, strong) AVAudioUnitTimePitch* pitch;
@property (nonatomic, assign) double sampleRate;
@property (nonatomic, assign) AVAudioFramePosition length;
@end

@implementation AscoltoPlaybackGraph

+ (instancetype)graphWithPaths:(NSArray<NSString*>*)paths offlineFrames:(AVAudioFrameCount)offline {
    if (!paths.count) return nil;
    AscoltoPlaybackGraph* graph = [AscoltoPlaybackGraph new];
    NSMutableArray<AVAudioFile*>* files = [NSMutableArray array];
    for (NSString* path in paths) {
        NSError* error = nil;
        AVAudioFile* file = [[AVAudioFile alloc] initForReading:[NSURL fileURLWithPath:path] error:&error];
        if (!file || file.length <= 0) return nil;
        [files addObject:file];
    }
    graph.files = files;
    graph.sampleRate = files.firstObject.processingFormat.sampleRate;
    for (AVAudioFile* file in files) graph.length = MAX(graph.length, file.length);
    AVAudioEngine* engine = [AVAudioEngine new];
    if (offline) {
        AVAudioFormat* output = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:graph.sampleRate channels:2];
        NSError* error = nil;
        if (![engine enableManualRenderingMode:AVAudioEngineManualRenderingModeOffline format:output
                             maximumFrameCount:offline error:&error]) return nil;
    }
    AVAudioMixerNode* voices = [AVAudioMixerNode new];
    AVAudioUnitTimePitch* pitch = [AVAudioUnitTimePitch new];
    [engine attachNode:voices];
    [engine attachNode:pitch];
    NSMutableArray<AVAudioPlayerNode*>* nodes = [NSMutableArray array];
    for (AVAudioFile* file in files) {
        AVAudioPlayerNode* node = [AVAudioPlayerNode new];
        [engine attachNode:node];
        [engine connect:node to:voices format:file.processingFormat];
        [nodes addObject:node];
    }
    AVAudioFormat* mono = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:graph.sampleRate channels:1];
    [engine connect:voices to:pitch format:mono];
    [engine connect:pitch to:engine.mainMixerNode format:mono];
    graph.engine = engine;
    graph.nodes = nodes;
    graph.pitch = pitch;
    return graph;
}

/* Every file from the same frame; the caller starts the nodes together. */
- (void)scheduleFrom:(AVAudioFramePosition)frame {
    for (NSUInteger index = 0; index < self.nodes.count; index++) {
        AVAudioPlayerNode* node = self.nodes[index];
        AVAudioFile* file = self.files[index];
        [node stop];
        if (frame >= file.length) continue;
        [node scheduleSegment:file startingFrame:frame frameCount:(AVAudioFrameCount)(file.length - frame)
                       atTime:nil completionHandler:nil];
    }
}

/* One host time in the near future for all nodes keeps the two sides aligned. */
- (void)playNodes {
    uint64_t now = mach_absolute_time();
    mach_timebase_info_data_t base;
    mach_timebase_info(&base);
    uint64_t delay = (uint64_t)(0.05 * 1e9) * base.denom / base.numer;
    AVAudioTime* start = self.engine.isInManualRenderingMode ? nil : [AVAudioTime timeWithHostTime:now + delay];
    for (AVAudioPlayerNode* node in self.nodes) [node playAtTime:start];
}

/* Frames played since the nodes started, in the files' own rate. */
- (AVAudioFramePosition)playedFrames {
    AVAudioPlayerNode* node = self.nodes.firstObject;
    AVAudioTime* nodeTime = node.lastRenderTime;
    if (!nodeTime || !node.isPlaying) return 0;
    AVAudioTime* playerTime = [node playerTimeForNodeTime:nodeTime];
    return playerTime ? MAX(0, playerTime.sampleTime) : 0;
}
@end

@interface AscoltoCallPlayer ()
@property (nonatomic, strong) AscoltoPlaybackGraph* graph;
@property (nonatomic, strong) NSTimer* timer;
/* Position used while no audio output exists (test substitution or a file the
 * system cannot decode) and the wall clock anchor that advances it. With an
 * output it is where the nodes were last scheduled from. */
@property (nonatomic, assign) NSTimeInterval virtualPosition;
@property (nonatomic, assign) CFAbsoluteTime anchor;
@end

@implementation AscoltoCallPlayer

- (instancetype)initWithPath:(NSString*)path duration:(NSTimeInterval)duration {
    return [self initWithPaths:path.length ? @[path] : @[] duration:duration];
}

- (instancetype)initWithPaths:(NSArray<NSString*>*)paths duration:(NSTimeInterval)duration {
    self = [super init];
    if (!self) return nil;
    _rate = 1.0;
    _duration = MAX(0, duration);
    const char* silent = getenv("ASCOLTO_SILENT_AUDIO");
    _silent = silent && *silent && strcmp(silent, "0") != 0;
    if (!_silent && paths.count) {
        _graph = [AscoltoPlaybackGraph graphWithPaths:paths offlineFrames:0];
        if (!_graph) _failed = YES;
        else if (_graph.sampleRate > 0) _duration = (NSTimeInterval)_graph.length / _graph.sampleRate;
    }
    return self;
}

- (NSTimeInterval)position {
    if (_graph && _playing) {
        NSTimeInterval played = (NSTimeInterval)[_graph playedFrames] / _graph.sampleRate;
        return MIN(_duration, _virtualPosition + played);
    }
    if (!_playing || !_silent) return _virtualPosition;
    NSTimeInterval elapsed = CFAbsoluteTimeGetCurrent() - _anchor;
    return MIN(_duration, _virtualPosition + elapsed * _rate);
}

- (void)setRate:(double)rate {
    double wanted = rate > 0 ? rate : 1.0;
    NSTimeInterval frozen = self.position;
    _rate = wanted;
    _anchor = CFAbsoluteTimeGetCurrent();
    if (_graph) {
        /* The played frame count restarts with the nodes, so a rate change
           keeps the timeline by rescheduling from where it is. */
        _graph.pitch.rate = (float)wanted;
        if (_playing) [self restartGraphAt:frozen];
        else _virtualPosition = frozen;
    } else {
        _virtualPosition = frozen;
    }
}

- (BOOL)restartGraphAt:(NSTimeInterval)seconds {
    _virtualPosition = MIN(MAX(0, seconds), _duration);
    [_graph scheduleFrom:(AVAudioFramePosition)(_virtualPosition * _graph.sampleRate)];
    if (!_graph.engine.isRunning) {
        NSError* error = nil;
        if (![_graph.engine startAndReturnError:&error]) return NO;
    }
    [_graph playNodes];
    return YES;
}

- (void)play {
    if (_playing || _duration <= 0) return;
    /* Outside the silent test mode, playback needs decoded files. */
    if (!_silent && !_graph) { _failed = YES; _playing = NO; return; }
    if (self.position >= _duration - 0.1) [self seekTo:0];
    if (_graph) {
        _graph.pitch.rate = (float)_rate;
        if (![self restartGraphAt:_virtualPosition]) { _failed = YES; _playing = NO; return; }
    } else {
        _virtualPosition = self.position;
        _anchor = CFAbsoluteTimeGetCurrent();
    }
    _playing = YES;
    [self startTimer];
}

- (void)pause {
    if (!_playing) return;
    /* Freeze the timeline before the flag, which is what [self position] reads. */
    _virtualPosition = self.position;
    _anchor = CFAbsoluteTimeGetCurrent();
    _playing = NO;
    if (_graph) {
        for (AVAudioPlayerNode* node in _graph.nodes) [node stop];
        [_graph.engine pause];
    }
    [self stopTimer];
}

- (void)toggle {
    if (_playing) [self pause];
    else [self play];
}

- (void)seekTo:(NSTimeInterval)seconds {
    NSTimeInterval target = MIN(MAX(0, seconds), MAX(0, _duration));
    _anchor = CFAbsoluteTimeGetCurrent();
    if (_graph && _playing) [self restartGraphAt:target];
    else _virtualPosition = target;
}

- (void)skipBy:(NSTimeInterval)seconds {
    [self seekTo:self.position + seconds];
}

- (void)stop {
    [self pause];
    [_graph.engine stop];
    _graph = nil;
    [self stopTimer];
}

- (void)startTimer {
    [self stopTimer];
    __weak AscoltoCallPlayer* weakSelf = self;
    self.timer = [NSTimer timerWithTimeInterval:kAscoltoPlayerTick repeats:YES block:^(NSTimer* timer) {
        (void)timer;
        [weakSelf tick];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
}

- (void)stopTimer {
    [self.timer invalidate];
    self.timer = nil;
}

- (void)tick {
    if (_playing && self.position >= _duration - 0.001) {
        [self pause];
        _virtualPosition = _duration;
    }
    if (self.onTick) self.onTick();
}

- (void)dealloc {
    [_timer invalidate];
    [_graph.engine stop];
}

+ (AVAudioPCMBuffer*)renderPaths:(NSArray<NSString*>*)paths frames:(uint32_t)frames {
    AscoltoPlaybackGraph* graph = [AscoltoPlaybackGraph graphWithPaths:paths offlineFrames:frames];
    if (!graph) return nil;
    NSError* error = nil;
    if (![graph.engine startAndReturnError:&error]) return nil;
    [graph scheduleFrom:0];
    [graph playNodes];
    AVAudioPCMBuffer* buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:graph.engine.manualRenderingFormat
                                                             frameCapacity:frames];
    AVAudioEngineManualRenderingStatus status = [graph.engine renderOffline:frames toBuffer:buffer error:&error];
    [graph.engine stop];
    return status == AVAudioEngineManualRenderingStatusSuccess ? buffer : nil;
}

@end
