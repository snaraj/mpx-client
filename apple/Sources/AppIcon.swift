import SwiftUI

/// The icons people can choose. They share one drawing.
enum AppIcon: String, CaseIterable, Identifiable {
    case cobalt = "Cobalt", night = "Night", silver = "Silver"
    case graphite = "Graphite", amethyst = "Amethyst", ultraviolet = "Ultraviolet"
    var id: Self { self }

    /// The system has no name for the standard icon and knows the others by their file.
    var file: String? { self == .cobalt ? nil : rawValue }
    init(file: String?) { self = file.flatMap(Self.init) ?? .cobalt }

    // The same pixels without the icon background. Move only the notes.
    private static let layers = Dictionary(uniqueKeysWithValues: allCases.map { icon in
        let inks = colors[icon]?.split(separator: " ").compactMap { UInt32($0, radix: 16) } ?? []
        let paint = Dictionary(uniqueKeysWithValues: zip(letters, inks))
        let layers = [false, true].map { notes -> CGImage? in
            var rgba = [UInt8]()
            for letter in tile where letter != "\n" {
                if !"12345".contains(letter), "Nn".contains(letter) == notes, let c = paint[letter] {
                    rgba += [UInt8(c >> 16), UInt8(c >> 8 & 255), UInt8(c & 255), 255]
                } else { rgba += [0, 0, 0, 0] }
            }
            guard rgba.count == 36 * 36 * 4, let data = CGDataProvider(data: Data(rgba) as CFData),
                  let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            return CGImage(width: 36, height: 36, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 144,
                           space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                           provider: data, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
        return (icon, layers)
    })
    var wizard: CGImage? { Self.layers[self]?[0] }
    var notes: CGImage? { Self.layers[self]?[1] }

    /// The drawing, one pixel for each letter.
    var picture: CGImage? {
        let inks = colors[self]?.split(separator: " ").compactMap { UInt32($0, radix: 16) } ?? []
        let paint = Dictionary(uniqueKeysWithValues: zip(letters, inks))
        let pixels = tile.compactMap { paint[$0] }.flatMap { [UInt8($0 >> 16), UInt8($0 >> 8 & 255), UInt8($0 & 255)] }
        guard pixels.count == 36 * 36 * 3, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let data = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: 36, height: 36, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: 108, space: space,
                       bitmapInfo: [], provider: data, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// The icon in use, and where a choice goes. An iPhone shows it on the Home Screen, a Mac in the Dock.
@MainActor @Observable final class IconSystem {
    /// Everything the app draws reads this. The system is asked only at the start
    /// and after a refusal: while it shows its message about a change, it does not
    /// answer, and the whole app would stand still.
    private(set) var used: AppIcon
    @ObservationIgnored private let current: () -> String?
    @ObservationIgnored private let change: (String?) async throws -> Void

    init(current: @escaping () -> String?, change: @escaping (String?) async throws -> Void) {
        self.current = current
        self.change = change
        used = AppIcon(file: current())
    }

    /// Ask for an icon. After a refusal the one really in use stays.
    func choose(_ icon: AppIcon) async -> Bool {
        do { try await change(icon.file) } catch {
            used = AppIcon(file: current())
            return false
        }
        used = icon
        return true
    }

    static let device: IconSystem? = {
        #if os(iOS)
        let app = UIApplication.shared
        guard app.supportsAlternateIcons else { return nil }
        return IconSystem(current: { app.alternateIconName }, change: { try await app.setAlternateIconName($0) })
        #else
        // The Mac build is a bare program, so it brings its own picture and keeps the choice itself.
        let kept = UserDefaults.standard, key = "icon"
        let show = { (file: String?) in NSApplication.shared.applicationIconImage = AppIcon(file: file).dock }
        show(kept.string(forKey: key))
        return IconSystem(current: { kept.string(forKey: key) }, change: { kept.set($0, forKey: key); show($0) })
        #endif
    }()
}

#if os(macOS)
extension AppIcon {
    /// As wide and as round as other icons in the Dock.
    var dock: NSImage? {
        guard let picture else { return nil }
        return NSImage(size: NSSize(width: 512, height: 512), flipped: false) { box in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let tile = box.insetBy(dx: 49, dy: 49)
            NSBezierPath(roundedRect: tile, xRadius: 93, yRadius: 93).addClip()
            context.interpolationQuality = .none
            context.draw(picture, in: tile)
            return true
        }
    }
}
#endif

/// The icon in use beside the name of the app.
struct Brand: View {
    var icons = IconSystem.device
    @ScaledMetric(relativeTo: .title) private var side = 36.0

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: side * 2 / 9, style: .continuous)
        HStack(spacing: 10) {
            if let picture = (icons?.used ?? .cobalt).picture {
                Image(decorative: picture, scale: 1).resizable().interpolation(.none).frame(width: side, height: side)
                    .clipShape(shape).overlay { shape.strokeBorder(paper.opacity(0.2)) }
            }
            Text("MPX").font(.title.bold()).tracking(2)
        }
    }
}

struct AppSettings: View {
    let icons: IconSystem?
    var playing = false
    @ViewState private var changing = false
    @ViewState private var failed = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        VStack(spacing: 0) {
            SheetTitle(title: "Settings") { dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    DiagnosticsSettings(playing: playing)
                    if let icons {
                        Divider()
                        iconChoices(icons)
                    }
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.foregroundStyle(paper).background(ink).preferredColorScheme(.dark)
            .accessibilityAction(.escape) { dismiss() }
        #if os(macOS)
            .frame(minWidth: 350, minHeight: 420)
        #endif
    }

    @ViewBuilder private func iconChoices(_ icons: IconSystem) -> some View {
        Text("App icon").font(.headline).foregroundStyle(citrus).accessibilityAddTraits(.isHeader)
        let columns = dynamicType.isAccessibilitySize ? 1 : 3
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 18) {
            ForEach(AppIcon.allCases) { icon in choice(icon, icons) }
        }
        Text(failed ? "The icon did not change. Try again." : Self.place)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("icon.message")
    }

    #if os(iOS)
    private static let place = "Your choice appears on the Home Screen. Cobalt changes with light and dark icons. " +
        "The others look the same in both."
    #else
    private static let place = "The Dock shows your choice while MPX is open."
    #endif

    private func choice(_ icon: AppIcon, _ icons: IconSystem) -> some View {
        let chosen = icon == icons.used
        return Button { Task { await choose(icon) } } label: {
            VStack(spacing: 6) {
                if let picture = icon.picture {
                    Image(decorative: picture, scale: 1).resizable().interpolation(.none).frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(paper.opacity(0.2)) }
                        .padding(6)
                        .overlay {
                            if chosen { RoundedRectangle(cornerRadius: 21, style: .continuous).strokeBorder(citrus, lineWidth: 3) }
                        }
                }
                Text(icon.rawValue).font(.subheadline.weight(chosen ? .bold : .regular))
            }.frame(maxWidth: .infinity).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(changing)
            .accessibilityAddTraits(chosen ? .isSelected : [])
            .accessibilityIdentifier("icon." + icon.rawValue)
    }

    private func choose(_ icon: AppIcon) async {
        guard let icons, !changing, icon != icons.used else { return }
        changing = true
        failed = await !icons.choose(icon)
        changing = false
    }
}

// The same letters and colors as in docs/icon of MPX. 1 to 5 are the sky.
private let letters = "54321qHhdYBbWwvuMmSsKRrPpENn"
private let colors: [AppIcon: String] = [
    .cobalt: "eef4ff d5e1fa 9fb2dd 7f96cb 6c84bd 6389ff 345cf0 2a43c4 1f2b86 9db4ee 16224a 0e1735 f4f0e8 c2c7e0 98a1cc 5868ab ffffff cdd5f1 dc9c73 a9614b 16204a dfe8ff 7386c2 33417a 1d284f ff8a3c 16224a 43579f",
    .night: "12172b 0d1122 0a0e1c 080b17 060811 86a3ff 4f7bff 3859d2 22388f ffffff dfe8ff 9fb2dd f4f0e8 c2c7e0 8e97c6 c2c7e0 ffffff cdd5f1 e2a57d a9614b 3a4883 eef4ff 93a4dc 5868ab 36426f ff8a3c ffffff b4c4f4",
    .silver: "8a8b92 7d7e85 6e6f76 5f6067 51525a e6e7eb bcbdc4 5f6067 4a4b52 ffffff f6f6f9 d4d5da f6f6f9 c6c7cd 9b9ca3 404147 ffffff d4d5da 9b9ca3 51525a 404147 ffffff e6e7eb bcbdc4 404147 ffffff ffffff d4d5da",
    .graphite: "3d3d41 343438 2b2b2e 222225 1a1a1c b9bac0 8b8c92 606167 47484d ffffff e6e6ea b9bac0 f2f2f4 b9bac0 8b8c92 75767c ffffff d0d1d6 a0a1a7 606167 525359 ffffff b9bac0 75767c 525359 ffffff ffffff b9bac0",
    .amethyst: "8c7be2 7c6ad7 6c59c8 5b48b4 4b399e dad1fe ae9cf6 4b399e 35277c ffffff f6f2ff cbbff8 f6f2ff cbbff8 9c8ae8 3f2f8a ffffff dad1fe 9c8ae8 5b48b4 35277c ffffff dad1fe ae9cf6 35277c ffffff ffffff cbbff8",
    .ultraviolet: "2c2440 251e35 1e192b 181422 120f19 9a7bff 7352ea 5843b6 3a2880 ece5ff cbbbff 9f89ef cbbbff 9f89ef 7a63d0 5843b6 ece5ff b5a1fa 8a70ec 4d3a99 4d3a99 ece5ff 9f89ef 6f58cf 4d3a99 ece5ff cbbbff 8a70ec"
]
private let tile = """
444444444445455555555555555555555555
444444444444545555555555555555555555
444444444444444445455555555555555555
444444444444444454545555555N55555555
444444444444444444444445455NN5555555
4444444444HH444444444454545NNN555555
344444444qHHHH4444444444444NnNN55555
43444444ddHHHhhh44444444444N54N45555
333334344dHqHHHh44444444444N44N44545
333333434HHqqHHhd4444444444N4Nn44454
333333333qqqHHHhhh444444NNNN44444444
33333333HHHqqHHHHh44444NNNNN44444444
33333333qqqqqHHHhhd4444NNNNn44444444
33333333qqHHHHHHhhd44444NNn444444444
3333333HqqqHHHHHhhd3343444444N444444
333333BYYBBBBBbbbbbHHHH344444NN44444
233HHHHHBBBBBBbbbbHHHHHh33343Nn44444
323333qqHHHHHHHHHHHHHHh333334N444444
222323uWWWhhhhhhhhhhhd33333NNN343434
222232uWWWwWWwSSSSsWwu33333NNn334343
22222uWWWwWWWwSSSSsMMwu3333333333333
22222uWWwWWWwMMSSsMMMmu3333333333333
22222uWWwWMMMMMMsMMMMmu33PEEp3333333
222222uWwMMMMMMMmKMMmu333PPPPp333333
222222uWwwMMMMmmwWKKmu233rPPPp333333
2222222uwWwmmmwWwWvKKR323rPPPp333333
2222222uuWwWwWwWwWvu22PP2PPPPp333333
222222222uuWwWwWwWvu222PPPPPpp333333
1112122222uWuWwWwWu222222pppp2232333
1111212222uuuWwWuuu22222222222223233
111111121212uWuWu2222222222222222222
111111112121uuuWu2222222222222222222
111111111111121u12222222222222222222
111111111111112121222222222222222222
111111111111111111121222222222222222
111111111111111111112122222222222222
"""
