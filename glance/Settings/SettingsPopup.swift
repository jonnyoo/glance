//
//  SettingsPopup.swift
//  glance
//
//  A centred card that scales up over the whole Settings window while
//  everything behind it — header and tab bar included — fades out.
//
//  A page presents one with `.settingsPopup(isPresented:content:)`; the
//  content travels up as a preference and `SettingsWindowView` draws it above
//  the pager (see `SettingsPopupHost`). That keeps the card's content owned
//  by the page — its own state and bindings — while letting it sit above
//  window chrome a page could never reach on its own.
//

import SwiftUI

/// What a page wants shown: its content, and how to close it.
struct SettingsPopupContent {
    let dismiss: () -> Void
    let view: AnyView
}

/// Carries the live popup content up to the window. Deliberately not
/// Equatable, so the card always redraws with the page's latest state.
struct SettingsPopupKey: PreferenceKey {
    static var defaultValue: SettingsPopupContent? { nil }
    static func reduce(value: inout SettingsPopupContent?, nextValue: () -> SettingsPopupContent?) {
        value = value ?? nextValue()
    }
}

/// Whether any page is showing a popup — fades the window content and locks
/// the pager's swipe while it's up.
struct SettingsPopupActiveKey: PreferenceKey {
    static var defaultValue: Bool { false }
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

extension View {
    /// Shows `content` in a centred card over the Settings window while
    /// `isPresented` is true. Open it inside
    /// `withAnimation(SettingsMetrics.popupAnimation)` so it scales up;
    /// closing from the card (outside click, Esc, close button) animates
    /// on its own.
    func settingsPopup<Content: View>(
        isPresented: Binding<Bool>,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let shown = isPresented.wrappedValue
        return self
            .preference(
                key: SettingsPopupKey.self,
                value: shown
                    ? SettingsPopupContent(
                        dismiss: {
                            withAnimation(SettingsMetrics.popupAnimation) { isPresented.wrappedValue = false }
                        },
                        view: AnyView(content())
                    )
                    : nil
            )
            .preference(key: SettingsPopupActiveKey.self, value: shown)
    }
}

/// Drawn by `SettingsWindowView` over the (faded-out) window content.
struct SettingsPopupHost: View {
    let popup: SettingsPopupContent?

    var body: some View {
        ZStack {
            if let popup {
                // Invisible: catches clicks around the card and closes the
                // popup, like clicking outside a sheet.
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(perform: popup.dismiss)

                card(popup)
                    .transition(PopupCardTransition())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
    }

    private func card(_ popup: SettingsPopupContent) -> some View {
        let shape = RoundedRectangle(cornerRadius: SettingsMetrics.popupCornerRadius, style: .continuous)
        return popup.view
            .frame(width: SettingsMetrics.popupWidth)
            .padding(SettingsMetrics.popupPadding)
            // Same translucent fill and hairline border as a SettingsRow.
            .background(shape.fill(SettingsMetrics.rowColor))
            .overlay(shape.strokeBorder(SettingsMetrics.rowBorder, lineWidth: SettingsMetrics.rowBorderWidth))
            .overlay(alignment: .topTrailing) {
                Button(action: popup.dismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(SettingsMetrics.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(SettingsMetrics.pickerPillFill))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(12)
                .help("Cancel")
                .accessibilityLabel("Cancel")
            }
            // Esc closes it from anywhere in the card (the name field included).
            .onExitCommand(perform: popup.dismiss)
    }
}

/// The card scales up from slightly smaller while sharpening from a blur and
/// fading in — and reverses all three on the way out.
private struct PopupCardTransition: Transition {
    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .scaleEffect(phase.isIdentity ? 1 : SettingsMetrics.popupInitialScale)
            .blur(radius: phase.isIdentity ? 0 : SettingsMetrics.popupEntranceBlur)
            .opacity(phase.isIdentity ? 1 : 0)
    }
}
