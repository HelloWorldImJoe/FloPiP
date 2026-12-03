#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN
/// The returned object owns the display; release it to disconnect it.
FOUNDATION_EXPORT id _Nullable OFMCreateVirtualDisplay(uint32_t width, uint32_t height,
    uint32_t scale, double refreshRate, uint32_t serial, CGDirectDisplayID *displayID);
NS_ASSUME_NONNULL_END
