/*
 * ffexec para o Node (N-API): o ffmpeg e o ffprobe como "processos" dentro
 * do app, para quem não pode criar processos (iOS).
 *
 *   const ff = process.dlopen(module, '.../FFExecNode.framework/FFExecNode')
 *   const r = ff.start('ffmpeg', ['-i', 'a.mov', 'b.mp4'], { stdin: false }, (code) => ...)
 *   // r = { id, stdin, stdout, stderr }: descritores de pipe do lado de quem
 *   // chama (stdin é -1 sem { stdin: true }); o fim de stdout e stderr chega
 *   // quando a execução acaba.
 *   ff.cancel(r.id) // como um SIGTERM no ffmpeg de linha de comando
 *
 * Cada execução roda numa thread própria, numa cópia livre (FFmpegExec1...N,
 * FFprobeExec1...M, ver copia.c); sem cópia livre, espera na fila. Os
 * descritores 0, 1 e 2 da execução são os pipes acima (libavutil/ffexec.h).
 * O ffmpeg sempre recebe -nostdin: o descritor 0 do processo não é dele.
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

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define NAPI_VERSION 8
#include <node_api.h>

#include "libavutil/ffexec.h"
#include "libavutil/log.h"

#ifndef FFEXEC_COPIAS_FFMPEG
#define FFEXEC_COPIAS_FFMPEG 6
#endif
#ifndef FFEXEC_COPIAS_FFPROBE
#define FFEXEC_COPIAS_FFPROBE 3
#endif
#define MAX_COPIAS 16
#define PILHA (8 * 1024 * 1024)

typedef int (*executar_fn)(AVFFExec *, int, char **);
typedef void (*restaurar_fn)(void);

enum { FFMPEG, FFPROBE, KINDS };
static const char *const kind_name[KINDS] = { "ffmpeg", "ffprobe" };
static const char *const fw_name[KINDS]   = { "FFmpegExec", "FFprobeExec" };
static const int copias[KINDS]            = { FFEXEC_COPIAS_FFMPEG, FFEXEC_COPIAS_FFPROBE };

typedef enum { QUEUED, RUNNING, DONE } State;

struct Run;

typedef struct Slot {
    int kind, number;
    void *handle;
    executar_fn executar;
    restaurar_fn restaurar;
    AVFFExec ctx;
    struct Run *busy;
} Slot;

typedef struct Run {
    uint32_t id;
    int kind;
    int argc;
    char **argv;
    int fd[3];
    State state;
    int canceled;
    int code;
    Slot *slot;
    napi_threadsafe_function tsfn;
    struct Run *next;      /* na fila */
    struct Run *live_next; /* entre as vivas (na fila ou rodando) */
} Run;

static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static Slot slots[KINDS][MAX_COPIAS];
static Run *queue_head[KINDS], *queue_tail[KINDS];
static Run *live;
static uint32_t next_id = 1;
static int ready;

static void setup_once(void)
{
    if (ready)
        return;
    for (int k = 0; k < KINDS; k++)
        for (int i = 0; i < copias[k]; i++) {
            slots[k][i].kind   = k;
            slots[k][i].number = i + 1;
            avpriv_ffexec_init(&slots[k][i].ctx);
        }
    avpriv_ffexec_install_log();
    /* Quem lê uma saída pode ir embora: a escrita falha (EPIPE) e o ffmpeg para. */
    signal(SIGPIPE, SIG_IGN);
    ready = 1;
}

static void unlink_live(Run *r)
{
    for (Run **p = &live; *p; p = &(*p)->live_next)
        if (*p == r) {
            *p = r->live_next;
            return;
        }
}

static void close_fds(Run *r)
{
    for (int i = 0; i < 3; i++)
        if (r->fd[i] >= 0) {
            close(r->fd[i]);
            r->fd[i] = -1;
        }
}

static void write_text(int fd, const char *s)
{
    size_t n = strlen(s);
    while (n > 0) {
        ssize_t w = write(fd, s, n);
        if (w < 0 && errno == EINTR)
            continue;
        if (w <= 0)
            return;
        s += w;
        n -= w;
    }
}

/* Avisa o JavaScript do fim. O Run é liberado lá (call_js), que pode rodar
 * antes mesmo de a chamada voltar: depois dela, nada de r. */
static void finish(Run *r)
{
    napi_threadsafe_function tsfn = r->tsfn;
    napi_call_threadsafe_function(tsfn, r, napi_tsfn_blocking);
    napi_release_threadsafe_function(tsfn, napi_tsfn_release);
}

static void dispatch(int kind);

