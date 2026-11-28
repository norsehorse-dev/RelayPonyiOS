//
//  OnboardingView.swift
//  RelayPony
//
//  First-run flow, matching the RelayPony Android onboarding and the rest of the Pony family: a
//  paged intro that ends with the user holding something real (their pairing QR). Five steps:
//  Welcome, Language, How it works, Your device, Permissions. The language choice is stored so it
//  lays the rails for localization even though only English is live today. Gated by a stored flag in
//  RelayPonyApp and replayable from Settings.
//

import SwiftUI

struct OnboardingView: View {
    @ObservedObject var service: TransferService
    let onFinish: () -> Void

    @EnvironmentObject private var i18n: LocalizationManager
    @SceneStorage("ob_page") private var page = 0

    private let pageCount = 5

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Brand.violet.opacity(0.12), Brand.cyan.opacity(0.10)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 12) {
                TabView(selection: $page) {
                    WelcomePage().tag(0)
                    LanguagePage().tag(1)
                    HowItWorksPage().tag(2)
                    DevicePage(service: service).tag(3)
                    PermissionsPage().tag(4)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .animation(.easeInOut(duration: 0.3), value: page)

                HStack(spacing: 8) {
                    ForEach(0..<pageCount, id: \.self) { index in
                        Capsule()
                            .fill(index == page ? AnyShapeStyle(Brand.gradient) : AnyShapeStyle(Color(.systemGray4)))
                            .frame(width: index == page ? 22 : 8, height: 8)
                            .animation(.easeInOut, value: page)
                    }
                }

                Button {
                    if page < pageCount - 1 {
                        withAnimation { page += 1 }
                    } else {
                        onFinish()
                    }
                } label: {
                    Text(LocalizedStringKey(page < pageCount - 1 ? "Next" : "Get started"))
                }
                .buttonStyle(GradientButtonStyle())
                .padding(.horizontal, 24)

                Button {
                    if page > 0 {
                        withAnimation { page -= 1 }
                    } else {
                        onFinish()
                    }
                } label: {
                    Text(LocalizedStringKey(page > 0 ? "Back" : "Skip"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.bottom, 6)
            }
        }
    }
}

private struct WelcomePage: View {
    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            ZStack {
                Circle().fill(Brand.gradient).frame(width: 110, height: 110)
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 48, weight: .semibold))
                    .foregroundStyle(.white)
            }
            Text("RelayPony").font(.largeTitle.bold())
            Text("Send files straight from one phone to another. Encrypted end to end. No cloud, no account.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
        }
    }
}

private struct LanguagePage: View {
    @EnvironmentObject private var i18n: LocalizationManager

    private let languages: [(code: String, label: String)] = [
        ("en", "English"),
        ("es", "Español"),
        ("de", "Deutsch"),
        ("fr", "Français"),
        ("ja", "日本語"),
        ("pt-BR", "Português (BR)"),
        ("hi", "हिन्दी"),
    ]

    var body: some View {
        VStack(spacing: 12) {
            Text("Choose your language").font(.title2.bold())
            Text("You can change this anytime in Settings.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(languages, id: \.code) { entry in
                        let selected = i18n.selection == entry.code
                        HStack {
                            Text(entry.label).foregroundStyle(.primary)
                            Spacer()
                            if selected {
                                Image(systemName: "checkmark").foregroundStyle(Brand.violet)
                            }
                        }
                        .padding(14)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(Rectangle())
                        .onTapGesture { i18n.selection = entry.code }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 4)
            }
        }
        .padding(.top, 24)
    }
}

private struct HowItWorksPage: View {
    @State private var progress: CGFloat = 0
    @State private var delivered = false

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Text("How it works").font(.title2.bold())
            Text("Files travel directly between the two phones, encrypted the whole way. Pair once by scanning a QR code, then send any time.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            GeometryReader { geo in
                let track = max(geo.size.width - 56, 0)
                ZStack(alignment: .leading) {
                    HStack {
                        PhoneGlyph()
                        Spacer()
                        PhoneGlyph()
                    }
                    ZStack {
                        Circle().fill(Brand.gradient).frame(width: 40, height: 40)
                        Image(systemName: delivered ? "checkmark" : "lock.fill")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .offset(x: 8 + track * progress)
                }
                .frame(height: 72)
            }
            .frame(height: 72)
            .padding(.horizontal, 24)

            Button(delivered ? "Send again" : "Send a demo") { runDemo() }
                .buttonStyle(.bordered)
                .tint(Brand.violet)

            Text(LocalizedStringKey(delivered ? "Delivered, encrypted." : " "))
                .font(.subheadline)
                .foregroundStyle(Brand.cyan)
            Spacer()
        }
    }

    private func runDemo() {
        delivered = false
        progress = 0
        withAnimation(.easeInOut(duration: 1.2)) { progress = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { delivered = true }
    }
}

private struct PhoneGlyph: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(Color(.systemGray6))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color(.systemGray3), lineWidth: 2)
            )
            .frame(width: 40, height: 72)
    }
}

private struct DevicePage: View {
    @ObservedObject var service: TransferService

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Text("You're set up").font(.title2.bold())
            Text("To pair with another device, tap the pair icon at the top of any screen. Pair once and you can send to each other any time.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            // 4.0 pairs from the pair icon (a fresh, single-use QR each time), so onboarding points
            // at the icon instead of showing a code here.
            Image(systemName: "qrcode")
                .font(.system(size: 88, weight: .regular))
                .foregroundStyle(Brand.violet)
                .padding(24)
            Text("This device: \(service.myDeviceName)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 24)
            Spacer()
        }
    }
}

private struct PermissionsPage: View {
    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            Text("A few permissions").font(.title2.bold())
            Text("RelayPony asks for these only when you use the feature that needs them:")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            PermissionRow(icon: "camera.fill", title: "Camera", detail: "To scan a device's pairing code.")
            PermissionRow(icon: "wifi", title: "Local network", detail: "To find nearby devices and send files directly.")
            Spacer()
        }
        .padding(.horizontal, 24)
    }
}

private struct PermissionRow: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(Brand.violet)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(LocalizedStringKey(title)).font(.body.weight(.medium))
                Text(LocalizedStringKey(detail)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}
