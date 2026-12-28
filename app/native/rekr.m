#import "rekr.h"
#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <ImageIO/ImageIO.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>
#include <sys/resource.h>

#if !__has_feature(objc_arc)
#error "Build with -fobjc-arc"
#endif

#ifndef REKR_PASTEBOARD // the native test swaps in a private one
#define REKR_PASTEBOARD NSPasteboard.generalPasteboard
#endif

static NSString *str(const uint8_t *p, size_t n) {
  return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}

static void logError(NSString *what, NSError *e) {
  if (e) fprintf(stderr, "rekr: %s: %s (%s %ld)\n", what.UTF8String, e.localizedDescription.UTF8String, e.domain.UTF8String, (long)e.code);
}

// MARK: Events

static NSMutableArray<NSNumber *> *queue;

static void push(uint32_t event) {
  dispatch_async(dispatch_get_main_queue(), ^{
    [queue addObject:@(event)];
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                        location:NSZeroPoint modifierFlags:0 timestamp:0
                                    windowNumber:0 context:nil subtype:0 data1:0 data2:0]
             atStart:NO];
  });
}

uint32_t rekr_next_event(void) {
  while (queue.count == 0) {
    @autoreleasepool {
      NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.distantFuture
                                         inMode:NSDefaultRunLoopMode dequeue:YES];
      if (e) [NSApp sendEvent:e];
      [NSApp updateWindows];
    }
  }
  uint32_t event = queue.firstObject.unsignedIntValue;
  [queue removeObjectAtIndex:0];
  return event;
}

// MARK: Microphones

static NSArray<AVCaptureDevice *> *microphones(void) {
  return [AVCaptureDeviceDiscoverySession
      discoverySessionWithDeviceTypes:@[ AVCaptureDeviceTypeMicrophone, AVCaptureDeviceTypeExternal ]
                            mediaType:AVMediaTypeAudio position:AVCaptureDevicePositionUnspecified].devices;
}

// nil when the Mac's default is chosen, or the chosen one is unplugged.
static AVCaptureDevice *chosenMic(void) {
  NSString *want = [NSUserDefaults.standardUserDefaults stringForKey:@"micDevice"];
  for (AVCaptureDevice *d in microphones()) if ([d.uniqueID isEqual:want]) return d;
  return nil;
}

static NSString *micTitle(BOOL on) {
  if (!on) return @"Mic off";
  NSString *n = chosenMic().localizedName;
  if (!n) return @"Mic on";
  return n.length > 18 ? [[n substringToIndex:17] stringByAppendingString:@"…"] : n;
}

// MARK: Recorder

@interface Recorder : NSObject <SCStreamOutput, SCStreamDelegate>
@property(nonatomic) NSImage *thumb;
@property(nonatomic) NSUInteger frames, dropped;
@property(nonatomic, copy) void (^onStart)(void);
@property(nonatomic, copy) void (^onEnd)(BOOL ok);
@end

@implementation Recorder {
  SCStream *_stream;
  AVAssetWriter *_writer;
  AVAssetWriterInput *_video, *_mic;
  dispatch_queue_t _q;
  BOOL _started, _ending;
}

