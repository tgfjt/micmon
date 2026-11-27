// MicMonitor: 画面の隅に常駐するマイク入力メーター
// 表示: 瞬間レベル / 発話中の平均 / ノイズフロア / 最大ピーク / キャリブレーション基準との差
import AVFoundation
import AppKit

// MARK: - 統計 (UI・オーディオに依存しない純粋なロジック)

func db(_ x: Float) -> Float { 20 * log10(max(x, 1e-6)) }  // 1e-6 = -120 dBFS

struct Block { let t: Double; let rms: Float; let peak: Float }  // rms/peak は dBFS

final class Meter {
    let floorWindow = 15.0, speechWindow = 5.0, peakWindow = 10.0
    let speechGate: Float = 10      // ノイズフロア + 10 dB を超えたら発話とみなす
    let speechMin: Float = -65      // ただし -65 dBFS 未満は発話扱いしない
    private(set) var blocks: [Block] = []
    private(set) var clips = 0
    private(set) var lastSpeech: Float? = nil

    func push(_ b: Block) {
        blocks.append(b)
        if b.peak >= -0.5 { clips += 1 }
        let cut = b.t - floorWindow
        if let i = blocks.firstIndex(where: { $0.t >= cut }), i > 0 { blocks.removeFirst(i) }
    }

    var current: Block? { blocks.last }

    // ponytail: 15 秒ぶんを毎回ソート (~700 要素, 20Hz)。重くなったらヒストグラムに
    var noiseFloor: Float? { Meter.percentile(blocks.map(\.rms), 0.1) }

    var peakMax: Float? {
        guard let now = blocks.last?.t else { return nil }
        return blocks.filter { $0.t >= now - peakWindow }.map(\.peak).max()
    }

    /// 直近 5 秒の発話ブロックのパワー平均。無音が続いたら最後の値を返す (stale=true)
    func speechAverage() -> (value: Float, stale: Bool)? {
        guard let now = blocks.last?.t, let f = noiseFloor else { return lastSpeech.map { ($0, true) } }
        let s = blocks.filter { $0.t >= now - speechWindow && Meter.isSpeech($0.rms, floor: f, gate: speechGate, min: speechMin) }
        if s.count >= 5 {  // ~0.1 秒以上の発話があるときだけ更新
            lastSpeech = Meter.powerMean(s.map(\.rms))
            return (lastSpeech!, false)
        }
        return lastSpeech.map { ($0, true) }
    }

    /// キャリブレーション用: 区間 [from, now] の発話平均・フロア・ピーク
    func summary(since from: Double) -> Calibration? {
        let r = blocks.filter { $0.t >= from }
        guard let f = Meter.percentile(r.map(\.rms), 0.1) else { return nil }
        let s = r.filter { Meter.isSpeech($0.rms, floor: f, gate: speechGate, min: speechMin) }.map(\.rms)
        guard s.count >= 20 else { return nil }  // 発話が ~0.4 秒未満なら失敗
        return Calibration(speech: Meter.powerMean(s), floor: f, peak: r.map(\.peak).max()!)
    }

    static func isSpeech(_ rms: Float, floor: Float, gate: Float, min: Float) -> Bool { rms > floor + gate && rms > min }
    static func powerMean(_ dbs: [Float]) -> Float { 10 * log10(dbs.map { pow(10, $0 / 10) }.reduce(0, +) / Float(dbs.count)) }
    static func percentile(_ xs: [Float], _ p: Double) -> Float? {
        guard !xs.isEmpty else { return nil }
        let s = xs.sorted()
        return s[min(s.count - 1, Int(Double(s.count) * p))]
    }
}

struct Calibration: Codable { let speech: Float; let floor: Float; let peak: Float }

// MARK: - 自己チェック: ./MicMonitor.app/Contents/MacOS/MicMonitor --selftest

