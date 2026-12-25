import SwiftUI
import AVFoundation
import MediaPlayer
import YouTubeKit

struct Song: Codable, Identifiable, Equatable {
    let id: String
    let title: String
    let artist: String
    var art: URL? { URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg") }
}

struct Line: Identifiable { let id: Int; let time: Double; let text: String }

enum API {
    static func search(_ query: String) async throws -> [Song] {
        var req = URLRequest(url: URL(string: "https://music.youtube.com/youtubei/v1/search?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "context": ["client": ["clientName": "WEB_REMIX", "clientVersion": "1.20240101.01.00", "hl": "en"]],
            "query": query, "params": "EgWKAQIIAWoMEA4QChADEAQQCRAF"])
        let (data, _) = try await URLSession.shared.data(for: req)
        var songs: [Song] = []
        func walk(_ node: Any) {
            if let list = node as? [Any] { list.forEach(walk); return }
            guard let dict = node as? [String: Any] else { return }
            guard let row = dict["musicResponsiveListItemRenderer"] as? [String: Any] else {
                dict.values.forEach(walk); return
            }
            guard let id = (row["playlistItemData"] as? [String: Any])?["videoId"] as? String,
                  let cols = row["flexColumns"] as? [[String: Any]], cols.count > 1 else { return }
            func first(_ i: Int) -> String {
                let col = cols[i]["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any]
                let runs = (col?["text"] as? [String: Any])?["runs"] as? [[String: Any]]
                return runs?.first?["text"] as? String ?? ""
            }
            songs.append(Song(id: id, title: first(0), artist: first(1)))
        }
        walk(try JSONSerialization.jsonObject(with: data))
        return songs
    }

    static func lyrics(_ song: Song) async -> [Line] {
        var parts = URLComponents(string: "https://lrclib.net/api/search")!
        parts.queryItems = [.init(name: "track_name", value: song.title), .init(name: "artist_name", value: song.artist)]
        struct Result: Decodable { let syncedLyrics: String? }
        guard let (data, _) = try? await URLSession.shared.data(from: parts.url!),
              let found = try? JSONDecoder().decode([Result].self, from: data),
              let lrc = found.compactMap(\.syncedLyrics).first else { return [] }
        return lrc.split(separator: "\n").enumerated().compactMap { i, row in
            let p = row.dropFirst().split(separator: "]", maxSplits: 1)
            let t = p.first?.split(separator: ":") ?? []
            guard p.count == 2, t.count == 2, let m = Double(t[0]), let s = Double(t[1]) else { return nil }
            return Line(id: i, time: m * 60 + s, text: p[1].trimmingCharacters(in: .whitespaces))
        }
    }
}

@MainActor
final class Player: ObservableObject {
    @Published var queue: [Song] = []
    @Published var index = 0
    @Published var playing = false
    @Published var time = 0.0
    @Published var lines: [Line] = []
    @Published var message = ""
    @Published var liked: [Song] = [] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(liked), forKey: "liked") }
    }
    private let player = AVPlayer()
    var current: Song? { queue.indices.contains(index) ? queue[index] : nil }

    init() {
        if let d = UserDefaults.standard.data(forKey: "liked"),
           let s = try? JSONDecoder().decode([Song].self, from: d) { liked = s }
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] t in
            Task { @MainActor in self?.time = t.seconds }
        }
        NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.skip(1) }
        }
        let c = MPRemoteCommandCenter.shared()
        func on(_ cmd: MPRemoteCommand, _ action: @escaping @MainActor (Player) -> Void) {
            cmd.addTarget { [weak self] _ in
                Task { @MainActor in if let self { action(self) } }
                return .success
            }
        }
        on(c.playCommand) { $0.toggle() }
        on(c.pauseCommand) { $0.toggle() }
        on(c.nextTrackCommand) { $0.skip(1) }
        on(c.previousTrackCommand) { $0.skip(-1) }
    }

    func start(_ songs: [Song], at i: Int) {
        queue = songs
        index = i
        Task { await load() }
    }

    func skip(_ step: Int) {
        guard queue.indices.contains(index + step) else { playing = false; return }
        index += step
        Task { await load() }
    }

    func toggle() {
        if playing { player.pause() } else { player.play() }
        playing.toggle()
        info()
    }

    private func info() {
        guard let s = current else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: s.title, MPMediaItemPropertyArtist: s.artist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0]
    }

    private func load() async {
        guard let song = current else { return }
        player.pause()
        player.replaceCurrentItem(with: nil)
        playing = false; time = 0; lines = []; message = "Loading..."
        do {
            let streams = try await YouTube(videoID: song.id).streams
            guard song == current else { return }
            guard let stream = streams.filterAudioOnly().filter({ $0.fileExtension == .m4a })
                .highestAudioBitrateStream() else { message = "No playable audio"; return }
            try AVAudioSession.sharedInstance().setActive(true)
            player.replaceCurrentItem(with: AVPlayerItem(url: stream.url))
            player.play()
            playing = true; message = ""
            info()
            let found = await API.lyrics(song)
            if song == current { lines = found }
        } catch {
            if song == current { message = "Error: \(error.localizedDescription)" }
        }
    }
}

