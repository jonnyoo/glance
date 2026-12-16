//
//  PlacesNoticeView.swift
//  glance
//
//  The lock-screen notice while Places has Glance paused. Same layout as `MinimalUnlockView` — [ mark ][ gap ][ icon ] —
//  with the Glance mark in place of the lock and a location arrow in place of the scan video. The arrow crosses itself
//  out (SF Symbols' magic replace draws the slash in) once the panel has opened.
//

import SwiftUI

struct PlacesNoticeView: View {
    /// Flipped by the caller shortly after each expansion, so the slash animates in every time the notice shows.
    let isCrossedOut: Bool
    let edgeInset: CGFloat
    var iconSize: CGFloat = NotchGeometry.minimalLockIconSize
    var slotWidth: CGFloat = NotchGeometry.minimalMediaWidth

    var body: some View {
        HStack(spacing: 0) {
            Image("MenuBarIcon")
                .renderingMode(.template)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(height: iconSize + 2)
                .foregroundStyle(GlanceTheme.textPrimary)
                .frame(width: slotWidth)
                .padding(.leading, 2)

            Spacer(minLength: 0)

            Image(systemName: isCrossedOut ? "location.slash.fill" : "location.fill")
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(GlanceTheme.textPrimary)
                // Explicit `.animation`: the flip isn't made inside an animation transaction.
                .contentTransition(.symbolEffect(.replace.magic(fallback: .replace)))
                .animation(.smooth(duration: NotchGeometry.minimalLockAnimationDuration), value: isCrossedOut)
                .frame(width: slotWidth)
        }
        .padding(.horizontal, edgeInset)
    }
}
