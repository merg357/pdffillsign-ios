import Foundation
import UIKit
import WebKit
import Capacitor
import PDFKit
import StoreKit

/// PdfFillSignBridgePlugin — iOS counterpart of the Android shell's native
/// surface for PDF Fill & Sign (MainActivity.java): `PdfBridge` (page
/// previews + save), `BillingBridge` (Play Billing 8.3.0, product
/// pro_unlock) + `AndroidBridge` (setSubScreen back-nav signal, blob-export
/// fallback) + `ReviewBridge` (Play In-App Review). A document-start user
/// script defines all four objects with the exact JS-facing
/// names/signatures the shipped web core calls.
///
/// PdfBridge contract note: the Android bridge is SYNCHRONOUS
/// (@JavascriptInterface methods return values to the page), and the core
/// calls `PdfBridge.openDocument(b64)` -> JSON string and
/// `PdfBridge.renderPage(index, w)` -> PNG data URL synchronously.
/// WKWebView has no synchronous native bridge, so the shim keeps the exact
/// synchronous signatures over an async PDFKit pipeline: openDocument
/// returns the cached meta for the same document bytes when available and
/// an optimistic ok-meta otherwise (the core reads only `meta.ok` from it —
/// page geometry comes from the core's own pdf-lib parse, which has
/// already succeeded before the call); renderPage returns the cached
/// data URL when the page was already rendered and "" otherwise, and the
/// native render pushes the finished image into the preview slot through
/// `window.__pdfRenderDone` the moment PDFKit finishes it (typically well
/// under a second; the core re-calls refreshPreview on every edit, so
/// repeat renders hit the cache). savePdf is fire-and-forget on both
/// platforms: the file goes to the iOS share sheet (Save to Files / print /
/// send — the UIDocumentPicker-era equivalent of Android's
/// ACTION_CREATE_DOCUMENT) and the outcome returns through
/// `window.__onPdfSaved(bool)`, exactly like Android. Document OPEN needs
/// no bridge on either platform: the core's `<input type="file"
/// accept="application/pdf">` runs through the system document picker
/// (WebChromeClient.onShowFileChooser on Android; WKWebView's file chooser,
/// backed by UIDocumentPickerViewController, on iOS) and the page reads
/// the chosen file with File.arrayBuffer().
///
/// Billing: StoreKit 2 (product pdffillsign_pro_unlock, $0.99
/// non-consumable) backs BillingBridge {getState, refresh, buy, restore};
/// state is pushed through `window.__onBilling` as a JSON string in the
/// Android shape. ReviewBridge.requestReview maps to
/// SKStoreReviewController and reports through `window.__onReviewResult`.
/// Blob-anchor downloads (the core's export fallback path) are intercepted
/// exactly like the Android shell's BLOB_SHIM and routed to the share sheet
/// via saveBlob. Safe-area insets are pushed through `window.__setInsets`,
/// mirroring the Android shell's transport. The core's promo-code entry is
/// cut from the iOS copy (Jim's 2026-12-02 ruling: promo-code entry never
/// ships on iOS), so the promo grant path has no writer on this platform.
@objc(PdfFillSignBridgePlugin)
public class PdfFillSignBridgePlugin: CAPPlugin, CAPBridgedPlugin {

    public let identifier = "PdfFillSignBridgePlugin"
    public let jsName = "PdfFillSignBridge"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "billingBuy", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "billingRestore", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "billingRefresh", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "saveTextFile", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "saveBlob", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "openExternal", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "pdfOpen", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "pdfRender", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "pdfSave", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "pdfClose", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "requestReview", returnType: CAPPluginReturnPromise)
    ]

    private static let shimJS = #"""
