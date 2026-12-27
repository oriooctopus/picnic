#if DEMO
import Foundation
import Photos
import UIKit
import ImageIO
import UniformTypeIdentifiers

/// Demo build only: fills the Photos library on first launch with a
/// camera-roll-like set (bundled sample photos, screenshots, short videos and
/// near-duplicate bursts) spread over 35 months.
enum DemoSeed {
    enum DemoSeedError: Error { case noBundledPhotos, encodeFailed }

    private enum Kind: Sendable {
        case photo(base: Int, use: Int)
        case burst(base: Int, member: Int)
        case screenshot(style: Int)
        case video(base: Int)
    }

    private struct Item: Sendable {
        let date: Date
        let kind: Kind
    }

    private static let firstYear = 2024
    private static let firstMonth = 1
    private static let monthCount = 35 // Jan 2024 ... Nov 2026

    /// Seeds newest month first in batches so the newest months show up within
    /// seconds; `onBatch` runs after every batch is saved.
    static func seedIfNeeded(onBatch: @escaping @MainActor @Sendable () -> Void) async throws {
        let bases = bundledPhotos()
        guard !bases.isEmpty else { throw DemoSeedError.noBundledPhotos }
        let items = buildItems(baseCount: bases.count).sorted { $0.date > $1.date }
        // Fresh simulators ship with stock photos dated 2009 to 2018; only seeded dates count.
        let seeded = PHFetchOptions()
        seeded.predicate = NSPredicate(format: "creationDate >= %@", makeDate(firstYear, firstMonth, 1, 0, 0, 0) as NSDate)
        if PHAsset.fetchAssets(with: seeded).count > 0 {
            NSLog("%@", "DemoSeed: already seeded")
            return
        }
        let clock = ContinuousClock()
        let start = clock.now
        func elapsed() -> String { "\(start.duration(to: clock.now))" }
        NSLog("%@", "DemoSeed: seeding \(items.count) assets from \(bases.count) base photos")
        var chunks: [[Item]] = []
        var i = 0
        while i < items.count {
            let size = chunks.isEmpty ? 30 : 50
            chunks.append(Array(items[i..<min(i + size, items.count)]))
            i += size
        }
        func builder(_ chunk: [Item]) -> Task<[Built], Error> {
            Task.detached(priority: .userInitiated) { try await build(chunk, bases: bases) }
        }
        var next = builder(chunks[0])
        for (index, _) in chunks.enumerated() {
            let built = try await next.value
            if index + 1 < chunks.count { next = builder(chunks[index + 1]) }
            try await PHPhotoLibrary.shared().performChanges {
                for asset in built {
                    let request = PHAssetCreationRequest.forAsset()
                    switch asset.payload {
                    case .photo(let data, let uti):
                        let options = PHAssetResourceCreationOptions()
                        options.uniformTypeIdentifier = uti
                        request.addResource(with: .photo, data: data, options: options)
                    case .video(let url):
                        request.addResource(with: .video, fileURL: url, options: nil)
                    }
                    request.creationDate = asset.date
                }
            }
            await onBatch()
            if index == 0 { NSLog("%@", "DemoSeed: first batch done at \(elapsed())") }
        }
        NSLog("%@", "DemoSeed: all done at \(elapsed()), library holds \(PHAsset.fetchAssets(with: nil).count) assets")
    }

    // MARK: Plan

    /// Smallest stride near 0.38 n that is coprime with n, so consecutive picks are far apart.
    private static func coprimeStride(_ n: Int) -> Int {
        func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
        var s = max(1, Int(Double(n) * 0.38))
        while gcd(s, n) != 1 { s += 1 }
        return s
    }

    private static func buildItems(baseCount n: Int) -> [Item] {
        var items: [Item] = []
        var counter = 0
        var screenshots = 0
        var videos = 0
        let stride = coprimeStride(n)
        for m in 0..<monthCount {
            let absMonth = firstMonth - 1 + m
            let year = firstYear + absMonth / 12
            let month = absMonth % 12 + 1
            // Uneven month sizes, heavier around summer and the holidays.
            var photos = 15 + (m * 37 + 11) % 17
            photos += [12: 12, 7: 9, 8: 9, 6: 5, 5: 3, 11: 2][month] ?? 0
            photos = min(photos, 50)
            for j in 0..<photos {
                let day = 1 + (j * 27) / photos
                let hour = 8 + (j * 5) % 13
                let minute = (j * 17 + m * 3) % 60
                let date = makeDate(year, month, day, hour, minute, 0)
                let base = (counter * stride) % n
                let use = (counter * stride) / n
                items.append(Item(date: date, kind: .photo(base: base, use: use)))
                counter += 1
            }
            if m % 3 == 1 {
                let base = (counter * stride + 3) % n
                counter += 1
                let members = m % 2 == 0 ? 4 : 3
                for k in 0..<members {
                    let seconds = [0, 2, 5, 8][k]
                    items.append(Item(date: makeDate(year, month, 1, 7, 20, seconds), kind: .burst(base: base, member: k)))
                }
            }
            if m % 2 == 0 && screenshots < 15 {
                items.append(Item(date: makeDate(year, month, 20, 18, 5, 0), kind: .screenshot(style: screenshots % 3)))
                screenshots += 1
            }
            if m % 3 == 0 && videos < 10 {
                items.append(Item(date: makeDate(year, month, 24, 16, 30, 0), kind: .video(base: (counter * stride + 11) % n)))
                videos += 1
            }
        }
        return items
    }