static void *run_main(void *arg)
{
    Run *r = arg;
    Slot *s = r->slot;
    AVFFExec *e = &s->ctx;
    int code;

    if (!s->handle) {
        char path[128], msg[512];
        snprintf(path, sizeof(path), "@rpath/%s%d.framework/%s%d", fw_name[s->kind], s->number,
                 fw_name[s->kind], s->number);
        s->handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
        if (s->handle) {
            s->executar  = (executar_fn)dlsym(s->handle, "ffexec_copia_executar");
            s->restaurar = (restaurar_fn)dlsym(s->handle, "ffexec_copia_restaurar");
        }
        if (!s->handle || !s->executar || !s->restaurar) {
            snprintf(msg, sizeof(msg), "ffexec: não deu para carregar %s: %s\n", path, dlerror());
            write_text(r->fd[2], msg);
            if (s->handle)
                dlclose(s->handle);
            s->handle = NULL;
            code = 254;
            goto end;
        }
    }

    pthread_mutex_lock(&mu);
    pthread_mutex_lock(&e->lock);
    for (int i = 0; i < 3; i++)
        e->fd[i] = r->fd[i];
    e->out            = fdopen(dup(r->fd[1]), "w");
    e->err            = fdopen(dup(r->fd[2]), "w");
    e->log_level      = AV_LOG_INFO;
    e->print_prefix   = 1;
    e->log_help       = 0;
    e->on_term        = NULL;
    e->cancel_pending = r->canceled;
    e->exit_code      = 0;
    e->jmp            = NULL;
    pthread_mutex_unlock(&e->lock);
    pthread_mutex_unlock(&mu);
    if (e->err)
        setvbuf(e->err, NULL, _IONBF, 0);

    if (!e->out || !e->err) {
        write_text(r->fd[2], "ffexec: não deu para abrir a saída da execução\n");
        code = 254;
    } else {
        code = s->executar(e, r->argc, r->argv);
    }

    /* Daqui em diante a parada não chega mais à cópia. */
    pthread_mutex_lock(&mu);
    r->state = DONE;
    pthread_mutex_unlock(&mu);

    pthread_mutex_lock(&e->lock);
    if (e->out)
        fclose(e->out);
    if (e->err)
        fclose(e->err);
    e->out = e->err = NULL;
    e->fd[0] = e->fd[1] = e->fd[2] = -1;
    e->on_term = NULL;
    e->cancel_pending = 0;
    e->log_help = 0;
    pthread_mutex_unlock(&e->lock);
    s->restaurar();

end:
    r->code = code;
    close_fds(r);
    pthread_mutex_lock(&mu);
    r->state = DONE;
    s->busy = NULL;
    unlink_live(r);
    dispatch(r->kind);
    pthread_mutex_unlock(&mu);
    finish(r);
    return NULL;
}

/* Com mu: começa as execuções da fila que têm cópia livre. */
static void dispatch(int kind)
{
    while (queue_head[kind]) {
        Slot *free_slot = NULL;
        for (int i = 0; i < copias[kind]; i++)
            if (!slots[kind][i].busy) {
                free_slot = &slots[kind][i];
                break;
            }
        if (!free_slot)
            return;
        Run *r = queue_head[kind];
        queue_head[kind] = r->next;
        if (!queue_head[kind])
            queue_tail[kind] = NULL;
        r->next  = NULL;
        r->slot  = free_slot;
        r->state = RUNNING;
        free_slot->busy = r;

        pthread_attr_t attr;
        pthread_t thread;
        pthread_attr_init(&attr);
        pthread_attr_setstacksize(&attr, PILHA);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        int err = pthread_create(&thread, &attr, run_main, r);
        pthread_attr_destroy(&attr);
        if (err) {
            write_text(r->fd[2], "ffexec: não deu para criar a thread da execução\n");
            r->code  = 254;
            r->state = DONE;
            free_slot->busy = NULL;
            close_fds(r);
            unlink_live(r);
            finish(r);
        }
    }
}

/* --- JavaScript ---------------------------------------------------------- */

static void free_run(Run *r)
{
    for (int i = 0; i < r->argc; i++)
        free(r->argv[i]);
    free(r->argv);
    free(r);
}

static void call_js(napi_env env, napi_value cb, void *context, void *data)
{
    Run *r = data;
    (void)context;
    if (env && cb) {
        napi_value undefined, code;
        napi_get_undefined(env, &undefined);
        napi_create_int32(env, r->code, &code);
        napi_call_function(env, undefined, cb, 1, &code, NULL);
    }
    free_run(r);
}

