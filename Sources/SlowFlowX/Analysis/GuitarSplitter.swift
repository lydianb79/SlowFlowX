import Foundation
import Accelerate

/// Splits a stereo guitar stem into the guitars it contains, by where they sit in the stereo
/// field. Records put rhythm and lead guitar in different places: rhythm left and lead right,
/// or a double-tracked rhythm spread wide with the lead in the middle. Demucs gives one
/// "guitar" stem for all of them, which is why lead transcriptions used to show the rhythm chords.
///
/// Every time–frequency point gets
///   pan   = (|R| − |L|) / (|R| + |L|)        −1 = hard left … +1 = hard right
///   width = |L − R| / (|L + R| + |L − R|)    0 = in the middle (same on both sides), → 1 = wide
/// Two or more clear pan positions → one signal per position. Otherwise, a centred part and a
/// wide (double-tracked) part → a centre and a wide signal. Anything else: no split.
enum GuitarSplitter {
    struct Part {
        var label: String            // "left", "centre", "right", "wide", …
        var samples: [Float]
        /// Split by width (centre vs. double-tracked): the centre part still carries some of
        /// the wide guitars, which the wide part (L − R, no centre at all) can tell apart.
        var byWidth = false
    }

    static let n = 2048, hop = 512

    static func split(url: URL, sampleRate: Double) -> [Part]? {
        guard let stereo = try? AudioLoader.loadStereo(url: url, sampleRate: sampleRate) else { return nil }
        let L = stereo.left, R = stereo.right
        let count = min(L.count, R.count)
        guard count > n * 8 else { return nil }
        let half = n / 2
        let log2n = vDSP_Length(log2(Double(n)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(setup) }
        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        let frames = (count - n) / hop + 1

        var buf = [Float](repeating: 0, count: n)
        func spectrum(_ x: [Float], _ f: Int, _ re: inout [Float], _ im: inout [Float]) {
            let o = f * hop
            for i in 0..<n { buf[i] = x[o + i] * window[i] }
            re.withUnsafeMutableBufferPointer { rp in
                im.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    buf.withUnsafeBufferPointer { bp in
                        bp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { cp in
                            vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(half))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                }
            }
        }
        // Bins 1..<half (DC/Nyquist are packed in bin 0 and ignored), 80 Hz – 8 kHz count for the decision.
        let loBin = max(1, Int(80 / sampleRate * Double(n))), hiBin = min(half - 1, Int(8000 / sampleRate * Double(n)))
        var lr = [Float](repeating: 0, count: half), li = lr, rr = lr, ri = lr

        // Pass 1: where is the energy?
        let panBins = 41
        var panHist = [Double](repeating: 0, count: panBins)
        var widthHist = [Double](repeating: 0, count: 20)
        var total = 0.0
        for f in stride(from: 0, to: frames, by: 2) {
            spectrum(L, f, &lr, &li); spectrum(R, f, &rr, &ri)
            for k in loBin...hiBin {
                let ml = (lr[k] * lr[k] + li[k] * li[k]).squareRoot(), mr = (rr[k] * rr[k] + ri[k] * ri[k]).squareRoot()
                let m = ml + mr
                guard m > 1e-4 else { continue }
                let sr = lr[k] + rr[k], si = li[k] + ri[k], dr = lr[k] - rr[k], di = li[k] - ri[k]
                let sum = (sr * sr + si * si).squareRoot(), diff = (dr * dr + di * di).squareRoot()
                let pan = (mr - ml) / m
                let width = diff / max(sum + diff, 1e-9)
                let w = Double(m * m)
                panHist[min(panBins - 1, Int((pan + 1) / 2 * Float(panBins - 1) + 0.5))] += w
                widthHist[min(19, Int(width * 20))] += w
                total += w
            }
        }
        guard total > 0 else { return nil }

        // Pan peaks: smoothed histogram maxima holding ≥ 12 % of the energy, ≥ 0.35 apart.
        var smooth = panHist
        for i in 0..<panBins { smooth[i] = (max(0, i - 2)...min(panBins - 1, i + 2)).reduce(0) { $0 + panHist[$1] } }
        var peaks: [(pan: Float, mass: Double)] = []
        for i in 0..<panBins where (i == 0 || smooth[i] >= smooth[i - 1]) && (i == panBins - 1 || smooth[i] > smooth[i + 1]) {
            let mass = (max(0, i - 3)...min(panBins - 1, i + 3)).reduce(0) { $0 + panHist[$1] } / total
            let pan = Float(i) / Float(panBins - 1) * 2 - 1
            if mass >= 0.12 { peaks.append((pan, mass)) }
        }
        peaks.sort { $0.mass > $1.mass }
        var centres: [Float] = []
        for p in peaks where centres.allSatisfy({ abs($0 - p.pan) >= 0.35 }) { centres.append(p.pan) }
        centres.sort()

        enum Mode { case pan([Float]), width }
        let mode: Mode
        if centres.count >= 2 {
            mode = .pan(Array(centres.prefix(3)))
        } else {
            let centreMass = widthHist[0..<4].reduce(0, +) / total      // width < 0.2
            let wideMass = widthHist[7...].reduce(0, +) / total          // width ≥ 0.35
            guard centreMass >= 0.15, wideMass >= 0.15 else { return nil }
            mode = .width
        }

        // Pass 2: soft masks on the mono sum, overlap-add back to audio.
        let labels: [String]
        switch mode {
        case .pan(let c): labels = c.map { $0 < -0.3 ? "left" : ($0 > 0.3 ? "right" : "centre") }
        case .width: labels = ["centre", "wide"]
        }
        let K = labels.count
        var out = [[Float]](repeating: [Float](repeating: 0, count: count), count: K)
        var mre = [Float](repeating: 0, count: half), mim = mre
        var time = [Float](repeating: 0, count: n)
        let sigma: Float = 0.18
        var panCentres: [Float] = []
        if case .pan(let c) = mode { panCentres = c }
        var masks = [[Float]](repeating: [Float](repeating: 0, count: half), count: K)
        for f in 0..<frames {
            spectrum(L, f, &lr, &li); spectrum(R, f, &rr, &ri)
            for k in 0..<half {
                let ml = (lr[k] * lr[k] + li[k] * li[k]).squareRoot(), mr = (rr[k] * rr[k] + ri[k] * ri[k]).squareRoot()
                let m = max(ml + mr, 1e-9)
                switch mode {
                case .pan:
                    let pan = (mr - ml) / m
                    var s: Float = 1e-9
                    for j in 0..<K {
                        let d = panCentres[j] - pan
                        let g = exp(-d * d / (2 * sigma * sigma))
                        masks[j][k] = g; s += g
                    }
                    for j in 0..<K { masks[j][k] /= s }
                case .width:
                    let sr = lr[k] + rr[k], si = li[k] + ri[k], dr = lr[k] - rr[k], di = li[k] - ri[k]
                    let sum = (sr * sr + si * si).squareRoot(), diff = (dr * dr + di * di).squareRoot()
                    let width = diff / max(sum + diff, 1e-9)
                    let centre = exp(-width * width / (2 * 0.12 * 0.12))
                    masks[0][k] = centre; masks[1][k] = 1 - centre
                }
            }
            for j in 0..<K {
                for k in 0..<half {
                    mre[k] = (lr[k] + rr[k]) * masks[j][k]
                    mim[k] = (li[k] + ri[k]) * masks[j][k]
                }
                mim[0] = 0; mre[0] = 0                                     // drop DC / Nyquist
                mre.withUnsafeMutableBufferPointer { rp in
                    mim.withUnsafeMutableBufferPointer { ip in
                        var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
                        time.withUnsafeMutableBufferPointer { tp in
                            tp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { cp in
                                vDSP_ztoc(&split, 1, cp, 2, vDSP_Length(half))
                            }
                        }
                    }
                }
                let o = f * hop
                out[j].withUnsafeMutableBufferPointer { op in
                    for i in 0..<n { op[o + i] += time[i] }
                }
            }
        }
        // One common scale (relative levels stay, so a part that is mostly leakage stays quiet);
        // parts with almost no energy are dropped.
        let energies = out.map { x -> Float in var e: Float = 0; vDSP_svesq(x, 1, &e, vDSP_Length(count)); return e }
        let totalEnergy = max(energies.reduce(0, +), 1e-12)
        let peak = out.map { x -> Float in var p: Float = 0; vDSP_maxmgv(x, 1, &p, vDSP_Length(count)); return p }.max() ?? 0
        guard peak > 0 else { return nil }
        var parts: [Part] = []
        for j in 0..<K where energies[j] / totalEnergy >= 0.05 {
            var samples = out[j]
            if case .width = mode, labels[j] == "wide" {
                // The side signal: whatever is in the middle cancels completely.
                samples = vDSP.subtract(Array(L[0..<count]), Array(R[0..<count]))
                var p: Float = 0
                vDSP_maxmgv(samples, 1, &p, vDSP_Length(count))
                samples = vDSP.multiply(p > 0 ? 0.9 / p : 1, samples)
            } else {
                samples = vDSP.multiply(0.9 / peak, samples)
            }
            var part = Part(label: labels[j], samples: samples)
            if case .width = mode { part.byWidth = true }
            parts.append(part)
        }
        return parts.count >= 2 ? parts : nil
    }
}
