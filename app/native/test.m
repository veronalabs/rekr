// Drives the macOS layer without Blood: every pill, its buttons, copy, delete,
// and a one-second screen and area recording into a temporary file.
// Uses a private pasteboard, so the real clipboard is left alone.
#define REKR_PASTEBOARD [NSPasteboard pasteboardWithName:@"rekr-test"]
#import "rekr.m"

static int failures;
#define CHECK(x) do { BOOL ok_ = (x); printf("%s %s\n", ok_ ? "ok  " : "FAIL", #x); failures += !ok_; } while (0)
#define S(x) (const uint8_t *)(x), strlen(x)

static void spin(double s) {
  NSDate *end = [NSDate dateWithTimeIntervalSinceNow:s];
  while (end.timeIntervalSinceNow > 0) {
    NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:end inMode:NSDefaultRunLoopMode dequeue:YES];
    if (e) [NSApp sendEvent:e];
  }
}
static void snap(NSString *dir, NSString *name) {
  spin(.2);
  NSBitmapImageRep *r = [row bitmapImageRepForCachingDisplayInRect:row.bounds];
  [row cacheDisplayInRect:row.bounds toBitmapImageRep:r];
  [[r representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
      writeToFile:[dir stringByAppendingPathComponent:name] atomically:YES];
}
static uint32_t click(NSString *title) {
  for (NSView *v in row.arrangedSubviews)
    if ([v isKindOfClass:PillButton.class] && ([((PillButton *)v).title isEqual:title] || [((PillButton *)v).toolTip isEqual:title])) {
      PillButton *b = (PillButton *)v;
      if (b.event == REKR_VIDEO || b.event == REKR_IMAGE) {
        CHECK(!b.title.length && b.image && b.imagePosition == NSImageOnly);
        CHECK([b.accessibilityLabel isEqual:title] && [b.toolTip isEqual:title]);
      }
      [b performClick:nil];
      return rekr_next_event();
    }
  return 0;
}
static void record(const char *what, CGRect source, NSString *dir) {
  NSString *p = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%s.mp4", what]];
  [NSFileManager.defaultManager removeItemAtPath:p error:nil];
  pending = [NSURL fileURLWithPath:p];
  pendingMic = pendingH264 = NO;
  beginDisplay(displayOf(NSScreen.mainScreen), source);
  CHECK(rekr_next_event() == REKR_STARTED);
  spin(1.5); // nothing may move on a still screen: the length must hold anyway
  rekr_stop();
  CHECK(rekr_next_event() == REKR_FINISHED);
  AVURLAsset *a = [AVURLAsset assetWithURL:pending];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  AVAssetTrack *t = [a tracksWithMediaType:AVMediaTypeVideo].firstObject;
#pragma clang diagnostic pop
  printf("     %s %.0fx%.0f %.2fs %llu bytes\n", what, t.naturalSize.width, t.naturalSize.height, CMTimeGetSeconds(a.duration), rekr_file_size(S(p.UTF8String)));
  double k = NSScreen.mainScreen.backingScaleFactor;
  CGSize want = CGRectIsEmpty(source) ? NSScreen.mainScreen.frame.size : source.size;
  CHECK(t.naturalSize.width == want.width * k && t.naturalSize.height == want.height * k);
  CHECK(fabs(CMTimeGetSeconds(a.duration) - 1.5) < .4);
  CHECK(rec.thumb != nil);
  CHECK(rekr_copy(S(p.UTF8String)));
  NSURL *got = [REKR_PASTEBOARD readObjectsForClasses:@[ NSURL.class ] options:nil].firstObject;
  CHECK([got.path isEqual:p]);
  CHECK(rekr_delete(S(p.UTF8String)));
  CHECK(![NSFileManager.defaultManager fileExistsAtPath:p]);
  CHECK([REKR_PASTEBOARD readObjectsForClasses:@[ NSURL.class ] options:nil].count == 0);
}

static void shot(const char *what, CGRect source, BOOL png, NSString *dir) {
  NSString *p = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%s.%s", what, png ? "png" : "heic"]];
  [NSFileManager.defaultManager removeItemAtPath:p error:nil];
  pending = [NSURL fileURLWithPath:p];
  pendingImage = YES;
  pendingH264 = png;
  beginDisplay(displayOf(NSScreen.mainScreen), source);
  CHECK(rekr_next_event() == REKR_FINISHED); // no REKR_STARTED: there is nothing to stop
  pendingImage = NO;
  CGImageSourceRef s = CGImageSourceCreateWithURL((__bridge CFURLRef)pending, NULL);
  NSDictionary *i = s ? CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(s, 0, NULL)) : nil;
  NSString *type = s ? (__bridge NSString *)CGImageSourceGetType(s) : nil;
  double w = [i[(id)kCGImagePropertyPixelWidth] doubleValue], h = [i[(id)kCGImagePropertyPixelHeight] doubleValue];
  printf("     %s %.0fx%.0f %s %llu bytes\n", what, w, h, type.UTF8String, rekr_file_size(S(p.UTF8String)));
  double k = NSScreen.mainScreen.backingScaleFactor;
  CGSize want = CGRectIsEmpty(source) ? NSScreen.mainScreen.frame.size : source.size;
  CHECK([type isEqual:png ? @"public.png" : @"public.heic"]);
  CHECK(w == want.width * k && h == want.height * k);
  CHECK(fabs([i[(id)kCGImagePropertyDPIWidth] doubleValue] - 72 * k) < 1);
  CHECK(rec.thumb != nil);
  CHECK(rekr_copy(S(p.UTF8String)));
  CHECK(rekr_delete(S(p.UTF8String)));
  if (s) CFRelease(s);
}

