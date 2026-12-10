#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FFCheat.h"

// ============================================================
// ENTRY POINT — constructor, gọi trước main()
// Injected as dylib → tự start khi game load
// ============================================================

__attribute__((constructor))
static void FFEntry(void) {
    @autoreleasepool {
        NSLog(@"[FF] NAPO-ESP-RE loaded!");
        
        // Delay để game init xong
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NSLog(@"[FF] Starting cheat engine...");
            [[FFCheat shared] start];
        });
        
        // Register for app lifecycle
        [[NSNotificationCenter defaultCenter] addObserverForName:
            UIApplicationDidBecomeActiveNotification
            object:nil queue:[NSOperationQueue mainQueue]
            usingBlock:^(NSNotification *note) {
                NSLog(@"[FF] App became active");
            }];
    }
}
