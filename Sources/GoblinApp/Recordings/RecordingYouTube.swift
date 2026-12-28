import SwiftUI
import WebKit

/// One user-requested playback. Only mounting the player contacts YouTube.
@MainActor final class RecordingYouTube: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    private let videoID: String
    /// The time, whether it's playing, and whether it ran to its end.
    private let onTime: (Double, Bool, Bool) -> Void
    private let onFailure: () -> Void
    private let base = URL(string: "https://\(Bundle.main.bundleIdentifier ?? "app.goblin.dictation")/")!
    // WebKit retains its message handler. SwiftUI owns the view.
    private weak var view: WKWebView?
    private var timeout: Task<Void, Never>?
    private enum Phase { case initial, loading, ready, closed }
    private var phase = Phase.initial
    private var start: Double
    private var playing = true

    init(videoID: String, start: Double, onTime: @escaping (Double, Bool, Bool) -> Void, onFailure: @escaping () -> Void) {
        self.videoID = videoID
        self.start = start.isFinite ? max(0, start) : 0
        self.onTime = onTime
        self.onFailure = onFailure
    }

    fileprivate func mount() -> WKWebView {
        if let view { return view }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // WebKit also reports scripted clicks as link activations. Remember only trusted clicks in an isolated world. The
        // address isn't kept: YouTube adds to it after the click.
        configuration.userContentController.addUserScript(WKUserScript(source: """
            function recordClick(event) {
                if (!event.isTrusted) return;
                const time = performance.now();
                window.takeClick = () => {
                    delete window.takeClick;
                    return performance.now() - time < 1000;
                };
            }
            addEventListener('click', recordClick, true);
            addEventListener('auxclick', recordClick, true);
            """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient))
        let web = WKWebView(frame: .zero, configuration: configuration)
        guard phase != .closed else { return web }
        guard videoID != "videoseries", videoID != "live_stream", videoID.wholeMatch(of: /[A-Za-z0-9_-]{11}/) != nil else {
            Task { self.fail() }
            return web
        }
        view = web
        phase = .initial
        web.navigationDelegate = self
        web.uiDelegate = self
        web.configuration.userContentController.add(self, name: "playback")
        web.loadHTMLString(html, baseURL: base)
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { self?.fail() }
        }
        return web
    }

    func play(from seconds: Double) {
        guard phase != .closed, seconds.isFinite else { return }
        start = max(0, seconds)
        playing = true
        if phase == .ready { run("player.seekTo(\(start), true); void player.playVideo()") }
    }

    func pause() {
        guard phase != .closed else { return }
        playing = false
        if phase == .ready { run("void player.pauseVideo()") }
    }

    private func run(_ script: String) {
        view?.evaluateJavaScript(script) { [weak self] _, error in
            if error != nil { self?.fail() }
        }
    }

    func close() {
        guard phase != .closed else { return }
        phase = .closed
        timeout?.cancel()
        view?.configuration.userContentController.removeScriptMessageHandler(forName: "playback")
        view?.navigationDelegate = nil
        view?.uiDelegate = nil
        view?.stopLoading()
        view?.pauseAllMediaPlayback()
        view?.loadHTMLString("", baseURL: nil)
    }

    private func fail() {
        guard phase != .closed else { return }
        close()
        onFailure()
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let origin = message.frameInfo.securityOrigin
        guard phase != .closed, message.webView === view, message.frameInfo.isMainFrame,
              origin.protocol == "https", origin.host == base.host, origin.port == 0 else { return }
        switch message.body as? String {
        case "failure": fail()
        case "ready" where phase == .loading:
            phase = .ready
            timeout?.cancel()
            if playing { play(from: start) }
            else { run("void player.cueVideoById('\(videoID)', \(start))") }
        default:
            guard phase == .ready, let sample = message.body as? [Double], sample.count == 2,
                  sample[0].isFinite, sample[0] >= 0, [0, 1, 2].contains(sample[1]) else { return }
            start = sample[0]
            playing = sample[1] == 1
            onTime(start, playing, sample[1] == 0)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard phase != .closed, let url = action.request.url, !action.shouldPerformDownload,
              url.user == nil, url.password == nil else { return .cancel }
        if !action.sourceFrame.isMainFrame, action.navigationType == .linkActivated || action.targetFrame == nil {
            await openLink(action, in: webView)
            return .cancel
        }
        guard let target = action.targetFrame, action.navigationType == .other else { return .cancel }
        if target.isMainFrame {
            guard phase == .initial, url == base else { return .cancel }
            phase = .loading
            return .allow
        }
        if url.absoluteString == "about:blank" { return .allow }
        guard url.scheme == "https", url.port == nil else { return .cancel }
        if url.host == "www.youtube.com", url.path == "/embed/\(videoID)" { return .allow }
        // Allow the player's own supporting frames, including ads.
        guard !action.sourceFrame.isMainFrame, let host = url.host else { return .cancel }
        let domains = ["doubleclick.net", "googlesyndication.com", "googleapis.com"]
        return domains.contains { host == $0 || host.hasSuffix("." + $0) } ? .allow : .cancel
    }

    /// YouTube's title, channel and Watch on YouTube links ask for a new window.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        Task { await openLink(action, in: webView) }
        return nil
    }

    /// Hands a link from inside the player to the browser, once for each click a person just made in the same frame.
    private func openLink(_ action: WKNavigationAction, in webView: WKWebView) async {
        guard phase != .closed, !action.sourceFrame.isMainFrame, !action.shouldPerformDownload, let url = action.request.url,
              url.scheme == "https", url.user == nil, url.password == nil, let host = url.host, !host.isEmpty else { return }
        let clicked = try? await webView.evaluateJavaScript("window.takeClick?.()", in: action.sourceFrame, contentWorld: .defaultClient)
        if phase != .closed, clicked as? Bool == true { NSWorkspace.shared.open(url) }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail() }

    private var html: String {
        """
        <!doctype html>
        <meta name="referrer" content="strict-origin-when-cross-origin">
        <style>html, body { margin: 0; background: #000; } iframe { display: block; width: 100vw; height: 100vh }</style>
        <div id="video"></div>
        <script>
        const send = value => window.webkit.messageHandlers.playback.postMessage(value);
        const fail = () => send('failure');
        let player, lastTime, lastState;
        function sample() {
            const state = player.getPlayerState(), time = player.getCurrentTime();
            if (![0, 1, 2].includes(state) || (state === lastState && time === lastTime)) return;
            lastTime = time;
            lastState = state;
            send([time, state]);
        }
        function onYouTubeIframeAPIReady() {
            player = new YT.Player('video', {
                videoId: '\(videoID)', playerVars: {origin: location.origin, playsinline: 1},
                events: {
                    onReady() { send('ready'); setInterval(sample, 250); },
                    onStateChange: sample, onError: fail, onAutoplayBlocked: fail
                }
            });
        }
        </script>
        <script src="https://www.youtube.com/iframe_api" onerror="fail()"></script>
        """
    }
}

struct RecordingYouTubeView: NSViewRepresentable {
    let playback: RecordingYouTube

    func makeNSView(context: Context) -> WKWebView { playback.mount() }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
