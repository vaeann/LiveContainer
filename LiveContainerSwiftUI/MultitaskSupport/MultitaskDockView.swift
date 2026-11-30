//
//  MultitaskDockView.swift
//  LiveContainer
//
//  Created by boa-z on 2025/6/28.
//

import Foundation
import SwiftUI
import UIKit
import Combine

// MARK: - App Info Provider
class AppInfoProvider {
    
    static let shared = AppInfoProvider()
    
    private var infoCacheByUUID = [String: LCAppInfo]()
    private var infoCacheByName = [String: LCAppInfo]()
    private let cacheQueue = DispatchQueue(label: "com.livecontainer.appinfoprovider.cachequeue", attributes: .concurrent)
    
    private init() {}
    
    public func findAppInfo(appName: String, dataUUID: String) -> LCAppInfo? {
        if let appInfo = findAppInfoFromSharedModel(appName: appName, dataUUID: dataUUID) {
            return appInfo
        }
        if let appInfo = findAppInfo(byUUID: dataUUID) {
            return appInfo
        }
        return findAppInfo(byName: appName)
    }
    
    public func findAppInfo(byUUID dataUUID: String) -> LCAppInfo? {
        if let cachedInfo = cacheQueue.sync(execute: { infoCacheByUUID[dataUUID] }) {
            return cachedInfo
        }
        
        guard let appGroupPath = LCSharedUtils.appGroupPath()?.path else { return nil }
        
        let searchPaths = [
            "\(appGroupPath)/LiveContainer/Data/Application/\(dataUUID)/LCAppInfo.plist",
            "\(appGroupPath)/Containers/\(dataUUID)/LCAppInfo.plist",
            "\(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.path ?? "")/Data/Application/\(dataUUID)/LCAppInfo.plist"
        ]
        
        for path in searchPaths {
            if FileManager.default.fileExists(atPath: path),
               let appInfoDict = NSDictionary(contentsOfFile: path),
               let bundlePath = appInfoDict["bundlePath"] as? String,
               let appInfo = LCAppInfo(bundlePath: bundlePath) {
                
                cacheQueue.async(flags: .barrier) { self.infoCacheByUUID[dataUUID] = appInfo }
                return appInfo
            }
        }
        return nil
    }

    public func findAppInfo(byName appName: String) -> LCAppInfo? {
        if let cachedInfo = cacheQueue.sync(execute: { infoCacheByName[appName] }) {
            return cachedInfo
        }

        var searchPaths: [String] = []
        if let appGroupPath = LCSharedUtils.appGroupPath()?.path {
            searchPaths.append("\(appGroupPath)/LiveContainer/Applications")
        }
        if let docPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.path {
            searchPaths.append("\(docPath)/Applications")
        }

        for appsPath in searchPaths {
            guard let appDirs = try? FileManager.default.contentsOfDirectory(atPath: appsPath) else { continue }
            
            for appDir in appDirs where appDir.hasSuffix(".app") {
                if let appInfo = LCAppInfo(bundlePath: "\(appsPath)/\(appDir)"), appInfo.displayName() == appName {
                    cacheQueue.async(flags: .barrier) { self.infoCacheByName[appName] = appInfo }
                    return appInfo
                }
            }
        }
        return nil
    }

    private func findAppInfoFromSharedModel(appName: String, dataUUID: String) -> LCAppInfo? {
        let allApps = DataManager.shared.model.apps + DataManager.shared.model.hiddenApps
        
        for appModel in allApps {
            if appModel.appInfo.containers.contains(where: { $0.folderName == dataUUID }) {
                return appModel.appInfo
            }
        }
        
        for appModel in allApps {
            if appModel.appInfo.displayName() == appName {
                return appModel.appInfo
            }
        }
        return nil
    }
    
    public func clearCache() {
        cacheQueue.async(flags: .barrier) {
            self.infoCacheByUUID.removeAll()
            self.infoCacheByName.removeAll()
        }
    }
}

// MARK: - App Model for Dock
@objc class DockAppModel: NSObject, ObservableObject, Identifiable {
    let id = UUID()
    @objc let appName: String
    @objc let appUUID: String
    let appInfo: LCAppInfo?
    let view: UIView?
    
    @objc init(appName: String, appUUID: String, appInfo: LCAppInfo? = nil, view: UIView?) {
        self.appName = appName
        self.appUUID = appUUID
        self.appInfo = appInfo
        self.view = view
        super.init()
    }
}

// MARK: - MultitaskDockView Manager
@available(iOS 16.0, *)
@objc public class MultitaskDockManager: NSObject, ObservableObject {
    @objc public static let shared = MultitaskDockManager()
    
    @Published var apps: [DockAppModel] = []
    @Published var isVisible: Bool = false
    /// The dock's resting state is the collapsed button; expanding is a
    /// deliberate double-tap, so a fresh multitask session never opens
    /// with the dock already expanded.
    @Published @objc var isCollapsed: Bool = true
    @Published var settingsChanged: Bool = false

    /// Whether the dock is currently parked off-screen with
    /// only its handle on the edge (hide-to-side). Since the
    /// handle became the dock's only collapsed form (Ann
    /// 2026-11-25, later: the orb is deleted), collapsed and
    /// hidden are the same resting state: isCollapsed says
    /// "not expanded", isDockHidden says the pill itself is
    /// off-screen and the handle is showing. 微珠's multitask
    /// takeover probes the @objc methods that drive this
    /// state (showDockFromHidden, toggleDockVisibility,
    /// hideDockToSide) by name.
    @Published var isDockHidden: Bool = false

    /// Status bar fix state: whether the host status bar override is
    /// currently applied.
    private var statusBarFixApplied = false

    /// The app currently in front in multitask (nil when every window
    /// is minimized, i.e. the user is on the LC home screen). The dock
    /// marks its icon with a breathing green dot. Maintained by
    /// updateStatusBarFix(), which already runs on every front-app
    /// change.
    @Published var frontAppUUID: String?
    /// The app that was in front before the current one — or
    /// the last one before everything went home: the handle's
    /// long press jumps back to it.
    var previousAppUUID: String?

    @objc public var windowHostingView = VirtualWindowsHostView()

    /// Tap-outside scrim （挡板）, second placement: the scrim lives
    /// inside each visible guest window's container (DecoratedApp-
    /// SceneViewController), above the scene and below the window bar
    /// and resize handle — the one spot proven to receive touches
    /// over a scene (the window bar does). The first attempt put the
    /// scrim in the key window above the app windows; on device the
    /// scene's remote layer still claimed those touches, so it never
    /// fired. Still pure host-side hit-testing: no cross-process
    /// machinery, no sendEvent hooks (both bisect-proven dead ends).
    /// Synced from updateDockFrame and hideDock; the per-window
    /// scrim carries a faint black 0.10 tint (a clear view claims
    /// no touches in this stack). A matching full-screen backdrop
    /// inside the hosting view covers the non-window areas.
    internal var hostingController: UIHostingController<AnyView>?
    private var tapOutsideBackdrop: UIView?

    public struct Constants {
        // MARK: - Layout & Sizing
        static let defaultDockWidth: CGFloat = 90.0
        static let minAdaptiveDockWidth: CGFloat = 50.0
        static let minAdaptiveIconSize: CGFloat = 10.0
        static let maxIconSize: CGFloat = 100.0
        static let initialDockShowHeight: CGFloat = 120.0

        // MARK: - Margins & Padding
        static let adaptiveWidthVerticalMargin: CGFloat = 20.0
        static let dockVerticalMargin: CGFloat = 30.0
        static let dockContentSpacing: CGFloat = 8.0
        static let dockVerticalPadding: CGFloat = 30.0
        // Extra padding is derived from dockVerticalPadding to match the SwiftUI layout exactly
        
        // MARK: - Ratios & Factors
        // 0.68 (Ann 2026-11-23, recalculated): at the old 0.75 the
        // icons filled the pill — 11.25 pt of side glass at width 90
        // read as oversized and cramped. 0.68 leaves a side margin of
        // ~24% of the icon size, ~1.8x the 8 pt inter-icon spacing:
        // icons 61.2, margins 14.4 at the default width.
        static let iconToWidthRatio: CGFloat = 0.68
        static let maxHeightRatioOfAvailableArea: CGFloat = 0.85
        
        // MARK: - Animation & Interaction


        static let standardAnimationDuration: TimeInterval = 0.3
        static let longAnimationDuration: TimeInterval = 0.4
        
        static let standardSpringDamping: CGFloat = 0.8
        static let standardSpringVelocity: CGFloat = 0.3

        // Hide (Ann 2026-11-23): a calm dematerialize, not a
        // performance — the exit fades in place at a small
        // scale on a plain ease curve. (The matching entrance
        // animation is gone: a session now starts on the
        // handle, whose own fadeIn is the entrance.)
        static let showHideScale: CGFloat = 0.92
        static let hideAnimationDuration: TimeInterval = 0.18

        // Collapse/expand morph (Ann 2026-11-24): ONE physical
        // spring drives the UIKit frame, the SwiftUI morph
        // progress and the root fades, so the dock stretches into
        // the capsule as a single motion. She first picked the
        // jelly tuning (response 0.6, damping 0.60) from the
        // demos, then found it wobbled too much on device and
        // asked for the calm unified spring instead — response
        // 0.55, damping 0.86: essentially no overshoot, just a
        // fluid settle. Before all this, the frame ran a 0.3 s
        // duration spring, the layout a response-0.3 spring
        // (different curve, same-looking numbers) and each icon
        // had its own delayed pop-in — three clocks, and the
        // expansion read as disjointed no matter how they were
        // tuned.
        static let morphSpringResponse: Double = 0.35
        static let morphSpringDamping: Double = 1.0
    }
    
    // Original dock width from user settings (without auto-adjustment)
    private var originalDockWidth: CGFloat {
        let storedValue = LCUtils.appGroupUserDefault.double(forKey: "LCDockWidth")
        return storedValue > 0 ? CGFloat(storedValue) : Constants.defaultDockWidth
    }
    
    // Calculate adaptive dock width (auto-adjust when exceeding safe area)
    public var dockWidth: CGFloat {
        guard !apps.isEmpty else { return originalDockWidth }
        
        let totalVerticalMargin = Constants.adaptiveWidthVerticalMargin * 2
        let availableHeight = self.safeAreaHeight - totalVerticalMargin
        
        let maxSafeHeight = availableHeight * Constants.maxHeightRatioOfAvailableArea
        
        let userWidth = originalDockWidth
        let iconSize = calculateIconSize(for: userWidth)
        let requiredHeight = expandedDockHeight(for: userWidth, iconSize: iconSize)
        
        if requiredHeight > maxSafeHeight && !apps.isEmpty {
            let baseHeight = expandedDockBaseHeight(for: userWidth, iconSize: iconSize)
            let availableForIcons = maxSafeHeight - baseHeight
            let maxAllowedIconSize = availableForIcons / CGFloat(apps.count)
            
            let targetIconSize = max(Constants.minAdaptiveIconSize, maxAllowedIconSize)
            
            let targetWidth = targetIconSize / Constants.iconToWidthRatio
            
            return max(Constants.minAdaptiveDockWidth, targetWidth)
        }
        
        return userWidth
    }
    
    // Calculate icon size based on dock width
    private func calculateIconSize(for width: CGFloat) -> CGFloat {
        let iconSize = width * Constants.iconToWidthRatio
        return max(Constants.minAdaptiveIconSize, min(Constants.maxIconSize, iconSize))
    }

    /// Extra end inset the pill shape needs beyond the side
    /// padding. A capsule's end is a semicircle of radius width/2;
    /// a square icon of the adaptive size only fits under that
    /// curve once its top edge clears
    /// width/2 - sqrt(width² - icon²)/2 — with the plain side
    /// padding the first icon's corners cross the glass outline
    /// (Ann 2026-11-22). Two points of air on top of the bare
    /// geometric minimum.
    func dockEndExtra(for width: CGFloat) -> CGFloat {
        let iconSize = calculateIconSize(for: width)
        let needed = width / 2 - (width * width - iconSize * iconSize).squareRoot() / 2
        // The +2 is the original snug fit; the extra +7 is
        // breathing room (Ann 2026-11-23: with the end icons
        // grazing the arc — a couple of points of glass at their
        // corners against ~17 at the tip — the pill's ends read
        // as pointy; more glass around the end icons makes the
        // caps read round instead).
        return max(0, needed - 4) + 9
    }

    private func expandedDockBaseHeight(for width: CGFloat, iconSize: CGFloat) -> CGFloat {
        // Expanded dock contents: (apps.count + 1) equal tiles —
        // the app icons and the home tile at the bottom, which is
        // icon-sized like the rest — with apps.count gaps between
        // them. The pill's curved ends add their own allowance on
        // top of the vertical padding, mirrored by the layout's
        // vertical padding. (Until 2026-11-26 the home tile's
        // allowance used the deleted collapse button's size
        // formula — 0.7 ratio, 44–80 clamp — leaving up to ~10pt
        // of phantom height at narrow dock widths.)
        let spacingCount = max(self.apps.count, 0)
        let totalSpacingHeight = CGFloat(spacingCount) * Constants.dockContentSpacing
        return Constants.dockVerticalPadding + iconSize + totalSpacingHeight + 2 * dockEndExtra(for: width)
    }

    private func expandedDockHeight(for width: CGFloat, iconSize: CGFloat) -> CGFloat {
        let baseHeight = expandedDockBaseHeight(for: width, iconSize: iconSize)
        let iconHeight = CGFloat(self.apps.count) * iconSize
        return baseHeight + iconHeight
    }

    private func collapsedDockHeight(for width: CGFloat) -> CGFloat {
        // 收起帧高直接等于宽（Ann 2026-11-23 定）：收起帧是个
        // 正方形——把手取这个高度，展开/收起的压扁也以它为
        // 纵向目标。旧公式（留白 30 + 按钮尺寸）是收起态还有
        // 按钮瓷砖时代的遗留。
        return width
    }
    

    // Calculate adaptive icon size
    public var adaptiveIconSize: CGFloat {
        return calculateIconSize(for: dockWidth)
    }

    public var keyWindow: UIWindow? {
        (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.windows.first
    }

    public var safeAreaInsets: UIEdgeInsets {
        if #available(iOS 11.0, *) {
            return keyWindow?.safeAreaInsets ?? .zero
        }
        return .zero
    }

    private var safeAreaHeight: CGFloat {
        keyWindow!.bounds.height - safeAreaInsets.top - safeAreaInsets.bottom
    }
    
