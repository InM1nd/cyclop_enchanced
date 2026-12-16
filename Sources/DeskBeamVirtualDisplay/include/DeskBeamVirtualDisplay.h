#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// A second screen that exists only in software, for DeskBeam's Extend mode.
///
/// Wraps CoreGraphics' private `CGVirtualDisplay`, resolved at runtime, so
/// the app builds against the public SDK and an OS without the class just
/// gets nil. The display lives exactly as long as this object: drop the last
/// reference, or call `invalidate`, and macOS removes it.
@interface DeskBeamVirtualDisplay : NSObject

/// Whether this macOS has the classes at all.
@property (class, readonly) BOOL isSupported;

/// Zero once invalidated.
@property (readonly) CGDirectDisplayID displayID;

/// `width` × `height` are the PC monitor's physical pixels. `hiDPI` offers a
/// half-size @2x mode first, then the native one; without it the native
/// mode is the only one. Nil when the class is missing or macOS refuses.
- (nullable instancetype)initWithName:(NSString *)name
                                width:(uint32_t)width
                               height:(uint32_t)height
                                hiDPI:(BOOL)hiDPI
                          refreshRate:(double)refreshRate;

- (instancetype)init NS_UNAVAILABLE;

/// Removes the display now. Safe to call twice.
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
