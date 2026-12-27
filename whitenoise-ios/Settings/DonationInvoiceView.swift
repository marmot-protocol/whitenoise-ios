import Network
import SwiftUI
import WebKit

struct DonationInvoiceView: View {
    @Environment(\.dismiss) private var dismiss
    let payment: DonationPayment
    let loadReceipt: (String) async throws -> DonationReceiptResponse
    let loadDocument: (String) async throws -> DonationReceiptResponse
    @State private var model: DonationInvoiceModel
    @State private var requestID = UUID()
    @State private var webLoading = true
    @State private var webFailed = false
    /// The route the invoice page and its sharing follow.
    private let route: HostNetworkRoute.Decision

    init(payment: DonationPayment, loadReceipt: @escaping (String) async throws -> DonationReceiptResponse,
         loadDocument: @escaping (String) async throws -> DonationReceiptResponse,
         route: HostNetworkRoute.Decision = HostNetworkRoute.current(for: .donations)) {
        self.payment = payment
        self.route = route
        self.loadReceipt = loadReceipt
        self.loadDocument = loadDocument
        _model = State(initialValue: DonationInvoiceModel(payment: payment))
    }

    private var invoiceURL: URL? {
        model.state.url
    }

    var body: some View {
        NavigationStack {
            invoiceContent
                .localizedNavigationTitle("Invoice")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        WNIconButton(title: "Close", systemImage: "xmark", chrome: .container) { dismiss() }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        if let invoiceURL { invoiceShareLink(invoiceURL) }
                    }
                }
        }
        .task(id: requestID) {
            await model.load(using: loadReceipt, fetchDocument: loadDocument)
        }
    }

    @ViewBuilder
    private func invoiceShareLink(_ url: URL) -> some View {
        // A shared URL makes the share sheet load the page's preview itself,
        // outside the proxy; under one, share the address as text.
        if route == .direct {
            ShareLink(item: url) {
                Label("Share", systemImage: "square.and.arrow.up").labelStyle(.iconOnly)
            }
            .wnIconButtonChrome(chrome: .container)
        } else {
            ShareLink(item: url.absoluteString) {
                Label("Share", systemImage: "square.and.arrow.up").labelStyle(.iconOnly)
            }
            .wnIconButtonChrome(chrome: .container)
        }
    }

    @ViewBuilder
    private var invoiceContent: some View {
        remoteInvoiceContent
    }

    @ViewBuilder
    private var remoteInvoiceContent: some View {
        if case .refuse(let refusal) = route {
            ContentUnavailableView {
                Label("Invoice unavailable", systemImage: "doc.text")
            } description: {
                Text(verbatim: UserFacingError.message(for: refusal))
            }
        } else if let invoiceURL, !webFailed {
            DonationInvoiceWebView(url: invoiceURL, route: route, loading: $webLoading, failed: $webFailed)
                .id(requestID)
                .overlay {
                    if webLoading { ProgressView("Loading…") }
                }
        } else if model.state == .loading {
            ProgressView("Loading…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label("Invoice unavailable", systemImage: "doc.text")
            } description: {
                Text(model.state == .pending
                     ? L10n.string("Your invoice is still being prepared.")
                     : payment.paymentState == .succeeded
                       ? L10n.string("Your payment succeeded. Please try again later to view the invoice.")
                       : L10n.string("This document isn't available right now. Please try again later."))
            } actions: {
                if model.canRetry {
                    Button("Try Again") {
                        model.retry()
                        webFailed = false
                        webLoading = true
                        requestID = UUID()
                    }
                }
            }
        }
    }
}

private struct DonationInvoiceWebView: UIViewRepresentable {
    let url: URL
    let route: HostNetworkRoute.Decision
    @Binding var loading: Bool
    @Binding var failed: Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let store = WKWebsiteDataStore.nonPersistent()
        // The invoice page and everything it loads follow the proxy setting
        // like every other request the app makes, or don't load at all.
        let proxy = try? HostNetworkRoute.proxy(for: route)
        if let proxy {
            store.proxyConfigurations = [proxy.configuration]
        }
        configuration.websiteDataStore = store
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        // Link previews and their menu load pages in Safari's own networking,
        // outside this data store and its proxy.
        view.allowsLinkPreview = false
        if case .refuse = route {
            DispatchQueue.main.async {
                loading = false
                failed = true
            }
        } else {
            view.load(URLRequest(url: url))
        }
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.parent = self
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
        uiView.stopLoading()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: DonationInvoiceWebView
        init(parent: DonationInvoiceWebView) { self.parent = parent }

        /// No link menu: its actions would load pages outside the proxy.
        func webView(
            _ webView: WKWebView,
            contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
            completionHandler: @escaping (UIContextMenuConfiguration?) -> Void
        ) {
            completionHandler(nil)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.targetFrame?.isMainFrame != false {
                guard let url = navigationAction.request.url, DonationHostedDocumentURL.isAllowed(url) else {
                    parent.loading = false
                    parent.failed = true
                    decisionHandler(.cancel)
                    return
                }
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
            parent.loading = false
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: Error) {
            showFailure(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: Error) {
            showFailure(error)
        }

        private func showFailure(_ error: Error) {
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            parent.loading = false
            parent.failed = true
        }
    }
}
