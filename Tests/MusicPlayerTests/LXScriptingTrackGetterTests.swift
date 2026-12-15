#if os(macOS)
import AppKit
import Foundation
import Testing
import LXMusicPlayer

private final class StubMusicArtwork: NSObject {
    @objc let data: Any?

    init(data: Any?) {
        self.data = data
    }
}

private final class StubAppleMusicTrack: NSObject {
    @objc let persistentID: String
    @objc let artworks: [StubMusicArtwork]

    init(persistentID: String, artworks: [StubMusicArtwork]) {
        self.persistentID = persistentID
        self.artworks = artworks
    }
}

private final class StubSwinsianTrack: NSObject {
    @objc let id: String
    @objc let path: String?

    init(identifier: String, path: String?) {
        self.id = identifier
        self.path = path
    }
}

@Suite("Scripting track custom getters")
struct LXScriptingTrackGetterTests {
    private static func makeTrack(className: String, scriptingTrack: NSObject) throws -> LXMusicTrack {
        let trackClass = try #require(NSClassFromString(className) as? NSObject.Type)
        let selector = NSSelectorFromString("initWithSBTrack:")
        let allocated = trackClass.perform(NSSelectorFromString("alloc")).takeUnretainedValue()
        let initialized = allocated.perform(selector, with: scriptingTrack)?.takeRetainedValue()
        return try #require(initialized as? LXMusicTrack)
    }

    private static func makeOnePixelPNGData() throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 1,
            pixelsHigh: 1,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    @Test("Apple Music track resolves NSImage artwork via artworkGetter")
    func appleMusicArtworkReturnsNSImage() throws {
        let pngData = try Self.makeOnePixelPNGData()
        let expectedImage = try #require(NSImage(data: pngData))
        let stub = StubAppleMusicTrack(
            persistentID: "0123456789ABCDEF",
            artworks: [StubMusicArtwork(data: expectedImage)]
        )

        let track = try Self.makeTrack(className: "LXAppleMusicTrack", scriptingTrack: stub)
        #expect(track.artwork === expectedImage)
    }

    @Test("Apple Music track decodes NSAppleEventDescriptor artwork via artworkGetter")
    func appleMusicArtworkDecodesAppleEventDescriptor() throws {
        let pngData = try Self.makeOnePixelPNGData()
        let descriptor = try #require(NSAppleEventDescriptor(descriptorType: 0x504E4766, data: pngData))
        let stub = StubAppleMusicTrack(
            persistentID: "0123456789ABCDEF",
            artworks: [StubMusicArtwork(data: descriptor)]
        )

        let track = try Self.makeTrack(className: "LXAppleMusicTrack", scriptingTrack: stub)
        let artwork = try #require(track.artwork)
        #expect(artwork.size.width == 1)
        #expect(artwork.size.height == 1)
    }

    @Test("Apple Music track decodes raw NSData artwork via artworkGetter")
    func appleMusicArtworkDecodesRawData() throws {
        let pngData = try Self.makeOnePixelPNGData()
        let stub = StubAppleMusicTrack(
            persistentID: "0123456789ABCDEF",
            artworks: [StubMusicArtwork(data: pngData)]
        )

        let track = try Self.makeTrack(className: "LXAppleMusicTrack", scriptingTrack: stub)
        let artwork = try #require(track.artwork)
        #expect(artwork.size.width == 1)
        #expect(artwork.size.height == 1)
    }

    @Test("Apple Music track returns nil when artworks array is empty")
    func appleMusicArtworkIsNilWhenMissing() throws {
        let stub = StubAppleMusicTrack(persistentID: "0123456789ABCDEF", artworks: [])

        let track = try Self.makeTrack(className: "LXAppleMusicTrack", scriptingTrack: stub)
        #expect(track.artwork == nil)
    }

    @Test("Swinsian track resolves fileURL via fileURLGetter")
    func swinsianFileURLUsesCustomGetter() throws {
        let stub = StubSwinsianTrack(identifier: "swinsian-1", path: "/Music/Example.flac")

        let track = try Self.makeTrack(className: "LXSwinsianTrack", scriptingTrack: stub)
        #expect(track.fileURL == URL(fileURLWithPath: "/Music/Example.flac"))
    }
}
#endif
