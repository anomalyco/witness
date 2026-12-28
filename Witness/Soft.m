#import "Soft.h"

NSException *softly(void (NS_NOESCAPE ^work)(void)) {
    @try { work(); return nil; } @catch (NSException *e) { return e; }
}