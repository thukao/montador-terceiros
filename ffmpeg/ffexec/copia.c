/*
 * Uma cópia do ffmpeg (ou do ffprobe) para o executor: as fftools ligadas
 * numa biblioteca dinâmica própria (FFmpegExec1.framework, FFmpegExec2...).
 * As fftools guardam o estado em variáveis globais; cada cópia tem as suas,
 * então cópias diferentes rodam ao mesmo tempo. Ao fim de cada execução, o
 * segmento de dados da cópia volta ao que era antes da primeira: a próxima
 * execução nela começa como um processo novo.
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

#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <setjmp.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "libavutil/ffexec.h"

/* O cabeçalho desta imagem (cada biblioteca tem o seu). */
extern const struct mach_header_64 __dso_handle;

/* O main das fftools desta cópia (-Dmain=ffexec_main). */
int ffexec_main(int argc, char **argv);

#define EXPORT __attribute__((visibility("default")))

/* Ficam no próprio segmento de dados, e entram na foto com os valores certos. */
static uint8_t *data_seg;
static unsigned long data_size;
static uint8_t *photo;

/* A foto do segmento __DATA antes da primeira execução. 0 se deu certo. */
static int take_photo(void)
{
    unsigned long size = 0;
    uint8_t *seg = getsegmentdata(&__dso_handle, "__DATA", &size);
    uint8_t *buf;
    if (!seg || !size)
        return -1;
    buf = malloc(size);
    if (!buf)
        return -1;
    data_seg  = seg;
    data_size = size;
    photo     = buf;
    memcpy(buf, seg, size);
    return 0;
}

/*
 * Executa o ffmpeg (ou o ffprobe) desta cópia com o contexto e, ao fim, deixa
 * o contexto sem dono nesta thread. Devolve o código de saída. Uma cópia roda
 * uma execução por vez; a próxima só depois de ffexec_copia_restaurar().
 */
EXPORT int ffexec_copia_executar(AVFFExec *e, int argc, char **argv)
{
    jmp_buf jb;
    volatile int ret;
    if (!photo && take_photo() < 0)
        return 254;
    e->jmp = &jb;
    e->main_thread = pthread_self();
    avpriv_ffexec_set_current(e);
    if (setjmp(jb) == 0)
        ret = ffexec_main(argc, argv);
    else
        ret = e->exit_code; /* um exit() das fftools */
    if (e->out)
        fflush(e->out);
    if (e->err)
        fflush(e->err);
    e->jmp = NULL;
    avpriv_ffexec_set_current(NULL);
    return ret;
}

/* Volta o segmento de dados ao da foto. Só com a cópia parada. */
EXPORT void ffexec_copia_restaurar(void)
{
    uint8_t *seg = data_seg, *buf = photo;
    unsigned long size = data_size;
    if (buf)
        memcpy(seg, buf, size);
}
