//
//  WorkletCommandedOutput.swift
//  NucleantAudio
//
//  A commanded processor on the web: made and played in the browser's
//  audio worklet, on its audio thread, never on the page's. The processor
//  is built into a wasm module of its own — the module `AudioEngine` is
//  given the place of — exporting three functions around a
//  `WorkletAudioHost`: `nucleant_audio_start`, `nucleant_audio_render` and
//  `nucleant_audio_command`. The page compiles the module and hands it to
//  the worklet's processor, which instantiates it on the audio thread and,
//  each time it is asked for samples, has it render them there. The page
//  sends it commands through the worklet's port, and nothing else.
//
//  So a page kept busy — long frames, a garbage collection — never starves
//  the sound: the audio thread renders its own.
//
//  The module is a WASI reactor; the worklet's scope has no WASI, so its
//  processor gives the module what it asks of one: its writes go to the
//  console; its clocks are the date and the audio context's time, and say
//  what their resolution is (CoreFoundation, if the module has it, stops
//  dead at start without one); its randomness is `Math.random`; and
//  anything more it is told is not there.
//

import AudioProtocols
import JavaScriptKit

public final class WorkletCommandedOutput<Processor: CommandedAudioProcessor>: CommandedAudioOutput {
    public let sampleRate: Double
    private let channels: Int
    private let module: String

    /// Made at the first `start`, so a page that never plays never asks.
    private var context: JSObject?
    private var compiled: JSValue?
    private var workletLoaded = false
    private var node: JSObject?
    private var playing = false
    /// Commands sent before the worklet was there to take them.
    private var waiting: [SIMD2<Int32>] = []
    private var onGesture: JSClosure?

    public init(channels: Int, module: String) throws {
        guard JSObject.global.AudioContext.function != nil, JSObject.global.AudioWorkletNode.function != nil,
              JSObject.global.WebAssembly.object != nil
        else {
            throw AudioPlayerError.outputUnavailable("this browser has no Web Audio (AudioContext with AudioWorklet)")
        }
        sampleRate = 48_000
        self.channels = channels
        self.module = module
    }

    deinit {
        stop()
        stopWaitingForGesture()
        _ = context?.close!()
    }

    public func start() throws {
        guard !playing else { return }
        playing = true
        guard context != nil else {
            makeContext()
            return
        }
        resumeWhenAllowed()
        connect()
    }

    public func stop() {
        guard playing else { return }
        playing = false
        if let node {
            _ = node.port.postMessage("stop")
            _ = node.disconnect!()
        }
        node = nil
        // Nothing playing through it: the audio thread can rest.
        _ = context?.suspend!()
    }

    public func send(_ command: Processor.Command) {
        let code = command.code
        guard let node else {
            // Kept for the worklet, the latest ones if many come first.
            waiting.append(code)
            if waiting.count > 64 { waiting.removeFirst(waiting.count - 64) }
            return
        }
        post(code, to: node)
    }

    // MARK: Context

    /// The audio context; the processor's module, compiled here and handed
    /// to the worklet; and the worklet's script.
    private func makeContext() {
        let options = JSObject()
        options.sampleRate = .number(sampleRate)
        options.latencyHint = "interactive"
        let context = JSObject.global.AudioContext.function!.new(options)
        self.context = context
        resumeWhenAllowed()

        let fetching = JSObject.global.fetch.function!(module)
        let compiling = JSPromise(JSObject.global.WebAssembly.compileStreaming.function!(fetching).object!)!
        compiling.then(
            success: { [weak self] module in
                self?.compiled = module
                self?.connect()
                return .undefined
            },
            failure: { [module] error in
                _ = JSObject.global.console.error("[NucleantAudio] the sound's module \(module) could not be loaded:", error)
                return .undefined
            }
        )

        let type = JSObject()
        type.type = "text/javascript"
        let source = JSObject.global.Blob.function!.new([Self.worklet], type)
        let url = JSObject.global.URL.createObjectURL(source)
        let loading = JSPromise(context.audioWorklet.addModule(url).object!)!
        loading.then(
            success: { [weak self] _ in
                _ = JSObject.global.URL.revokeObjectURL(url)
                self?.workletLoaded = true
                self?.connect()
                return .undefined
            },
            failure: { error in
                _ = JSObject.global.console.error("[NucleantAudio] the output could not start:", error)
                return .undefined
            }
        )
    }

    /// Runs the context now if the page may, else from its next user gesture.
    private func resumeWhenAllowed() {
        guard let context, context.state.string != "running", onGesture == nil else { return }
        let attempt = JSClosure { [weak self] _ in
            self?.attemptResume()
            return .undefined
        }
        onGesture = attempt
        for type in Self.gestures {
            _ = JSObject.global.document.addEventListener(type, attempt, true)
        }
        attemptResume()
    }

    private func attemptResume() {
        guard let context, let resuming = JSPromise(context.resume!().object!) else { return }
        resuming.then(
            success: { [weak self] _ in
                if self?.context?.state.string == "running" { self?.stopWaitingForGesture() }
                return .undefined
            },
            failure: { _ in .undefined }
        )
    }

