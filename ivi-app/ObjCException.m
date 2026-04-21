#import "ObjCException.h"

BOOL ObjCExceptionTry(void (^NS_NOESCAPE block)(void), NSError *_Nullable *_Nullable error) {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        if (error) {
            NSMutableDictionary *info = [NSMutableDictionary dictionary];
            info[NSLocalizedDescriptionKey] = exception.reason ?: exception.name ?: @"Unknown NSException";
            info[@"NSExceptionName"] = exception.name ?: @"";
            if (exception.userInfo) info[@"NSExceptionUserInfo"] = exception.userInfo;
            *error = [NSError errorWithDomain:@"com.cortex.ivi.ObjCException"
                                         code:-1
                                     userInfo:info];
        }
        return NO;
    }
}
