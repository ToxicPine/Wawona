#import "Bridge.h"
#import <fcntl.h>
#import <poll.h>
#import "ext-data-control-v1-client-protocol.h"

// Keeps the macOS pasteboard and the compositor's clipboard the same, whichever
// application has focus. Neither side owns the other: each change is offered to
// the other once, and content that came from this process is never sent back.

// Present on every offer made here, so it can be recognised when it returns.
static const char own[] = "application/x-wawona-pasteboard";
// How password managers mark a secret on either side.
static const char hint[] = "x-kde-passwordManagerHint";
static NSString *const Concealed = @"org.nspasteboard.ConcealedType";
static NSString *const Transient = @"org.nspasteboard.TransientType";
static const NSUInteger Limit = 64 << 20;

static struct wl_display *display;
static struct wl_seat *seat;
static struct ext_data_control_manager_v1 *manager;
static struct ext_data_control_device_v1 *device;
static struct ext_data_control_source_v1 *current;
static NSInteger seen = -1;
static BOOL secret;
static NSUInteger transfer;
static dispatch_queue_t transfers;

// In order of preference for a plain reader.
static NSArray<NSArray<NSString *> *> *formats(void) {
  static NSArray *all;
  if (!all)
    all = @[
      @[ @"text/plain;charset=utf-8", NSPasteboardTypeString ],
      @[ @"UTF8_STRING", NSPasteboardTypeString ],
      @[ @"text/plain", NSPasteboardTypeString ],
      @[ @"text/html", NSPasteboardTypeHTML ],
      @[ @"text/rtf", NSPasteboardTypeRTF ],
      @[ @"text/uri-list", NSPasteboardTypeFileURL ],
      @[ @"image/png", NSPasteboardTypePNG ],
      @[ @"image/tiff", NSPasteboardTypeTIFF ],
      @[ @"application/pdf", NSPasteboardTypePDF ],
    ];
  return all;
}

#pragma mark From macOS

static NSArray<NSURL *> *fileURLs(void) {
  return [NSPasteboard.generalPasteboard readObjectsForClasses:@[ NSURL.class ]
                                                       options:@{NSPasteboardURLReadingFileURLsOnlyKey : @YES}];
}

static NSData *pasteboardData(NSString *mime) {
  NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
  if ([mime isEqual:@"text/uri-list"]) {
    NSMutableString *list = [NSMutableString new];
    // An alias of a file by number means nothing outside macOS.
    for (NSURL *each in fileURLs()) [list appendFormat:@"%@\r\n", each.filePathURL.absoluteString];
    return [list dataUsingEncoding:NSUTF8StringEncoding];
  }
  for (NSArray *format in formats()) {
    if (![format[0] isEqual:mime]) continue;
    NSData *data = [pasteboard dataForType:format[1]];
    if (data || ![mime isEqual:@"image/png"]) return data;
    // Screenshots and many applications only provide TIFF.
    NSData *image = [pasteboard dataForType:NSPasteboardTypeTIFF];
    return image ? [[NSBitmapImageRep imageRepWithData:image] representationUsingType:NSBitmapImageFileTypePNG
                                                                           properties:@{}]
                 : nil;
  }
  return nil;
}

static BOOL ready(int file, short events, NSDate *deadline) {
  struct pollfd each = {.fd = file, .events = events};
  int left = (int)(deadline.timeIntervalSinceNow * 1000);
  return left > 0 && poll(&each, 1, left) > 0;
}

static void sourceSend(void *data, struct ext_data_control_source_v1 *source, const char *mime, int32_t file) {
  NSData *content = nil;
  if (strcmp(mime, hint) == 0) content = [NSData dataWithBytes:"secret" length:6];
  else if (source == current && NSPasteboard.generalPasteboard.changeCount == seen)
    content = pasteboardData(@(mime));
  fcntl(file, F_SETFL, O_NONBLOCK);
  // The reader sets the pace, so never write on the main thread.
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSUInteger done = 0;
    while (done < content.length && ready(file, POLLOUT, [NSDate dateWithTimeIntervalSinceNow:10])) {
      ssize_t count = write(file, (const char *)content.bytes + done, content.length - done);
      if (count < 0 && errno != EAGAIN && errno != EINTR) break;
      if (count > 0) done += (NSUInteger)count;
    }
    close(file);
  });
}

