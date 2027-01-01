import AVFoundation
import IntervalCore
import XCTest
@testable import IntervalTracker

@MainActor
final class SoundBankTests: XCTestCase {
    func testTonesFillTheirSlots() throws {
        let bank = SoundBank(log: AudioLog())
        for sound in [Sound.tick, .phaseChange, .finish] {
            let buffer = try XCTUnwrap(bank[sound], "\(sound) has no buffer")
            XCTAssertEqual(seconds(of: buffer), sound.slot, accuracy: 0.01, "\(sound)")
            XCTAssertGreaterThan(peak(of: buffer), 0.1, "\(sound) is silent")
        }
    }

    func testChimesRingOutBeforeTheNextCue() throws {
        let bank = SoundBank(log: AudioLog())
        for sound in [Sound.tick, .phaseChange, .finish] {
            let buffer = try XCTUnwrap(bank[sound])
            let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            let quarter = samples.count / 4
            let strike = samples.prefix(quarter).map(abs).max()!
            XCTAssertLessThan(samples.suffix(quarter).map(abs).max()!, strike / 2, "\(sound)")
            XCTAssertLessThan(peak(of: buffer), 1)
            XCTAssertEqual(samples.first, 0)
            XCTAssertEqual(samples.last, 0)
        }
    }

    func testBeepsAndVoiceStayWithinThreeDecibelsOfEachOther() async throws {
        let bank = SoundBank(log: AudioLog())
        let sounds = Session(.norwegian4x4, cues: CuePreferences(), startingAt: .now).vocabulary
        await bank.prepare(sounds)
        func level(_ sound: Sound) throws -> Float {
            let buffer = try XCTUnwrap(bank[sound])
            let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            XCTAssertEqual(samples.first, 0)
            XCTAssertEqual(samples.last, 0)
            let energy = samples.reduce(Float.zero) { $0 + $1 * $1 }
            return 10 * log10(energy / Float(samples.count))
        }
        let reference = try level(.tick)
        for sound in sounds {
            XCTAssertEqual(try level(sound), reference, accuracy: 3, "\(sound)")
        }
    }

    func testCoachCoversAllRoundsBothWarningsAndDailyStretch() async throws {
        var timer = Workout.norwegian4x4
        guard case .intervals(var intervals) = timer.plan else { return XCTFail("Expected intervals") }
        intervals.rounds = try XCTUnwrap(Count(Count.range.upperBound))
        timer.plan = .intervals(intervals)
        var sounds = Set<Sound>()
        for workout in [timer, .dailyStretch] {
            for warning in [HeadsUp.ten, .thirty] {
                let session = Session(workout, cues: CuePreferences(headsUp: warning), startingAt: .now)
                sounds.formUnion(session.vocabulary)
            }
        }
        for case .voice(let phrase) in sounds {
            let samples = await Coach.samples(for: phrase)
            let clip = try XCTUnwrap(samples, phrase.text)
            XCTAssertGreaterThan(clip.map(abs).max() ?? 0, 0.3, phrase.text)
            XCTAssertLessThan(Double(clip.count) / 44_100, phrase.slot, phrase.text)
        }
    }

    func testCustomNameStillUsesSpeech() async throws {
        let name = Utterance("Seated shoulder rolls")
        let clip = await Coach.samples(for: name)
        XCTAssertNil(clip)
        let bank = SoundBank(log: AudioLog())
        await bank.prepare([.voice(name)])
        guard let buffer = bank[.voice(name)] else { throw XCTSkip("Speech service unavailable") }
        XCTAssertGreaterThan(peak(of: buffer), 0.3)
        XCTAssertLessThanOrEqual(seconds(of: buffer), name.slot)
    }

    func testVoicePhrasesRenderWithinTheirSlots() async throws {
        let phrases = try await rendered(.norwegian4x4)
        XCTAssertEqual(phrases.count, 9, "warm-up, get ready, rounds one to three, last round, rest, cool-down, complete")
        for phrase in phrases {
            XCTAssertLessThanOrEqual(seconds(of: phrase.buffer), phrase.sound.slot + 0.001, "\(phrase.sound)")
            XCTAssertGreaterThan(seconds(of: phrase.buffer), 0.15, "\(phrase.sound)")
        }
    }

    /// The heads-up is two short sentences with a pause between them, which is the longest an
    /// interval timer says. A buffer that fills its slot to the last sample was cut.
    func testBothHeadsUpPhrasesAreSpokenInFull() async throws {
        for headsUp in [HeadsUp.ten, .thirty] {
            let phrases = try await rendered(.norwegian4x4, cues: CuePreferences(headsUp: headsUp))
            let phrase = try XCTUnwrap(phrases.first { "\($0.sound)".contains("Get ready") }, "\(headsUp)")
            let slot = Int(phrase.sound.slot * phrase.buffer.format.sampleRate)
            XCTAssertLessThan(Int(phrase.buffer.frameLength), slot, "\(phrase.sound) ran to \(phrase.sound.slot) s and was cut")
        }
    }

    /// A stretch name is free text, and the schedule gives it a slot worked out from its length alone.
    /// A buffer that fills its slot to the last sample was cut, so part of the name would go unheard.
    func testEveryDailyStretchNameIsSpokenInFull() async throws {
        let phrases = try await rendered(.dailyStretch)
        XCTAssertEqual(phrases.count, 14, "seven names, a name for each side of three more stretches, complete")
        XCTAssertEqual(phrases.first?.sound, .voice(Utterance("Cat-Cow")), "the first name a run needs is rendered first")
        for phrase in phrases {
            let slot = Int(phrase.sound.slot * phrase.buffer.format.sampleRate)
            XCTAssertLessThan(Int(phrase.buffer.frameLength), slot, "\(phrase.sound) ran to \(phrase.sound.slot) s and was cut")
            XCTAssertGreaterThan(seconds(of: phrase.buffer), 0.15, "\(phrase.sound)")
        }
    }

    private func rendered(_ workout: Workout, cues: CuePreferences = CuePreferences()) async throws -> [(sound: Sound, buffer: AVAudioPCMBuffer)] {
        let log = AudioLog()
        let bank = SoundBank(log: log)
        let vocabulary = Session(workout, cues: cues, startingAt: .now).vocabulary
        let voices = vocabulary.filter { if case .voice = $0 { true } else { false } }

        await bank.prepare(vocabulary)
        let phrases = try voices.map { sound in
            (sound: sound, buffer: try XCTUnwrap(bank[sound], "\(sound)"))
        }
        return phrases
    }

    private func seconds(of buffer: AVAudioPCMBuffer) -> Double {
        Double(buffer.frameLength) / buffer.format.sampleRate
    }

    private func peak(of buffer: AVAudioPCMBuffer) -> Float {
        let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        return samples.map(abs).max() ?? 0
    }
}
