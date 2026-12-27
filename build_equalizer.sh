#!/bin/bash
# Собирает Equalizer.app на Рабочем столе
set -e
if ! xcode-select -p >/dev/null 2>&1; then
  xcode-select --install
  echo "Дождитесь установки инструментов и запустите скрипт ещё раз."
  exit 1
fi
APP="$HOME/Desktop/Equalizer.app"
TMP="$(mktemp -d)"

cat > "$TMP/EQ.swift" <<'SWIFT'
import SwiftUI
import CoreAudio
import Carbon.HIToolbox
import Accelerate

let layouts: [Int: [Double]] = [
    5: [60, 230, 910, 3600, 14000],
    8: [63, 125, 250, 500, 1000, 2000, 4000, 8000],
    10: [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000],
    15: [25, 40, 63, 100, 160, 250, 400, 630, 1000, 1600, 2500, 4000, 6300, 10000, 16000]]
func hz(_ f: Double) -> String { f < 1000 ? String(format: "%g", f) : String(format: "%gк", f / 1000) }

// пересчитывает настройку под другое число полос
func fit(_ g: [Float], _ n: Int) -> [Float] {
    if g.count == n { return g }
    let src = (layouts[g.count] ?? layouts[8]!).map { log($0) }
    return layouts[n]!.map { f -> Float in
        let x = log(f)
        guard let j = src.firstIndex(where: { $0 >= x }) else { return g[g.count - 1] }
        if j == 0 { return g[0] }
        let t = Float((x - src[j - 1]) / (src[j] - src[j - 1]))
        return g[j - 1] + (g[j] - g[j - 1]) * t
    }
}
let sys = AudioObjectID(kAudioObjectSystemObject)

func addr(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}
func read<T>(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ initial: T) -> T {
    var a = addr(s), v = initial
    var size = UInt32(MemoryLayout<T>.size)
    _ = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(id, &a, 0, nil, &size, $0) }
    return v
}
func text(_ id: AudioObjectID, _ s: AudioObjectPropertySelector) -> String {
    let v: Unmanaged<CFString>? = read(id, s, nil)
    return v.map { $0.takeRetainedValue() as String } ?? ""
}

struct Device: Identifiable, Equatable { let id: AudioObjectID; let uid: String; let name: String }

func outputDevices() -> [Device] {
    var a = addr(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &size)
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
    AudioObjectGetPropertyData(sys, &a, 0, nil, &size, &ids)
    return ids.compactMap { id in
        var s = addr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
        var n: UInt32 = 0
        AudioObjectGetPropertyDataSize(id, &s, 0, nil, &n)
        let uid = text(id, kAudioDevicePropertyDeviceUID)
        if n == 0 || uid.hasPrefix("maceq-") { return nil }
        return Device(id: id, uid: uid, name: text(id, kAudioObjectPropertyName))
    }
}

struct Coef { var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0 }

final class Engine {
    private var tap = AudioObjectID(0), agg = AudioObjectID(0)
    private var proc: AudioDeviceIOProcID?
    private let lock = NSLock()
    private let target = UnsafeMutablePointer<Float>.allocate(capacity: 15)
    private let wanted = UnsafeMutablePointer<Float>.allocate(capacity: 15)
    private let now = UnsafeMutablePointer<Float>.allocate(capacity: 15)
    private let live = UnsafeMutablePointer<Coef>.allocate(capacity: 15)
    private let z = UnsafeMutablePointer<Float>.allocate(capacity: 60)
    private var targetRate = 48000.0, rate = 48000.0
    private var gain: Float = 1, goal: Float = 1
    private var snap = true
    var heard = false
    var peakL: Float = 0, peakR: Float = 0
    let ring = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    var head = 0
    private var count = 8, bandCount = 8
    private var freqs = layouts[8]!

    init() {
        ring.initialize(repeating: 0, count: 4096)
        target.initialize(repeating: 0, count: 15)
        wanted.initialize(repeating: 0, count: 15)
        now.initialize(repeating: 0, count: 15)
        live.initialize(repeating: Coef(), count: 15)
        z.initialize(repeating: 0, count: 60)
    }

    func set(_ gains: [Float], rate: Double) {
        lock.lock(); defer { lock.unlock() }
        count = gains.count
        for i in 0..<gains.count { target[i] = gains[i] }
        targetRate = rate
    }

