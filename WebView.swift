import SwiftUI
import WebKit

/// SwiftUI wrapper around WKWebView so the provider's player stays integrated in the app.
struct WebView: UIViewRepresentable {
    let url: URL
    /// Bump to force a fresh load of `url` (e.g. a "Try Again" button).
    var reloadToken: Int = 0
    @Binding var isLoading: Bool
    @Binding var errorMessage: String?
    /// Called on the main thread for every message the player page sends.
    var onMessage: ((PlayerBridgeMessage) -> Void)? = nil

    /// Name of the JS message channel used by the injected bridge script.
    private static let messageHandlerName = "nightflixPlayerEvents"

    func makeCoordinator() -> Coordinator {
        Coordinator(isLoading: $isLoading, errorMessage: $errorMessage, onMessage: onMessage)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Present as Mobile Safari so providers serve their regular mobile player.
        configuration.applicationNameForUserAgent = "Version/18.0 Mobile/15E148 Safari/604.1"

        let contentController = configuration.userContentController
        contentController.add(
            WeakScriptMessageHandler(context.coordinator),
            name: Self.messageHandlerName
        )
        contentController.addUserScript(
            WKUserScript(
                source: Self.tapShieldScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
        contentController.addUserScript(
            WKUserScript(
                source: Self.playerBridgeScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        contentController.addUserScript(
            WKUserScript(
                source: Self.resumeLoopGuardScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        // Prefer Simplified Chinese subtitles whenever the provider exposes standard
        // HTML5 text tracks. Cross-origin/custom subtitle renderers remain provider-controlled.
        contentController.addUserScript(
            WKUserScript(
                source: Self.simplifiedChineseSubtitleScript,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: false
            )
        )

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.allowsBackForwardNavigationGestures = false
        webView.scrollView.backgroundColor = .black
        webView.scrollView.bounces = false
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        context.coordinator.load(url, reloadToken: reloadToken, in: webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onMessage = onMessage
        context.coordinator.load(url, reloadToken: reloadToken, in: webView)
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        // Stop audio immediately when the player closes instead of waiting for
        // the web view to be deallocated.
        webView.stopLoading()
        webView.pauseAllMediaPlayback(completionHandler: nil)
        webView.configuration.userContentController.removeScriptMessageHandler(forName: messageHandlerName)
    }

    /// Keeps the player's controls responsive on pages that also carry pop-up ad scripts.
    ///
    /// Those scripts listen for every tap on `window` and `document` in the capture phase
    /// and cancel it (`preventDefault` + `stopImmediatePropagation`) before trying to open
    /// an ad window. Their frequency cap only starts once that window opens, and the app
    /// never opens it, so the cap never kicks in and every later tap is swallowed too: the
    /// fullscreen, settings and skip buttons stop responding.
    ///
    /// Tap and click listeners that scripts from *other* sites attach to the window or the
    /// document still run, but they can no longer cancel the tap or stop it from reaching
    /// the player. The page's own scripts (any host with the page's brand label, such as
    /// `vidfast` for `vidfast.vc`) are left alone. Runs in every frame, so an embedded
    /// server page gets the same protection against its own ad scripts.
    private static let tapShieldScript = #"""
    (function () {
        "use strict";
        if (!window.EventTarget || !window.Event || !window.WeakMap) { return; }

        var tapEvents = {
            touchstart: true, touchend: true, pointerdown: true, pointerup: true,
            mousedown: true, mouseup: true, click: true
        };
        var otherSite = "#other";

        // `vidfast` for vidfast.vc or www.vidfast.pro (matches WebView.brandLabel(of:)).
        function brandOf(host) {
            var labels = String(host || "").toLowerCase().split(".").filter(Boolean);
            if (labels.length === 0) { return null; }
            return labels.length >= 2 ? labels[labels.length - 2] : labels[0];
        }

        var ownBrand = brandOf(location.hostname);
        if (!ownBrand) { return; }

        // The site of the page script calling in, from the first stack frame with a web
        // URL (user scripts such as this one have none). Blob and data scripts count as
        // another site; null when no page script is on the stack.
        function callerBrand() {
            var stack;
            try { throw new Error(); } catch (error) { stack = String(error.stack || ""); }
            var lines = stack.split("\n");
            for (var i = 0; i < lines.length; i++) {
                if (/\b(?:blob|data):/.test(lines[i])) { return otherSite; }
                var match = /\bhttps?:\/\/([^\/\s:@]+)/.exec(lines[i]);
                if (match) { return brandOf(match[1]) || otherSite; }
            }
            return null;
        }

        function isPageWideTarget(target) {
            return target === window || target === document ||
                target === document.documentElement || (document.body !== null && target === document.body);
        }

        // Events a listener from another site is handling right now.
        var shielded = [];
        function isShielded(event) {
            return shielded.length > 0 && shielded.indexOf(event) !== -1;
        }

        var wrappers = new WeakMap();
        function shieldedListener(listener) {
            var wrapper = wrappers.get(listener);
            if (!wrapper) {
                wrapper = function (event) {
                    shielded.push(event);
                    try {
                        return typeof listener === "function"
                            ? listener.call(this, event)
                            : listener.handleEvent(event);
                    } finally {
                        shielded.pop();
                    }
                };
                wrappers.set(listener, wrapper);
            }
            return wrapper;
        }

        // Patched functions still print as native code, so scripts that look for patches
        // don't route around them.
        var nativeToString = Function.prototype.toString;
        var originals = new WeakMap();
        function disguise(replacement, original) {
            originals.set(replacement, original);
            return replacement;
        }

        var targetPrototype = EventTarget.prototype;
        var nativeAdd = targetPrototype.addEventListener;
        var nativeRemove = targetPrototype.removeEventListener;

        targetPrototype.addEventListener = disguise(function addEventListener(type, listener) {
            if (listener && tapEvents[type] === true && isPageWideTarget(this)) {
                var brand = callerBrand();
                if (brand !== null && brand !== ownBrand) {
                    var args = Array.prototype.slice.call(arguments);
                    args[1] = shieldedListener(listener);
                    return nativeAdd.apply(this, args);
                }
            }
            return nativeAdd.apply(this, arguments);
        }, nativeAdd);

        targetPrototype.removeEventListener = disguise(function removeEventListener(type, listener) {
            var wrapper = listener ? wrappers.get(listener) : undefined;
            if (wrapper) {
                var args = Array.prototype.slice.call(arguments);
                args[1] = wrapper;
                nativeRemove.apply(this, args);
            }
            return nativeRemove.apply(this, arguments);
        }, nativeRemove);

        var eventPrototype = Event.prototype;
        var nativePreventDefault = eventPrototype.preventDefault;
        var nativeStopPropagation = eventPrototype.stopPropagation;
        var nativeStopImmediatePropagation = eventPrototype.stopImmediatePropagation;

        eventPrototype.preventDefault = disguise(function preventDefault() {
            if (!isShielded(this)) { nativePreventDefault.call(this); }
        }, nativePreventDefault);
        eventPrototype.stopPropagation = disguise(function stopPropagation() {
            if (!isShielded(this)) { nativeStopPropagation.call(this); }
        }, nativeStopPropagation);
        eventPrototype.stopImmediatePropagation = disguise(function stopImmediatePropagation() {
            if (!isShielded(this)) { nativeStopImmediatePropagation.call(this); }
        }, nativeStopImmediatePropagation);

        // The legacy spellings: `returnValue = false` and `cancelBubble = true`.
        ["returnValue", "cancelBubble"].forEach(function (name) {
            var descriptor = Object.getOwnPropertyDescriptor(eventPrototype, name);
            if (!descriptor || !descriptor.set || !descriptor.configurable) { return; }
            var setter = descriptor.set;
            Object.defineProperty(eventPrototype, name, {
                configurable: true,
                enumerable: descriptor.enumerable,
                get: descriptor.get,
                set: disguise(function (value) {
                    if (isShielded(this)) { return; }
                    setter.call(this, value);
                }, setter)
            });
        });

        Function.prototype.toString = disguise(function toString() {
            return nativeToString.call(originals.get(this) || this);
        }, nativeToString);
    })();
    """#

    /// Forwards the player's `postMessage` traffic to native code. VidFast posts
    /// `PLAYER_EVENT` envelopes and a `status` object; Videasy-style providers post
    /// flat progress payloads (sometimes as JSON strings). Anything else sharing the
    /// window is ignored. Touches on the page are reported (throttled) so the app can
    /// show its own chrome together with the player's controls.
    private static let playerBridgeScript = """
    (function () {
        var handlers = window.webkit && window.webkit.messageHandlers;
        var channel = handlers && handlers.\(messageHandlerName);
        if (!channel) { return; }

        function post(payload) {
            try { channel.postMessage(payload); } catch (e) {}
        }

        function normalize(raw) {
            var payload = raw;
            if (typeof raw === "string") {
                try { payload = JSON.parse(raw); } catch (e) { return null; }
            }
            if (!payload || typeof payload !== "object") { return null; }
            return payload;
        }

        function shouldForward(payload) {
            if (payload.type === "PLAYER_EVENT") {
                return !!payload.data && typeof payload.data === "object";
            }
            if (payload.event === "status") { return true; }
            var hasPosition = payload.timestamp !== undefined || payload.progress !== undefined;
            var hasIdentity = payload.id !== undefined || payload.type !== undefined;
            return hasPosition && hasIdentity;
        }

        window.addEventListener("message", function (event) {
            var payload = normalize(event.data);
            if (!payload || !shouldForward(payload)) { return; }
            try { post(JSON.parse(JSON.stringify(payload))); } catch (e) {}
        }, false);

        var lastTouch = 0;
        function reportInteraction() {
            var now = Date.now();
            if (now - lastTouch < 350) { return; }
            lastTouch = now;
            post({ type: "NIGHTFLIX_INTERACTION" });
        }
        document.addEventListener("touchstart", reportInteraction, { capture: true, passive: true });
        document.addEventListener("mousedown", reportInteraction, { capture: true, passive: true });
    })();
    """

    /// Works around an embed-player quirk: when the embed is opened with a resume start
    /// time (`startAt`, or `progress` for Videasy-style providers), the player can
    /// re-apply that exact seek on *every* playback tick, which snaps the video back and
    /// makes it loop on the resume second.
    ///
    /// We intercept the `<video>` element's `currentTime` setter and only honor a seek
    /// to the resume value when it's a genuine (re)start:
    ///   * the first resume after load, and
    ///   * after a real jump back toward the start — e.g. iOS reloads the HLS media and
    ///     resets to 0:00 when handing off to the native full-screen player.
    /// The per-tick repeats (which arrive while playback is already at/after the resume
    /// point) are ignored, so playback runs forward normally. Ordinary playback,
    /// scrubbing and ±10s skips are untouched — they never seek to the exact resume value.
    private static let resumeLoopGuardScript = """
    (function () {
        var params = new URLSearchParams(window.location.search);
        var raw = params.get("startAt") || params.get("progress");
        var resumeTime = raw ? parseFloat(raw) : NaN;
        if (!(resumeTime > 0)) { return; }

        var proto = window.HTMLMediaElement && HTMLMediaElement.prototype;
        var descriptor = proto && Object.getOwnPropertyDescriptor(proto, "currentTime");
        if (!descriptor || !descriptor.get || !descriptor.set) { return; }

        function guard(video) {
            if (!video || video.__nightflixResumeGuarded) { return; }
            video.__nightflixResumeGuarded = true;

            var furthest = 0;        // high-water mark of real playback progress
            var everResumed = false; // has the initial resume seek been applied?

            video.addEventListener("timeupdate", function () {
                var t = descriptor.get.call(video);
                if (t > furthest) { furthest = t; }
            });

            Object.defineProperty(video, "currentTime", {
                configurable: true,
                get: function () { return descriptor.get.call(this); },
                set: function (value) {
                    if (value === resumeTime) {
                        var current = descriptor.get.call(this);
                        if (!everResumed) {
                            everResumed = true;
                            descriptor.set.call(this, Math.max(resumeTime, furthest));
                            return;
                        }
                        // Only re-seek after a real jump back toward the start
                        // (e.g. native full-screen reload), not the buggy repeats.
                        if (current < furthest - 5) {
                            descriptor.set.call(this, Math.max(resumeTime, furthest));
                        }
                        return;
                    }
                    descriptor.set.call(this, value);
                }
            });
        }

        function guardAll() {
            var videos = document.getElementsByTagName("video");
            for (var i = 0; i < videos.length; i++) { guard(videos[i]); }
        }

        guardAll();
        if (window.MutationObserver) {
            new MutationObserver(guardAll).observe(document.documentElement, {
                childList: true,
                subtree: true
            });
        } else {
            var interval = setInterval(guardAll, 200);
            setTimeout(function () { clearInterval(interval); }, 30000);
        }
    })();
    """

    /// Selects the best available subtitle track using normalized BCP-47 language
    /// tags and common provider label aliases. Chinese is preferred for this app,
    /// but other standard subtitle languages remain selectable and are never
    /// forcibly replaced when no preferred track is available.
    private static let simplifiedChineseSubtitleScript = #"""
    (function () {
        "use strict";
        if (window.__nightflixSubtitleSelectorInstalled) { return; }
        window.__nightflixSubtitleSelectorInstalled = true;

        var aliases = {
            en: ["en", "eng", "english", "英文"],
            ja: ["ja", "jpn", "japanese", "日本語", "日语"],
            ko: ["ko", "kor", "korean", "한국어", "韩语"],
            fr: ["fr", "fra", "fre", "french", "法语"],
            de: ["de", "deu", "ger", "german", "德语"],
            es: ["es", "spa", "spanish", "西班牙语"],
            pt: ["pt", "por", "portuguese", "葡萄牙语"],
            ru: ["ru", "rus", "russian", "俄语"],
            it: ["it", "ita", "italian", "意大利语"],
            ar: ["ar", "ara", "arabic", "阿拉伯语"]
        };

        function normalize(value) {
            return String(value || "").toLowerCase().trim()
                .replace(/_/g, "-").replace(/\s+/g, " ");
        }

        function hasCode(value, code) {
            return value === code || value.indexOf(code + "-") === 0 ||
                value.indexOf(" " + code + " ") !== -1 ||
                value.indexOf("(" + code + ")") !== -1;
        }

        function languageScore(track) {
            var lang = normalize(track.language || track.srclang || "");
            var label = normalize(track.label || "");
            var combined = lang + " " + label;

            if (/(^|[\s(])zh-(hans|cn|sg)(-[a-z0-9]+)?($|[\s)])/i.test(combined) ||
                /(^|[\s(])(zh-chs|chs)(-[a-z0-9]+)?($|[\s)])/i.test(combined) ||
                /简体中文|简体|chinese\s*\(simplified\)|simplified\s*chinese/.test(combined)) return 100;

            if (/(^|[\s(])zh-(hant|tw|hk|mo|cht)(-[a-z0-9]+)?($|[\s)])/i.test(combined) ||
                /繁體中文|繁体中文|繁體|繁体|chinese\s*\(traditional\)|traditional\s*chinese/.test(combined)) return 90;

            if (/^(zh|zho|chi|cmn)(-|$)/.test(lang) || /中文|chinese/.test(combined)) return 80;

            var priorities = ["en", "ja", "ko", "fr", "de", "es", "pt", "ru", "it", "ar"];
            for (var i = 0; i < priorities.length; i++) {
                var terms = aliases[priorities[i]];
                for (var j = 0; j < terms.length; j++) {
                    if (lang === terms[j] || lang.indexOf(terms[j] + "-") === 0 ||
                        label.indexOf(terms[j]) !== -1) return 60 - i;
                }
            }
            return 0;
        }

        function chooseTrack(video) {
            if (!video || !video.textTracks || !video.textTracks.length) return;
            // Respect a viewer's manual subtitle choice. The auto-selector runs again
            // only when a provider adds a genuinely new set of tracks.
            if (video.__nightflixManualSubtitleChoice) return;
            var tracks = video.textTracks, best = null, bestScore = 0;
            var signatureParts = [];
            for (var i = 0; i < tracks.length; i++) {
                var track = tracks[i], score = languageScore(track);
                var kind = normalize(track.kind);
                signatureParts.push(normalize(track.language || track.srclang) + "|" + normalize(track.label) + "|" + kind);
                if (kind === "metadata" || kind === "descriptions") score = 0;
                else if (kind === "subtitles" || kind === "captions") score += 2;
                if (score > bestScore) { bestScore = score; best = track; }
            }
            // No match: preserve the provider's current/default choice.
            if (!best) return;
            var signature = signatureParts.join(";");
            if (video.__nightflixAutoSubtitleSignature === signature) return;
            try {
                video.__nightflixApplyingSubtitleChoice = true;
                for (var j = 0; j < tracks.length; j++) {
                    if (tracks[j] === best) {
                        if (best.mode !== "showing") best.mode = "showing";
                    } else if (tracks[j].mode === "showing") {
                        tracks[j].mode = "disabled";
                    }
                }
                video.__nightflixAutoSubtitleSignature = signature;
            } catch (e) {
            } finally {
                video.__nightflixApplyingSubtitleChoice = false;
            }
        }

        function watchVideo(video) {
            if (!video || video.__nightflixSubtitleWatcher) return;
            video.__nightflixSubtitleWatcher = true;
            video.addEventListener("loadedmetadata", function () { chooseTrack(video); });
            video.addEventListener("canplay", function () { chooseTrack(video); });
            video.addEventListener("loadstart", function () {
                setTimeout(function () { chooseTrack(video); }, 250);
            });
            if (video.textTracks && video.textTracks.addEventListener) {
                video.textTracks.addEventListener("addtrack", function () {
                    setTimeout(function () { chooseTrack(video); }, 0);
                    setTimeout(function () { chooseTrack(video); }, 400);
                });
                video.textTracks.addEventListener("change", function () {
                    // A change not initiated by this script is a viewer/provider choice.
                    if (!video.__nightflixApplyingSubtitleChoice) {
                        video.__nightflixManualSubtitleChoice = true;
                    }
                });
            }
        }

        function scan() {
            var videos = document.getElementsByTagName("video");
            for (var i = 0; i < videos.length; i++) {
                watchVideo(videos[i]);
                chooseTrack(videos[i]);
            }
            var elements = document.querySelectorAll("video track");
            for (var j = 0; j < elements.length; j++) {
                var element = elements[j];
                if (element.__nightflixTrackWatcher) continue;
                element.__nightflixTrackWatcher = true;
                element.addEventListener("load", function () {
                    if (this.parentElement) chooseTrack(this.parentElement);
                });
                element.addEventListener("error", function () {
                    if (this.parentElement) chooseTrack(this.parentElement);
                });
            }
        }

        function delayedScan() {
            scan();
            setTimeout(scan, 150);
            setTimeout(scan, 600);
            setTimeout(scan, 1500);
            setTimeout(scan, 3000);
        }

        delayedScan();
        document.addEventListener("DOMContentLoaded", delayedScan, true);
        document.addEventListener("loadedmetadata", delayedScan, true);
        if (window.MutationObserver && document.documentElement) {
            new MutationObserver(delayedScan).observe(document.documentElement, {
                childList: true, subtree: true, attributes: true,
                attributeFilter: ["srclang", "label", "default"]
            });
        }
    })();
    """#

    /// Breaks the WKWebView → configuration → userContentController → handler retain
    /// cycle by holding the real handler weakly.
    final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
        weak var delegate: WKScriptMessageHandler?

        init(_ delegate: WKScriptMessageHandler) {
            self.delegate = delegate
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            delegate?.userContentController(userContentController, didReceive: message)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        @Binding private var isLoading: Bool
        @Binding private var errorMessage: String?
        var onMessage: ((PlayerBridgeMessage) -> Void)?
        private var requestedURL: URL?
        private var requestedReloadToken: Int?
        /// The provider's "brand" label (e.g. `vidfast` for vidfast.vc), so the page may
        /// hop between the provider's own mirror domains but not to unrelated sites.
        private var allowedBrandLabel: String?

        init(
            isLoading: Binding<Bool>,
            errorMessage: Binding<String?>,
            onMessage: ((PlayerBridgeMessage) -> Void)?
        ) {
            _isLoading = isLoading
            _errorMessage = errorMessage
            self.onMessage = onMessage
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard let bridgeMessage = PlayerBridgeMessage(payload: message.body) else { return }

            DispatchQueue.main.async { [weak self] in
                self?.onMessage?(bridgeMessage)
            }
        }

        func load(_ url: URL, reloadToken: Int, in webView: WKWebView) {
            guard requestedURL != url || requestedReloadToken != reloadToken else { return }

            requestedURL = url
            requestedReloadToken = reloadToken
            allowedBrandLabel = Self.brandLabel(of: url.host)
            updateState(isLoading: true, errorMessage: nil)
            var request = URLRequest(url: url)
            request.setValue("zh-CN,zh-Hans;q=0.9,zh;q=0.8,en;q=0.6", forHTTPHeaderField: "Accept-Language")
            webView.load(request)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            updateState(isLoading: true, errorMessage: nil)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            updateState(isLoading: false)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            // Never open new windows or tabs (pop-ups / pop-unders).
            guard let targetFrame = navigationAction.targetFrame else {
                decisionHandler(.cancel)
                return
            }

            // Keep the top-level page on the provider: block redirects of the whole
            // player to other sites. Embedded frames (stream servers) stay free.
            if targetFrame.isMainFrame,
               let host = navigationAction.request.url?.host,
               let allowedBrandLabel,
               Self.brandLabel(of: host) != allowedBrandLabel {
                decisionHandler(.cancel)
                return
            }

            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleLoadFailure(error, in: webView)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handleLoadFailure(error, in: webView)
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            return nil
        }

        private func handleLoadFailure(_ error: Error, in webView: WKWebView) {
            guard !error.isNonFatalWebKitNavigationFailure else {
                updateState(isLoading: webView.isLoading)
                return
            }

            // Avoid leaking the device's system-language error text into the Chinese UI.
            updateState(isLoading: false, errorMessage: "视频加载失败，请检查网络连接后重试。")
        }

        private func updateState(isLoading newIsLoading: Bool? = nil, errorMessage newErrorMessage: String? = nil) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }

                if let newIsLoading {
                    self.isLoading = newIsLoading
                }

                self.errorMessage = newErrorMessage
            }
        }

        /// The label just left of the top-level domain: `vidfast` for `vidfast.vc` or
        /// `www.vidfast.pro`, `videasy` for `player.videasy.net`.
        private static func brandLabel(of host: String?) -> String? {
            guard let host else { return nil }

            let labels = host.lowercased().split(separator: ".")
            guard labels.count >= 2 else { return labels.first.map(String.init) }

            return String(labels[labels.count - 2])
        }
    }
}

private extension Error {
    var isNonFatalWebKitNavigationFailure: Bool {
        let error = self as NSError

        if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled {
            return true
        }

        // 102 = "Frame load interrupted" (e.g. a navigation we cancelled above).
        return error.domain == "WebKitErrorDomain" && error.code == 102
    }
}
