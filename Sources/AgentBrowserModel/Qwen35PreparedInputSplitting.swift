import MLX
import MLXLMCommon
import MLXVLM

// `ChatSession` reuses a warm cache only when the model can carve an
// image-bearing suffix at a token boundary; without `PreparedInputSplitting` on
// the model it rebuilds the cache and re-prefills the whole transcript, images
// included, on every turn. `mlx-swift-lm` ships that conformance for `Qwen25VL`
// only, and `QwenVL.splitPreparedInput` is internal to the package, so the
// carve is written here against the layout `Qwen3VLProcessor` produces
// (`pixels` holds each image's patch rows concatenated in prompt order and
// `frames` carries one `THW` per image) and the block-diagonal attention the
// Qwen3-VL tower applies per image (`cuSeqlens` in `Qwen3VL.swift`), which is
// what makes dropping a cached image leave the remaining features unchanged.
extension Qwen35: @retroactive PreparedInputSplitting {
    public func splitPreparedInput(_ input: LMInput, droppingFirst prefixTokenCount: Int)
        -> LMInput?
    {
        qwenVLSuffix(
            of: input,
            droppingFirst: prefixTokenCount,
            imageTokenID: config.imageTokenId,
            videoTokenID: config.videoTokenId,
            mergeSize: config.visionConfiguration.spatialMergeSize)
    }
}

/// The suffix of a Qwen VL prepared input beginning at `prefixTokenCount`,
/// carrying only the images whose placeholders fall inside it.
///
/// Returning nil means the input cannot be split at that boundary and the caller
/// must fall back to a full prefill.
func qwenVLSuffix(
    of input: LMInput,
    droppingFirst prefixTokenCount: Int,
    imageTokenID: Int,
    videoTokenID: Int,
    mergeSize: Int
) -> LMInput? {
    // Audio and video carry state this carve does not account for.
    guard input.audio == nil, input.video == nil else { return nil }

    let tokens = input.text.tokens
    // Only the processor's `[1, seq]` layout: a rank-1 suffix would route to the
    // cold prefill path, which positions from zero against a warm cache.
    guard tokens.ndim == 2, tokens.dim(0) == 1 else { return nil }
    let tokenIDs = tokens.asArray(Int.self)
    guard prefixTokenCount > 0, prefixTokenCount < tokenIDs.count else { return nil }

    // The processor pairs media with an all-ones mask; anything else is a real
    // padding mask that would change the placeholder arithmetic below.
    if let mask = input.text.mask {
        guard mask.size == tokenIDs.count,
            mask.asType(.int32).asArray(Int32.self).allSatisfy({ $0 == 1 })
        else { return nil }
    }
    guard !tokenIDs.contains(videoTokenID) else { return nil }

    guard let image = input.image, image.positionIds == nil, let frames = image.frames,
        !frames.isEmpty
    else { return nil }

    let mergeLength = mergeSize * mergeSize
    guard mergeLength > 0 else { return nil }

    // A `t > 1` grid is a temporal stack, and the language model is handed no
    // video grid for it, so its positions are degenerate.
    var placeholderCounts: [Int] = []
    var rowCounts: [Int] = []
    for frame in frames {
        guard frame.t == 1, frame.product > 0, frame.product % mergeLength == 0 else {
            return nil
        }
        placeholderCounts.append(frame.product / mergeLength)
        rowCounts.append(frame.product)
    }

    // The payload must describe exactly the placeholders in the prompt, and the
    // rows must account for the whole pixel buffer.
    let placeholderCount = tokenIDs.reduce(0) { $0 + ($1 == imageTokenID ? 1 : 0) }
    guard placeholderCounts.reduce(0, +) == placeholderCount else { return nil }
    guard image.pixels.ndim == 2, image.pixels.dim(0) == rowCounts.reduce(0, +) else {
        return nil
    }

    let cachedPlaceholders = tokenIDs.prefix(prefixTokenCount).reduce(0) {
        $0 + ($1 == imageTokenID ? 1 : 0)
    }
    var consumedPlaceholders = 0
    var consumedRows = 0
    var droppedImages = 0
    while droppedImages < frames.count, consumedPlaceholders < cachedPlaceholders {
        consumedPlaceholders += placeholderCounts[droppedImages]
        consumedRows += rowCounts[droppedImages]
        droppedImages += 1
    }
    // Overshoot means the boundary landed inside a media block, where a partial set
    // of placeholders would line up with neither the feature merge nor the
    // position walk.
    guard consumedPlaceholders == cachedPlaceholders else { return nil }

    let remainingFrames = Array(frames[droppedImages...])
    guard !remainingFrames.isEmpty else { return nil }

    let suffixIDs = Array(tokenIDs[prefixTokenCount...])
    let suffixTokens = MLXArray(suffixIDs).expandedDimensions(axis: 0)
    var suffixMask: MLXArray?
    if let mask = input.text.mask {
        suffixMask = ones([1, suffixIDs.count]).asType(mask.dtype)
    }
    return LMInput(
        text: .init(tokens: suffixTokens, mask: suffixMask),
        image: .init(
            pixels: image.pixels[consumedRows ..< image.pixels.dim(0), 0...],
            positionIds: nil,
            frames: remainingFrames))
}