func selfTest() {
    let m = Meter()
    var t = 0.0
    for i in 0..<600 {  // 12 秒: 無音 -70 と発話 -20 を交互に
        let speaking = (i / 50) % 2 == 1
        m.push(Block(t: t, rms: speaking ? -20 : -70, peak: speaking ? -6 : -60))
        t += 0.02
    }
    precondition(m.noiseFloor == -70, "floor \(String(describing: m.noiseFloor))")
    precondition(abs(m.speechAverage()!.value - -20) < 0.01)
    precondition(m.peakMax == -6)
    precondition(abs(Meter.powerMean([-20, -20]) - -20) < 0.001)
    precondition(abs(Meter.powerMean([0, -120]) - -3.01) < 0.01)  // パワー平均なので 0 と無音の平均は -3 dB
    let c = m.summary(since: 0)!
    precondition(c.floor == -70 && abs(c.speech - -20) < 0.01 && c.peak == -6)
    for _ in 0..<300 { m.push(Block(t: t, rms: -70, peak: -60)); t += 0.02 }  // 6 秒無音
    let s = m.speechAverage()!
    precondition(s.stale && abs(s.value - -20) < 0.01)
    m.push(Block(t: t, rms: -3, peak: 0))
    precondition(m.clips == 1)
    precondition(verdict(cal: nil, speech: (-52, false), floor: -77, peak: -34).0.hasPrefix("声が小さい (目安より 28 dB 下)"))
    precondition(verdict(cal: nil, speech: (-18, false), floor: -70, peak: -6).0 == "声の大きさはちょうどいい")
    precondition(verdict(cal: Calibration(speech: -30, floor: -70, peak: -10), speech: (-30, false), floor: -60, peak: -10).0.hasSuffix("周りの音が大きい"))
    precondition(verdict(cal: nil, speech: (-18, false), floor: -70, peak: -0.5).1 == .systemRed)
    print("selftest ok")
}

// MARK: - 判定

/// 話し声の平均の目標範囲。基準があれば基準 ±3 dB、無ければ一般的な目安 -24〜-12 dBFS
func target(_ cal: Calibration?) -> (Float, Float) { cal.map { ($0.speech - 3, $0.speech + 3) } ?? (-24, -12) }

/// 今の状態を一文で返す
func verdict(cal: Calibration?, speech: (value: Float, stale: Bool)?, floor: Float?, peak: Float?) -> (String, NSColor) {
    if let p = peak, p >= -1 { return ("音割れしかけています。マイクから少し離れるか、ゲインを下げてください", .systemRed) }
    guard let s = speech, !s.stale else { return ("話すと、声の大きさを判定します", .lightGray) }
    let (lo, hi) = target(cal)
    let ref = cal == nil ? "目安" : "基準"
    var msg: String, ok = false
    if s.value < lo { msg = "声が小さい (\(ref)より \(Int((lo - s.value).rounded())) dB 下)。マイクに近づくか、ゲインを上げてください" }
    else if s.value > hi { msg = "声が大きい (\(ref)より \(Int((s.value - hi).rounded())) dB 上)。マイクから離れるか、ゲインを下げてください" }
    else { msg = "声の大きさはちょうどいい"; ok = true }
    if let f = floor, cal.map({ f - $0.floor > 6 }) ?? (s.value - f < 20) {
        msg += ok ? "。ただし周りの音が大きい" : "。周りの音も大きい"
        ok = false
    }
    return (msg, ok ? .systemGreen : .systemYellow)
}

// MARK: - 表示

final class MeterView: NSView {
    var meter = Meter()
    var calibration: Calibration? = {
        guard let d = UserDefaults.standard.data(forKey: "calibration") else { return nil }
        return try? JSONDecoder().decode(Calibration.self, from: d)
    }()
    var calibratingSince: Double? = nil
    var status: String? = nil
    var deviceName = "–"
    var channels: [Float] = []  // チャンネルごとの瞬間レベル
    let calibrationSeconds = 10.0
    let lo: Float = -60  // バーの左端 dBFS

