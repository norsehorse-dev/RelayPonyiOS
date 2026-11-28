//
//  Brand.swift
//  RelayPony
//
//  The visual identity shared across the app: the signal-violet to transfer-cyan gradient that
//  carries the Pony-family look, used as a deliberate accent on the few moments that matter (the
//  radar and the primary actions) rather than spread across the chrome. Everything else stays
//  native and quiet so the gradient reads as a signal.
//

import SwiftUI
import UIKit

enum Brand {
    static let violet = Color(red: 0x5A / 255, green: 0x4F / 255, blue: 0xE0 / 255)
    static let cyan = Color(red: 0x1E / 255, green: 0x97 / 255, blue: 0xA8 / 255)

    static let gradient = LinearGradient(
        colors: [violet, cyan],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let horizontalGradient = LinearGradient(
        colors: [violet, cyan],
        startPoint: .leading,
        endPoint: .trailing
    )
}

/// A glanceable trust marker: a filled violet shield when paired, an outline gray shield when not.
struct TrustBadge: View {
    let paired: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(paired ? Brand.violet.opacity(0.15) : Color(.systemGray5))
            Image(systemName: paired ? "checkmark.shield.fill" : "shield")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(paired ? AnyShapeStyle(Brand.violet) : AnyShapeStyle(.secondary))
        }
        .frame(width: 32, height: 32)
    }
}

/// The primary call to action, carrying the brand gradient. Used sparingly: the send button and the
/// pair-confirm button.
struct GradientButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .background(Brand.horizontalGradient, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .opacity(configuration.isPressed ? 0.85 : 1)
            .scaleEffect(configuration.isPressed ? 0.99 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// A small round file-type glyph for the Files list.
struct FileGlyph: View {
    let systemName: String

    var body: some View {
        ZStack {
            Circle().fill(Brand.cyan.opacity(0.14))
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Brand.cyan)
        }
        .frame(width: 32, height: 32)
    }
}

/// A centered empty state: symbol, title, and a line of explanation. Kept here so the look is shared
/// and the app stays compatible with iOS 16.
struct EmptyState: View {
    let title: String
    let systemImage: String
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 42))
                .foregroundStyle(.secondary)
            Text(LocalizedStringKey(title)).font(.headline)
            if !message.isEmpty {
                Text(LocalizedStringKey(message))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

/// Light wrapper for success haptics, so views can call it without importing UIKit themselves.
enum Haptics {
    static func success() {
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)
    }
}
