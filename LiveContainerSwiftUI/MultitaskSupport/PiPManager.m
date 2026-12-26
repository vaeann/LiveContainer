//
//  PiPManager.m
//  LiveContainer
//
//  Created by s s on 2025/6/3.
//
#include "PiPManager.h"
#include "AppSceneViewController.h"
#include "DecoratedAppSceneViewController.h"
#include "../../LiveContainer/utils.h"

// One state machine owns PiP (Ann 2026-12-26): idle,
// starting, active, stopping. Switching apps does not
// fake the old controller's stop callback and does not
// guess with fixed delays: the new app is remembered as
// pending, the old controller is stopped, and only its
// real did-stop (or failure) callback starts the new
// one. Every delegate callback first checks it came
// from the current controller, so a late callback from
// a replaced controller can never restore or clear the
// new app's window.
typedef NS_ENUM(NSInteger, LCPiPState) {
    LCPiPStateIdle,
    LCPiPStateStarting,
    LCPiPStateActive,
    LCPiPStateStopping,
};

API_AVAILABLE(ios(16.0))
@interface PiPManager()
@property(nonatomic, strong) UIView *pipVideoCallContentView;
@property(nonatomic, strong) AVPictureInPictureVideoCallViewController *pipVideoCallViewController;
@property(nonatomic, strong) AVPictureInPictureController *pipController;
@property(nonatomic, strong) AppSceneViewController* displayingVC;
@property(nonatomic, strong) AppSceneViewController* pendingVC;
@property(nonatomic, weak) AppSceneViewController* closingVC;
@property(nonatomic) LCPiPState state;
@property(nonatomic) BOOL contentMovedToPiP;
@property(nonatomic) BOOL observingPiPBounds;
- (void)beginPiPWithVC:(AppSceneViewController*)vc;
- (void)finishPiPWithController:(AVPictureInPictureController*)controller failed:(BOOL)failed;
@end


@implementation PiPManager
API_AVAILABLE(ios(16.0))
static PiPManager* sharedInstance = nil;

+ (instancetype)shared {
    if(!sharedInstance)
        sharedInstance = [[self alloc] init];
    return sharedInstance;
}

+ (instancetype)existingShared {
    return sharedInstance;
}

- (DecoratedAppSceneViewController *)displayingDecoratedVC {
    return (id)self.displayingVC.delegate;
}

- (BOOL)isPiP {
    return self.state != LCPiPStateIdle;
}

- (BOOL)isPiPWithVC:(AppSceneViewController*)vc {
    if (!vc) return NO;
    if (self.pendingVC == vc) return YES;
    return self.state != LCPiPStateIdle && self.displayingVC == vc;
}

- (BOOL)isPiPWithDecoratedVC:(UIViewController*)vc {
    if (!vc) return NO;
    return self.state != LCPiPStateIdle && self.displayingDecoratedVC == vc;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSError* error = nil;
        [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:&error];
        [[AVAudioSession sharedInstance] setActive:YES withOptions:1 error:&error];
    }
    return self;
}

- (void)startPiPWithVC:(AppSceneViewController*)vc {
    if (!vc) return;
    if (self.state == LCPiPStateIdle) {
        // Auto-end off keeps the stopped controller for
        // the same app: restart it as-is. Any other app
        // gets a fresh controller below.
        if (self.pipController && self.displayingVC == vc) {
            self.state = LCPiPStateStarting;
            [self.pipController startPictureInPicture];
            return;
        }
        [self beginPiPWithVC:vc];
        return;
    }
    if (self.displayingVC == vc && self.state != LCPiPStateStopping) {
        // Already starting or up for this app.
        self.pendingVC = nil;
        return;
    }
    // Switch (or restart the same app once its stop
    // lands): remember who is next and stop the current
    // controller. Its real callback starts the pending
    // app; nothing is faked and nothing waits on a
    // fixed delay.
    self.pendingVC = vc;
    if (self.state != LCPiPStateStopping) {
        self.state = LCPiPStateStopping;
        [self.pipController stopPictureInPicture];
    }
}

