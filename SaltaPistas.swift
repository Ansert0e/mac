import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

@main
struct SaltaPistasApp: App {
    var body: some Scene { WindowGroup { ContentView().preferredColorScheme(.dark) } }
}

struct Mark: Codable { var time: Double; var name: String }
struct Track: Identifiable {
    let id = UUID()
    let name: String
    let file: AVAudioFile
    let node = AVAudioPlayerNode()
}
struct Segment { let start: Double; let from: Double; let to: Double }

final class Player: ObservableObject {
    @Published var tracks: [Track] = []
    @Published var marks: [Mark] = []
    @Published var playing = false
    @Published var position = 0.0
    @Published var queued: Int?
    @Published var loop = false
    private let engine = AVAudioEngine()
    private var segments: [Segment] = []
    private var key = ""
    var duration: Double {
        tracks.map { Double($0.file.length) / $0.file.processingFormat.sampleRate }.min() ?? 0
    }
    var current: Int? { marks.lastIndex { $0.time <= position + 0.02 } }

    func load(_ urls: [URL]) {
        stop()
        tracks.forEach { engine.detach($0.node) }
        tracks = urls.compactMap { url in
            let ok = url.startAccessingSecurityScopedResource()
            defer { if ok { url.stopAccessingSecurityScopedResource() } }
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.removeItem(at: copy)
            try? FileManager.default.copyItem(at: url, to: copy)
            guard let file = try? AVAudioFile(forReading: copy) else { return nil }
            return Track(name: url.lastPathComponent, file: file)
        }
        for t in tracks {
            engine.attach(t.node)
            engine.connect(t.node, to: engine.mainMixerNode, format: t.file.processingFormat)
        }
        key = tracks.map(\.name).sorted().joined(separator: "|")
        let data = UserDefaults.standard.data(forKey: key)
        marks = data.flatMap { try? JSONDecoder().decode([Mark].self, from: $0) } ?? []
    }

    private func end(after time: Double) -> Double {
        marks.first { $0.time > time + 0.02 }?.time ?? duration
    }

    private func schedule(from: Double, at start: Double) {
        let to = end(after: from)
        for t in tracks {
            let rate = t.file.processingFormat.sampleRate
            let frames = AVAudioFrameCount(max(0, (to - from) * rate))
            guard frames > 0 else { continue }
            t.node.scheduleSegment(t.file, startingFrame: AVAudioFramePosition(from * rate), frameCount: frames, at: nil)
        }
        segments.append(Segment(start: start, from: from, to: to))
    }

    func play(from: Double) {
        stop()
        guard !tracks.isEmpty else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: .mixWithOthers)
        try? AVAudioSession.sharedInstance().setActive(true)
        guard (try? engine.start()) != nil else { return }
        position = from < duration - 0.05 ? from : 0
        schedule(from: position, at: 0)
        let when = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.1))
        tracks.forEach { $0.node.play(at: when) }
        playing = true
    }

    func stop() {
        tracks.forEach { $0.node.stop() }
        segments = []
        queued = nil
        playing = false
    }

    func tick() {
        guard playing, let node = tracks.first?.node, let last = segments.last,
              let renderTime = node.lastRenderTime,
              let playerTime = node.playerTime(forNodeTime: renderTime) else { return }
        let elapsed = max(0, Double(playerTime.sampleTime) / playerTime.sampleRate)
        let lastEnd = last.start + last.to - last.from
        if let s = segments.last(where: { $0.start <= elapsed }) {
            position = min(s.to, s.from + elapsed - s.start)
        }
        if lastEnd - elapsed < 0.25 {
            let next = queued.map { marks[$0].time } ?? (loop ? last.from : last.to)
            if next < duration - 0.05 {
                schedule(from: next, at: lastEnd)
                queued = nil
            } else if elapsed >= lastEnd {
                stop()
                position = 0
            }
        }
    }

    func pick(_ i: Int) {
        if playing { queued = i } else { play(from: marks[i].time) }
    }
    func addMark(_ name: String) {
        marks.append(Mark(time: position, name: name.isEmpty ? "Parte \(marks.count + 1)" : name))
        marks.sort { $0.time < $1.time }
        save()
    }
    func remove(_ i: Int) {
        let wasPlaying = playing
        stop()
        marks.remove(at: i)
        save()
        if wasPlaying { play(from: position) }
    }
    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(marks), forKey: key)
    }
}

