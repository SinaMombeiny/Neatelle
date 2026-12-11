#include "MacWindowHelper.hpp"

#import <AppKit/AppKit.h>
#include <QWindow>

void applyNativeWindowChrome(QWindow *window) {
    if (!window) return;
    NSView *nsView = reinterpret_cast<NSView *>(window->winId());
    if (!nsView) return;
    NSWindow *nsWindow = [nsView window];
    if (!nsWindow) return;

    nsWindow.titleVisibility = NSWindowTitleHidden;
    nsWindow.titlebarAppearsTransparent = YES;
    if (@available(macOS 11.0, *)) {
        nsWindow.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
        nsWindow.toolbarStyle = NSWindowToolbarStyleUnified;
    }
    nsWindow.styleMask |= NSWindowStyleMaskFullSizeContentView;
    nsWindow.movableByWindowBackground = YES;
    nsWindow.backgroundColor = [NSColor blackColor];
    nsWindow.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
}
