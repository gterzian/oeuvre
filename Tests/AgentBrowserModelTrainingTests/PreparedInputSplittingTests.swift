import XCTest
import MLX
import MLXLMCommon
@testable import AgentBrowserModel

/// The split decides whether a warm cache is reused or the whole transcript is
/// re-prefilled. Getting its arithmetic wrong does not throw: it hands the model
/// a payload whose placeholders no longer match its prompt, so the cases below
/// cover both the carve and every boundary the carve must refuse.
final class PreparedInputSplittingTests: XCTestCase {
    private let imageToken = 99
    private let videoToken = 98
    private let plainToken = 1

    /// The carve is arithmetic on array shapes, so it needs no GPU; running it on
    /// the CPU keeps the suite runnable where the Metal frontend cache cannot be
    /// written, as inside another sandbox.
    private func onCPU<T>(_ body: () throws -> T) rethrows -> T {
        try Device.withDefaultDevice(.init(.cpu), body)
    }

    private func preparedInput(
        tokens: [Int],
        frames: [THW],
        pixelRows: Int,
        uniformMask: Bool = true
    ) -> LMInput {
        let mask: MLXArray?
        if uniformMask {
            mask = ones([1, tokens.count]).asType(.int32)
        } else {
            var values = Array(repeating: Int32(1), count: tokens.count)
            values[tokens.count - 1] = 0
            mask = MLXArray(values).expandedDimensions(axis: 0)
        }
        return LMInput(
            text: .init(
                tokens: MLXArray(tokens.map { Int32($0) }).expandedDimensions(axis: 0),
                mask: mask),
            image: .init(
                pixels: ones([pixelRows, 8]), positionIds: nil, frames: frames))
    }

    private func split(_ input: LMInput, droppingFirst prefixTokenCount: Int) -> LMInput? {
        qwenVLSuffix(
            of: input,
            droppingFirst: prefixTokenCount,
            imageTokenID: imageToken,
            videoTokenID: videoToken,
            mergeSize: 2)
    }

    func testSuffixDropsTheImageTheCacheAlreadyCovers() throws {
        try onCPU {
            // Two images of one placeholder each: a 2 by 2 grid over a merge of 2.
            let input = preparedInput(
                tokens: [plainToken, imageToken, plainToken, imageToken, plainToken],
                frames: [THW(1, 2, 2), THW(1, 2, 2)],
                pixelRows: 8)

            let suffix = try XCTUnwrap(split(input, droppingFirst: 2))

            XCTAssertEqual(
                suffix.text.tokens.asArray(Int.self), [plainToken, imageToken, plainToken])
            XCTAssertEqual(suffix.image?.frames?.count, 1)
            XCTAssertEqual(suffix.image?.pixels.dim(0), 4)
            XCTAssertEqual(suffix.image?.pixels.dim(1), 8)
            XCTAssertEqual(suffix.text.mask?.size, 3)
        }
    }

    func testSuffixKeepsEveryImageWhenThePrefixCoversNone() throws {
        try onCPU {
            let input = preparedInput(
                tokens: [plainToken, imageToken, plainToken],
                frames: [THW(1, 2, 2)],
                pixelRows: 4)

            let suffix = try XCTUnwrap(split(input, droppingFirst: 1))

            XCTAssertEqual(suffix.image?.frames?.count, 1)
            XCTAssertEqual(suffix.image?.pixels.dim(0), 4)
            XCTAssertEqual(suffix.text.tokens.asArray(Int.self), [imageToken, plainToken])
        }
    }

    func testBoundaryInsideAnImageBlockIsRefused() {
        onCPU {
            // An image of two placeholders over an 8 row pixel buffer: a boundary
            // between them would keep a partial set of placeholders.
            let input = preparedInput(
                tokens: [plainToken, imageToken, imageToken, plainToken],
                frames: [THW(1, 4, 2)],
                pixelRows: 8)

            XCTAssertNil(split(input, droppingFirst: 2))
        }
    }

    func testSuffixWithNoImageLeftIsRefused() {
        onCPU {
            // The caller falls back to a full prefill rather than sending an
            // image-free suffix that the cache cannot anchor.
            let input = preparedInput(
                tokens: [imageToken, plainToken],
                frames: [THW(1, 2, 2)],
                pixelRows: 4)

            XCTAssertNil(split(input, droppingFirst: 1))
        }
    }

    func testPayloadThatDoesNotDescribeEveryPlaceholderIsRefused() {
        onCPU {
            // Two image placeholders in the prompt, one image in the payload.
            let input = preparedInput(
                tokens: [plainToken, imageToken, imageToken, plainToken],
                frames: [THW(1, 2, 2)],
                pixelRows: 4)

            XCTAssertNil(split(input, droppingFirst: 2))
        }
    }

    func testVideoPlaceholderIsRefused() {
        onCPU {
            let input = preparedInput(
                tokens: [plainToken, videoToken, plainToken],
                frames: [THW(1, 2, 2)],
                pixelRows: 4)

            XCTAssertNil(split(input, droppingFirst: 1))
        }
    }

    func testPaddingMaskIsRefused() {
        onCPU {
            let input = preparedInput(
                tokens: [plainToken, imageToken, plainToken],
                frames: [THW(1, 2, 2)],
                pixelRows: 4,
                uniformMask: false)

            XCTAssertNil(split(input, droppingFirst: 2))
        }
    }

    func testBoundaryAtEitherEndIsRefused() {
        onCPU {
            let input = preparedInput(
                tokens: [plainToken, imageToken, plainToken],
                frames: [THW(1, 2, 2)],
                pixelRows: 4)

            XCTAssertNil(split(input, droppingFirst: 0))
            XCTAssertNil(split(input, droppingFirst: 3))
        }
    }
}