let lima = Color(red: 0.74, green: 0.93, blue: 0.22)
let asfalto = Color(red: 0.09, green: 0.10, blue: 0.11)
let lata = Color(red: 0.17, green: 0.19, blue: 0.21)

func reloj(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }

struct ContentView: View {
    @StateObject private var player = Player()
    @State private var importing = false
    @State private var name = ""
    @State private var volumes: [UUID: Float] = [:]
    @State private var muted: Set<UUID> = []
    @State private var solo: Set<UUID> = []
    private let timer = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            asfalto.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack {
                        Text("PlayTrash").font(.system(size: 34, weight: .black, design: .rounded)).foregroundColor(lima)
                        Spacer()
                        Button { importing = true } label: { Label("Pistas", systemImage: "folder.fill") }.buttonStyle(.bordered)
                    }
                    transport
                    pads
                    HStack {
                        TextField("Nombre de la parte", text: $name).textFieldStyle(.roundedBorder)
                        Button("Marcar aquí") { player.addMark(name); name = "" }.buttonStyle(.bordered)
                    }
                    .disabled(player.tracks.isEmpty)
                    mixer
                }
                .padding(20)
            }
        }
        .tint(lima)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio], allowsMultipleSelection: true) {
            if case .success(let urls) = $0 {
                player.position = 0; muted = []; solo = []; volumes = [:]
                player.load(urls)
            }
        }
        .onReceive(timer) { _ in player.tick() }
    }

    var transport: some View {
        VStack(spacing: 12) {
            HStack {
                Text(reloj(player.position)).font(.system(size: 48, weight: .bold).monospacedDigit())
                Spacer()
                Text(reloj(player.duration)).font(.title3.monospacedDigit()).foregroundColor(.secondary)
            }
            ProgressView(value: min(player.position, player.duration), total: max(player.duration, 1))
            HStack(spacing: 36) {
                Button { player.stop(); player.position = 0 } label: { Image(systemName: "backward.end.fill") }
                Button {
                    if player.playing { player.stop() } else { player.play(from: player.position) }
                } label: { Image(systemName: player.playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 68)) }
                Button { player.loop.toggle() } label: {
                    Image(systemName: "repeat").foregroundColor(player.loop ? lima : .gray)
                }
            }
            .font(.title)
        }
        .padding(18)
        .background(lata, in: RoundedRectangle(cornerRadius: 20))
    }

    @ViewBuilder var pads: some View {
        if player.marks.isEmpty {
            Text(player.tracks.isEmpty ? "Tocá Pistas y elegí los audios de una canción." : "Marcá dónde empieza cada parte.")
                .foregroundColor(.secondary)
        }
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 12)], spacing: 12) {
            ForEach(Array(player.marks.enumerated()), id: \.offset) { i, mark in
                let now = player.current == i, next = player.queued == i
                Button { player.pick(i) } label: {
                    VStack(spacing: 4) {
                        Text(mark.name).font(.title2.bold())
                        Text(next ? "Sigue" : now ? "Sonando" : reloj(mark.time)).font(.footnote)
                    }
                    .frame(maxWidth: .infinity, minHeight: 96)
                    .foregroundColor(now || next ? .black : .white)
                    .background(now ? lima : next ? Color.orange : lata, in: RoundedRectangle(cornerRadius: 16))
                }
                .contextMenu { Button("Borrar", role: .destructive) { player.remove(i) } }
            }
        }
    }

    var mixer: some View {
        VStack(spacing: 8) {
            ForEach(player.tracks) { t in
                HStack(spacing: 10) {
                    Text((t.name as NSString).deletingPathExtension).lineLimit(1).frame(width: 90, alignment: .leading)
                    chip("M", on: muted.contains(t.id), color: .red) { muted.formSymmetricDifference([t.id]); mix() }
                    chip("S", on: solo.contains(t.id), color: .yellow) { solo.formSymmetricDifference([t.id]); mix() }
                    Slider(value: Binding(get: { volumes[t.id] ?? 1 }, set: { volumes[t.id] = $0; mix() }), in: 0...1)
                }
                .padding(10)
                .background(lata, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    func chip(_ text: String, on: Bool, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).bold().frame(width: 34, height: 34)
                .foregroundColor(on ? .black : .white)
                .background(on ? color : asfalto, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    func mix() {
        for t in player.tracks {
            let audible = !muted.contains(t.id) && (solo.isEmpty || solo.contains(t.id))
            t.node.volume = audible ? volumes[t.id] ?? 1 : 0
        }
    }
}