    override var isFlipped: Bool { true }
    override func mouseDown(with e: NSEvent) { window?.performDrag(with: e) }

    func x(_ v: Float, in r: NSRect) -> CGFloat { r.minX + r.width * CGFloat((min(max(v, lo), 0) - lo) / -lo) }

    func tick(now: Double) {
        if let s = calibratingSince, now - s >= calibrationSeconds {
            calibratingSince = nil
            if let c = meter.summary(since: s) {
                calibration = c
                UserDefaults.standard.set(try? JSONEncoder().encode(c), forKey: "calibration")
                status = nil
            } else {
                status = "失敗: 声を検出できず。入力が小さすぎるか別の入力を見ています"
            }
        }
        needsDisplay = true
    }

    override func draw(_ dirty: NSRect) {
        NSColor(white: 0.08, alpha: 0.9).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
        let pad: CGFloat = 12
        let small = NSFont.systemFont(ofSize: 10)
        func text(_ s: String, _ x: CGFloat, _ y: CGFloat, _ font: NSFont, _ color: NSColor) {
            (s as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [.font: font, .foregroundColor: color])
        }
        func width(_ s: String, _ font: NSFont) -> CGFloat { (s as NSString).size(withAttributes: [.font: font]).width }
        func dB(_ v: Float?) -> String { v.map { String(format: "%.0f dB", $0) } ?? "–" }

        let cur = meter.current, floor = meter.noiseFloor, pk = meter.peakMax, sp = meter.speechAverage()

        // 1 行目: どの入力を見ているか。チャンネル別の値でマイクが挿さっている側が分かる
        let chs = channels.enumerated().map { "ch\($0.offset + 1): \(String(format: "%.0f", $0.element)) dB" }.joined(separator: "  ")
        text("入力: \(deviceName)    \(chs)", pad, 8, small, .lightGray)
        if meter.clips > 0 {
            let t = "音割れ \(meter.clips) 回"
            text(t, bounds.width - pad - width(t, small), 8, small, .systemRed)
        }

        // 2 行目: 判定 (一番大事なので大きく)
        let msg: (String, NSColor)
        if let s = calibratingSince {
            msg = ("● 基準を記録中… あと \(Int(ceil(calibrationSeconds - (CACurrentMediaTime() - s)))) 秒。いつもの位置・声量で話し続けてください", .systemTeal)
        } else if let st = status {
            msg = (st, .systemOrange)
        } else {
            msg = verdict(cal: calibration, speech: sp, floor: floor, peak: pk)
        }
        (msg.0 as NSString).draw(with: NSRect(x: pad, y: 24, width: bounds.width - pad * 2, height: 34),
                                 options: .usesLineFragmentOrigin,
                                 attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: msg.1])

        // バー: 左 -60 dB 〜 右 0 dB (0 で音割れ)
        let bar = NSRect(x: pad, y: 62, width: bounds.width - pad * 2, height: 14)
        NSColor(white: 0.2, alpha: 1).setFill()
        bar.fill()
        let (lo, hi) = target(calibration)
        NSColor(red: 0.2, green: 0.5, blue: 0.3, alpha: 0.45).setFill()  // 話し声の目安の範囲
        NSRect(x: x(lo, in: bar), y: bar.minY, width: x(hi, in: bar) - x(lo, in: bar), height: bar.height).fill()
        if let c = cur {
            let color: NSColor = c.peak >= -1 ? .systemRed : c.peak >= -6 ? .systemYellow : .systemGreen
            color.setFill()
            NSRect(x: bar.minX, y: bar.minY + 3, width: x(c.rms, in: bar) - bar.minX, height: bar.height - 6).fill()
        }
        func mark(_ v: Float?, _ color: NSColor) {
            guard let v else { return }
            color.setFill()
            NSRect(x: x(v, in: bar) - 1, y: bar.minY - 2, width: 2, height: bar.height + 4).fill()
        }
        mark(floor, .systemGray)
        mark(sp?.value, .white)
        mark(pk, (pk ?? -100) >= -1 ? .systemRed : .systemOrange)