    override init() {
        super.init()
        keyWindow!.rootViewController!.view.subviews.first!.addSubview(self.windowHostingView)
        setupDockView()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(userDefaultsDidChange),
            name: UserDefaults.didChangeNotification,
            object: LCUtils.appGroupUserDefault
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(deviceOrientationDidChange),
            name: UIDevice.orientationDidChangeNotification,
            object: nil
        )
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
        NotificationCenter.default.removeObserver(self, name: UIDevice.orientationDidChangeNotification, object: nil)
    }

    @objc private func deviceOrientationDidChange() {
        DispatchQueue.main.async {
            if self.isVisible {
                self.updateDockFrame()
            }
        }
    }
    
    @objc private func userDefaultsDidChange() {
        DispatchQueue.main.async {
            self.settingsChanged.toggle()
            // A breathing-light color picked in Settings
            // lands on the handle at once (Ann 2026-11-27):
            // it used to keep the old color until the dock
            // next collapsed, because the grip style was
            // only re-read as the handle appeared.
            self.hiddenHandle?.refreshGripColor()
            // The side-swipe switch lands on the live
            // handle at once, like the grip color.
            self.hiddenHandle?.sideSwipeEnabled = self.sideSwipeQuickSwitchEnabled
            if self.isVisible {
                self.updateDockFrame()
            }
        }
    }
    
    private func setupDockView() {
        DispatchQueue.main.async {
            let dockView = AnyView(MultitaskDockSwiftView()
                .environmentObject(self))
            
            self.hostingController = UIHostingController(rootView: dockView)
            self.hostingController?.view.autoresizingMask = [.flexibleTopMargin, .flexibleLeftMargin, .flexibleRightMargin, .flexibleBottomMargin]
            self.hostingController?.view.backgroundColor = .clear
            // An external multitask takeover （微珠） suppresses
            // the native dock by hiding THIS surface — it finds
            // the one hosting view in the window and sets it
            // hidden. Upstream's collapsed form (the orb) lived
            // inside that surface, so hiding it hid everything;
            // our handle is a sibling in the window instead
            // (it must stay on screen while the surface is
            // parked off-screen), so the takeover left it
            // behind (Ann 2026-11-27). Follow the surface: when
            // it is hidden from outside, the handle goes too;
            // when it comes back, the frame pass re-syncs it.
            // Nothing in LC ever hides this view, so a hidden
            // surface can only mean a takeover.
            if let surface = self.hostingController?.view {
                self.dockSurfaceObservation = surface.observe(\.isHidden, options: [.new]) { [weak self] _, change in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if change.newValue == true {
                            self.removeHiddenHandle()
                        } else if self.isVisible {
                            self.updateDockFrame(animated: false)
                        }
                    }
                }
            }
        }
    }

    private func updateDockFrame(animated: Bool = true) {
        guard let hostingController = hostingController else { return }

        let screenBounds = keyWindow!.bounds
        let currentDockWidth = self.dockWidth
        
        let dockHeight = calculateTargetDockHeight(forWidth: currentDockWidth)

        let currentFrame = hostingController.view.frame
        let isOnRightSide = (currentFrame.midX > screenBounds.width / 2) || (currentFrame.isEmpty)
        let targetX = calculateTargetX( 
                                    isDockHidden: self.isDockHidden, isOnRightSide: isOnRightSide, 
                                    dockWidth: currentDockWidth, 
                                    screenWidth: screenBounds.width)

        let targetY = calculateTargetY(for: currentFrame, 
                                    dockHeight: dockHeight, 
                                    screenHeight: screenBounds.height)
        
        let newFrame = CGRect(x: targetX, y: targetY, width: currentDockWidth, height: dockHeight)

        applyNewFrame(newFrame, for: hostingController, animated: animated)
        updateStatusBarFix()
        syncTapOutsideScrim()
        syncHiddenHandle(dockFrame: newFrame, isOnRightSide: isOnRightSide)
    }

    // MARK: - Hidden handle

    private var hiddenHandle: LCHiddenDockHandleView?
    private var dockSurfaceObservation: NSKeyValueObservation?

    /// The handle is the only thing a hidden dock leaves on
    /// screen (Ann 2026-11-25): it lives in the same superview as
    /// the dock itself (the top layer, above every guest window),
    /// on the dock's own edge, centered on the dock's height.
    /// Synced from updateDockFrame so every path that moves or
    /// hides the dock keeps it correct.
    /// Fade the handle out and take it off the window: the
    /// recall path (the dock is coming back) and the external
    /// takeover path (the dock surface was hidden from
    /// outside) both end here.
    private func removeHiddenHandle() {
        // A quick-switch session cannot outlive its
        // handle: if the handle goes (the dock recalls,
        // an external takeover hides the surface), the
        // ribbon and its dim go with it.
        dismissQuickSwitch()
        if let handle = hiddenHandle {
            hiddenHandle = nil
            UIView.animate(withDuration: 0.18, animations: {
                handle.alpha = 0
            }, completion: { _ in
                handle.removeFromSuperview()
            })
        }
    }

    // MARK: - Handle quick switcher

    /// The quick switcher session's pieces (Ann
    /// 2026-11-30, her design end to end): with the
    /// side-swipe switch on, an inward pull on the
    /// handle draws a three-icon ribbon out of the edge
    /// under the finger, on a shallow arc, while the
    /// stage stays fully transparent — no shade, no
    /// pointer (2026-11-30: both read as clutter);
    /// sliding steps the highlight through the dock's
    /// own order with Home as the last stop; releasing
    /// fully pulled-in switches to the highlighted
    /// stop. The long-press summon it first shipped
    /// with was hers to cancel an hour later —
    /// press-and-hold read unfluent next to one
    /// unbroken slide.
    private var quickSwitchView: LCDockQuickSwitchView?
    /// (uuid, name) per stop; a nil uuid is Home.
    private var quickSwitchStops: [(uuid: String?, name: String)] = []
    private var quickSwitchStartIndex = 0
    private var quickSwitchLastStep = 0
    /// The fractional highlight position, kept for
    /// the release's flick projection.
    private var quickSwitchPosition: Double = 0
    private var quickSwitchPastStart = false
    private var quickSwitchPastEnd = false
    /// Latched the first time a pull reaches fully
    /// summoned: after that the session stays
    /// committed — a small drift back toward the edge
    /// neither shrinks the ribbon nor voids the
    /// release. Only pushing the finger all the way
    /// back to the edge arms the cancel: the ribbon
    /// fades out with the finger, and the release
    /// confirms it — pulling back in first calls
    /// it off.
    private var quickSwitchLatched = false
    /// The crown haptics (Ann 2026-11-30): a selection
    /// tick when the highlight steps, and a soft
    /// ratchet generator for the fine teeth in between.
    private var quickSwitchSelectionFeedback: UISelectionFeedbackGenerator?
    private var quickSwitchRatchetFeedback: UIImpactFeedbackGenerator?
    private var quickSwitchLastRatchetY: CGFloat = 0

    /// The side-swipe switch, read live from the same
    /// app-group key the Settings toggle writes.
    private var sideSwipeQuickSwitchEnabled: Bool {
        LCUtils.appGroupUserDefault.bool(forKey: "LCSideSwipeQuickSwitch")
    }

    /// How far in (pt) a pull must reach to count as
    /// fully summoned: the release gate, and the travel
    /// the reveal progress is measured over.
    private var quickSwitchPullTravel: CGFloat { 32 }

    /// How far (pt) the finger slides to step one stop:
    /// the slide's gearing, shared by the step count
    /// and the release's flick projection so the two
    /// can never disagree.
    private var quickSwitchTravelPerStop: CGFloat { 45 }

    private func handleQuickSwitch(phase: LCQuickSwitchPhase, travel: CGPoint, velocity: CGPoint) {
        let onRight = hiddenHandle?.isOnRightSide ?? true
        let inward = onRight ? -travel.x : travel.x
        let progress = min(max(inward / quickSwitchPullTravel, 0), 1)
        switch phase {
        case .began:
            beginQuickSwitch()
            // The same event's travel already counts
            // (Ann 2026-11-30: no jump at the lock — the
            // ribbon picks up from the distance the
            // finger has already covered).
            updateQuickSwitch(travel: travel, progress: progress, inward: inward)
        case .changed:
            updateQuickSwitch(travel: travel, progress: progress, inward: inward)
        case .ended:
            guard quickSwitchView != nil else { return }
            // Released with the finger pushed back to
            // the edge: the cancel it was previewing is
            // confirmed — the ribbon settles back and
            // nothing switches.
            if quickSwitchLatched && inward < 6 {
                settleQuickSwitch(inwardVelocity: onRight ? -velocity.x : velocity.x)
                return
            }
            // Released before the pull ever latched: the
            // pull never committed — the ribbon settles
            // back with the finger's own speed and
            // nothing switches. A latched pull commits
            // even if the finger drifted back out.
            guard progress >= 1 || quickSwitchLatched else {
                settleQuickSwitch(inwardVelocity: onRight ? -velocity.x : velocity.x)
                return
            }
            // Flick projection: a fast release commits
            // the stop the slide was heading to, not
            // just the one under the highlight at
            // lift-off. The finger's remaining momentum
            // is converted at the slide's own gearing
            // over 0.18s and capped at two stops, so a
            // wild flick cannot skip the list; below the
            // speed threshold the release is deliberate
            // and the nearest stop rules.
            if abs(velocity.y) > 250 {
                let momentum = -velocity.y / quickSwitchTravelPerStop * 0.18
                let projected = quickSwitchPosition + min(max(momentum, -2), 2)
                quickSwitchLastStep = min(max(Int(projected.rounded()), 0),
                                           quickSwitchStops.count - 1)
            }
            let stop = quickSwitchStops[quickSwitchLastStep]
            // The switched-to window grows out of the
            // glass block, like dock switches grow out of
            // their icon.
            let from = quickSwitchView?.highlightRect
            dismissQuickSwitch()
            if let uuid = stop.uuid {
                // Releasing on the app already in front
                // is a no-op by design.
                if uuid != frontAppUUID {
                    _ = bringMultitaskViewToFront(uuid: uuid, from: from)
                }
            } else if frontAppUUID != nil {
                // The Home stop, released while an app is
                // in front: same as the dock's home tile.
                minimizeAllWindows()
            }
        case .cancelled:
            settleQuickSwitch(inwardVelocity: 0)
        }
    }

    private func updateQuickSwitch(travel: CGPoint, progress: CGFloat, inward: CGFloat) {
        guard let strip = quickSwitchView else { return }
        // The latch lives here: the first event that
        // arrives fully pulled in commits the session
        // for the rest of the drag.
        if progress >= 1 { quickSwitchLatched = true }
        // Before the latch the reveal follows the
        // finger exactly, so a short pull shows a short
        // ribbon; once latched the ribbon stays fully
        // out — a drift back toward the edge only
        // moves the highlight, it never retracts the
        // selector. Pushed all the way back to the
        // edge, the cancel previews instead: the ribbon
        // retracts and fades with the finger over the
        // last 6pt to the edge, and only the release
        // confirms it — pulling back in brings it
        // straight back. No stage shade any more: the
        // fan is fully transparent over the content.
        let cancelArmed = quickSwitchLatched && inward < 6
        let reveal: CGFloat
        if cancelArmed {
            reveal = min(max(inward / 6, 0), 1)
        } else if quickSwitchLatched {
            reveal = 1
        } else {
            reveal = progress
        }
        strip.setReveal(reveal)
        // One stop per 45pt of finger travel, counted
        // on the TOTAL drag: the finger may wander well
        // off the ribbon and the steps keep counting.
        // That is a touch less than the ribbon's own
        // pitch, so the fan keeps up with the finger
        // instead of lagging a step behind it.
        let raw = Double(quickSwitchStartIndex) - Double(travel.y) / Double(quickSwitchTravelPerStop)
        let clamped = min(max(raw, 0), Double(quickSwitchStops.count - 1))
        quickSwitchPosition = clamped
        strip.layoutItems(position: clamped)
        let step = Int(clamped.rounded())
        // Haptics start once the pull is fully in — or
        // latched, so a slide that drifted back keeps
        // its teeth; they hush while the cancel is
        // armed and the ribbon is fading out (Ann
        // 2026-11-30: summoning must not vibrate — a
        // diagonal pull's vertical drift was ticking
        // teeth, steps and end-stops before the ribbon
        // was even out). The step is still tracked
        // silently: it is the release's commit target,
        // haptic or not. And everything is turned way
        // down, crown-grade — the Watch's detents are
        // barely-there ticks, and the old ones were,
        // her word, too loud.
        if (progress >= 1 || quickSwitchLatched) && !cancelArmed {
            // The crown's teeth: a faint soft click
            // every ~12pt of slide, like the ratchet
            // under a Digital Crown — the slide itself
            // is textured, not just its landings.
            if abs(travel.y - quickSwitchLastRatchetY) >= 12 {
                quickSwitchLastRatchetY = travel.y
                quickSwitchRatchetFeedback?.impactOccurred(intensity: 0.15)
            }
            if step != quickSwitchLastStep {
                quickSwitchSelectionFeedback?.selectionChanged()
            }
            // Pushing against either end ticks a
            // little firmer, once per arrival.
            if raw < 0 {
                if !quickSwitchPastStart {
                    quickSwitchPastStart = true
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: 0.55)
                }
            } else { quickSwitchPastStart = false }
            if raw > Double(quickSwitchStops.count - 1) {
                if !quickSwitchPastEnd {
                    quickSwitchPastEnd = true
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: 0.55)
                }
            } else { quickSwitchPastEnd = false }
        } else {
            // Keep the ratchet's baseline on the finger
            // so the first tooth after the pull
            // completes is a full 12pt away, not a
            // burst.
            quickSwitchLastRatchetY = travel.y
        }
        quickSwitchLastStep = step
    }

    private func beginQuickSwitch() {
        guard quickSwitchView == nil,
              let handle = hiddenHandle,
              let parent = handle.superview,
              !apps.isEmpty else { return }
        // The ribbon's order IS the expanded dock's
        // order (the apps array only ever appends and
        // removes; switching never reorders it), with
        // Home appended as the last stop.
        let stops: [(uuid: String?, name: String)] = apps.map { ($0.appUUID, $0.appName) }
            + [(nil, "lc.multitask.quickSwitchHome".loc)]
        quickSwitchStops = stops
        // The starting stop: the app in front; from
        // Home, the one most recently in front (the
        // tracked previous app); else the first stop.
        let start = frontAppUUID.flatMap { uuid in apps.firstIndex { $0.appUUID == uuid } }
            ?? previousAppUUID.flatMap { uuid in apps.firstIndex { $0.appUUID == uuid } }
            ?? 0
        quickSwitchStartIndex = start
        quickSwitchPosition = Double(start)
        quickSwitchLastStep = start
        quickSwitchPastStart = false
        quickSwitchPastEnd = false
        quickSwitchLatched = false

        let strip = LCDockQuickSwitchView(frame: parent.bounds)
        strip.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        strip.iconSize = adaptiveIconSize
        strip.isOnRightSide = handle.isOnRightSide
        // The fan hangs off the pill itself: its pivot
        // IS the handle's centre, so the opened fan
        // reads as the pill blooming, not a separate
        // strip parked next to it. The centre stop sits
        // one radius straight in from the pill, plus
        // its own outward push — and the radius is
        // three quarters of the pill-to-middle
        // distance, so the fan sits a quarter closer
        // to the edge, far past the thumb resting on
        // the edge.
        // The pivot's Y is clamped so the fan's visible
        // stops always fit on screen even when the
        // handle is parked near a corner.
        let fanRadius = LCDockQuickSwitchView.fanRadius(pivotX: handle.center.x, width: parent.bounds.width)
        let fanHalfSpan = fanRadius * sin(LCDockQuickSwitchView.fanMaxAngle)
            + adaptiveIconSize * LCDockQuickSwitchView.selectedScale / 2
        strip.pivot = CGPoint(
            x: handle.center.x,
            y: min(max(handle.center.y, parent.safeAreaInsets.top + fanHalfSpan),
                   parent.bounds.height - parent.safeAreaInsets.bottom - fanHalfSpan))
        strip.items = stops.map { LCDockQuickSwitchView.Item(name: $0.name, icon: nil) }
        // Icons: the dock's cache first (a running app
        // has almost always rendered in the dock
        // already); misses load the way the dock loads
        // them and land when they land.
        let darkIcon = LCUtils.appGroupUserDefault.bool(forKey: "darkModeIcon")
        for (index, app) in apps.enumerated() {
            let cacheKey = "\(app.appName)_\(app.appUUID)"
            if let icon = IconCacheManager.shared.getIcon(for: cacheKey) {
                strip.setIcon(icon, at: index)
            } else if let info = app.appInfo {
                DispatchQueue.global(qos: .userInitiated).async {
                    let icon = info.iconIsDarkIcon(darkIcon)
                    if let icon { IconCacheManager.shared.setIcon(icon, for: cacheKey) }
                    DispatchQueue.main.async { [weak strip] in
                        strip?.setIcon(icon, at: index)
                    }
                }
            }
        }
        strip.setIcon(Self.quickSwitchHomeIcon(size: adaptiveIconSize), at: stops.count - 1)
        parent.addSubview(strip)
        parent.bringSubviewToFront(handle)
        quickSwitchView = strip
        strip.layoutItems(position: Double(start))
        // No summon animation: the pull that follows
        // drives the reveal from its own travel, in the
        // same event that created the session.
        strip.setReveal(0)
        let selection = UISelectionFeedbackGenerator()
        selection.prepare()
        quickSwitchSelectionFeedback = selection
        let ratchet = UIImpactFeedbackGenerator(style: .soft)
        ratchet.prepare()
        quickSwitchRatchetFeedback = ratchet
        quickSwitchLastRatchetY = 0
    }

    private func dismissQuickSwitch() {
        guard let strip = quickSwitchView else { return }
        quickSwitchView = nil
        quickSwitchStops = []
        quickSwitchSelectionFeedback = nil
        quickSwitchRatchetFeedback = nil
        quickSwitchLatched = false
        UIView.animate(withDuration: 0.18, animations: {
            strip.setReveal(0)
        }, completion: { _ in
            strip.removeFromSuperview()
        })
    }

    /// The uncommitted end of a pull (released short, or
    /// the drag converted to a move): the ribbon springs
    /// back into the edge carrying the finger's own
    /// speed, so the retreat continues the motion
    /// instead of restarting from a standstill (Ann
    /// 2026-11-30: the joins must be smooth).
    private func settleQuickSwitch(inwardVelocity: CGFloat) {
        guard let strip = quickSwitchView else { return }
        quickSwitchView = nil
        quickSwitchStops = []
        quickSwitchSelectionFeedback = nil
        quickSwitchRatchetFeedback = nil
        quickSwitchLatched = false
        let progress = strip.revealProgress
        guard progress > 0.01 else {
            strip.removeFromSuperview()
            return
        }
        // Spring velocity in the animator's units (full
        // distance per second): the finger's progress
        // speed, signed toward closing, over the
        // distance left to close.
        let closingSpeed = -inwardVelocity / quickSwitchPullTravel
        let springVelocity = min(max(closingSpeed / progress, -3), 3)
        UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.85,
                       initialSpringVelocity: springVelocity,
                       options: [.beginFromCurrentState, .allowUserInteraction], animations: {
            strip.setReveal(0)
        }, completion: { _ in
            strip.removeFromSuperview()
        })
    }

    /// The Home stop's tile, drawn like the dock's home
    /// button (same corner ratio, a house glyph on a
    /// faint primary fill) so the ribbon and the dock
    /// read as one family.
    private static func quickSwitchHomeIcon(size: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = UIScreen.main.scale
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format)
        return renderer.image { _ in
            let rect = CGRect(x: 0, y: 0, width: size, height: size)
            let tile = UIBezierPath(roundedRect: rect, cornerRadius: size * 0.2667)
            UIColor.label.withAlphaComponent(0.08).setFill()
            tile.fill()
            let config = UIImage.SymbolConfiguration(pointSize: size * 0.5, weight: .semibold)
            if let glyph = UIImage(systemName: "house.fill", withConfiguration: config)?
                .withTintColor(.label, renderingMode: .alwaysOriginal) {
                glyph.draw(in: CGRect(
                    x: (size - glyph.size.width) / 2,
                    y: (size - glyph.size.height) / 2,
                    width: glyph.size.width,
                    height: glyph.size.height))
            }
        }
    }

    private func syncHiddenHandle(dockFrame: CGRect, isOnRightSide: Bool) {
        // The last condition is the takeover guard: while an
        // external multitask UI （微珠） has the dock surface
        // hidden, no frame pass may resurrect the handle.
        guard isDockHidden, isVisible, let parent = hostingController?.view.superview,
              hostingController?.view.isHidden == false else {
            // Recall (or dismissal): the handle fades out as the
            // dock springs back in, instead of popping out of
            // existence mid-handoff.
            removeHiddenHandle()
            return
        }
        let handle: LCHiddenDockHandleView
        if let existing = hiddenHandle {
            handle = existing
        } else {
            handle = LCHiddenDockHandleView()
            handle.onExpand = { [weak self] in self?.expandDockFromHidden() }
            handle.onQuickSwitch = { [weak self] phase, travel, velocity in
                self?.handleQuickSwitch(phase: phase, travel: travel, velocity: velocity)
            }
            handle.onMoveEnd = { [weak self] centerY, isOnRightSide in self?.moveHiddenDock(centerY: centerY, isOnRightSide: isOnRightSide) }
            hiddenHandle = handle
        }
        if handle.superview !== parent {
            parent.addSubview(handle)
            handle.fadeIn()
        }
        handle.isOnRightSide = isOnRightSide
        handle.useLiquidGlass = SharedModel.isLiquidGlassEnabled
        handle.sideSwipeEnabled = sideSwipeQuickSwitchEnabled
        handle.dragVerticalMargin = Constants.dockVerticalMargin
        // The handle is the collapsed dock (Ann 2026-11-25):
        // the collapsed height, only the width is squeezed —
        // and it follows the dock's size when that is resized.
        let handleHeight = collapsedDockHeight(for: dockWidth)
        let handleWidth = LCHiddenDockHandleView.handleWidth(forDockWidth: dockWidth)
        handle.pillWidth = handleWidth
        // The frame is the body plus the flare space at
        // both ends; the body stays centered on the dock's
        // mid-height. The clamp is on the BODY, so the
        // handle lands exactly on the dock's mid-height.
        let flare = LCHiddenDockHandleView.flareLength(forPillWidth: handleWidth)
        let frameHeight = handleHeight + 2 * flare
        let screenBounds = keyWindow?.bounds ?? dockFrame
        let minY = safeAreaInsets.top + Constants.dockVerticalMargin - flare
        let maxY = screenBounds.height - safeAreaInsets.bottom - Constants.dockVerticalMargin - frameHeight + flare
        let y = min(max(dockFrame.midY - frameHeight / 2, minY), maxY)
        let x = isOnRightSide ? screenBounds.width - handleWidth : 0
        handle.frame = CGRect(x: x, y: y, width: handleWidth, height: frameHeight)
        handle.setNeedsLayout()
    }

    /// Plant the hidden dock where a move drag landed:
    /// only a landed snap reports, so the dock never
    /// shifts under a drag that is still flying.
    private func moveHiddenDock(centerY: CGFloat, isOnRightSide: Bool) {
        guard isDockHidden, let hostingController else { return }
        let frame = hostingController.view.frame
        let screenWidth = keyWindow?.bounds.width ?? frame.width
        let plantedX = calculateTargetX(isDockHidden: true, isOnRightSide: isOnRightSide, dockWidth: frame.width, screenWidth: screenWidth)
        hostingController.view.frame = CGRect(x: plantedX, y: centerY - frame.height / 2,
                                              width: frame.width, height: frame.height)
        updateDockFrame()
    }

    /// Keep the tap-outside scrim in step with the dock: present on
    /// every visible guest window only while the dock is visible,
    /// expanded and not hidden to the side.
    private func syncTapOutsideScrim() {
        let shouldShow = isVisible && !isCollapsed && !isDockHidden
        for app in apps {
            guard let view = app.view,
                  let vc = view._viewDelegate() as? DecoratedAppSceneViewController else { continue }
            // Turning scrims OFF must reach every window, visible
            // or not: a window minimized while its scrim was on
            // used to be skipped by the visibility check, kept the
            // scrim, and brought it back when reopened — the first
            // tap on it then toggled the dock (the orb "expanded
            // by itself") instead of reaching the app (Ann
            // 2026-11-24, reproduced on device: two apps open,
            // back to LC home, reopen one). Turning them ON still
            // only concerns visible windows; a window that appears
            // later re-syncs as it comes to the front (see
            // bringMultitaskViewToFront).
            if !shouldShow {
                vc.setTapOutsideScrimVisible(false)
            } else if !view.isHidden, view.alpha >= 0.1 {
                vc.setTapOutsideScrimVisible(true)
            }
        }
        // The per-window scrims only cover the window areas; the
        // rest of the screen (LC's home interface around and
        // between windows) gets a matching backdrop inside the
        // hosting view, below every window, so the dim is uniform
        // and a tap on a blank area collapses the dock too
        // (Ann 2026-11-22).
        if shouldShow {
            if let backdrop = tapOutsideBackdrop {
                // Re-shown while a fade-out was still running:
                // just fade back in.
                UIView.animate(withDuration: 0.3) { backdrop.alpha = 1 }
            } else {
                let backdrop = UIView(frame: windowHostingView.bounds)
                backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                // Same 0.10 black as the per-window scrims — and
                // the tint is load-bearing: clear views do not
                // claim touches in this window stack.
                backdrop.backgroundColor = UIColor(white: 0, alpha: 0.10)
                backdrop.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapOutsideBackdropTapped)))
                // Fade in with the dock's expansion instead of
                // snapping on: an instant full-screen dim reads
                // as a black flash (Ann 2026-11-22).
                backdrop.alpha = 0
                windowHostingView.insertSubview(backdrop, at: 0)
                tapOutsideBackdrop = backdrop
                UIView.animate(withDuration: 0.3) { backdrop.alpha = 1 }
            }
        } else if let backdrop = tapOutsideBackdrop {
            tapOutsideBackdrop = nil
            UIView.animate(withDuration: 0.25, animations: {
                backdrop.alpha = 0
            }, completion: { _ in
                backdrop.removeFromSuperview()
            })
        }
    }

    @objc private func tapOutsideBackdropTapped() {
        toggleDockCollapse()
    }

    // MARK: - Frame Calculation Helpers

    private func calculateTargetDockHeight(forWidth width: CGFloat) -> CGFloat {
        if isCollapsed {
            // No height floor here: one would break the perfect
            // circle at narrow widths (see collapsedDockHeight).
            return collapsedDockHeight(for: width)
        } else {
            let currentIconSize = calculateIconSize(for: width)
            return expandedDockHeight(for: width, iconSize: currentIconSize)
        }
    }

    func calculateTargetX(isDockHidden: Bool, isOnRightSide: Bool, dockWidth: CGFloat, screenWidth: CGFloat) -> CGFloat {

        let safeInsets = self.safeAreaInsets
        var ans : CGFloat
        if isOnRightSide {
            ans = screenWidth - dockWidth
            if self.hostingController?.view.window?.windowScene?.interfaceOrientation == UIInterfaceOrientation.landscapeLeft {
                ans -= safeInsets.right
            }

            if isDockHidden {
                // Fully out (Ann 2026-11-25): a hidden dock no
                // longer leaves a sliver of itself behind — the
                // handle (see LCHiddenDockHandleView) is what
                // stays on the edge instead.
                ans += dockWidth + 2
            }
        } else {
            ans = 0
            if self.hostingController?.view.window?.windowScene?.interfaceOrientation == UIInterfaceOrientation.landscapeRight {
                ans += safeInsets.left
            }
            if isDockHidden {
                ans -= dockWidth + 2
            }
        }

        return ans;

    }

    private func calculateTargetY(for currentFrame: CGRect, dockHeight: CGFloat, screenHeight: CGFloat) -> CGFloat {
        let safeAreaMinY = self.safeAreaInsets.top + Constants.dockVerticalMargin
        let safeAreaMaxY = screenHeight - self.safeAreaInsets.bottom - dockHeight - Constants.dockVerticalMargin
        
        if currentFrame.height > 0 {
            let desiredY = currentFrame.midY - dockHeight / 2
            return max(safeAreaMinY, min(safeAreaMaxY, desiredY))
        } else {
            let safeAreaCenterY = safeAreaMinY + (safeAreaMaxY - safeAreaMinY) / 2
            return max(safeAreaMinY, min(safeAreaMaxY, safeAreaCenterY - dockHeight / 2))
        }
    }

    private func applyNewFrame(_ newFrame: CGRect, for hostingController: UIHostingController<AnyView>, animated: Bool) {
        if animated {
            if hostingController.view.frame.size != newFrame.size {
                // A size change is the collapse/expand morph (or
                // an icon arriving/leaving): run the frame on
                // the morph spring — UIKit's duration + damping
                // ratio is the same physical spring SwiftUI's
                // response + dampingFraction describes — so the
                // glass and the content it carries stay in step
                // (Ann 2026-11-24).
                UIView.animate(
                    withDuration: Constants.morphSpringResponse,
                    delay: 0,
                    usingSpringWithDamping: CGFloat(Constants.morphSpringDamping),
                    initialSpringVelocity: 0,
                    options: [.beginFromCurrentState, .curveEaseOut]
                ) {
                    hostingController.view.frame = newFrame
                }
            } else {
                UIView.animate(
                    withDuration: Constants.standardAnimationDuration,
                    delay: 0,
                    usingSpringWithDamping: Constants.standardSpringDamping,
                    initialSpringVelocity: Constants.standardSpringVelocity,
                    options: .curveEaseOut
                ) {
                    hostingController.view.frame = newFrame
                }
            }
        } else {
            hostingController.view.frame = newFrame
        }
    }
    
    @objc public func addRunningApp(_ appName: String, appUUID: String, view: UIView?) {
        let appInfo = AppInfoProvider.shared.findAppInfo(appName: appName, dataUUID: appUUID)
        addRunningAppWithInfo(appInfo, appUUID: appUUID, view: view)
    }
    
    @objc public func removeRunningApp(_ appUUID: String) {
        guard isDockEnabled() else { return }
        
        DispatchQueue.main.async {
            self.apps.removeAll { $0.appUUID == appUUID }
            
            if self.apps.isEmpty {
                self.hideDock()
            } else if self.isVisible {
                self.updateDockFrame()
            }
            self.updateStatusBarFix()
        }
    }
    
    @objc public func showDock() {
        guard isDockEnabled() else { return }
        guard !isVisible, let hostingController = hostingController else { return }
        
        guard let keyWindow = self.keyWindow else { return }
        
        DispatchQueue.main.async {
            self.isVisible = true
            // A fresh multitask session always starts collapsed,
            // even if the previous session ended expanded — and
            // collapsed means the handle now (the orb is gone):
            // the dock starts parked off-screen and the handle
            // fades in at the edge.
            self.isCollapsed = true
            self.isDockHidden = true

            let screenBounds = keyWindow.bounds
            let currentDockWidth = self.dockWidth
            let initialHeight = Constants.initialDockShowHeight
            
            // If not already in view hierarchy, add it
            if hostingController.view.superview == nil {
                keyWindow.addSubview(hostingController.view)
                hostingController.view.frame = CGRect(
                    x: screenBounds.width - currentDockWidth,
                    y: (screenBounds.height - initialHeight) / 2,
                    width: currentDockWidth,
                    height: initialHeight
                )
            }
            
            self.updateDockFrame(animated: false)

            // No entrance animation on the hosting view: it is
            // parked off-screen, and the handle's own fadeIn is
            // the entrance.
            hostingController.view.alpha = 1
            hostingController.view.transform = .identity
        }
    }
    
    @objc public func hideDock() {
        guard isVisible, let hostingController = hostingController else { return }

        DispatchQueue.main.async {
            // Fade out in place (Ann 2026-11-23): the old exit also
            // shrank to 0.8 and slid the dock off-screen mid-fade —
            // motion nobody could see, plus a frame jump to undo on
            // the next show. At alpha 0 the view takes no touches,
            // and showDock re-frames before fading back in anyway.
            UIView.animate(
                withDuration: Constants.hideAnimationDuration,
                delay: 0,
                options: .curveEaseIn
            ) {
                hostingController.view.alpha = 0
                hostingController.view.transform = CGAffineTransform(scaleX: Constants.showHideScale, y: Constants.showHideScale)
            } completion: { _ in
                self.isVisible = false
                // The next session starts collapsed again (see showDock).
                self.isCollapsed = true
                self.isDockHidden = false
                hostingController.view.transform = .identity
                self.syncTapOutsideScrim()
                // A dismissed dock leaves no handle behind either.
                self.hiddenHandle?.removeFromSuperview()
                self.hiddenHandle = nil
            }
        }
    }

    /// Where the handle sits inside the dock's own frame, in
    /// frame-local points: the morph's convergence point (Ann
    /// 2026-11-26). The icons used to gather at the pill's
    /// center — the deleted orb's seat; they gather at the
    /// handle now: horizontally the handle's center (half a
    /// handle's width in from the dock's edge), vertically the
    /// collapsed frame's center, which is where the handle is
    /// centered.
    func convergencePoint(in size: CGSize) -> CGPoint {
        guard let view = hostingController?.view else {
            return CGPoint(x: size.width / 2, y: size.height / 2)
        }
        let frame = view.frame
        let collapsedHeight = collapsedDockHeight(for: dockWidth)
        let screenHeight = keyWindow?.bounds.height ?? frame.maxY
        let collapsedMidY = calculateTargetY(for: frame, dockHeight: collapsedHeight, screenHeight: screenHeight)
            + collapsedHeight / 2
        let handleHalf = LCHiddenDockHandleView.handleWidth(forDockWidth: dockWidth) / 2
        let x = dockIsOnRightSide(view) ? size.width - handleHalf : handleHalf
        return CGPoint(x: x, y: collapsedMidY - frame.minY)
    }

    private func dockIsOnRightSide(_ view: UIView) -> Bool {
        let screenWidth = view.superview?.bounds.width ?? view.frame.maxX * 2
        return view.frame.midX > screenWidth / 2
    }

    // Toggle dock hide/show state (hide-to-side). 微珠's multitask
    // takeover probes these @objc methods by name and hooks them;
    // their signatures must stay exactly as they are.
    @objc public func toggleDockVisibility() {
        DispatchQueue.main.async {
            if self.isCollapsed {
                if self.isDockHidden {
                    self.expandDockFromHidden()
                } else {
                    self.isCollapsed = false
                    self.updateDockFrame()
                }
            } else {
                self.hideDockToSide()
            }
        }
    }

    /// Probed compat entry: "show the dock from hidden" used
    /// to restore the orb; with the orb gone it grows the
    /// dock out of the handle instead — the same motion as
    /// tapping the handle.
    @objc public func showDockFromHidden() {
        expandDockFromHidden()
    }

    /// Tapping the handle expands the dock directly (Ann
    /// 2026-11-25): the handle is the dock's collapsed form.
    /// The motion is the collapse run backwards (Ann
    /// 2026-11-26: sync the expand to the collapse's
    /// animation): no transform squash — the frame morphs
    /// from the hidden collapsed frame up to the expanded
    /// frame on the morph spring while the content morph
    /// runs in reverse and the icons emerge from the
    /// handle's spot. One spring, both directions.
    @objc public func expandDockFromHidden() {
        DispatchQueue.main.async {
            guard self.isDockHidden, self.isVisible,
                  self.hostingController?.view != nil else { return }
            self.isDockHidden = false
            self.isCollapsed = false
            self.updateDockFrame()
        }
    }

    @objc public func hideDockToSide() {
        DispatchQueue.main.async {
            // Collapsing IS hiding (Ann 2026-11-25, later):
            // the handle is the dock's only collapsed form.
            // The motion is the previous build's collapse,
            // restored at Ann's word (2026-11-26: that one was
            // perfect): NO transform squash — the frame morphs
            // to the hidden collapsed frame on the morph
            // spring while the content morph converges the
            // icons onto the handle's spot, and the handle
            // fades in where the dock lands. The two-axis
            // squash the single-form build tried stacked a
            // second, rubbery deformation on top of the morph
            // and squashed toward the frame's center instead
            // of the handle; it is gone.
            self.isCollapsed = true
            self.isDockHidden = true
            self.updateDockFrame()
        }
    }

    @objc public func animateFrame(to finalFrame: CGRect) {
        guard let hostingController = self.hostingController else { return }
        
        UIView.animate(
            withDuration: Constants.standardAnimationDuration,
            delay: 0,
            usingSpringWithDamping: Constants.standardSpringDamping,
            initialSpringVelocity: Constants.standardSpringVelocity,
            options: .curveEaseOut
        ) {
            hostingController.view.frame = finalFrame
        }
    }

    @objc public func updateFrameAfterAnimation(finalOffset: CGSize) {
        guard let hostingController = self.hostingController else { return }
        
        let newFrame = hostingController.view.frame.offsetBy(dx: finalOffset.width, dy: finalOffset.height)
        
        hostingController.view.frame = newFrame
    }

    // Check if gesture is for cross-screen movement (left to right or vice versa)
    func isPositionChangeGesture(for originalFrame: CGRect, translation: CGSize) -> Bool {
        let horizontalDistance = abs(translation.width)
        let verticalDistance = abs(translation.height)

        guard !self.isDockHidden, horizontalDistance > verticalDistance else {
            return false
        }
        
        let screenWidth = keyWindow!.bounds.width
        let isOnRightSide = originalFrame.origin.x > screenWidth / 2
        
        let isMovingToOtherSide = (isOnRightSide && translation.width < 0) || (!isOnRightSide && translation.width > 0)
        guard isMovingToOtherSide else { return false }
        
        let draggedX = originalFrame.origin.x + translation.width
        let screenCenter = screenWidth / 2
        
        if isOnRightSide {
            return draggedX < screenCenter
        } else {
            return (draggedX + originalFrame.width) > screenCenter
        }
    }
    
    // Find and bring corresponding multitask view to front. When the
    // caller knows which icon was tapped (dock icon, grid cell, banner),
    // it passes that icon's frame in window coordinates and the window
    // grows out of it, iOS-style (Ann 2026-11-23).
    func bringMultitaskViewToFront(uuid: String, from sourceRect: CGRect? = nil) -> Bool {
        guard let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene else {
            return false
        }

        for window in windowScene.windows {
            if let targetView = findMultitaskView(in: window, withUUID: uuid) {
                passURLSchemeToView(targetView)
                animateViewAppearance(targetView, from: sourceRect, in: window)
                // Every reopen path funnels through here (home
                // grid, banner, dock icon, previous-app jump):
                // re-derive the window's scrim from the dock's
                // current state at the moment it appears, so a
                // scrim left over from an earlier expanded phase
                // can never ride back in with it (Ann 2026-11-24).
                syncTapOutsideScrim()
                updateStatusBarFix()
                return true
            }
        }
        
        return false
    }

    private func passURLSchemeToView(_ view: UIView) {
        if let launchUrl = UserDefaults.standard.string(forKey: "launchAppUrlScheme") {
            UserDefaults.standard.removeObject(forKey: "launchAppUrlScheme")
            if let decoratedVC = view._viewDelegate() as? DecoratedAppSceneViewController {
                decoratedVC.appSceneVC.openURLScheme(launchUrl)
            }
        }
    }

    private func animateViewAppearance(_ view: UIView, from sourceRect: CGRect?, in window: UIWindow) {
        let isHidden = view.isHidden || view.alpha < 0.1
        let decoratedVC = view._viewDelegate() as? DecoratedAppSceneViewController
        let isMaximized = decoratedVC?.isMaximized ?? false
        
        // when a fullscreen multitask app is brought to front, optionally hide other windows
        if UserDefaults.lcShared().bool(forKey: "LCMaxOneAppOnStage") && isMaximized {
            MultitaskDockManager.shared.minimizeAllWindows(except: decoratedVC)
        }
        
        if isHidden {
            view.layer.removeAllAnimations()
            view.isHidden = true
            view.transform = .identity
            let origFrame = view.frame
            let origCornerRadius = view.layer.cornerRadius
            let pipManager = PiPManager.shared!
            // iOS 式入场（Ann 2026-11-23 定）：窗口从一个方框里长
            // 出来——起点的位置和大小与方框一致、圆角先取图标圆
            // 角，弹簧放大到最终帧的同时把圆角收回窗口自己的。
            // 方框的来源按顺序：调用方带的被点图标；没带时退到悬
            // 浮坞的位置（URL 启动、模型层等没有图标可点的路径
            // ——正在运行的多任务 App 必然在坞里，从坞长出来位置
            // 上说得通，也免了原版压方块的别扭缩放）；坞不在场时
            // 才沿用原来的方块入场。
            let dockRect = dockHomeRect()
            let effectiveRect = sourceRect ?? (dockRect == .zero ? nil : dockRect)
            var zoomsFromRect = false
            if let decoratedVC = view._viewDelegate(), pipManager.isPiP(withDecoratedVC: decoratedVC) {
                pipManager.stopPiP()
            } else if let effectiveRect, let superview = view.superview {
                zoomsFromRect = true
                let startRect = superview.convert(effectiveRect, from: window)
                view.frame = startRect
                view.layer.cornerRadius = startRect.height * 0.22
                view.alpha = 1.0
                view.isHidden = false
            } else {
                view.transform = CGAffineTransform(scaleX: 0.1, y: 0.1)
                view.isHidden = false
                let smaller = min(view.frame.size.width, view.frame.size.height)
                view.frame.size = CGSize(width: smaller, height: smaller)
            }
            
            self.bringViewToFront(view, in: window)
            UIView.animate(
                withDuration: zoomsFromRect ? 0.45 : Constants.standardAnimationDuration,
                delay: 0,
                usingSpringWithDamping: zoomsFromRect ? 0.85 : 1.0,
                initialSpringVelocity: 0,
                options: .curveEaseInOut,
                animations: {
                    view.alpha = 1.0
                    view.transform = .identity
                    view.frame = origFrame
                    view.layer.cornerRadius = origCornerRadius
                }
            )
        } else {
            // 已经在台上的窗口切到前台不做任何缩放（Ann 2026-11-23
            // 定）：原来有个 1.02 倍的放大脉冲，iOS 切换 App 时没
            // 有这种缩放，看着别扭。直接置前，和系统一致。
            bringViewToFront(view, in: window)
        }
    }

    private func bringViewToFront(_ view: UIView, in window: UIWindow) {
        if let superview = view.superview {
            superview.bringSubviewToFront(view)
        }
        if let windowSuperview = window.superview {
            windowSuperview.bringSubviewToFront(window)
        }
    }
    
    // Recursively find multitask view
    private func findMultitaskView(in view: UIView, withUUID uuid: String) -> UIView? {
        apps.first { $0.appUUID == uuid }?.view
    }
    
    // Get view's dataUUID property through reflection
    private func getDataUUID(from view: UIView) -> String? {
        let mirror = Mirror(reflecting: view)
        
        if let child = (mirror.children.first { $0.label == "dataUUID" })?.value as? String {
            return child
        }
        
        if view.responds(to: NSSelectorFromString("dataUUID")) {
            return view.value(forKey: "dataUUID") as? String
        }
        
        return nil
    }
    
    @objc public func addRunningAppWithInfo(_ appInfo: LCAppInfo?, appUUID: String, view: UIView?) {
        guard isDockEnabled() else { return }
        
        if apps.contains(where: { $0.appUUID == appUUID }) {
            return
        }
        
        let appName = appInfo?.displayName() ?? "Unknown App"
        let appModel = DockAppModel(appName: appName, appUUID: appUUID, appInfo: appInfo, view: view)
        
        DispatchQueue.main.async {
            self.apps.append(appModel)

            // Warm the quick switcher's icon cache
            // while the app is starting anyway: a
            // summon that finds every icon already
            // cached never flashes a blank stop (Ann
            // 2026-11-30). Same key and recipe the
            // summon itself uses.
            let cacheKey = "\(appName)_\(appUUID)"
            if IconCacheManager.shared.getIcon(for: cacheKey) == nil, let appInfo {
                let darkIcon = LCUtils.appGroupUserDefault.bool(forKey: "darkModeIcon")
                DispatchQueue.global(qos: .userInitiated).async {
                    if let icon = appInfo.iconIsDarkIcon(darkIcon) {
                        IconCacheManager.shared.setIcon(icon, for: cacheKey)
                    }
                }
            }

            if self.apps.count == 1 {
                self.showDock()
            } else if self.isVisible {
                self.updateDockFrame()
            }
            self.updateStatusBarFix()
        }
    }
    
    /// The dock's home rect in window coordinates: where a
    /// minimizing window flies to (Ann 2026-11-23: the exit mirrors
    /// the iOS-style entrance and shrinks into the dock), and where
    /// a window with no icon source — a previous-app jump, a
    /// model-level launch — grows out of.
    /// Collapsed, that square IS the dock's frame. Expanded, aim
    /// at the square at the capsule's center — where the collapsed
    /// dock sits. Zero when the dock isn't up, so minimize
    /// falls back to the old shrink-in-place animation.
    @objc func dockHomeRect() -> CGRect {
        guard isVisible, let dockView = hostingController?.view, keyWindow != nil else {
            return .zero
        }
        let frame = dockView.frame
        if isCollapsed {
            return frame
        }
        let side = min(frame.width, frame.height)
        return CGRect(x: frame.midX - side / 2, y: frame.midY - side / 2, width: side, height: side)
    }
    
    @objc public func minimizeAllWindows(except: DecoratedAppSceneViewController? = nil) {
        DispatchQueue.main.async {
            self.apps.forEach { app in
                if let vc = app.view?._viewDelegate() as? DecoratedAppSceneViewController,
                   vc != except {
                    app.view?.layer.removeAllAnimations()
                    vc.minimizeWindow()
                }
            }
        }
    }
    
    @objc public func toggleDockCollapse() {
        DispatchQueue.main.async {
            if self.isCollapsed {
                // Collapsed rests on the handle: expanding
                // grows out of it. (A collapsed-but-visible
                // dock is only a mid-animation state now; a
                // call landing there simply expands in place.)
                if self.isDockHidden {
                    self.expandDockFromHidden()
                } else {
                    self.isCollapsed = false
                    self.updateDockFrame()
                }
            } else {
                self.hideDockToSide()
            }
        }
    }

    // MARK: - Front app & cycle

    /// The app currently in front: among the dock's app windows, the
    /// visible one with the highest z-order in their shared host view.
    /// Nil when every window is minimized (the user is on the LC home
    /// screen, or all apps are in the background).
    private func frontAppIndex() -> Int? {
        var best: (index: Int, zOrder: Int)?
        for (index, app) in apps.enumerated() {
            guard let view = app.view, !view.isHidden, view.alpha >= 0.1,
                  let superview = view.superview,
                  let zOrder = superview.subviews.firstIndex(of: view) else { continue }
            if best == nil || zOrder > best!.zOrder {
                best = (index, zOrder)
            }
        }
        return best?.index
    }

    /// Status bar fix (状态栏修复): while the front multitask app has
    /// the per-app fix enabled and its window is maximized, hide the
    /// host status bar so it cannot cover the app's top controls. A
    /// windowed window needs no fix: its own window bar sits above the
    /// app content, so the status bar never reaches the app's controls.
    /// The guest already lays out edge-to-edge (LC sends
    /// statusBarDisabled with zero metrics), so hiding the host bar is
    /// the only missing piece; this mirrors the compatibility switch in
    /// 微珠. Flip-only: the private override is applied solely when the
    /// desired state changes, and it is restored as soon as another app
    /// comes to front, everything minimizes to the LC home screen, or
    /// the window closes.
    @objc public func updateStatusBarFix() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { self.updateStatusBarFix() }
            return
        }
        var hide = false
        var frontUUID: String? = nil
        if let index = frontAppIndex() {
            let app = apps[index]
            frontUUID = app.appUUID
            if let info = app.appInfo, info.statusBarFix,
               let vc = app.view?._viewDelegate() as? DecoratedAppSceneViewController {
                hide = vc.isMaximized
            }
        }
        if frontAppUUID != frontUUID {
            // Whoever just left the front becomes the
            // "previous app" — including going home: the
            // app just left is where the handle's quick
            // switcher starts when nothing is in front.
            if let leaving = frontAppUUID {
                previousAppUUID = leaving
            }
            frontAppUUID = frontUUID
        }
        if hide != statusBarFixApplied,
           LCStatusBarManager.lc_setOverridingStatusBarHidden(hide) {
            statusBarFixApplied = hide
        }
    }

    /// Toggle a window between maximized and windowed, through the
    /// very same action as the window bar's maximize button. Used by
    /// the double-tap on the front app's dock icon.
    @objc public func toggleMaximized(uuid: String) {
        guard let app = apps.first(where: { $0.appUUID == uuid }),
              let vc = app.view?._viewDelegate() as? DecoratedAppSceneViewController else { return }
        vc.maximizeWindow()
    }

    /// Close every multitask app, through the same per-app path as
    /// the red X. The dock empties and hides itself through the
    /// usual running-apps notifications.
    @objc public func closeAllApps() {
        for app in apps {
            _ = MultitaskManager.terminateApp(container: app.appUUID)
        }
    }

    // MARK: - Multitask Mode Check
    private func isDockEnabled() -> Bool {
        let multitaskMode = MultitaskMode(rawValue: LCUtils.appGroupUserDefault.integer(forKey: "LCMultitaskMode")) ?? .virtualWindow
        return multitaskMode == .virtualWindow
    }
}

