import AppKit
import CoreText
import os
import SwiftUI

enum MascotState: String, CaseIterable {
    case idle, recording, transcribing, warning
}

/// Tokens from DESIGN.md › Colour. Moss does every interactive job; neon is for marks only.
enum GoblinBrand {
    static let moss = Color(nsColor: .dynamic(light: 0x2B7D4F, dark: 0x34965F))
    /// Moss for text and glyphs, lifted in dark mode so it stays readable.
    static let mossText = Color(nsColor: .dynamic(light: 0x2B7D4F, dark: 0x62C78A))
    static let neon = Color(nsColor: NSColor(hex: 0x57E68F))
    static let candle = Color(nsColor: .dynamic(light: 0xB26B0F, dark: 0xF2A93B))
    /// Candle for small text: a step darker in light mode, so an 11 pt label still reads at 5.8:1 on the plate.
    static let candleText = Color(nsColor: .dynamic(light: 0x8F5409, dark: 0xF2A93B))
    /// Small text over the warmer window background needs a darker green than text on a plate.
    static let caseLink = Color(nsColor: .dynamic(light: 0x276F47, dark: 0x62C78A))
    /// Window background for Settings and History.
    static let caseBackground = Color(nsColor: .dynamic(light: 0xEDECE9, dark: 0x1E1F21))
    static let plate = Color(nsColor: .dynamic(light: 0xFBFAF8, dark: 0x2A2B2E))
    /// Small instructions and status text need more contrast on the warm plate than a secondary label gives.
    struct PlateDetail: ShapeStyle {
        func resolve(in environment: EnvironmentValues) -> Color {
            Color.primary.opacity(environment.colorSchemeContrast == .increased ? 1 : 0.78)
        }
    }
    static let plateDetail = PlateDetail()
    /// The overlay, in both appearances.
    static let bubble = Color(nsColor: NSColor(hex: 0x181A1C, alpha: 0.92))
    /// The selected row in a list inside a plate: History, Model, Dictionary places, first run.
    /// A stronger tint in dark, where 13% of moss all but disappears into the plate.
    static let selection = Color(nsColor: NSColor(name: nil) {
        $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(hex: 0x34965F, alpha: 0.24) : NSColor(hex: 0x2B7D4F, alpha: 0.13)
    })
    static let wordmark = Color(nsColor: .dynamic(light: 0x2B7D4F, dark: 0x57E68F))
    /// Your own lines in a transcript: a quiet moss tint under ordinary text.
    static let yourBubble = Color(nsColor: NSColor(name: nil) {
        $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(hex: 0x34965F, alpha: 0.36) : NSColor(hex: 0x2B7D4F, alpha: 0.16)
    })
    /// Everyone else's lines.
    static let theirBubble = Color.primary.opacity(0.07)

    /// Inset for pages that cannot be grouped Forms, so every page shares Form margins.
    static let pagePadding: CGFloat = 20

    static var assetDirectory: URL? {
        let directory = Bundle.main.resourceURL?.appendingPathComponent("Assets", isDirectory: true)
        if let directory, FileManager.default.fileExists(atPath: directory.path) { return directory }
        // Packaged apps may not ship SwiftPM's separate resource bundle; its accessor can abort.
        if Bundle.main.bundleURL.pathExtension == "app" { return nil }
        #if SWIFT_PACKAGE
        return Bundle.module.url(forResource: "Assets", withExtension: nil)
        #else
        return nil
        #endif
    }

