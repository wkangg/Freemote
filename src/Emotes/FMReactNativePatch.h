#import <Foundation/Foundation.h>

// JS that makes our emotes on the React Native stream screen as wide as they are, and adds them to messages that came
// in before they loaded. It's the text of FMReactNativePatch.js (UTF-8, NUL-terminated), built into the dylib.
extern const char FMReactNativePatchSource[];