// MARK: - SwiftUI Dock View
@available(iOS 16.0, *)
public struct MultitaskDockSwiftView: View {
    @EnvironmentObject var dockManager: MultitaskDockManager
    @State private var dragOffset = CGSize.zero
    @State private var isMoving: Bool = false
    @State private var homeLongPressTriggered = false
    @State private var showCloseAllConfirm = false

    /// Morph progress for the collapse/expand animation: 0 is
    /// collapsed, 1 the full capsule. A single spring-animated
    /// value drives the icons' travel and the end padding, so
    /// the morph is one motion (Ann 2026-11-24).
    /// isCollapsed stays the logical state (frame size, hit
    /// testing); this is its animated shadow.
    @State private var morphProgress: CGFloat = 0

    private var morphSpring: Animation {
        .spring(response: MultitaskDockManager.Constants.morphSpringResponse, dampingFraction: MultitaskDockManager.Constants.morphSpringDamping)
    }

    /// Offset that pulls an expanded element back onto the
    /// stack's center at morphProgress 0; as the spring runs,
    /// every element rides it out to its own slot — past it,
    /// briefly, when the jelly spring overshoots. The stack
    /// itself is then shifted so that gathering center lands
    /// on the handle (see convergenceShift).
    private func morphOffset(for index: Int, total: Int) -> CGFloat {
        let center = Double(total - 1) / 2
        let slot = (Double(index) - center) * Double(dockManager.adaptiveIconSize + 8)
        return CGFloat(-slot) * (1 - morphProgress)
    }

