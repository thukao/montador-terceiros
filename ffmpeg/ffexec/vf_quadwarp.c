/*
 * quadwarp: os quatro cantos da imagem vão para quatro pontos do quadro (uma
 * homografia), com interpolação bilinear e a borda da imagem repetida fora
 * dela. Este arquivo vai para libavfilter/vf_quadwarp.c no fonte do FFmpeg.
 *
 * É o que o Montador pede ao perspective (GPL, fora do FFmpeg LGPL do
 * iPhone) com sense=destination: o mesmo resultado, pixel a pixel. O
 * inteiro é o centro do pixel; o canto (W, H) da imagem é o ponto (x3, y3).
 * A coordenada na imagem é arredondada para 1/256 de pixel e a interpolação
 * é em inteiros, com arredondamento. Escrito a partir do comportamento
 * medido (o modelo em JS do teste foi comparado com o perspective em
 * centenas de cantos e não diferiu em nenhum pixel), sem o código dele.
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

/* Sem a+b*c fundido: a conta dá o mesmo double que a do modelo em JS. */
#pragma STDC FP_CONTRACT OFF

#include <math.h>

#include "libavutil/common.h"
#include "libavutil/eval.h"
#include "libavutil/opt.h"
#include "libavutil/pixdesc.h"

#include "avfilter.h"
#include "filters.h"
#include "video.h"

static const char *const var_names[] = {
    "W",  ///< largura da imagem
    "H",  ///< altura da imagem
    "in", ///< número do quadro, a partir de 1
    NULL
};

enum { VAR_W, VAR_H, VAR_IN, VAR_NB };

enum { EVAL_INIT, EVAL_FRAME, EVAL_NB };

typedef struct QuadWarpContext {
    const AVClass *class;
    char *expr_str[8];
    AVExpr *expr[8];
    int eval_mode;
    int nb_planes;
    int w, h;
    double var_values[VAR_NB];
    /** Do ponto do quadro para o quadrado unitário (inversa da homografia). */
    double inv[9];
} QuadWarpContext;

typedef struct ThreadData {
    AVFrame *in, *out;
} ThreadData;

#define OFFSET(x) offsetof(QuadWarpContext, x)
#define FLAGS AV_OPT_FLAG_FILTERING_PARAM|AV_OPT_FLAG_VIDEO_PARAM

static const AVOption quadwarp_options[] = {
    { "x0", "x do canto superior esquerdo", OFFSET(expr_str[0]), AV_OPT_TYPE_STRING, { .str = "0" }, 0, 0, .flags = FLAGS },
    { "y0", "y do canto superior esquerdo", OFFSET(expr_str[1]), AV_OPT_TYPE_STRING, { .str = "0" }, 0, 0, .flags = FLAGS },
    { "x1", "x do canto superior direito",  OFFSET(expr_str[2]), AV_OPT_TYPE_STRING, { .str = "W" }, 0, 0, .flags = FLAGS },
    { "y1", "y do canto superior direito",  OFFSET(expr_str[3]), AV_OPT_TYPE_STRING, { .str = "0" }, 0, 0, .flags = FLAGS },
    { "x2", "x do canto inferior esquerdo", OFFSET(expr_str[4]), AV_OPT_TYPE_STRING, { .str = "0" }, 0, 0, .flags = FLAGS },
    { "y2", "y do canto inferior esquerdo", OFFSET(expr_str[5]), AV_OPT_TYPE_STRING, { .str = "H" }, 0, 0, .flags = FLAGS },
    { "x3", "x do canto inferior direito",  OFFSET(expr_str[6]), AV_OPT_TYPE_STRING, { .str = "W" }, 0, 0, .flags = FLAGS },
    { "y3", "y do canto inferior direito",  OFFSET(expr_str[7]), AV_OPT_TYPE_STRING, { .str = "H" }, 0, 0, .flags = FLAGS },
    { "eval", "quando calcular os cantos", OFFSET(eval_mode), AV_OPT_TYPE_INT, { .i64 = EVAL_INIT }, 0, EVAL_NB - 1, .flags = FLAGS, .unit = "eval" },
    { "init",  "uma vez, na configuração", 0, AV_OPT_TYPE_CONST, { .i64 = EVAL_INIT },  0, 0, .flags = FLAGS, .unit = "eval" },
    { "frame", "a cada quadro",            0, AV_OPT_TYPE_CONST, { .i64 = EVAL_FRAME }, 0, 0, .flags = FLAGS, .unit = "eval" },
    { NULL }
};

