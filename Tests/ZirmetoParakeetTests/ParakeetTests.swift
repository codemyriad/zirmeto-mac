// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import Foundation
import CryptoKit
import ZirmetoWhistle
@testable import ZirmetoParakeet

final class ParakeetTests: XCTestCase {
    func testThreadsFollowThePerformanceCoresFromTwoToFour() {
        // 0: neither sysctl answers. 2: an Intel Mac or a small virtual one. 4: M1 to M4. 12: Max models.
        XCTAssertEqual([0,1,2,3,4,8,12].map(ParakeetEngine.threads(performanceCores:)),[2,2,2,3,4,4,4])
        XCTAssertGreaterThan(ParakeetEngine.performanceCores(),0)
    }
    func testDiarizerAndVoiceSessionThreadsFollowPerformanceCores() {
        let cores = [0,1,2,3,4,8,12]
        let expected: [Int32] = [2,2,2,3,4,4,4]
        XCTAssertEqual(cores.map(NemotronDiarizationEngine.defaultNumThreads(performanceCores:)), expected)
        XCTAssertEqual(cores.map(VoiceEmbeddingSession.defaultNumThreads(performanceCores:)), expected)
        XCTAssertEqual(NemotronDiarizationEngine.defaultNumThreads(), ParakeetEngine.defaultThreads())
        XCTAssertEqual(VoiceEmbeddingSession.defaultNumThreads(), ParakeetEngine.defaultThreads())
    }
    func testPieceTimesUseFloat32ThenDoubleAndHalfAwayRounding() throws {
        let words = try ParakeetWords.decode([
            .init(text:"▁Hel",timestamp:0.0625,duration:0.0625),
            .init(text:"lo",timestamp:0.125,duration:0.0625),
            .init(text:"!",timestamp:2,duration:1),
            .init(text:" world",timestamp:3,duration:0.25),
        ])
        XCTAssertEqual(words.map(\.word),["Hello!","world"])
        XCTAssertEqual(words.map(\.start),[0.063,3])
        XCTAssertEqual(words.map(\.end),[0.188,3.25])
    }
    func testEveryUnicodeLetterAndNumberCategoryCountsAndMarksDoNot() throws {
        for text in ["A","a","ǅ","ʰ","中","7","Ⅷ","²"] {
            let result = try ParakeetWords.decode([.init(text:" " + text,timestamp:1,duration:0.5)])
            XCTAssertEqual(result.first?.end,1.5,text)
        }
        for text in ["!","—","\u{0301}","🙂"] {
            // Trailing non-letter/number piece never extends a spoken word's end.
            let attached = try ParakeetWords.decode([
                .init(text:" a",timestamp:1,duration:0.5),
                .init(text:text,timestamp:1.5,duration:20),
            ])
            XCTAssertEqual(attached.first?.end,1.5,text)
            // Contract §3.2: a word with no letter/number piece falls back to max across all its pieces.
            let standalone = try ParakeetWords.decode([.init(text:" " + text,timestamp:1,duration:20)])
            XCTAssertEqual(standalone.first?.end,21,text)
        }
    }
    func testInvalidClockValuesNeverBecomeIntegerWordTimes() throws {
        for value: Float in [.nan,.infinity,-.infinity,-1,32] {
            XCTAssertThrowsError(try ParakeetWords.decode([.init(text:" a",timestamp:value,duration:0.1)]))
            XCTAssertThrowsError(try ParakeetWords.decode([.init(text:" a",timestamp:0,duration:value)]))
        }
    }
    func testWritableAdjacentChecksumsCannotAuthoriseAnotherRuntime() throws {
        let bytes = Data("not the pinned runtime".utf8)
        XCTAssertThrowsError(try ParakeetAssets.verifySourceLibrary(bytes,pins:ParakeetPin.runtimes["libsherpa-onnx-c-api.dylib"]!))
        var fat = Data([0xca,0xfe,0xba,0xbe,0,0,0,2])
        fat.append(Data(repeating:255,count:40))
        XCTAssertThrowsError(try ParakeetAssets.verifySourceLibrary(fat,pins:ParakeetPin.runtimes["libonnxruntime.dylib"]!))
    }
    func testSharedGoldensAreVerbatim() throws {
        let root = Bundle.module.url(forResource:"Goldens",withExtension:nil)!
        for line in try String(contentsOf:root.appendingPathComponent("SHA256SUMS"),encoding:.utf8).split(separator:"\n") {
            let fields = line.split(whereSeparator:\.isWhitespace)
            XCTAssertEqual(fields.count,2)
            let data = try Data(contentsOf:root.appendingPathComponent(String(fields[1])))
            XCTAssertEqual(ParakeetAssets.sha(data),String(fields[0]))
        }
    }
}
