#import "Bridge.h"
#import <Carbon/Carbon.h>
#import <poll.h>
#import <sys/socket.h>
#import <sys/un.h>

// The application's menu bar as data, one JSON object per line on a socket.
//
//   > {"op":"menu"}                     < {"menu":0,"items":[{"id":1,"title":"File",…}]}
//   > {"op":"menu","id":1}              < {"menu":1,"items":[…]}
//   > {"op":"press","id":14}            < {"pressed":14}
//   (the menu bar changed)              < {"changed":true}
//   (anything that failed)              < {"error":"…"}
//
// Menus are read when they are asked for, since applications often build or
// validate them at that moment.

static id attribute(id element, CFStringRef name) {
  CFTypeRef value = NULL;
  AXUIElementCopyAttributeValue((__bridge AXUIElementRef)element, name, &value);
  return CFBridgingRelease(value);
}

// Keys without a printable character, as macOS draws them.
static NSString *glyphFor(NSInteger key) {
  switch (key) {
    case kVK_Return: return @"↩";
    case kVK_ANSI_KeypadEnter: return @"⌤";
    case kVK_Tab: return @"⇥";
    case kVK_Space: return @"Space";
    case kVK_Delete: return @"⌫";
    case kVK_ForwardDelete: return @"⌦";
    case kVK_Escape: return @"⎋";
    case kVK_LeftArrow: return @"←";
    case kVK_RightArrow: return @"→";
    case kVK_UpArrow: return @"↑";
    case kVK_DownArrow: return @"↓";
    case kVK_PageUp: return @"⇞";
    case kVK_PageDown: return @"⇟";
    case kVK_Home: return @"↖";
    case kVK_End: return @"↘";
  }
  static const int functions[] = {kVK_F1, kVK_F2, kVK_F3, kVK_F4,  kVK_F5,  kVK_F6,
                                  kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12};
  for (int i = 0; i < 12; i++)
    if (functions[i] == key) return [NSString stringWithFormat:@"F%d", i + 1];
  return nil;
}

// Shortcuts can also name such a key by its control or function character.
static NSString *legible(NSString *key) {
  if ([key isEqual:@"\U0001F310"]) return @"fn";
  switch ([key characterAtIndex:0]) {
    case 0x03: return @"⌤";
    case 0x08:
    case 0x7f: return @"⌫";
    case '\t':
    case 0x19: return @"⇥";
    case '\r':
    case '\n': return @"↩";
    case 0x1b: return @"⎋";
    case ' ': return @"Space";
    case NSUpArrowFunctionKey: return @"↑";
    case NSDownArrowFunctionKey: return @"↓";
    case NSLeftArrowFunctionKey: return @"←";
    case NSRightArrowFunctionKey: return @"→";
    case NSDeleteFunctionKey: return @"⌦";
    case NSHomeFunctionKey: return @"↖";
    case NSEndFunctionKey: return @"↘";
    case NSPageUpFunctionKey: return @"⇞";
    case NSPageDownFunctionKey: return @"⇟";
  }
  unichar first = [key characterAtIndex:0];
  if (first >= NSF1FunctionKey && first <= NSF35FunctionKey)
    return [NSString stringWithFormat:@"F%d", first - NSF1FunctionKey + 1];
  return first < 0x20 ? nil : key;
}

@interface MenuClient : NSObject
@property int fd;
@property dispatch_source_t source;
@property NSMutableData *input;
@end
@implementation MenuClient
@end

@implementation MenuServer {
  id _application;
  NSString *_path;
  int _listener;
  dispatch_source_t _accepting;
  NSMutableArray<MenuClient *> *_clients;
  NSMutableDictionary<NSNumber *, id> *_elements;
  NSMapTable<id, NSNumber *> *_identifiers;
  NSUInteger _next;
  NSArray *_titles;
}

