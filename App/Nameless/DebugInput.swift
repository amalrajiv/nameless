#if DEBUG
import AppKit
import SwiftUI
import WebKit
import BrowserCore
import ContentShield

/// DEBUG only: wheel turns over the page, as AppKit delivers them, for tests that must not take the user's mouse.
/// `open -a Nameless --env NAMELESS_DEBUG_WHEEL="20x30 -20x10"`: 30 turns of 20 points down, then 10 up.
/// Every frame is measured meanwhile. The notice then says how often the text moved by itself (D-035).
@MainActor
enum DebugInput {
    static func wheel(_ turns: String, in model: BrowserModel) async {
        guard let webView = model.activeController?.webView, let window = webView.window else { return }
        let recorder = """
            (() => {
              const mark = document.elementFromPoint(innerWidth / 2, innerHeight * 0.6) ?? document.body;
              const log = [], start = performance.now();
              globalThis.namelessLog = log;
              (function frame() {
                log.push([Math.round(performance.now() - start), Math.round(scrollY * 10) / 10, innerHeight, Math.round(mark.getBoundingClientRect().top * 10) / 10, document.documentElement.scrollHeight]);
                if (log.length < 3000) requestAnimationFrame(frame);
              })();
              return 1;
            })()
            """
        _ = try? await webView.evaluateJavaScript(recorder, in: nil, contentWorld: .defaultClient)
        var folds = [String]()
        // `still` as the first word: the same turns with the bar held, to compare with.
        model.activeController?.keepsBar = turns.hasPrefix("still")
        let began = ContinuousClock.now
        var moves = [String]()
        var wasFolded = model.isBarFolded
        for turn in turns.split(separator: " ") where turn != "still" {
            let parts = turn.split(separator: "x").compactMap { Int32($0) }
            guard parts.count == 2 else { return }
            for index in 0..<parts[1] {
                guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -parts[0], wheel2: 0, wheel3: 0) else { return }
                event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                event.setIntegerValueField(.scrollWheelEventScrollPhase, value: index == 0 ? 1 : 2)
                let place = CGPoint(x: window.frame.width * 0.6, y: window.frame.height * 0.5)
                event.location = CGPoint(x: window.frame.minX + place.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - window.frame.minY - place.y)
                if let view = window.contentView?.hitTest(place), let event = NSEvent(cgEvent: event) { view.scrollWheel(with: event) }
                try? await Task.sleep(for: .milliseconds(16))
                if model.isBarFolded != wasFolded { wasFolded.toggle(); moves.append("\(turn)#\(index)@\((ContinuousClock.now - began) / .milliseconds(1))ms") }
            }
            folds.append(model.isBarFolded ? "folded" : "out")
            try? await Task.sleep(for: .milliseconds(700))
        }
        let log = (try? await webView.evaluateJavaScript("globalThis.namelessLog", in: nil, contentWorld: .defaultClient)) as? [[Double]] ?? []
        let height = log.map { $0[2] }.max() ?? 0
        var jumps = [String]()
        for (before, after) in zip(log, log.dropFirst()) {
            // Where the marked element is in the window: its place in the page's room plus what is above that room.
            let moved = (after[3] + height - after[2]) - (before[3] + height - before[2])
            let turned = -(after[1] - before[1]) + (before[2] - after[2])
            if abs(moved) > 45 || abs(moved - turned) > 3 { jumps.append("\(Int(after[0]))ms text \(Int(moved)) scroll \(Int(before[1]))>\(Int(after[1])) room \(Int(before[2]))>\(Int(after[2])) page \(Int(before[4]))>\(Int(after[4]))") }
        }
        let gaps = zip(log, log.dropFirst()).map { (Int($1[0]), Int($1[0] - $0[0]), $0[2] != $1[2]) }
        let slow = gaps.filter { $0.1 > 34 }
        model.activeController?.keepsBar = false
        model.addressFeedback = "bar moved \(moves.joined(separator: " ")); slow frames \(slow.count), \(slow.map(\.1).reduce(0, +)) ms: \(slow.prefix(14).map { "\($0.1)@\($0.0)\($0.2 ? "ROOM" : "")" }.joined(separator: " ")); \(folds.joined(separator: ",")) frames \(log.count) end \(Int(log.last?[1] ?? -1)) of \(Int(log.last?[4] ?? -1)), jumps \(jumps.count): " + jumps.prefix(12).joined(separator: "; ")
    }

    /// `--env NAMELESS_DEBUG_LOADS=10`: opens the first address that many times, each in a new tab with an
    /// empty store, and says how long each took to show something and to finish.
    static func load(_ url: URL, times: Int, in model: BrowserModel) async {
        var results = [String]()
        for _ in 0..<max(1, times) {
            let began = ContinuousClock.now
            if times > 0 {
                model.newTab()
                model.submitAddress(url.absoluteString)
            }
            var shown = -1.0, done = -1.0
            while ContinuousClock.now - began < .seconds(70) {
                try? await Task.sleep(for: .milliseconds(50))
                let time = (ContinuousClock.now - began) / .seconds(1)
                guard let controller = model.activeController, controller.committedURL != nil else { continue }
                if shown < 0, let painted = try? await controller.webView.evaluateJavaScript("performance.getEntriesByName('first-contentful-paint').length", in: nil, contentWorld: .defaultClient) as? Int, painted > 0 { shown = time }
                if !controller.isLoading { done = time; break }
            }
            results.append(String(format: "%.1f/%.1f", shown, done))
            if times > 0 { model.closeSelectedTab() }
        }
        model.addressFeedback = "loads (shown/finished s): " + results.joined(separator: " ")
    }

    /// `--env NAMELESS_DEBUG_SURVEY="https://a https://b"`: each site strict, then relaxed (D-037). Says how
    /// much text showed, whether the page said the browser is not supported, and what it was missing.
    static func survey(_ list: String, in model: BrowserModel) async {
        let look = """
            (() => {
              const text = document.body ? document.body.innerText : '';
              const refusal = /(not|isn.t|is no longer) supported|unsupported browser|(update|upgrade|switch) (your|to a) (modern |newer |supported )?browser|browser (is )?(not|isn.t) (supported|compatible)/i.exec(text);
              return [text.length, refusal ? refusal[0].slice(0, 40) : '', document.querySelectorAll('canvas').length, document.querySelectorAll('video').length].join('|');
            })()
            """
        var lines = [String]()
        for address in list.split(separator: " ") {
            guard let url = URL(string: String(address)) else { continue }
            model.newTab()
            model.submitAddress(url.absoluteString)
            var row = SiteExceptions.site(of: url) ?? "?"
            for relaxed in [false, true] {
                if relaxed { model.activeController?.setStrict(false) }
                let began = ContinuousClock.now
                try? await Task.sleep(for: .seconds(2))
                while model.activeController?.isLoading == true, ContinuousClock.now - began < .seconds(30) { try? await Task.sleep(for: .milliseconds(200)) }
                try? await Task.sleep(for: .seconds(5))
                let seen = (try? await model.activeController?.webView.evaluateJavaScript(look, in: nil, contentWorld: .defaultClient)) as? String
                row += (relaxed ? " RELAXED " : " strict ") + (model.activeController?.failure.map { "failed \($0)" } ?? seen ?? "?")
            }
            lines.append(row)
        }
        model.addressFeedback = "survey (text|refusal|canvases|videos): " + lines.joined(separator: " ;; ")
    }
}
#endif
