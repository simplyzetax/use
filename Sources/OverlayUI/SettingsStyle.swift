import SwiftUI
import ActionDSL

extension Color {
    static func warm(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { style in
            let rgb = style.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static let panelBase = warm(0xF5F3F0, 0x141110)
    static let sideBase = warm(0xEEEAE6, 0x191513)
    static let groupBase = warm(0xFFFFFF, 0x201B19)
    static let softFill = warm(0xE2DDD7, 0x302926)
    static let rule = warm(0xDFDAD6, 0x3B3430)
    static let ink = warm(0x29211E, 0xF2E9E3)
    static let mutedInk = warm(0x72655E, 0xB6A69D)
    static let ember = warm(0xCA531A, 0xFF924C)
}

struct SettingsGroup<Content: View>: View {
    private let title: String?
    private let content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let title {
                Text(title).font(.system(size: 13, weight: .semibold))
                    .padding(.leading, 10).accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: 0) {
                Group(subviews: content) { items in
                    ForEach(items.indices, id: \.self) { i in
                        if i != items.startIndex { Rectangle().fill(Color.rule).frame(height: 0.6) }
                        items[i].padding(.vertical, 10).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                }
            }
            .padding(.horizontal, 14)
            .background(Color.groupBase, in: RoundedRectangle(cornerRadius: 13))
        }
    }
}

struct RowCaption: View {
    let title: String
    var detail: String?
    init(_ title: String, _ detail: String? = nil) {
        self.title = title
        self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).foregroundStyle(Color.ink)
            if let detail {
                Text(detail).font(.system(size: 12)).foregroundStyle(Color.mutedInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct SettingsButton: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12.5, weight: .medium))
            .padding(.horizontal, 13).frame(height: 27)
            .foregroundStyle(primary ? Color.warm(0xffffff, 0x2d1505) : Color.ink)
            .background(primary ? Color.ember : Color.softFill, in: Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.65 : 1) : 0.42)
    }
}

struct UseBadge: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(LinearGradient(colors: [.orange, .pink, .purple, .indigo], startPoint: .topTrailing, endPoint: .bottomLeading))
            .overlay {
                Image(systemName: "cursorarrow.rays").font(.system(size: 20, weight: .bold)).foregroundStyle(.white)
            }
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.18)))
            .frame(width: 36, height: 36).accessibilityHidden(true)
    }
}

/// Three miniature landscapes double as the speed selector.
struct SpeedArtwork: View {
    let speed: SpeedTier

    private var colors: [Color] {
        switch speed {
        case .fastest: [.init(red: 0.94, green: 0.19, blue: 0.32), .orange, .yellow]
        case .balanced: [.indigo, .init(red: 0.87, green: 0.47, blue: 0.86), .init(red: 1, green: 0.77, blue: 0.61)]
        case .careful: [.init(red: 0.04, green: 0.13, blue: 0.36), .blue, .mint]
        }
    }

    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let center = CGPoint(x: w * (speed == .fastest ? 0.68 : 0.5), y: h * (speed == .careful ? 0.33 : 0.55))
            let radius = h * (speed == .careful ? 0.115 : 0.20)
            let bounds = CGRect(origin: .zero, size: size)
            context.fill(Path(bounds), with: .linearGradient(Gradient(colors: colors), startPoint: .zero, endPoint: .init(x: 0, y: h * 0.82)))
            context.fill(Path(bounds), with: .radialGradient(Gradient(colors: [.white.opacity(0.45), .clear]), center: center, startRadius: radius, endRadius: h * 0.7))
            context.fill(Path(ellipseIn: CGRect(x: center.x-radius, y: center.y-radius, width: radius*2, height: radius*2)), with: .color(.white.opacity(0.95)))
            if speed == .careful {
                for i in 1...33 {
                    let x = w * CGFloat((i * 47) % 97)/97
                    let y = h * CGFloat((i * i * 7) % 53)/100
                    let d = i.isMultiple(of: 3) ? 1.65 : 0.9
                    context.fill(Path(ellipseIn: CGRect(x:x,y:y,width:d,height:d)), with: .color(.white.opacity(0.85)))
                }
            }
            let tint: Color = speed == .fastest ? .init(red:0.46,green:0.045,blue:0.16) :
                speed == .balanced ? .init(red:0.13,green:0.075,blue:0.34) : .init(red:0.02,green:0.10,blue:0.22)
            for layer in 0...3 {
                var ridge = Path()
                ridge.move(to: CGPoint(x: 0, y: h))
                for i in 0...100 {
                    let x = CGFloat(i)/100
                    let t = x * 7 + CGFloat(layer)*2.1
                    var y = 0.53 + 0.117 * CGFloat(layer) + 0.10 * sin(t) + 0.045 * cos(2.4*t)
                    if speed != .fastest { y += 0.14 * sin(x * .pi) - 0.13 * abs(cos(3.4*t)) / CGFloat(layer + 1) }
                    if speed == .careful { y -= CGFloat((i * 37 + layer) % 17) / 240 }
                    ridge.addLine(to: CGPoint(x:w*x, y:h*y))
                }
                ridge.addLine(to: CGPoint(x: w, y: h))
                ridge.closeSubpath()
                context.fill(ridge, with: .color(tint.opacity(0.28 + 0.16 * Double(layer))))
            }
            if speed == .fastest {
                for i in 0...4 {
                    let y = h * (0.26 + 0.06 * CGFloat(i))
                    context.fill(Path(roundedRect: CGRect(x:w * CGFloat((i * 5) % 9)/32,y:y,width:w * 0.23,height:1), cornerRadius: 1), with: .color(.white.opacity(0.48)))
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
    }
}

struct PreferencesToggle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.label
            Spacer(minLength: 0)
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
        .accessibilityElement(children: .combine)
    }
}
