//
//  AudioEngine.swift
//  NucleantAudio
//
//  A processor played where it is made, steered by commands: the main
//  actor never renders a sample and never reaches into it. Everywhere but
//  the web it is made in this process and plays on the output's audio
//  thread, as `AudioPlayer`'s does. On the web it is made in a wasm module
//  of its own, which the browser's audio worklet runs on its audio thread:
//  the page's main thread only posts it commands, so however busy a frame
//  keeps the page, the sound goes on.
//

import AudioProtocols

/// Plays a commanded processor through the default output, made where it
/// plays and told what to do with `send`.
///
/// On the web the processor runs in a wasm module of its own — `module`,
/// where the page finds it — built from the same processor type, with
/// the three exports a `WorkletAudioHost` is called through. Everywhere
/// else `module` is not used.
@MainActor
public final class AudioEngine<Processor: CommandedAudioProcessor> {
    private let output: PlatformCommandedAudioOutput<Processor>
    public let channels: Int
    public private(set) var isRunning = false

    /// Opens the default output with `channels` channels. Nothing sounds
    /// until `start()`.
    public init(channels: Int = 1, module: String) throws {
        self.channels = max(1, channels)
        output = try PlatformCommandedAudioOutput(channels: max(1, channels), module: module)
    }

    /// The rate the processor renders at.
    public var sampleRate: Double { output.sampleRate }

    public func start() throws {
        guard !isRunning else { return }
        try output.start()
        isRunning = true
    }

    public func stop() {
        guard isRunning else { return }
        output.stop()
        isRunning = false
    }

    /// `command` for the processor, done before its next buffer.
    public func send(_ command: Processor.Command) {
        output.send(command)
    }
}
