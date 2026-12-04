"""Confere o resultado do pacote de teste do hospedeiro (host/teste/app).

    python3 conferir.py <teste-host-1.json> [<teste-host-2.json>]

Cada abertura tem que terminar sem erro. Com duas, a chave e o id do aparelho
são os mesmos (o Keychain guardou) e a sessão é outra (nova a cada abertura).

SPDX-License-Identifier: MIT
"""
import json
import sys


def ler(caminho):
    with open(caminho, encoding="utf-8") as f:
        return json.load(f)


def main(caminhos):
    for saida in (sys.stdout, sys.stderr):
        saida.reconfigure(encoding="utf-8", errors="replace")
    resultados = [ler(c) for c in caminhos]
    falhas = []
    for c, r in zip(caminhos, resultados):
        print(f"== {c} (abertura {r.get('abertura')})")
        for nome, v in r.get("etapas", {}).items():
            ok = v["ok"] if isinstance(v, dict) else v
            detalhe = f"  {json.dumps(v['detalhe'], ensure_ascii=False)[:300]}" if isinstance(v, dict) else ""
            print(f"  {'ok ' if ok else 'ERRO'} {nome}{detalhe}")
        node = r.get("node", {})
        print(f"  Node {node.get('versao')} {node.get('plataforma')}/{node.get('arch')}, cópias {r.get('copias')}")
        if "videotoolbox" in r:
            print(f"  VideoToolbox (diagnóstico): {json.dumps(r['videotoolbox'], ensure_ascii=False)[:300]}")
        if not r.get("fim"):
            falhas.append(f"{c}: o teste não terminou")
        for e in r.get("erros", []):
            falhas.append(f"{c}: {e[:500]}")
    if len(resultados) == 2:
        a, b = resultados
        if [a.get("abertura"), b.get("abertura")] != [1, 2]:
            falhas.append(f"aberturas {a.get('abertura')} e {b.get('abertura')}, esperado 1 e 2")
        if not a.get("dekHash") or a.get("dekHash") != b.get("dekHash"):
            falhas.append("a chave mudou entre as aberturas (o Keychain não guardou)")
        if a.get("aparelho", {}).get("id") != b.get("aparelho", {}).get("id"):
            falhas.append("o id do aparelho mudou entre as aberturas")
        if a.get("sessaoHash") == b.get("sessaoHash"):
            falhas.append("a sessão se repetiu entre as aberturas")
    for f in falhas:
        print(f"FALHA: {f}", file=sys.stderr)
    return 1 if falhas else 0


if __name__ == "__main__":
    if not 1 <= len(sys.argv) - 1 <= 2:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    sys.exit(main(sys.argv[1:]))