- (void)startWithFilter:(SCContentFilter *)filter
                 source:(CGRect)source // points, empty for everything
                    mic:(BOOL)mic
                   h264:(BOOL)h264
                    url:(NSURL *)url {
  _q = dispatch_queue_create("rekr.capture", dispatch_queue_attr_make_with_qos_class(
      DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
  CGSize points = CGRectIsEmpty(source) ? filter.contentRect.size : source.size;
  double scale = filter.pointPixelScale;
  // The H.264 hardware encoder tops out at 4096 pixels a side.
  double side = MAX(points.width, points.height) * scale;
  if (h264 && side > 4096) scale *= 4096 / side;
  size_t w = MAX(2, (size_t)(points.width * scale) & ~1ul);
  size_t h = MAX(2, (size_t)(points.height * scale) & ~1ul);

  SCStreamConfiguration *c = [SCStreamConfiguration new];
  c.width = w;
  c.height = h;
  if (!CGRectIsEmpty(source)) c.sourceRect = source;
  c.minimumFrameInterval = CMTimeMake(1, 60);
  c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange; // what the encoder wants: no conversion
  c.colorSpaceName = kCGColorSpaceSRGB;
  c.colorMatrix = kCGDisplayStreamYCbCrMatrix_ITU_R_709_2;
  c.queueDepth = 6;
  c.showsCursor = YES;
  c.captureMicrophone = mic;
  if (mic) c.microphoneCaptureDeviceID = chosenMic().uniqueID; // nil means the Mac's default

  NSError *err = nil;
  _writer = [AVAssetWriter assetWriterWithURL:url fileType:AVFileTypeMPEG4 error:&err];
  if (!_writer) return [self end:NO];
  _writer.shouldOptimizeForNetworkUse = NO; // would rewrite the whole file on stop
  NSMutableDictionary *comp = [@{
    AVVideoQualityKey : @0.45, // small text stays sharp; higher only grows the file
    AVVideoExpectedSourceFrameRateKey : @60,
    AVVideoMaxKeyFrameIntervalDurationKey : @4,
    AVVideoAllowFrameReorderingKey : @NO,
  } mutableCopy];
  _video = [AVAssetWriterInput
      assetWriterInputWithMediaType:AVMediaTypeVideo
                     outputSettings:@{
                       AVVideoCodecKey : h264 ? AVVideoCodecTypeH264 : AVVideoCodecTypeHEVC,
                       AVVideoWidthKey : @(w),
                       AVVideoHeightKey : @(h),
                       AVVideoCompressionPropertiesKey : comp,
                       AVVideoColorPropertiesKey : @{
                         AVVideoColorPrimariesKey : AVVideoColorPrimaries_ITU_R_709_2,
                         AVVideoTransferFunctionKey : AVVideoTransferFunction_ITU_R_709_2,
                         AVVideoYCbCrMatrixKey : AVVideoYCbCrMatrix_ITU_R_709_2,
                       },
                     }];
  _video.expectsMediaDataInRealTime = YES;
  if (![_writer canAddInput:_video]) {
    fprintf(stderr, "rekr: video settings refused\n");
    return [self end:NO];
  }
  [_writer addInput:_video];
  if (mic) {
    _mic = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                              outputSettings:@{
                                                AVFormatIDKey : @(kAudioFormatMPEG4AAC),
                                                AVSampleRateKey : @48000,
                                                AVNumberOfChannelsKey : @1,
                                                AVEncoderBitRateKey : @96000,
                                              }];
    _mic.expectsMediaDataInRealTime = YES;
    [_writer addInput:_mic];
  }
  if (![_writer startWriting]) return [self end:NO];

  _stream = [[SCStream alloc] initWithFilter:filter configuration:c delegate:self];
  [_stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:_q error:&err];
  if (mic) [_stream addStreamOutput:self type:SCStreamOutputTypeMicrophone sampleHandlerQueue:_q error:&err];
  [_stream startCaptureWithCompletionHandler:^(NSError *e) {
    logError(@"start capture", e);
    if (e) dispatch_async(self->_q, ^{ [self end:NO]; });
  }];
}

- (void)stream:(SCStream *)s didOutputSampleBuffer:(CMSampleBufferRef)b ofType:(SCStreamOutputType)type {
  if (_ending || !CMSampleBufferIsValid(b)) return;
  if (type == SCStreamOutputTypeMicrophone) {
    if (_started && _mic.readyForMoreMediaData) [_mic appendSampleBuffer:b];
    return;
  }
  CVPixelBufferRef px = CMSampleBufferGetImageBuffer(b);
  NSArray *info = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(b, false);
  if (!px || [info.firstObject[SCStreamFrameInfoStatus] integerValue] != SCFrameStatusComplete) return;
  if (!_started) {
    _started = YES;
    [_writer startSessionAtSourceTime:CMSampleBufferGetPresentationTimeStamp(b)];
    CGImageRef full = NULL;
    if (VTCreateCGImageFromCVPixelBuffer(px, NULL, &full) == noErr && full) {
      self.thumb = [Recorder shrink:full];
      CGImageRelease(full);
    }
    if (self.onStart) self.onStart();
  }
  if (_video.readyForMoreMediaData && [_video appendSampleBuffer:b]) self.frames++;
  else self.dropped++;
}

// Fills a 60x40 point thumbnail, cropped from the middle.
+ (NSImage *)shrink:(CGImageRef)full {
  size_t W = 120, H = 80;
  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
  CGContextRef c = CGBitmapContextCreate(NULL, W, H, 8, 0, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
  CGColorSpaceRelease(cs);
  if (!c) return nil;
  double iw = CGImageGetWidth(full), ih = CGImageGetHeight(full), k = MAX(W / iw, H / ih);
  CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
  CGContextDrawImage(c, CGRectMake((W - iw * k) / 2, (H - ih * k) / 2, iw * k, ih * k), full);
  CGImageRef small = CGBitmapContextCreateImage(c);
  CGContextRelease(c);
  NSImage *img = [[NSImage alloc] initWithCGImage:small size:NSMakeSize(60, 40)];
  CGImageRelease(small);
  return img;
}

- (void)stop {
  CMTime now = CMClockGetTime(CMClockGetHostTimeClock());
  dispatch_async(_q, ^{ [self finishAt:now]; });
}

// Must run on _q.
- (void)finishAt:(CMTime)now {
  if (_ending) return;
  if (!_started) return [self end:NO];
  _ending = YES;
  [_stream stopCaptureWithCompletionHandler:^(NSError *e) {}];
  // A still screen sends no frames, so hold the last one until the stop.
  [_writer endSessionAtSourceTime:now];
  [_video markAsFinished];
  [_mic markAsFinished];
  [_writer finishWritingWithCompletionHandler:^{
    if (self.onEnd) self.onEnd(self->_writer.status == AVAssetWriterStatusCompleted);
  }];
}

- (void)end:(BOOL)ok {
  if (_ending) return;
  _ending = YES;
  logError(@"write file", _writer.error);
  [_stream stopCaptureWithCompletionHandler:^(NSError *e) {}];
  if (_writer.status == AVAssetWriterStatusWriting) [_writer cancelWriting];
  if (self.onEnd) self.onEnd(ok);
}

// Closed window, unplugged display, or "Stop sharing" in the menu bar: keep what we have.
- (void)stream:(SCStream *)s didStopWithError:(NSError *)error {
  logError(@"capture stopped", error);
  if (_q) [self stop];
}
@end

// MARK: Pill

@interface Pill : NSPanel
@end
@implementation Pill
- (BOOL)canBecomeKeyWindow { return NO; }
@end

@interface PillButton : NSButton
@property(nonatomic) uint32_t event;
@end
@implementation PillButton
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (NSSize)intrinsicContentSize {
  NSSize s = super.intrinsicContentSize;
  return NSMakeSize(self.title.length ? s.width + 28 : 40, 40);
}
@end

static NSColor *rgb(uint32_t v) {
  return [NSColor colorWithSRGBRed:(v >> 16 & 255) / 255. green:(v >> 8 & 255) / 255. blue:(v & 255) / 255. alpha:1];
}

@interface Controller : NSObject <SCContentSharingPickerObserver, NSApplicationDelegate>
@end

static Controller *ctl;
static Pill *pill;
static NSStackView *row;
static NSStatusItem *item;
static NSTextField *timeLabel;
static NSTimer *ticker, *expiry;
static Recorder *rec;
static NSURL *pending;
static BOOL pendingImage, pendingMic, pendingH264, picking, micIsOn;
static BOOL awaitingPermission;     // macOS only applies a new permission to a fresh start
static BOOL startOnPick;            // Record was pressed first, so start as soon as something is picked
static SCContentFilter *pickedWindow;
static CGRect pickedArea;           // points from the top left of pickedDisplay
static CGDirectDisplayID pickedDisplay;
static NSString *copiedPath;
static NSInteger copiedCount;

static PillButton *button(NSString *title, NSString *symbol, uint32_t event, NSColor *bg, NSColor *fg) {
  PillButton *b = [PillButton buttonWithTitle:title target:ctl action:@selector(press:)];
  b.event = event;
  b.bordered = NO;
  b.wantsLayer = YES;
  b.layer.cornerRadius = 20;
  b.layer.backgroundColor = bg.CGColor;
  b.contentTintColor = fg;
  b.font = [NSFont systemFontOfSize:14 weight:NSFontWeightMedium];
  b.attributedTitle = [[NSAttributedString alloc]
      initWithString:title attributes:@{NSForegroundColorAttributeName : fg, NSFontAttributeName : b.font}];
  if (symbol) {
    b.image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
    b.imagePosition = title.length ? NSImageLeading : NSImageOnly;
    b.imageHugsTitle = YES;
  }
  return b;
}

static PillButton *closeButton(void) {
  PillButton *b = button(@"", @"xmark", REKR_CLOSE, NSColor.clearColor, rgb(0xc3cbce));
  b.toolTip = @"Close";
  b.accessibilityLabel = @"Close";
  return b;
}

static NSTextField *label(NSString *s, CGFloat size, NSFontWeight weight, NSColor *color) {
  NSTextField *t = [NSTextField labelWithString:s];
  t.font = [NSFont monospacedDigitSystemFontOfSize:size weight:weight];
  t.textColor = color;
  return t;
}

static NSView *gap(CGFloat w) {
  NSView *v = [NSView new];
  [v.widthAnchor constraintEqualToConstant:w].active = YES;
  return v;
}

static void show(NSArray<NSView *> *views) {
  [expiry invalidate];
  expiry = nil;
  timeLabel = nil;
  for (NSView *v in row.arrangedSubviews.copy) [v removeFromSuperview];
  for (NSView *v in views) [row addArrangedSubview:v];
  [row layoutSubtreeIfNeeded];
  NSSize size = NSMakeSize(row.fittingSize.width, 56);
  NSRect old = pill.frame;
  NSRect f;
  if (pill.isVisible) { // stay where the person dragged it
    f = NSMakeRect(NSMidX(old) - size.width / 2, old.origin.y, size.width, size.height);
  } else {
    NSRect s = NSScreen.mainScreen.visibleFrame;
    f = NSMakeRect(NSMidX(s) - size.width / 2, s.origin.y + 36, size.width, size.height);
  }
  [pill setFrame:NSIntegralRect(f) display:YES];
  [pill invalidateShadow];
  [pill orderFrontRegardless];
}

static NSImage *mark(BOOL recording) {
  NSImage *i = [NSImage imageWithSize:NSMakeSize(18, 18) flipped:NO drawingHandler:^BOOL(NSRect r) {
    [recording ? NSColor.labelColor : NSColor.blackColor setFill];
    NSBezierPath *slash = [NSBezierPath bezierPath];
    [slash moveToPoint:NSMakePoint(0.5, 3.75)];
    [slash lineToPoint:NSMakePoint(5.5, 14.25)];
    [slash lineToPoint:NSMakePoint(8.5, 14.25)];
    [slash lineToPoint:NSMakePoint(3.5, 3.75)];
    [slash closePath];
    [slash fill];
    if (recording) [rgb(0xff482d) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(7.5, 4.25, 9.5, 9.5)] fill];
    return YES;
  }];
  i.template = !recording;
  i.accessibilityDescription = @"Rekr";
  return i;
}

// One frame, written as HEIC: the still counterpart of HEVC, and like it a fraction of the size.
// "Plays Everywhere" writes PNG instead.
static void shoot(SCContentFilter *filter, CGRect source) {
  Recorder *r = rec = [Recorder new];
  NSURL *url = pending;
  BOOL png = pendingH264;
  CGSize points = CGRectIsEmpty(source) ? filter.contentRect.size : source.size;
  double scale = filter.pointPixelScale;
  SCStreamConfiguration *c = [SCStreamConfiguration new];
  c.width = MAX(1, (size_t)(points.width * scale));
  c.height = MAX(1, (size_t)(points.height * scale));
  if (!CGRectIsEmpty(source)) c.sourceRect = source;
  c.colorSpaceName = kCGColorSpaceSRGB;
  c.showsCursor = NO;
  c.ignoreShadowsSingleWindow = YES;
  [SCScreenshotManager captureImageWithFilter:filter configuration:c completionHandler:^(CGImageRef image, NSError *e) {
    logError(@"capture image", e);
    if (!image) return push(REKR_FAILED);
    r.thumb = [Recorder shrink:image];
    NSMutableData *data = [NSMutableData new];
    CGImageDestinationRef d = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data,
                                                               png ? CFSTR("public.png") : CFSTR("public.heic"), 1, NULL);
    if (!d) return push(REKR_FAILED);
    CGImageDestinationAddImage(d, image, (__bridge CFDictionaryRef)@{
      (id)kCGImageDestinationLossyCompressionQuality : @0.6, // small text stays sharp; PNG ignores it
      (id)kCGImagePropertyDPIWidth : @(72 * scale), // opens at the size it had on screen
      (id)kCGImagePropertyDPIHeight : @(72 * scale),
    });
    BOOL ok = CGImageDestinationFinalize(d);
    CFRelease(d);
    NSError *err = nil;
    ok = ok && [data writeToURL:url options:NSDataWritingAtomic error:&err];
    logError(@"write image", err);
    push(ok ? REKR_FINISHED : REKR_FAILED);
  }];
}