    func start(_ uid: String) -> OSStatus {
        var a = addr(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid(), me = AudioObjectID(0), size = UInt32(4)
        AudioObjectGetPropertyData(sys, &a, 4, &pid, &size, &me)
        if me == 0 { return -1 }  // без этого программа слушала бы сама себя

        let d = CATapDescription(stereoGlobalTapButExcludeProcesses: [me])
        d.uuid = UUID()
        d.deviceUID = uid
        d.stream = 0
        d.muteBehavior = .mutedWhenTapped
        var err = AudioHardwareCreateProcessTap(d, &tap)
        if err != noErr { return err }

        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MacEQ",
            kAudioAggregateDeviceUIDKey: "maceq-" + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: uid,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: d.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: true]]
        ]
        err = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg)
        if err == noErr {
            z.update(repeating: 0, count: 60)
            snap = true
            err = AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { [unowned self] _, input, _, output, _ in
                self.render(input, output)
            }
        }
        if err == noErr { err = AudioDeviceStart(agg, proc) }
        if err != noErr { stop() }
        return err
    }

    func stop() {
        if let p = proc { AudioDeviceStop(agg, p); AudioDeviceDestroyIOProcID(agg, p) }
        if agg != 0 { AudioHardwareDestroyAggregateDevice(agg) }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
        proc = nil; agg = 0; tap = 0
    }

    private func render(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>) {
        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outs = UnsafeMutableAudioBufferListPointer(output)
        // поток перехвата идёт после входов самого устройства
        guard ins.count > 0, outs.count > 0,
              let src = ins[ins.count - 1].mData?.assumingMemoryBound(to: Float.self),
              let dst = outs[0].mData?.assumingMemoryBound(to: Float.self) else { return }
        let ic = Int(ins[ins.count - 1].mNumberChannels), oc = Int(outs[0].mNumberChannels)
        let frames = min(Int(ins[ins.count - 1].mDataByteSize) / (4 * ic), Int(outs[0].mDataByteSize) / (4 * oc))
        if lock.try() {
            wanted.update(from: target, count: 15)
            rate = targetRate
            if count != bandCount {
                bandCount = count; freqs = layouts[count]!
                z.update(repeating: 0, count: 60); snap = true
            }
            lock.unlock()
        }
        var pos = 0
        while pos < frames {
            let n = min(32, frames - pos)
            glide(n)
            for f in pos..<pos + n {
                gain += (goal - gain) * 0.002
                for c in 0..<min(2, oc) {
                    var x = src[f * ic + min(c, ic - 1)]
                    if abs(x) > 0.0001 { heard = true }
                    x *= gain
                    for b in 0..<bandCount {
                        let k = live[b], i = (c * 15 + b) * 2
                        let y = k.b0 * x + z[i]
                        z[i] = k.b1 * x - k.a1 * y + z[i + 1]
                        z[i + 1] = k.b2 * x - k.a2 * y
                        x = y
                    }
                    let out = max(-1, min(1, x))
                    dst[f * oc + c] = out
                    if c == 0 { peakL = max(peakL, abs(out)) }
                    if c == 1 || oc == 1 { peakR = max(peakR, abs(out)) }
                }
                ring[head & 4095] = (dst[f * oc] + dst[f * oc + min(1, oc - 1)]) * 0.5
                head &+= 1
            }
            pos += n
        }
    }

    // плавно подводит полосы к новым значениям (около 80 мс)
    private func glide(_ n: Int) {
        let step = snap ? 1 : Float(1 - exp(-Double(n) / (0.08 * rate)))
        var top: Float = 0
        for i in 0..<bandCount {
            now[i] += (wanted[i] - now[i]) * step
            top = max(top, now[i])
            live[i] = peaking(freqs[i], now[i], rate, bandCount)
        }
        goal = pow(10, -top / 20)   // запас по громкости против хрипа
        if snap { gain = goal; snap = false }
    }
}

func peaking(_ f: Double, _ db: Float, _ rate: Double, _ n: Int) -> Coef {
    if f >= rate * 0.45 { return Coef() }
    let A = pow(10, Double(db) / 40), w = 2 * Double.pi * f / rate
    let al = sin(w) / (n < 8 ? 1.4 : n > 10 ? 4.3 : 2.82), a0 = 1 + al / A, k = Float(-2 * cos(w) / a0)
    return Coef(b0: Float((1 + al * A) / a0), b1: k, b2: Float((1 - al * A) / a0),
                a1: k, a2: Float((1 - al / A) / a0))
}

