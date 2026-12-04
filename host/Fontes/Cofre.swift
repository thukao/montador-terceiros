// Chaves do app no Keychain do iPhone: criadas na primeira vez, só neste
// aparelho, legíveis depois do primeiro desbloqueio (o app pode abrir em
// segundo plano). Saem do app só pela primeira linha para o script (nunca
// por argumento, variável de ambiente, arquivo ou log).
//
// SPDX-License-Identifier: MIT
import Foundation
import Security

enum Cofre {
    /// Os `bytes` da chave `nome`, criada com bytes aleatórios se ainda não existe.
    static func chave(_ nome: String, bytes: Int = 32) throws -> Data {
        if let existente = try ler(nome) { return existente }
        let dados = try aleatorio(bytes)
        let atributos: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: servico,
            kSecAttrAccount as String: nome,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: dados,
        ]
        let status = SecItemAdd(atributos as CFDictionary, nil)
        if status == errSecDuplicateItem, let existente = try ler(nome) { return existente }
        guard status == errSecSuccess else { throw erro(status) }
        return dados
    }

    /// `bytes` bytes aleatórios do gerador do sistema.
    static func aleatorio(_ bytes: Int) throws -> Data {
        var dados = Data(count: bytes)
        let ok = dados.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        guard ok == errSecSuccess else { throw erro(ok) }
        return dados
    }

    private static var servico: String { (Bundle.main.bundleIdentifier ?? "host") + ".cofre" }

    private static func ler(_ nome: String) throws -> Data? {
        let busca: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: servico,
            kSecAttrAccount as String: nome,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var resultado: CFTypeRef?
        let status = SecItemCopyMatching(busca as CFDictionary, &resultado)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let dados = resultado as? Data else { throw erro(status) }
        return dados
    }

    private static func erro(_ status: OSStatus) -> NSError {
        let texto = SecCopyErrorMessageString(status, nil) as String? ?? "erro \(status)"
        return NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Keychain: \(texto)"])
    }
}