static void begin(SCContentFilter *filter, CGRect source) {
  if (pendingImage) return shoot(filter, source);
  Recorder *r = rec = [Recorder new];
  r.onStart = ^{ push(REKR_STARTED); };
  r.onEnd = ^(BOOL ok) { push(ok ? REKR_FINISHED : REKR_FAILED); };
  [r startWithFilter:filter source:source mic:pendingMic h264:pendingH264 url:pending];
}

static void beginDisplay(CGDirectDisplayID display, CGRect source) {
  [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:YES
                                               completionHandler:^(SCShareableContent *content, NSError *e) {
    logError(@"list displays", e);
    dispatch_async(dispatch_get_main_queue(), ^{
      SCDisplay *d = nil;
      for (SCDisplay *x in content.displays) if (x.displayID == display) d = x;
      if (!d) return push(CGPreflightScreenCaptureAccess() ? REKR_FAILED : REKR_DENIED);
      NSMutableArray *own = [NSMutableArray new]; // keep the pill out of the picture
      for (SCRunningApplication *a in content.applications)
        if (a.processID == getpid()) [own addObject:a];
      begin([[SCContentFilter alloc] initWithDisplay:d excludingApplications:own exceptingWindows:@[]], source);
    });
  }];
}

static CGDirectDisplayID displayOf(NSScreen *s) {
  return [s.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
}

// MARK: Area selection

@interface AreaWindow : NSPanel
@end
@implementation AreaWindow
- (BOOL)canBecomeKeyWindow { return YES; }
@end

@interface AreaView : NSView
- (void)clear;
@end
static void beginArea(void);

static NSMutableArray<NSWindow *> *areas;
static BOOL areaLive; // recording: only a frame around the area is left

static void closeAreas(void) {
  for (NSWindow *w in areas) [w orderOut:nil];
  areas = nil;
  areaLive = NO;
  pickedArea = CGRectZero;
}

@implementation AreaView {
  NSPoint _from;
  NSRect _sel;
}
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)resetCursorRects { [self addCursorRect:self.bounds cursor:NSCursor.crosshairCursor]; }
- (void)clear {
  _sel = NSZeroRect;
  self.needsDisplay = YES;
}
- (void)drawRect:(NSRect)dirty {
  if (areaLive) {
    if (NSIsEmptyRect(_sel)) return;
    [rgb(0xff4a3d) setStroke];
    NSBezierPath *p = [NSBezierPath bezierPathWithRect:NSInsetRect(_sel, -2, -2)];
    p.lineWidth = 3;
    [p stroke];
    return;
  }
  [[NSColor colorWithWhite:0 alpha:.5] setFill];
  NSRectFill(self.bounds);
  if (NSIsEmptyRect(_sel)) {
    if (!CGRectIsEmpty(pickedArea)) return;
    NSAttributedString *t = [[NSAttributedString alloc]
        initWithString:@"Drag to select an area"
            attributes:@{NSFontAttributeName : [NSFont systemFontOfSize:22 weight:NSFontWeightSemibold],
                         NSForegroundColorAttributeName : NSColor.whiteColor}];
    [t drawAtPoint:NSMakePoint(NSMidX(self.bounds) - t.size.width / 2, NSMidY(self.bounds))];
    return;
  }
  // Nearly clear, not fully: macOS sends clicks straight through clear pixels.
  [[NSColor colorWithWhite:0 alpha:.02] setFill];
  NSRectFillUsingOperation(_sel, NSCompositingOperationCopy);
  [NSColor.whiteColor setStroke];
  NSBezierPath *p = [NSBezierPath bezierPathWithRect:NSInsetRect(_sel, -1, -1)];
  p.lineWidth = 2;
  [p stroke];
}
- (void)mouseDown:(NSEvent *)e {
  _from = [self convertPoint:e.locationInWindow fromView:nil];
  pickedArea = CGRectZero;
  for (NSWindow *w in areas) [(AreaView *)w.contentView clear];
}
- (void)mouseDragged:(NSEvent *)e {
  NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
  _sel = NSIntersectionRect(self.bounds, NSIntegralRect(NSMakeRect(MIN(p.x, _from.x), MIN(p.y, _from.y),
                                                                   fabs(p.x - _from.x), fabs(p.y - _from.y))));
  self.needsDisplay = YES;
}
- (void)mouseUp:(NSEvent *)e {
  if (_sel.size.width < 16 || _sel.size.height < 16) return [self clear];
  pickedArea = CGRectMake(_sel.origin.x, self.bounds.size.height - NSMaxY(_sel), _sel.size.width, _sel.size.height);
  pickedDisplay = displayOf(self.window.screen);
  for (NSWindow *w in areas) w.contentView.needsDisplay = YES;
  if (startOnPick) beginArea();
}
- (void)keyDown:(NSEvent *)e {
  if (e.keyCode != kVK_Escape) return;
  closeAreas();
  startOnPick = NO;
  push(REKR_CANCELLED);
}
@end

