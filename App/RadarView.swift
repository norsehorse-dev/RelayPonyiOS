//
//  RadarView.swift
//  RelayPony
//
//  The signature moment: concentric rings pulsing out from a broadcast core, shown on Receive while
//  the device is discoverable. It echoes the antenna in the app icon and gives the app one piece of
//  motion that is unmistakably RelayPony, while the rest of the interface stays still and minimal.
//

import SwiftUI

struct RadarView: View {
    var active: Bool

    @State private var animate = false

    var body: some View {
        ZStack {
            if active {
                ForEach(0..<3, id: \.self) { index in
                    Circle()
                        .stroke(Brand.gradient, lineWidth: 2)
                        .frame(width: 64, height: 64)
                        .scaleEffect(animate ? 3.0 : 1.0)
                        .opacity(animate ? 0.0 : 0.55)
                        .animation(
                            .easeOut(duration: 2.6)
                                .repeatForever(autoreverses: false)
                                .delay(Double(index) * 0.86),
                            value: animate
                        )
                }
            }

            Circle()
                .fill(active ? AnyShapeStyle(Brand.gradient) : AnyShapeStyle(Color(.systemGray4)))
                .frame(width: 64, height: 64)
                .overlay(
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(.white)
                )
        }
        .frame(maxWidth: .infinity)
        .frame(height: 200)
        .onAppear { animate = active }
        .onChange(of: active) { now in animate = now }
        .accessibilityHidden(true)
    }
}