    static func registerFonts() {
        for name in ["Workbench", "VT323", "PressStart2P"] {
            guard let url = assetDirectory?.appendingPathComponent(name + ".ttf") else { continue }
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }

    static func sprite(_ name: String) -> NSImage {
        guard let url = assetDirectory?.appendingPathComponent(name + ".png"),
              let image = NSImage(contentsOf: url), image.isValid else {
            Logger(subsystem: "app.goblin.dictation.brand", category: "resources")
                .error("Bundled artwork \(name, privacy: .public).png is missing or invalid; showing gob.lin fallback.")
            let fallback = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { bounds in
                NSColor(red: 87 / 255, green: 230 / 255, blue: 143 / 255, alpha: 1).setFill()
                NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 12, yRadius: 12).fill()
                ("g" as NSString).draw(at: NSPoint(x: 16, y: 7), withAttributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 48, weight: .bold),
                    .foregroundColor: NSColor.black,
                ])
                return true
            }
            fallback.isTemplate = false
            fallback.accessibilityDescription = "gob.lin artwork unavailable"
            return fallback
        }
        image.isTemplate = false
        return image
    }

    /// The dark artwork drops the black edge and lifts each green a step, for dark menu bars.
    static func menuArtwork(dark: Bool = false) -> NSImage { menuArtwork(dark ? "goblin-menu-dark" : "goblin-menu") }

    /// 22 pt artwork with its Retina double, from `design/menu-icon/draw.py`.
    private static func menuArtwork(_ name: String) -> NSImage {
        guard let assets = assetDirectory,
              let data = try? Data(contentsOf: assets.appendingPathComponent(name + ".png")),
              let normal = NSBitmapImageRep(data: data) else {
            return sprite(name)
        }
        let size = NSSize(width: 22, height: 22)
        let image = NSImage(size: size)
        normal.size = size
        image.addRepresentation(normal)
        if let data = try? Data(contentsOf: assets.appendingPathComponent(name + "@2x.png")),
           let retina = NSBitmapImageRep(data: data) {
            retina.size = size
            image.addRepresentation(retina)
        }
        image.isTemplate = false
        return image
    }

    /// The menu-bar goblin with its state dot, wearing the headset while a meeting records. The headset is a shape,
    /// not a colour, so it never reads as a status light and stacks with the dictation dot.
    static func menuImage(_ state: MascotState, headset: Bool = false) -> NSImage {
        let light = menuArtwork(), dark = menuArtwork(dark: true)
        let headsetLight = headset ? menuArtwork("menu-headset") : nil, headsetDark = headset ? menuArtwork("menu-headset-dark") : nil
        let image = NSImage(size: NSSize(width: 22, height: 22), flipped: false) { bounds in
            // AppKit runs this handler again for each appearance, so the edge follows the
            // menu bar's own light or dark look rather than the app's.
            let isDark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            NSGraphicsContext.current?.imageInterpolation = .none
            (isDark ? dark : light).draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)
            (isDark ? headsetDark : headsetLight)?.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1)
            if state != .idle {
                let color: NSColor = switch state {
                case .recording: .systemRed
                case .transcribing: .systemOrange
                case .warning: .systemYellow
                case .idle: .clear
                }
                if !isDark {
                    NSColor.black.setFill()
                    NSBezierPath(ovalIn: NSRect(x: 14, y: 0, width: 8, height: 8)).fill()
                }
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: 15, y: 1, width: 6, height: 6)).fill()
            }
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "gob.lin " + state.rawValue + (headset ? ", recording a meeting" : "")
        return image
    }
}

/// DESIGN.md › Type. Every piece of SF Pro text uses one of these; a page never invents a size.
extension Font {
    /// Small caps above a plate. Track it 0.85 and uppercase it.
    static let capsLabel = Font.system(size: 10, weight: .semibold)
    /// A second line, a footnote, a count.
    static let meta = Font.system(size: 11)
    /// A status sentence, or text in a small control.
    static let status = Font.system(size: 12)
    /// Body text, row titles and buttons.
    static let row = Font.system(size: 13)
    /// What people said, in a transcript bubble: the Sidekick's captions and a finished meeting's transcript.
    static let transcript = Font.system(size: 14)
    /// The title of a card, a sheet or a toolbar.
    static let cardTitle = Font.system(size: 15, weight: .semibold)
    /// Text to read at length: a dictation, the first-run prompt.
    static let reading = Font.system(size: 17)
    static let hero = Font.system(size: 28, weight: .bold)
    /// The overlay's live words only, read at a glance from across the screen.
    static let overlayWords = Font.system(size: 15)
}

/// DESIGN.md › Craft. Corner radii, smallest to largest.
enum Radius {
    /// Chart squares, swatches, meter bars.
    static let tiny: CGFloat = 2
    /// Keycaps, text fields, tooltips, chips.
    static let control: CGFloat = 6
    /// Selected and hovered rows, icon tiles.
    static let row: CGFloat = 8
    /// Plates, cards and large fields.
    static let plate: CGFloat = 12
    /// A transcript bubble.
    static let transcriptBubble: CGFloat = 13
    /// A popover module, inside the 22 pt panel.
    static let module: CGFloat = 14
    /// The overlay bubble.
    static let bubble: CGFloat = 20
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    static func dynamic(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(hex: dark) : NSColor(hex: light) }
    }
}

/// Every goblin frame and prop, decoded once. DESIGN.md › Pixel art says when each one appears.
enum Sprite: String, CaseIterable {
    case shut = "goblin-shut", yap = "goblin-yap", look = "goblin-look", squint = "goblin-squint"
    case side = "goblin-side", closed = "goblin-closed", sheepish = "goblin-sheepish", cackle = "goblin-cackle"
    case eyesAhead = "goblin-eyes-ahead", eyesN = "goblin-eyes-n", eyesNE = "goblin-eyes-ne", eyesE = "goblin-eyes-e"
    case eyesSE = "goblin-eyes-se", eyesS = "goblin-eyes-s", eyesSW = "goblin-eyes-sw", eyesW = "goblin-eyes-w"
    case eyesNW = "goblin-eyes-nw"
    case gripHand = "hand-grip", palm = "hand-palm", quill = "hand-quill"
    case zz = "prop-zz", drop = "prop-drop", candle = "prop-candle", spark = "prop-spark", coin = "prop-coin"