(function(){
  if (window.BillingBridge) return;
  function plugin(){ return window.Capacitor && window.Capacitor.Plugins && window.Capacitor.Plugins.PdfFillSignBridge; }
  function callNative(name, opts){ var p = plugin(); if (p && p[name]) { try { var r = p[name](opts || {}); if (r && r.catch) r.catch(function(){}); } catch(e){} } }
  window.__pdfBillingState = '';
  window.BillingBridge = {
    getState: function(){ callNative('billingRefresh', {}); return window.__pdfBillingState || ''; },
    refresh: function(){ callNative('billingRefresh', {}); },
    buy: function(){ callNative('billingBuy', {}); },
    restore: function(){ callNative('billingRestore', {}); }
  };
  window.AndroidBridge = {
    saveTextFile: function(name, content){ callNative('saveTextFile', {name: name || 'export.txt', content: content || ''}); },
    saveBlob: function(b64, name){ callNative('saveBlob', {base64: b64 || '', name: name || 'export.txt'}); },
    setSubScreen: function(sub){ window.__pdfSubScreen = sub; },
    openExternal: function(url){
      var u = (url || '').trim();
      var low = u.toLowerCase();
      if (low.indexOf('http://') !== 0 && low.indexOf('https://') !== 0) return 'badurl';
      callNative('openExternal', {url: u});
      return 'ok';
    }
  };
  // PdfBridge — synchronous facade over the async PDFKit pipeline (see the
  // Swift side for the contract note). Keys are content-derived so repeat
  // opens/renders of identical bytes hit the cache.
  window.__pdfDocKey = '';
  window.__pdfPage = 0;
  window.__pdfMetaCache = {};
  window.__pdfOpenState = {};
  window.__pdfPageCache = {};
  function docKey(b64){ return (b64 || '').length + ':' + (b64 || '').slice(0, 96) + ':' + (b64 || '').slice(-96); }
  window.PdfBridge = {
    openDocument: function(b64){
      var key = docKey(b64);
      window.__pdfDocKey = key;
      if (window.__pdfMetaCache[key]) return window.__pdfMetaCache[key];
      if (window.__pdfOpenState[key] === 'fail') return '{"ok":false,"error":"render"}';
      window.__pdfOpenState[key] = 'pending';
      callNative('pdfOpen', {base64: b64 || '', docKey: key});
      return '{"ok":true,"pageCount":0,"pages":[]}';
    },
    renderPage: function(index, targetWidthPx){
      window.__pdfPage = index;
      var ck = window.__pdfDocKey + '|' + index + '|' + targetWidthPx;
      if (window.__pdfPageCache[ck]) return window.__pdfPageCache[ck];
      callNative('pdfRender', {index: index, width: targetWidthPx || 800, docKey: window.__pdfDocKey});
      return '';
    },
    savePdf: function(b64, name){ callNative('pdfSave', {base64: b64 || '', name: name || 'filled.pdf'}); },
    closeDocument: function(){
      window.__pdfDocKey = '';
      window.__pdfMetaCache = {};
      window.__pdfOpenState = {};
      window.__pdfPageCache = {};
      callNative('pdfClose', {});
    }
  };
  window.__pdfOpenDone = function(key, metaJson){
    if (metaJson) { window.__pdfMetaCache[key] = metaJson; window.__pdfOpenState[key] = 'ok'; }
    else { window.__pdfOpenState[key] = 'fail'; }
  };
  window.__pdfRenderDone = function(docKey, index, width, dataUrl){
    var ck = docKey + '|' + index + '|' + width;
    window.__pdfPageCache[ck] = dataUrl;
    if (window.__pdfDocKey === docKey && window.__pdfPage === index) {
      var img = document.getElementById('pageimg'), ph = document.getElementById('stageph');
      if (img && dataUrl) { img.src = dataUrl; img.style.display = 'block'; if (ph) ph.style.display = 'none'; }
    }
  };
  window.ReviewBridge = {
    requestReview: function(){ callNative('requestReview', {}); }
  };
  // Blob-download shim — mirrors the Android shell's BLOB_SHIM exactly:
  // intercept <a download> clicks on blob: URLs and hand the bytes to native.
  function blobToB64(blob, cb){ var r = new FileReader(); r.onload = function(){ cb((r.result || '').split(',')[1] || ''); }; r.readAsDataURL(blob); }
  document.addEventListener('click', function(e){
    var a = e.target && e.target.closest ? e.target.closest('a[download]') : null;
    if (!a) return;
    var href = a.getAttribute('href') || '';
    if (href.indexOf('blob:') === 0) {
      e.preventDefault();
      fetch(href).then(function(r){ return r.blob(); }).then(function(b){
        blobToB64(b, function(b64){ try { window.AndroidBridge.saveBlob(b64, a.getAttribute('download') || 'export.txt'); } catch(x){} });
      }).catch(function(){});
    }
  }, true);
  // Safe-area insets -> the page's __setInsets transport (Android parity).
  function probeInsets(){ try {
    var d = document.createElement('div');
    d.style.cssText = 'position:fixed;top:0;left:0;width:0;visibility:hidden;padding-top:env(safe-area-inset-top,0px);padding-bottom:env(safe-area-inset-bottom,0px)';
    (document.documentElement || document.body).appendChild(d);
    var cs = getComputedStyle(d);
    var t = parseFloat(cs.paddingTop) || 0, b = parseFloat(cs.paddingBottom) || 0;
    d.remove();
    if (window.__setInsets) window.__setInsets(Math.round(t), Math.round(b));
  } catch(e){} }
  document.addEventListener('DOMContentLoaded', function(){ probeInsets(); setTimeout(probeInsets, 600); });
  window.addEventListener('resize', probeInsets);
})();
"""#

    private let store = StoreKitManager()
    private let pdfQueue = DispatchQueue(label: "pdffillsign.pdfkit")
    private var pdfDocument: PDFDocument?
    private var pdfDocKey = ""

    override public func load() {
        if let webView = bridge?.webView {
            webView.configuration.userContentController.addUserScript(
                WKUserScript(source: PdfFillSignBridgePlugin.shimJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        store.onState = { [weak self] json in self?.pushBilling(json) }
        store.onToast = { [weak self] msg in self?.toast(msg) }
        store.refresh()
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        for delay in [2.0, 5.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.pushBilling(self.store.stateJSON())
            }
        }
    }

    @objc private func appDidBecomeActive() {
        store.refresh()
        eval("window.__onNativeResume&&window.__onNativeResume()")
    }

    private func eval(_ js: String) {
        DispatchQueue.main.async { [weak self] in
            self?.bridge?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    private func jsStringLiteral(_ s: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [s]),
              let arr = String(data: data, encoding: .utf8),
              arr.count >= 2 else { return "\"\"" }
        return String(arr.dropFirst().dropLast())
    }

    private func pushBilling(_ json: String) {
        eval("window.__pdfBillingState=\(jsStringLiteral(json));window.__onBilling&&window.__onBilling(\(jsStringLiteral(json)))")
    }

    private func toast(_ msg: String) {
        eval("window.toast&&window.toast(\(jsStringLiteral(msg)))")
    }

    @objc func billingBuy(_ call: CAPPluginCall) { store.buy(); call.resolve() }
    @objc func billingRestore(_ call: CAPPluginCall) { store.restore(); call.resolve() }
    @objc func billingRefresh(_ call: CAPPluginCall) { store.refresh(); call.resolve() }

    private func presentShare(items: [Any], completion: ((Bool) -> Void)? = nil, _ call: CAPPluginCall? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let vc = self?.bridge?.viewController else { completion?(false); call?.resolve(); return }
            let activity = UIActivityViewController(activityItems: items, applicationActivities: nil)
            activity.completionWithItemsHandler = { _, completed, _, _ in completion?(completed) }
            if let pop = activity.popoverPresentationController {
                pop.sourceView = vc.view
                pop.sourceRect = CGRect(x: vc.view.bounds.midX, y: vc.view.bounds.midY, width: 0, height: 0)
            }
            vc.present(activity, animated: true, completion: nil)
            call?.resolve()
        }
    }

    @objc func saveTextFile(_ call: CAPPluginCall) {
        let name = call.getString("name") ?? "export.txt"
        let content = call.getString("content") ?? ""
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            presentShare(items: [url], completion: nil, call)
        } catch {
            presentShare(items: [content], completion: nil, call)
        }
    }

    @objc func saveBlob(_ call: CAPPluginCall) {
        let name = call.getString("name") ?? "export.txt"
        let base64 = call.getString("base64") ?? ""
        guard let data = Data(base64Encoded: base64) else {
            presentShare(items: [base64], completion: nil, call)
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            presentShare(items: [url], completion: nil, call)
        } catch {
            call.resolve()
        }
    }

    @objc func openExternal(_ call: CAPPluginCall) {
        let raw = (call.getString("url") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let low = raw.lowercased()
        guard (low.hasPrefix("http://") || low.hasPrefix("https://")), let url = URL(string: raw) else {
            call.resolve()
            return
        }
        DispatchQueue.main.async {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
        call.resolve()
    }

    // MARK: - PdfBridge (PDFKit)

    @objc func pdfOpen(_ call: CAPPluginCall) {
        let base64 = call.getString("base64") ?? ""
        let key = call.getString("docKey") ?? ""
        pdfQueue.async { [weak self] in
            guard let self else { return }
            guard let data = Data(base64Encoded: base64), let doc = PDFDocument(data: data) else {
                self.eval("window.__pdfOpenDone&&window.__pdfOpenDone(\(self.jsStringLiteral(key)),null)")
                return
            }
            self.pdfDocument = doc
            self.pdfDocKey = key
            var pages: [[String: Any]] = []
            for i in 0..<doc.pageCount {
                if let page = doc.page(at: i) {
                    let b = page.bounds(for: .mediaBox)
                    pages.append(["w": Int(b.width.rounded()), "h": Int(b.height.rounded())])
                }
            }
            let meta: [String: Any] = ["ok": true, "pageCount": doc.pageCount, "pages": pages]
            let metaStr = (try? JSONSerialization.data(withJSONObject: meta))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":true,\"pageCount\":0,\"pages\":[]}"
            self.eval("window.__pdfOpenDone&&window.__pdfOpenDone(\(self.jsStringLiteral(key)),\(self.jsStringLiteral(metaStr)))")
        }
        call.resolve()
    }

    @objc func pdfRender(_ call: CAPPluginCall) {
        let index = call.getInt("index") ?? 0
        let targetW = call.getInt("width") ?? 800
        let key = call.getString("docKey") ?? ""
        pdfQueue.async { [weak self] in
            guard let self else { return }
            guard let doc = self.pdfDocument, self.pdfDocKey == key,
                  index >= 0, index < doc.pageCount, let page = doc.page(at: index) else { return }
            let box = page.bounds(for: .mediaBox)
            guard box.width > 0, box.height > 0 else { return }
            var bw = max(72, min(targetW, 2048))
            var bh = max(72, Int((Double(bw) * Double(box.height) / Double(box.width)).rounded()))
            let area = Double(bw) * Double(bh)
            if area > 6_000_000 {
                let k = (6_000_000 / area).squareRoot()
                bw = max(72, Int(Double(bw) * k))
                bh = max(72, Int(Double(bh) * k))
            }
            let size = CGSize(width: bw, height: bh)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
                UIColor.white.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                let cg = ctx.cgContext
                cg.saveGState()
                cg.translateBy(x: 0, y: size.height)
                let scale = size.width / box.width
                cg.scaleBy(x: scale, y: -scale)
                cg.translateBy(x: -box.origin.x, y: -box.origin.y)
                page.draw(with: .mediaBox, to: cg)
                cg.restoreGState()
            }
            guard let png = image.pngData() else { return }
            let dataUrl = "data:image/png;base64," + png.base64EncodedString()
            self.eval("window.__pdfRenderDone&&window.__pdfRenderDone(\(self.jsStringLiteral(key)),\(index),\(targetW),\(self.jsStringLiteral(dataUrl)))")
        }
        call.resolve()
    }

    @objc func pdfSave(_ call: CAPPluginCall) {
        let base64 = call.getString("base64") ?? ""
        let rawName = (call.getString("name") ?? "filled.pdf")
        let safe = rawName.components(separatedBy: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._ -").inverted).joined(separator: "_")
        let name = safe.isEmpty ? "filled.pdf" : safe
        guard let data = Data(base64Encoded: base64) else {
            eval("window.__onPdfSaved&&window.__onPdfSaved(false)")
            call.resolve()
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            eval("window.__onPdfSaved&&window.__onPdfSaved(false)")
            call.resolve()
            return
        }
        presentShare(items: [url], completion: { [weak self] completed in
            self?.eval("window.__onPdfSaved&&window.__onPdfSaved(\(completed))")
        }, call)
    }

    @objc func pdfClose(_ call: CAPPluginCall) {
        pdfQueue.async { [weak self] in
            self?.pdfDocument = nil
            self?.pdfDocKey = ""
        }
        call.resolve()
    }

    // MARK: - ReviewBridge (SKStoreReviewController)

    @objc func requestReview(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            var shown = false
            if let scene = UIApplication.shared.connectedScenes
                .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene {
                SKStoreReviewController.requestReview(in: scene)
                shown = true
            }
            self?.eval("window.__onReviewResult&&window.__onReviewResult(\(shown))")
        }
        call.resolve()
    }
}
