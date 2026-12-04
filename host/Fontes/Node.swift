// O Node dentro do app: uma thread com pilha grande chama o node_start do
// NodeMobile.framework com o script de entrada do pacote JavaScript.
//
// A conversa com o script é uma linha de JSON por mensagem, em dois pipes só
// dela, cujos descritores vão nas variáveis HOST_FD_IN (o script lê) e
// HOST_FD_OUT (o script escreve). O stdout e o stderr do processo (o
// console.log e o console.error do Node, e o log do que não tem dono) vão
// para um terceiro pipe, que vira o log do app. O stdin do processo é o
// /dev/null.
//
// SPDX-License-Identifier: MIT
import Foundation
import os

final class Node {
    private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "host", category: "node")
    private var entrada: FileHandle?
    private let fila = DispatchQueue(label: "host.node.mensagens")
    private var ultimas: [String] = []
    private let ultimasLock = NSLock()

    /// Cada linha de JSON que o script escreve (na thread principal).
    var aoReceber: (([String: Any]) -> Void)?
    /// O fim do Node, com o código de saída (na thread principal).
    var aoTerminar: ((Int32) -> Void)?

    /// As últimas linhas do log, para mostrar numa falha.
    var finalDoLog: String {
        ultimasLock.lock()
        defer { ultimasLock.unlock() }
        return ultimas.joined(separator: "\n")
    }

    /// Sobe o Node com `script` e as variáveis `ambiente`. Uma vez por processo:
    /// o Node não pode ser reiniciado.
    func iniciar(script: String, argumentos: [String] = [], ambiente: [String: String]) throws {
        let paraNode = try Self.pipe() // o host escreve, o Node lê
        let doNode = try Self.pipe() // o Node escreve, o host lê
        let saidas = try Self.pipe() // stdout e stderr do processo

        // O stdin vira /dev/null; o stdout e o stderr, o pipe do log.
        let nulo = open("/dev/null", O_RDONLY)
        if nulo >= 0 {
            dup2(nulo, 0)
            close(nulo)
        }
        dup2(saidas.escrita, 1)
        dup2(saidas.escrita, 2)
        close(saidas.escrita)
        setvbuf(stdout, nil, _IOLBF, 0)

        for (chave, valor) in ambiente { setenv(chave, valor, 1) }
        setenv("HOST_FD_IN", String(paraNode.leitura), 1)
        setenv("HOST_FD_OUT", String(doNode.escrita), 1)

        entrada = FileHandle(fileDescriptor: paraNode.escrita, closeOnDealloc: true)
        lerLinhas(doNode.leitura) { [weak self] linha in self?.mensagem(linha) }
        lerLinhas(saidas.leitura) { [weak self] linha in self?.registrar(linha) }

        let args = ["node", script] + argumentos
        let thread = Thread { [weak self] in
            let codigo = Self.executar(args)
            DispatchQueue.main.async { self?.aoTerminar?(codigo) }
        }
        thread.name = "node"
        // O V8 sem JIT e o código do app pedem uma pilha bem maior que os 512 KB padrão.
        thread.stackSize = 16 * 1024 * 1024
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Escreve uma mensagem (uma linha de JSON) para o script.
    func enviar(_ mensagem: [String: Any]) {
        guard let entrada, var dados = try? JSONSerialization.data(withJSONObject: mensagem) else { return }
        dados.append(0x0A)
        fila.async {
            do { try entrada.write(contentsOf: dados) } catch {}
        }
    }

    // MARK: - por dentro

    private func mensagem(_ linha: String) {
        guard let dados = linha.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: dados) as? [String: Any] else {
            registrar("mensagem fora do formato: \(linha.prefix(200))")
            return
        }
        DispatchQueue.main.async { [weak self] in self?.aoReceber?(obj) }
    }

    private func registrar(_ linha: String) {
        log.info("\(linha, privacy: .public)")
        ultimasLock.lock()
        ultimas.append(linha)
        if ultimas.count > 40 { ultimas.removeFirst(ultimas.count - 40) }
        ultimasLock.unlock()
    }

    /// Lê linhas de um descritor numa thread própria até o fim.
    private func lerLinhas(_ fd: Int32, _ cada: @escaping (String) -> Void) {
        let thread = Thread {
            var resto = Data()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let n = read(fd, &buffer, buffer.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                resto.append(buffer, count: n)
                while let i = resto.firstIndex(of: 0x0A) {
                    let linha = resto[resto.startIndex..<i]
                    resto.removeSubrange(resto.startIndex...i)
                    cada(String(decoding: linha, as: UTF8.self))
                }
            }
            if !resto.isEmpty { cada(String(decoding: resto, as: UTF8.self)) }
            close(fd)
        }
        thread.name = "node-leitura-\(fd)"
        thread.start()
    }

    private static func pipe() throws -> (leitura: Int32, escrita: Int32) {
        var fds: [Int32] = [0, 0]
        guard Darwin.pipe(&fds) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return (fds[0], fds[1])
    }

    /// node_start com o argv numa área só de memória, como o Node pede.
    private static func executar(_ args: [String]) -> Int32 {
        var bloco = [CChar]()
        var inicios = [Int]()
        for a in args {
            inicios.append(bloco.count)
            bloco.append(contentsOf: a.utf8CString)
        }
        let memoria = UnsafeMutablePointer<CChar>.allocate(capacity: bloco.count)
        memoria.initialize(from: bloco, count: bloco.count)
        let argv = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: args.count + 1)
        for (i, inicio) in inicios.enumerated() { argv[i] = memoria + inicio }
        argv[args.count] = nil
        // A memória fica com o Node até o fim do processo.
        return node_start(Int32(args.count), argv)
    }
}