        // 目盛り
        for v in stride(from: -60, through: 0, by: 12) {
            let t = "\(v)"
            let tx = min(max(x(Float(v), in: bar) - width(t, small) / 2, bar.minX), bar.maxX - width(t, small))
            text(t, tx, bar.maxY + 2, small, .gray)
        }
        let bandLabel = calibration == nil ? "目安" : "基準"
        text(bandLabel, (x(lo, in: bar) + x(hi, in: bar) - width(bandLabel, small)) / 2, bar.minY + 1, small, .white)

        // 数値: 見出しの色 = バー上の縦線の色
        let snr = (sp?.value).flatMap { s in floor.map { s - $0 } }
        let cols: [(String, String, NSColor)] = [
            ("│ 話し声の平均", dB(sp?.value), .white),
            ("│ 無音時のノイズ", dB(floor), .lightGray),
            ("│ 最大ピーク", dB(pk), (pk ?? -100) >= -1 ? .systemRed : .systemOrange),
            ("声とノイズの差", snr.map { String(format: "%.0f dB", $0) } ?? "–", .lightGray),
        ]
        let colW = bar.width / CGFloat(cols.count)
        let big = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        for (i, c) in cols.enumerated() {
            let cx = pad + colW * CGFloat(i)
            text(c.0, cx, bar.maxY + 18, small, c.2)
            text(c.1, cx, bar.maxY + 31, big, c.2)
        }

        // 最下行: 基準の状態
        let calText = calibration.map { String(format: "基準: 記録済み (話し声 %.0f dB / ノイズ %.0f dB)", $0.speech, $0.floor) }
            ?? "基準: 未記録。右クリック →「キャリブレーション」で、いい位置の状態を記録できます"
        text(calText, pad, bar.maxY + 52, small, .gray)
    }
}