- (instancetype)initWithApplication:(id)element path:(NSString *)path {
  if (!(self = [super init])) return nil;
  _application = element;
  _path = path;
  _clients = [NSMutableArray new];
  _elements = [NSMutableDictionary new];
  _identifiers = [NSMapTable strongToStrongObjectsMapTable];
  struct sockaddr_un address = {.sun_family = AF_UNIX};
  if (strlcpy(address.sun_path, path.fileSystemRepresentation, sizeof(address.sun_path)) >=
      sizeof(address.sun_path))
    return nil;
  unlink(address.sun_path);
  _listener = socket(AF_UNIX, SOCK_STREAM, 0);
  // The runtime directory is already private to this user.
  if (_listener < 0 || bind(_listener, (struct sockaddr *)&address, sizeof(address)) != 0 ||
      listen(_listener, 4) != 0)
    return nil;
  fcntl(_listener, F_SETFD, FD_CLOEXEC);
  _accepting = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, _listener, 0, AccessibilityQueue);
  __weak MenuServer *weak = self;
  dispatch_source_set_event_handler(_accepting, ^{ [weak accept]; });
  dispatch_resume(_accepting);
  return self;
}

- (void)remove { unlink(_path.fileSystemRepresentation); }

- (void)accept {
  int fd = accept(_listener, NULL, NULL);
  if (fd < 0) return;
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
  fcntl(fd, F_SETFD, FD_CLOEXEC);
  fcntl(fd, F_SETFL, O_NONBLOCK);
  MenuClient *client = [MenuClient new];
  client.fd = fd;
  client.input = [NSMutableData new];
  client.source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, AccessibilityQueue);
  dispatch_source_set_event_handler(client.source, ^{ [self read:client]; });
  dispatch_source_set_cancel_handler(client.source, ^{ close(fd); });
  [_clients addObject:client];
  dispatch_resume(client.source);
}

- (void)drop:(MenuClient *)client {
  if (![_clients containsObject:client]) return;
  [_clients removeObject:client];
  dispatch_source_cancel(client.source);
  if (_clients.count) return;
  // Nobody can ask for these anymore.
  [_elements removeAllObjects];
  [_identifiers removeAllObjects];
}

- (void)read:(MenuClient *)client {
  char bytes[4096];
  ssize_t count = read(client.fd, bytes, sizeof(bytes));
  if (count < 0 && (errno == EAGAIN || errno == EINTR)) return;
  if (count <= 0 || client.input.length > 65536) return [self drop:client];
  [client.input appendBytes:bytes length:count];
  NSRange end;
  NSData *newline = [NSData dataWithBytes:"\n" length:1];
  while ((end = [client.input rangeOfData:newline options:0 range:NSMakeRange(0, client.input.length)])
             .location != NSNotFound) {
    NSData *line = [client.input subdataWithRange:NSMakeRange(0, end.location)];
    [client.input replaceBytesInRange:NSMakeRange(0, end.location + 1) withBytes:NULL length:0];
    id request = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
    [self send:[self answer:[request isKindOfClass:NSDictionary.class] ? request : @{}] to:client];
  }
}

- (void)send:(NSDictionary *)reply to:(MenuClient *)client {
  NSMutableData *line = [[NSJSONSerialization dataWithJSONObject:reply options:0 error:nil] mutableCopy];
  [line appendBytes:"\n" length:1];
  const char *bytes = line.bytes;
  size_t left = line.length;
  while (left) {
    ssize_t sent = write(client.fd, bytes, left);
    if (sent < 0 && errno == EINTR) continue;
    // A reader this far behind has stopped listening.
    if (sent < 0 && errno == EAGAIN) {
      struct pollfd writable = {.fd = client.fd, .events = POLLOUT};
      if (poll(&writable, 1, 500) == 1) continue;
    }
    if (sent <= 0) return [self drop:client];
    bytes += sent;
    left -= sent;
  }
}

- (NSDictionary *)answer:(NSDictionary *)request {
  id op = request[@"op"], identifier = request[@"id"];
  if (identifier && ![identifier isKindOfClass:NSNumber.class]) return @{@"error" : @"invalid id"};
  if ([op isEqual:@"menu"]) {
    if ([identifier integerValue] == 0) {
      id bar = attribute(_application, kAXMenuBarAttribute);
      if (!bar) return @{@"error" : @"the application has no menu bar"};
      NSArray *items = [self itemsIn:bar];
      _titles = [items valueForKey:@"title"];
      return @{@"menu" : @0, @"items" : items};
    }
    id element = _elements[identifier];
    id menu = [attribute(element, kAXChildrenAttribute) firstObject];
    if (!element || !menu) return @{@"error" : @"this menu is no longer available"};
    return @{@"menu" : identifier, @"items" : [self itemsIn:menu]};
  }
  if ([op isEqual:@"press"]) {
    id element = _elements[identifier ?: @0];
    if (!element) return @{@"error" : @"this item is no longer available"};
    AXError result = AXUIElementPerformAction((__bridge AXUIElementRef)element, kAXPressAction);
    // Items that open a modal dialog only answer once it closes.
    if (result != kAXErrorSuccess && result != kAXErrorCannotComplete)
      return @{@"error" : @"the application refused this action"};
    dispatch_async(dispatch_get_main_queue(), ^{ WindowsMayChange(); });
    return @{@"pressed" : identifier};
  }
  return @{@"error" : @"unknown request"};
}