static void beginArea(void) {
  startOnPick = NO;
  areaLive = YES;
  for (NSWindow *w in areas) {
    w.ignoresMouseEvents = YES;
    w.contentView.needsDisplay = YES;
  }
  beginDisplay(pickedDisplay, pickedArea);
}

static void chooseArea(void) {
  closeAreas();
  areas = [NSMutableArray new];
  for (NSScreen *s in NSScreen.screens) {
    AreaWindow *w = [[AreaWindow alloc] initWithContentRect:s.frame
                                                  styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                    backing:NSBackingStoreBuffered defer:NO];
    w.releasedWhenClosed = NO;
    w.hidesOnDeactivate = NO;
    w.opaque = NO;
    w.backgroundColor = NSColor.clearColor;
    w.level = NSScreenSaverWindowLevel;
    w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    w.contentView = [AreaView new];
    [w setFrame:s.frame display:YES];
    [w orderFrontRegardless];
    [areas addObject:w];
  }
  [areas.firstObject makeKeyWindow];
  [areas.firstObject makeFirstResponder:areas.firstObject.contentView];
  if (pill.isVisible) [pill orderFrontRegardless];
}

static void chooseWindow(void) {
  picking = YES;
  SCContentSharingPicker *p = SCContentSharingPicker.sharedPicker;
  SCContentSharingPickerConfiguration *c = [SCContentSharingPickerConfiguration new];
  c.allowedPickerModes = SCContentSharingPickerModeSingleWindow;
  p.defaultConfiguration = c;
  [p removeObserver:ctl];
  [p addObserver:ctl];
  p.active = YES;
  [p presentPickerUsingContentStyle:SCShareableContentStyleWindow];
}

