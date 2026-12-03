#import "VirtualDisplayBridge.h"
#import <dispatch/dispatch.h>

// Isolate the private runtime interface. No private symbols are linked into the executable.
@protocol OFMDescriptor
- (void)setName:(NSString *)name;
- (void)setQueue:(dispatch_queue_t)queue;
- (void)setMaxPixelsWide:(uint32_t)width;
- (void)setMaxPixelsHigh:(uint32_t)height;
- (void)setSizeInMillimeters:(CGSize)size;
- (void)setSerialNum:(uint32_t)serial;
- (void)setSerialNumber:(uint32_t)serial;
- (void)setProductID:(uint32_t)product;
- (void)setVendorID:(uint32_t)vendor;
@end

@protocol OFMMode
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)hz;
@end

@protocol OFMSettings
- (void)setHiDPI:(unsigned int)hiDPI;
- (void)setModes:(NSArray *)modes;
@end

@protocol OFMDisplay
- (instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
- (CGDirectDisplayID)displayID;
@end

static BOOL supports(Class type, NSArray<NSString *> *selectors) {
    if (!type) return NO;
    for (NSString *name in selectors) {
        if (![type instancesRespondToSelector:NSSelectorFromString(name)]) return NO;
    }
    return YES;
}

id OFMCreateVirtualDisplay(uint32_t width, uint32_t height, uint32_t scale,
                           double refreshRate, uint32_t serial, CGDirectDisplayID *displayID) {
    *displayID = kCGNullDirectDisplay;
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    if (!supports(descriptorClass, @[@"setName:", @"setQueue:", @"setMaxPixelsWide:", @"setMaxPixelsHigh:",
                                    @"setSizeInMillimeters:", @"setSerialNum:", @"setProductID:", @"setVendorID:"]) ||
        !supports(modeClass, @[@"initWithWidth:height:refreshRate:"]) ||
        !supports(settingsClass, @[@"setHiDPI:", @"setModes:"]) ||
        !supports(displayClass, @[@"initWithDescriptor:", @"applySettings:", @"displayID"])) return nil;

    @try {
        NSObject<OFMDescriptor> *descriptor = [[descriptorClass alloc] init];
        [descriptor setName:@"FloPiP 保活屏"];
        [descriptor setQueue:dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0)];
        [descriptor setMaxPixelsWide:width * scale];
        [descriptor setMaxPixelsHigh:height * scale];
        [descriptor setSizeInMillimeters:CGSizeMake(25.4 * width / 110.0, 25.4 * height / 110.0)];
        [descriptor setSerialNum:serial];
        if ([descriptor respondsToSelector:@selector(setSerialNumber:)]) [descriptor setSerialNumber:serial];
        [descriptor setProductID:0x4F46];
        [descriptor setVendorID:0x4F46];
        id<OFMDisplay> display = [[displayClass alloc] initWithDescriptor:descriptor];
        id<OFMMode> mode = [[modeClass alloc] initWithWidth:width height:height refreshRate:refreshRate];
        id<OFMSettings> settings = [[settingsClass alloc] init];
        if (!display || !settings || !mode) return nil;
        [settings setHiDPI:scale == 2 ? 1 : 0];
        [settings setModes:@[mode]];
        if (![display applySettings:settings]) return nil;
        *displayID = [display displayID];
        return *displayID != kCGNullDirectDisplay ? display : nil;
    } @catch (NSException *exception) {
        return nil;
    }
}
