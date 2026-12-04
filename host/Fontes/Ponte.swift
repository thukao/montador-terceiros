// O que a página pede ao iPhone:
//
//   const r = await window.webkit.messageHandlers.host.postMessage({ metodo, args })
//
// Cada chamada é uma Promise (rejeitada com o texto do erro). Só a página
// servida em 127.0.0.1 (o quadro principal) é atendida.
//
//   versao()                          a versão do app
//   permissaoMidia()                  "total", "parcial" (só as escolhidas) ou "nenhuma"
//   pedirPermissaoMidia()             { estado } depois de perguntar
//   abrirAjustes()                    os Ajustes do app (para mudar a permissão)
//   listarMidia(tipo, desde, quantos) uma página da galeria, mais novos primeiro;
//                                     tipo "video", "imagem" ou "visual" (os dois)
//   miniatura(id, lado)               a miniatura como data URL (JPEG), ou ""
//   exportarMidia(id)                 { path }: o original copiado para Documents/importados
//                                     (foto HEIC vira JPEG)
//   escolherDaGaleria(tipo)           o seletor do sistema (sem permissão): { arquivos, erros }
//   escolherArquivos(tipos)           o app Arquivos (MIME separados por vírgula): { arquivos, erros }
//   salvarNaGaleria(path, nome)       { ok, message? }: vídeo ou foto do app na galeria
//   compartilhar(path, tipo)          a folha de compartilhar do sistema
//   manterAtivo(ativo, texto)         a tela não apaga enquanto ativo
//   abrirLink(url)                    https no Safari
//
// Só arquivos das pastas do app saem pela galeria ou pelo compartilhar, e
// nunca os com nome em "protegidos" (host.json).
//
// SPDX-License-Identifier: MIT
import Photos
import PhotosUI
import UIKit
import UniformTypeIdentifiers
import WebKit

final class Ponte: NSObject, WKScriptMessageHandlerWithReply {
    private weak var tela: Tela?
    private let config: Config
    private let fila = DispatchQueue(label: "host.ponte", qos: .userInitiated, attributes: .concurrent)
    private var tarefa: UIBackgroundTaskIdentifier = .invalid
    /// Os seletores abertos e quem espera a resposta deles.
    private var esperando: [ObjectIdentifier: (Any?, String?) -> Void] = [:]

    init(tela: Tela, config: Config) {
        self.tela = tela
        self.config = config
    }