@main
struct AuralisTestApp: App {
    @StateObject private var player = Player()
    var body: some Scene {
        WindowGroup {
            TabView {
                SearchView().bar().tabItem { Label("Search", systemImage: "magnifyingglass") }
                NavigationStack { SongList(songs: player.liked).navigationTitle("Liked") }
                    .bar().tabItem { Label("Liked", systemImage: "heart") }
            }
            .environmentObject(player)
        }
    }
}

struct SearchView: View {
    @State private var query = ""
    @State private var results: [Song] = []
    @State private var note = ""
    var body: some View {
        NavigationStack {
            SongList(songs: results)
                .overlay { Text(note).foregroundStyle(.secondary) }
                .navigationTitle("Auralis")
                .searchable(text: $query, prompt: "Songs or artists")
                .onSubmit(of: .search) {
                    Task {
                        note = "Searching..."
                        do {
                            results = try await API.search(query)
                            note = results.isEmpty ? "No results" : ""
                        } catch { note = error.localizedDescription }
                    }
                }
        }
    }
}

struct SongList: View {
    @EnvironmentObject var player: Player
    let songs: [Song]
    var body: some View {
        List(songs) { song in
            Button { player.start(songs, at: songs.firstIndex(of: song) ?? 0) } label: {
                HStack {
                    AsyncImage(url: song.art) { $0.resizable().scaledToFill() } placeholder: { Color.gray }
                        .frame(width: 48, height: 48).clipShape(RoundedRectangle(cornerRadius: 6))
                    VStack(alignment: .leading) {
                        Text(song.title).lineLimit(1)
                        Text(song.artist).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .foregroundStyle(.primary)
        }
    }
}

struct MiniBar: ViewModifier {
    @EnvironmentObject var player: Player
    @State private var open = false
    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom) {
            if let song = player.current {
                HStack {
                    Button { open = true } label: {
                        Text(player.message.isEmpty ? song.title : player.message).lineLimit(2)
                        Spacer()
                    }
                    Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.fill" : "play.fill") }
                    Button { player.skip(1) } label: { Image(systemName: "forward.fill") }
                }
                .padding().background(.thinMaterial)
                .sheet(isPresented: $open) { NowPlaying() }
            }
        }
    }
}
extension View { func bar() -> some View { modifier(MiniBar()) } }

struct NowPlaying: View {
    @EnvironmentObject var player: Player
    var body: some View {
        if let song = player.current {
            let active = player.lines.last(where: { $0.time <= player.time })?.id
            VStack(spacing: 16) {
                AsyncImage(url: song.art) { $0.resizable().scaledToFit() } placeholder: { Color.gray }
                    .frame(height: 200)
                Text(song.title).font(.title2.bold()).multilineTextAlignment(.center)
                Text(song.artist).foregroundStyle(.secondary)
                ScrollViewReader { proxy in
                    ScrollView {
                        ForEach(player.lines) { line in
                            Text(line.text).font(.title3)
                                .opacity(line.id == active ? 1 : 0.35)
                                .padding(4).id(line.id)
                        }
                    }
                    .onChange(of: active) { id in withAnimation { proxy.scrollTo(id, anchor: .center) } }
                }
                HStack(spacing: 40) {
                    Button {
                        if let i = player.liked.firstIndex(of: song) { player.liked.remove(at: i) }
                        else { player.liked.append(song) }
                    } label: { Image(systemName: player.liked.contains(song) ? "heart.fill" : "heart") }
                    Button { player.skip(-1) } label: { Image(systemName: "backward.fill") }
                    Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.fill" : "play.fill") }
                    Button { player.skip(1) } label: { Image(systemName: "forward.fill") }
                }
                .font(.title)
            }
            .padding()
        }
    }
}