struct Profile: Codable { var on = false; var gains = [Float](repeating: 0, count: 8); var preset: UUID?; var name: String? }

struct Hotkey: Codable { var code: UInt32; var mods: UInt32; var label: String }
struct Preset: Codable, Identifiable { var id = UUID(); var name: String; var gains: [Float]; var key: Hotkey? = nil }

func loadValue<T: Decodable>(_ key: String, _ fallback: T) -> T {
    UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) } ?? fallback
}
func saveValue<T: Encodable>(_ key: String, _ value: T) {
    UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
}

let keyNames: [UInt16: String] = [49: "Пробел", 36: "↩", 48: "⇥", 123: "←", 124: "→", 125: "↓", 126: "↑",
    122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12"]

// глобальные сочетания клавиш, не требуют разрешения «Универсальный доступ»
final class Hotkeys {
    static var actions: [UInt32: () -> Void] = [:]
    private var refs: [EventHotKeyRef] = []
    init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            Hotkeys.actions[id.id]?()
            return noErr
        }, 1, &spec, nil, nil)
    }
    func reset() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs = []; Hotkeys.actions = [:]
    }
    func add(_ k: Hotkey, _ action: @escaping () -> Void) -> Bool {
        let id = UInt32(refs.count + 1)
        var ref: EventHotKeyRef?
        let err = RegisterEventHotKey(k.code, k.mods, EventHotKeyID(signature: 0x4D455131, id: id),
                                      GetApplicationEventTarget(), 0, &ref)
        guard err == noErr, let r = ref else { return false }
        refs.append(r); Hotkeys.actions[id] = action
        return true
    }
}

final class Model: ObservableObject {
    @Published var devices: [Device] = []
    @Published var current = ""
    @Published var selected = ""
    @Published var status = ""
    @Published var profiles: [String: Profile] =
        (UserDefaults.standard.data(forKey: "profiles")).flatMap { try? JSONDecoder().decode([String: Profile].self, from: $0) } ?? [:]
    private let engine = Engine()
    private var running = ""
    private var rate = 48000.0

    @Published var presets: [Preset] = loadValue("presets", [Preset]()) {
        didSet { saveValue("presets", presets); register() }
    }
    @Published var toggleKey: Hotkey? = loadValue("toggle", Hotkey(code: 14, mods: UInt32(controlKey | optionKey), label: "⌃⌥E") as Hotkey?) {
        didSet { saveValue("toggle", toggleKey); register() }
    }
    @Published var recording: String? = nil
    @Published var renaming: UUID? = nil
    @Published var warning = ""
    private let hotkeys = Hotkeys()
    private var monitor: Any?

    func addPreset() {
        let p = Preset(name: "Пресет \(presets.count + 1)", gains: profiles[selected]?.gains ?? Profile().gains)
        presets.append(p)
        bind(selected, \.preset).wrappedValue = p.id
        renaming = p.id
    }

    func apply(_ id: UUID, to uid: String? = nil) {
        guard let p = presets.first(where: { $0.id == id }) else { return }
        let u = uid ?? current
        bind(u, \.gains).wrappedValue = p.gains
        bind(u, \.preset).wrappedValue = p.id
        bind(u, \.on).wrappedValue = true
    }

    func register() {
        hotkeys.reset()
        if recording != nil { return }
        var ok = true
        if let k = toggleKey {
            ok = hotkeys.add(k) { [weak self] in
                guard let m = self else { return }
                m.bind(m.current, \.on).wrappedValue = !(m.profiles[m.current]?.on ?? false)
            }
        }
        for p in presets {
            if let k = p.key, !hotkeys.add(k, { [weak self] in self?.apply(p.id) }) { ok = false }
        }
        warning = ok ? "" : "Часть сочетаний занята, назначьте другие"
    }