AVFILTER_DEFINE_CLASS(quadwarp);

/* Planos de 8 bits do mesmo tamanho (sem subamostragem de cor). */
static const enum AVPixelFormat pix_fmts[] = {
    AV_PIX_FMT_GBRAP, AV_PIX_FMT_GBRP, AV_PIX_FMT_YUVA444P, AV_PIX_FMT_YUV444P,
    AV_PIX_FMT_YUVJ444P, AV_PIX_FMT_GRAY8, AV_PIX_FMT_NONE
};

static av_cold int init(AVFilterContext *ctx)
{
    QuadWarpContext *s = ctx->priv;
    int i, ret;

    for (i = 0; i < 8; i++) {
        ret = av_expr_parse(&s->expr[i], s->expr_str[i], var_names, NULL, NULL, NULL, NULL, 0, ctx);
        if (ret < 0) {
            av_log(ctx, AV_LOG_ERROR, "expressão inválida em %s: '%s'\n", quadwarp_options[i].name, s->expr_str[i]);
            return ret;
        }
    }
    return 0;
}

static av_cold void uninit(AVFilterContext *ctx)
{
    QuadWarpContext *s = ctx->priv;
    int i;

    for (i = 0; i < 8; i++) {
        av_expr_free(s->expr[i]);
        s->expr[i] = NULL;
    }
}

/*
 * A homografia do quadrado unitário para os cantos, (0,0) -> (x0,y0),
 * (1,0) -> (x1,y1), (0,1) -> (x2,y2), (1,1) -> (x3,y3), e a inversa dela.
 */
static int calc_matrix(AVFilterContext *ctx)
{
    QuadWarpContext *s = ctx->priv;
    double c[8], x0, y0, x1, y1, x2, y2, x3, y3, sx, sy;
    double a, b, d, e, g = 0, h = 0, A, B, C, det;
    int i;

    for (i = 0; i < 8; i++) {
        c[i] = av_expr_eval(s->expr[i], s->var_values, s);
        if (!isfinite(c[i])) {
            av_log(ctx, AV_LOG_ERROR, "%s não deu um número (%f) no quadro %g\n", quadwarp_options[i].name, c[i], s->var_values[VAR_IN]);
            return AVERROR(EINVAL);
        }
    }
    x0 = c[0]; y0 = c[1]; x1 = c[2]; y1 = c[3];
    x2 = c[4]; y2 = c[5]; x3 = c[6]; y3 = c[7];

    sx = x0 - x1 + x3 - x2;
    sy = y0 - y1 + y3 - y2;
    if (sx != 0 || sy != 0) {
        const double dx1 = x1 - x3, dx2 = x2 - x3, dy1 = y1 - y3, dy2 = y2 - y3;
        det = dx1 * dy2 - dx2 * dy1;
        if (det == 0)
            goto singular;
        g = (sx * dy2 - dx2 * sy) / det;
        h = (dx1 * sy - sx * dy1) / det;
    }
    a = x1 - x0 + g * x1;
    b = x2 - x0 + h * x2;
    d = y1 - y0 + g * y1;
    e = y2 - y0 + h * y2;

    /* A matriz [a b x0; d e y0; g h 1], invertida pela adjunta. */
    A = e * 1 - y0 * h;
    B = -(d * 1 - y0 * g);
    C = d * h - e * g;
    det = a * A + b * B + x0 * C;
    if (det == 0 || !isfinite(det))
        goto singular;
    s->inv[0] = A / det;
    s->inv[1] = -(b * 1 - x0 * h) / det;
    s->inv[2] = (b * y0 - x0 * e) / det;
    s->inv[3] = B / det;
    s->inv[4] = (a * 1 - x0 * g) / det;
    s->inv[5] = -(a * y0 - x0 * d) / det;
    s->inv[6] = C / det;
    s->inv[7] = -(a * h - b * g) / det;
    s->inv[8] = (a * e - b * d) / det;
    return 0;

singular:
    av_log(ctx, AV_LOG_ERROR, "os cantos não formam um quadrilátero (quadro %g)\n", s->var_values[VAR_IN]);
    return AVERROR(EINVAL);
}

static int config_input(AVFilterLink *inlink)
{
    AVFilterContext *ctx = inlink->dst;
    QuadWarpContext *s = ctx->priv;

    s->nb_planes = av_pix_fmt_count_planes(inlink->format);
    s->w = inlink->w;
    s->h = inlink->h;
    s->var_values[VAR_W] = inlink->w;
    s->var_values[VAR_H] = inlink->h;
    s->var_values[VAR_IN] = 0;
    return s->eval_mode == EVAL_INIT ? calc_matrix(ctx) : 0;
}

