import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

extension Workspace {
    var previewNotes: [WebNote] {
        get { library.webNotes?[currentProject?.id ?? "scratch"] ?? [] }
        set {
            let key = currentProject?.id ?? "scratch"
            if library.webNotes == nil { library.webNotes = [:] }
            library.webNotes?[key] = newValue.isEmpty ? nil : newValue
        }
    }

    func saveWebNote(_ input: WebNote) {
        var note = input
        note.message = note.message.trimmed
        guard !note.message.isEmpty else { return }
        if let index = previewNotes.firstIndex(where: { $0.id == note.id }) {
            previewNotes[index] = note
        } else {
            previewNotes.append(note)
        }
    }

    func appendWebNotes() {
        guard !previewNotes.isEmpty else { return }
        fill(WebNote.prompt(previewNotes))
        previewNotes = []
    }
}

struct WebPreview: View {
    @EnvironmentObject private var ws: Workspace
    @StateObject private var browser = PreviewBrowser()
    @State private var address = ""
    @FocusState private var addressFocused: Bool
    @State private var capturing = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 3) {
                Image(systemName: "safari").foregroundStyle(Ink.muted)
                Text("网页预览").font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 4)
                IconAction("folder", "打开本地 HTML", size: 13, length: 26) { chooseHTML() }
                IconAction("safari", "用默认浏览器打开", size: 14, length: 26) {
                    if let page = browser.page { NSWorkspace.shared.open(page) }
                }.disabled(browser.page == nil)
                IconAction("camera", "将可见区域截图附到当前草稿", size: 13, length: 26) { capture() }
                    .disabled(!browser.ready || capturing)
                IconAction("xmark", "关闭网页预览", size: 12, length: 26) { ws.webOpen = false }
            }.frame(height: 50).padding(.horizontal, 13)
            DividerLine()
            HStack(spacing: 2) {
                IconAction("chevron.left", "后退", size: 12, length: 23) {
                    restoreAddress()
                    browser.view.goBack()
                }.disabled(!browser.canGoBack)
                IconAction("chevron.right", "前进", size: 12, length: 23) {
                    restoreAddress()
                    browser.view.goForward()
                }.disabled(!browser.canGoForward)
                IconAction(
                    browser.loading ? "xmark" : "arrow.clockwise", browser.loading ? "停止加载" : "重新载入",
                    size: 12, length: 23
                ) {
                    restoreAddress()
                    if browser.loading { browser.view.stopLoading() } else { browser.reload() }
                }.disabled(browser.page == nil && !browser.loading)
                HStack(spacing: 3) {
                    TextField("网址或 localhost:端口", text: $address)
                        .textFieldStyle(.plain).focused($addressFocused).onSubmit { submit() }
                        .onExitCommand { restoreAddress() }
                        .font(.system(size: 12.5)).help(address)
                    IconAction("arrow.right", "前往", size: 11, length: 22) { submit() }
                }.padding(.leading, 9).padding(.trailing, 3).frame(height: 28)
                    .background(Ink.input, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(addressFocused ? Ink.accent : Ink.rim))
            }.padding(.horizontal, 10).padding(.vertical, 7).background(Ink.flat)
            if let error = browser.issue {
                HStack {
                    Text(error).font(.system(size: 12)).foregroundStyle(Ink.amber).lineLimit(3).help(error)
                    Spacer(minLength: 5)
                    if let retry = browser.retryURL {
                        Button("重试") { navigate(retry) }.buttonStyle(SoftStyle()).fixedSize()
                            .help(PreviewAddress.label(retry, project: browser.project))
                    }
                    IconAction("xmark", "关闭提示", size: 10, length: 20) {
                        if !addressFocused, browser.retryURL != nil, let page = browser.page {
                            address = page.absoluteString
                        }
                        browser.report(nil)
                    }
                }.padding(9)
            }
            ZStack {
                PreviewSurface(browser: browser)
                if browser.page == nil && !browser.loading {
                    VStack(spacing: 12) {
                        Image(systemName: "rectangle.and.pencil.and.ellipsis")
                            .font(.system(size: 28)).foregroundStyle(Ink.muted)
                        Text("打开页面，点选要改的地方").font(.system(size: 14, weight: .medium))
                        Text("在上方输入网址，或选择项目里的 HTML 文件。")
                            .font(.system(size: 12)).foregroundStyle(Ink.muted)
                            .multilineTextAlignment(.center)
                        Button("打开 HTML 文件…") { chooseHTML() }.buttonStyle(SoftStyle())
                    }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity).background(Ink.canvas)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .top) {
                    if browser.loading { ProgressView().progressViewStyle(.linear) }
                }
            DividerLine()
            if let note = browser.editing {
                WebNoteEditor(
                    input: note, existing: ws.previewNotes.contains { $0.id == note.id },
                    save: {
                        ws.saveWebNote($0)
                        browser.clear()
                    },
                    remove: {
                        ws.previewNotes.removeAll { $0.id == note.id }
                        browser.clear()
                    },
                    cancel: { browser.clear() }
                )
                .id(note.id)
            } else {
                footer
            }
        }.background(Ink.canvas)
            .onAppear {
                browser.project = ws.currentProject?.url
                if let url = ws.previewURL, url != browser.page {
                    navigate(url)
                } else if browser.page == nil {
                    addressFocused = true
                }
            }
            .onChange(of: ws.previewURL) { _, url in
                if let url, url != browser.page, url != browser.requested { navigate(url) }
            }
            .onChange(of: browser.page) { _, page in
                if let page {
                    ws.previewURL = page
                    if !addressFocused { address = (browser.retryURL ?? page).absoluteString }
                }
            }
            .onChange(of: browser.retryURL) { _, url in
                if let url, !addressFocused { address = url.absoluteString }
            }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Button {
                browser.pick(!browser.picking)
            } label: {
                Label(browser.picking ? "取消点选" : "点选批注", systemImage: "cursorarrow.rays")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(browser.picking ? Ink.accent : Ink.text)
                    .padding(.horizontal, 5).frame(height: 28)
            }.buttonStyle(HoverStyle(chosen: browser.picking)).disabled(!browser.ready)
                .help("选择页面上的一个元素，按 Esc 退出点选")
            Spacer(minLength: 0)
            if ws.previewNotes.isEmpty {
                Text(browser.picking ? "点击页面元素" : "批注保存在当前项目")
                    .font(.system(size: 11.5)).foregroundStyle(Ink.muted)
            } else {
                Menu {
                    ForEach(ws.previewNotes) { note in
                        Button {
                            browser.clear()
                            browser.editing = note
                        } label: {
                            Text(note.title.shortened)
                            Text(note.message.shortened)
                        }
                    }
                } label: {
                    Text("\(ws.previewNotes.count) 条批注")
                }
                .compactMenu().help("编辑或删除批注")
                Button("追加到草稿") {
                    browser.clear()
                    ws.appendWebNotes()
                }.buttonStyle(SoftStyle())
            }
        }.padding(.horizontal, 11).frame(height: 46)
    }

    private func navigate(_ url: URL) {
        addressFocused = false
        address = url.absoluteString
        browser.load(url)
    }

    private func restoreAddress() {
        addressFocused = false
        address = browser.page?.absoluteString ?? ""
        browser.report(nil)
    }

    private func submit() {
        guard let url = PreviewAddress.resolve(address, project: ws.currentProject?.url) else {
            browser.report("请输入完整网址、本机地址或 HTML 文件路径。")
            addressFocused = true
            return
        }
        navigate(url)
    }

    private func chooseHTML() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.html]
        panel.directoryURL = ws.currentProject?.url
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { navigate(url) }
    }

    private func capture() {
        let sid = ws.library.selected
        capturing = true
        Task {
            defer { capturing = false }
            do {
                let data = try await browser.snapshot()
                guard sid == ws.library.selected else {
                    ws.tell("对话已切换，请在目标对话中重新截图。")
                    return
                }
                ws.pasteImages([data])
            } catch { browser.report("截图失败，请等页面加载完成后重试。") }
        }
    }
}