    // MARK: Building

    private struct Built: Sendable {
        enum Payload: Sendable { case photo(Data, String), video(URL) }
        let date: Date
        let payload: Payload
    }

    private static func bundledPhotos() -> [URL] {
        let urls = Bundle.main.urls(forResourcesWithExtension: "jpg", subdirectory: nil) ?? []
        return urls.filter { $0.lastPathComponent.hasPrefix("demo_") }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func build(_ chunk: [Item], bases: [URL]) async throws -> [Built] {
        var out: [Built] = []
        for item in chunk {
            switch item.kind {
            case .photo(let base, let use):
                if use % 3 == 0 {
                    out.append(Built(date: item.date, payload: .photo(try Data(contentsOf: bases[base]), "public.jpeg")))
                    continue
                }
                guard let image = UIImage(contentsOfFile: bases[base].path) else { throw DemoSeedError.encodeFailed }
                let small = scaled(image.size, longEdge: 1000)
                let variant: UIImage
                if use % 3 == 1 {
                    variant = render(image, flip: true, zoom: 1.12, pan: CGPoint(x: 0.03, y: -0.02), brightness: 0.04, tint: nil, outputSize: small)
                } else {
                    variant = render(image, flip: false, zoom: 1.2, pan: CGPoint(x: -0.05, y: 0.04), brightness: -0.05, tint: UIColor(red: 1.0, green: 0.93, blue: 0.82, alpha: 1), outputSize: small)
                }
                out.append(Built(date: item.date, payload: .photo(try jpeg(variant), "public.jpeg")))
            case .burst(let base, let member):
                guard let image = UIImage(contentsOfFile: bases[base].path) else { throw DemoSeedError.encodeFailed }
                let pans: [(CGFloat, CGFloat)] = [(0, 0), (0.012, -0.008), (-0.01, 0.012), (0.006, 0.01)]
                let bright: [CGFloat] = [0, 0.03, -0.04, 0.015]
                let variant = render(image, flip: false, zoom: 1.0 + 0.012 * CGFloat(member) + (member == 0 ? 0 : 0.04),
                                     pan: CGPoint(x: pans[member].0, y: pans[member].1), brightness: bright[member], tint: nil, outputSize: scaled(image.size, longEdge: 1000))
                out.append(Built(date: item.date, payload: .photo(try jpeg(variant), "public.jpeg")))
            case .screenshot(let style):
                out.append(Built(date: item.date, payload: .photo(try screenshotPNG(style: style), "public.png")))
            case .video(let base):
                guard let image = UIImage(contentsOfFile: bases[base].path), let cg = image.cgImage else { throw DemoSeedError.encodeFailed }
                let size = CGSize(width: 540, height: 720)
                let cropped = render(image, flip: false, zoom: 1.0, pan: .zero, brightness: 0, tint: nil, outputSize: size)
                let url = try await SeedLibrary.makeVideoFile(index: 1000 + base, color: .black, size: size, source: cropped.cgImage ?? cg)
                out.append(Built(date: item.date, payload: .video(url)))
            }
        }
        return out
    }

    private static func scaled(_ size: CGSize, longEdge: CGFloat) -> CGSize {
        let k = longEdge / max(size.width, size.height)
        return CGSize(width: (size.width * k).rounded(), height: (size.height * k).rounded())
    }

    private static func jpeg(_ image: UIImage) throws -> Data {
        guard let data = image.jpegData(compressionQuality: 0.75) else { throw DemoSeedError.encodeFailed }
        return data
    }

    /// Draws `base` aspect-filled into `outputSize` (defaults to its own size), with a zoom/pan/flip and exposure tweak.
    private static func render(_ base: UIImage, flip: Bool, zoom: CGFloat, pan: CGPoint, brightness: CGFloat, tint: UIColor?, outputSize: CGSize? = nil) -> UIImage {
        let size = outputSize ?? base.size
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let c = ctx.cgContext
            if flip {
                c.translateBy(x: size.width, y: 0)
                c.scaleBy(x: -1, y: 1)
            }
            let fill = max(size.width / base.size.width, size.height / base.size.height) * zoom
            let w = base.size.width * fill, h = base.size.height * fill
            base.draw(in: CGRect(x: (size.width - w) / 2 + pan.x * size.width, y: (size.height - h) / 2 + pan.y * size.height, width: w, height: h))
            let full = CGRect(origin: .zero, size: size)
            if let tint {
                c.setBlendMode(.multiply)
                tint.setFill()
                c.fill(full)
                c.setBlendMode(.normal)
            }
            if brightness != 0 {
                (brightness > 0 ? UIColor.white : UIColor.black).withAlphaComponent(abs(brightness)).setFill()
                c.fill(full)
            }
        }
    }