    /// The uniform shift that moves the morph's gathering
    /// point from the frame's center to the handle's spot
    /// (Ann 2026-11-26): at progress 0 every element sits
    /// exactly on the handle; at 1 the shift is zero and
    /// every slot is exact.
    private func convergenceShift(in size: CGSize) -> CGSize {
        let point = dockManager.convergencePoint(in: size)
        let rest = 1 - morphProgress
        return CGSize(
            width: (point.x - size.width / 2) * rest,
            height: (point.y - size.height / 2) * rest
        )
    }
    
    // Calculate dynamic padding based on user settings
    private var dynamicPadding: CGFloat {
        let basePadding: CGFloat = 4
        let extraPadding = (dockManager.dockWidth - MultitaskDockManager.Constants.defaultDockWidth) * 0.2
        return max(basePadding, basePadding + extraPadding)
    }

    
    public var body: some View {
        GeometryReader { g in
            // One stack, always in the tree (Ann 2026-11-24):
            // the morph is the icons travelling from the
            // collapsed seat out to their slots on a single
            // spring (see morphProgress / morphOffset) — no
            // content swap, no per-element transitions, no
            // stagger delays left.
            ZStack {
                VStack(spacing: 8) {
                    ForEach(Array(dockManager.apps.enumerated()), id: \.element.id) { pair in
                        AppIconView(app: pair.element)
                            .offset(y: morphOffset(for: pair.offset, total: dockManager.apps.count + 1))
                    }

                    // Home button (Ann 2026-11-23, replacing
                    // the cycle button — with every icon
                    // visible, blind flipping was dead weight):
                    // tap goes home (minimize every window and
                    // collapse the dock); long-press asks to
                    // close every app instead (with a
                    // confirmation, like Weizhu's close-all).
                    HomeButtonView()
                        .onTapGesture {
                            // A long-press already fired; the
                            // release must not also go home.
                            if homeLongPressTriggered {
                                homeLongPressTriggered = false
                                return
                            }
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            dockManager.minimizeAllWindows()
                            if !dockManager.isCollapsed {
                                dockManager.toggleDockCollapse()
                            }
                        }
                        .simultaneousGesture(
                            LongPressGesture(minimumDuration: 0.5)
                                .onEnded { _ in
                                    homeLongPressTriggered = true
                                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                    showCloseAllConfirm = true
                                }
                        )
                        .offset(y: morphOffset(for: dockManager.apps.count, total: dockManager.apps.count + 1))
                }
                // The stack must not size the dock while it is
                // collapsed: the glass hugs the container, so a
                // full-height stack in the tree stretched the
                // collapsed dock into a pill (Ann 2026-11-24,
                // first jelly build). Its layout height rides
                // the morph — zero while collapsed, full at the
                // capsule — while the icons themselves overflow
                // the small layout frame on their offsets and
                // are revealed by the capsule clip as it grows.
                .frame(height: (CGFloat(dockManager.apps.count + 1) * dockManager.adaptiveIconSize + CGFloat(dockManager.apps.count) * 8) * morphProgress)
                // The icons reach full opacity early in the
                // morph (progress 0.2, while they are still near
                // the collapsed spot and the growing glass clips
                // their travel); the same function of progress
                // runs in reverse on collapse.
                .opacity(Double(min(1, morphProgress * 5)))
                .allowsHitTesting(!dockManager.isCollapsed)
                .offset(convergenceShift(in: g.size))
            }
            .onChange(of: dockManager.isCollapsed) { collapsed in
                withAnimation(morphSpring) {
                    morphProgress = collapsed ? 0 : 1
                }
            }
            .onAppear {
                morphProgress = dockManager.isCollapsed ? 0 : 1
            }
            .padding(.horizontal, dynamicPadding)
            // Expanded, the pill's curved ends need extra room at
            // the top and bottom so the end icons stay inside the
            // glass (see dockEndExtra); collapsed there is none.
            // The morph progress interpolates it, so the ends
            // grow out with the same spring as everything else.
            .padding(.vertical, dynamicPadding + dockManager.dockEndExtra(for: dockManager.dockWidth) * morphProgress)
            .alert("lc.multitask.closeAllTitle".loc, isPresented: $showCloseAllConfirm) {
                Button("lc.common.no".loc, role: .cancel) {}
                Button("lc.multitask.closeAllConfirm".loc, role: .destructive) {
                    dockManager.closeAllApps()
                }
            }
            // Pill-shaped dock (Ann 2026-11-22): a capsule reads as
            // one floating control, not a panel. (This tree only
            // renders while expanded or mid-morph; the collapsed
            // resting visual is the handle.)
            .modifier { content in
                if #available(iOS 26.0, *), SharedModel.isLiquidGlassEnabled {
                    content.glassEffect(.regular, in: .capsule)
                } else {
                    content.background(
                        Capsule()
                            .fill(Color.black.opacity(dockManager.isDockHidden ? 0.3 : 0.7))
                            .overlay(
                                Capsule()
                                    .stroke(Color.white.opacity(dockManager.isDockHidden ? 0.1 : 0.3), lineWidth: 1)
                            )
                    )
                }
            }
            // Clip everything to the pill: while the frame grows
            // or shrinks, elements are only visible inside the
            // capsule, so the expansion reads as a reveal instead
            // of icons poking out of the glass (Ann 2026-11-23).
            .clipShape(Capsule())
            .scaleEffect(dockManager.isVisible ? 1.0 : 0.8)
            // isCollapsed-keyed values ride the morph spring
            // like everything else in the collapse change.
            .animation(morphSpring, value: dockManager.isCollapsed)
            .offset(dragOffset)
            .position(x: g.size.width / 2, y: g.size.height / 2)
        }



