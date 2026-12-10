import Foundation
import ImageIO
import OSLog
import SwiftUI
import UniformTypeIdentifiers
import os

#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#endif

/// Apple TVs report no app icons. Each one is the first of: the App Store's
/// landscape tvOS artwork, the Roam backend's copy, the iOS icon set on a
/// tvOS-shaped tile, or a drawn tile.
enum AppleTVAppIcons {
    /// Icons stored before this date came from an older lookup and are fetched again.
    static let currentSince = Date(timeIntervalSince1970: 1_796_876_634)

    static let tileSize = CGSize(width: 400, height: 240)

    private struct LookupResponse: Decodable {
        struct Result: Decodable {
            let artworkUrl512: String?
            let artworkUrl100: String?
        }

        let results: [Result]
    }

    private enum Lookup {
        case found(String)
        case none
        case failed
    }

    /// tvOS system apps whose iOS counterpart is listed under another bundle ID.
    /// Podcasts, Fitness and FaceTime share theirs, so the plain lookup finds them.
    private static let iOSAliases: [String: [String]] = [
        "com.apple.TVMusic": ["com.apple.Music"],
        "com.apple.TVWatchList": ["com.apple.tv"],
        "com.apple.TVMovies": ["com.apple.tv"],
        "com.apple.TVShows": ["com.apple.tv"],
    ]

    private static let backendSkipUntil = OSAllocatedUnfairLock<Date>(initialState: .distantPast)

    /// `provisional` is set when a network failure may have hidden a better icon.
    static func icon(bundleID: String, name: String) async -> (data: Data, provisional: Bool)? {
        async let tvLookup = artwork(bundleID: bundleID, entity: "tvSoftware")
        async let anyLookup = artwork(bundleID: bundleID, entity: nil)
        let lookups = await [tvLookup, anyLookup]
        var provisional = lookups.contains { if case .failed = $0 { true } else { false } }
        let artworks = lookups.compactMap { if case .found(let url) = $0 { url } else { nil } }

        if let layered = artworks.first(where: isLayered), let url = URL(string: landscape(layered)) {
            switch await download(url) {
            case .some(let data): return (data, false)
            case .none: provisional = true
            }
        }

        switch await backendIcon(bundleID: bundleID) {
        case .found(let data): return (data, false)
        case .failed: provisional = true
        case .missing: break
        }

        var squares = artworks.filter { !isLayered($0) }
        for alias in iOSAliases[bundleID] ?? [] where squares.isEmpty {
            switch await artwork(bundleID: alias, entity: nil) {
            case .found(let url) where !isLayered(url): squares.append(url)
            case .failed: provisional = true
            default: break
            }
        }
        for square in squares {
            guard let url = URL(string: sized(square, "512x512bb.png")) else { continue }
            guard let data = await download(url) else {
                provisional = true
                continue
            }
            if let image = cgImage(data), let tile = await render(SquareIconTile(icon: image)) {
                return (tile, provisional)
            }
        }

        let tile: Data?
        if let system = SystemTile.forBundleID(bundleID) {
            tile = await render(SystemTileView(tile: system))
        } else {
            tile = await render(MonogramTile(name: name, bundleID: bundleID))
        }
        return tile.map { ($0, provisional) }
    }

    // MARK: - Network

    private static func artwork(bundleID: String, entity: String?) async -> Lookup {
        let region = Locale.current.region?.identifier
        let first = await lookup(bundleID: bundleID, entity: entity, country: region)
        if case .none = first, region != nil, region != "US" {
            return await lookup(bundleID: bundleID, entity: entity, country: nil)
        }
        return first
    }