// MARK: Controller

@implementation Controller
- (void)press:(PillButton *)b { push(b.event); }
- (NSMenu *)micMenu {
  BOOL on = micIsOn;
  AVCaptureDevice *now = chosenMic();
  NSMenu *m = [NSMenu new];
  void (^add)(NSString *, id, BOOL) = ^(NSString *title, id device, BOOL checked) {
    NSMenuItem *i = [m addItemWithTitle:title action:@selector(pickMic:) keyEquivalent:@""];
    i.target = self;
    i.representedObject = device;
    i.state = checked ? NSControlStateValueOn : NSControlStateValueOff;
  };
  add(@"No microphone", nil, !on);
  [m addItem:NSMenuItem.separatorItem];
  add(@"Mac's default", @"", on && !now);
  for (AVCaptureDevice *d in microphones()) add(d.localizedName, d.uniqueID, on && [d.uniqueID isEqual:now.uniqueID]);
  return m;
}
- (void)mics:(PillButton *)b {
  NSMenu *m = [self micMenu];
  [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(NSMinX(b.frame), 56 + 6 + m.size.height) inView:pill.contentView];
}
- (void)pickMic:(NSMenuItem *)i {
  if (i.representedObject) [NSUserDefaults.standardUserDefaults setObject:i.representedObject forKey:@"micDevice"];
  push(i.representedObject ? REKR_MIC_ON : REKR_MIC_OFF);
}
- (void)tick { push(REKR_TICK); }
- (void)expire { push(REKR_EXPIRED); }
- (void)settings {
  [NSWorkspace.sharedWorkspace
      openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"]];
}
- (void)reopen {
  [NSApp terminate:nil];
}
// Allowing screen recording makes macOS quit the app. Come straight back.
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)app {
  if (!awaitingPermission) return NSTerminateNow;
  awaitingPermission = NO;
  NSWorkspaceOpenConfiguration *c = [NSWorkspaceOpenConfiguration configuration];
  c.createsNewApplicationInstance = YES;
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  [NSWorkspace.sharedWorkspace openApplicationAtURL:NSBundle.mainBundle.bundleURL configuration:c
                                  completionHandler:^(NSRunningApplication *a, NSError *e) {
    logError(@"reopen", e);
    dispatch_semaphore_signal(done);
  }];
  dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
  return NSTerminateNow;
}
- (void)codec { push(REKR_CODEC); }
- (void)quit { push(REKR_QUIT); }
- (void)folder {
  uint8_t p[1024];
  uint64_t n = rekr_new_path(0, 0, p, sizeof p);
  if (n) [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:str(p, n).stringByDeletingLastPathComponent]];
}
- (void)icon:(NSStatusBarButton *)b {
  NSEvent *e = NSApp.currentEvent;
  if (e.type != NSEventTypeRightMouseUp && !(e.modifierFlags & NSEventModifierFlagControl)) return push(REKR_ICON);
  NSMenu *m = [NSMenu new];
  [[m addItemWithTitle:@"Open Recordings Folder" action:@selector(folder) keyEquivalent:@""] setTarget:self];
  NSMenuItem *c = [m addItemWithTitle:@"Plays Everywhere (H.264 and PNG, Bigger Files)" action:@selector(codec) keyEquivalent:@""];
  c.target = self;
  c.state = [NSUserDefaults.standardUserDefaults integerForKey:@"h264"] ? NSControlStateValueOn : NSControlStateValueOff;
  [m addItem:NSMenuItem.separatorItem];
  [[m addItemWithTitle:@"Quit Rekr" action:@selector(quit) keyEquivalent:@"q"] setTarget:self];
  [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, b.bounds.size.height + 5) inView:b];
}
- (void)contentSharingPicker:(SCContentSharingPicker *)p didUpdateWithFilter:(SCContentFilter *)f forStream:(SCStream *)s {
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!picking) return;
    picking = NO;
    p.active = NO;
    pickedWindow = f;
    if (startOnPick) {
      startOnPick = NO;
      begin(f, CGRectZero);
    }
  });
}
- (void)contentSharingPicker:(SCContentSharingPicker *)p didCancelForStream:(SCStream *)s {
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!picking) return;
    picking = NO;
    p.active = NO;
    startOnPick = NO;
    push(REKR_CANCELLED);
  });
}
- (void)contentSharingPickerStartDidFailWithError:(NSError *)e {
  logError(@"window picker", e);
  dispatch_async(dispatch_get_main_queue(), ^{
    picking = startOnPick = NO;
    push(REKR_FAILED);
  });
}
@end

