#import "GenmaiInputMode.h"
#import <Carbon/Carbon.h>

// On macOS 27 TISEnableInputSource can return noErr and leave the mode off.
// IntlPreferences is optional. Its grouped list only includes the parent,
// so use the actual TIS child and parent instead of searching by display name.
@protocol GenmaiModePreferences
- (instancetype)initWithInputSource:(TISInputSourceRef)source
                  parentInputSource:(nullable id)parent;
- (BOOL)isEnabled;
- (BOOL)isInputMode;
- (BOOL)allowToChangeEnablingState;
- (void)setEnabled:(BOOL)enabled;
@end

BOOL GenmaiEnableChildMode(CFTypeRef parentRef, CFTypeRef childRef) {
  if (CFGetTypeID(parentRef) != TISInputSourceGetTypeID() ||
      CFGetTypeID(childRef) != TISInputSourceGetTypeID()) return NO;
  TISInputSourceRef parent = (TISInputSourceRef)parentRef;
  TISInputSourceRef child = (TISInputSourceRef)childRef;
  @try {
    NSBundle *bundle = [NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/IntlPreferences.framework"];
    if (![bundle load]) return NO;
    Class cls = [bundle classNamed:@"IPInputSource"];
    if (![cls instancesRespondToSelector:@selector(initWithInputSource:parentInputSource:)] ||
        ![cls instancesRespondToSelector:@selector(isEnabled)] ||
        ![cls instancesRespondToSelector:@selector(isInputMode)] ||
        ![cls instancesRespondToSelector:@selector(allowToChangeEnablingState)] ||
        ![cls instancesRespondToSelector:@selector(setEnabled:)]) return NO;

    id<GenmaiModePreferences> owner =
        [(id<GenmaiModePreferences>)[cls alloc] initWithInputSource:parent parentInputSource:nil];
    if (![owner isEnabled] || [owner isInputMode]) return NO;
    id<GenmaiModePreferences> mode =
        [(id<GenmaiModePreferences>)[cls alloc] initWithInputSource:child parentInputSource:owner];
    if (![mode isInputMode] || ![mode allowToChangeEnablingState]) return NO;
    if (![mode isEnabled]) [mode setEnabled:YES];
    return [mode isEnabled];
  } @catch (NSException *exception) {
    return NO;
  }
}
