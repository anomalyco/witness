#import <Foundation/Foundation.h>

/// Runs work that may throw an Objective-C exception, which Swift can't catch, and returns the exception instead of ending the app.
NSException *_Nullable softly(void (NS_NOESCAPE ^_Nonnull work)(void));