static void sourceCancelled(void *data, struct ext_data_control_source_v1 *source) {
  if (source == current) current = NULL;
  ext_data_control_source_v1_destroy(source);
}

static const struct ext_data_control_source_v1_listener sourceEvents = {sourceSend, sourceCancelled};

static void offerPasteboard(void) {
  NSArray<NSPasteboardType> *types = NSPasteboard.generalPasteboard.types;
  if (!device || !types.count || [types containsObject:Transient]) return;
  NSMutableOrderedSet<NSString *> *mimes = [NSMutableOrderedSet new];
  BOOL files = [types containsObject:NSPasteboardTypeFileURL];
  for (NSArray<NSString *> *format in formats()) {
    // Finder also copies the icon of a file. Nobody wants to paste that.
    if (files && [format[0] hasPrefix:@"image/"]) continue;
    if ([types containsObject:format[1]]) [mimes addObject:format[0]];
  }
  if (!files && [types containsObject:NSPasteboardTypeTIFF]) [mimes addObject:@"image/png"];
  if (!mimes.count) return;
  current = ext_data_control_manager_v1_create_data_source(manager);
  ext_data_control_source_v1_add_listener(current, &sourceEvents, NULL);
  for (NSString *mime in mimes) ext_data_control_source_v1_offer(current, mime.UTF8String);
  ext_data_control_source_v1_offer(current, own);
  if ([types containsObject:Concealed]) ext_data_control_source_v1_offer(current, hint);
  ext_data_control_device_v1_set_selection(device, current);
  wl_display_flush(display);
}

// macOS has no notification for this.
static void checkPasteboard(void) {
  NSInteger count = NSPasteboard.generalPasteboard.changeCount;
  if (count == seen) return;
  seen = count;
  secret = NO;
  transfer++;
  offerPasteboard();
}

#pragma mark From Wayland

@interface Offer : NSObject
@property NSMutableArray<NSString *> *mimes;
@property struct ext_data_control_offer_v1 *handle;
@end
@implementation Offer
- (void)dealloc { ext_data_control_offer_v1_destroy(_handle); }
@end

static Offer *pending;

static void offerMime(void *data, struct ext_data_control_offer_v1 *handle, const char *mime) {
  if (pending.handle == handle) [pending.mimes addObject:@(mime)];
}
static const struct ext_data_control_offer_v1_listener offerEvents = {offerMime};

static void deviceOffer(void *data, struct ext_data_control_device_v1 *sender,
                        struct ext_data_control_offer_v1 *handle) {
  pending = [Offer new];
  pending.mimes = [NSMutableArray new];
  pending.handle = handle;
  ext_data_control_offer_v1_add_listener(handle, &offerEvents, NULL);
}

static NSData *readAll(int file) {
  NSMutableData *content = [NSMutableData new];
  char chunk[65536];
  // Give up on a source that stalls or never ends.
  while (ready(file, POLLIN, [NSDate dateWithTimeIntervalSinceNow:5])) {
    ssize_t count = read(file, chunk, sizeof(chunk));
    if (count == 0) return content;
    if (count < 0 && errno != EINTR) return nil;
    if (count > 0) [content appendBytes:chunk length:(NSUInteger)count];
    if (content.length > Limit) return nil;
  }
  return nil;
}