    func record(_ target: String) {
        finish()
        recording = target
        hotkeys.reset()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            self?.captured(e)
            return nil
        }
    }

    func finish() {
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        recording = nil
        register()
    }

    private func captured(_ e: NSEvent) {
        if e.keyCode == 53 { finish(); return }          // Esc: отмена
        if e.keyCode == 51 { assign(nil); return }       // Delete: убрать
        var mods = 0, label = ""
        if e.modifierFlags.contains(.control) { mods |= controlKey; label += "⌃" }
        if e.modifierFlags.contains(.option) { mods |= optionKey; label += "⌥" }
        if e.modifierFlags.contains(.shift) { mods |= shiftKey; label += "⇧" }
        if e.modifierFlags.contains(.command) { mods |= cmdKey; label += "⌘" }
        if mods & (controlKey | optionKey | cmdKey) == 0 { return }
        label += keyNames[e.keyCode] ?? e.charactersIgnoringModifiers?.uppercased() ?? "?"
        assign(Hotkey(code: UInt32(e.keyCode), mods: UInt32(mods), label: label))
    }

    private func assign(_ k: Hotkey?) {
        // одно сочетание может быть только у одного действия
        if let k = k {
            if toggleKey?.code == k.code && toggleKey?.mods == k.mods { toggleKey = nil }
            for i in presets.indices where presets[i].key?.code == k.code && presets[i].key?.mods == k.mods {
                presets[i].key = nil
            }
        }
        if recording == "toggle" { toggleKey = k }
        else if let i = presets.firstIndex(where: { $0.id.uuidString == recording }) { presets[i].key = k }
        finish()
    }

    @Published var bandCount: Int = loadValue("bands", 8) {
        didSet { saveValue("bands", bandCount); tick() }
    }
    @Published var theme: Int = loadValue("theme", 0) {
        didSet { saveValue("theme", theme); applyTheme() }
    }
    let meter = Meter()
    private var lastHead = 0
    private let dft = vDSP_DFT_zop_CreateSetup(nil, 4096, .FORWARD)!

    private func updateSpectrum() {
        let n = 4096, head = engine.head
        let live = !running.isEmpty && head != lastHead
        lastHead = head
        var re = [Float](repeating: 0, count: n)
        let im = re
        var outRe = re, outIm = re
        if live {
            for i in 0..<n {
                let window = 0.5 - 0.5 * cos(2 * Float.pi * Float(i) / Float(n))
                re[i] = engine.ring[(head + i) & (n - 1)] * window
            }
        }
        vDSP_DFT_Execute(dft, re, im, &outRe, &outIm)
        // по три столбика на каждую полосу
        let values = (0..<bandCount * 3).map { k -> Float in
            let lo = edge(Double(k) / 3 - 0.5), hi = edge(Double(k + 1) / 3 - 0.5)
            let a = max(1, min(n / 2 - 1, Int(lo * Double(n) / rate)))
            let b = max(a, min(n / 2 - 1, Int(hi * Double(n) / rate)))
            var peak: Float = 0
            for j in a...b { peak = max(peak, hypot(outRe[j], outIm[j])) }
            let db = 20 * log10(max(peak * 4 / Float(n), 0.000001))
            let old = k < meter.spectrum.count ? meter.spectrum[k] : 0
            return max(0, min(1, (db + 70) / 70), old - 0.05)
        }
        if values != meter.spectrum { meter.spectrum = values }
    }

    // частота в точке p, где 0, 1, 2… — центры полос
    private func edge(_ p: Double) -> Double {
        let f = layouts[bandCount]!.map { log($0) }
        let i = max(0, min(f.count - 2, Int(floor(p))))
        return exp(f[i] + (f[i + 1] - f[i]) * (p - Double(i)))
    }

    func applyTheme() {
        NSApplication.shared.appearance = theme == 1 ? NSAppearance(named: .aqua) : theme == 2 ? NSAppearance(named: .darkAqua) : nil
    }

    func band(_ uid: String, _ i: Int) -> Binding<Float> {
        Binding(get: {
            let g = fit(self.profiles[uid]?.gains ?? Profile().gains, self.bandCount)
            return i < g.count ? g[i] : 0
        }, set: { v in
            var g = fit(self.profiles[uid]?.gains ?? Profile().gains, self.bandCount)
            if i < g.count { g[i] = v; self.bind(uid, \.gains).wrappedValue = g }
        })
    }

    func remove(_ uid: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Удалить «\(profiles[uid]?.name ?? uid)»?"
        alert.informativeText = "Настройки эквалайзера для этого устройства будут стёрты. Пресеты останутся."
        alert.addButton(withTitle: "Удалить").hasDestructiveAction = true
        alert.addButton(withTitle: "Отмена")
        if alert.runModal() != .alertFirstButtonReturn { return }
        profiles[uid] = nil
        saveValue("profiles", profiles)
        tick()
    }

    private func updateMeter() {
        let new = [engine.peakL, engine.peakR].enumerated().map { i, peak -> Float in
            max(-60, 20 * log10(max(peak, 0.000001)), meter.db[i] - 1.5)
        }
        engine.peakL = 0; engine.peakR = 0
        if new != meter.db { meter.db = new }
        updateSpectrum()
    }

    init() {
        register()
        DispatchQueue.main.async { self.applyTheme() }
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.updateMeter() }
        RunLoop.main.add(t, forMode: .common)
        tick()
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    // раз в секунду: какие наушники активны и нужен ли им эквалайзер
    func tick() {
        let list = outputDevices()
        if list != devices { devices = list }
        let def = read(sys, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
        let dev = list.first { $0.id == def }
        let uid = dev?.uid ?? ""
        if uid != current { current = uid; selected = uid }
        rate = dev.map { read($0.id, kAudioDevicePropertyNominalSampleRate, 48000.0) } ?? 48000
        let p = profiles[uid] ?? Profile()
        let key = p.on ? "\(uid) \(rate)" : ""
        engine.set(fit(p.gains, bandCount), rate: rate)
        for d in list where profiles[d.uid] != nil && profiles[d.uid]?.name == nil { profiles[d.uid]?.name = d.name }
        var message = "Эквалайзер выключен для текущего устройства"
        if key != running {
            engine.stop()
            running = ""
            if p.on {
                let err = engine.start(uid)
                if err == noErr { running = key } else { message = "Не удалось запустить (ошибка \(err))" }
            }
        }
        if !running.isEmpty {
            message = engine.heard ? "Эквалайзер работает" : "Жду звук. Если музыка играет, проверьте разрешение на запись звука"
            engine.heard = false
        }
        if status != message { status = message }
    }

    func bind<T>(_ uid: String, _ path: WritableKeyPath<Profile, T>) -> Binding<T> {
        Binding(get: { self.profiles[uid, default: Profile()][keyPath: path] },
                set: {
            self.profiles[uid, default: Profile()][keyPath: path] = $0
            if let d = self.devices.first(where: { $0.uid == uid }) { self.profiles[uid]?.name = d.name }
            UserDefaults.standard.set(try? JSONEncoder().encode(self.profiles), forKey: "profiles")
            guard uid == self.current, let p = self.profiles[uid] else { return }
            self.engine.set(fit(p.gains, self.bandCount), rate: self.rate)
            if p.on == self.running.isEmpty { self.tick() }
        })
    }
}

