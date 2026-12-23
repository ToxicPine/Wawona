#import "Bridge.h"
#import <dlfcn.h>

// WindowServer's own window stream sends a frame whenever a window changes, at
// its full resolution. ScreenCaptureKit works too, but it makes AppKit replace
// the window's own buttons with a sharing control. Both need the user to allow
// Screen Recording, and macOS shows its recording indicator for both.

typedef void (^StreamHandler)(int status, uint64_t time, IOSurfaceRef frame, const void *update);
typedef CFTypeRef (*StreamCreate)(CGWindowID window, uint64_t options, CFDictionaryRef properties,
                                  dispatch_queue_t queue, StreamHandler handler);
typedef CGError (*StreamControl)(CFTypeRef stream);

static StreamCreate create;
static StreamControl start, stop;

@interface Capture () <SCStreamOutput, SCStreamDelegate>
@end

@implementation Capture {
  CGWindowID _window;
  void (^_handler)(IOSurfaceRef frame);
  id _direct;
  SCStream *_stream;
  SCStreamConfiguration *_configuration;
  NSSize _size;
  BOOL _stopped;
}

+ (void)initialize {
  void *library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
  if (!library) return;
  create = (StreamCreate)dlsym(library, "SLSHWCaptureStreamCreateWithWindow");
  start = (StreamControl)dlsym(library, "SLDisplayStreamStart");
  stop = (StreamControl)dlsym(library, "SLDisplayStreamStop");
}

- (instancetype)initWithWindow:(CGWindowID)window
                          size:(NSSize)size
                       handler:(void (^)(IOSurfaceRef frame))handler {
  if ((self = [super init])) {
    _window = window;
    _size = size;
    _handler = [handler copy];
    [self begin];
  }
  return self;
}

- (void)begin {
  if (_stopped) return;
  if (!create || !start || !stop) return [self share];
  __weak Capture *weak = self;
  // The compositor draws the pointer, and where the real window lies means nothing.
  NSDictionary *properties = @{(__bridge id)kCGDisplayStreamShowCursor : @NO};
  CFTypeRef stream = create(_window, 0, (__bridge CFDictionaryRef)properties, dispatch_get_main_queue(),
                            ^(int status, uint64_t time, IOSurfaceRef frame, const void *update) {
                              if (frame) [weak deliver:frame];
                            });
  if (!stream) return [self share];
  _direct = CFBridgingRelease(stream);
  if (start(stream) != kCGErrorSuccess) {
    _direct = nil;
    [self share];
  }
}

- (void)deliver:(IOSurfaceRef)frame {
  if (!_stopped) _handler(frame);
}

- (void)resize:(NSSize)size {
  _size = size;
  if (!_stream) return;
  [self fit];
  [_stream updateConfiguration:_configuration completionHandler:nil];
}

- (void)stop {
  _stopped = YES;
  if (_direct) stop((__bridge CFTypeRef)_direct);
  _direct = nil;
  [_stream stopCaptureWithCompletionHandler:nil];
  _stream = nil;
}

#pragma mark ScreenCaptureKit

- (void)share {
  __weak Capture *weak = self;
  [SCShareableContent
      getShareableContentExcludingDesktopWindows:YES
                             onScreenWindowsOnly:NO
                               completionHandler:^(SCShareableContent *content, NSError *error) {
                                 dispatch_async(dispatch_get_main_queue(), ^{ [weak share:content]; });
                               }];
}

- (void)share:(SCShareableContent *)content {
  if (_stopped) return;
  for (SCWindow *window in content.windows) {
    if (window.windowID != _window) continue;
    _configuration = [SCStreamConfiguration new];
    _configuration.pixelFormat = kCVPixelFormatType_32BGRA;
    _configuration.showsCursor = NO;
    _configuration.ignoreShadowsSingleWindow = YES;
    _configuration.shouldBeOpaque = NO;
    _configuration.queueDepth = 4;
    _configuration.minimumFrameInterval = CMTimeMake(1, 120);
    _configuration.captureResolution = SCCaptureResolutionBest;
    [self fit];
    SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:window];
    _stream = [[SCStream alloc] initWithFilter:filter configuration:_configuration delegate:self];
    [_stream addStreamOutput:self
                        type:SCStreamOutputTypeScreen
          sampleHandlerQueue:dispatch_get_main_queue()
                       error:nil];
    [_stream startCaptureWithCompletionHandler:nil];
    return;
  }
  [self retry];  // A new window may miss the first list.
}

- (void)fit {
  _configuration.width = MAX(1, round(_size.width));
  _configuration.height = MAX(1, round(_size.height));
}

- (void)retry {
  __weak Capture *weak = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10), dispatch_get_main_queue(),
                 ^{ [weak share]; });
}

- (void)stream:(SCStream *)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sample
                   ofType:(SCStreamOutputType)type {
  NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false);
  if ([attachments.firstObject[SCStreamFrameInfoStatus] integerValue] != SCFrameStatusComplete) return;
  CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sample);
  IOSurfaceRef frame = pixels ? CVPixelBufferGetIOSurface(pixels) : NULL;
  if (frame) [self deliver:frame];
}

// Displays sleeping or disappearing end streams.
- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
  dispatch_async(dispatch_get_main_queue(), ^{
    if (self->_stream != stream) return;
    self->_stream = nil;
    [self retry];
  });
}
@end
