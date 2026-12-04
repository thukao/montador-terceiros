// A tela do app: um aviso enquanto o Node sobe (ou quando ele falha) e, com
// a página no ar, o WKWebView recuado pelas áreas seguras.
//
// SPDX-License-Identifier: MIT
import UIKit
import WebKit

final class Tela: UIViewController, WKNavigationDelegate, WKUIDelegate {
    private let node: Node
    private let config: Config
    private var web: WKWebView!
    private var ponte: Ponte!
    private let aviso = UILabel()
    private let girando = UIActivityIndicatorView(style: .large)
    private let detalhe = UITextView()
    private var porta = 0

    init(node: Node, config: Config) {
        self.node = node
        self.config = config
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let conf = WKWebViewConfiguration()
        conf.allowsInlineMediaPlayback = true
        conf.mediaTypesRequiringUserActionForPlayback = []
        conf.preferences.javaScriptCanOpenWindowsAutomatically = false
        conf.websiteDataStore = .default()
        ponte = Ponte(tela: self, config: config)
        conf.userContentController.addScriptMessageHandler(ponte, contentWorld: .page, name: "host")
        web = WKWebView(frame: .zero, configuration: conf)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.isOpaque = false
        web.backgroundColor = .black
        web.scrollView.backgroundColor = .black
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.allowsBackForwardNavigationGestures = false
        web.isHidden = true
        if #available(iOS 16.4, *) { web.isInspectable = config.inspecionavel }
        web.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(web)
        let seguro = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: seguro.topAnchor),
            web.bottomAnchor.constraint(equalTo: seguro.bottomAnchor),
            web.leadingAnchor.constraint(equalTo: seguro.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: seguro.trailingAnchor),
        ])

        aviso.text = "Abrindo…"
        aviso.textColor = .white
        aviso.font = .preferredFont(forTextStyle: .headline)
        aviso.numberOfLines = 0
        aviso.textAlignment = .center
        girando.color = .white
        girando.startAnimating()
        detalhe.isEditable = false
        detalhe.backgroundColor = .clear
        detalhe.textColor = .lightGray
        detalhe.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        detalhe.isHidden = true
        let pilha = UIStackView(arrangedSubviews: [girando, aviso, detalhe])
        pilha.axis = .vertical
        pilha.spacing = 16
        pilha.alignment = .fill
        pilha.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pilha)
        NSLayoutConstraint.activate([
            pilha.centerYAnchor.constraint(equalTo: seguro.centerYAnchor),
            pilha.leadingAnchor.constraint(equalTo: seguro.leadingAnchor, constant: 24),
            pilha.trailingAnchor.constraint(equalTo: seguro.trailingAnchor, constant: -24),
            detalhe.heightAnchor.constraint(lessThanOrEqualToConstant: 320),
        ])
    }

    // MARK: - mensagens do script

    func mensagem(_ m: [String: Any], sessao: String) {
        switch m["type"] as? String {
        case "ready":
            guard let p = (m["port"] as? NSNumber)?.intValue, p > 0, p < 65536 else { return }
            abrir(porta: p, sessao: sessao)
        case "install":
            // O iOS não deixa um app instalar código: a atualização vem de fora.
            node.enviar(["type": "install-cancelled"])
        case "fatal":
            falha(m["message"] as? String ?? "O app encontrou um erro.", log: node.finalDoLog)
        default:
            break
        }
    }

    private func abrir(porta p: Int, sessao: String) {
        loadViewIfNeeded()
        porta = p
        let props: [HTTPCookiePropertyKey: Any] = [
            .domain: "127.0.0.1", .path: "/", .name: config.cookie, .value: sessao,
            HTTPCookiePropertyKey("HttpOnly"): "TRUE", .sameSitePolicy: HTTPCookieStringPolicy.sameSiteStrict.rawValue,
        ]
        guard let cookie = HTTPCookie(properties: props), let url = URL(string: "http://127.0.0.1:\(p)/") else { return }
        web.configuration.websiteDataStore.httpCookieStore.setCookie(cookie) { [weak self] in
            self?.web.load(URLRequest(url: url))
        }
    }

    func falha(_ texto: String, log: String? = nil) {
        loadViewIfNeeded()
        web.isHidden = true
        girando.stopAnimating()
        girando.isHidden = true
        aviso.text = texto
        if let log, !log.isEmpty {
            detalhe.text = log
            detalhe.isHidden = false
        }
    }

    /// Executa um script na página (a ponte responde por aqui quando não dá por Promise).
    func executar(_ script: String) {
        web.evaluateJavaScript(script, completionHandler: nil)
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        if url.scheme == "http", url.host == "127.0.0.1", url.port == porta { return decisionHandler(.allow) }
        if url.scheme == "about" || url.scheme == "blob" || url.scheme == "data" { return decisionHandler(.allow) }
        // Um link para fora abre no Safari, só https e só por toque.
        if url.scheme == "https", action.navigationType == .linkActivated { UIApplication.shared.open(url) }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        web.isHidden = false
        girando.stopAnimating()
        aviso.isHidden = true
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        falha("Não deu para abrir a página: \(error.localizedDescription)", log: node.finalDoLog)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // O sistema fechou a página (memória): abre de novo.
        webView.reload()
    }

    // MARK: - WKUIDelegate (alert, confirm e prompt da página)

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        present(a, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Cancelar", style: .cancel) { _ in completionHandler(false) })
        a.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
        present(a, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let a = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        a.addTextField { $0.text = defaultText }
        a.addAction(UIAlertAction(title: "Cancelar", style: .cancel) { _ in completionHandler(nil) })
        a.addAction(UIAlertAction(title: "OK", style: .default) { [weak a] _ in completionHandler(a?.textFields?.first?.text ?? "") })
        present(a, animated: true)
    }
}
