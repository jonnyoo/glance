//
//  SettingsWindowView.swift
//  glance
//
//  Root layout: one `.sidebar` material behind the whole window, the
//  pager (see SettingsPager) sliding pages beneath a transparent header
//  (traffic lights and the session lock button) and a floating tab bar
//  pinned to the bottom.
//

import AppKit
import SwiftUI

/// A closure `onPreferenceChange` can actually consume — that API requires
/// `Value: Equatable`, which a bare closure can never be. Equality is by
/// identity (a fresh `id` per instance), so this is deliberately never
/// equal to a previous instance.
struct HeaderAction: Equatable {
    private let id = UUID()
    let perform: () -> Void

    static func == (lhs: HeaderAction, rhs: HeaderAction) -> Bool { lhs.id == rhs.id }
}

/// Lets one page (today, only Camera's "Refresh camera list") publish a
/// trailing action into the shared header without the header needing
/// to know that page's state. Switching away resolves back to `defaultValue`.
struct HeaderTrailingActionKey: PreferenceKey {
    static var defaultValue: HeaderAction? { nil }
    static func reduce(value: inout HeaderAction?, nextValue: () -> HeaderAction?) {
        value = nextValue() ?? value
    }
}

struct SettingsWindowView: View {
    let environment: AppEnvironment
    @State private var pager = SettingsPagerModel()
    @State private var headerTrailingAction: HeaderAction?
    /// A page's popup is up (see SettingsPopup): fades the window out behind it.
    @State private var isPopupShown = false
    @Environment(\.dismissWindow) private var dismissWindow

    /// Defense-in-depth, not the primary gate: Settings is `.suppressed` at
    /// launch and `AppDelegate.revealSettingsWindow()` refuses to open it
    /// while onboarding is incomplete. A real user should never hit this
    /// branch, only a blank frame before `dismissWindow` closes it.
    var body: some View {
        if GlanceSettings.shared.hasCompletedOnboarding {
            settingsContent
        } else {
            Color.clear
                .onAppear { dismissWindow(id: "settings") }
        }
    }

    private var settingsContent: some View {
        ZStack {
            VisualEffectView()
            SettingsMetrics.windowTintColor
            contentPage
                // Everything — pages, header, tab bar — blurs and fades away
                // behind a page's popup, leaving it alone on the window's glass.
                .blur(radius: isPopupShown ? SettingsMetrics.popupBackdropBlur : 0)
                .opacity(isPopupShown ? SettingsMetrics.popupBackdropOpacity : 1)
                .allowsHitTesting(!isPopupShown)
                .overlayPreferenceValue(SettingsPopupKey.self) { popup in
                    SettingsPopupHost(popup: popup)
                }
                .onPreferenceChange(SettingsPopupActiveKey.self) { shown in
                    pager.isLocked = shown
                    withAnimation(SettingsMetrics.popupAnimation) { isPopupShown = shown }
                }
        }
        // No `.clipShape`, manual stroke, or `.shadow` on the outer window —
        // deliberately: the window keeps its native background (see
        // WindowConfiguringView), so AppKit masks it to the real macOS
        // corner and draws its own edge highlight and shadow for free.
        //
        // Fills whatever size the window is (set once by
        // WindowConfiguringView) — a fixed size here combined with
        // content-size resizability made SwiftUI keep re-adding a titlebar
        // band to the window height.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .background(WindowConfigurator())
        // Cascades to every native control so nothing falls back to the
        // system accent. Only takes effect because the window can become
        // key; see WindowConfiguringView.configure.
        .tint(GlanceTheme.accent)
        // `Window` is a singleton scene — closing it only orders the
        // NSWindow out, keeping `@State` alive, so without this the pager
        // would remember the last tab instead of resetting to General.
        .onDisappear { pager.reset(to: .general) }
        // Warms the camera list off the main thread, so the Camera page's
        // pickers already know device names when it first slides in.
        .task { _ = await CameraDeviceCatalog.loadAvailableDevices() }
        .onChange(of: environment.isDebugSectionRevealed, initial: true) { _, revealed in
            pager.setTabs(SettingsTab.visibleTabs(includingDebug: revealed))
        }
        // Watches the whole window's trackpad scrolls, so a horizontal
        // two-finger swipe drives the pager from anywhere — header, page
        // content, or tab bar — without competing with buttons or vertical
        // scrolling the way a SwiftUI `DragGesture` would.
        .background(SettingsPagerGestureRecognizer(model: pager))
    }

    /// The header and tab bar float over the pages as overlays so scrolled
    /// rows pass underneath them rather than being pushed aside, and so they
    /// stay put while pages slide beneath.
    private var contentPage: some View {
        SettingsPagerStage(model: pager) { tab in
            SettingsPageScroll(tab: tab, environment: environment)
        }
        .overlay(alignment: .top) {
            // Pages fade and blur themselves as they scroll beneath this
            // (see ScrollEdgeEffect), so the header needs no backdrop.
            header
        }
        .overlay(alignment: .bottom) {
            SettingsPagerTabBar(
                pager: pager,
                isDebugSectionRevealed: environment.isDebugSectionRevealed
            )
            .padding(.bottom, SettingsMetrics.tabBarBottomInset)
        }
        // Topmost, so the spat-out icons fly over everything — see
        // SettingsEasterEgg. Never hit-testable.
        .overlay { SettingsEasterEggLayer(pager: pager) }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onPreferenceChange(HeaderTrailingActionKey.self) { headerTrailingAction = $0 }
    }