private struct WebNoteEditor: View {
    @State var input: WebNote
    let existing: Bool
    let save: (WebNote) -> Void
    let remove, cancel: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "scope").foregroundStyle(Ink.accent)
                Text(input.title).fontWeight(.medium).lineLimit(1).help(input.page)
                Spacer(minLength: 2)
                if existing {
                    IconAction("trash", "删除批注", size: 12, length: 20, action: remove)
                }
                IconAction("xmark", "取消编辑", size: 11, length: 20, action: cancel)
            }
            Text(input.selector).lineLimit(1).truncationMode(.middle).help(input.selector)
                .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Ink.muted).textSelection(.enabled)
            TextField("希望这里怎么改？", text: $input.message, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(2...4).focused($focused)
            HStack {
                Toggle("附上当前样式", isOn: $input.includeStyle).toggleStyle(.checkbox)
                    .font(.system(size: 12)).help(input.style)
                Spacer()
                Button("保存批注") { save(input) }.buttonStyle(SolidStyle())
                    .disabled(input.message.trimmed.isEmpty).opacity(input.message.trimmed.isEmpty ? 0.5 : 1)
            }
        }.padding(12).onAppear { focused = true }
    }
}

private struct PreviewSurface: NSViewRepresentable {
    let browser: PreviewBrowser
    func makeNSView(context: Context) -> WKWebView { browser.view }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

/// WKUserContentController retains its handlers. Keep the page from owning its own browser.
@MainActor private final class PickerHandler: NSObject, WKScriptMessageHandler {
    weak var browser: PreviewBrowser?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let browser, message.webView === browser.view, message.frameInfo.isMainFrame,
            let body = message.body as? [String: String], browser.picking
        else { return }
        if body["cancel"] != nil {
            browser.clear()
            return
        }
        guard let url = browser.view.url, let selector = body["selector"], !selector.isEmpty else { return }
        browser.picking = false
        browser.editing = WebNote(
            page: PreviewAddress.label(url, project: browser.project),
            selector: selector, text: body["text"] ?? "", style: body["style"] ?? "")
    }
}

