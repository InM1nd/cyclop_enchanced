#import "DeskBeamVirtualDisplay.h"
#import <math.h>

// The private classes are only ever messaged through these protocols, never
// named as classes: naming one would emit a `_OBJC_CLASS_$_CGVirtual…`
// reference the public SDK's stubs may not export, and fail at link time.

@protocol DBVDescriptor <NSObject>
@property (retain, nonatomic) dispatch_queue_t queue;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@property (nonatomic) CGPoint whitePoint;
@end

@protocol DBVMode <NSObject>
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

@protocol DBVSettings <NSObject>
@property (nonatomic) unsigned int hiDPI;
@property (retain, nonatomic) NSArray *modes;
@end

@protocol DBVDisplay <NSObject>
- (instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
@property (readonly, nonatomic) unsigned int displayID;
@end

@implementation DeskBeamVirtualDisplay {
    id<DBVDisplay> _display;
}

+ (BOOL)isSupported {
    return NSClassFromString(@"CGVirtualDisplay") && NSClassFromString(@"CGVirtualDisplayDescriptor")
        && NSClassFromString(@"CGVirtualDisplaySettings") && NSClassFromString(@"CGVirtualDisplayMode");
}

- (instancetype)initWithName:(NSString *)name
                       width:(uint32_t)width
                      height:(uint32_t)height
                       hiDPI:(BOOL)hiDPI
                 refreshRate:(double)refreshRate {
    if (!(self = [super init])) return nil;
    if (!DeskBeamVirtualDisplay.isSupported || width < 2 || height < 2) return nil;

    id<DBVDescriptor> descriptor = [[NSClassFromString(@"CGVirtualDisplayDescriptor") alloc] init];
    if (![descriptor respondsToSelector:@selector(setMaxPixelsWide:)]) return nil;
    descriptor.queue = dispatch_get_main_queue();
    descriptor.name = name;
    descriptor.maxPixelsWide = width;
    descriptor.maxPixelsHigh = height;
    // A desk monitor's diagonal, split by the aspect: 24" for 1080p, 27" for
    // 1440p, 34" for ultrawide. Only used to compute DPI, so close is enough.
    double inches = width >= 3440 ? 34 : (width >= 2560 ? 27 : 24);
    double diagonal = hypot(width, height);
    descriptor.sizeInMillimeters = CGSizeMake(inches * 25.4 * width / diagonal, inches * 25.4 * height / diagonal);
    // Non-zero, and stable per size, so macOS remembers the arrangement.
    descriptor.vendorID = 0xDB3A;
    descriptor.productID = (width ^ (height << 16)) & 0xFFFF;
    descriptor.serialNum = width * 10000 + height;
    // sRGB primaries. Left at zero, colors come out tinted.
    if ([descriptor respondsToSelector:@selector(setWhitePoint:)]) {
        descriptor.redPrimary = CGPointMake(0.6400, 0.3300);
        descriptor.greenPrimary = CGPointMake(0.3000, 0.6000);
        descriptor.bluePrimary = CGPointMake(0.1500, 0.0600);
        descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
    }

    id<DBVDisplay> display = [(id<DBVDisplay>)[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
    if (!display || display.displayID == 0) return nil;

    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    NSMutableArray *modes = [NSMutableArray array];
    if (hiDPI) {
        // HiDPI modes are in points, backed by twice the pixels.
        [modes addObject:[(id<DBVMode>)[modeClass alloc] initWithWidth:width / 2 height:height / 2 refreshRate:refreshRate]];
    }
    [modes addObject:[(id<DBVMode>)[modeClass alloc] initWithWidth:width height:height refreshRate:refreshRate]];

    id<DBVSettings> settings = [[NSClassFromString(@"CGVirtualDisplaySettings") alloc] init];
    settings.hiDPI = hiDPI ? 1 : 0;
    settings.modes = modes;
    if (![display applySettings:settings]) return nil;

    _display = display;
    return self;
}

- (CGDirectDisplayID)displayID {
    @synchronized (self) {
        return _display ? _display.displayID : 0;
    }
}

- (void)invalidate {
    @synchronized (self) {
        _display = nil;
    }
}

@end