static OSStatus hotkey(EventHandlerCallRef h, EventRef e, void *ctx) {
  push(REKR_TOGGLE);
  return noErr;
}

void rekr_init(void) {
  queue = [NSMutableArray new];
  [NSApplication sharedApplication];
  NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
  ctl = [Controller new];
  NSApp.delegate = ctl;

  pill = [[Pill alloc] initWithContentRect:NSMakeRect(0, 0, 300, 56)
                                 styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                   backing:NSBackingStoreBuffered defer:NO];
  pill.releasedWhenClosed = NO;
  pill.opaque = NO;
  pill.backgroundColor = NSColor.clearColor;
  pill.level = NSScreenSaverWindowLevel + 1; // stays usable above the area picker
  pill.movableByWindowBackground = YES;
  pill.hidesOnDeactivate = NO;
  pill.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
  pill.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
  row = [NSStackView new];
  row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
  row.spacing = 6;
  row.edgeInsets = NSEdgeInsetsMake(8, 8, 8, 8);
  row.wantsLayer = YES;
  row.layer.backgroundColor = rgb(0x1b1e20).CGColor;
  row.layer.cornerRadius = 28;
  pill.contentView = row;

  item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
  item.button.image = mark(NO);
  item.button.target = ctl;
  item.button.action = @selector(icon:);
  [item.button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];

  EventTypeSpec spec = {kEventClassKeyboard, kEventHotKeyPressed};
  InstallApplicationEventHandler(hotkey, 1, &spec, NULL, NULL);
  EventHotKeyRef ref;
  RegisterEventHotKey(kVK_ANSI_R, cmdKey | optionKey, (EventHotKeyID){'rekr', 1}, GetApplicationEventTarget(), 0, &ref);
  [NSApp finishLaunching];
}

uint32_t rekr_pref(const uint8_t *key, size_t n, uint32_t fallback) {
  NSNumber *v = [NSUserDefaults.standardUserDefaults objectForKey:str(key, n)];
  return [v isKindOfClass:NSNumber.class] ? v.unsignedIntValue : fallback;
}
void rekr_set_pref(const uint8_t *key, size_t n, uint32_t value) {
  [NSUserDefaults.standardUserDefaults setInteger:value forKey:str(key, n)];
}

static PillButton *captureButton(NSString *label, NSString *symbol, uint32_t event, BOOL selected) {
  PillButton *b = button(@"", symbol, event, selected ? rgb(0x4a5154) : NSColor.clearColor, NSColor.whiteColor);
  b.toolTip = label;
  b.accessibilityLabel = label;
  b.accessibilitySelected = selected;
  return b;
}

static NSView *divider(void) {
  NSView *line = gap(1);
  line.wantsLayer = YES;
  line.layer.backgroundColor = rgb(0x4a5154).CGColor;
  [line.heightAnchor constraintEqualToConstant:24].active = YES;
  return line;
}

void rekr_show_ready(uint32_t image, uint32_t mode, uint32_t mic) {
  micIsOn = mic != 0;
  PillButton *mics = button(micTitle(mic), mic ? @"mic" : @"mic.slash", 0, NSColor.clearColor, NSColor.whiteColor);
  mics.action = @selector(mics:);
  mics.toolTip = @"Choose a microphone";
  NSColor *on = rgb(0x4a5154), *off = NSColor.clearColor, *fg = NSColor.whiteColor;
  NSMutableArray *v = [@[
    captureButton(@"Video", @"video", REKR_VIDEO, !image),
    captureButton(@"Image", @"camera", REKR_IMAGE, image), divider(),
    button(@"Screen", @"display", REKR_SCREEN, mode == 0 ? on : off, fg),
    button(@"Window", @"macwindow", REKR_WINDOW, mode == 1 ? on : off, fg),
    button(@"Area", @"viewfinder", REKR_AREA, mode == 2 ? on : off, fg), divider()
  ] mutableCopy];
  if (!image) [v addObject:mics];
  [v addObjectsFromArray:@[ button(image ? @"Capture" : @"Record", nil, REKR_TOGGLE, rgb(0xd92d20), fg), closeButton() ]];
  show(v);
}

