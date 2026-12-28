#import <AVFAudio/AVFAudio.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Domain of an error made from an exception AVFAudio raised.
extern NSString *const DotAudioGuardErrorDomain;
/// The `userInfo` key of the exception's name.
extern NSString *const DotAudioGuardExceptionNameKey;

/// The AVFAudio calls that raise an Objective-C exception when the audio route
/// changes under them.
///
/// Swift cannot catch such an exception, and one that unwinds through a Swift
/// frame ends the process, so each call is made here and its exception comes
/// back as an `NSError`. An object that raised is in an unknown state: drop its
/// engine and make a new one.
@interface DotGuardedAudio : NSObject

+ (BOOL)installTapOnNode:(AVAudioNode *)node
                     bus:(AVAudioNodeBus)bus
              bufferSize:(AVAudioFrameCount)bufferSize
                  format:(nullable AVAudioFormat *)format
                   block:(AVAudioNodeTapBlock)block
                   error:(NSError **)error
    NS_SWIFT_NAME(installTap(on:bus:bufferSize:format:block:));

+ (nullable AVAudioInputNode *)inputNodeOfEngine:(AVAudioEngine *)engine
                                           error:(NSError **)error
    NS_SWIFT_NAME(inputNode(of:));

+ (BOOL)prepareEngine:(AVAudioEngine *)engine
                error:(NSError **)error NS_SWIFT_NAME(prepare(_:));

+ (BOOL)removeTapOnNode:(AVAudioNode *)node
                    bus:(AVAudioNodeBus)bus
                  error:(NSError **)error NS_SWIFT_NAME(removeTap(on:bus:));

+ (nullable AVAudioFormat *)inputFormatOfNode:(AVAudioNode *)node
                                          bus:(AVAudioNodeBus)bus
                                        error:(NSError **)error
    NS_SWIFT_NAME(inputFormat(of:bus:));

+ (BOOL)stopEngine:(AVAudioEngine *)engine
             error:(NSError **)error NS_SWIFT_NAME(stop(_:));

+ (BOOL)resetEngine:(AVAudioEngine *)engine
              error:(NSError **)error NS_SWIFT_NAME(reset(_:));

/// A start that fails without an exception keeps AVFAudio's own error.
+ (BOOL)startEngine:(AVAudioEngine *)engine
              error:(NSError **)error NS_SWIFT_NAME(start(_:));

@end

NS_ASSUME_NONNULL_END