        .ignoresSafeArea()
        .gesture(
            DragGesture(minimumDistance: 8)
            .onChanged { value in
                self.isMoving = true
                // The drag only moves the dock (Ann 2026-11-25,
                // later: the finger-scrubbed squeeze that shared
                // this drag is deleted). The first 8pt belong
                // to the tap: at minimumDistance 0 this drag
                // recognized on the first jitter and cancelled
                // the icons' UIKit touch tracking mid-tap, so
                // switching apps from the expanded dock only
                // landed after several tries (Ann 2026-11-26) —
                // the same theft killed the orb's tap and long
                // press on 2026-11-25. The dead zone is
                // subtracted from the translation, so once the
                // drag does engage the dock tracks the finger
                // 1:1 with no lump, and the release snaps it
                // back to its edge (the Weizhu bead's model).
                let translation = value.translation
                let distance = hypot(translation.width, translation.height)
                if distance > 8 {
                    let scale = (distance - 8) / distance
                    self.dragOffset = CGSize(width: translation.width * scale, height: translation.height * scale)
                } else {
                    self.dragOffset = .zero
                }
            }
            .onEnded { value in
                self.isMoving = true

                let hcFrame = dockManager.hostingController?.view.frame ?? .zero
                
                let currentPhysicalFrame = hcFrame.offsetBy(dx: self.dragOffset.width, dy: self.dragOffset.height)
                
                if dockManager.isPositionChangeGesture(for: hcFrame, translation: value.translation) {
                    let screenBounds = dockManager.keyWindow!.bounds
                    let targetX = dockManager.calculateTargetX(isDockHidden: dockManager.isDockHidden, isOnRightSide: currentPhysicalFrame.midX > screenBounds.width / 2, dockWidth: dockManager.dockWidth, screenWidth: screenBounds.width)
                    
                    let safeAreaInsets = dockManager.safeAreaInsets
                    let dockVerticalMargin = MultitaskDockManager.Constants.dockVerticalMargin
                    let minY = safeAreaInsets.top + dockVerticalMargin
                    let maxY = screenBounds.height - safeAreaInsets.bottom - currentPhysicalFrame.height - dockVerticalMargin
                    let targetY = max(minY, min(maxY, currentPhysicalFrame.origin.y))
                    
                    let finalPhysicalPosition = CGPoint(x: targetX, y: targetY)
                    
                    let newOffset = CGSize(
                        width: finalPhysicalPosition.x - hcFrame.origin.x,
                        height: finalPhysicalPosition.y - hcFrame.origin.y
                    )
                    
                    let animationDuration = MultitaskDockManager.Constants.longAnimationDuration

                    // The magnetic snap (Ann 2026-11-25: clean
                    // and crisp, Weizhu's orb snap as the
                    // reference — its 0.34s / 0.78 damping,
                    // taken a touch firmer): a short, nearly
                    // critically damped spring, no float, no
                    // wobble. The frame bake below keeps the
                    // old longer deadline so it lands after
                    // the spring's visible life.
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.85)) {
                        self.dragOffset = newOffset
                    }
                    
                    DispatchQueue.main.asyncAfter(deadline: .now() + animationDuration) {
                        dockManager.updateFrameAfterAnimation(finalOffset: newOffset)
                        
                        self.dragOffset = .zero
                        
                        self.isMoving = false
                    }
                    return
                }
                
                let screenBounds = dockManager.keyWindow!.bounds
                let safeAreaInsets = dockManager.safeAreaInsets
                let dockVerticalMargin = MultitaskDockManager.Constants.dockVerticalMargin
                let minY = safeAreaInsets.top + dockVerticalMargin
                let maxY = screenBounds.height - safeAreaInsets.bottom - currentPhysicalFrame.height - dockVerticalMargin
                let targetY = max(minY, min(maxY, currentPhysicalFrame.origin.y))
                
                let targetX: CGFloat

                let isOnRightSide = hcFrame.origin.x > screenBounds.width / 2
                targetX = dockManager.calculateTargetX(isDockHidden: dockManager.isDockHidden, isOnRightSide: isOnRightSide, dockWidth: currentPhysicalFrame.width, screenWidth: screenBounds.width)
                
                let finalPhysicalPosition = CGPoint(x: targetX, y: targetY)
                
                let newOffset = CGSize(
                    width: finalPhysicalPosition.x - hcFrame.origin.x,
                    height: finalPhysicalPosition.y - hcFrame.origin.y
                )
                
                let animationDuration = MultitaskDockManager.Constants.longAnimationDuration

                // Same magnetic snap as the position-change
                // branch above.
                withAnimation(.spring(response: 0.34, dampingFraction: 0.85)) {
                    self.dragOffset = newOffset
                }
                
                DispatchQueue.main.asyncAfter(deadline: .now() + animationDuration) {
                    dockManager.updateFrameAfterAnimation(finalOffset: newOffset)
                    
                    self.dragOffset = .zero
                    
                    self.isMoving = false
                }
            }
        )
        .animation(morphSpring, value: dockManager.isCollapsed)
        .animation(.spring(response: MultitaskDockManager.Constants.longAnimationDuration, dampingFraction: MultitaskDockManager.Constants.standardSpringDamping), value: dockManager.dockWidth)
        .animation(.spring(response: MultitaskDockManager.Constants.longAnimationDuration, dampingFraction: MultitaskDockManager.Constants.standardSpringDamping), value: dockManager.settingsChanged)
    }
    
    public init() {}
}


// MARK: - Home Button View
@available(iOS 16.0, *)
struct HomeButtonView: View {
    @EnvironmentObject var dockManager: MultitaskDockManager

    var body: some View {
        ZStack {
            // A tile like the app icons' (Ann 2026-11-23, reversing
            // the 2026-11-22 bare-glyph call): the bare glyph filled
            // under half its slot, so the visible gaps around it
            // (26 pt above, ~43 below) broke the column's rhythm —
            // the bottom read as an empty tray holding a small
            // glyph. Same corner ratio as IconImageView's clip.
            RoundedRectangle(cornerRadius: dockManager.adaptiveIconSize * 0.2667)
                .fill(Color.primary.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: dockManager.adaptiveIconSize * 0.2667)
                        .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                )
            Image(systemName: "house.fill")
                .foregroundColor(.primary)
                .font(.system(size: dockManager.adaptiveIconSize * 0.5, weight: .semibold))
        }
        .frame(width: dockManager.adaptiveIconSize, height: dockManager.adaptiveIconSize)
        .animation(.spring(response: MultitaskDockManager.Constants.longAnimationDuration, dampingFraction: MultitaskDockManager.Constants.standardSpringDamping), value: dockManager.adaptiveIconSize)
    }
}

// MARK: - Icon Cache Manager
class IconCacheManager {
    static let shared = IconCacheManager()
    private var cache: [String: UIImage] = [:]
    private let cacheQueue = DispatchQueue(label: "icon.cache.queue", attributes: .concurrent)
    
    private init() {}
    
    func getIcon(for key: String) -> UIImage? {
        return cacheQueue.sync {
            return cache[key]
        }
    }
    
    func setIcon(_ icon: UIImage, for key: String) {
        cacheQueue.async(flags: .barrier) {
            self.cache[key] = icon
        }
    }
    
    func clearCache() {
        cacheQueue.async(flags: .barrier) {
            self.cache.removeAll()
        }
    }
}
// MARK: - Front App Marker
/// Breathing green dot on the icon of the app currently in front,
/// ported from Weizhu's running light (FMMakeRunningLight): a solid
/// core over a soft halo whose opacity pulses 0.18 -> 0.78 over
/// 1.85s.
@available(iOS 16.0, *)
private struct FrontAppMarkerView: View {
    @State private var breathing = false

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.green)
                .frame(width: 13, height: 13)
                .blur(radius: 2)
                .opacity(breathing ? 0.78 : 0.18)
            Circle()
                .fill(Color.green)
                .frame(width: 8, height: 8)
                .overlay(Circle().stroke(Color.white.opacity(0.9), lineWidth: 1))
        }
        .animation(.easeInOut(duration: 1.85).repeatForever(autoreverses: true), value: breathing)
        .onAppear { breathing = true }
    }
}