@MainActor final class PreviewBrowser: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let view: WKWebView
    private let world = WKContentWorld.world(name: "LinyPreviewPicker")
    @Published var page: URL?
    @Published private(set) var issue: String?
    @Published private(set) var retryURL: URL?
    @Published var loading = false
    @Published var ready = false
    @Published var picking = false
    @Published var editing: WebNote?
    @Published var canGoBack = false
    @Published var canGoForward = false
    var project: URL?
    var requested: URL?
    private var activeNavigation: WKNavigation?
    private let superseded = NSHashTable<WKNavigation>.weakObjects()
    private var observations: [NSKeyValueObservation] = []

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let handler = PickerHandler()
        config.userContentController.add(handler, contentWorld: world, name: "picked")
        config.userContentController.addUserScript(
            WKUserScript(
                source: Self.script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: world))
        view = WKWebView(frame: .zero, configuration: config)
        super.init()
        view.navigationDelegate = self
        view.uiDelegate = self
        handler.browser = self
        view.allowsBackForwardNavigationGestures = true
        observations = [
            view.observe(\.url) { [weak self] _, _ in DispatchQueue.main.async { self?.syncPage() } },
            view.observe(\.canGoBack) { [weak self] _, _ in DispatchQueue.main.async { self?.syncPage() } },
            view.observe(\.canGoForward) { [weak self] _, _ in DispatchQueue.main.async { self?.syncPage() } },
        ]
    }

    private func syncPage() {
        if canGoBack != view.canGoBack { canGoBack = view.canGoBack }
        if canGoForward != view.canGoForward { canGoForward = view.canGoForward }
        if page != view.url { page = view.url }
    }

    func report(_ message: String?, retry: URL? = nil) {
        issue = message
        retryURL = retry
    }

    func load(_ url: URL) {
        let navigation: WKNavigation?
        if url.isFileURL {
            guard FileManager.default.fileExists(atPath: url.path) else {
                report("找不到这个 HTML 文件。", retry: url)
                return
            }
            let folder = url.deletingLastPathComponent()
            let root = project.flatMap { url.path.hasPrefix($0.path + "/") ? $0 : nil } ?? folder
            navigation = view.loadFileURL(url, allowingReadAccessTo: root)
        } else {
            navigation = view.load(URLRequest(url: url))
        }
        guard let navigation else {
            report("未能开始加载页面。", retry: url)
            return
        }
        // Two address submissions can both precede WebKit's first didStart callback.
        if let previous = activeNavigation, previous !== navigation { superseded.add(previous) }
        activeNavigation = navigation
        report(nil)
        requested = url
    }

    func reload() {
        if let page, page.isFileURL { load(page) } else { view.reload() }
    }

    func pick(_ value: Bool) {
        if value { view.window?.makeFirstResponder(view) }
        picking = value
        view.evaluateJavaScript("globalThis.linyPick(\(value))", in: nil, in: world) { [weak self] result in
            if case .failure = result, value, let self, self.picking {
                self.report("此页面无法点选，请重新载入。")
                self.picking = false
            }
        }
    }

    func clear() {
        editing = nil
        pick(false)
    }

    func snapshot() async throws -> Data {
        let image = try await view.takeSnapshot(configuration: nil)
        guard let data = image.tiffRepresentation,
            let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
        else { throw CocoaError(.fileReadUnknown) }
        return png
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if let navigation, superseded.contains(navigation) { return }
        if navigation !== activeNavigation { requested = nil }
        activeNavigation = navigation
        picking = false
        report(nil)
        ready = false
        loading = true
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === activeNavigation else { return }
        activeNavigation = nil
        loading = false
        ready = true
        requested = nil
        syncPage()
        pick(false)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(navigation, error)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error)
    {
        failed(navigation, error)
    }

    private func failed(_ navigation: WKNavigation?, _ error: Error) {
        // A cancelled request can report failure after the next load has started.
        guard navigation === activeNavigation else { return }
        activeNavigation = nil
        let attempted = requested
        requested = nil
        loading = false
        ready = view.url != nil
        // A failed navigation leaves the old document alive, including its
        // click handler and any active outline in the isolated script world.
        pick(false)
        if (error as NSError).code != NSURLErrorCancelled {
            // Only explicit address and file loads can be replayed as a fresh GET.
            report(error.localizedDescription, retry: attempted)
        }
        syncPage()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let attempted = requested
        activeNavigation = nil
        requested = nil
        picking = false
        ready = false
        loading = false
        report("网页进程已退出，请重新载入页面。", retry: attempted)
    }

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for action: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if action.targetFrame == nil { webView.load(action.request) }
        return nil
    }

    private static let script = #"""
        (() => {
          let active = false, marked = null, box = null;
          const post = data => window.webkit.messageHandlers.picked.postMessage(data);
          const hide = () => { box?.remove(); box = null; marked = null; };
          const draw = () => {
            if (!marked?.isConnected) { hide(); return; }
            const rect = marked.getBoundingClientRect();
            if (!box) {
              box = document.createElement("div");
              box.setAttribute("aria-hidden", "true");
              box.style.cssText = "all:initial!important;display:block!important;position:fixed!important;pointer-events:none!important;z-index:2147483647!important;outline:2px solid #e56131!important;background:rgba(238,96,42,0.13)!important;";
              document.documentElement.append(box);
            }
            for (const key of ["left","top","width","height"]) box.style.setProperty(key, rect[key]+"px", "important");
          };
          const locate = node => {
            const path = [];
            for (let el = node; el; el = el.parentElement) {
              const root = el.getRootNode(), tag = CSS.escape(el.localName);
              if (el.id && root.querySelectorAll("#" + CSS.escape(el.id)).length === 1) {
                path.unshift("#" + CSS.escape(el.id)); break;
              }
              const siblings = [...(el.parentNode?.children || [])].filter(c => c.localName === el.localName);
              path.unshift(siblings.length > 1 ? tag + ":nth-of-type(" + (siblings.indexOf(el)+1) + ")" : tag);
            }
            return path.join(" > ");
          };
          globalThis.linyPick = enabled => { active = enabled; hide(); };
          const target = e => e.composedPath().find(node => node instanceof Element);
          window.addEventListener("pointermove", e => {
            if (active) { marked = target(e); draw(); }
          }, true);
          window.addEventListener("scroll", () => { if (marked) draw(); }, true);
          window.addEventListener("resize", () => { if (marked) draw(); });
          window.addEventListener("keydown", e => {
            if (!active || e.key !== "Escape") return;
            e.preventDefault(); e.stopImmediatePropagation(); active = false; hide(); post({cancel:"1"});
          }, true);
          for (const name of ["pointerdown","pointerup","mousedown","mouseup","click"]) {
            window.addEventListener(name, e => {
              if (!active || e.button !== 0) return;
              const el = target(e);
              if (!el) return;
              e.preventDefault(); e.stopImmediatePropagation();
              if (name !== "click") return;
              active = false; marked = el; draw();
              const s = getComputedStyle(el), rect = el.getBoundingClientRect();
              const selector = [];
              for (let cur = el; cur; cur = cur.getRootNode().host) selector.unshift(locate(cur));
              const text = el.getAttribute("aria-label") || el.getAttribute("alt") ||
                  el.getAttribute("placeholder") || (el.matches("input,textarea") ? "" : el.innerText || el.textContent || "");
              const style = [Math.round(rect.width)+"×"+Math.round(rect.height)+" px", s.display,
                s.fontSize+" "+s.fontWeight, "color "+s.color, "background "+s.backgroundColor,
                "padding "+s.padding, "radius "+s.borderRadius].join(" · ");
              post({selector:selector.join(" >>> "), text:text.trim().replace(/\s+/g," ").slice(0,180), style});
            }, true);
          }
        })();
        """#
}
