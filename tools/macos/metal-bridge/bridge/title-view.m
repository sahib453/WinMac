// The view that leaves the title bar to the window.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// Leave title-bar dragging and double clicks to the window.
@interface WinMacTitleView : NSView
@end

@implementation WinMacTitleView
- (NSView *)hitTest:(NSPoint)point { return nil; }

- (void)resizeForWindow:(NSNotification *)note
{
    NSWindow *window = self.window;
    if (!window) return;
    CGFloat left = NSMinX([self convertRect:self.bounds toView:nil]);
    CGFloat width = MAX(0, window.frame.size.width - left - 16);
    [self setFrameSize:NSMakeSize(width, self.frame.size.height)];
}
@end

// Keep Wine's window title for the Window menu and accessibility. Display it
// beside the traffic lights, including any subsequent frame statistics.
static void install_left_title(NSWindow *window)
{
    if (!(window.styleMask & NSWindowStyleMaskTitled)) return;

    NSTextField *label = [NSTextField labelWithString:window.title];
    label.font = [NSFont titleBarFontOfSize:0];
    label.alignment = NSTextAlignmentLeft;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    [label bind:NSValueBinding toObject:window withKeyPath:@"title" options:nil];
    [label sizeToFit];

    NSTitlebarAccessoryViewController *accessory = [NSTitlebarAccessoryViewController new];
    accessory.layoutAttribute = NSLayoutAttributeLeft;
    WinMacTitleView *container = [[WinMacTitleView alloc] initWithFrame:NSMakeRect(
        0, 0, label.frame.size.width + 12, label.frame.size.height)];
    [label setFrameOrigin:NSMakePoint(6, 0)];
    label.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin | NSViewMaxYMargin;
    [container addSubview:label];
    accessory.view = container;
    [window addTitlebarAccessoryViewController:accessory];
    window.titleVisibility = NSWindowTitleHidden;
    [NSNotificationCenter.defaultCenter addObserver:container selector:@selector(resizeForWindow:)
        name:NSWindowDidResizeNotification object:window];
    [container resizeForWindow:nil];
}
