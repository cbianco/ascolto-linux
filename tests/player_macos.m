#import <AVFoundation/AVFoundation.h>
#import "../src/macos/player.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <unistd.h>

/* Writes one second of AAC with a tone on the selected channel after start. */
static NSString *write_tone(NSString *path, int channels, int toneChannel, int rate, double start) {
  NSDictionary *settings = @{AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @(rate),
                             AVNumberOfChannelsKey: @(channels), AVEncoderBitRateKey: @((rate == 48000 ? 64000 : 24000) * channels)};
  NSError *error = nil;
  AVAudioFile *file = [[AVAudioFile alloc] initForWriting:[NSURL fileURLWithPath:path] settings:settings
                                             commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:&error];
  if (!file) fprintf(stderr, "%s: %s\n", path.UTF8String, error.localizedDescription.UTF8String);
  assert(file);
  AVAudioFrameCount frames = rate;
  AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:frames];
  buffer.frameLength = frames;
  for (int ch = 0; ch < channels; ch++)
    for (AVAudioFrameCount i = 0; i < frames; i++)
      buffer.floatChannelData[ch][i] = ch == toneChannel && i >= rate * start ? 0.5f * sinf(2.0f * (float)M_PI * 440.0f * i / rate) : 0.0f;
  assert([file writeFromBuffer:buffer error:&error]);
  return path;
}

static void ears(AVAudioPCMBuffer *buffer, double *left, double *right, double *difference) {
  *left = *right = *difference = 0;
  assert(buffer && buffer.format.channelCount == 2);
  /* Skip the encoder's priming at the start. */
  for (AVAudioFrameCount i = 4000; i < buffer.frameLength; i++) {
    float l = buffer.floatChannelData[0][i], r = buffer.floatChannelData[1][i];
    *left += l * l; *right += r * r; *difference += (l - r) * (l - r);
  }
}

int main(void) {
  @autoreleasepool {
    char directory[] = "/tmp/ascolto-player-XXXXXX";
    assert(mkdtemp(directory));
    NSString *root = @(directory);
    double left, right, difference;

    /* New calls: the voice on the microphone file reaches both ears equally. */
    NSString *mic = write_tone([root stringByAppendingPathComponent:@"microphone.m4a"], 1, 0, 16000, 0);
    NSString *call = write_tone([root stringByAppendingPathComponent:@"call.m4a"], 1, -1, 16000, 0);
    ears([AscoltoCallPlayer renderPaths:@[mic, call] from:0 frames:12000], &left, &right, &difference);
    assert(left > 1.0 && right > 1.0 && difference < left * 1e-6);
    /* The call side is heard too, in both ears. */
    NSString *mic2 = write_tone([root stringByAppendingPathComponent:@"microphone-silent.m4a"], 1, -1, 16000, 0);
    NSString *call2 = write_tone([root stringByAppendingPathComponent:@"call-voice.m4a"], 1, 0, 16000, 0);
    ears([AscoltoCallPlayer renderPaths:@[mic2, call2] from:0 frames:12000], &left, &right, &difference);
    assert(left > 1.0 && right > 1.0 && difference < left * 1e-6);

    /* Older calls: a voice only on the left of the stereo archive is heard
     * in both ears, not just the left one. */
    NSString *stereo = write_tone([root stringByAppendingPathComponent:@"recording.m4a"], 2, 0, 16000, 0);
    ears([AscoltoCallPlayer renderPaths:@[stereo] from:0 frames:12000], &left, &right, &difference);
    assert(left > 1.0 && right > 1.0 && difference < left * 1e-6);

    /* The device player reads both files' length as the timeline. */
    AscoltoCallPlayer *player = [[AscoltoCallPlayer alloc] initWithPaths:@[mic, call] duration:99];
    assert(!player.failed && fabs(player.duration - 1.0) < 0.1);
    NSString *late = write_tone([root stringByAppendingPathComponent:@"late.m4a"], 1, 0, 48000, 0.6);
    AscoltoCallPlayer *mixed = [[AscoltoCallPlayer alloc] initWithPaths:@[mic2, late] duration:99];
    assert(!mixed.failed && fabs(mixed.duration - 1.0) < .02);
    [mixed seekTo:.65];
    assert(fabs(mixed.position - .65) < .001);
    ears([AscoltoCallPlayer renderPaths:@[mic2, late] from:mixed.position frames:5500], &left, &right, &difference);
    assert(left > 1.0 && right > 1.0 && difference < left * 1e-6);
    /* Drive the device player's transport on an offline output clock. */
    AVAudioEngine *engine = [mixed valueForKeyPath:@"graph.engine"];
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:16000 channels:2];
    assert([engine enableManualRenderingMode:AVAudioEngineManualRenderingModeOffline format:format maximumFrameCount:1024 error:NULL]);
    AVAudioPCMBuffer *quantum = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:1024];
    [mixed play];
    for (int i = 0; i < 2; i++)
      assert([engine renderOffline:1024 toBuffer:quantum error:NULL] == AVAudioEngineManualRenderingStatusSuccess);
    [mixed pause];
    assert(!mixed.playing && mixed.position > .68 && mixed.position < .85);
    [mixed play];
    for (int i = 0; i < 8; i++)
      assert([engine renderOffline:1024 toBuffer:quantum error:NULL] == AVAudioEngineManualRenderingStatusSuccess);
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.15]];
    assert(!mixed.playing && fabs(mixed.position - mixed.duration) < .001);
    AscoltoCallPlayer *missing = [[AscoltoCallPlayer alloc] initWithPaths:@[[root stringByAppendingPathComponent:@"none.m4a"]] duration:5];
    assert(missing.failed);
    puts("Call player: both channel files and an older stereo archive play mixed in both ears, "
         "with the files' own length as the timeline PASS");
  }
  return 0;
}
