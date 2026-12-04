import Accelerate
import CoreAudio
import Foundation
import os

/// Real-time macOS CoreAudio Process Tap + `vDSP` FFT spectrum analyzer.
/// Captures live system audio (unmuted, private tap) and outputs logarithmically spaced
/// frequency bands ordered strictly **Bass (left) → Mid (center) → Treble (right)**.
final class AudioSpectrumAnalyzer: @unchecked Sendable {
    static let bandCount = 40
    static let fftSize = 2048

    struct Snapshot: Sendable {
        let bands: [Float]
        let hasLiveAudio: Bool
    }

    private struct SharedState {
        var bands: [Float] = Array(repeating: 0, count: AudioSpectrumAnalyzer.bandCount)
        var lastSignalTime: CFAbsoluteTime = 0
        var isTapActive: Bool = false
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: SharedState())
    private let audioQueue = DispatchQueue(label: "com.touchlyrics.audio.spectrum", qos: .userInteractive)

    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var sampleRate: Double = 48_000.0
    private var isStarted = false

    // Pre-allocated DSP scratch buffers accessed exclusively on `audioQueue`.
    private var ringBuffer = [Float](repeating: 0, count: AudioSpectrumAnalyzer.fftSize)
    private var ringWriteIndex = 0
    private var samplesSinceLastFFT = 0
    private var smoothedBands = [Float](repeating: 0, count: AudioSpectrumAnalyzer.bandCount)
    private var dynamicPeak: Float = 0.08

    private let hannWindow: [Float]
    private let fftSetup: FFTSetup?
    private let log2N: vDSP_Length

    init() {
        let n = Self.fftSize
        self.log2N = vDSP_Length(log2(Double(n)))
        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        self.hannWindow = window
        self.fftSetup = vDSP_create_fftsetup(self.log2N, FFTRadix(kFFTRadix2))
    }

    deinit {
        stop()
        if let setup = fftSetup {
            vDSP_destroy_fftsetup(setup)
        }
    }

    /// Starts the private CoreAudio process tap and begins computing live FFT bands.
    func start() {
        audioQueue.async { [weak self] in
            self?.startTapOnAudioQueue()
        }
    }

    /// Stops and destroys the CoreAudio aggregate device and process tap cleanly.
    func stop() {
        audioQueue.sync {
            stopTapOnAudioQueue()
        }
    }

    /// Returns the latest normalized `[0...1]` Bass→Mid→Treble spectrum snapshot,
    /// resampled smoothly to `targetCount` bars.
    func latestSnapshot(barCount targetCount: Int) -> Snapshot {
        let now = CFAbsoluteTimeGetCurrent()
        let raw = stateLock.withLock { state -> ([Float], Bool) in
            let live = state.isTapActive && (now - state.lastSignalTime) < 1.0
            return (state.bands, live)
        }
        let resampled = Self.resample(bands: raw.0, to: targetCount)
        return Snapshot(bands: resampled, hasLiveAudio: raw.1)
    }

    // MARK: - CoreAudio Tap Lifecycle (audioQueue)