#define CHECK(call)                                                       \
    do {                                                                  \
        if ((call) != napi_ok) {                                          \
            napi_throw_error(env, NULL, "ffexec: falha no N-API: " #call); \
            goto fail;                                                    \
        }                                                                 \
    } while (0)

static char *get_string(napi_env env, napi_value v)
{
    size_t len = 0;
    char *s;
    if (napi_get_value_string_utf8(env, v, NULL, 0, &len) != napi_ok)
        return NULL;
    s = malloc(len + 1);
    if (!s)
        return NULL;
    if (napi_get_value_string_utf8(env, v, s, len + 1, &len) != napi_ok) {
        free(s);
        return NULL;
    }
    if (strlen(s) != len) { /* um NUL no meio: o argumento chegaria cortado */
        free(s);
        return NULL;
    }
    return s;
}

static int make_pipe(int p[2])
{
    if (pipe(p) < 0)
        return -1;
    fcntl(p[0], F_SETFD, FD_CLOEXEC);
    fcntl(p[1], F_SETFD, FD_CLOEXEC);
    return 0;
}

static napi_value set_int(napi_env env, napi_value obj, const char *name, int64_t v)
{
    napi_value n;
    if (napi_create_int64(env, v, &n) != napi_ok || napi_set_named_property(env, obj, name, n) != napi_ok)
        return NULL;
    return obj;
}

/* start(kind, args, { stdin }, onExit) -> { id, stdin, stdout, stderr } */
static napi_value Start(napi_env env, napi_callback_info info)
{
    size_t argc = 4;
    napi_value argv[4], result = NULL, name;
    Run *r = NULL;
    int in_js = -1, out_js = -1, err_js = -1;
    char *kind = NULL;
    uint32_t nargs = 0;
    bool want_stdin = false, is_array = false;
    napi_valuetype t;

    CHECK(napi_get_cb_info(env, info, &argc, argv, NULL, NULL));
    if (argc < 4) {
        napi_throw_type_error(env, NULL, "ffexec.start(kind, args, opções, aoTerminar)");
        return NULL;
    }
    kind = get_string(env, argv[0]);
    int k = !kind ? -1 : !strcmp(kind, "ffmpeg") ? FFMPEG : !strcmp(kind, "ffprobe") ? FFPROBE : -1;
    free(kind);
    if (k < 0) {
        napi_throw_type_error(env, NULL, "ffexec: kind é 'ffmpeg' ou 'ffprobe'");
        return NULL;
    }
    CHECK(napi_is_array(env, argv[1], &is_array));
    CHECK(napi_typeof(env, argv[3], &t));
    if (!is_array || t != napi_function) {
        napi_throw_type_error(env, NULL, "ffexec: args é uma lista e aoTerminar é uma função");
        return NULL;
    }
    CHECK(napi_typeof(env, argv[2], &t));
    if (t == napi_object) {
        napi_value v;
        bool has = false;
        CHECK(napi_has_named_property(env, argv[2], "stdin", &has));
        if (has) {
            CHECK(napi_get_named_property(env, argv[2], "stdin", &v));
            CHECK(napi_coerce_to_bool(env, v, &v));
            CHECK(napi_get_value_bool(env, v, &want_stdin));
        }
    }
    CHECK(napi_get_array_length(env, argv[1], &nargs));

    r = calloc(1, sizeof(*r));
    if (!r)
        goto oom;
    r->kind = k;
    r->fd[0] = r->fd[1] = r->fd[2] = -1;
    int extra = k == FFMPEG ? 2 : 1; /* o nome e, no ffmpeg, o -nostdin */
    r->argv = calloc(nargs + extra + 1, sizeof(char *));
    if (!r->argv)
        goto oom;
    r->argv[r->argc++] = strdup(kind_name[k]);
    if (k == FFMPEG)
        r->argv[r->argc++] = strdup("-nostdin");
    for (int i = 0; i < r->argc; i++)
        if (!r->argv[i])
            goto oom;
    for (uint32_t i = 0; i < nargs; i++) {
        napi_value v;
        CHECK(napi_get_element(env, argv[1], i, &v));
        CHECK(napi_typeof(env, v, &t));
        if (t != napi_string) {
            napi_throw_type_error(env, NULL, "ffexec: cada argumento é um texto sem NUL");
            goto fail;
        }
        char *s = get_string(env, v);
        if (!s) {
            napi_throw_type_error(env, NULL, "ffexec: cada argumento é um texto sem NUL");
            goto fail;
        }
        r->argv[r->argc++] = s;
    }

    int p[2];
    if (make_pipe(p) < 0)
        goto io;
    r->fd[1] = p[1];
    out_js   = p[0];
    if (make_pipe(p) < 0)
        goto io;
    r->fd[2] = p[1];
    err_js   = p[0];
    if (want_stdin) {
        if (make_pipe(p) < 0)
            goto io;
        r->fd[0] = p[0];
        in_js    = p[1];
    } else {
        r->fd[0] = open("/dev/null", O_RDONLY | O_CLOEXEC);
        if (r->fd[0] < 0)
            goto io;
    }

    CHECK(napi_create_string_utf8(env, "ffexec", NAPI_AUTO_LENGTH, &name));
    CHECK(napi_create_threadsafe_function(env, argv[3], NULL, name, 0, 1, NULL, NULL, NULL, call_js, &r->tsfn));

    CHECK(napi_create_object(env, &result));
    pthread_mutex_lock(&mu);
    setup_once();
    r->id = next_id++;
    pthread_mutex_unlock(&mu);
    if (!set_int(env, result, "id", r->id) || !set_int(env, result, "stdin", in_js) ||
        !set_int(env, result, "stdout", out_js) || !set_int(env, result, "stderr", err_js)) {
        napi_release_threadsafe_function(r->tsfn, napi_tsfn_abort);
        napi_throw_error(env, NULL, "ffexec: falha no N-API ao montar o resultado");
        goto fail;
    }

    pthread_mutex_lock(&mu);
    r->state     = QUEUED;
    r->live_next = live;
    live         = r;
    if (queue_tail[k])
        queue_tail[k]->next = r;
    else
        queue_head[k] = r;
    queue_tail[k] = r;
    dispatch(k);
    pthread_mutex_unlock(&mu);
    return result;

io:
    napi_throw_error(env, NULL, strerror(errno));
    goto fail;
oom:
    napi_throw_error(env, NULL, "ffexec: sem memória");
fail:
    if (in_js >= 0)
        close(in_js);
    if (out_js >= 0)
        close(out_js);
    if (err_js >= 0)
        close(err_js);
    if (r) {
        close_fds(r);
        free_run(r);
    }
    return NULL;
}

/* cancel(id) -> true se a execução ainda estava viva */
static napi_value Cancel(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1], result;
    uint32_t id = 0;
    Run *found = NULL, *dequeued = NULL;

    CHECK(napi_get_cb_info(env, info, &argc, argv, NULL, NULL));
    if (argc < 1 || napi_get_value_uint32(env, argv[0], &id) != napi_ok) {
        napi_throw_type_error(env, NULL, "ffexec.cancel(id)");
        return NULL;
    }
    pthread_mutex_lock(&mu);
    for (Run *r = live; r; r = r->live_next)
        if (r->id == id) {
            found = r;
            break;
        }
    if (found) {
        found->canceled = 1;
        if (found->state == QUEUED) {
            int k = found->kind;
            Run *prev = NULL;
            for (Run *q = queue_head[k]; q; prev = q, q = q->next)
                if (q == found) {
                    if (prev)
                        prev->next = q->next;
                    else
                        queue_head[k] = q->next;
                    if (queue_tail[k] == q)
                        queue_tail[k] = prev;
                    break;
                }
            found->state = DONE;
            found->code  = 255;
            close_fds(found);
            unlink_live(found);
            dequeued = found;
        } else if (found->state == RUNNING) {
            avpriv_ffexec_cancel(&found->slot->ctx);
        }
    }
    pthread_mutex_unlock(&mu);
    if (dequeued)
        finish(dequeued);
    CHECK(napi_get_boolean(env, found != NULL, &result));
    return result;
fail:
    return NULL;
}

NAPI_MODULE_INIT(/* napi_env env, napi_value exports */)
{
    napi_value fn, copies, n;
    if (napi_create_function(env, "start", NAPI_AUTO_LENGTH, Start, NULL, &fn) != napi_ok ||
        napi_set_named_property(env, exports, "start", fn) != napi_ok ||
        napi_create_function(env, "cancel", NAPI_AUTO_LENGTH, Cancel, NULL, &fn) != napi_ok ||
        napi_set_named_property(env, exports, "cancel", fn) != napi_ok ||
        napi_create_object(env, &copies) != napi_ok)
        return NULL;
    for (int k = 0; k < KINDS; k++)
        if (napi_create_int32(env, copias[k], &n) != napi_ok ||
            napi_set_named_property(env, copies, kind_name[k], n) != napi_ok)
            return NULL;
    if (napi_set_named_property(env, exports, "copies", copies) != napi_ok)
        return NULL;
    return exports;
}