    private func stopWaitingForGesture() {
        guard let onGesture else { return }
        for type in Self.gestures {
            _ = JSObject.global.document.removeEventListener(type, onGesture, true)
        }
        self.onGesture = nil
    }

    // MARK: Playing

    /// The worklet's node, once its script and the module are both there:
    /// the module goes to it as it is made, and the commands waiting after.
    private func connect() {
        guard playing, node == nil, workletLoaded, let compiled, let context else { return }
        let processorOptions = JSObject()
        processorOptions.channels = .number(Double(channels))
        processorOptions.module = compiled
        let options = JSObject()
        options.numberOfInputs = 0
        options.numberOfOutputs = 1
        options.outputChannelCount = [channels].jsValue
        options.processorOptions = processorOptions.jsValue
        let node = JSObject.global.AudioWorkletNode.function!.new(context, "nucleant-audio-engine", options)
        _ = node.connect!(context.destination)
        self.node = node
        for code in waiting { post(code, to: node) }
        waiting.removeAll()
    }

    private func post(_ code: SIMD2<Int32>, to node: JSObject) {
        _ = node.port.postMessage([Double(code.x), Double(code.y)].jsValue)
    }

    // MARK: Settings

    private static var gestures: [String] { ["pointerdown", "touchend", "keydown"] }

    /// The worklet's processor: instantiates the module it is given on the
    /// audio thread, starts its host, and has it render every block the
    /// worklet asks for — de-interleaved into the outputs — and do every
    /// command the page posts. Should the module fail, it plays silence
    /// and says why once.
    private static var worklet: String {
        #"""
        class NucleantAudioEngine extends AudioWorkletProcessor {
          constructor(options) {
            super();
            this.channels = options.processorOptions.channels;
            this.playing = true;
            this.exports = null;
            try {
              let memory = null;
              const words = () => new Uint32Array(memory.buffer);
              const wasi = new Proxy({}, {
                get: (_, name) => {
                  switch (name) {
                    case 'fd_write':
                      return (fd, iovs, count, written) => {
                        const view = new DataView(memory.buffer);
                        let text = '';
                        let total = 0;
                        for (let i = 0; i < count; i++) {
                          const pointer = view.getUint32(iovs + i * 8, true);
                          const length = view.getUint32(iovs + i * 8 + 4, true);
                          for (let k = 0; k < length; k++) text += String.fromCharCode(view.getUint8(pointer + k));
                          total += length;
                        }
                        view.setUint32(written, total, true);
                        if (text.trim()) console.log('[NucleantAudio worklet]', text.trimEnd());
                        return 0;
                      };
                    case 'random_get':
                      return (pointer, length) => {
                        const bytes = new Uint8Array(memory.buffer, pointer, length);
                        for (let i = 0; i < length; i++) bytes[i] = Math.floor(Math.random() * 256);
                        return 0;
                      };
                    case 'clock_res_get':
                      return (id, out) => {
                        new DataView(memory.buffer).setBigUint64(out, 1000n, true);
                        return 0;
                      };
                    case 'clock_time_get':
                      return (id, precision, out) => {
                        const nanoseconds = id === 0 ? Date.now() * 1e6 : currentTime * 1e9;
                        new DataView(memory.buffer).setBigUint64(out, BigInt(Math.round(nanoseconds)), true);
                        return 0;
                      };
                    case 'args_sizes_get':
                    case 'environ_sizes_get':
                      return (count, size) => { words()[count >> 2] = 0; words()[size >> 2] = 0; return 0; };
                    case 'args_get':
                    case 'environ_get':
                      return () => 0;
                    case 'proc_exit':
                      return (code) => { throw new Error('the sound\'s module exited: ' + code); };
                    default:
                      return () => 52;
                  }
                },
              });
              const instance = new WebAssembly.Instance(options.processorOptions.module, { wasi_snapshot_preview1: wasi });
              memory = instance.exports.memory;
              if (instance.exports._initialize) instance.exports._initialize();
              instance.exports.nucleant_audio_start(sampleRate, this.channels, 1024);
              this.exports = instance.exports;
            } catch (error) {
              console.error('[NucleantAudio] the sound\'s module could not start in the worklet:', error);
            }
            this.port.onmessage = (event) => {
              if (event.data === 'stop') this.playing = false;
              else if (this.exports) this.exports.nucleant_audio_command(event.data[0], event.data[1]);
            };
          }

          process(inputs, outputs) {
            if (!this.playing) return false;
            const output = outputs[0];
            if (!this.exports) {
              for (const out of output) out.fill(0);
              return true;
            }
            try {
              const frames = output[0].length;
              const channels = this.channels;
              const pointer = this.exports.nucleant_audio_render(frames);
              const samples = new Float32Array(this.exports.memory.buffer, pointer, frames * channels);
              for (let channel = 0; channel < output.length; channel++) {
                const out = output[channel];
                const from = Math.min(channel, channels - 1);
                for (let frame = 0; frame < frames; frame++) out[frame] = samples[frame * channels + from];
              }
            } catch (error) {
              console.error('[NucleantAudio] the sound stopped:', error);
              this.exports = null;
            }
            return true;
          }
        }
        registerProcessor('nucleant-audio-engine', NucleantAudioEngine);
        """#
    }
}