- (void)beginPiPWithVC:(AppSceneViewController*)vc {
    self.displayingVC = vc;
    self.pendingVC = nil;
    self.closingVC = nil;
    self.contentMovedToPiP = NO;
    self.state = LCPiPStateStarting;
    self.pipVideoCallViewController = [AVPictureInPictureVideoCallViewController new];
    self.pipVideoCallViewController.preferredContentSize = vc.view.bounds.size;
    if(vc.usesHostingControllerAPI) {
        self.pipVideoCallContentView = [[UIView alloc] initWithFrame:self.pipVideoCallViewController.view.bounds];
        self.pipVideoCallContentView.layer.anchorPoint = CGPointMake(0, 0);
        self.pipVideoCallContentView.layer.position = CGPointMake(0, 0);
        [self.pipVideoCallViewController.view addSubview:self.pipVideoCallContentView];
    } else {
        self.pipVideoCallContentView = vc.contentView;
    }
    AVPictureInPictureControllerContentSource* contentSource = [[AVPictureInPictureControllerContentSource alloc] initWithActiveVideoCallSourceView:vc.view contentViewController:self.pipVideoCallViewController];
    self.pipController = [[AVPictureInPictureController alloc] initWithContentSource:contentSource];
    self.pipController.canStartPictureInPictureAutomaticallyFromInline = YES;
    self.pipController.delegate = self;
    [self.pipController setValue:@1 forKey:@"controlsStyle"];
    // No fixed delay: callers bring a minimized window
    // to the front first and start PiP from that
    // animation's completion, so the source view is
    // already on stage here.
    [self.pipController startPictureInPicture];
}

- (void)stopPiP {
    self.pendingVC = nil;
    if (self.state == LCPiPStateStarting || self.state == LCPiPStateActive) {
        self.state = LCPiPStateStopping;
        [self.pipController stopPictureInPicture];
    }
}

- (BOOL)cancelPendingPiPWithVC:(AppSceneViewController*)vc {
    if (!vc || self.pendingVC != vc) return NO;
    self.pendingVC = nil;
    return YES;
}

- (void)stopPiPForClosingVC:(AppSceneViewController*)vc {
    if (!vc) return;
    if (self.pendingVC == vc) {
        self.pendingVC = nil;
    }
    if (self.displayingVC != vc) return;
    if (self.state == LCPiPStateIdle) {
        // A kept controller for an app that is going
        // away must not outlive it.
        self.pipController.delegate = nil;
        self.pipController = nil;
        self.pipVideoCallViewController = nil;
        self.pipVideoCallContentView = nil;
        self.displayingVC = nil;
        return;
    }
    // The window is closing: stopping PiP must not
    // un-minimize it back onto the stage.
    self.closingVC = vc;
    if (self.state != LCPiPStateStopping) {
        self.state = LCPiPStateStopping;
        [self.pipController stopPictureInPicture];
    }
}

// PIP delegate. Every callback checks the controller
// first: only the current controller may move state.
- (void)pictureInPictureControllerWillStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    if (pictureInPictureController != self.pipController) return;
    self.state = LCPiPStateStarting;
    [self.displayingDecoratedVC minimizeWindowPiP];
    if(self.displayingVC.usesHostingControllerAPI) {
        self.pipVideoCallContentView.frame = CGRectMake(0, 0, self.displayingVC.view.bounds.size.width, self.displayingVC.view.bounds.size.height);
        self.pipVideoCallViewController.additionalSafeAreaInsets = self.displayingVC.view.safeAreaInsets;
        [self.pipVideoCallContentView addSubview:self.displayingVC.contentView];
    } else {
        self.displayingVC.contentView.frame = CGRectMake(0, 0, self.displayingVC.view.bounds.size.width, self.displayingVC.view.bounds.size.height);
    }
    [self.pipVideoCallViewController.view addSubview:self.pipVideoCallContentView];
    self.contentMovedToPiP = YES;
    if (!self.observingPiPBounds) {
        [self.pipVideoCallViewController.view.layer addObserver:self
                                    forKeyPath:@"bounds"
                                       options:NSKeyValueObservingOptionNew
                                       context:NULL];
        self.observingPiPBounds = YES;
    }
    self.pipVideoCallViewController.preferredContentSize = self.displayingVC.view.bounds.size;
    [self.displayingVC setBackgroundNotificationEnabled:false];
    self.displayingVC.shouldIgnoreSceneUpdates = YES;
}

- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    if (pictureInPictureController != self.pipController) return;
    // A stop requested while starting stays stopping;
    // its did-stop callback finishes the job.
    if (self.state == LCPiPStateStarting) {
        self.state = LCPiPStateActive;
    }
}

- (void)pictureInPictureControllerWillStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    if (pictureInPictureController != self.pipController) return;
    self.state = LCPiPStateStopping;
    self.displayingVC.shouldIgnoreSceneUpdates = NO;
    // Switching to another app or closing this one:
    // the old window stays minimized instead of
    // flashing back to the front on its way out.
    if (!self.pendingVC && self.closingVC != self.displayingVC) {
        [self.displayingDecoratedVC unminimizeWindowPiP];
    }
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    [self finishPiPWithController:pictureInPictureController failed:NO];
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController failedToStartPictureInPictureWithError:(NSError *)error {
    NSLog(@"%@", error.description);
    [self finishPiPWithController:pictureInPictureController failed:YES];
}

- (void)finishPiPWithController:(AVPictureInPictureController *)controller failed:(BOOL)failed {
    if (controller != self.pipController || self.state == LCPiPStateIdle) return;
    AppSceneViewController *oldVC = self.displayingVC;
    DecoratedAppSceneViewController *oldDecoratedVC = self.displayingDecoratedVC;
    AppSceneViewController *nextVC = self.pendingVC;
    BOOL closing = (self.closingVC == oldVC);
    self.pendingVC = nil;
    self.closingVC = nil;
    self.state = LCPiPStateIdle;

    if (self.observingPiPBounds) {
        [self.pipVideoCallViewController.view.layer removeObserver:self forKeyPath:@"bounds"];
        self.observingPiPBounds = NO;
    }
    if (self.contentMovedToPiP) {
        [oldVC.view insertSubview:oldVC.contentView atIndex:0];
        self.contentMovedToPiP = NO;
    }
    [oldVC setBackgroundNotificationEnabled:true];
    oldVC.shouldIgnoreSceneUpdates = NO;
    // resize if needed (eg orientation differs)
    [oldDecoratedVC updateVerticalConstraints];
    self.pipVideoCallContentView.transform = CGAffineTransformIdentity;
    if (failed && !nextVC && !closing) {
        // Will-start may already have minimized the
        // window before the failure: put it back.
        [oldDecoratedVC unminimizeWindowPiP];
    }

    NSNumber *autoEndPiP = [NSUserDefaults.lcSharedDefaults objectForKey:@"LCAutoEndPiP"];
    BOOL keepController = !failed && !nextVC && !closing && !(autoEndPiP ? autoEndPiP.boolValue : YES);
    if (!keepController) {
        self.pipController.delegate = nil;
        self.pipController = nil;
        self.pipVideoCallViewController = nil;
        self.pipVideoCallContentView = nil;
        self.displayingVC = nil;
    }
    // FIXME: HostingController path causes a tiny flicker during transition to and from PiP.
    if (nextVC) {
        [self beginPiPWithVC:nextVC];
    }
}

- (void)observeValueForKeyPath:(NSString*)keyPath ofObject:(NSObject*)object change:(NSDictionary<NSString *,id> *) change context:(void *) context {
    if (object != self.pipVideoCallViewController.view.layer || !self.displayingVC) return;
    CGRect rect = [change[@"new"] CGRectValue];
    CGSize contentSize = self.displayingVC.contentView.bounds.size;
    if (contentSize.width <= 0 || contentSize.height <= 0) return;
    CGFloat scale = self.displayingVC.usesHostingControllerAPI ? self.displayingVC.scaleRatio : 1;
    CGAffineTransform transform1 = CGAffineTransformScale(CGAffineTransformIdentity, rect.size.width / contentSize.width/scale,rect.size.height /contentSize.height/scale);
    self.pipVideoCallContentView.transform = transform1;
}

@end
