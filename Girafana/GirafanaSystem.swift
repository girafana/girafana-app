import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
#if canImport(WebKit)
import WebKit
#endif
#if os(iOS) || os(tvOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

@MainActor
enum GirafanaSystem {
    #if os(macOS)
    private static var keepAwakeActivity: NSObjectProtocol?
    #endif

    static func setKeepAwake(_ enabled: Bool) {
        #if os(tvOS)
        // The Apple TV wallboard keeps the screen on whenever a dashboard is up (TVWallboardView).
        _ = enabled
        #elseif os(iOS)
        UIApplication.shared.isIdleTimerDisabled = enabled
        #elseif os(macOS)
        if enabled {
            if keepAwakeActivity == nil {
                keepAwakeActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.idleDisplaySleepDisabled, .userInitiated],
                    reason: "Girafana automatic dashboard rotation"
                )
            }
        } else if let activity = keepAwakeActivity {
            ProcessInfo.processInfo.endActivity(activity)
            keepAwakeActivity = nil
        }
        #endif
    }

    static var settingsAppName: String {
        #if os(macOS)
        return "System Settings"
        #else
        return "Settings"
        #endif
    }

    static var notificationSettingsPath: String {
        #if os(macOS)
        return "System Settings → Notifications → Girafana"
        #else
        return "Settings → Notifications → Girafana"
        #endif
    }

    static var openNotificationSettingsLabel: String {
        #if os(macOS)
        return "Open System Settings"
        #else
        return "Open Settings"
        #endif
    }

    static func openNotificationSettings() {
        #if os(iOS)
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
            UIApplication.shared.open(url)
        } else if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
        #elseif os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }
}

// MARK: - Custom Server Icon Import & Caching (PNG / JPG / HEIC / WebP / SVG)

enum ServerIconError: LocalizedError {
    case unreadableFile
    case fileTooLarge
    case unsupportedImage
    case svgRenderFailed

    var errorDescription: String? {
        switch self {
        case .unreadableFile:
            return "Could not read the selected file."
        case .fileTooLarge:
            return "Image file is too large (max 10 MB)."
        case .unsupportedImage:
            return "Unsupported image format. Choose a PNG, JPG, or SVG file."
        case .svgRenderFailed:
            return "Could not render that SVG file."
        }
    }
}

final class DecodedServerIcon {
    let cgImage: CGImage
    let hasTransparency: Bool

    init(cgImage: CGImage, hasTransparency: Bool) {
        self.cgImage = cgImage
        self.hasTransparency = hasTransparency
    }
}

@MainActor
enum ServerIconCodec {
    static let supportedContentTypes: [UTType] = [
        .png,
        .jpeg,
        .svg,
        .heic,
        .webP,
        .image,
    ]

    private static let cache: NSCache<NSString, DecodedServerIcon> = {
        let c = NSCache<NSString, DecodedServerIcon>()
        c.countLimit = 48
        return c
    }()

    static func cachedIcon(for data: Data) -> DecodedServerIcon? {
        let key = cacheKey(for: data)
        if let hit = cache.object(forKey: key) {
            return hit
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        let decoded = DecodedServerIcon(
            cgImage: cgImage,
            hasTransparency: detectTransparency(in: cgImage)
        )
        cache.setObject(decoded, forKey: key)
        return decoded
    }

    static func importIcon(from url: URL) async throws -> Data {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let isSVGExt = url.pathExtension.lowercased() == "svg"
        let rawData: Data = try await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                throw ServerIconError.unreadableFile
            }
            if data.count > 10 * 1024 * 1024 {
                throw ServerIconError.fileTooLarge
            }
            return data
        }.value

