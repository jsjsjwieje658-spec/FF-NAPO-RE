#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FFCheat.h"

// ============================================================
// NAPO-ESP-RE — External memory scanner app (giống NAPO-ESP-FF.Tipa)
// App riêng → cài TrollStore → quét RAM Free Fire từ ngoài
// ============================================================

@interface NAPOAppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation NAPOAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    
    // Main view controller
    UIViewController *vc = [UIViewController new];
    vc.view.backgroundColor = [UIColor blackColor];
    
    // Title
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(20, 60, 300, 40)];
    title.text = @"NAPO ESP RE";
    title.textColor = [UIColor cyanColor];
    title.font = [UIFont boldSystemFontOfSize:28];
    [vc.view addSubview:title];
    
    // Status
    UILabel *status = [[UILabel alloc] initWithFrame:CGRectMake(20, 110, 300, 30)];
    status.text = @"External Memory Scanner";
    status.textColor = [UIColor grayColor];
    status.font = [UIFont systemFontOfSize:14];
    [vc.view addSubview:status];
    
    // Start button
    UIButton *startBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    startBtn.frame = CGRectMake(20, 180, 300, 50);
    [startBtn setTitle:@"START SCANNER" forState:UIControlStateNormal];
    startBtn.backgroundColor = [UIColor greenColor];
    [startBtn setTitleColor:[UIColor blackColor] forState:UIControlStateNormal];
    startBtn.titleLabel.font = [UIFont boldSystemFontOfSize:18];
    startBtn.layer.cornerRadius = 10;
    [startBtn addTarget:self action:@selector(startScanner) forControlEvents:UIControlEventTouchUpInside];
    [vc.view addSubview:startBtn];
    
    // Stop button
    UIButton *stopBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    stopBtn.frame = CGRectMake(20, 250, 300, 50);
    [stopBtn setTitle:@"STOP" forState:UIControlStateNormal];
    stopBtn.backgroundColor = [UIColor redColor];
    [stopBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    stopBtn.titleLabel.font = [UIFont boldSystemFontOfSize:18];
    stopBtn.layer.cornerRadius = 10;
    [stopBtn addTarget:self action:@selector(stopScanner) forControlEvents:UIControlEventTouchUpInside];
    [vc.view addSubview:stopBtn];
    
    // Info label
    UILabel *info = [[UILabel alloc] initWithFrame:CGRectMake(20, 330, 300, 150)];
    info.numberOfLines = 0;
    info.textColor = [UIColor lightGrayColor];
    info.font = [UIFont systemFontOfSize:12];
    info.text = @"Instructions:\n1. Open Free Fire\n2. Start a match\n3. Press START SCANNER\n4. ESP overlay will appear";
    [vc.view addSubview:info];
    
    self.window.rootViewController = vc;
    [self.window makeKeyAndVisible];
    
    return YES;
}

- (void)startScanner {
    NSLog(@"[NAPO] Starting external scanner...");
    [[FFCheat shared] start];
    
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Started" 
        message:@"Scanner running. Open Free Fire to see ESP." 
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self.window.rootViewController presentViewController:alert animated:YES completion:nil];
}

- (void)stopScanner {
    NSLog(@"[NAPO] Stopping scanner...");
    [[FFCheat shared] stop];
}

@end

// ============================================================
// MAIN — entry point
// ============================================================

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([NAPOAppDelegate class]));
    }
}
