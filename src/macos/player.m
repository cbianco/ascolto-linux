#import "player.h"
#import <AVFoundation/AVFoundation.h>
#include <stdlib.h>
#include <string.h>

/* 10 updates a second: smooth enough for the timeline, cheap enough for the UI. */
static const NSTimeInterval kAscoltoPlayerTick = 0.1;

@interface AscoltoCallPlayer ()
@property (nonatomic, strong) AVAudioPlayer* output;
@property (nonatomic, strong) NSTimer* timer;
/* Position used while no audio output exists (test substitution or a file the
 * system cannot decode) and the wall clock anchor that advances it. */
@property (nonatomic, assign) NSTimeInterval virtualPosition;
@property (nonatomic, assign) CFAbsoluteTime anchor;
@end

@implementation AscoltoCallPlayer

- (instancetype)initWithPath:(NSString*)path duration:(NSTimeInterval)duration {
    self = [super init];
    if (!self) return nil;
    _rate = 1.0;
    _duration = MAX(0, duration);
    const char* silent = getenv("ASCOLTO_SILENT_AUDIO");
    _silent = silent && *silent && strcmp(silent, "0") != 0;
    if (!_silent && path.length) [self openOutput:path];
    return self;
}

- (void)openOutput:(NSString*)path {
    NSError* error = nil;
    AVAudioPlayer* output = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path] error:&error];
    if (!output) { _failed = YES; return; }
    output.enableRate = YES;
    [output prepareToPlay];
    _output = output;
    if (output.duration > 0) _duration = output.duration;
}

- (NSTimeInterval)position {
    if (_output) return MIN(MAX(0, _output.currentTime), _duration);
    if (!_playing || !_silent) return _virtualPosition;
    NSTimeInterval elapsed = CFAbsoluteTimeGetCurrent() - _anchor;
    return MIN(_duration, _virtualPosition + elapsed * _rate);
}

- (void)setRate:(double)rate {
    double wanted = rate > 0 ? rate : 1.0;
    NSTimeInterval frozen = self.position;
    _rate = wanted;
    _virtualPosition = frozen;
    _anchor = CFAbsoluteTimeGetCurrent();
    if (_output && _playing) _output.rate = (float)wanted;
}

- (void)play {
    if (_playing || _duration <= 0) return;
    /* Outside the silent test mode, playback needs a decoded file. */
    if (!_silent && !_output) { _failed = YES; _playing = NO; return; }
    if (self.position >= _duration - 0.1) [self seekTo:0];
    if (_output) {
        _output.enableRate = YES;
        _output.rate = (float)_rate;
        if (![_output play]) { _failed = YES; _playing = NO; return; }
    } else {
        _virtualPosition = self.position;
        _anchor = CFAbsoluteTimeGetCurrent();
    }
    _playing = YES;
    [self startTimer];
}

- (void)pause {
    if (!_playing) return;
    /* Freeze the wall clock before the flag, which is what [self position] reads. */
    _virtualPosition = self.position;
    _anchor = CFAbsoluteTimeGetCurrent();
    _playing = NO;
    if (_output) [_output pause];
    [self stopTimer];
}

- (void)toggle {
    if (_playing) [self pause];
    else [self play];
}

- (void)seekTo:(NSTimeInterval)seconds {
    _virtualPosition = MIN(MAX(0, seconds), MAX(0, _duration));
    _anchor = CFAbsoluteTimeGetCurrent();
    if (_output) _output.currentTime = _virtualPosition;
}

- (void)skipBy:(NSTimeInterval)seconds {
    [self seekTo:self.position + seconds];
}

- (void)stop {
    [self pause];
    _output = nil;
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
        _virtualPosition = _duration;
        _anchor = CFAbsoluteTimeGetCurrent();
        _playing = NO;
        if (_output) [_output pause];
        [self stopTimer];
    }
    if (self.onTick) self.onTick();
}

- (void)dealloc {
    [_timer invalidate];
    [_output stop];
}

@end
