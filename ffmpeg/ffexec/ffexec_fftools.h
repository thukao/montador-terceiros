/*
 * Incluído (clang -include) em cada arquivo das fftools compiladas para o
 * executor: o que as fftools tomam do processo passa a ser da execução (ver
 * libavutil/ffexec.h). O main do ffmpeg e o do ffprobe viram ffexec_main
 * (-Dmain=ffexec_main na mesma compilação), chamado pelo copia.c.
 *
 * Copyright (c) 2026 os autores do montador-terceiros
 *
 * This file is part of FFmpeg.
 *
 * FFmpeg is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * FFmpeg is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with FFmpeg; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA
 */

#ifndef FFEXEC_FFTOOLS_H
#define FFEXEC_FFTOOLS_H

/* Os cabeçalhos do sistema e o do log antes das macros: os protótipos deles
 * ficam com os nomes de verdade. */
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include "libavutil/log.h"
#include "libavutil/ffexec.h"

/* O main das fftools, já com o nome novo: o FFmpeg compila com
 * -Werror=missing-prototypes, e main era a única função sem protótipo. */
int ffexec_main(int argc, char **argv);

#undef stdout
#undef stderr
#define stdout avpriv_ffexec_stdout()
#define stderr avpriv_ffexec_stderr()
#define printf(...) fprintf(stdout, __VA_ARGS__)
#define vprintf(fmt, vl) vfprintf(stdout, fmt, vl)
#define puts(s) avpriv_ffexec_puts(s)
#define putchar(c) fputc(c, stdout)
/* O descritor 0 do processo não é da execução: a pergunta de sobrescrever lê fim de arquivo. */
#define getchar() (EOF)
#define exit(code) avpriv_ffexec_exit(code)
#define signal(sig, handler) avpriv_ffexec_signal(sig, handler)
#define av_log_set_level(level) avpriv_ffexec_set_level(level)
#define av_log_get_level() avpriv_ffexec_get_level()
/* O log_callback_help vem do cmdutils.h, que toda fftool inclui antes de usar isto. */
#define av_log_set_callback(callback) avpriv_ffexec_set_callback(callback, (callback) == log_callback_help)

#endif /* FFEXEC_FFTOOLS_H */