static void writePasteboard(NSDictionary<NSString *, NSData *> *contents, BOOL sensitive) {
  NSMutableArray *items = [NSMutableArray new];
  NSPasteboardItem *item = [NSPasteboardItem new];
  for (NSString *type in contents) {
    if (![type isEqual:NSPasteboardTypeFileURL]) {
      [item setData:contents[type] forType:type];
      continue;
    }
    NSString *list = [[NSString alloc] initWithData:contents[type] encoding:NSUTF8StringEncoding];
    for (NSString *line in [list componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
      NSURL *address = [line hasPrefix:@"#"] ? nil : [NSURL URLWithString:line];
      if (address.isFileURL) [items addObject:address];
    }
  }
  if (sensitive) [item setString:@"" forType:Concealed];
  if (!items.count) [items addObject:item];
  NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
  [pasteboard clearContents];
  [pasteboard writeObjects:items];
  seen = pasteboard.changeCount;
  secret = sensitive;
}

static void deviceSelection(void *data, struct ext_data_control_device_v1 *sender,
                            struct ext_data_control_offer_v1 *handle) {
  Offer *offer = handle && pending.handle == handle ? pending : nil;
  pending = nil;
  NSUInteger number = ++transfer;
  if (!offer) {
    // The application that copied has gone, or it withdrew a secret.
    if (secret) {
      seen = [NSPasteboard.generalPasteboard clearContents];
      secret = NO;
    } else if (!current) {
      offerPasteboard();
    }
    return;
  }
  if ([offer.mimes containsObject:@(own)]) return;
  NSMutableDictionary<NSString *, NSNumber *> *files = [NSMutableDictionary new];
  for (NSArray<NSString *> *format in formats()) {
    if (files[format[1]] || ![offer.mimes containsObject:format[0]]) continue;
    int ends[2];
    if (pipe(ends) < 0) continue;
    fcntl(ends[0], F_SETFD, FD_CLOEXEC);
    ext_data_control_offer_v1_receive(offer.handle, format[0].UTF8String, ends[1]);
    wl_display_flush(display);
    close(ends[1]);
    files[format[1]] = @(ends[0]);
  }
  BOOL sensitive = [offer.mimes containsObject:@(hint)];
  dispatch_async(transfers, ^{
    NSMutableDictionary<NSString *, NSData *> *contents = [NSMutableDictionary new];
    for (NSString *type in files) {
      NSData *content = readAll(files[type].intValue);
      close(files[type].intValue);
      if (content.length) contents[type] = content;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      (void)offer;  // Alive until its data has arrived.
      if (contents.count && number == transfer) writePasteboard(contents, sensitive);
    });
  });
}

static void deviceFinished(void *data, struct ext_data_control_device_v1 *sender) { exit(0); }

static void devicePrimary(void *data, struct ext_data_control_device_v1 *sender,
                          struct ext_data_control_offer_v1 *handle) {
  // macOS has no counterpart to the primary selection.
  pending = nil;
}

static const struct ext_data_control_device_v1_listener deviceEvents = {deviceOffer, deviceSelection,
                                                                        deviceFinished, devicePrimary};

#pragma mark Service

static void globalAdded(void *data, struct wl_registry *registry, uint32_t name, const char *interface,
                        uint32_t version) {
  if (strcmp(interface, wl_seat_interface.name) == 0 && !seat)
    seat = wl_registry_bind(registry, name, &wl_seat_interface, 1);
  else if (strcmp(interface, ext_data_control_manager_v1_interface.name) == 0)
    manager = wl_registry_bind(registry, name, &ext_data_control_manager_v1_interface, 1);
}
static void globalRemoved(void *data, struct wl_registry *registry, uint32_t name) {}
static const struct wl_registry_listener registryEvents = {globalAdded, globalRemoved};

NSString *ClipboardRun(void) {
  display = wl_display_connect(NULL);
  if (!display) return @"cannot connect to the Wayland display";
  struct wl_registry *registry = wl_display_get_registry(display);
  wl_registry_add_listener(registry, &registryEvents, NULL);
  if (wl_display_roundtrip(display) < 0 || !seat || !manager)
    return @"the compositor does not support ext-data-control-v1";
  transfers = dispatch_queue_create("clipboard", DISPATCH_QUEUE_SERIAL);
  device = ext_data_control_manager_v1_get_data_device(manager, seat);
  ext_data_control_device_v1_add_listener(device, &deviceEvents, NULL);

  static dispatch_source_t readable;
  readable = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)wl_display_get_fd(display), 0,
                                    dispatch_get_main_queue());
  dispatch_source_set_event_handler(readable, ^{
    // The session ended.
    if (wl_display_dispatch(display) < 0) exit(0);
    wl_display_flush(display);
  });
  dispatch_resume(readable);
  [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) { checkPasteboard(); }]
      .tolerance = 0.1;
  // Whatever was copied before the session started is still there to paste.
  checkPasteboard();
  wl_display_flush(display);
  [NSRunLoop.mainRunLoop run];
  return nil;
}
