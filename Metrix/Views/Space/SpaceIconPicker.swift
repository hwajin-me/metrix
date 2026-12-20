// SpaceIconPicker.swift
// Metrix
//
// SPDX-License-Identifier: Apache-2.0

import SwiftUI

/// Makes a picture for a space out of a symbol and a colour. Matrix knows
/// pictures only, so the icon is drawn once and uploaded as one: every other
/// app shows it as well.
struct SpaceIconPicker: View {
    /// Called with the PNG of the chosen icon.
    let onChoose: (Data) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var symbol = SpaceIconPicker.symbols[0]
    @State private var color = SpaceIconPicker.colors[0]

    static let symbols = [
        "house.fill", "person.2.fill", "person.3.fill", "briefcase.fill", "building.2.fill", "graduationcap.fill",
        "message.fill", "bubble.left.and.bubble.right.fill", "phone.fill", "envelope.fill", "megaphone.fill", "bell.fill",
        "star.fill", "heart.fill", "bolt.fill", "flame.fill", "leaf.fill", "globe",
        "gamecontroller.fill", "music.note", "film.fill", "book.fill", "paintpalette.fill", "camera.fill",
        "hammer.fill", "wrench.and.screwdriver.fill", "chevron.left.forwardslash.chevron.right", "terminal.fill",
        "server.rack", "cpu.fill",
        "cart.fill", "creditcard.fill", "chart.bar.fill", "airplane", "car.fill", "fork.knife",
        "pawprint.fill", "figure.run", "cross.case.fill", "lock.fill", "key.fill", "sparkles",
    ]

    static let colors: [Color] = [.blue, .indigo, .purple, .pink, .red, .orange, .yellow, .green, .mint, .teal, .cyan, .brown, .gray]

    var body: some View {
        SheetStack(
            title: "Choose Icon",
            action: SheetAction(title: "Use Icon") {
                if let data = Self.png(symbol: symbol, color: color) { onChoose(data) }
                dismiss()
            }
        ) {
            ScrollView {
                VStack(spacing: 20) {
                    SpaceIcon(symbol: symbol, color: color)
                        .frame(width: 96, height: 96)
                        .clipShape(.rect(cornerRadius: 96 * 0.28, style: .continuous))
                        .shadow(color: color.opacity(0.35), radius: 12, y: 6)
                        .padding(.top, 8)
                        .accessibilityHidden(true)

                    ScrollView(.horizontal) {
                        HStack(spacing: 10) {
                            ForEach(Self.colors, id: \.self) { option in
                                Button { color = option } label: {
                                    Circle().fill(option.gradient)
                                        .frame(width: 28, height: 28)
                                        .padding(3)
                                        .overlay { Circle().strokeBorder(.primary, lineWidth: option == color ? 2 : 0) }
                                        .frame(width: 44, height: 44)
                                        .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(option.description)
                                .accessibilityAddTraits(option == color ? .isSelected : [])
                            }
                        }
                        .padding(.horizontal)
                    }
                    .scrollIndicators(.hidden)

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 10)], spacing: 10) {
                        ForEach(Self.symbols, id: \.self) { option in
                            Button { symbol = option } label: {
                                Image(systemName: option)
                                    .font(.title3)
                                    .frame(width: 44, height: 44)
                                    .foregroundStyle(option == symbol ? AnyShapeStyle(SpaceIcon.foreground(color)) : AnyShapeStyle(.primary))
                                    .background(
                                        option == symbol ? AnyShapeStyle(color.gradient) : AnyShapeStyle(.fill.tertiary),
                                        in: .rect(cornerRadius: Radius.medium, style: .continuous)
                                    )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(option.replacingOccurrences(of: ".fill", with: "").replacingOccurrences(of: ".", with: " "))
                            .accessibilityAddTraits(option == symbol ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal)
                }
                .padding(.bottom)
            }
        }
        .sheetFrame(width: 420, height: 520)
    }

    /// The icon as a square picture of 512 pixels.
    static func png(symbol: String, color: Color) -> Data? {
        let renderer = ImageRenderer(content: SpaceIcon(symbol: symbol, color: color).frame(width: 256, height: 256))
        renderer.scale = 2
        #if os(macOS)
        guard let image = renderer.cgImage else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        #else
        return renderer.uiImage?.pngData()
        #endif
    }
}

/// A symbol on its colour, filling whatever frame it is given.
private struct SpaceIcon: View {
    static func foreground(_ color: Color) -> Color {
        [.yellow, .mint, .orange, .cyan, .green, .teal].contains(color) ? .black : .white
    }

    let symbol: String
    let color: Color

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Rectangle().fill(color.gradient)
                Image(systemName: symbol)
                    .font(.system(size: proxy.size.width * 0.46, weight: .semibold))
                    .foregroundStyle(Self.foreground(color))
            }
        }
    }
}
