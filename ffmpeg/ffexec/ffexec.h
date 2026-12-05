/*
 * ffexec: o ffmpeg e o ffprobe dentro de um processo que não pode criar
 * processos (iOS), com várias execuções ao mesmo tempo.
 *
 * Este arquivo vai para libavutil/ffexec.h no fonte do FFmpeg (ver
 * build-ffmpeg-ios.sh). Cada execução tem o seu AVFFExec: a entrada, a saída
 * e o erro "padrão" dela (fd[0], fd[1], fd[2]), o nível de log e o pedido de
 * parada. O contexto vale para a thread que o recebeu e passa para as
 * threads que ela cria (todo pthread_create do FFmpeg passa por
 * avpriv_ffexec_pthread_create, pela linha que o build põe no config.h).
 * Com o contexto:
 *  - o protocolo pipe: (e o fd:) troca os descritores 0, 1 e 2 pelos da
 *    execução: "pipe:1", "-" e o file=- do filtro metadata escrevem na saída
 *    dela, e não no descritor 1 do processo;
 *  - o av_log vai para o erro da execução, filtrado pelo nível dela;
 *  - nas fftools (compiladas com o ffexec_fftools.h), stdout, stderr,
 *    printf, exit e signal são os da execução.
 * Sem contexto (as threads que não são do FFmpeg), tudo é como antes.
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

#ifndef AVUTIL_FFEXEC_H
#define AVUTIL_FFEXEC_H

#include <pthread.h>
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>

typedef struct AVFFExec {
    /** A entrada, a saída e o erro desta execução (os descritores 0, 1 e 2 dela). */
    int fd[3];
    /** stdout e stderr das fftools, abertos sobre cópias de fd[1] e fd[2]. */
    FILE *out, *err;
    /** O nível de log desta execução (-v, -loglevel); começa em AV_LOG_INFO. */
    int log_level;
    int print_prefix;
    /** O log desta execução vai inteiro para o stdout dela, sem nível (o
     *  log_callback_help das fftools: -version, -buildconf, -h). */
    int log_help;
    /** Uma linha de log por vez, e o pedido de parada. */
    pthread_mutex_t lock;
    /** O tratador de SIGTERM que o ffmpeg registrou (é o que para a execução). */
    void (*on_term)(int);
    /** Parada pedida antes de o ffmpeg registrar o tratador. */
    int cancel_pending;
    /** Para onde o exit() das fftools volta (só na thread principal da execução). */
    jmp_buf *jmp;
    pthread_t main_thread;
    int exit_code;
} AVFFExec;

/** Prepara um contexto (o mutex); fd[] ainda por preencher. */
void avpriv_ffexec_init(AVFFExec *e);

AVFFExec *avpriv_ffexec_current(void);
void avpriv_ffexec_set_current(AVFFExec *e);

/** O descritor que o fd 0, 1 ou 2 é nesta execução; os outros ficam iguais. */
int avpriv_ffexec_fd(int fd);

/** Põe o log do FFmpeg no caminho das execuções (uma vez por processo). */
void avpriv_ffexec_install_log(void);
void avpriv_ffexec_log(void *avcl, int level, const char *fmt, va_list vl);

/** Pede a parada da execução, como um SIGTERM no ffmpeg de linha de comando. */
void avpriv_ffexec_cancel(AVFFExec *e);

int avpriv_ffexec_pthread_create(pthread_t *thread, const pthread_attr_t *attr,
                                 void *(*start)(void *), void *arg);

/* O que as fftools chamam no lugar das funções do processo (ffexec_fftools.h). */
FILE *avpriv_ffexec_stdout(void);
FILE *avpriv_ffexec_stderr(void);
int avpriv_ffexec_puts(const char *s);
void avpriv_ffexec_exit(int code) __attribute__((noreturn));
void (*avpriv_ffexec_signal(int sig, void (*handler)(int)))(int);
void avpriv_ffexec_set_level(int level);
int avpriv_ffexec_get_level(void);
/** help: o callback é o log_callback_help das fftools (o log vai para o stdout). */
void avpriv_ffexec_set_callback(void (*callback)(void *, int, const char *, va_list), int help);

#endif /* AVUTIL_FFEXEC_H */
