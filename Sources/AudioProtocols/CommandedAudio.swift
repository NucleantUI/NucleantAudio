//
//  CommandedAudio.swift
//  NucleantAudio
//
//  A processor the main actor steers with commands and never reaches into:
//  it is made where it plays, and plays there, its commands arriving
//  between its buffers. On most platforms that is this process's audio
//  thread. On the web it is the browser's audio thread, in a wasm module of
//  the processor's own that the audio worklet runs — where no closure and no
//  reference can follow it, and a command is two whole numbers.
//
//  What every platform shares: the protocols; the processor played in this
//  process (`LocalCommandedOutput`), for every platform whose output calls
//  back on its own audio thread; and the processor's side of a worklet
//  (`WorkletAudioHost`), which the web's module is built around.
//

import Foundation

/// What the main actor asks of a commanded processor, as two whole numbers,
/// and back.
public protocol AudioCommand: Sendable {
    /// The command as two whole numbers: what it is, and its value.
    var code: SIMD2<Int32> { get }

    /// The command two whole numbers say, or nil if they say none.
    init?(code: SIMD2<Int32>)
}

/// A processor steered by commands: made where it plays, told what to do
/// between its buffers, and never reached into.
public protocol CommandedAudioProcessor: AudioProcessor {
    associatedtype Command: AudioCommand

    /// Made where it plays — on the web, in the audio worklet's module.
    init()

    /// Does what `command` says, between two of its buffers.
    mutating func perform(_ command: Command)
}

/// A platform's output for a commanded processor: where it is made and
/// plays.
public protocol CommandedAudioOutput: AnyObject {
    associatedtype Processor: CommandedAudioProcessor

    /// Opens the default output with `channels` channels. `module` is where
    /// the processor's own wasm module is, for the platform that plays it
    /// in a module of its own (the web); the others make it here.
    init(channels: Int, module: String) throws

    /// The rate the processor is asked to render at.
    var sampleRate: Double { get }

    func start() throws

    /// Silent at once.
    func stop()

    /// `command` for the processor, which does it before its next buffer.
    func send(_ command: Processor.Command)
}

/// A commanded processor and the lock around it: its output renders it on
/// the audio thread, and the main actor's commands reach it between
/// buffers. Every access goes through the lock, which is what makes the
/// `@unchecked Sendable` true.
public final class CommandedProcessorBox<Processor: CommandedAudioProcessor>: AudioRenderer, @unchecked Sendable {
    private let lock = NSLock()
    private var processor = Processor()

    public init() {}

    public func render(into buffer: inout MutableSpan<Float>, channels: Int, sampleRate: Double) {
        lock.lock()
        defer { lock.unlock() }
        processor.process(into: &buffer, channels: channels, sampleRate: sampleRate)
    }

    /// Does `command`, between two buffers.
    public func perform(_ command: Processor.Command) {
        lock.lock()
        defer { lock.unlock() }
        processor.perform(command)
    }
}

/// A commanded processor played in this process, by `Output` on its own
/// audio thread: what every platform but the web plays one with.
public final class LocalCommandedOutput<Processor: CommandedAudioProcessor, Output: AudioOutput>: CommandedAudioOutput
where Output.Renderer == CommandedProcessorBox<Processor> {
    private let box = CommandedProcessorBox<Processor>()
    private let output: Output

    /// `module` is not needed: the processor is made here.
    public init(channels: Int, module: String) throws {
        output = try Output(channels: channels, renderer: box)
    }

    public var sampleRate: Double { output.sampleRate }

    public func start() throws {
        try output.start()
    }

    public func stop() {
        output.stop()
    }

    public func send(_ command: Processor.Command) {
        box.perform(command)
    }
}

/// The processor's side of the web's audio worklet: what a wasm module of
/// its own is built around, for the worklet to run on the browser's audio
/// thread. The module exports three functions that call into one of these —
/// start, render and command — and the worklet calls them: `render` every
/// time it is asked for samples, `perform` for every command the page
/// posts it.
///
/// Its buffer is made once, at the size the worklet asks for at most, and
/// rendered into in place.
public final class WorkletAudioHost<Processor: CommandedAudioProcessor> {
    private var processor = Processor()
    private let sampleRate: Double
    private let channels: Int
    private let capacity: Int
    private let buffer: UnsafeMutableBufferPointer<Float>

    /// For a worklet at `sampleRate`, with `channels` channels, asking for
    /// `capacity` frames at most at a time.
    public init(sampleRate: Double, channels: Int, capacity: Int) {
        self.sampleRate = sampleRate
        self.channels = max(1, channels)
        self.capacity = max(1, capacity)
        buffer = .allocate(capacity: self.capacity * self.channels)
        buffer.initialize(repeating: 0)
    }

    deinit {
        buffer.deallocate()
    }

    /// `frames` frames — `capacity` at most — rendered interleaved into the
    /// buffer, and where the buffer starts: in the module's memory, which
    /// the worklet reads them from.
    public func render(frames: Int) -> UnsafeMutablePointer<Float> {
        let count = min(max(frames, 0), capacity) * channels
        let samples = UnsafeMutableBufferPointer(rebasing: buffer[0..<count])
        var span = samples.mutableSpan
        processor.process(into: &span, channels: channels, sampleRate: sampleRate)
        return buffer.baseAddress!
    }

    /// The command two whole numbers say, done before the next buffer;
    /// numbers that say none are let go.
    public func perform(code: SIMD2<Int32>) {
        guard let command = Processor.Command(code: code) else { return }
        processor.perform(command)
    }
}
