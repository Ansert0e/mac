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

struct ContentView: View {
    @StateObject private var player = Player()
    @State private var importing = false
    @State private var name = ""
    private let timer = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                HStack {
                    Button("Cargar pistas") { importing = true }
                    Spacer()
                    Toggle("Loop", isOn: $player.loop).fixedSize()
                }
                ProgressView(value: min(player.position, player.duration), total: max(player.duration, 1))
                HStack(spacing: 24) {
                    Button(player.playing ? "Pausar" : "Reproducir") {
                        if player.playing { player.stop() } else { player.play(from: player.position) }
                    }
                    Button("Al inicio") { player.stop(); player.position = 0 }
                }
                .buttonStyle(.borderedProminent)
                HStack {
                    TextField("Nombre: Coro, Verso…", text: $name).textFieldStyle(.roundedBorder)
                    Button("Marcar aquí") { player.addMark(name); name = "" }
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130))], spacing: 10) {
                    ForEach(Array(player.marks.enumerated()), id: \.offset) { i, mark in
                        Button { player.pick(i) } label: {
                            Text(mark.name).font(.title2.bold()).frame(maxWidth: .infinity, minHeight: 80)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(player.queued == i ? .orange : player.current == i ? .green : .indigo)
                        .contextMenu { Button("Borrar", role: .destructive) { player.remove(i) } }
                    }
                }
                ForEach(player.tracks) { track in TrackRow(track: track) }
            }
            .padding()
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio], allowsMultipleSelection: true) {
            if case .success(let urls) = $0 { player.position = 0; player.load(urls) }
        }
        .onReceive(timer) { _ in player.tick() }
    }
}

struct TrackRow: View {
    let track: Track
    @State private var volume: Float = 1
    var body: some View {
        HStack {
            Text(track.name).lineLimit(1).frame(width: 130, alignment: .leading)
            Slider(value: $volume, in: 0...1)
                .onChange(of: volume) { track.node.volume = $0 }
        }
    }
}
