//
//  PiPManager.h
//  LiveContainer
//
//  Created by s s on 2025/6/3.
//
@import Foundation;
@import AVKit;
@import UIKit;
#import "FoundationPrivate.h"
#import "AppSceneViewController.h"

API_AVAILABLE(ios(16.0))
@interface PiPManager : NSObject<AVPictureInPictureControllerDelegate>
@property (class, nonatomic, readonly) PiPManager *shared;
// The shared instance only if one already exists,
// nil otherwise: reading this never creates it.
// Creating it activates the audio session in init,
// which can interrupt music, so read-only PiP state
// checks use this (no instance means nothing is in
// PiP) and only actually starting PiP reads shared.
@property (class, nonatomic, readonly, nullable) PiPManager *existingShared;
@property (nonatomic, readonly) bool isPiP;
- (BOOL)isPiPWithVC:(AppSceneViewController*)vc;
- (BOOL)isPiPWithDecoratedVC:(UIViewController*)vc;
- (void)stopPiP;
// Stop PiP because this app is closing: the window
// must not be un-minimized back onto the stage, and a
// kept controller for it is dropped.
- (void)stopPiPForClosingVC:(AppSceneViewController*)vc;
// Cancel a queued switch to this app (it was tapped
// to come to the front instead). YES if one was queued.
- (BOOL)cancelPendingPiPWithVC:(AppSceneViewController*)vc;
- (void)startPiPWithVC:(AppSceneViewController*)vc;

@end