    private static func lookup(bundleID: String, entity: String?, country: String?) async -> Lookup {
        var components = URLComponents(string: "https://itunes.apple.com/lookup")
        var query = [URLQueryItem(name: "bundleId", value: bundleID)]
        if let entity {
            query.append(URLQueryItem(name: "entity", value: entity))
        }
        if let country {
            query.append(URLQueryItem(name: "country", value: country))
        }
        components?.queryItems = query
        guard let url = components?.url else { return .failed }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            let response = try JSONDecoder().decode(LookupResponse.self, from: data)
            guard let raw = response.results.first.flatMap({ $0.artworkUrl512 ?? $0.artworkUrl100 }) else {
                return .none
            }
            return .found(raw)
        } catch {
            Log.data.notice("App Store lookup failed for \(bundleID, privacy: .public): \(error, privacy: .public)")
            return .failed
        }
    }

    private static func download(_ url: URL) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, cgImage(data) != nil else { return nil }
            return data
        } catch {
            Log.data.notice("Could not download the icon at \(url, privacy: .public): \(error, privacy: .public)")
            return nil
        }
    }

    private enum BackendResult {
        case found(Data)
        case missing
        case failed
    }

    /// An unreachable backend is skipped for a few minutes so a full app list
    /// does not wait out one timeout per app.
    private static func backendIcon(bundleID: String) async -> BackendResult {
        guard backendSkipUntil.withLock({ $0 }) < .now else { return .failed }
        guard
            let escaped = bundleID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
            let url = URL(string: "\(globalBackendURL)/v3/appletv-icons/\(escaped)")
        else { return .missing }
        var request = URLRequest(url: url)
        request.timeoutInterval = 4
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200, cgImage(data) != nil {
                return .found(data)
            }
            // A backend without the route answers 401.
            return (400..<500).contains(status) ? .missing : .failed
        } catch {
            backendSkipUntil.withLock { $0 = .now.addingTimeInterval(300) }
            Log.data.notice("Backend icon lookup failed for \(bundleID, privacy: .public): \(error, privacy: .public)")
            return .failed
        }
    }

    // MARK: - Artwork URLs

    static func isLayered(_ artwork: String) -> Bool {
        artwork.contains(".lsr/")
    }

    /// tvOS icons are layered `.lsr` images at 5:3. Asking for a square size
    /// crops them, so this requests the native shape instead.
    static func landscape(_ artwork: String) -> String {
        isLayered(artwork) ? sized(artwork, "400x240bb.png") : artwork
    }

    private static func sized(_ artwork: String, _ size: String) -> String {
        guard let slash = artwork.lastIndex(of: "/") else { return artwork }
        return artwork[..<slash] + "/" + size
    }

    // MARK: - Rendering

    private static func cgImage(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    @MainActor
    private static func render(_ view: some View) -> Data? {
        let renderer = ImageRenderer(
            content: view
                .frame(width: tileSize.width, height: tileSize.height)
                .clipped()
                .environment(\.colorScheme, .dark)
        )
        renderer.scale = 1
        renderer.isOpaque = true
        guard let image = renderer.cgImage else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    static func symbolExists(_ name: String) -> Bool {
        #if canImport(UIKit)
            UIImage(systemName: name) != nil
        #elseif canImport(AppKit)
            NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
        #else
            false
        #endif
    }
}

private extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}

/// The iOS icon, masked like it is on iOS, on its own edge colour with a
/// blurred wash of itself.
private struct SquareIconTile: View {
    let icon: CGImage

    /// Mean colour of the icon's outer ring, which is its background in
    /// almost every icon.
    private var edgeColor: (red: Double, green: Double, blue: Double) {
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                    bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.interpolationQuality = .medium
            context.draw(icon, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return (0.1, 0.1, 0.1) }
        var sum = (0.0, 0.0, 0.0)
        var count = 0.0
        for y in 0..<side {
            for x in 0..<side where x < 2 || y < 2 || x >= side - 2 || y >= side - 2 {
                let offset = (y * side + x) * 4
                sum.0 += Double(pixels[offset])
                sum.1 += Double(pixels[offset + 1])
                sum.2 += Double(pixels[offset + 2])
                count += 1
            }
        }
        return (sum.0 / count / 255, sum.1 / count / 255, sum.2 / count / 255)
    }

    var body: some View {
        let image = Image(decorative: icon, scale: 1)
        let side = AppleTVAppIcons.tileSize.height * 0.62
        let edge = edgeColor
        ZStack {
            Color(red: edge.red, green: edge.green, blue: edge.blue)
            image
                .resizable()
                .scaledToFill()
                .blur(radius: 44, opaque: true)
                .saturation(1.3)
                .opacity(0.45)
            LinearGradient(
                colors: [.white.opacity(0.1), .clear, .black.opacity(0.22)],
                startPoint: .top,
                endPoint: .bottom
            )
            image
                .resizable()
                .interpolation(.high)
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: side * 0.2237, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: side * 0.2237, style: .continuous)
                        .strokeBorder(.white.opacity(0.08), lineWidth: 0.5)
                }
                .shadow(color: .black.opacity(0.3), radius: 12, y: 6)
        }
    }
}

private struct SystemTile {
    enum Glyph {
        case symbols([String])
        case appStore
        case photos
    }

    let glyph: Glyph
    let colors: [Color]
    var foreground: Color = .white