    @MainActor private static var cache: [Sprite: NSImage] = [:]

    @MainActor var image: NSImage {
        if let image = Self.cache[self] { return image }
        let image = GoblinBrand.sprite(rawValue)
        Self.cache[self] = image
        return image
    }
}

/// A sprite at a whole-number scale (points per art pixel), never resampled or announced.
struct PixelSprite: View {
    let sprite: Sprite
    var scale: CGFloat = 1
    var mirrored = false

    var body: some View {
        let image = sprite.image
        Image(nsImage: image).resizable().interpolation(.none)
            .frame(width: image.size.width * scale, height: image.size.height * scale)
            .scaleEffect(x: mirrored ? -1 : 1)
            .accessibilityHidden(true)
    }
}

/// The goblin gripping an edge: put the view's bottom on the edge. The whole head shows above it,
/// the knuckles sit on it and the two claw rows hang over it.
struct PeekingGoblin: View {
    var sprite: Sprite = .shut
    var scale: CGFloat = 2

    var body: some View {
        PixelSprite(sprite: sprite, scale: scale)
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 28 * scale) {
                    PixelSprite(sprite: .gripHand, scale: scale)
                    PixelSprite(sprite: .gripHand, scale: scale, mirrored: true)
                }
                .padding(.leading, 5 * scale).offset(y: 3 * scale)
            }
    }
}

struct GoblinWordmark: View {
    /// Workbench sits on an 8-cell grid; multiples of 4pt keep its scanlines crisp.
    var size: CGFloat = 48

    var body: some View {
        Text("gob.lin").font(.custom("Workbench-Regular", size: size, relativeTo: .largeTitle))
            .foregroundStyle(GoblinBrand.wordmark)
            .accessibilityLabel("gob.lin")
    }
}

/// `$ sudo autism --unmuted`. Only on About and the last first-run step. Its marks take the
/// wordmark's colour: moss on light, neon on dark, where neon reads without glaring.
struct GoblinTagline: View {
    var size: CGFloat = 22
    var cursor = false
    /// A terminal reply after the prompt, like "ok".
    var reply = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let on = !cursor || reduceMotion || Int(context.date.timeIntervalSinceReferenceDate * 2) % 2 == 0
            Text("""
                \(Text("$ ").foregroundStyle(GoblinBrand.wordmark))\
                \(Text("sudo ").foregroundStyle(.secondary))\
                \(Text("autism ").foregroundStyle(GoblinBrand.wordmark))\
                \(Text("--unmuted").foregroundStyle(.secondary))\
                \(Text(reply.isEmpty ? "" : "  " + reply).foregroundStyle(GoblinBrand.wordmark))\
                \(Text(cursor ? " █" : "").foregroundStyle(GoblinBrand.wordmark.opacity(on ? 1 : 0)))
                """)
                .font(.custom("VT323-Regular", size: size, relativeTo: .body))
                .lineLimit(1).fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("sudo autism --unmuted")
    }
}

/// Each voice's colour in one meeting, so a person reads the same on the chips, the timeline and the transcript: you
/// in moss, a voice with no name yet in candle, and everyone else from the palette in the order they first spoke.
struct VoiceColors {
    /// Lavender, sky, rose and teal: clear of moss and candle, and at least 4.5:1 as text on the plate and the case.
    static let palette = [(0x6A4FC4, 0xB4A5F2), (0x1F6AA5, 0x7CC4F2), (0xB03A72, 0xF29BC0), (0x0E7470, 0x5FD0C8)]
        .map { Color(nsColor: .dynamic(light: UInt32($0.0), dark: UInt32($0.1))) }
    /// Text on a filled voice colour: white on the deep light-mode colours, near black on the pale dark-mode ones.
    static let onColor = Color(nsColor: .dynamic(light: 0xFFFFFF, dark: 0x16181A))

    private var assigned: [String: Color] = [:]
    private let you: Set<String>

    /// `speakers` in the order they first spoke; repeats are fine.
    init(_ speakers: [String], you: Set<String> = ["You"]) {
        self.you = you
        // Unnamed voices get a colour too, so a room of "Speaker N" reads apart; naming one keeps its colour, since
        // colours follow the order voices first spoke, not their names.
        // You take a slot too, though you're drawn in moss, so naming a room voice You leaves everyone else's colour.
        for speaker in speakers where assigned[speaker] == nil {
            assigned[speaker] = Self.palette[assigned.count % Self.palette.count]
        }
    }

    /// Nil for a voice it wasn't given, such as Them on a call without live names.
    func callAsFunction(_ speaker: String) -> Color? {
        if you.contains(speaker) { return GoblinBrand.mossText }
        return assigned[speaker]
    }
}