void rekr_show_recording(const uint8_t *time, size_t n) {
  if (timeLabel) { // only the clock changes: no relayout while recording
    timeLabel.stringValue = str(time, n);
    return;
  }
  NSView *dot = gap(10);
  [dot.heightAnchor constraintEqualToConstant:10].active = YES;
  dot.wantsLayer = YES;
  dot.layer.cornerRadius = 5;
  dot.layer.backgroundColor = rgb(0xff4a3d).CGColor;
  NSTextField *t = label(str(time, n), 14, NSFontWeightSemibold, NSColor.whiteColor);
  [t.widthAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
  show(@[ gap(4), dot, t, button(@"Stop", @"stop.fill", REKR_TOGGLE, rgb(0x3a4043), NSColor.whiteColor) ]);
  timeLabel = t;
}

void rekr_show_copied(uint32_t image, const uint8_t *detail, size_t n) {
  NSImageView *img = [NSImageView imageViewWithImage:rec.thumb ?: [NSImage new]];
  img.wantsLayer = YES;
  img.layer.cornerRadius = 6;
  img.layer.masksToBounds = YES;
  [img.widthAnchor constraintEqualToConstant:60].active = YES;
  [img.heightAnchor constraintEqualToConstant:40].active = YES;
  NSStackView *text = [NSStackView stackViewWithViews:@[
    label(@"Copied", 14, NSFontWeightBold, NSColor.whiteColor),
    label(str(detail, n), 13, NSFontWeightRegular, rgb(0xc3cbce))
  ]];
  text.orientation = NSUserInterfaceLayoutOrientationVertical;
  text.alignment = NSLayoutAttributeLeading;
  text.spacing = 1;
  PillButton *del = button(@"", @"trash", REKR_DELETE, NSColor.clearColor, rgb(0xffb3ab));
  del.toolTip = image ? @"Delete screenshot" : @"Delete recording";
  del.accessibilityLabel = del.toolTip;
  show(@[ gap(2), img, gap(2), text, gap(4),
          button(image ? @"Capture again" : @"Record again", nil, REKR_AGAIN, rgb(0x3a4043), NSColor.whiteColor), del ]);
  expiry = [NSTimer scheduledTimerWithTimeInterval:12 target:ctl selector:@selector(expire) userInfo:nil repeats:NO];
}

void rekr_show_message(const uint8_t *text, size_t n, uint32_t settings) {
  NSMutableArray *v = [@[ gap(6), label(str(text, n), 14, NSFontWeightMedium, NSColor.whiteColor), gap(4) ] mutableCopy];
  if (settings) {
    PillButton *b = button(@"Open Settings", nil, 0, rgb(0x3a4043), NSColor.whiteColor);
    b.action = @selector(settings);
    [v addObject:b];
  }
  PillButton *again = button(settings ? @"Reopen" : @"Try again", nil, REKR_AGAIN, rgb(0x3a4043), NSColor.whiteColor);
  if (settings) again.action = @selector(reopen);
  [v addObject:again];
  [v addObject:closeButton()];
  show(v);
}

void rekr_hide(void) {
  [expiry invalidate];
  expiry = nil;
  closeAreas();
  [pill orderOut:nil];
}
void rekr_choose(uint32_t mode) {
  startOnPick = NO;
  pickedWindow = nil;
  closeAreas();
  if (mode == 1) chooseWindow();
  if (mode == 2) chooseArea();
}
uint32_t rekr_visible(void) { return pill.isVisible; }

void rekr_start(uint32_t image, uint32_t mode, uint32_t mic, uint32_t h264, const uint8_t *path, size_t n) {
  pending = [NSURL fileURLWithPath:str(path, n)];
  pendingImage = image != 0;
  pendingMic = mic != 0;
  pendingH264 = h264 != 0;
  if (mode != 1 && !CGPreflightScreenCaptureAccess()) {
    CGRequestScreenCaptureAccess();
    awaitingPermission = YES;
    closeAreas(); // or it would cover macOS's own question
    return push(REKR_DENIED);
  }
  void (^go)(void) = ^{
    if (mode == 0) return beginDisplay(displayOf(NSScreen.mainScreen), CGRectZero);
    if (mode == 1 && pickedWindow) return begin(pickedWindow, CGRectZero);
    if (mode == 2 && areas && !CGRectIsEmpty(pickedArea)) return beginArea();
    startOnPick = YES;
    if (mode == 1) chooseWindow();
    else if (!areas) chooseArea();
  };
  if (image) return go(); // no sound, so no microphone question
  if (!mic || [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] != AVAuthorizationStatusNotDetermined) {
    if (mic) pendingMic = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized;
    return go();
  }
  [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) {
    dispatch_async(dispatch_get_main_queue(), ^{ pendingMic = ok; go(); });
  }];
}

static void setRecording(BOOL on) {
  item.button.image = mark(on);
  [ticker invalidate];
  ticker = on ? [NSTimer scheduledTimerWithTimeInterval:1 target:ctl selector:@selector(tick) userInfo:nil repeats:YES] : nil;
}

void rekr_stop(void) {
  setRecording(NO);
  [rec stop];
}

// The menu bar icon and the once-a-second tick.
void rekr_recording_began(void) { setRecording(YES); }
void rekr_recording_ended(void) {
  setRecording(NO);
  closeAreas();
  pickedWindow = nil;
}

uint32_t rekr_copy(const uint8_t *path, size_t n) {
  NSPasteboard *p = REKR_PASTEBOARD;
  [p clearContents];
  copiedPath = str(path, n);
  BOOL ok = [p writeObjects:@[ [NSURL fileURLWithPath:copiedPath] ]];
  copiedCount = p.changeCount;
  return ok;
}

uint32_t rekr_delete(const uint8_t *path, size_t n) {
  NSString *s = str(path, n);
  // Don't leave a dead file on the clipboard, but never wipe something newer.
  NSPasteboard *p = REKR_PASTEBOARD;
  if ([s isEqual:copiedPath] && p.changeCount == copiedCount) [p clearContents];
  return [NSFileManager.defaultManager removeItemAtPath:s error:nil];
}

uint64_t rekr_file_size(const uint8_t *path, size_t n) {
  return [NSFileManager.defaultManager attributesOfItemAtPath:str(path, n) error:nil].fileSize;
}

