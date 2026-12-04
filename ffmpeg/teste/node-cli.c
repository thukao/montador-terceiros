/*
 * O Node do iOS como programa de linha de comando, para os testes no
 * simulador (xcrun simctl spawn): node-cli <script.mjs> [argumentos].
 * Os frameworks ficam em Frameworks/ ao lado do executável.
 *
 * SPDX-License-Identifier: MIT
 */
int node_start(int argc, char *argv[]);

int main(int argc, char *argv[])
{
    return node_start(argc, argv);
}