    typealias Resposta = (Any?, String?) -> Void

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping Resposta) {
        let responder: Resposta = { valor, erro in DispatchQueue.main.async { replyHandler(valor, erro) } }
        guard message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.host == "127.0.0.1" else {
            return responder(nil, "origem não atendida")
        }
        guard let corpo = message.body as? [String: Any], let metodo = corpo["metodo"] as? String else {
            return responder(nil, "mensagem fora do formato")
        }
        let a = corpo["args"] as? [Any] ?? []
        let texto = { (i: Int) -> String in a.count > i ? (a[i] as? String ?? "") : "" }
        let numero = { (i: Int) -> Int in a.count > i ? ((a[i] as? NSNumber)?.intValue ?? 0) : 0 }
        switch metodo {
        case "versao":
            responder(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "", nil)
        case "permissaoMidia":
            responder(Self.estado(PHPhotoLibrary.authorizationStatus(for: .readWrite)), nil)
        case "pedirPermissaoMidia":
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { s in responder(["estado": Self.estado(s)], nil) }
        case "abrirAjustes":
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            responder(nil, nil)
        case "listarMidia":
            fila.async { responder(self.listar(tipo: texto(0), desde: max(0, numero(1)), quantos: min(500, max(1, numero(2)))), nil) }
        case "miniatura":
            miniatura(id: texto(0), lado: min(512, max(64, numero(1))), responder)
        case "exportarMidia":
            exportar(id: texto(0), responder)
        case "escolherDaGaleria":
            escolherDaGaleria(tipo: texto(0), responder)
        case "escolherArquivos":
            escolherArquivos(tipos: texto(0), responder)
        case "salvarNaGaleria":
            salvarNaGaleria(path: texto(0), nome: texto(1), responder)
        case "compartilhar":
            compartilhar(path: texto(0), responder)
        case "manterAtivo":
            manterAtivo(a.first as? Bool ?? false)
            responder(nil, nil)
        case "abrirLink":
            if let url = URL(string: texto(0)), url.scheme == "https" { UIApplication.shared.open(url) }
            responder(nil, nil)
        default:
            responder(nil, "método desconhecido: \(metodo)")
        }
    }

    // MARK: - galeria

    private static func estado(_ s: PHAuthorizationStatus) -> String {
        switch s {
        case .authorized: return "total"
        case .limited: return "parcial"
        default: return "nenhuma"
        }
    }

    private func listar(tipo: String, desde: Int, quantos: Int) -> [[String: Any]] {
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        switch tipo {
        case "video": opts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
        case "imagem": opts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        case "audio": return []
        default:
            opts.predicate = NSPredicate(format: "mediaType == %d || mediaType == %d", PHAssetMediaType.video.rawValue, PHAssetMediaType.image.rawValue)
        }
        let r = PHAsset.fetchAssets(with: opts)
        guard desde < r.count else { return [] }
        var itens: [[String: Any]] = []
        for i in desde..<min(r.count, desde + quantos) {
            let asset = r.object(at: i)
            let recurso = Self.principal(asset)
            let video = asset.mediaType == .video
            let mime = recurso.flatMap { UTType($0.uniformTypeIdentifier)?.preferredMIMEType } ?? (video ? "video/quicktime" : "image/jpeg")
            itens.append([
                "id": asset.localIdentifier,
                "name": recurso?.originalFilename ?? (video ? "video.mov" : "foto.jpg"),
                "mime": mime,
                "size": 0,
                "duration": Int((asset.duration * 1000).rounded()),
                "width": asset.pixelWidth,
                "height": asset.pixelHeight,
                "added": Int(((asset.creationDate ?? Date()).timeIntervalSince1970 * 1000).rounded()),
            ])
        }
        return itens
    }

    /// O arquivo da versão atual (a editada, se houver).
    private static func principal(_ asset: PHAsset) -> PHAssetResource? {
        let rs = PHAssetResource.assetResources(for: asset)
        let ordem: [PHAssetResourceType] = asset.mediaType == .video ? [.fullSizeVideo, .video] : [.fullSizePhoto, .photo]
        for t in ordem { if let r = rs.first(where: { $0.type == t }) { return r } }
        return rs.first
    }

    private func miniatura(id: String, lado: Int, _ responder: @escaping Resposta) {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return responder("", nil) }
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .fast
        opts.isNetworkAccessAllowed = true
        let tamanho = CGSize(width: lado, height: lado)
        PHImageManager.default().requestImage(for: asset, targetSize: tamanho, contentMode: .aspectFill, options: opts) { imagem, _ in
            guard let dados = imagem?.jpegData(compressionQuality: 0.8) else { return responder("", nil) }
            responder("data:image/jpeg;base64," + dados.base64EncodedString(), nil)
        }
    }

    private func exportar(id: String, _ responder: @escaping Resposta) {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject,
              let recurso = Self.principal(asset) else { return responder(nil, "item da galeria não encontrado") }
        let tipo = UTType(recurso.uniformTypeIdentifier)
        if asset.mediaType == .image, let tipo, !tipo.conforms(to: .jpeg), !tipo.conforms(to: .png) {
            return exportarComoJPEG(asset, nome: recurso.originalFilename, responder)
        }
        let destino: URL
        do { destino = try Self.novoArquivo(nome: recurso.originalFilename) } catch { return responder(nil, error.localizedDescription) }
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = true
        PHAssetResourceManager.default().writeData(for: recurso, toFile: destino, options: opts) { erro in
            if let erro { return responder(nil, "não deu para copiar da galeria: \(erro.localizedDescription)") }
            responder(["path": destino.path], nil)
        }
    }

    /// HEIC e outros formatos de foto viram JPEG, já na orientação certa.
    private func exportarComoJPEG(_ asset: PHAsset, nome: String, _ responder: @escaping Resposta) {
        let opts = PHImageRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.deliveryMode = .highQualityFormat
        opts.version = .current
        PHImageManager.default().requestImageDataAndOrientation(for: asset, options: opts) { dados, _, _, _ in
            self.fila.async {
                guard let dados, let imagem = UIImage(data: dados) else { return responder(nil, "não deu para ler a foto da galeria") }
                let formato = UIGraphicsImageRendererFormat()
                formato.scale = 1
                let desenhada = UIGraphicsImageRenderer(size: imagem.size, format: formato).image { _ in imagem.draw(at: .zero) }
                guard let jpeg = desenhada.jpegData(compressionQuality: 0.92) else { return responder(nil, "não deu para converter a foto") }
                do {
                    let destino = try Self.novoArquivo(nome: (nome as NSString).deletingPathExtension + ".jpg")
                    try jpeg.write(to: destino)
                    responder(["path": destino.path], nil)
                } catch {
                    responder(nil, error.localizedDescription)
                }
            }
        }
    }

    // MARK: - seletores do sistema

    private func escolherDaGaleria(tipo: String, _ responder: @escaping Resposta) {
        var conf = PHPickerConfiguration(photoLibrary: .shared())
        conf.selectionLimit = 0
        conf.preferredAssetRepresentationMode = .current
        switch tipo {
        case "video": conf.filter = .videos
        case "imagem": conf.filter = .images
        default: conf.filter = .any(of: [.videos, .images])
        }
        let seletor = PHPickerViewController(configuration: conf)
        seletor.delegate = self
        esperando[ObjectIdentifier(seletor)] = responder
        tela?.present(seletor, animated: true)
    }

    private func escolherArquivos(tipos: String, _ responder: @escaping Resposta) {
        var uts: [UTType] = []
        for mime in tipos.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !mime.isEmpty {
            switch mime {
            case "video/*": uts.append(.movie)
            case "image/*": uts.append(.image)
            case "audio/*": uts.append(.audio)
            case "*/*": uts.append(.item)
            default: if let t = UTType(mimeType: mime) { uts.append(t) }
            }
        }
        if uts.isEmpty { uts = [.item] }
        let seletor = UIDocumentPickerViewController(forOpeningContentTypes: uts, asCopy: true)
        seletor.allowsMultipleSelection = true
        seletor.delegate = self
        esperando[ObjectIdentifier(seletor)] = responder
        tela?.present(seletor, animated: true)
    }

    private func responderSeletor(_ seletor: UIViewController, arquivos: [String], erros: [String]) {
        guard let responder = esperando.removeValue(forKey: ObjectIdentifier(seletor)) else { return }
        responder(["arquivos": arquivos, "erros": erros], nil)
    }

    // MARK: - export

    private func salvarNaGaleria(path: String, nome: String, _ responder: @escaping Resposta) {
        let url: URL
        do { url = try doApp(path) } catch { return responder(["ok": false, "message": error.localizedDescription], nil) }
        let ext = url.pathExtension.lowercased()
        let recurso: PHAssetResourceType
        if ["mp4", "mov", "m4v"].contains(ext) {
            recurso = .video
        } else if ["jpg", "jpeg", "png", "heic"].contains(ext) {
            recurso = .photo
        } else {
            return responder(["ok": false, "message": "a galeria do iPhone só guarda vídeo MP4 ou MOV e foto; use compartilhar"], nil)
        }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                return responder(["ok": false, "message": "sem permissão para gravar na galeria (Ajustes › Privacidade › Fotos)"], nil)
            }
            PHPhotoLibrary.shared().performChanges({
                let pedido = PHAssetCreationRequest.forAsset()
                let o = PHAssetResourceCreationOptions()
                let limpo = nome.replacingOccurrences(of: "/", with: "_").trimmingCharacters(in: .whitespaces)
                o.originalFilename = limpo.isEmpty ? url.lastPathComponent : limpo
                pedido.addResource(with: recurso, fileURL: url, options: o)
            }) { ok, erro in
                if ok { responder(["ok": true], nil) } else {
                    responder(["ok": false, "message": erro?.localizedDescription ?? "não deu para gravar na galeria"], nil)
                }
            }
        }
    }

    private func compartilhar(path: String, _ responder: @escaping Resposta) {
        let url: URL
        do { url = try doApp(path) } catch { return responder(nil, error.localizedDescription) }
        guard let tela else { return responder(nil, nil) }
        let folha = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        folha.popoverPresentationController?.sourceView = tela.view
        folha.popoverPresentationController?.sourceRect = CGRect(x: tela.view.bounds.midX, y: tela.view.bounds.maxY - 40, width: 1, height: 1)
        tela.present(folha, animated: true)
        responder(nil, nil)
    }

    private func manterAtivo(_ ativo: Bool) {
        UIApplication.shared.isIdleTimerDisabled = ativo
        if ativo, tarefa == .invalid {
            // Uns segundos a mais se o app for para segundo plano no meio do trabalho.
            tarefa = UIApplication.shared.beginBackgroundTask(withName: "trabalho") { [weak self] in self?.manterAtivo(false) }
        } else if !ativo, tarefa != .invalid {
            UIApplication.shared.endBackgroundTask(tarefa)
            tarefa = .invalid
        }
    }

    // MARK: - arquivos

    private static func pastasDoApp() -> [String] {
        let fm = FileManager.default
        var urls = [fm.temporaryDirectory]
        for d in [FileManager.SearchPathDirectory.applicationSupportDirectory, .cachesDirectory, .documentDirectory] {
            if let u = fm.urls(for: d, in: .userDomainMask).first { urls.append(u) }
        }
        return urls.map { $0.resolvingSymlinksInPath().path + "/" }
    }

    /// Só arquivos das pastas do app, e nunca os protegidos.
    private func doApp(_ path: String) throws -> URL {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        var dir: ObjCBool = false
        guard Self.pastasDoApp().contains(where: { url.path.hasPrefix($0) }),
              FileManager.default.fileExists(atPath: url.path, isDirectory: &dir), !dir.boolValue,
              !config.protegidos.contains(where: { url.lastPathComponent.hasPrefix($0) }) else {
            throw NSError(domain: "host", code: 1, userInfo: [NSLocalizedDescriptionKey: "arquivo fora do app"])
        }
        return url
    }

    /// Um caminho livre em Documents/importados com o nome (limpo) do arquivo.
    static func novoArquivo(nome: String) throws -> URL {
        let fm = FileManager.default
        let pasta = try fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("importados", isDirectory: true)
        try fm.createDirectory(at: pasta, withIntermediateDirectories: true)
        var limpo = nome.unicodeScalars.map { c -> String in
            if c.value < 0x20 || "/\\:*?\"<>|".unicodeScalars.contains(c) { return "_" }
            return String(c)
        }.joined()
        limpo = String(limpo.prefix(120)).trimmingCharacters(in: .whitespaces)
        if limpo.isEmpty || limpo.hasPrefix(".") { limpo = "arquivo" + limpo }
        let base = (limpo as NSString).deletingPathExtension
        let ext = (limpo as NSString).pathExtension
        var destino = pasta.appendingPathComponent(limpo)
        var n = 1
        while fm.fileExists(atPath: destino.path) {
            destino = pasta.appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
            n += 1
        }
        return destino
    }

    /// Copia um arquivo que o sistema entregou (e que some depois) para Documents/importados.
    static func guardar(_ origem: URL) throws -> String {
        let destino = try novoArquivo(nome: origem.lastPathComponent)
        try FileManager.default.copyItem(at: origem, to: destino)
        return destino.path
    }
}