    // MARK: Screenshots (synthesized app-like screens)

    private static func screenshotPNG(style: Int) throws -> Data {
        let size = CGSize(width: 585, height: 1266)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let bg = style == 1 ? UIColor(white: 0.07, alpha: 1) : UIColor(red: 0.95, green: 0.95, blue: 0.97, alpha: 1)
            let fg = style == 1 ? UIColor.white : UIColor.black
            bg.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            func text(_ s: String, _ x: CGFloat, _ y: CGFloat, _ pt: CGFloat, bold: Bool = false, color: UIColor? = nil) {
                s.draw(at: CGPoint(x: x, y: y), withAttributes: [
                    .font: bold ? UIFont.boldSystemFont(ofSize: pt) : UIFont.systemFont(ofSize: pt),
                    .foregroundColor: color ?? fg,
                ])
            }
            text("9:41", 40, 26, 17, bold: true)
            switch style {
            case 0:
                text("Settings", 30, 90, 34, bold: true)
                let rows = ["Wi-Fi", "Bluetooth", "Cellular", "Notifications", "Sounds", "Focus", "Display", "Wallpaper", "Battery", "Storage"]
                for (i, r) in rows.enumerated() {
                    let y = 170 + CGFloat(i) * 92
                    UIColor.white.setFill()
                    UIBezierPath(roundedRect: CGRect(x: 24, y: y, width: 537, height: 78), cornerRadius: 14).fill()
                    UIColor(hue: CGFloat(i) / 10, saturation: 0.6, brightness: 0.9, alpha: 1).setFill()
                    UIBezierPath(roundedRect: CGRect(x: 40, y: y + 20, width: 38, height: 38), cornerRadius: 9).fill()
                    text(r, 98, y + 24, 21)
                    text(">", 520, y + 24, 21, color: .gray)
                }
            case 1:
                text("Messages", 30, 90, 30, bold: true)
                let lines = ["Are we still on for Saturday?", "Yes, 10am works", "Great, I'll bring the maps", "Perfect, see you at the trailhead", "Should I pack lunch?", "Sure, I'll bring snacks too"]
                for (i, l) in lines.enumerated() {
                    let mine = i % 2 == 1
                    let w: CGFloat = 400
                    let y = 170 + CGFloat(i) * 120
                    (mine ? UIColor.systemBlue : UIColor(white: 0.22, alpha: 1)).setFill()
                    UIBezierPath(roundedRect: CGRect(x: mine ? 585 - 24 - w : 24, y: y, width: w, height: 84), cornerRadius: 24).fill()
                    text(l, (mine ? 585 - 24 - w : 24) + 20, y + 30, 18, color: .white)
                }
            default:
                text("Trip notes", 30, 90, 34, bold: true)
                let lines = ["Packing list", "Charger and cable", "Rain jacket", "Water bottle", "Trail map", "", "Itinerary", "Day 1  Coast road", "Day 2  Lighthouse and harbor", "Day 3  Old town market"]
                for (i, l) in lines.enumerated() {
                    text(l, 36, 170 + CGFloat(i) * 62, 24, bold: l == "Packing list" || l == "Itinerary")
                }
            }
        }
        // Mark as a screenshot (Photos reads the Exif user comment).
        let out = NSMutableData()
        guard let cg = image.cgImage, let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            throw DemoSeedError.encodeFailed
        }
        let props: [CFString: Any] = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "Screenshot"]]
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw DemoSeedError.encodeFailed }
        return out as Data
    }

    // MARK: Helpers

    private static func makeDate(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int, _ s: Int) -> Date {
        var comps = DateComponents()
        comps.year = y; comps.month = mo; comps.day = d
        comps.hour = h; comps.minute = mi; comps.second = s
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        comps.timeZone = calendar.timeZone
        return calendar.date(from: comps)!
    }
}
#endif