struct Fader: View {
    @Binding var value: Float
    let height: CGFloat = 220
    var body: some View {
        ZStack(alignment: .top) {
            ForEach(Array(stride(from: -12, through: 12, by: 3)), id: \.self) { db in
                Rectangle()
                    .fill(Color.primary.opacity(db == 0 ? 0.9 : db % 6 == 0 ? 0.55 : 0.3))
                    .frame(width: db % 6 == 0 ? 30 : 20, height: db == 0 ? 2 : 1)
                    .offset(y: CGFloat(12 - db) / 24 * height)
            }
            Capsule().fill(Color.primary.opacity(0.15)).frame(width: 4, height: height)
            RoundedRectangle(cornerRadius: 4).fill(Color.accentColor).frame(width: 24, height: 12)
                .offset(y: CGFloat(12 - value) / 24 * height - 6)
        }
        .frame(width: 36, height: height, alignment: .top)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { g in
            var v = Float(max(-12, min(12, 12 - g.location.y / height * 24)))
            let tick = (v / 3).rounded() * 3 + 0   // + 0 убирает «-0.0»
            if abs(v - tick) < 0.6 {
                v = tick
                if value != tick {
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                }
            }
            if v != value { value = v }
        })
        .padding(.vertical, 6)
        .accessibilityRepresentation { Slider(value: $value, in: -12...12) }
    }
}