    /// Leading side stays empty — the window's real traffic lights are drawn
    /// there by AppKit (see WindowConfiguringView). No background of its
    /// own; page content dissolves beneath it instead (see ScrollEdgeEffect).
    private var header: some View {
        HStack(spacing: 8) {
            Spacer()

            if let headerTrailingAction {
                Button(action: headerTrailingAction.perform) {
                    Image(systemName: "arrow.trianglehead.clockwise.rotate.90")
                        .font(.system(size: 13))
                        .foregroundStyle(SettingsMetrics.textPrimary)
                        .frame(width: SettingsMetrics.headerButtonHeight, height: SettingsMetrics.headerButtonHeight)
                        .background(Circle().fill(SettingsMetrics.rowColor))
                        .overlay(
                            Circle()
                                .strokeBorder(SettingsMetrics.rowBorder, lineWidth: SettingsMetrics.rowBorderWidth)
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Refresh camera list")
                // Ownership of the header hands over mid-swipe; fade rather
                // than pop as the Camera page becomes (or stops being) dominant.
                .transition(.opacity)
            }

            // Only while Places is on — there's nothing to report otherwise.
            if environment.placesMonitor.gate != .notRequired {
                PlacesHeaderButton(placesMonitor: environment.placesMonitor) {
                    pager.select(.places)
                }
                .transition(.opacity)
            }

            SessionLockButton(pocController: environment.pocController)
        }
        .animation(SettingsMetrics.stateTransitionAnimation, value: environment.placesMonitor.gate == .notRequired)
        .animation(.easeOut(duration: 0.18), value: headerTrailingAction == nil)
        .padding(.horizontal, SettingsMetrics.contentHorizontalPadding)
        .frame(height: SettingsMetrics.headerHeight)
    }
}

/// Reads the pager's live state in its own body, so only the tab bar — not
/// the whole window — re-renders on every frame of a swipe.
private struct SettingsPagerTabBar: View {
    let pager: SettingsPagerModel
    let isDebugSectionRevealed: Bool

    var body: some View {
        SettingsTabBar(
            tabs: SettingsTab.visibleTabs(includingDebug: isDebugSectionRevealed),
            current: pager.current,
            incoming: pager.incoming,
            progress: pager.progress,
            overscroll: pager.edgeOverscroll,
            onSelect: { pager.select($0) }
        )
    }
}

/// One page in its own vertical scroll view. Each page scrolls
/// independently, so the incoming page arrives at its top while the
/// outgoing one keeps its scroll position until it leaves.
///
/// Its inputs are just the tab and a stable environment reference, so
/// SwiftUI skips re-evaluating page bodies while the pager re-renders
/// positions every frame.
private struct SettingsPageScroll: View {
    let tab: SettingsTab
    let environment: AppEnvironment
    /// Set by a page via `SettingsLightSweepKey` (Places' "Turn on" intro).
    @State private var showsLightSweep = false

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            pageBody
                .padding(.horizontal, SettingsMetrics.contentHorizontalPadding)
                .padding(.top, SettingsMetrics.headerHeight + 4)
                .padding(.bottom, SettingsMetrics.pageBottomInset)
                // Without an explicit top alignment the scroll view
                // centers short pages vertically, leaving a large gap
                // between the header and the first row.
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        // Fixed to the viewport, so rows dissolve as they scroll under the
        // header or the tab bar; rows also blur themselves via `scrollEdgeBlur()`.
        .mask { ScrollEdgeFeatherMask() }
        // Behind the scroll view and outside its edge fade, pinned to the
        // window's bottom rather than scrolling with the content. Only built
        // while asked for, so it costs nothing on every other page/state.
        .background {
            if showsLightSweep {
                SettingsLightSweep()
                    .transition(.opacity)
            }
        }
        .onPreferenceChange(SettingsLightSweepKey.self) { shows in
            withAnimation(SettingsMetrics.stateTransitionAnimation) { showsLightSweep = shows }
        }
    }

    @ViewBuilder
    private var pageBody: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.rowSpacing) {
            switch tab {
            case .general:
                GeneralSettingsPage(
                    coordinator: environment.faceUnlockCoordinator,
                    pocController: environment.pocController,
                    permissionMonitor: environment.permissionMonitor
                )
            case .yourFace:
                YourFaceSettingsPage(environment: environment)
            case .password:
                PasswordSettingsPage(pocController: environment.pocController)
            case .camera:
                CameraSettingsPage(pocController: environment.pocController)
            case .recognition:
                RecognitionSettingsPage(
                    coordinator: environment.faceUnlockCoordinator,
                    pocController: environment.pocController
                )
            case .places:
                PlacesSettingsPage(placesMonitor: environment.placesMonitor, pocController: environment.pocController)
            case .about:
                AboutSettingsPage(updater: environment.updater, environment: environment)
            case .debugFaceLab:
                LazyFaceLabPage()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Face Lab is deliberately hidden behind a debug gesture, so keeping its
/// Core ML pipeline alive for the app's entire background lifetime wastes a
/// substantial amount of memory. Create it only when that tab is selected and
/// release it again as soon as the user leaves.
private struct LazyFaceLabPage: View {
    @State private var controller: FaceLabController?

    var body: some View {
        Group {
            if let controller {
                FaceLabView(controller: controller)
            } else {
                ProgressView("Loading Face Lab…")
                    .frame(maxWidth: .infinity, minHeight: SettingsMetrics.emptyStateMinHeight)
                    .task {
                        // Yield once so the loading state can draw before Core ML
                        // initializes its model and Neural Engine resources.
                        await Task.yield()
                        guard !Task.isCancelled, controller == nil else { return }
                        controller = FaceLabController()
                    }
            }
        }
        .onDisappear {
            controller?.stop()
            controller = nil
        }
    }
}