static int warp_slice(AVFilterContext *ctx, void *arg, int jobnr, int nb_jobs)
{
    QuadWarpContext *s = ctx->priv;
    ThreadData *td = arg;
    const double *m = s->inv;
    const int w = s->w, h = s->h;
    const int start = (h * jobnr) / nb_jobs, end = (h * (jobnr + 1)) / nb_jobs;
    int x, y, p;

    for (y = start; y < end; y++) {
        for (x = 0; x < w; x++) {
            const double den = m[6] * x + m[7] * y + m[8];
            double u = ((m[0] * x + m[1] * y + m[2]) / den) * w * 256 + 0.5;
            double v = ((m[3] * x + m[4] * y + m[5]) / den) * h * 256 + 0.5;
            int U, V, fx, fy, ix, iy, l, r, t, bo;

            /* Fora da imagem a borda se repete: limitar aqui não muda o
             * pixel e cabe no int (o NaN vai para a borda também). */
            u = u >= -256 ? FFMIN(u, w * 256.0) : -256;
            v = v >= -256 ? FFMIN(v, h * 256.0) : -256;
            U = (int)floor(u) + 256;
            V = (int)floor(v) + 256;
            fx = U & 255;
            fy = V & 255;
            ix = (U >> 8) - 1;
            iy = (V >> 8) - 1;
            l  = av_clip(ix,     0, w - 1);
            r  = av_clip(ix + 1, 0, w - 1);
            t  = av_clip(iy,     0, h - 1);
            bo = av_clip(iy + 1, 0, h - 1);
            for (p = 0; p < s->nb_planes; p++) {
                const uint8_t *src = td->in->data[p];
                const ptrdiff_t ls = td->in->linesize[p];
                const int top = src[t  * ls + l] * (256 - fx) + src[t  * ls + r] * fx;
                const int bot = src[bo * ls + l] * (256 - fx) + src[bo * ls + r] * fx;
                td->out->data[p][y * td->out->linesize[p] + x] = (top * (256 - fy) + bot * fy + (1 << 15)) >> 16;
            }
        }
    }
    return 0;
}

static int filter_frame(AVFilterLink *inlink, AVFrame *in)
{
    AVFilterContext *ctx = inlink->dst;
    FilterLink *inl = ff_filter_link(inlink);
    AVFilterLink *outlink = ctx->outputs[0];
    QuadWarpContext *s = ctx->priv;
    ThreadData td;
    AVFrame *out;
    int ret;

    if (s->eval_mode == EVAL_FRAME) {
        /* Durante o filter_frame, frame_count_out é o de antes deste quadro. */
        s->var_values[VAR_IN] = inl->frame_count_out + 1;
        if ((ret = calc_matrix(ctx)) < 0) {
            av_frame_free(&in);
            return ret;
        }
    }
    out = ff_get_video_buffer(outlink, outlink->w, outlink->h);
    if (!out) {
        av_frame_free(&in);
        return AVERROR(ENOMEM);
    }
    av_frame_copy_props(out, in);
    td.in = in;
    td.out = out;
    ff_filter_execute(ctx, warp_slice, &td, NULL, FFMIN(s->h, ff_filter_get_nb_threads(ctx)));
    av_frame_free(&in);
    return ff_filter_frame(outlink, out);
}

static const AVFilterPad quadwarp_inputs[] = {
    {
        .name         = "default",
        .type         = AVMEDIA_TYPE_VIDEO,
        .config_props = config_input,
        .filter_frame = filter_frame,
    },
};

const FFFilter ff_vf_quadwarp = {
    .p.name        = "quadwarp",
    .p.description = NULL_IF_CONFIG_SMALL("Leva os quatro cantos da imagem para quatro pontos (homografia)."),
    .p.priv_class  = &quadwarp_class,
    .p.flags       = AVFILTER_FLAG_SUPPORT_TIMELINE_GENERIC | AVFILTER_FLAG_SLICE_THREADS,
    .priv_size     = sizeof(QuadWarpContext),
    .init          = init,
    .uninit        = uninit,
    FILTER_INPUTS(quadwarp_inputs),
    FILTER_OUTPUTS(ff_video_default_filterpad),
    FILTER_PIXFMTS_ARRAY(pix_fmts),
};
