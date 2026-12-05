/*
 * ffexec: o contexto de cada execução do ffmpeg/ffprobe dentro do processo.
 * Ver ffexec.h. Este arquivo vai para libavutil/ffexec.c no fonte do FFmpeg.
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

#include "config.h"
/* Aqui é o pthread_create de verdade (o config.h o troca pelo nosso). */
#undef pthread_create

#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "ffexec.h"
#include "log.h"

static pthread_key_t current_key;
static pthread_once_t current_once = PTHREAD_ONCE_INIT;

static void make_key(void)
{
    pthread_key_create(&current_key, NULL);
}

void avpriv_ffexec_init(AVFFExec *e)
{
    memset(e, 0, sizeof(*e));
    e->fd[0] = e->fd[1] = e->fd[2] = -1;
    pthread_mutex_init(&e->lock, NULL);
}

AVFFExec *avpriv_ffexec_current(void)
{
    pthread_once(&current_once, make_key);
    return pthread_getspecific(current_key);
}

void avpriv_ffexec_set_current(AVFFExec *e)
{
    pthread_once(&current_once, make_key);
    pthread_setspecific(current_key, e);
}

int avpriv_ffexec_fd(int fd)
{
    AVFFExec *e = avpriv_ffexec_current();
    if (e && fd >= 0 && fd <= 2)
        return e->fd[fd];
    return fd;
}

/* --- threads ------------------------------------------------------------- */

typedef struct Start {
    void *(*start)(void *);
    void *arg;
    AVFFExec *e;
} Start;

static void *trampoline(void *p)
{
    Start s = *(Start *)p;
    free(p);
    avpriv_ffexec_set_current(s.e);
    return s.start(s.arg);
}

int avpriv_ffexec_pthread_create(pthread_t *thread, const pthread_attr_t *attr,
                                 void *(*start)(void *), void *arg)
{
    AVFFExec *e = avpriv_ffexec_current();
    Start *s;
    int ret;
    if (!e)
        return pthread_create(thread, attr, start, arg);
    s = malloc(sizeof(*s));
    if (!s)
        return ENOMEM;
    s->start = start;
    s->arg   = arg;
    s->e     = e;
    ret = pthread_create(thread, attr, trampoline, s);
    if (ret)
        free(s);
    return ret;
}

/* --- log ----------------------------------------------------------------- */

static void write_all(int fd, const char *buf, size_t len)
{
    while (len > 0) {
        ssize_t n = write(fd, buf, len);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return; /* quem lê foi embora: o log se perde, a execução segue */
        }
        buf += n;
        len -= n;
    }
}

void avpriv_ffexec_log(void *avcl, int level, const char *fmt, va_list vl)
{
    AVFFExec *e = avpriv_ffexec_current();
    char line[1024];
    if (!e) {
        av_log_default_callback(avcl, level, fmt, vl);
        return;
    }
    if (e->log_help) {
        /* Como o log_callback_help: tudo para o stdout, sem nível nem prefixo. */
        pthread_mutex_lock(&e->lock);
        if (e->out)
            vfprintf(e->out, fmt, vl);
        pthread_mutex_unlock(&e->lock);
        return;
    }
    /* Como o av_log_default_callback: o byte de cima é a cor. */
    if (level >= 0)
        level &= 0xff;
    if (level > e->log_level)
        return;
    pthread_mutex_lock(&e->lock);
    av_log_format_line2(avcl, level, fmt, vl, line, sizeof(line), &e->print_prefix);
    if (e->fd[2] >= 0)
        write_all(e->fd[2], line, strlen(line));
    pthread_mutex_unlock(&e->lock);
}

void avpriv_ffexec_install_log(void)
{
    av_log_set_callback(avpriv_ffexec_log);
}

void avpriv_ffexec_set_level(int level)
{
    AVFFExec *e = avpriv_ffexec_current();
    if (e)
        e->log_level = level;
    else
        av_log_set_level(level);
}

int avpriv_ffexec_get_level(void)
{
    AVFFExec *e = avpriv_ffexec_current();
    return e ? e->log_level : av_log_get_level();
}

void avpriv_ffexec_set_callback(void (*callback)(void *, int, const char *, va_list), int help)
{
    AVFFExec *e = avpriv_ffexec_current();
    /* Numa execução, o log já tem dono: o log_callback_help (-version, -h)
     * manda o log dela para o stdout dela; o -report e o -show_log ficam sem
     * efeito e o log volta ao stderr dela. */
    if (!e) {
        av_log_set_callback(callback);
        return;
    }
    pthread_mutex_lock(&e->lock);
    e->log_help = help;
    pthread_mutex_unlock(&e->lock);
}

/* --- stdout, stderr, exit e sinais das fftools --------------------------- */

FILE *avpriv_ffexec_stdout(void)
{
    AVFFExec *e = avpriv_ffexec_current();
    /* Sem execução, nunca o stdout do processo: no app ele é um canal do hospedeiro. */
    return e && e->out ? e->out : stderr;
}

FILE *avpriv_ffexec_stderr(void)
{
    AVFFExec *e = avpriv_ffexec_current();
    return e && e->err ? e->err : stderr;
}

int avpriv_ffexec_puts(const char *s)
{
    FILE *f = avpriv_ffexec_stdout();
    if (fputs(s, f) == EOF)
        return EOF;
    return fputc('\n', f) == EOF ? EOF : 1;
}

void avpriv_ffexec_exit(int code)
{
    AVFFExec *e = avpriv_ffexec_current();
    if (e && e->jmp && pthread_equal(pthread_self(), e->main_thread)) {
        e->exit_code = code;
        longjmp(*e->jmp, 1);
    }
    if (e) {
        /* Um exit() fora da thread principal da execução: só esta thread acaba. */
        av_log(NULL, AV_LOG_FATAL, "exit(%d) fora da thread principal da execução\n", code);
        pthread_exit(NULL);
    }
    exit(code);
}

void (*avpriv_ffexec_signal(int sig, void (*handler)(int)))(int)
{
    AVFFExec *e = avpriv_ffexec_current();
    int pending = 0;
    if (!e)
        return signal(sig, handler);
    /* Os sinais são do processo: nenhuma execução mexe neles. O SIGTERM vira
     * o pedido de parada desta execução (avpriv_ffexec_cancel). */
    if (sig == SIGTERM && handler != SIG_DFL && handler != SIG_IGN) {
        pthread_mutex_lock(&e->lock);
        e->on_term = handler;
        pending = e->cancel_pending;
        pthread_mutex_unlock(&e->lock);
        if (pending)
            handler(SIGTERM);
    }
    return SIG_DFL;
}

void avpriv_ffexec_cancel(AVFFExec *e)
{
    void (*handler)(int);
    pthread_mutex_lock(&e->lock);
    handler = e->on_term;
    if (!handler)
        e->cancel_pending = 1;
    pthread_mutex_unlock(&e->lock);
    if (handler)
        handler(SIGTERM);
}