struct ScaleLabels: View {
    var body: some View {
        ZStack(alignment: .topTrailing) {
            ForEach([12, 6, 0, -6, -12], id: \.self) { db in
                Text(db > 0 ? "+\(db)" : "\(db)").frame(height: 14)
                    .offset(y: CGFloat(12 - db) / 24 * 220 - 7)
            }
        }
        .font(.caption).monospacedDigit()
        .frame(width: 26, height: 220, alignment: .topTrailing)
        .padding(.vertical, 6)
    }
}

final class Meter: ObservableObject { @Published var db: [Float] = [-60, -60]; @Published var spectrum: [Float] = [] }

struct MeterView: View {
    @ObservedObject var meter: Meter
    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<2, id: \.self) { i in
                let db = meter.db[i]
                VStack {
                    Text(i == 0 ? "Л" : "П").font(.caption)
                    ZStack(alignment: .bottom) {
                        Capsule().fill(Color.primary.opacity(0.12))
                        Capsule().fill(db > -3 ? Color.red : db > -12 ? Color.yellow : Color.green)
                            .frame(height: CGFloat(max(0, min(60, db + 60))) / 60 * 220)
                    }
                    .frame(width: 8, height: 220).padding(.vertical, 6)
                    Text(db <= -60 ? "— дБ" : String(format: "%.0f дБ", db)).font(.caption).monospacedDigit()
                }
                .frame(width: 42)
            }
        }
    }
}

struct SpectrumView: View {
    @ObservedObject var meter: Meter
    var body: some View {
        HStack(alignment: .bottom, spacing: 1) {
            ForEach(Array(meter.spectrum.enumerated()), id: \.offset) { _, v in
                Rectangle().fill(Color.accentColor.opacity(0.35))
                    .frame(maxWidth: .infinity).frame(height: CGFloat(v) * 220)
            }
        }
        .frame(height: 220, alignment: .bottom)
        .allowsHitTesting(false)   // не мешает двигать ползунки
    }
}

struct SettingsMenu: View {
    @ObservedObject var m: Model
    var body: some View {
        Menu {
            Picker("Количество полос", selection: $m.bandCount) {
                ForEach([5, 8, 10, 15], id: \.self) { Text("\($0)").tag($0) }
            }
            .pickerStyle(.menu)
            Picker("Тема", selection: $m.theme) {
                Text("Как в системе").tag(0)
                Text("Светлая").tag(1)
                Text("Тёмная").tag(2)
            }
            .pickerStyle(.menu)
            Menu("Добавленные устройства") {
                if m.profiles.isEmpty { Text("Пока нет") }
                ForEach(m.profiles.keys.sorted(), id: \.self) { uid in
                    Button("Удалить «\(m.profiles[uid]?.name ?? uid)»…") { m.remove(uid) }
                }
            }
        } label: { Image(systemName: "gearshape") }
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Настройки")
    }
}

struct MainView: View {
    var faders: some View {
        HStack(spacing: 8) {
            VStack {
                Text("дБ").font(.caption)
                ScaleLabels()
                Text(" ")
            }
            HStack(spacing: 8) {
            ForEach(Array(layouts[m.bandCount]!.enumerated()), id: \.offset) { i, f in
                VStack {
                    Text(String(format: "%+.1f", m.band(m.selected, i).wrappedValue))
                        .font(.caption).monospacedDigit()
                    Fader(value: m.band(m.selected, i))
                    Text(hz(f)).font(.caption)
                }
                .frame(width: 38)
            }
            }
            .overlay(SpectrumView(meter: m.meter).padding(.horizontal, -4))
            MeterView(meter: m.meter).padding(.leading, 8)
        }
        .animation(.easeOut(duration: 0.2), value: m.selected)
    }

    @ObservedObject var m: Model
    var body: some View {
        VStack(spacing: 18) {
            HStack {
            Picker("Наушники", selection: $m.selected) {
                ForEach(m.devices) { d in Text(d.uid == m.current ? "\(d.name) (сейчас)" : d.name).tag(d.uid) }
            }
            SettingsMenu(m: m)
            }
            Toggle("Применять эквалайзер к этому устройству", isOn: m.bind(m.selected, \.on))
                .toggleStyle(.switch)
            faders
            Button("Сбросить полосы") {
                withAnimation(.easeInOut(duration: 0.3)) {
                    m.bind(m.selected, \.gains).wrappedValue = Profile().gains
                }
            }
            PresetsView(m: m)
            Text(m.status).font(.caption).foregroundStyle(.secondary)
        }
        .padding(20).frame(width: max(500, CGFloat(m.bandCount) * 46 + 180))
        .onDisappear { m.finish() }
    }
}