// MARK: - App Icon View
@available(iOS 16.0, *)
struct AppIconView: View {
    let app: DockAppModel
    @State private var isPressed = false
    @State private var closeTriggered = false
    /// 上次点当前 App 图标的时间：双击切最大化靠它判定（单击
    /// 不做任何事，见 handleFrontAppTap）。
    @State private var lastFrontTapTime: Date?
    @State private var appIcon: UIImage?
    @State private var isLoading = true
    @EnvironmentObject var dockManager: MultitaskDockManager
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) var darkModeIcon = false
    
    private var iconSize: CGFloat {
        return dockManager.adaptiveIconSize
    }
    
    var body: some View {
        Group {
            if isLoading && appIcon == nil {
                LoadingIconView()
            } else if let icon = appIcon {
                IconImageView(icon: icon)
            } else {
                RoundedRectangle(cornerRadius: 16)
                .fill(Color.gray.opacity(0.3))
            }
        }
        .frame(width: iconSize, height: iconSize)
        .overlay {
            DockIconTouchObserver(
                onBegan: {
                    isPressed = true
                },
                onMoved: { inside in
                    if isPressed != inside {
                        isPressed = inside
                    }
                },
                onEnded: { inside, iconRect, movedDistance in
                    isPressed = false
                    // A long-press already closed this app; the
                    // release must not also bring it to the front.
                    if closeTriggered {
                        closeTriggered = false
                        return
                    }
                    // Released off the icon after sliding across the
                    // dock, or the touch turned into a dock drag:
                    // cancelled, like a home-screen icon.
                    guard inside, movedDistance < 12 else { return }
                    // Tapping the front app's own icon is not a
                    // switch: re-presenting its scene replays a
                    // bring-to-front animation and shifts the app's
                    // UI down for a moment (Ann 2026-11-22). It has
                    // its own handling: single tap does nothing,
                    // double tap toggles maximized/windowed. The
                    // tap haptic lives with the actions themselves:
                    // it used to fire here for every tap, so the
                    // front icon buzzed even when nothing happened
                    // (and twice on a double tap) — Ann noticed
                    // (2026-11-23). Only a real action buzzes now.
                    if app.appUUID == dockManager.frontAppUUID {
                        handleFrontAppTap()
                        return
                    }
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    let brought = dockManager.bringMultitaskViewToFront(uuid: app.appUUID, from: iconRect)
                    // Switching to an app finishes the dock's job:
                    // collapse it (Ann's 保底 collapse — covers the
                    // case where tap-outside never fires). The cycle
                    // button deliberately stays expanded for repeated
                    // flipping; a direct icon tap does not.
                    if brought && !dockManager.isCollapsed {
                        dockManager.toggleDockCollapse()
                    }
                },
                onCancelled: {
                    isPressed = false
                }
            )
        }
        .overlay(alignment: .bottomTrailing) {
            if dockManager.frontAppUUID == app.appUUID {
                FrontAppMarkerView()
                    .offset(x: 3, y: 3)
            }
        }
        .shadow(color: .black.opacity(0.3), radius: 4, x: 0, y: 3)
        .scaleEffect(isPressed ? 1.15 : 1.0)
        .animation(.easeInOut(duration: 0.1), value: isPressed)
        .animation(.easeInOut(duration: MultitaskDockManager.Constants.standardAnimationDuration), value: dockManager.settingsChanged)
        .onAppear {
            loadAppIcon()
        }
        // Long-press closes the app, through the very same path as the
        // red X (terminateApp closes the window without the exit
        // animation), with a medium haptic when it fires. Simultaneous,
        // so it only observes alongside the press tracking above.
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.5)
                .onEnded { _ in
                    closeTriggered = true
                    let impactFeedback = UIImpactFeedbackGenerator(style: .medium)
                    impactFeedback.impactOccurred()
                    _ = MultitaskManager.terminateApp(container: app.appUUID)
                }
        )
        .contentShape(Rectangle())
    }
    
    /// Taps on the front app's own icon (never a switch — see
    /// onEnded). Single tap collapses the dock, delayed 0.3s so a
    /// second tap can preempt it: a double-tap toggles the window
    /// between maximized and windowed instead (Ann 2026-11-22).
    /// Only the front app's icon behaves this way; other icons
    /// switch on the first tap, which collapses the dock before
    /// any second tap could land.
    private func handleFrontAppTap() {
        // 单击当前 App 的图标什么都不做（Ann 2026-11-23 定）：
        // 收起悬浮坞已经有点外收起承担，不必让单击再背一个——
        // 之前它背着的时候，点当前图标要等 0.3 秒的双击判定窗
        // 口才收起，显得肉。双击保留：切最大化/窗口化，然后
        // 收起坞。
        let now = Date()
        if let last = lastFrontTapTime, now.timeIntervalSince(last) < 0.3 {
            lastFrontTapTime = nil
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            dockManager.toggleMaximized(uuid: app.appUUID)
            if !dockManager.isCollapsed {
                dockManager.toggleDockCollapse()
            }
            return
        }
        lastFrontTapTime = now
    }

    private func loadAppIcon() {
        let cacheKey = "\(app.appName)_\(app.appUUID)"
        
        if let cachedIcon = IconCacheManager.shared.getIcon(for: cacheKey) {
            self.appIcon = cachedIcon
            self.isLoading = false
            return
        }
        
        DispatchQueue.global(qos: .userInitiated).async {
            var finalIcon: UIImage?
            
            if let appInfo = self.app.appInfo {
                finalIcon = appInfo.iconIsDarkIcon(darkModeIcon)
            } else {
                if let foundAppInfo = AppInfoProvider.shared.findAppInfo(appName: self.app.appName, dataUUID: self.app.appUUID) {
                    finalIcon = foundAppInfo.iconIsDarkIcon(darkModeIcon)
                }
            }
            
            DispatchQueue.main.async {
                self.isLoading = false
                if let icon = finalIcon {
                    self.appIcon = icon
                    IconCacheManager.shared.setIcon(icon, for: cacheKey)
                }
            }
        }
    }
}

// MARK: - Dock Icon Touch Tracking
/// UIKit touch tracking for a dock icon, following the finger:
/// sliding off the icon cancels the press (and the release), exactly
/// like a home-screen icon. The previous implementation observed a
/// DragGesture and acted on the release wherever the finger ended
/// up, so sliding across icons still activated the first one
/// touched. This layer installs no gesture recognizers and does not
/// override hit testing, so the dock's own drag and the long-press
/// close keep working as before; it only observes (the same pattern
/// as the app grid icon host's press tracking).
private final class DockIconTouchView: UIView {
    var onBegan: (() -> Void)?
    var onMoved: ((Bool) -> Void)?
    var onEnded: ((Bool, CGRect, CGFloat) -> Void)?
    var onCancelled: (() -> Void)?
    private var startLocation: CGPoint = .zero

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = touches.first {
            startLocation = touch.location(in: self)
        }
        onBegan?()
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = touches.first {
            onMoved?(bounds.contains(touch.location(in: self)))
        }
        super.touchesMoved(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = touches.first {
            let location = touch.location(in: self)
            let inside = bounds.contains(location)
            // The switch animation grows out of the icon's own rect,
            // in window coordinates.
            let iconRect = convert(bounds, to: nil)
            let moved = hypot(location.x - startLocation.x, location.y - startLocation.y)
            onEnded?(inside, iconRect, moved)
        }
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        onCancelled?()
        super.touchesCancelled(touches, with: event)
    }
}

private struct DockIconTouchObserver: UIViewRepresentable {
    var onBegan: () -> Void
    var onMoved: (Bool) -> Void
    var onEnded: (Bool, CGRect, CGFloat) -> Void
    var onCancelled: () -> Void

    func makeUIView(context: Context) -> DockIconTouchView {
        let view = DockIconTouchView()
        wire(view)
        return view
    }

    func updateUIView(_ uiView: DockIconTouchView, context: Context) {
        wire(uiView)
    }

    private func wire(_ view: DockIconTouchView) {
        view.onBegan = onBegan
        view.onMoved = onMoved
        view.onEnded = onEnded
        view.onCancelled = onCancelled
    }
}

// MARK: - Loading Icon View
struct LoadingIconView: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.gray.opacity(0.3))
            
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                .scaleEffect(1.2)
        }
    }
}

/// Breathing-light color presets (Ann 2026-11-25): one setting
/// tints the dock's breathing light — the hidden handle's
/// grip, its "I am here" signal while the dock rests on the
/// handle — in a color picked from a few presets chosen to
/// stay distinguishable on any background. Stored by raw
/// value under LCBreathingLightColor in the app-group
/// defaults.
enum LCBreathingLightColor: String, CaseIterable {
    // Declaration order is the picker's grid order.
    // Fifteen presets (Ann 2026-11-27, expanded from the
    // original seven at her word — she also renamed what
    // used to be "pink" by eye: .systemPink reads as red
    // on the thin breathing grip, so it lives on as
    // .rose, and .pink is a true hot pink now; white was
    // drawn in the mock and swapped for gray before it
    // ever shipped — and later the same day gray and the
    // custom mint retired for stock Apple teal and
    // brown, again at her word; a stored mint/gray value
    // simply falls back to standard). Later that morning
    // teal, rose and yellow retired too, again at her
    // word — teal duplicated cyan and sat too close to
    // green, rose duplicated red — replaced by lime,
    // lavender and matcha (custom hexes below, seated
    // in hue order); stored values of retired cases
    // fall back to standard the same way.)
    case standard, red, orange, matcha, lime, green, cyan, blue, indigo, purple, lavender, pink, lightPink, brown, gold

    static var current: LCBreathingLightColor {
        LCBreathingLightColor(rawValue: LCUtils.appGroupUserDefault.string(forKey: "LCBreathingLightColor") ?? "") ?? .standard
    }

    /// nil for the standard preset: the grip then keeps its
    /// platform default (the dark line drawn for its light bar).
    var uiColor: UIColor? {
        switch self {
        case .standard: return nil
        case .red: return .systemRed
        case .orange: return .systemOrange
        case .matcha: return UIColor(red: 0.663, green: 0.741, blue: 0.478, alpha: 1) // #A9BD7A
        case .lime: return UIColor(red: 0.659, green: 0.851, blue: 0.118, alpha: 1) // #A8D91E
        case .green: return .systemGreen
        case .cyan: return UIColor(red: 0.196, green: 0.678, blue: 0.902, alpha: 1) // #32ADE6
        case .blue: return .systemBlue
        case .indigo: return .systemIndigo
        case .purple: return .systemPurple
        case .lavender: return UIColor(red: 0.718, green: 0.651, blue: 0.949, alpha: 1) // #B7A6F2
        case .pink: return UIColor(red: 1.0, green: 0.412, blue: 0.706, alpha: 1) // #FF69B4
        case .lightPink: return UIColor(red: 1.0, green: 0.561, blue: 0.671, alpha: 1) // #FF8FAB
        case .brown: return .systemBrown
        case .gold: return UIColor(red: 0.890, green: 0.702, blue: 0.255, alpha: 1) // #E3B341
        }
    }

    var color: Color {
        uiColor.map { Color($0) } ?? .primary
    }

    var labelKey: String {
        "lc.settings.breathingLightColor.\(rawValue)"
    }
}

/// The handle a hidden dock leaves on the screen edge (Ann
/// 2026-11-25, replacing the slid-out sliver and the window-level
/// edge-swipe recognizers): a thin glass bar in the dock's own
/// top layer, so it stays touchable even while a guest app fills
/// the screen — guest touches are routed straight to the guest
/// process and never reached the old window recognizers anywhere
/// except on the sliver itself. Since later the same day it is
/// the dock's only collapsed form (the orb is deleted): the
/// dock squashes flat into it (collapsed height, squeezed
/// width), a tap expands the dock directly, a long press jumps
/// back to the previous app, and a drag moves it freely — on
/// release it snaps to the nearest screen edge, taking the
/// hidden dock with it. It dims when idle and brightens under
/// the finger. Its material matches the expanded dock's:
/// liquid glass where the dock uses it, the frosted blur
/// otherwise (Ann 2026-11-25, later: the two read as different
/// materials side by side).
/// The phases of the handle's quick-switch session,
/// fed from its pan recognizer to the manager.
enum LCQuickSwitchPhase {
    case began, changed, ended, cancelled
}

private final class LCHiddenDockHandleView: UIView, UIGestureRecognizerDelegate {
    /// The handle's width is a fixed share of the dock's width
    /// (Ann 2026-11-25): resize the dock and the handle follows
    /// — and the collapse squash, which compresses the dock to
    /// exactly this width, lands on it at any dock size.
    static let handleWidthRatio: CGFloat = 16.0 / 90.0
    static func handleWidth(forDockWidth dockWidth: CGFloat) -> CGFloat {
        min(max(dockWidth * handleWidthRatio, 12), 26)
    }
    // No fixed height: the manager sizes the handle to the
    // dock's collapsed height — the handle IS the dock squashed
    // flat (Ann 2026-11-25), so the two states share one
    // height and one center line.

    /// A tap: expand the dock directly from the handle.
    var onExpand: (() -> Void)?
    /// The quick switcher's session, driven by the pan
    /// once it locks to an inward pull: began / changed /
    /// ended / cancelled, carrying the finger's travel
    /// from its drag start and, at the end, its velocity.
    var onQuickSwitch: ((LCQuickSwitchPhase, CGPoint, CGPoint) -> Void)?
    /// Side-swipe quick switch (Ann 2026-11-30), fed by
    /// the manager from the Settings switch: on, an
    /// inward drag on the handle is a quick-switch pull
    /// and the handle itself never moves — moving is
    /// done by tapping it to expand the dock, then
    /// dragging the expanded dock (its own drag snaps
    /// it back to an edge). Off, the switch is out of
    /// the way entirely: the handle is the old pill
    /// again and a drag moves it (see handlePan).
    var sideSwipeEnabled = false
    /// A move drag's end: the handle's landed centre Y
    /// and side, for the manager to plant the hidden
    /// dock there. Only used while side-swipe is off —
    /// with it on, the handle never moves.
    var onMoveEnd: ((CGFloat, Bool) -> Void)?
    /// How far from the top and bottom safe areas the
    /// handle may be dragged, fed by the manager (the
    /// same value the dock itself is clamped to).
    var dragVerticalMargin: CGFloat = 30

    var isOnRightSide = true {
        didSet { setNeedsLayout() }
    }

    /// Whether the dock renders in liquid glass, fed by the
    /// manager (this view predates the multitask availability
    /// boundary and cannot read the manager's constants directly).
    var useLiquidGlass = false {
        didSet { if useLiquidGlass != oldValue { applyMaterial() } }
    }

    /// True while a move drag (side-swipe off) has the
    /// handle off its edge: the root flares melt back
    /// into the pill until it lands again.
    private var isFloating = false {
        didSet { if isFloating != oldValue { setNeedsLayout() } }
    }

    private let blurView = UIVisualEffectView()
    private let tintView = UIView()

    /// The plain wrapper the outline mask sits on (the
    /// Weizhu handle's structure): the mask goes on THIS
    /// view's layer, never on the effect view's own — a
    /// mask set directly on the glass effect view was
    /// ignored on device and the handle rendered as a
    /// plain rectangle (Ann 2026-11-26).
    private let clipView = UIView()
    private let shapeMask = CAShapeLayer()
    /// A hairline tracing the outline: native glass puts
    /// its own edge highlight on a rectangular boundary,
    /// so a custom silhouette draws its own rim. The rim
    /// runs as an OPEN path that stops at the wall: the
    /// wall-side segment is not drawn, so against the
    /// screen edge — above all in dark mode, against the
    /// black bezel — the handle melts into the edge
    /// instead of ending in a bright seam (Ann
    /// 2026-11-26).
    private let rimLayer = CAShapeLayer()
    /// The rim's wall-side segment as its OWN layer:
    /// docked, that side IS the screen edge and draws
    /// nothing (above); floating, the pill's outer edge
    /// is a real edge over the content and needs its line
    /// (Ann 2026-11-27: the segment was simply absent
    /// from the rim's open path in both states, so the
    /// dragged pill was missing the line on that side
    /// too). It cannot just join the rim's path — open
    /// and closed variants differ in segment structure,
    /// and path morphs need matching structures — so it
    /// rides as a two-point path whose endpoints follow
    /// the same flare interpolation, fading out as the
    /// handle docks and in as it leaves the edge.
    private let wallRimLayer = CAShapeLayer()

    /// The pill's width (the frame's width), fed by the
    /// manager like the other values it owns. Every outline
    /// proportion derives from it: the dome radius is half
    /// of it, the root flares run three quarters of it
    /// along the wall.
    var pillWidth: CGFloat = 16 {
        didSet { if pillWidth != oldValue { setNeedsLayout() } }
    }

    /// How far the docked outline's root flares reach along
    /// the wall, above and below the body. The frame always
    /// reserves this much room at both ends; the flares
    /// grow into it as the handle docks.
    static func flareLength(forPillWidth width: CGFloat) -> CGFloat { width * 0.75 }
    private var flareLength: CGFloat { Self.flareLength(forPillWidth: pillWidth) }

