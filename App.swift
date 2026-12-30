import SwiftUI
import WebKit
import AVFoundation
import TorrServerKit

@main
struct TorrServerApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

private let baseURL = URL(string: "http://127.0.0.1:8090")!

@MainActor
final class Server: ObservableObject {
    enum State { case stopped, starting, running, stopping }
    @Published var state = State.stopped
    @Published var error: String?
    private let queue = DispatchQueue(label: "torrserver.control")
    private let keepAlive = KeepAlive()

    private var dataDir: String {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TorrServer", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    func start() {
        guard state == .stopped else { return }
        state = .starting
        error = nil
        let dir = dataDir
        queue.async {
            let message = TorrserverkitStartServer(8090, dir)
            Task { @MainActor in
                if !message.isEmpty {
                    self.error = message
                    self.state = .stopped
                    return
                }
                for _ in 0..<40 {
                    if await self.ping() {
                        self.state = .running
                        self.updateBackground()
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                }
                self.error = "Сервер не отвечает на порту 8090"
                self.state = .running   // оставляем возможность нажать «Стоп»
            }
        }
    }

    func stop(then: (@MainActor () -> Void)? = nil) {
        guard state == .running else { return }
        state = .stopping
        keepAlive.stop()
        queue.async {
            TorrserverkitStopServer()
            Task { @MainActor in
                self.state = .stopped
                then?()
            }
        }
    }

    func updateBackground() {
        if state == .running && UserDefaults.standard.bool(forKey: "background") {
            keepAlive.start()
        } else {
            keepAlive.stop()
        }
    }

    // После заморозки приложения iOS может закрыть сокет: проверяем и перезапускаем.
    func resume() {
        guard state == .running else { return }
        Task {
            if await ping() { updateBackground() }
            else { stop { self.start() } }
        }
    }

    private func ping() async -> Bool {
        var request = URLRequest(url: baseURL.appendingPathComponent("echo"))
        request.timeoutInterval = 2
        let response = try? await URLSession.shared.data(for: request).1
        return (response as? HTTPURLResponse)?.statusCode == 200
    }
}

// Беззвучный звук не даёт iOS заморозить приложение (только для sideload).
final class KeepAlive {
    private var player: AVAudioPlayer?

    func start() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, options: .mixWithOthers)
        try? session.setActive(true)
        if player == nil {
            player = try? AVAudioPlayer(data: Self.silence())
            player?.numberOfLoops = -1
        }
        player?.play()
    }

    func stop() {
        guard player != nil else { return }
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false)
    }

    private static func silence() -> Data {   // 1 с, 8 кГц, 16 бит, моно
        var data = Data()
        func text(_ s: String) { data.append(contentsOf: Array(s.utf8)) }
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        text("RIFF"); u32(16036); text("WAVEfmt "); u32(16); u16(1); u16(1)
        u32(8000); u32(16000); u16(2); u16(16); text("data"); u32(16000)
        data.append(Data(count: 16000))
        return data
    }
}

struct ContentView: View {
    @StateObject private var server = Server()
    @Environment(\.scenePhase) private var phase
    @AppStorage("autostart") private var autostart = true
    @AppStorage("background") private var background = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Circle().fill(server.state == .running ? .green : .red).frame(width: 12, height: 12)
                    Text(title)
                    Spacer()
                    Button(server.state == .running ? "Стоп" : "Запустить") {
                        server.state == .running ? server.stop() : server.start()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(server.state == .starting || server.state == .stopping)
                }
                .padding()
                if let error = server.error { Text(error).foregroundStyle(.red).padding(.horizontal) }
                if server.state == .running {
                    WebView(url: baseURL)
                } else {
                    Spacer()
                }
            }
            .navigationTitle("TorrServer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Menu {
                    Toggle("Автозапуск", isOn: $autostart)
                    Toggle("Работа в фоне (расходует батарею)", isOn: $background)
                } label: { Image(systemName: "gearshape") }
            }
        }
        .task { if autostart { server.start() } }
        .onChange(of: background) { server.updateBackground() }
        .onChange(of: phase) { if phase == .active { server.resume() } }
    }

    private var title: String {
        switch server.state {
        case .stopped: "Остановлен"
        case .starting: "Запускается…"
        case .running: "Запущен · порт 8090"
        case .stopping: "Останавливается…"
        }
    }
}

struct WebView: UIViewRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        // vlc://, infuse://, magnet: и т. п. открываются во внешних приложениях
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            if let url = action.request.url, let scheme = url.scheme?.lowercased(),
               !["http", "https", "about", "blob", "data"].contains(scheme) {
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        }

        // ссылки target=_blank: внешние сайты в Safari, локальные здесь же
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = action.request.url {
                if url.host == "127.0.0.1" { webView.load(action.request) }
                else { UIApplication.shared.open(url) }
            }
            return nil
        }
    }
}