// MARK: - アプリ
// 入力は AVCaptureSession で取る。デバイスを AVCaptureDevice で直接指定できるため
// (AVAudioEngine の inputNode にデバイスを差し替える方式は、切り替え後に音が来なかった)

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    let output = AVCaptureAudioDataOutput()
    let queue = DispatchQueue(label: "audio")
    var activeID: String? = nil
    var panel: NSPanel!
    let view = MeterView(frame: NSRect(x: 0, y: 0, width: 440, height: 146))

    func applicationDidFinishLaunching(_ n: Notification) {
        panel = NSPanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = view
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hasShadow = true
        if !panel.setFrameUsingName("meter"), let s = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: s.maxX - view.frame.width - 16, y: s.minY + 16))  // 初期位置: 右下
        }
        panel.setFrameAutosaveName("meter")  // ドラッグした位置を記憶
        panel.orderFrontRegardless()

        let menu = NSMenu()
        menu.addItem(withTitle: "キャリブレーション (10 秒話す)", action: #selector(calibrate), keyEquivalent: "")
        menu.addItem(withTitle: "基準を消去", action: #selector(clearCalibration), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        menu.items.forEach { if $0.action != #selector(NSApplication.terminate(_:)) { $0.target = self } }
        menu.delegate = self
        view.menu = menu

        UserDefaults.standard.removeObject(forKey: "device")  // 旧版の設定
        AVCaptureDevice.requestAccess(for: .audio) { ok in
            DispatchQueue.main.async { ok ? self.start() : (self.view.status = "マイクの許可がありません (システム設定 → プライバシー)") }
        }
        if CommandLine.arguments.contains("--calibrate") { calibrate() }
        Timer.scheduledTimer(withTimeInterval: 1 / 20, repeats: true) { _ in self.view.tick(now: CACurrentMediaTime()) }
        // ponytail: 既定の入力が変わったかを 2 秒ごとに見る。通知 API に置き換えるなら CoreAudio のリスナー
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in self.start() }
    }

    func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
    }

    /// 選んだデバイス。未選択か、選んだものが外れていればシステムの既定
    func wantedDevice() -> AVCaptureDevice? {
        if let id = UserDefaults.standard.string(forKey: "deviceID"), let d = devices().first(where: { $0.uniqueID == id }) { return d }
        return AVCaptureDevice.default(for: .audio)
    }

    func start() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        guard let dev = wantedDevice() else { view.status = "入力デバイスがありません"; return }
        if dev.uniqueID == activeID { return }
        session.beginConfiguration()
        session.inputs.forEach(session.removeInput)
        do {
            session.addInput(try AVCaptureDeviceInput(device: dev))
        } catch {
            session.commitConfiguration()
            view.status = "\(dev.localizedName) を開けません: \(error.localizedDescription)"
            return
        }
        if session.outputs.isEmpty {
            output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
                                    AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false]
            output.setSampleBufferDelegate(self, queue: queue)
            session.addOutput(output)
        }
        session.commitConfiguration()
        activeID = dev.uniqueID
        view.deviceName = dev.localizedName
        view.meter = Meter()  // 前のデバイスの統計を混ぜない
        view.channels = []
        view.status = nil
        if !session.isRunning { queue.async { self.session.startRunning() } }
    }

    func captureOutput(_ o: AVCaptureOutput, didOutput sb: CMSampleBuffer, from c: AVCaptureConnection) {
        guard let fd = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32 else { return }
        var abl = AudioBufferList()
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb, bufferListSizeNeededOut: nil, bufferListOut: &abl, bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &block) == noErr,
              let data = abl.mBuffers.mData else { return }
        let nch = Int(asbd.mChannelsPerFrame)
        let samples = data.assumingMemoryBound(to: Float.self)
        let frames = Int(abl.mBuffers.mDataByteSize) / 4 / max(nch, 1)
        var rms: Float = 0, peak: Float = 0, chs: [Float] = []
        for ch in 0..<nch {  // 一番大きいチャンネルを採用 (平均だと空きチャンネルで薄まる)
            var sum: Float = 0
            for i in 0..<frames { let v = samples[i * nch + ch]; sum += v * v; peak = max(peak, abs(v)) }
            let r = sqrt(sum / Float(max(frames, 1)))
            chs.append(db(r)); rms = max(rms, r)
        }
        let b = Block(t: CACurrentMediaTime(), rms: db(rms), peak: db(peak))
        DispatchQueue.main.async { self.view.meter.push(b); self.view.channels = chs }
    }

    // 右クリックメニューを開くたびに入力デバイス一覧を作り直す
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.items.filter { $0.tag == 1 }.forEach(menu.removeItem)
        let chosen = UserDefaults.standard.string(forKey: "deviceID")
        let def = AVCaptureDevice.default(for: .audio)?.localizedName ?? "なし"
        var items = [NSMenuItem(title: "入力: システムの既定 (\(def))", action: #selector(pickDevice(_:)), keyEquivalent: "")]
        items[0].state = chosen == nil ? .on : .off
        for d in devices() {
            let it = NSMenuItem(title: "入力: \(d.localizedName)", action: #selector(pickDevice(_:)), keyEquivalent: "")
            it.representedObject = d.uniqueID
            it.state = chosen == d.uniqueID ? .on : .off
            items.append(it)
        }
        items.append(.separator())
        for (i, it) in items.enumerated() { it.tag = 1; it.target = self; menu.insertItem(it, at: i) }
    }

    @objc func pickDevice(_ item: NSMenuItem) {
        UserDefaults.standard.set(item.representedObject as? String, forKey: "deviceID")
        start()
    }

    @objc func calibrate() { view.calibratingSince = CACurrentMediaTime(); view.status = nil }
    @objc func clearCalibration() { view.calibration = nil; UserDefaults.standard.removeObject(forKey: "calibration") }
}

if CommandLine.arguments.contains("--selftest") { selfTest(); exit(0) }
// --calibrate: 起動直後にキャリブレーションを始める (動作確認用)
let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)  // Dock に出さない
app.run()
