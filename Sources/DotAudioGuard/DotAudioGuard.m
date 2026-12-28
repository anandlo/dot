#import "DotAudioGuard.h"

NSString *const DotAudioGuardErrorDomain = @"DotAudioGuard";
NSString *const DotAudioGuardExceptionNameKey = @"DotAudioGuardExceptionName";

/// Puts the exception where Swift can read it.
static void DotAudioGuardFail(NSException *exception, NSError **error) {
    if (error == NULL) return;
    NSString *reason = exception.reason ?: @"no reason";
    *error = [NSError errorWithDomain:DotAudioGuardErrorDomain
                                 code:0
                             userInfo:@{
        DotAudioGuardExceptionNameKey: exception.name,
        NSLocalizedDescriptionKey: reason,
    }];
}

@implementation DotGuardedAudio

+ (BOOL)installTapOnNode:(AVAudioNode *)node
                     bus:(AVAudioNodeBus)bus
              bufferSize:(AVAudioFrameCount)bufferSize
                  format:(AVAudioFormat *)format
                   block:(AVAudioNodeTapBlock)block
                   error:(NSError **)error {
    @try {
        [node installTapOnBus:bus bufferSize:bufferSize format:format block:block];
        return YES;
    } @catch (NSException *exception) {
        DotAudioGuardFail(exception, error);
        return NO;
    }
}

+ (AVAudioInputNode *)inputNodeOfEngine:(AVAudioEngine *)engine error:(NSError **)error {
    @try {
        return engine.inputNode;
    } @catch (NSException *exception) {
        DotAudioGuardFail(exception, error);
        return nil;
    }
}

+ (BOOL)prepareEngine:(AVAudioEngine *)engine error:(NSError **)error {
    @try {
        [engine prepare];
        return YES;
    } @catch (NSException *exception) {
        DotAudioGuardFail(exception, error);
        return NO;
    }
}

+ (BOOL)removeTapOnNode:(AVAudioNode *)node
                    bus:(AVAudioNodeBus)bus
                  error:(NSError **)error {
    @try {
        [node removeTapOnBus:bus];
        return YES;
    } @catch (NSException *exception) {
        DotAudioGuardFail(exception, error);
        return NO;
    }
}

+ (AVAudioFormat *)inputFormatOfNode:(AVAudioNode *)node
                                 bus:(AVAudioNodeBus)bus
                               error:(NSError **)error {
    @try {
        return [node inputFormatForBus:bus];
    } @catch (NSException *exception) {
        DotAudioGuardFail(exception, error);
        return nil;
    }
}

+ (BOOL)stopEngine:(AVAudioEngine *)engine error:(NSError **)error {
    @try {
        [engine stop];
        return YES;
    } @catch (NSException *exception) {
        DotAudioGuardFail(exception, error);
        return NO;
    }
}

+ (BOOL)resetEngine:(AVAudioEngine *)engine error:(NSError **)error {
    @try {
        [engine reset];
        return YES;
    } @catch (NSException *exception) {
        DotAudioGuardFail(exception, error);
        return NO;
    }
}

+ (BOOL)startEngine:(AVAudioEngine *)engine error:(NSError **)error {
    @try {
        return [engine startAndReturnError:error];
    } @catch (NSException *exception) {
        DotAudioGuardFail(exception, error);
        return NO;
    }
}

@end