    private func startTapOnAudioQueue() {
        guard !isStarted else { return }
        guard #available(macOS 14.2, *) else { return }

        let tapDescription = CATapDescription(monoGlobalTapButExcludeProcesses: [])
        tapDescription.name = "TouchLyrics Spectrum Tap"
        tapDescription.muteBehavior = .unmuted
        tapDescription.isPrivate = true

        var createdTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &createdTapID)
        guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
            return
        }
        self.tapID = createdTapID

        // Query the tap's actual sample rate (usually 48000 Hz or 44100 Hz).
        var format = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddress = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(createdTapID, &formatAddress, 0, nil, &formatSize, &format) == noErr,
           format.mSampleRate > 8000 {
            self.sampleRate = format.mSampleRate
        }

        let aggregateUID = "com.touchlyrics.aggregate.\(UUID().uuidString)"
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "TouchLyrics Spectrum Aggregate",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapDescription.uuid.uuidString,
                ]
            ],
        ]

        var createdAggregateID: AudioObjectID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(
            aggregateDescription as CFDictionary,
            &createdAggregateID
        )
        guard aggStatus == noErr, createdAggregateID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(createdTapID)
            self.tapID = kAudioObjectUnknown
            return
        }
        self.aggregateDeviceID = createdAggregateID

        var createdProcID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(
            &createdProcID,
            createdAggregateID,
            audioQueue
        ) { [weak self] _, inInputData, _, _, _ in
            self?.processInputBufferList(inInputData)
        }

        guard procStatus == noErr, let procID = createdProcID else {
            AudioHardwareDestroyAggregateDevice(createdAggregateID)
            AudioHardwareDestroyProcessTap(createdTapID)
            self.aggregateDeviceID = kAudioObjectUnknown
            self.tapID = kAudioObjectUnknown
            return
        }
        self.ioProcID = procID

        let startStatus = AudioDeviceStart(createdAggregateID, procID)
        guard startStatus == noErr else {
            stopTapOnAudioQueue()
            return
        }

        isStarted = true
        stateLock.withLock { $0.isTapActive = true }
    }

    private func stopTapOnAudioQueue() {
        isStarted = false
        stateLock.withLock {
            $0.isTapActive = false
            $0.bands = Array(repeating: 0, count: Self.bandCount)
        }

        if aggregateDeviceID != kAudioObjectUnknown, let procID = ioProcID {
            AudioDeviceStop(aggregateDeviceID, procID)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
        }
        ioProcID = nil

        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }

        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) {
                AudioHardwareDestroyProcessTap(tapID)
            }
            tapID = kAudioObjectUnknown
        }
    }

    // MARK: - Audio Buffer Ingestion & FFT (audioQueue)

    private func processInputBufferList(_ bufferListPtr: UnsafePointer<AudioBufferList>) {
        let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferListPtr))
        guard let firstBuffer = bufferList.first,
              let rawData = firstBuffer.mData
        else { return }

        let totalFloats = Int(firstBuffer.mDataByteSize) / MemoryLayout<Float>.size
        let channelCount = max(1, Int(firstBuffer.mNumberChannels))
        let frameCount = totalFloats / channelCount
        guard frameCount > 0 else { return }

        let samples = rawData.assumingMemoryBound(to: Float.self)
        let n = Self.fftSize

        var peakAbs: Float = 0
        for frame in 0..<frameCount {
            var sample: Float = 0
            if channelCount == 1 {
                sample = samples[frame]
            } else {
                let base = frame * channelCount
                for ch in 0..<channelCount {
                    sample += samples[base + ch]
                }
                sample /= Float(channelCount)
            }
            let mag = abs(sample)
            if mag > peakAbs { peakAbs = mag }

            ringBuffer[ringWriteIndex] = sample
            ringWriteIndex = (ringWriteIndex + 1) % n
        }

        samplesSinceLastFFT += frameCount
        guard samplesSinceLastFFT >= 512 else { return }
        samplesSinceLastFFT = 0

        // Unwrap circular ring buffer chronologically into a contiguous FFT frame.
        var ordered = [Float](repeating: 0, count: n)
        let tailCount = n - ringWriteIndex
        ordered.withUnsafeMutableBufferPointer { dst in
            ringBuffer.withUnsafeBufferPointer { src in
                guard let dstBase = dst.baseAddress, let srcBase = src.baseAddress else { return }
                dstBase.update(from: srcBase.advanced(by: ringWriteIndex), count: tailCount)
                if ringWriteIndex > 0 {
                    dstBase.advanced(by: tailCount).update(from: srcBase, count: ringWriteIndex)
                }
            }
        }

        let rawBands = Self.computeSpectrumBands(
            samples: ordered,
            sampleRate: sampleRate,
            bandCount: Self.bandCount,
            hannWindow: hannWindow,
            fftSetup: fftSetup
        )

        // Smooth dynamic auto-gain so quiet verses and loud drops both dance cleanly.
        let frameMax = rawBands.max() ?? 0
        if frameMax > dynamicPeak {
            dynamicPeak = dynamicPeak * 0.65 + frameMax * 0.35
        } else {
            dynamicPeak = max(0.06, dynamicPeak * 0.992)
        }
        let gainScale = min(2.4, max(0.75, 0.92 / max(0.06, dynamicPeak)))

        // Fast attack, smooth decay per band.
        for i in 0..<Self.bandCount {
            let scaled = min(1.0, max(0.0, rawBands[i] * gainScale))
            let prev = smoothedBands[i]
            if scaled > prev {
                smoothedBands[i] = prev + (scaled - prev) * 0.68
            } else {
                smoothedBands[i] = prev + (scaled - prev) * 0.28
            }
        }

        // Light 3-tap spatial smoothing so adjacent Bass/Mid/Treble bars flow like a wave.
        var flowed = [Float](repeating: 0, count: Self.bandCount)
        for i in 0..<Self.bandCount {
            let left = smoothedBands[max(0, i - 1)]
            let center = smoothedBands[i]
            let right = smoothedBands[min(Self.bandCount - 1, i + 1)]
            flowed[i] = min(1.0, 0.16 * left + 0.68 * center + 0.16 * right)
        }

        let finalBands = flowed
        let now = CFAbsoluteTimeGetCurrent()
        let isNonSilent = peakAbs > 0.0005 || frameMax > 0.015
        stateLock.withLock { state in
            state.bands = finalBands
            if isNonSilent {
                state.lastSignalTime = now
            }
        }
    }

    // MARK: - Pure Testable FFT Spectrum Math (Bass → Mid → Treble)

    /// Computes logarithmically spaced Bass (35 Hz) → Mid (~800 Hz) → Treble (14 kHz)
    /// normalized magnitudes in `[0, 1]` from a time-domain mono frame of length `fftSize`.
    static func computeSpectrumBands(
        samples: [Float],
        sampleRate: Double,
        bandCount: Int = AudioSpectrumAnalyzer.bandCount,
        hannWindow: [Float]? = nil,
        fftSetup: FFTSetup? = nil
    ) -> [Float] {
        let n = samples.count
        guard n >= 64, (n & (n - 1)) == 0, sampleRate > 0, bandCount > 0 else {
            return Array(repeating: 0, count: max(0, bandCount))
        }

        let halfN = n / 2
        let log2N = vDSP_Length(log2(Double(n)))

        let ownedSetup: FFTSetup?
        let activeSetup: FFTSetup
        if let provided = fftSetup {
            ownedSetup = nil
            activeSetup = provided
        } else {
            guard let created = vDSP_create_fftsetup(log2N, FFTRadix(kFFTRadix2)) else {
                return Array(repeating: 0, count: bandCount)
            }
            ownedSetup = created
            activeSetup = created
        }
        defer {
            if let ownedSetup {
                vDSP_destroy_fftsetup(ownedSetup)
            }
        }

        var windowed = [Float](repeating: 0, count: n)
        if let providedWindow = hannWindow, providedWindow.count == n {
            vDSP_vmul(samples, 1, providedWindow, 1, &windowed, 1, vDSP_Length(n))
        } else {
            var tempWindow = [Float](repeating: 0, count: n)
            vDSP_hann_window(&tempWindow, vDSP_Length(n), Int32(vDSP_HANN_NORM))
            vDSP_vmul(samples, 1, tempWindow, 1, &windowed, 1, vDSP_Length(n))
        }

        var real = [Float](repeating: 0, count: halfN)
        var imag = [Float](repeating: 0, count: halfN)
        var magnitudes = [Float](repeating: 0, count: halfN)

        real.withUnsafeMutableBufferPointer { realBuf in
            imag.withUnsafeMutableBufferPointer { imagBuf in
                var split = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                windowed.withUnsafeBytes { rawBytes in
                    let complexPtr = rawBytes.bindMemory(to: DSPComplex.self)
                    vDSP_ctoz(complexPtr.baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                }
                vDSP_fft_zrip(activeSetup, &split, 1, log2N, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(halfN))
            }
        }

        // Convert squared magnitudes to linear amplitude normalized by FFT size.
        var normScale = Float(1.0 / Double(n * n))
        vDSP_vsmul(magnitudes, 1, &normScale, &magnitudes, 1, vDSP_Length(halfN))
        var countInt = Int32(halfN)
        vvsqrtf(&magnitudes, magnitudes, &countInt)

        let minFreq = 35.0
        let maxFreq = min(14_000.0, sampleRate * 0.48)
        let binHz = sampleRate / Double(n)
        let freqRatio = maxFreq / minFreq

        var bands = [Float](repeating: 0, count: bandCount)
        for b in 0..<bandCount {
            let t0 = Double(b) / Double(bandCount)
            let t1 = Double(b + 1) / Double(bandCount)
            let f0 = minFreq * pow(freqRatio, t0)
            let f1 = minFreq * pow(freqRatio, t1)

            let startBin = max(1, min(halfN - 1, Int(floor(f0 / binHz))))
            let endBin = max(startBin, min(halfN - 1, Int(ceil(f1 / binHz))))

            var peakMag: Float = 0
            var sumMag: Float = 0
            for bin in startBin...endBin {
                let m = magnitudes[bin]
                if m > peakMag { peakMag = m }
                sumMag += m
            }
            let avgMag = sumMag / Float(endBin - startBin + 1)
            let combined = (peakMag * 0.65) + (avgMag * 0.35)

            // Gentle perceptual tilt so Mid and Treble sparkle cleanly alongside heavy Bass kicks.
            let trebleBoost = Float(1.0 + 1.8 * pow(t0, 0.85))
            let weighted = combined * trebleBoost

            // Map decibels [-56 dB ... -8 dB] into [0 ... 1].
            let db = 20.0 * log10f(max(weighted, 1e-6))
            let normalized = max(0.0, min(1.0, (db + 56.0) / 48.0))
            // Subtle punch curve so kick drums pop vividly.
            bands[b] = powf(normalized, 1.35)
        }

        return bands
    }

    static func resample(bands: [Float], to targetCount: Int) -> [Float] {
        guard targetCount > 0, !bands.isEmpty else {
            return Array(repeating: 0, count: max(0, targetCount))
        }
        if bands.count == targetCount { return bands }
        if targetCount == 1 { return [bands[0]] }

        var output = [Float](repeating: 0, count: targetCount)
        let maxIndex = Float(bands.count - 1)
        for i in 0..<targetCount {
            let pos = (Float(i) / Float(targetCount - 1)) * maxIndex
            let lo = Int(floor(pos))
            let hi = min(bands.count - 1, lo + 1)
            let frac = pos - Float(lo)
            output[i] = bands[lo] * (1.0 - frac) + bands[hi] * frac
        }
        return output
    }
}