    /// The handle's material: the expanded dock's recipe,
    /// exactly (Ann 2026-11-26) — where the dock uses liquid
    /// glass it is plain .regular with NO tint; a black 0.3
    /// tint borrowed from the grid ribbon made the handle
    /// visibly darker than the dock and not like glass at
    /// all. The frosted blur below is only the pre-glass
    /// fallback.
    private func applyMaterial() {
        if #available(iOS 26.0, *), useLiquidGlass {
            blurView.effect = UIGlassEffect(style: .regular)
            tintView.backgroundColor = .clear
        } else {
            blurView.effect = UIBlurEffect(style: .systemUltraThinMaterialLight)
            tintView.backgroundColor = UIColor.white.withAlphaComponent(0.35)
        }
    }
    /// The handle's outline: ONE closed path of fixed
    /// structure (M C C L C C Z, cubics only, so any two
    /// states interpolate cleanly under CABasicAnimation).
    /// A pill body whose wall-side corners, when docked,
    /// grow concave root flares that run along the screen
    /// edge and melt the body into the wall — the pill and
    /// the flares are a single outline, drawn in one go,
    /// so there is no seam to see (the Weizhu handle's
    /// recipe, in the proportions Ann picked 2026-11-26:
    /// our pill, plus the flares). `flare` is the growth
    /// amount: 0 is the plain pill (while dragging), 1 the
    /// docked silhouette. The dome's inner half is the
    /// same in both states, so the morph reads as the
    /// roots growing out of the pill, not the whole shape
    /// swimming. Built for a right-hand dock; every x is
    /// mirrored for the left. `closed` adds the wall-side
    /// closing segment; the rim passes false so its stroke
    /// stops where the flares meet the wall.
    private func outlinePath(flare t: CGFloat, closed: Bool = true) -> CGPath {
        let w = bounds.width, h = bounds.height
        let r = pillWidth / 2
        let bodyTop = flareLength
        let bodyBottom = h - flareLength
        let k: CGFloat = 0.5523 // quarter-circle cubic factor
        func mx(_ x: CGFloat) -> CGFloat { isOnRightSide ? x : w - x }
        func lerp(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * t }
        let path = CGMutablePath()
        // Wall side, top: the flare's tip on the wall (the
        // plain pill starts lower, where its right edge
        // meets the dome).
        path.move(to: CGPoint(x: mx(w), y: lerp(bodyTop + r, 0)))
        // The root flare (docked) / the dome's wall quarter
        // (pill): one curve into the dome's apex either way.
        path.addCurve(to: CGPoint(x: mx(w / 2), y: bodyTop),
                      control1: CGPoint(x: mx(w), y: lerp(bodyTop + r - k * r, bodyTop * 0.45)),
                      control2: CGPoint(x: mx(lerp(w / 2 + k * r, w / 2 + r * 0.4)), y: bodyTop))
        // The dome's inner quarter — identical in both
        // states, the morph's anchor.
        path.addCurve(to: CGPoint(x: mx(0), y: bodyTop + r),
                      control1: CGPoint(x: mx(w / 2 - k * r), y: bodyTop),
                      control2: CGPoint(x: mx(0), y: bodyTop + r - k * r))
        path.addLine(to: CGPoint(x: mx(0), y: bodyBottom - r))
        path.addCurve(to: CGPoint(x: mx(w / 2), y: bodyBottom),
                      control1: CGPoint(x: mx(0), y: bodyBottom - r + k * r),
                      control2: CGPoint(x: mx(w / 2 - k * r), y: bodyBottom))
        // The bottom flare, mirroring the top.
        path.addCurve(to: CGPoint(x: mx(w), y: lerp(bodyBottom - r, h)),
                      control1: CGPoint(x: mx(lerp(w / 2 + k * r, w / 2 + r * 0.4)), y: bodyBottom),
                      control2: CGPoint(x: mx(w), y: lerp(bodyBottom - r + k * r, h - bodyTop * 0.45)))
        // The wall itself closes the outline (the rim's
        // open path ends here, at the wall).
        if closed {
            path.closeSubpath()
        }
        return path
    }

    /// The rim's wall-side segment at a given flare: the
    /// straight line between the outline's two wall
    /// points — the flare tips when docked, the pill's
    /// straight outer edge when floating.
    private func wallSegmentPath(flare t: CGFloat) -> CGPath {
        let w = bounds.width, h = bounds.height
        let r = pillWidth / 2
        let bodyTop = flareLength
        let bodyBottom = h - flareLength
        func mx(_ x: CGFloat) -> CGFloat { isOnRightSide ? x : w - x }
        func lerp(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * t }
        let path = CGMutablePath()
        path.move(to: CGPoint(x: mx(w), y: lerp(bodyTop + r, 0)))
        path.addLine(to: CGPoint(x: mx(w), y: lerp(bodyBottom - r, h)))
        return path
    }

    /// The grip: two short segments in a column, breathing
    /// together inside this container (Ann 2026-11-25) — the
    /// old orb glyph's two rows, its columns merged by the
    /// squash.
    private let gripView = UIView()
    private let gripTopSegment = UIView()
    private let gripBottomSegment = UIView()
    private var idleTimer: Timer?
    /// 0 undecided, 2 move, 3 quick-switch pull. The
    /// move only exists while side-swipe is off; with
    /// it on, the pan's only job is the pull.
    private var dragMode: Int = 0
    /// Where the handle was when this drag started, and
    /// the travel already spent when a drag changes
    /// hands mid-flight, so the handle never jumps
    /// when a move takes over.
    private var dragStartCenter: CGPoint = .zero
    private var dragBase: CGPoint = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.25
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 1)

        applyMaterial()
        blurView.contentView.addSubview(tintView)
        for segment in [gripTopSegment, gripBottomSegment] {
            segment.backgroundColor = UIColor.black.withAlphaComponent(0.4)
            segment.layer.cornerRadius = 2.5
            gripView.addSubview(segment)
        }
        blurView.contentView.addSubview(gripView)
        clipView.addSubview(blurView)
        clipView.layer.mask = shapeMask
        rimLayer.fillColor = UIColor.clear.cgColor
        rimLayer.strokeColor = UIColor.white.withAlphaComponent(0.35).cgColor
        rimLayer.lineWidth = 1
        clipView.layer.addSublayer(rimLayer)
        wallRimLayer.fillColor = UIColor.clear.cgColor
        wallRimLayer.strokeColor = UIColor.white.withAlphaComponent(0.35).cgColor
        wallRimLayer.lineWidth = 1
        wallRimLayer.opacity = 0
        clipView.layer.addSublayer(wallRimLayer)
        addSubview(clipView)

        // One pan drives the handle's only moving-finger
        // job: with side-swipe quick switch on (Ann
        // 2026-11-30), an inward drag is a quick-switch
        // pull. A plain drag no longer moves the handle
        // at all — that gesture was the quick-switch
        // pull's twin, and telling them apart cost a
        // direction lock that kept misfiring. Moving is
        // now tap-to-expand, then drag the expanded
        // dock. The long-press summon this replaces was
        // hers to cancel — she found press-and-hold
        // unfluent next to one unbroken slide. The tap
        // waits for the pan to fail, which a quick tap
        // does at touch-up, so taps stay instant.
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        addGestureRecognizer(pan)
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        tap.require(toFail: pan)
        addGestureRecognizer(tap)

        // Suspension strips layer animations: rebuild the
        // grip pulse when the app becomes active again. Off
        // screen this changes nothing visible; fadeIn rebuilds
        // it on appearance anyway.
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)

        alpha = 0.85
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func appDidBecomeActive() {
        applyGripStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Morph the outline between docked (root flares
    /// out) and floating (plain pill), over the same
    /// time as the move it belongs to, so the roots
    /// reach the wall exactly when the handle lands.
    private func animateOutline(toDocked docked: Bool, duration: TimeInterval) {
        guard bounds.width > 0 else { return }
        let target = outlinePath(flare: docked ? 1 : 0)
        let rimTarget = outlinePath(flare: docked ? 1 : 0, closed: false)
        func morph(_ layer: CALayer, _ keyPath: String, from: CGPath?, to: CGPath, apply: (CGPath) -> Void) {
            let anim = CABasicAnimation(keyPath: keyPath)
            anim.fromValue = from
            anim.toValue = to
            anim.duration = duration
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            apply(to)
            layer.add(anim, forKey: "outlineMorph")
        }
        morph(shapeMask, "path", from: (shapeMask.presentation() as? CAShapeLayer)?.path ?? shapeMask.path, to: target) { shapeMask.path = $0 }
        morph(rimLayer, "path", from: (rimLayer.presentation() as? CAShapeLayer)?.path ?? rimLayer.path, to: rimTarget) { rimLayer.path = $0 }
        morph(layer, "shadowPath", from: layer.presentation()?.shadowPath ?? layer.shadowPath, to: target) { layer.shadowPath = $0 }
        // The wall segment rides the same morph: its
        // endpoints follow the flare, and it fades out as
        // the handle docks (its line becomes the wall)
        // and in as it leaves the edge.
        morph(wallRimLayer, "path", from: (wallRimLayer.presentation() as? CAShapeLayer)?.path ?? wallRimLayer.path, to: wallSegmentPath(flare: docked ? 1 : 0)) { wallRimLayer.path = $0 }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = wallRimLayer.presentation()?.opacity ?? wallRimLayer.opacity
        fade.toValue = docked ? 0 : 1
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        wallRimLayer.opacity = docked ? 0 : 1
        wallRimLayer.add(fade, forKey: "outlineMorph")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        clipView.frame = bounds
        blurView.frame = bounds
        // Keep the outline on the current bounds; the
        // handle never leaves its edge, so there is no
        // morph to run — the outline is just redrawn here.
        shapeMask.frame = bounds
        rimLayer.frame = bounds
        wallRimLayer.frame = bounds
        if shapeMask.animation(forKey: "outlineMorph") == nil {
            let outline = outlinePath(flare: isFloating ? 0 : 1)
            shapeMask.path = outline
            rimLayer.path = outlinePath(flare: isFloating ? 0 : 1, closed: false)
            wallRimLayer.path = wallSegmentPath(flare: isFloating ? 0 : 1)
            wallRimLayer.opacity = isFloating ? 1 : 0
            layer.shadowPath = outline
        }
        tintView.frame = bounds
        // The segments keep the old orb glyph's proportions
        // (device feedback, Ann 2026-11-25: the first cut —
        // 38pt span, 8pt gap, 5pt wide — read as two unrelated
        // dashes, not as the glyph). The glyph spanned 0.375
        // of the orb's height, its cells took 0.44 of that
        // span each with a 0.12 gap between them; squashed, a
        // cell keeps its height and shrinks to a slim
        // 3.5pt-wide segment (scaled with the dock size),
        // ends fully rounded.
        let glyphSpan = bounds.height * 0.375
        let cellHeight = glyphSpan * 0.44
        let cellGap = glyphSpan * 0.12
        let segmentWidth = min(max(3.5 * bounds.height / 90, 2.5), 5)
        gripView.frame = CGRect(x: (bounds.width - segmentWidth) / 2, y: (bounds.height - glyphSpan) / 2, width: segmentWidth, height: glyphSpan)
        gripTopSegment.frame = CGRect(x: 0, y: 0, width: segmentWidth, height: cellHeight)
        gripBottomSegment.frame = CGRect(x: 0, y: cellHeight + cellGap, width: segmentWidth, height: cellHeight)
        gripTopSegment.layer.cornerRadius = segmentWidth / 2
        gripBottomSegment.layer.cornerRadius = segmentWidth / 2
    }

    func fadeIn() {
        applyGripStyle()
        // A fresh appearance is docked by definition: never
        // come back wearing the floating corners.
        isFloating = false
        shapeMask.removeAnimation(forKey: "outlineMorph")
        rimLayer.removeAnimation(forKey: "outlineMorph")
        wallRimLayer.removeAnimation(forKey: "outlineMorph")
        layer.removeAnimation(forKey: "outlineMorph")
        setNeedsLayout()
        alpha = 0
        UIView.animate(withDuration: 0.25) { self.alpha = 0.85 }
        restartIdleTimer()
    }

    /// The grip is a breathing light (Ann 2026-11-25): the
    /// shared breathing-light color, on the same
    /// layer-committed CABasicAnimation Weizhu's orb line
    /// uses. Re-read every time the handle appears, so a
    /// color picked in Settings applies the next time the
    /// dock hides.
    /// Re-read the breathing-light color NOW (Ann
    /// 2026-11-27): the manager calls this from its
    /// defaults-change observer, so a color picked in
    /// Settings shows on the resting handle immediately —
    /// no expand/collapse cycle to refresh it.
    func refreshGripColor() {
        applyGripStyle()
    }

    private func applyGripStyle() {
        // The color lands on the two segments; the pulse itself
        // sits on their container, so both segments breathe as
        // one squashed glyph.
        let gripColor = LCBreathingLightColor.current.uiColor
            ?? UIColor.black.withAlphaComponent(0.4)
        gripTopSegment.backgroundColor = gripColor
        gripBottomSegment.backgroundColor = gripColor
        gripView.layer.removeAnimation(forKey: "breathing")
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.38
        pulse.toValue = 1.0
        pulse.duration = 1.15
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        gripView.layer.add(pulse, forKey: "breathing")
    }

    // MARK: Idle dim (bright under the finger, dim when left alone)

    private func restartIdleTimer() {
        idleTimer?.invalidate()
        // Idle fade (Ann 2026-11-25): 5 seconds untouched, then
        // down to 0.45 — opacity +10 over the old 3s / 0.35.
        idleTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
            guard let self else { return }
            UIView.animate(withDuration: 0.6) { self.alpha = 0.45 }
        }
    }

    private func brighten() {
        idleTimer?.invalidate()
        UIView.animate(withDuration: 0.15) { self.alpha = 1 }
    }

    /// Pressed feedback: the pill grows 25% the
    /// instant a finger lands, before any slide, so
    /// the user can see whether the touch landed on
    /// the pill at all — 10% was invisible on a pill
    /// this small. It stays grown while a finger is
    /// down — through a slide or a move — and
    /// settles back when the last finger lifts. The
    /// count keeps a second finger from shrinking it
    /// mid-hold. The transform is the pill's own: its
    /// center — what the fan's pivot reads — never
    /// moves.
    private var activeTouchCount = 0

    private func press() {
        UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.transform = CGAffineTransform(scaleX: 1.25, y: 1.25)
        }
    }

    private func releasePress() {
        UIView.animate(withDuration: 0.15, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.transform = .identity
        }
    }

    /// The pill is small and half off the edge, so its
    /// touch target is bigger than it looks: a finger
    /// landing just beside it still grabs it. The
    /// extra 12pt on every side is touch-only — the
    /// pill itself does not move or grow.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -12, dy: -12).contains(point)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        brighten()
        if activeTouchCount == 0 { press() }
        activeTouchCount += touches.count
        super.touchesBegan(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        restartIdleTimer()
        activeTouchCount = max(0, activeTouchCount - touches.count)
        if activeTouchCount == 0 { releasePress() }
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        restartIdleTimer()
        activeTouchCount = max(0, activeTouchCount - touches.count)
        if activeTouchCount == 0 { releasePress() }
        super.touchesCancelled(touches, with: event)
    }

    // MARK: Gestures

    @objc private func handleTap() {
        onExpand?()
    }

    /// The pan, split by the Settings switch: with
    /// side-swipe quick switch ON, an inward pull
    /// summons the quick switcher and the same drag
    /// then slides through its stops until release —
    /// the handle never moves, and the pull never
    /// converts into a move. With the switch OFF,
    /// the pill is the old pill: any clear drag moves
    /// it, in every direction, and on release it snaps
    /// magnetically to the nearest edge. Moving with
    /// the switch on is tap-to-expand, then drag the
    /// expanded dock, which already snaps itself back
    /// to an edge on release.
    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: superview)
        switch gesture.state {
        case .began:
            dragStartCenter = center
            dragBase = .zero
            dragMode = 0
        case .changed:
            if dragMode == 0 {
                if sideSwipeEnabled {
                    // The only lock is the pull's own:
                    // any clear inward lean summons the
                    // switcher, and it stays a pull. With
                    // the switch on there is no move left
                    // for a vertical drag to be mistaken
                    // for, so a vertical drag is nothing
                    // here until the pull locks.
                    let inward = isOnRightSide ? -translation.x : translation.x
                    if inward >= 6 {
                        dragMode = 3
                        onQuickSwitch?(.began, translation, .zero)
                    }
                } else if hypot(translation.x, translation.y) > 8 {
                    // Side-swipe off: the pill is the old
                    // pill — any clear drag moves it, in
                    // every direction.
                    beginMoveDrag()
                }
            }
            if dragMode == 3 {
                // A pull stays a pull for its whole life:
                // long vertical travel IS the slide through
                // the stops, and there is no move left to
                // convert into.
                onQuickSwitch?(.changed, translation, .zero)
            }
            if dragMode == 2, let superview {
                let move = CGPoint(x: translation.x - dragBase.x, y: translation.y - dragBase.y)
                let margin = dragVerticalMargin
                // The clamp is on the BODY: the frame's
                // center is the body's center, but the frame
                // is taller than the body by the two flare
                // spaces at its ends.
                let bodyHeight = bounds.height - 2 * flareLength
                let minY = superview.safeAreaInsets.top + margin + bodyHeight / 2
                let maxY = superview.bounds.height - superview.safeAreaInsets.bottom - margin - bodyHeight / 2
                center = CGPoint(
                    x: min(max(dragStartCenter.x + move.x, bounds.width / 2), superview.bounds.width - bounds.width / 2),
                    y: min(max(dragStartCenter.y + move.y, minY), maxY)
                )
            }
        case .ended, .cancelled, .failed:
            if dragMode == 3 {
                onQuickSwitch?(gesture.state == .ended ? .ended : .cancelled,
                               translation, gesture.velocity(in: superview))
            } else if dragMode == 2 {
                snapToNearestEdge(gesture)
            }
            restartIdleTimer()
        default:
            break
        }
    }

    private func beginMoveDrag() {
        dragMode = 2
        isFloating = true
        // Leaving the edge: the root flares melt
        // back into the pill.
        animateOutline(toDocked: false, duration: 0.2)
    }

    /// The magnetic snap (Ann 2026-11-25: clean and crisp,
    /// Weizhu's orb snap as the reference — its 0.34s and
    /// release-velocity feed, damping taken firmer than its
    /// 0.78): the handle flies to its edge and the hidden
    /// dock is planted there only once it has landed.
    private func snapToNearestEdge(_ gesture: UIPanGestureRecognizer) {
        guard let superview else { isFloating = false; return }
        let toRight = center.x > superview.bounds.width / 2
        isOnRightSide = toRight
        // The flares grow as the handle flies home: the
        // outline morph runs the same 0.34s as the snap, so
        // the roots reach the wall exactly when the handle
        // lands (Ann 2026-11-26: the corners appear WITH
        // the animation, grown out of the pill itself).
        animateOutline(toDocked: true, duration: 0.34)
        let targetX = toRight ? superview.bounds.width - bounds.width / 2 : bounds.width / 2
        let distance = targetX - center.x
        let velocityX = gesture.velocity(in: superview).x
        let springVelocity = distance != 0 ? min(max(velocityX / distance, -3), 3) : 0
        UIView.animate(withDuration: 0.34, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: springVelocity, options: [.beginFromCurrentState, .curveEaseOut]) {
            self.center.x = targetX
        } completion: { finished in
            // A new drag interrupting the snap owns the
            // handle now; only a landed snap reports.
            guard finished else { return }
            // Landed: flush against the edge; report.
            self.isFloating = false
            self.onMoveEnd?(self.center.y, toRight)
        }
    }

}