    static func forBundleID(_ bundleID: String) -> SystemTile? {
        switch bundleID {
        case "com.apple.TVAppStore":
            SystemTile(glyph: .appStore, colors: [Color(hex: 0x1BC2FB), Color(hex: 0x1C6BF4)])
        case "com.apple.Arcade":
            SystemTile(glyph: .symbols(["gamecontroller.fill"]), colors: [Color(hex: 0xFF4F5E), Color(hex: 0xD3112B)])
        case "com.apple.TVSettings":
            SystemTile(
                glyph: .symbols(["gearshape.fill", "gear"]), colors: [Color(hex: 0x9EA3AB), Color(hex: 0x5C6169)])
        case "com.apple.TVPhotos":
            SystemTile(glyph: .photos, colors: [Color(hex: 0xFFFFFF), Color(hex: 0xEDEDF0)])
        case "com.apple.TVHomeSharing":
            SystemTile(
                glyph: .symbols(["house.fill"]), colors: [Color(hex: 0x4FA8FF), Color(hex: 0x1A5DD8)])
        case "com.apple.TVSearch":
            SystemTile(
                glyph: .symbols(["magnifyingglass"]), colors: [Color(hex: 0x4A4D55), Color(hex: 0x1D1E22)])
        case "com.apple.TVWatchList", "com.apple.TVMovies", "com.apple.TVShows":
            SystemTile(
                glyph: .symbols(["appletv.fill", "tv.fill"]), colors: [Color(hex: 0x2C2C2E), Color(hex: 0x000000)])
        case "com.apple.TVMusic":
            SystemTile(glyph: .symbols(["music.note"]), colors: [Color(hex: 0xFF6680), Color(hex: 0xF6214A)])
        case "com.apple.podcasts":
            SystemTile(
                glyph: .symbols(["apple.podcasts.pages.fill", "mic.fill"]),
                colors: [Color(hex: 0xD66BFF), Color(hex: 0x8B2CDB)])
        case "com.apple.Fitness":
            SystemTile(
                glyph: .symbols(["figure.run"]), colors: [Color(hex: 0x2A2A2C), Color(hex: 0x000000)],
                foreground: Color(hex: 0xB6FF3B))
        case "com.apple.facetime":
            SystemTile(glyph: .symbols(["video.fill"]), colors: [Color(hex: 0x5BF07A), Color(hex: 0x14C13D)])
        default:
            nil
        }
    }
}

private struct SystemTileView: View {
    let tile: SystemTile

    var body: some View {
        ZStack {
            LinearGradient(colors: tile.colors, startPoint: .top, endPoint: .bottom)
            switch tile.glyph {
            case .appStore:
                AppStoreGlyph()
                    .frame(width: 130, height: 130)
                    .shadow(color: .black.opacity(0.15), radius: 6, y: 3)
            case .photos:
                PhotosGlyph()
                    .frame(width: 150, height: 150)
            case .symbols(let names):
                if let name = names.first(where: AppleTVAppIcons.symbolExists) {
                    Image(systemName: name)
                        .resizable()
                        .scaledToFit()
                        .fontWeight(.semibold)
                        .foregroundStyle(tile.foreground)
                        .frame(width: 120, height: 120)
                        .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
                }
            }
        }
    }
}

/// The App Store "A": two strokes leaning in and a crossbar.
private struct AppStoreGlyph: View {
    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size.width
            let stroke = size * 0.13
            let length = size * 0.85
            ZStack {
                Capsule()
                    .frame(width: stroke, height: length)
                    .rotationEffect(.degrees(30))
                    .offset(x: -size * 0.2)
                Capsule()
                    .frame(width: stroke, height: length)
                    .rotationEffect(.degrees(-30))
                    .offset(x: size * 0.2)
                Capsule()
                    .frame(width: size * 0.9, height: stroke)
                    .offset(y: size * 0.2)
            }
            .frame(width: size, height: size)
            .foregroundStyle(.white)
        }
    }
}

/// The Photos flower: eight translucent petals around the centre.
private struct PhotosGlyph: View {
    private static let petals: [UInt32] = [
        0xF7A21B, 0xF6D30F, 0xA4CC38, 0x48B96A, 0x33A6D8, 0x5C6BC0, 0xA05DC5, 0xEC4F6A,
    ]

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size.width
            ZStack {
                ForEach(Self.petals.indices, id: \.self) { index in
                    Capsule()
                        .fill(Color(hex: Self.petals[index]).opacity(0.78))
                        .frame(width: size * 0.26, height: size * 0.5)
                        .offset(y: -size * 0.2)
                        .rotationEffect(.degrees(Double(index) * 45))
                }
            }
            .frame(width: size, height: size)
        }
    }
}

/// The app's initial on a gradient chosen from its bundle ID.
private struct MonogramTile: View {
    let name: String
    let bundleID: String

    private static let gradients: [(UInt32, UInt32)] = [
        (0x6A7BFF, 0x3A2FD0),
        (0x38C8F0, 0x1670D6),
        (0x3CD7B2, 0x109A7A),
        (0xFFB443, 0xF0612E),
        (0xFF6F91, 0xD0275E),
        (0xC17BFF, 0x7437D6),
        (0x8E9AAF, 0x4B5468),
        (0x8BD650, 0x3E9A2A),
    ]

    private var initial: String {
        let letter = name.first(where: { $0.isLetter || $0.isNumber })
            ?? bundleID.split(separator: ".").last?.first(where: { $0.isLetter })
        return letter.map { String($0).uppercased() } ?? "?"
    }

    private var gradient: (UInt32, UInt32) {
        // FNV-1a, since `hashValue` is seeded per launch.
        let hash = bundleID.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
        return Self.gradients[Int((hash ^ hash >> 16) % UInt32(Self.gradients.count))]
    }

    var body: some View {
        let colors = gradient
        ZStack {
            LinearGradient(
                colors: [Color(hex: colors.0), Color(hex: colors.1)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [.white.opacity(0.18), .clear],
                center: .init(x: 0.3, y: 0.1),
                startRadius: 0,
                endRadius: 260
            )
            Text(initial)
                .font(.system(size: 130, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.2), radius: 8, y: 4)
        }
    }
}