uint64_t rekr_new_path(uint32_t image, uint32_t h264, uint8_t *out, size_t cap) {
  NSURL *movies = [NSFileManager.defaultManager URLsForDirectory:NSMoviesDirectory inDomains:NSUserDomainMask].firstObject;
  // In the sandbox this is a link inside the container; other apps need the real path.
  movies = movies.URLByResolvingSymlinksInPath;
  NSString *dir = [movies.path stringByAppendingPathComponent:@"Rekr"];
  if (![NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]) return 0;
  NSDateFormatter *f = [NSDateFormatter new];
  f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
  f.dateFormat = @"yyyy-MM-dd 'at' HH.mm.ss";
  NSString *base = [NSString stringWithFormat:@"%@/%@ %@", dir, image ? @"Screenshot" : @"Recording", [f stringFromDate:NSDate.date]];
  NSString *ext = !image ? @"mp4" : h264 ? @"png" : @"heic";
  NSString *p = [base stringByAppendingPathExtension:ext];
  for (int i = 2; [NSFileManager.defaultManager fileExistsAtPath:p]; i++) p = [NSString stringWithFormat:@"%@ %d.%@", base, i, ext];
  const char *u = p.UTF8String;
  size_t n = strlen(u);
  if (n > cap) return 0;
  memcpy(out, u, n);
  return n;
}

// MARK: Bench

static double cpuSeconds(void) {
  struct rusage r;
  getrusage(RUSAGE_SELF, &r);
  return r.ru_utime.tv_sec + r.ru_stime.tv_sec + (r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1e6;
}

uint32_t rekr_bench(uint32_t seconds, uint32_t h264) {
  if (!CGPreflightScreenCaptureAccess()) {
    fprintf(stderr, "bench: no screen recording permission\n");
    return 1;
  }
  NSRect s = NSScreen.mainScreen.frame;
  NSWindow *w = [[NSWindow alloc] initWithContentRect:s styleMask:NSWindowStyleMaskBorderless
                                              backing:NSBackingStoreBuffered defer:NO];
  w.releasedWhenClosed = NO;
  w.level = NSNormalWindowLevel;
  NSView *v = [NSView new];
  v.wantsLayer = YES;
  v.layer.backgroundColor = NSColor.whiteColor.CGColor;
  w.contentView = v;
  // Scrolling code, drawn once and moved by the window server so it costs this process nothing.
  CATextLayer *t = [CATextLayer new];
  NSMutableString *code = [NSMutableString new];
  for (int i = 0; i < 160; i++) [code appendFormat:@"%3d  let total_%d = cart.items(%d).sum() - discount(%d) // recompute after change %d\n", i, i * 7 % 31, i * 13 % 97, i * 5 % 43, i];
  t.string = code;
  t.font = (__bridge CFTypeRef)[NSFont monospacedSystemFontOfSize:14 weight:NSFontWeightRegular];
  t.fontSize = 14;
  t.foregroundColor = NSColor.blackColor.CGColor;
  t.contentsScale = NSScreen.mainScreen.backingScaleFactor;
  t.frame = CGRectMake(40, s.size.height - 2900, s.size.width - 80, 2900);
  [v.layer addSublayer:t];
  CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
  a.fromValue = @0;
  a.toValue = @1200;
  a.duration = 6;
  a.autoreverses = YES;
  a.repeatCount = HUGE_VALF;
  [t addAnimation:a forKey:@"scroll"];
  [w orderFrontRegardless];

  NSString *out = [NSTemporaryDirectory() stringByAppendingPathComponent:@"rekr-bench.mp4"];
  [NSFileManager.defaultManager removeItemAtPath:out error:nil];
  pending = [NSURL fileURLWithPath:out];
  pendingH264 = h264 != 0;
  pendingMic = NO;
  // Give the window server a moment to list the new window.
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:YES
                                                 completionHandler:^(SCShareableContent *content, NSError *e) {
      dispatch_async(dispatch_get_main_queue(), ^{
        for (SCWindow *x in content.windows)
          if (x.windowID == (CGWindowID)w.windowNumber) // only our own test window, nothing of the person's
            return begin([[SCContentFilter alloc] initWithDesktopIndependentWindow:x], CGRectZero);
        logError(@"find the test window", e);
        fprintf(stderr, "bench: test window not found among %lu windows\n", (unsigned long)content.windows.count);
        push(REKR_FAILED);
      });
    }];
  });
  if (rekr_next_event() != REKR_STARTED) return 1;
  double c0 = cpuSeconds();
  NSDate *t0 = NSDate.date;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)seconds * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ push(REKR_TOGGLE); });
  rekr_next_event();
  double cpu = (cpuSeconds() - c0) / -t0.timeIntervalSinceNow * 100;
  NSDate *t1 = NSDate.date;
  [rec stop];
  uint32_t end = rekr_next_event();
  double ready = -t1.timeIntervalSinceNow * 1000;
  struct rusage r;
  getrusage(RUSAGE_SELF, &r);
  printf("codec=%s seconds=%u app_cpu=%.1f%% frames=%lu dropped=%lu ready_after_stop=%.0fms size=%.1fMB peak_memory=%.0fMB\nfile=%s\n",
         h264 ? "h264" : "hevc", seconds, cpu, (unsigned long)rec.frames, (unsigned long)rec.dropped, ready,
         rekr_file_size((const uint8_t *)out.UTF8String, strlen(out.UTF8String)) / 1e6, r.ru_maxrss / 1e6, out.UTF8String);
  fflush(stdout);
  return end == REKR_FINISHED ? 0 : 1;
}