        return try await importIcon(from: rawData, isSVGHint: isSVGExt)
    }

    static func importIcon(from rawData: Data, isSVGHint: Bool = false) async throws -> Data {
        guard !rawData.isEmpty else { throw ServerIconError.unreadableFile }
        guard rawData.count <= 10 * 1024 * 1024 else { throw ServerIconError.fileTooLarge }

        if isSVGHint || isSVGData(rawData) {
            let cgImage = try await rasterizeSVG(rawData, pixelSize: 128)
            return try encodeNormalizedIcon(from: cgImage, maxPixelSize: 128)
        }

        return try await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithData(rawData as CFData, nil) else {
                throw ServerIconError.unsupportedImage
            }
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 128,
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
                    ?? CGImageSourceCreateImageAtIndex(source, 0, nil)
            else {
                throw ServerIconError.unsupportedImage
            }
            return try encodeNormalizedIcon(from: cgImage, maxPixelSize: 128)
        }.value
    }

    private static func cacheKey(for data: Data) -> NSString {
        let digest = SHA256.hash(data: data)
        let hex = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return "\(data.count)-\(hex)" as NSString
    }

    private nonisolated static func isSVGData(_ data: Data) -> Bool {
        guard let prefix = String(data: data.prefix(512), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        else { return false }
        return prefix.contains("<svg")
    }

    private nonisolated static func normalizeSVGForDataURL(_ data: Data) -> Data {
        guard var text = String(data: data, encoding: .utf8) else { return data }
        // Browsers require the SVG XML namespace for data:image/svg+xml inside <img>.
        if let svgRange = text.range(of: "<svg", options: .caseInsensitive) {
            let tail = text[svgRange.lowerBound...]
            if let closeBracket = tail.firstIndex(of: ">") {
                let openTag = text[svgRange.lowerBound...closeBracket]
                if !openTag.localizedCaseInsensitiveContains("xmlns=") {
                    text.insert(contentsOf: " xmlns=\"http://www.w3.org/2000/svg\"", at: svgRange.upperBound)
                }
            }
        }
        return Data(text.utf8)
    }

    #if !canImport(WebKit)
    /// Apple TV has no WebKit, so it can't import an SVG icon. Stored icons are already raster
    /// images (`encodeNormalizedIcon`), and the TV app has no icon import.
    private static func rasterizeSVG(_ rawData: Data, pixelSize: Int) async throws -> CGImage {
        throw ServerIconError.svgRenderFailed
    }
    #else
    private static func rasterizeSVG(_ rawData: Data, pixelSize: Int) async throws -> CGImage {
        let normalized = normalizeSVGForDataURL(rawData)
        let base64 = normalized.base64EncodedString()
        let html = """
        <!doctype html>
        <html>
        <head>
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <style>
          html, body {
            margin: 0;
            padding: 0;
            width: 100%;
            height: 100%;
            background: transparent;
            overflow: hidden;
            display: flex;
            align-items: center;
            justify-content: center;
          }
          img {
            max-width: 100%;
            max-height: 100%;
            width: 100%;
            height: 100%;
            object-fit: contain;
            display: block;
          }
        </style>
        </head>
        <body>
          <img id="icon" src="data:image/svg+xml;base64,\(base64)" />
        </body>
        </html>
        """

        let size = CGFloat(pixelSize)
        let config = WKWebViewConfiguration()
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: size, height: size), configuration: config)
        #if os(macOS)
        webView.setValue(false, forKey: "drawsBackground")
        #elseif os(iOS)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        #endif

        let delegate = SVGNavigationDelegate()
        webView.navigationDelegate = delegate

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            delegate.onFinish = { result in
                switch result {
                case .success: continuation.resume()
                case .failure(let err): continuation.resume(throwing: err)
                }
            }
            webView.loadHTMLString(html, baseURL: nil)
        }

        // Wait briefly for the <img> SVG to finish decoding and paint.
        _ = try? await webView.evaluateJavaScript(
            "(() => { const img = document.getElementById('icon'); return img && img.decode ? img.decode().then(() => true).catch(() => false) : true; })()"
        )
        try? await Task.sleep(for: .milliseconds(50))

        let snapConfig = WKSnapshotConfiguration()
        snapConfig.rect = CGRect(x: 0, y: 0, width: size, height: size)
        snapConfig.snapshotWidth = NSNumber(value: pixelSize)

        let snapshotImage = try await webView.takeSnapshot(configuration: snapConfig)
        #if os(macOS)
        guard let cgImage = snapshotImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw ServerIconError.svgRenderFailed
        }
        #elseif os(iOS)
        guard let cgImage = snapshotImage.cgImage else {
            throw ServerIconError.svgRenderFailed
        }
        #endif
        return cgImage
    }
    #endif

    private nonisolated static func encodeNormalizedIcon(from cgImage: CGImage, maxPixelSize: Int) throws -> Data {
        let resized = resizeIfNeeded(cgImage, maxPixelSize: maxPixelSize)
        let transparent = detectTransparency(in: resized)

        if let png = encodeImage(resized, type: UTType.png.identifier as CFString, quality: nil) {
            if png.count <= 36_000 {
                return png
            }
            if !transparent,
               let jpg = encodeImage(resized, type: UTType.jpeg.identifier as CFString, quality: 0.84)
            {
                return jpg
            }
            // Transparent PNG larger than 36 KB: downscale slightly so iCloud KVS stays tiny.
            let smaller = resizeIfNeeded(resized, maxPixelSize: 96)
            if let smallerPNG = encodeImage(smaller, type: UTType.png.identifier as CFString, quality: nil) {
                return smallerPNG
            }
            return png
        }
        throw ServerIconError.unsupportedImage
    }

    private nonisolated static func resizeIfNeeded(_ image: CGImage, maxPixelSize: Int) -> CGImage {
        let w = image.width
        let h = image.height
        let maxSide = max(w, h)
        guard maxSide > maxPixelSize, maxSide > 0 else { return image }

        let scale = CGFloat(maxPixelSize) / CGFloat(maxSide)
        let targetW = max(1, Int((CGFloat(w) * scale).rounded()))
        let targetH = max(1, Int((CGFloat(h) * scale).rounded()))
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }

        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage() ?? image
    }

    private nonisolated static func detectTransparency(in image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            break
        }
        // Inspect a small 32x32 RGBA sample to tell whether any pixel is actually transparent.
        let sampleW = min(image.width, 32)
        let sampleH = min(image.height, 32)
        guard sampleW > 0, sampleH > 0 else { return false }
        var bytes = [UInt8](repeating: 255, count: sampleW * sampleH * 4)
        let ok = bytes.withUnsafeMutableBytes { buf -> Bool in
            guard let ptr = buf.baseAddress,
                  let ctx = CGContext(
                      data: ptr,
                      width: sampleW,
                      height: sampleH,
                      bitsPerComponent: 8,
                      bytesPerRow: sampleW * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  )
            else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))
            return true
        }
        guard ok else { return false }
        for idx in stride(from: 3, to: bytes.count, by: 4) {
            if bytes[idx] < 245 {
                return true
            }
        }
        return false
    }

    private nonisolated static func encodeImage(_ image: CGImage, type: CFString, quality: CGFloat?) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type, 1, nil) else { return nil }
        if let quality {
            let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
            CGImageDestinationAddImage(dest, image, props as CFDictionary)
        } else {
            CGImageDestinationAddImage(dest, image, nil)
        }
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}

#if canImport(WebKit)
@MainActor
private final class SVGNavigationDelegate: NSObject, WKNavigationDelegate {
    var onFinish: ((Result<Void, Error>) -> Void)?
    private var completed = false

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finish(.success(()))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(ServerIconError.svgRenderFailed))
    }

    private func finish(_ result: Result<Void, Error>) {
        guard !completed else { return }
        completed = true
        onFinish?(result)
        onFinish = nil
    }
}
#endif