// MARK: - Handle quick switcher ribbon

/// The handle's quick switcher ribbon (Ann 2026-11-30):
/// the running apps' icons on a shallow arc at the
/// screen edge, pulled out of the hidden dock's
/// handle by an inward swipe. Modelled on the macOS
/// Dock's magnification: the icon at the centre is
/// the largest, its two neighbours are smaller and
/// translucent, anything further has faded out
/// entirely — only three stops are ever really
/// visible. The arc is SHALLOW (the centre stop sits
/// about 12pt further in from the edge than the
/// ends): her first sketch's deep arc was cut back
/// to the Dock's gentle wave at her word. A lens in
/// Weizhu's single-column construction lies over the
/// centre stop, with the highlighted app's name in a
/// chip beside it. The lens and the chip stay at the
/// centre while the icons travel through them: the
/// finger's drag scrolls the ribbon, it does not
/// drag the lens. Pure display: this view takes no
/// touches; the handle's pan recognizer drives it
/// through the manager, which feeds it every value
/// it needs (icon size, side, centre).
private final class LCDockQuickSwitchView: UIView {
    struct Item {
        let name: String
        var icon: UIImage?
    }

    var items: [Item] = [] {
        didSet { rebuildItemViews() }
    }
    /// The dock's icon size, fed by the manager.
    var iconSize: CGFloat = 54
    var isOnRightSide = true
    /// The fan's pivot in this view's coordinates: the
    /// pill's centre, fed by the manager (clamped there
    /// so the fan's visible stops always fit on screen).
    var pivot: CGPoint = .zero

    /// Fan geometry: stops sit on a circle centred on
    /// the pill, one radius out, 20° apart. The centre
    /// stop is straight in toward the middle of the
    /// screen; its neighbours swing toward the top and
    /// bottom edges along the arc. The radius is three
    /// quarters of the pill-to-middle distance, so the
    /// fan sits a quarter closer to the edge on any
    /// width; the centre stop rides further out than
    /// the arc, on the push below, so its enlarged
    /// icon clears its neighbours.
    static func fanRadius(pivotX: CGFloat, width: CGFloat) -> CGFloat {
        0.75 * abs(pivotX - width / 2)
    }
    /// How much bigger the selected (centre) stop is
    /// than a resting icon: the slide's current pick
    /// reads as the pick, not just one stop among
    /// others.
    static let selectedScale: CGFloat = 1.6
    static let fanAnglePerStop: CGFloat = 20 * .pi / 180
    /// An icon's scale at a distance from the centre,
    /// in stop units: full size at the centre, shrinking
    /// to a resting size two stops out.
    static func scale(at d: Double) -> Double {
        0.55 + 1.05 * exp(-(d * d) / 0.98)
    }
    /// How far the centre stop is pushed outward, along
    /// the fan's centre line, so its enlarged icon clears
    /// its neighbours: zero when the arc's own spacing
    /// already leaves room, otherwise exactly the push
    /// that opens a small gap.
    static func selectedPush(radius: CGFloat, iconSize: CGFloat) -> CGFloat {
        let need = (selectedScale + CGFloat(scale(at: 1))) / 2 * iconSize + 6
        let chord = 2 * radius * sin(fanAnglePerStop / 2)
        guard need > chord else { return 0 }
        let a = radius * (1 - cos(fanAnglePerStop))
        let b = radius * sin(fanAnglePerStop)
        return sqrt(max(need * need - b * b, 0)) - a
    }
    /// Stops past ~±2.4 are faded out entirely, so the
    /// fan never needs to draw past this angle.
    static let fanMaxAngle: CGFloat = 2.4 * fanAnglePerStop

    /// The glass block's frame — the rect a switched-to
    /// window grows out of, in the same coordinates the
    /// manager's parent uses (this view fills it).
    var highlightRect: CGRect { glassBlock.frame }

    private let glassBlock = UIView()
    private let glassRim = CAGradientLayer()
    private let glassRimRing = CAShapeLayer()
    private var glassBlockSize: CGFloat = 0
    private let nameChip = UIView()
    private let nameLabel = UILabel()
    private var itemViews: [UIView] = []
    private var lastNamedIndex = -1

    /// The current scroll position, in stop units: the
    /// fractional index sitting at the centre.
    private(set) var position: Double = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        // The lens is Weizhu's construction, verbatim
        // in spirit (Ann 2026-11-30, after two builds
        // of system glass read wrong on her device —
        // an effect view over the dimmed stage samples
        // mostly darkness and comes out flat): no
        // effect view at all, just a translucent white
        // fill, a gradient bright rim and a soft
        // shadow. That is what makes it read as a
        // liquid-glass magnifier on any backdrop, on
        // any system version.
        glassBlock.backgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.16)
                : UIColor.white.withAlphaComponent(0.26)
        }
        glassBlock.layer.shadowColor = UIColor.black.cgColor
        glassBlock.layer.shadowOpacity = 0.18
        glassBlock.layer.shadowRadius = 8
        glassBlock.layer.shadowOffset = CGSize(width: 0, height: 2)
        glassRim.colors = [UIColor.white.withAlphaComponent(0.9).cgColor,
                           UIColor.white.withAlphaComponent(0.2).cgColor]
        glassRim.startPoint = CGPoint(x: 0.5, y: 0)
        glassRim.endPoint = CGPoint(x: 0.5, y: 1)
        glassRimRing.fillColor = UIColor.clear.cgColor
        glassRimRing.strokeColor = UIColor.black.cgColor
        glassRimRing.lineWidth = 0.9
        glassRim.mask = glassRimRing
        glassBlock.layer.addSublayer(glassRim)
        addSubview(glassBlock)
        nameChip.backgroundColor = UIColor(white: 0, alpha: 0.45)
        nameChip.layer.cornerRadius = 8
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.textColor = .white
        nameChip.addSubview(nameLabel)
        addSubview(nameChip)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func rebuildItemViews() {
        itemViews.forEach { $0.removeFromSuperview() }
        itemViews = items.map { _ in
            let container = UIView()
            // The dock icons' own shadow.
            container.layer.shadowColor = UIColor.black.cgColor
            container.layer.shadowOpacity = 0.3
            container.layer.shadowRadius = 4
            container.layer.shadowOffset = CGSize(width: 0, height: 3)
            let imageView = UIImageView()
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.backgroundColor = UIColor.gray.withAlphaComponent(0.3)
            container.addSubview(imageView)
            addSubview(container)
            return container
        }
        // The lens lies OVER the icons, like a
        // magnifier over what it magnifies (Ann
        // 2026-11-30 — the under-icon pad of the
        // second build was not the lens she meant).
        // Only the name chip rides above it.
        bringSubviewToFront(glassBlock)
        bringSubviewToFront(nameChip)
        lastNamedIndex = -1
    }

    /// The summon's progress, driven by the finger's
    /// inward pull (Ann 2026-11-30: the reveal follows
    /// the finger, no timed animation may fight it):
    /// the ribbon fades and slides out of the edge as
    /// the pull grows, and the glass lens pops from
    /// 0.7 to full size across the same travel — the
    /// spring pop Weizhu's lens does on appearance,
    /// tied to the finger instead of a clock.
    private(set) var revealProgress: CGFloat = 0

    func setReveal(_ progress: CGFloat) {
        revealProgress = progress
        alpha = progress
        let tuck: CGFloat = 30 * (1 - progress)
        transform = CGAffineTransform(translationX: isOnRightSide ? tuck : -tuck, y: 0)
        let pop = 0.7 + 0.3 * progress
        glassBlock.transform = CGAffineTransform(scaleX: pop, y: pop)
    }

    func setIcon(_ icon: UIImage?, at index: Int) {
        guard items.indices.contains(index) else { return }
        items[index].icon = icon
        layoutItems(position: position)
    }

    /// Lay out every stop for a scroll position. Scale,
    /// fade and the arc's inward push are all smooth
    /// functions of the distance from the centre, so a
    /// drag reads as one continuous wave, never steps.
    func layoutItems(position newPosition: Double) {
        position = newPosition
        // The stops sit on a fan around the pill: the
        // pill's centre is the pivot, each stop one
        // radius out at 20° per stop, the centre stop
        // straight in toward the middle of the screen.
        // The radius is three quarters of the
        // pill-to-middle distance, so the fan sits a
        // quarter closer to the edge, and the centre
        // stop rides further out on its own push, so
        // its enlarged icon clears its neighbours.
        // The stops overlap like a stack of cards while
        // sliding, and the finger's travel per stop is
        // geared separately, in the manager; it is
        // longer than the fan's step on purpose.
        let fanRadius = Self.fanRadius(pivotX: pivot.x, width: bounds.width)
        let push = Self.selectedPush(radius: fanRadius, iconSize: iconSize)
        let maxIcon = iconSize * Self.selectedScale
        // The fan's apex: the centre stop's slot, one
        // radius straight in from the pill, plus its
        // outward push.
        let apex = CGPoint(
            x: isOnRightSide ? pivot.x - (fanRadius + push) : pivot.x + (fanRadius + push),
            y: pivot.y)
        for (index, container) in itemViews.enumerated() {
            let d = Double(index) - newPosition
            let scale = Self.scale(at: d)
            // The fade reaches two stops out, faintly:
            // sliding toward a far app is not blind —
            // the next-next stop ghosts through, so
            // the finger knows who is coming (Ann
            // 2026-11-30).
            let alpha = min(max(1.1 - 0.45 * abs(d), 0), 1)
            let angle = CGFloat(d) * Self.fanAnglePerStop
            let size = iconSize * CGFloat(scale)
            // The push rides on the stop's own radius and
            // fades to nothing one stop out, so the centre
            // stop clears its neighbours and the slide
            // stays smooth.
            let stopRadius = fanRadius + push * max(0, 1 - CGFloat(abs(d)))
            container.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            container.center = CGPoint(
                x: pivot.x + (isOnRightSide ? -stopRadius : stopRadius) * cos(angle),
                y: pivot.y + stopRadius * sin(angle))
            container.alpha = CGFloat(alpha)
            container.isHidden = alpha <= 0.01
            // Overlapping stops stack by closeness:
            // the nearer the centre, the higher the
            // card.
            container.layer.zPosition = -CGFloat(abs(d))
            if let imageView = container.subviews.first as? UIImageView {
                imageView.frame = container.bounds
                imageView.layer.cornerRadius = size * 0.2667
                imageView.image = items[index].icon
            }
        }
        // The lens pads the centre stop: the biggest
        // icon plus a margin all round, at the fan's
        // apex. Its corner is the icon's own
        // (0.2667 of size, the ratio every icon here
        // is cut with): the lens is the selected
        // icon's outline, scaled up (Ann 2026-11-30 —
        // Weizhu's rounder lens corner was borrowed
        // from a rectangular panel and never matched
        // an icon). The rim ring is re-cut only when
        // the size changes.
        let blockSize = maxIcon + 16
        glassBlock.bounds = CGRect(x: 0, y: 0, width: blockSize, height: blockSize)
        glassBlock.center = apex
        let radius = blockSize * 0.2667
        glassBlock.layer.cornerRadius = radius
        glassBlock.layer.cornerCurve = .continuous
        if glassBlockSize != blockSize {
            glassBlockSize = blockSize
            glassRim.frame = glassBlock.bounds
            glassRimRing.frame = glassBlock.bounds
            glassRimRing.path = UIBezierPath(
                roundedRect: glassBlock.bounds.insetBy(dx: 0.45, dy: 0.45),
                cornerRadius: max(radius - 0.45, 0)).cgPath
        }
        // The name follows the nearest stop, changing
        // only when the highlight steps.
        let nearest = Int(newPosition.rounded())
        if nearest != lastNamedIndex, items.indices.contains(nearest) {
            lastNamedIndex = nearest
            nameLabel.text = items[nearest].name
            nameLabel.sizeToFit()
            let chipWidth = nameLabel.bounds.width + 16
            let chipHeight: CGFloat = 26
            nameChip.bounds = CGRect(x: 0, y: 0, width: chipWidth, height: chipHeight)
            nameChip.center = CGPoint(
                x: isOnRightSide
                    ? glassBlock.frame.minX - 10 - chipWidth / 2
                    : glassBlock.frame.maxX + 10 + chipWidth / 2,
                y: pivot.y)
            nameLabel.center = CGPoint(x: chipWidth / 2, y: chipHeight / 2)
        }
    }
}