extension Ponte: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        let grupo = DispatchGroup()
        let lock = NSLock()
        var arquivos: [String] = []
        var erros: [String] = []
        for r in results {
            let p = r.itemProvider
            guard let tipo = p.registeredTypeIdentifiers.first(where: { id in
                guard let t = UTType(id) else { return false }
                return t.conforms(to: .movie) || t.conforms(to: .image)
            }) else {
                erros.append("formato que o app não abre")
                continue
            }
            grupo.enter()
            p.loadFileRepresentation(forTypeIdentifier: tipo) { url, erro in
                defer { grupo.leave() }
                // O arquivo de url some quando este bloco termina: copia já.
                let resultado = Result { () throws -> String in
                    guard let url else { throw erro ?? NSError(domain: "host", code: 2) }
                    return try Ponte.guardar(url)
                }
                lock.lock()
                switch resultado {
                case .success(let path): arquivos.append(path)
                case .failure(let e): erros.append(e.localizedDescription)
                }
                lock.unlock()
            }
        }
        grupo.notify(queue: .main) { self.responderSeletor(picker, arquivos: arquivos, erros: erros) }
    }
}

extension Ponte: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        var arquivos: [String] = []
        var erros: [String] = []
        for u in urls {
            do { arquivos.append(try Ponte.guardar(u)) } catch { erros.append(error.localizedDescription) }
        }
        responderSeletor(controller, arquivos: arquivos, erros: erros)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        responderSeletor(controller, arquivos: [], erros: [])
    }
}