- (NSArray<NSDictionary *> *)itemsIn:(id)menu {
  static NSArray *names;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    names = @[
      (__bridge id)kAXTitleAttribute, (__bridge id)kAXEnabledAttribute,
      (__bridge id)kAXMenuItemCmdCharAttribute, (__bridge id)kAXMenuItemCmdModifiersAttribute,
      (__bridge id)kAXMenuItemCmdVirtualKeyAttribute, (__bridge id)kAXMenuItemMarkCharAttribute,
      (__bridge id)kAXChildrenAttribute
    ];
  });
  NSMutableArray *items = [NSMutableArray new];
  for (id element in attribute(menu, kAXChildrenAttribute)) {
    CFArrayRef read = NULL;
    if (AXUIElementCopyMultipleAttributeValues((__bridge AXUIElementRef)element,
                                               (__bridge CFArrayRef)names, 0, &read) != kAXErrorSuccess)
      continue;
    NSArray *values = CFBridgingRelease(read);
    // Missing values arrive as wrapped errors, never as strings or numbers.
    NSString * (^text)(NSUInteger) = ^NSString *(NSUInteger index) {
      return [values[index] isKindOfClass:NSString.class] ? values[index] : @"";
    };
    NSNumber * (^number)(NSUInteger) = ^NSNumber *(NSUInteger index) {
      return [values[index] isKindOfClass:NSNumber.class] ? values[index] : nil;
    };
    NSArray *children = [values[6] isKindOfClass:NSArray.class] ? values[6] : @[];
    if (!text(0).length && !children.count) {
      [items addObject:@{@"separator" : @YES}];
      continue;
    }
    // Menus drawn by macOS replace this name of the Continuity Camera item.
    if ([text(0) hasPrefix:@"<<"]) continue;
    // Items keep their identifier, so a click made while a menu is read again
    // still finds its item.
    NSNumber *identifier = [_identifiers objectForKey:element];
    if (!identifier) {
      identifier = @(++_next);
      [_identifiers setObject:identifier forKey:element];
      _elements[identifier] = element;
    }
    NSMutableDictionary *item = [@{
      @"id" : identifier,
      @"title" : text(0),
      @"enabled" : @(number(1).boolValue),
      @"submenu" : @(children.count > 0),
    } mutableCopy];
    if (text(5).length) item[@"mark"] = text(5);
    NSString *key = text(2).length ? legible(text(2)) : number(4) ? glyphFor(number(4).integerValue) : nil;
    if (key) {
      // Command is implied unless its own bit removes it.
      NSInteger bits = number(3).integerValue;
      item[@"key"] = key;
      NSMutableArray *held = [NSMutableArray new];
      if (bits & 1 << 4) [held addObject:@"function"];  // Has no public name.
      if (bits & kAXMenuItemModifierControl) [held addObject:@"control"];
      if (bits & kAXMenuItemModifierOption) [held addObject:@"option"];
      if (bits & kAXMenuItemModifierShift) [held addObject:@"shift"];
      if (!(bits & kAXMenuItemModifierNoCommand)) [held addObject:@"command"];
      item[@"modifiers"] = held;
    }
    [items addObject:item];
  }
  return items;
}

- (void)refresh {
  dispatch_async(AccessibilityQueue, ^{
    if (!self->_clients.count || !self->_titles) return;
    NSMutableArray *titles = [NSMutableArray new];
    for (id item in attribute(attribute(self->_application, kAXMenuBarAttribute), kAXChildrenAttribute))
      [titles addObject:attribute(item, kAXTitleAttribute) ?: @""];
    if (!titles.count || [titles isEqual:self->_titles]) return;
    self->_titles = titles;
    for (MenuClient *client in self->_clients.copy) [self send:@{@"changed" : @YES} to:client];
  });
}
@end
