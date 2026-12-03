#ifndef TouchLyrics_Bridging_Header_h
#define TouchLyrics_Bridging_Header_h

#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

// MARK: - Private DFRFoundation C API

extern void DFRSystemModalShowsCloseBoxWhenFrontMost(BOOL showsCloseBox);
extern void DFRElementSetControlStripPresenceForIdentifier(NSString *identifier, BOOL present);

// MARK: - Private AppKit Touch Bar Control Strip & System Modal Extensions

@interface NSTouchBarItem (TouchLyricsControlStrip)

+ (void)addSystemTrayItem:(NSTouchBarItem *)item;
+ (void)removeSystemTrayItem:(NSTouchBarItem *)item;

@end

@interface NSTouchBar (TouchLyricsSystemModal)

+ (void)presentSystemModalTouchBar:(NSTouchBar *)touchBar
          systemTrayItemIdentifier:(NSString *)identifier;

+ (void)presentSystemModalTouchBar:(NSTouchBar *)touchBar
                         placement:(long long)placement
          systemTrayItemIdentifier:(NSString *)identifier;

+ (void)dismissSystemModalTouchBar:(NSTouchBar *)touchBar;
+ (void)minimizeSystemModalTouchBar:(NSTouchBar *)touchBar;

@end

NS_ASSUME_NONNULL_END

#endif /* TouchLyrics_Bridging_Header_h */
