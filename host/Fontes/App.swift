// O app hospedeiro: abre um pacote JavaScript (a pasta app/ do bundle) num
// Node dentro do app e mostra a página que ele serve em 127.0.0.1 num
// WKWebView em tela cheia. Não sabe nada do que o pacote faz.
//
// app/host.json (opcional):
//   { "entrada": "index.mjs",        o script que o Node roda (relativo a app/)
//     "cookie": "sessao",            o nome do cookie da sessão da página
//     "inspecionavel": false,        o WKWebView aparece no Safari (iOS 16.4+)
//     "protegidos": [] }             nomes de arquivo que a ponte nunca entrega
//
// A primeira linha para o script (ver Node.swift):
//   { "type": "start", "dek": <32 bytes em base64, do Keychain>,
//     "session": <o valor do cookie>, "device": { "id", "name", "os" },
//     "version": <CFBundleShortVersionString>,
//     "dirs": { "app", "frameworks", "data", "cache", "documents", "tmp" } }
// Depois: { "type": "stop" } quando o app fecha e { "type": "install-cancelled" }
// para cada pedido de instalação (o iOS não deixa um app instalar código).
//
// O script responde com { "type": "ready", "port": N } quando a página está no
// ar, { "type": "phase", ... } e { "type": "fatal", "message": ... }.
//
// SPDX-License-Identifier: MIT
import UIKit

struct Config {
    var entrada = "index.mjs"
    var cookie = "sessao"
    var inspecionavel = false
    var protegidos: [String] = []

    static func ler(_ pasta: URL) -> Config {
        var c = Config()
        guard let dados = try? Data(contentsOf: pasta.appendingPathComponent("host.json")),
              let obj = try? JSONSerialization.jsonObject(with: dados) as? [String: Any] else { return c }
        if let v = obj["entrada"] as? String, !v.isEmpty, !v.contains("..") { c.entrada = v }
        if let v = obj["cookie"] as? String, !v.isEmpty { c.cookie = v }
        if let v = obj["inspecionavel"] as? Bool { c.inspecionavel = v }
        if let v = obj["protegidos"] as? [String] { c.protegidos = v }
        return c
    }
}

@main
final class App: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    let node = Node()

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let pasta = Bundle.main.bundleURL.appendingPathComponent("app")
        let config = Config.ler(pasta)
        let tela = Tela(node: node, config: config)
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = tela
        window.makeKeyAndVisible()
        self.window = window
        do {
            try iniciarNode(pasta: pasta, config: config, tela: tela)
        } catch {
            tela.falha("Não deu para abrir: \(error.localizedDescription)")
        }
        return true
    }

    func applicationWillTerminate(_ application: UIApplication) {
        node.enviar(["type": "stop"])
    }

    private func iniciarNode(pasta: URL, config: Config, tela: Tela) throws {
        let fm = FileManager.default
        let script = pasta.appendingPathComponent(config.entrada)
        guard fm.fileExists(atPath: script.path) else { throw erro("o pacote não tem \(config.entrada)") }
        let dados = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let cache = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let documentos = try fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let tmp = fm.temporaryDirectory
        let compilado = cache.appendingPathComponent("node-compile-cache")
        try fm.createDirectory(at: compilado, withIntermediateDirectories: true)

        let dek = try Cofre.chave("dek")
        let aparelho = try Cofre.chave("aparelho", bytes: 16)
        let sessao = try Cofre.aleatorio(32).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        node.aoReceber = { [weak tela] m in tela?.mensagem(m, sessao: sessao) }
        node.aoTerminar = { [weak tela, weak node] codigo in
            tela?.falha("O app parou (código \(codigo)). Feche e abra de novo.", log: node?.finalDoLog)
        }
        // O cache do código compilado do V8 deixa a abertura bem mais rápida sem JIT.
        try node.iniciar(script: script.path, ambiente: [
            "NODE_COMPILE_CACHE": compilado.path,
            "NODE_COMPILE_CACHE_PORTABLE": "1",
        ])
        let versaoDoSistema = ProcessInfo.processInfo.operatingSystemVersion
        node.enviar([
            "type": "start",
            "dek": dek.base64EncodedString(),
            "session": sessao,
            "device": [
                "id": aparelho.map { String(format: "%02x", $0) }.joined(),
                "name": "\(UIDevice.current.model) (\(Self.modelo()))",
                "os": "iOS \(versaoDoSistema.majorVersion).\(versaoDoSistema.minorVersion).\(versaoDoSistema.patchVersion)",
            ],
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0",
            "dirs": [
                "app": pasta.path,
                "frameworks": Bundle.main.privateFrameworksPath ?? Bundle.main.bundleURL.appendingPathComponent("Frameworks").path,
                "data": dados.path,
                "cache": cache.path,
                "documents": documentos.path,
                "tmp": tmp.path,
            ],
        ])
    }

    /// O identificador do aparelho (iPhone14,5); no simulador, o do aparelho simulado.
    private static func modelo() -> String {
        if let simulado = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulado }
        var u = utsname()
        uname(&u)
        return withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private func erro(_ texto: String) -> NSError {
        NSError(domain: "host", code: 1, userInfo: [NSLocalizedDescriptionKey: texto])
    }
}
