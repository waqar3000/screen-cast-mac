import XCTest
@testable import ScreenCast

final class OutputSizeTests: XCTestCase {
    /// Display-sized sources shrink to fit 1080p, keeping their shape and even sizes for H.264.
    func testDisplayFitsIn1080p() {
        let size = ScreenStreamer.outputSize(for: CGSize(width: 2560, height: 1440))
        XCTAssertEqual(size, CGSize(width: 1920, height: 1080))
    }

    /// A wide window is limited by width, a tall one by height, and both stay proportional.
    func testWindowKeepsAspectRatio() {
        let wide = ScreenStreamer.outputSize(for: CGSize(width: 1200, height: 300))
        XCTAssertEqual(wide.width / wide.height, 4, accuracy: 0.05)
        XCTAssertLessThanOrEqual(wide.width, 1920)

        let tall = ScreenStreamer.outputSize(for: CGSize(width: 300, height: 1600))
        XCTAssertEqual(tall.height, 1080)
        XCTAssertEqual(tall.width / tall.height, 300.0 / 1600.0, accuracy: 0.05)
    }

    /// Small windows upscale to fill the box, so they're readable on the TV.
    func testSmallWindowUpscales() {
        let size = ScreenStreamer.outputSize(for: CGSize(width: 480, height: 270))
        XCTAssertEqual(size, CGSize(width: 1920, height: 1080))
    }

    /// H.264 needs even dimensions, whatever the source size.
    func testSizesAreEven() {
        for width in stride(from: 64.0, through: 2000.0, by: 137.0) {
            for height in stride(from: 64.0, through: 1600.0, by: 127.0) {
                let size = ScreenStreamer.outputSize(for: CGSize(width: width, height: height))
                XCTAssertEqual(Int(size.width) % 2, 0, "odd width for \(width)×\(height)")
                XCTAssertEqual(Int(size.height) % 2, 0, "odd height for \(width)×\(height)")
                XCTAssertGreaterThanOrEqual(size.width, 2)
                XCTAssertGreaterThanOrEqual(size.height, 2)
            }
        }
    }
}