int main(int argc, char **argv) {
  @autoreleasepool {
    NSString *dir = argc > 1 ? @(argv[1]) : NSTemporaryDirectory();
    rekr_init();
    // Run from an app bundle and quit it from outside: a new copy must start.
    if (argc > 1 && !strcmp(argv[1], "--await")) return awaitingPermission = YES, spin(20), 0;
    rekr_show_ready(0, 0, 1);
    snap(dir, @"ready.png");
    CHECK(click(@"Window") == REKR_WINDOW);
    CHECK(click(@"Close") == REKR_CLOSE);
    NSMenu *m = [ctl micMenu];
    CHECK(m.numberOfItems == (NSInteger)microphones().count + 3);
    [ctl pickMic:m.itemArray.firstObject];
    CHECK(rekr_next_event() == REKR_MIC_OFF);
    [ctl pickMic:m.itemArray.lastObject];
    CHECK(rekr_next_event() == REKR_MIC_ON);
    CHECK([chosenMic().localizedName isEqual:m.itemArray.lastObject.title]);
    CHECK(click(@"Image") == REKR_IMAGE);
    rekr_show_ready(1, 2, 1);
    snap(dir, @"ready-image.png");
    CHECK(click(@"Choose a microphone") == 0 && click(@"Record") == 0); // neither belongs to an image
    CHECK(click(@"Capture") == REKR_TOGGLE);
    CHECK(click(@"Video") == REKR_VIDEO);
    rekr_show_ready(0, 2, 1);
    snap(dir, @"ready-mic.png");
    CHECK(click(@"Record") == REKR_TOGGLE);
    rekr_show_recording(S("0:12"));
    snap(dir, @"recording.png");
    CHECK(click(@"Stop") == REKR_TOGGLE);
    rekr_hide();
    if (!getenv("NO_RECORD") && CGPreflightScreenCaptureAccess()) {
      record("screen", CGRectZero, dir);
      record("area", CGRectMake(100, 100, 400, 300), dir);
      shot("image", CGRectZero, NO, dir);
      shot("image-area", CGRectMake(100, 100, 401, 301), NO, dir);
      shot("image-area", CGRectMake(100, 100, 401, 301), YES, dir);
      // The Area button: drag on the overlay, then Record.
      rekr_choose(2);
      spin(.3);
      CHECK(areas.count == NSScreen.screens.count && areas.firstObject.isVisible);
      CHECK(pill.level > areas.firstObject.level);
      AreaView *v = (AreaView *)areas.firstObject.contentView;
      NSEvent *(^at)(NSEventType, double, double) = ^(NSEventType type, double x, double y) {
        return [NSEvent mouseEventWithType:type location:NSMakePoint(x, y) modifierFlags:0 timestamp:0
                              windowNumber:areas.firstObject.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1];
      };
      [v mouseDown:at(NSEventTypeLeftMouseDown, 100, 500)];
      [v mouseDragged:at(NSEventTypeLeftMouseDragged, 420, 300)];
      [v mouseUp:at(NSEventTypeLeftMouseUp, 420, 300)];
      CHECK(CGSizeEqualToSize(pickedArea.size, CGSizeMake(320, 200)));
      CHECK(queue.count == 0 && !areaLive); // waits for Record
      NSString *p = [dir stringByAppendingPathComponent:@"picked.mp4"];
      [NSFileManager.defaultManager removeItemAtPath:p error:nil];
      rekr_start(0, 2, 0, 0, S(p.UTF8String));
      CHECK(rekr_next_event() == REKR_STARTED);
      CHECK(areaLive && areas.firstObject.ignoresMouseEvents);
      spin(.5);
      rekr_stop();
      CHECK(rekr_next_event() == REKR_FINISHED);
      rekr_recording_ended();
      CHECK(areas == nil);
      CHECK(rekr_delete(S(p.UTF8String)));
      // The Window button: macOS's own picker must open without an error.
      rekr_choose(1);
      spin(1.5);
      CHECK(queue.count == 0 && picking);
      SCContentSharingPicker.sharedPicker.active = NO;
      picking = NO;
      spin(.3);
      [queue removeAllObjects];
    } else printf("skip recording\n");
    rec.thumb = nil; // keep the real screen out of the saved picture
    rekr_show_copied(1, S("⌘V to paste, 517 KB"));
    snap(dir, @"copied-image.png");
    CHECK(click(@"Capture again") == REKR_AGAIN);
    CHECK(click(@"Delete screenshot") == REKR_DELETE);
    rekr_show_copied(0, S("⌘V to paste, 8.4 MB"));
    snap(dir, @"copied.png");
    CHECK(click(@"Record again") == REKR_AGAIN);
    CHECK(click(@"Delete recording") == REKR_DELETE);
    rekr_show_message(S("Allow Rekr to record the screen, then reopen it"), 1);
    snap(dir, @"denied.png");
    uint8_t path[1024];
    NSString *made = str(path, rekr_new_path(0, 0, path, sizeof path));
    CHECK([made hasSuffix:@".mp4"]);
    CHECK([str(path, rekr_new_path(1, 0, path, sizeof path)) hasSuffix:@".heic"]);
    CHECK([str(path, rekr_new_path(1, 1, path, sizeof path)) hasSuffix:@".png"]);
    printf("     recordings go to %s\n", made.stringByDeletingLastPathComponent.stringByAbbreviatingWithTildeInPath.UTF8String);
    CHECK([made containsString:@"/Movies/Rekr/"] && ![made containsString:@"/Containers/"]);
    CHECK([@"x" writeToFile:made atomically:NO encoding:NSUTF8StringEncoding error:nil]);
    CHECK(rekr_delete(S(made.UTF8String)));
    // Something copied after the recording must survive a delete.
    [@"x" writeToFile:[dir stringByAppendingPathComponent:@"x.mp4"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    const char *x = [dir stringByAppendingPathComponent:@"x.mp4"].UTF8String;
    rekr_copy(S(x));
    [REKR_PASTEBOARD clearContents];
    [REKR_PASTEBOARD setString:@"newer" forType:NSPasteboardTypeString];
    rekr_delete(S(x));
    CHECK([[REKR_PASTEBOARD stringForType:NSPasteboardTypeString] isEqual:@"newer"]);
    printf("%d failed\n", failures);
    return failures != 0;
  }
}
