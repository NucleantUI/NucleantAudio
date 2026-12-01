//
//  CommandedAudioTests.swift
//  NucleantAudio
//
//  A processor steered by commands: what a command sets is what it renders,
//  in the box an output renders through as in the worklet's host; numbers
//  that are no command are let go, and the host never writes past its
//  buffer.
//

import NucleantAudio
import Testing

/// Renders a level a command sets, and counts its buffers.
struct LevelProcessor: CommandedAudioProcessor {
    enum Command: AudioCommand {
        case level(Int32)

        var code: SIMD2<Int32> {
            switch self {
            case .level(let value): SIMD2(1, value)
            }
        }

        init?(code: SIMD2<Int32>) {
            guard code.x == 1 else { return nil }
            self = .level(code.y)
        }

        init(level: Int32) {
            self = .level(level)
        }
    }

    var level: Float = 0
    var buffers = 0

    init() {}

    mutating func perform(_ command: Command) {
        switch command {
        case .level(let value): level = Float(value)
        }
    }

    mutating func process(into buffer: inout MutableSpan<Float>, channels: Int, sampleRate: Double) {
        buffers += 1
        for index in 0..<buffer.count {
            buffer[index] = level
        }
    }
}

@Suite
struct CommandedAudioTests {
    @Test func aCommandSetsWhatTheBoxRendersNext() {
        let box = CommandedProcessorBox<LevelProcessor>()
        box.perform(LevelProcessor.Command(level: 2))
        var samples = [Float](repeating: -1, count: 16)
        samples.withUnsafeMutableBufferPointer { buffer in
            var span = buffer.mutableSpan
            box.render(into: &span, channels: 2, sampleRate: 48_000)
        }
        #expect(samples.allSatisfy { $0 == 2 })
    }

    @Test func theWorkletsHostRendersWhatACommandSet() {
        let host = WorkletAudioHost<LevelProcessor>(sampleRate: 48_000, channels: 2, capacity: 128)
        host.perform(code: SIMD2(1, 3))
        let samples = UnsafeBufferPointer(start: host.render(frames: 128), count: 256)
        #expect(samples.allSatisfy { $0 == 3 })
    }

    @Test func numbersThatAreNoCommandAreLetGo() {
        let host = WorkletAudioHost<LevelProcessor>(sampleRate: 48_000, channels: 1, capacity: 8)
        host.perform(code: SIMD2(1, 5))
        host.perform(code: SIMD2(7, 9))
        let samples = UnsafeBufferPointer(start: host.render(frames: 8), count: 8)
        #expect(samples.allSatisfy { $0 == 5 })
    }

    @Test func theHostRendersNoMoreThanItHasRoomFor() {
        let host = WorkletAudioHost<LevelProcessor>(sampleRate: 48_000, channels: 2, capacity: 4)
        host.perform(code: SIMD2(1, 1))
        // Asked for more than its buffer holds, it fills its buffer and no
        // more; asked for none, it renders none.
        let samples = UnsafeBufferPointer(start: host.render(frames: 4096), count: 8)
        #expect(samples.allSatisfy { $0 == 1 })
        _ = host.render(frames: 0)
    }
}
