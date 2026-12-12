import Foundation
import UniformTypeIdentifiers
import WebKit

/// Serves the harness's bundled test pages at `nameless-harness://test/<file>`. Read-only,
/// restricted to the `HarnessPages` folder in the app bundle. DEBUG harness only.
final class HarnessSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "nameless-harness"

    private let root: URL? = Bundle.main.resourceURL?.appendingPathComponent("HarnessPages", isDirectory: true)

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              let root,
              let file = resolve(url, in: root),
              let data = try? Data(contentsOf: file) else {
            urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
            return
        }
        let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let response = URLResponse(url: url, mimeType: mime, expectedContentLength: data.count,
                                   textEncodingName: mime.hasPrefix("text/") ? "utf-8" : nil)
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}

    /// Maps `/a/b.html` under `root`; refuses anything that escapes it.
    private func resolve(_ url: URL, in root: URL) -> URL? {
        var path = url.path(percentEncoded: false)
        if path.isEmpty || path == "/" { path = "/index.html" }
        let candidate = root.appendingPathComponent(String(path.dropFirst())).standardizedFileURL
        guard candidate.path.hasPrefix(root.standardizedFileURL.path + "/") else { return nil }
        return candidate
    }
}
