import XCTest
import MLX
import MLXNN
import MLXOptimizers
@testable import AgentBrowserModel

final class TrainingTests: XCTestCase {
    func testTargetBoundaryExcludesNextTurnGenerationPrompt() throws {
        let prompt: [Int32] = [1, 2, 3]
        let target: [Int32] = [10, 11, 12]
        let generationPrompt = prompt
        let full = prompt + target + generationPrompt

        let boundary = try TrainingTargetBoundary.resolve(
            prompt: prompt,
            full: full
        )

        XCTAssertEqual(boundary.labelCount, target.count)
        XCTAssertEqual(
            Array(full[boundary.promptEnd ..< boundary.targetEnd]),
            target
        )
        XCTAssertEqual(
            Array(full[boundary.inputStart ..< boundary.inputEnd]),
            [prompt.last!] + Array(target.dropLast())
        )
    }

    func testTargetBoundaryRejectsAmbiguousEnd() {
        XCTAssertThrowsError(
            try TrainingTargetBoundary.resolve(
                prompt: [1, 2],
                full: [1, 2, 10, 11]
            )
        )
    }

    func testTargetPartsBracketTheToolCallWhenItFollowsTheProse() {
        // Two prompt tokens, three target tokens of prose, then the call.
        let full: [Int32] = [0, 1, 100, 101, 102, 5, 6]
        let prose: [Int32] = [0, 1, 100, 5, 6]
        let boundary = TrainingTargetBoundary(promptEnd: 2, targetEnd: 7)

        let parts = TrainingTargetParts.resolve(
            full: full,
            prose: prose,
            target: boundary
        )

        XCTAssertEqual(parts, TrainingTargetParts(decisionStart: 3, decisionEnd: 5))
        XCTAssertEqual(parts?.tokenCount, 2)
    }

    func testTargetPartsBracketTheToolCallWhenItPrecedesTheProse() {
        let full: [Int32] = [0, 1, 100, 101, 5, 6]
        let prose: [Int32] = [0, 1, 5, 6]
        let boundary = TrainingTargetBoundary(promptEnd: 2, targetEnd: 6)

        let parts = TrainingTargetParts.resolve(
            full: full,
            prose: prose,
            target: boundary
        )

        XCTAssertEqual(parts, TrainingTargetParts(decisionStart: 2, decisionEnd: 4))
    }

    func testTargetPartsAreNilWhenTheRendersShareEveryToken() {
        let tokens: [Int32] = [0, 1, 100, 101, 5, 6]
        let boundary = TrainingTargetBoundary(promptEnd: 2, targetEnd: 6)

        XCTAssertNil(
            TrainingTargetParts.resolve(
                full: tokens,
                prose: tokens,
                target: boundary
            )
        )
    }

    func testTargetPartsNeverLeaveTheTargetTurn() {
        // A prose render that shares only the prompt with the full one cannot
        // bracket a call, so the turn is reported whole rather than guessed.
        let full: [Int32] = [0, 1, 100, 101, 5, 6]
        let prose: [Int32] = [0, 1, 7, 8, 9]
        let boundary = TrainingTargetBoundary(promptEnd: 2, targetEnd: 6)

        let parts = TrainingTargetParts.resolve(
            full: full,
            prose: prose,
            target: boundary
        )

        XCTAssertEqual(parts, TrainingTargetParts(decisionStart: 2, decisionEnd: 6))
    }

    func testDatasetHashIsStableAndOrderSensitive() {
        let hashes = [
            "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        ]

        XCTAssertEqual(TrainingDigest.dataset(hashes), TrainingDigest.dataset(hashes))
        XCTAssertNotEqual(
            TrainingDigest.dataset(hashes),
            TrainingDigest.dataset(Array(hashes.reversed()))
        )
    }

    func testRestoredAdamStateProducesTheNextUninterruptedUpdate() throws {
        let uninterruptedModel = TinyModel()
        let uninterruptedOptimizer = Adam(learningRate: 0.01)
        let firstGradient = uninterruptedModel.trainableParameters().mapValues {
            MLXArray.ones(like: $0) * 0.5
        }
        let secondGradient = uninterruptedModel.trainableParameters().mapValues {
            MLXArray.ones(like: $0) * 0.25
        }
        uninterruptedOptimizer.update(model: uninterruptedModel, gradients: firstGradient)
        uninterruptedOptimizer.update(model: uninterruptedModel, gradients: secondGradient)
        eval(uninterruptedModel, uninterruptedOptimizer)

        let savedWeight = uninterruptedModel.weight + MLXArray(Float(0))
        let savedOptimizer = uninterruptedOptimizer.innerState().map {
            $0 + MLXArray.zeros(like: $0)
        }
        eval(savedWeight, savedOptimizer)

        let resumedModel = TinyModel()
        resumedModel.weight._updateInternal(savedWeight)
        let resumedOptimizer = Adam(learningRate: 0.01)
        try ModelRuntime.restoreOptimizerState(
            model: resumedModel,
            optimizer: resumedOptimizer,
            arrays: savedOptimizer
        )

        uninterruptedOptimizer.update(model: uninterruptedModel, gradients: firstGradient)
        resumedOptimizer.update(
            model: resumedModel,
            gradients: resumedModel.trainableParameters().mapValues {
                MLXArray.ones(like: $0) * 0.5
            }
        )
        eval(uninterruptedModel, uninterruptedOptimizer, resumedModel, resumedOptimizer)

        XCTAssertEqual(
            uninterruptedModel.weight.asArray(Float.self),
            resumedModel.weight.asArray(Float.self)
        )
        for (expected, actual) in zip(
            uninterruptedOptimizer.innerState(),
            resumedOptimizer.innerState()
        ) {
            XCTAssertTrue(allClose(expected, actual, rtol: 0, atol: 0).item(Bool.self))
        }
    }

    func testRestoredMLXRandomStateProducesTheSameNextKey() throws {
        let uninterrupted = MLXRandom.RandomState(seed: 41)
        _ = uninterrupted.next()
        let current = try XCTUnwrap(uninterrupted.innerState().first)
        let saved = current + MLXArray.zeros(like: current)
        eval(saved)

        let resumed = MLXRandom.RandomState(seed: 0)
        resumed.innerState().first?._updateInternal(saved)
        let expected = uninterrupted.next()
        let actual = resumed.next()
        eval(expected, actual)

        XCTAssertEqual(expected.asArray(UInt32.self), actual.asArray(UInt32.self))
    }
}

private final class TinyModel: Module {
    let weight = MLXArray([0.0, 0.0] as [Float])
}