struct PresetsView: View {
    @ObservedObject var m: Model
    @Environment(\.colorScheme) var scheme
    @FocusState var focused: Bool

    func keyButton(_ target: String, _ k: Hotkey?) -> some View {
        Button(m.recording == target ? "Нажмите…" : k?.label ?? "Клавиши") {
            if m.recording == target { m.finish() } else { m.record(target) }
        }
        .frame(width: 90)
    }

    func row(_ p: Binding<Preset>) -> some View {
        let v = p.wrappedValue
        let profile = m.profiles[m.selected]
        let active = profile?.preset == v.id && profile?.gains == v.gains
        let shade: Double = active ? (scheme == .dark ? 0.5 : 0.18) : 0
        return HStack {
            if m.renaming == v.id {
                TextField("Название", text: p.name)
                    .focused($focused)
                    .onAppear { focused = true }
                    .onSubmit { m.renaming = nil }
            } else {
                Button {
                    m.renaming = nil
                    withAnimation { m.apply(v.id, to: m.selected) }
                } label: {
                    Text(v.name).fontWeight(active ? .semibold : .regular)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Button { m.renaming = m.renaming == v.id ? nil : v.id } label: { Image(systemName: "pencil") }
                .help("Переименовать")
            keyButton(v.id.uuidString, v.key)
            Button {
                p.wrappedValue.gains = m.profiles[m.selected]?.gains ?? Profile().gains
                m.bind(m.selected, \.preset).wrappedValue = v.id
            } label: { Image(systemName: "square.and.arrow.down") }
                .help("Записать в пресет текущие полосы")
            Button { m.presets.removeAll { $0.id == v.id } } label: { Image(systemName: "trash") }
                .help("Удалить")
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(shade)))
    }

    var body: some View {
        VStack(spacing: 8) {
            Divider()
            HStack {
                Text("Пресеты").font(.headline)
                Spacer()
                Button { m.addPreset() } label: { Image(systemName: "plus") }
                    .help("Сохранить текущие полосы как пресет")
            }
            ScrollView {
                VStack(spacing: 4) {
                    ForEach($m.presets) { $p in row($p) }
                }
            }
            .frame(height: min(CGFloat(m.presets.count) * 34, 170))
            HStack {
                Text("Включить или выключить эквалайзер")
                Spacer()
                keyButton("toggle", m.toggleKey)
            }
            if !m.warning.isEmpty { Text(m.warning).font(.caption).foregroundStyle(.red) }
        }
    }
}

struct MenuView: View {
    @ObservedObject var m: Model
    @Environment(\.openWindow) var openWindow
    var body: some View {
        if let d = m.devices.first(where: { $0.uid == m.current }) {
            Toggle("Эквалайзер: \(d.name)", isOn: m.bind(d.uid, \.on))
        }
        ForEach(m.presets) { p in
            Button("\(p.name)   \(p.key?.label ?? "")") { m.apply(p.id) }
        }
        Divider()
        Button("Открыть окно") { openWindow(id: "main"); NSApp.activate() }
        Divider()
        Button("Выйти") { NSApp.terminate(nil) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main struct MacEQ: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject var m = Model()
    var body: some Scene {
        Window("Эквалайзер", id: "main") { MainView(m: m) }.windowResizability(.contentSize)
        MenuBarExtra("Эквалайзер", systemImage: "slider.vertical.3") { MenuView(m: m) }
    }
}
SWIFT

mkdir -p "$APP/Contents/MacOS"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>MacEQ</string>
<key>CFBundleIdentifier</key><string>local.maceq</string>
<key>CFBundleName</key><string>Equalizer</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSAudioCaptureUsageDescription</key><string>Нужно, чтобы применять эквалайзер к звуку других программ.</string>
</dict></plist>
PLIST

echo "Собираю приложение, это может занять минуту…"
pkill -x MacEQ || true
swiftc -O -parse-as-library -target "$(uname -m)-apple-macos15.0" "$TMP/EQ.swift" -o "$APP/Contents/MacOS/MacEQ"
codesign --force --sign - "$APP"
open "$APP"
echo "Готово: $APP"
