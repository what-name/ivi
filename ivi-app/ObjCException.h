#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block` inside an Objective-C `@try/@catch`. Swift cannot natively
/// catch NSException, so CoreAudio-style throws (e.g. `AVAudioNode installTap`
/// when a tap is already installed, or format mismatches) terminate the app.
/// Call via this shim and get a Swift-catchable error instead of SIGABRT.
BOOL ObjCExceptionTry(void (^NS_NOESCAPE block)(void), NSError *_Nullable *_Nullable error);

NS_ASSUME_NONNULL_END
