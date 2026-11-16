import Testing
import Foundation
@testable import RefStudio

@Suite("Image request planning")
struct ImageRequestPlannerTests {

    private let thumbnail = URL(string: "file:///library/Thumbnails/a.jpg")!
    private let original = URL(string: "file:///library/Originals/a.png")!

    private func plan(displayWidth: CGFloat, scale: CGFloat = 3) -> ImageRequest {
        ImageRequestPlanner.plan(
            thumbnailURL: thumbnail,
            originalURL: original,
            thumbnailMaxPixelSize: 512,
            displayWidth: displayWidth,
            displayScale: scale
        )
    }

    @Test("uses the thumbnail when the drawing is small")
    func usesThumbnailWhenSmall() {
        // 100 points at 3x is 300 pixels, comfortably inside a 512 pixel thumbnail.
        #expect(plan(displayWidth: 100).url == thumbnail)
    }

    @Test("uses the original once the thumbnail would be stretched")
    func usesOriginalWhenLarge() {
        // 400 points at 3x is 1200 pixels, well past the thumbnail.
        #expect(plan(displayWidth: 400).url == original)
    }

    @Test("decodes only as large as it will be drawn")
    func boundsTheDecode() {
        let request = plan(displayWidth: 400)
        #expect(request.maxPixelSize >= 1200)
        // Not the whole file, which could be far larger. This is what keeps a board full of
        // zoomed images from holding full size decodes in memory.
        #expect(request.maxPixelSize < 2400)
    }

    @Test("tolerates slight upscaling rather than jumping to the original")
    func toleratesSlightUpscaling() {
        // 512 times 1.5 is 768 pixels. 250 points at 3x is 750, so still the thumbnail.
        #expect(plan(displayWidth: 250).url == thumbnail)
        // 260 points at 3x is 780, past the tolerance.
        #expect(plan(displayWidth: 260).url == original)
    }

    @Test("falls back to the original when there is no thumbnail")
    func fallsBackToOriginal() {
        let request = ImageRequestPlanner.plan(
            thumbnailURL: nil,
            originalURL: original,
            thumbnailMaxPixelSize: 512,
            displayWidth: 50,
            displayScale: 3
        )
        #expect(request.url == original)
    }

    @Test("falls back to the thumbnail when there is no original")
    func fallsBackToThumbnail() {
        let request = ImageRequestPlanner.plan(
            thumbnailURL: thumbnail,
            originalURL: nil,
            thumbnailMaxPixelSize: 512,
            displayWidth: 2000,
            displayScale: 3
        )
        #expect(request.url == thumbnail)
    }

    @Test("asks for nothing when there is nothing to show")
    func handlesNoFiles() {
        let request = ImageRequestPlanner.plan(
            thumbnailURL: nil,
            originalURL: nil,
            thumbnailMaxPixelSize: 512,
            displayWidth: 400,
            displayScale: 3
        )
        #expect(request.url == nil)
    }

    /// Resizing changes the drawn width on every frame. Without a step, each of those frames
    /// would ask for a different decode size, so the image would reload and re-decode sixty times
    /// a second for no visible gain.
    @Test("a small change in size does not reload the image")
    func smallChangesDoNotReload() {
        // Deltas a drag actually produces between frames, not a deliberate large jump.
        #expect(plan(displayWidth: 400).maxPixelSize == plan(displayWidth: 402).maxPixelSize)
        #expect(plan(displayWidth: 400).url == plan(displayWidth: 402).url)
        #expect(plan(displayWidth: 900).maxPixelSize == plan(displayWidth: 902).maxPixelSize)
        // A jump big enough to cross a step does reload, which is the point of having steps.
        #expect(plan(displayWidth: 900).maxPixelSize != plan(displayWidth: 940).maxPixelSize)
    }

    @Test("a large change in size does reload")
    func largeChangesReload() {
        #expect(plan(displayWidth: 400).maxPixelSize != plan(displayWidth: 1200).maxPixelSize)
    }

    @Test("quantising rounds up and never returns zero")
    func quantiseRoundsUp() {
        #expect(ImageRequestPlanner.quantize(0) == 256)
        #expect(ImageRequestPlanner.quantize(1) == 256)
        #expect(ImageRequestPlanner.quantize(256) == 256)
        #expect(ImageRequestPlanner.quantize(257) == 512)
        #expect(ImageRequestPlanner.quantize(1000) == 1024)
    }

    @Test("an unmeasured width does not fetch the original")
    func unmeasuredWidthIsCheap() {
        // Before layout the width is zero. Loading originals at that point would be wasted work
        // on every cell that scrolls past.
        #expect(plan(displayWidth: 0).url == thumbnail)
    }
}
