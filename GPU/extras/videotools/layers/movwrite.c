/*
 * movwrite.c - write QuickTime MOV files for two-layer HEVC streams.
 *
 * Alpha mode (Apple HEVC with Alpha Interoperability Profile):
 *   ftyp 'qt  ' + minor brand 'muxa', sample entry 'hvc1', one hvcC with
 *   grouped arrays: VPS (with auxiliary layer extension), two SPS (base and
 *   alpha), two PPS, and the alpha_channel_info SEI (payload type 165);
 *   colr with the colour the SPS states.
 *
 * Stereo mode (Apple HEVC Stereo Video Profile + spatial boxes):
 *   ftyp 'qt  ', sample entry 'hvc1'; hvcC with grouped arrays for VPS,
 *   base SPS/PPS and the three_dimensional_reference_displays_info SEI
 *   (payload type 176); lhvC with its own 6-byte record header (ISO/IEC
 *   14496-15 LHEVCDecoderConfigurationRecord) and grouped arrays for
 *   SPS1/PPS1; colr with the colour the SPS states; vexu
 *   (eyes/stri/hero/cams/blin/cmfy/dadj and proj/prji 'rect'); hfov with
 *   the horizontal field of view in thousandths of a degree.
 *
 * Library entry points:
 *   int mov_write_alpha(const char *in_hevc, const char *out_mov, int fps,
 *                       const int colour[3]);
 *   int mov_write_stereo(const char *in_hevc, const char *out_mov, int fps,
 *                        int baseline_um, int dadj, int hfov_millideg,
 *                        const int colour[3]);
 *
 * Standalone:
 *   movwrite alpha  in.hevc out.mov [--fps=12] [--colour=p,t,m]
 *   movwrite stereo in.hevc out.mov [--fps=24] [--baseline=um] [--dadj=val]
 *                                    [--hfov=millideg] [--colour=p,t,m]
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

static void die(const char *m)
{
    fprintf(stderr, "movwrite: %s\n", m);
    exit(1);
}

typedef struct { uint8_t *d; size_t n; int type, layer; } nal_t;

static int nal_is_vcl(int t) { return t <= 31; }

static nal_t *read_annexb(const char *path, size_t *count)
{
    FILE *f = fopen(path, "rb");
    if (!f) die("cannot open input");
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    rewind(f);
    uint8_t *buf = malloc((size_t)sz + 1);
    if (!buf || fread(buf, 1, (size_t)sz, f) != (size_t)sz) die("read error");
    fclose(f);
    size_t cap = 256, n = 0;
    nal_t *v = malloc(cap * sizeof(nal_t));
    size_t i = 0, start = 0;
    int have = 0;
    while (i + 3 <= (size_t)sz) {
        if (buf[i] == 0 && buf[i+1] == 0 && buf[i+2] == 1) {
            if (have) {
                size_t len = i - start;
                while (len && buf[start + len - 1] == 0) len--;
                if (len >= 2) {
                    if (n == cap) { cap *= 2; v = realloc(v, cap * sizeof(nal_t)); }
                    v[n].d = buf + start;
                    v[n].n = len;
                    v[n].type = (v[n].d[0] >> 1) & 0x3F;
                    v[n].layer = ((v[n].d[0] & 1) << 5) | (v[n].d[1] >> 3);
                    n++;
                }
            }
            start = i + 3; have = 1; i += 3;
        } else i++;
    }
    if (have) {
        size_t len = (size_t)sz - start;
        while (len && buf[start + len - 1] == 0) len--;
        if (len >= 2) {
            if (n == cap) { cap++; v = realloc(v, cap * sizeof(nal_t)); }
            v[n].d = buf + start;
            v[n].n = len;
            v[n].type = (v[n].d[0] >> 1) & 0x3F;
            v[n].layer = ((v[n].d[0] & 1) << 5) | (v[n].d[1] >> 3);
            n++;
        }
    }
    *count = n;
    return v;
}

/* ---------- buffers and boxes ---------- */
typedef struct { uint8_t *d; size_t n, cap; } buf_t;
static buf_t buf_new(void)
{
    buf_t b;
    b.cap = 4096;
    b.n = 0;
    b.d = malloc(b.cap);
    return b;
}
static void buf_need(buf_t *b, size_t k)
{
    while (b->n + k > b->cap) {
        b->cap *= 2;
        b->d = realloc(b->d, b->cap);
    }
}
static void put8(buf_t *b, uint8_t v) { buf_need(b, 1); b->d[b->n++] = v; }
static void put16(buf_t *b, uint16_t v) { put8(b, v >> 8); put8(b, v); }
static void put32(buf_t *b, uint32_t v) { put16(b, (uint16_t)(v >> 16)); put16(b, (uint16_t)v); }
static void puttag(buf_t *b, const char *t) { for (int i = 0; i < 4; i++) put8(b, (uint8_t)t[i]); }
static void putbuf(buf_t *b, const uint8_t *d, size_t n) { buf_need(b, n); memcpy(b->d + b->n, d, n); b->n += n; }
static void box(buf_t *out, const char *type, const buf_t *p)
{
    put32(out, (uint32_t)(p->n + 8));
    puttag(out, type);
    if (p->n) putbuf(out, p->d, p->n);
}
static void fullbox(buf_t *out, const char *t, int ver, uint32_t flags, const buf_t *p)
{
    buf_t q = buf_new();
    put8(&q, (uint8_t)ver);
    put8(&q, (uint8_t)(flags >> 16));
    put8(&q, (uint8_t)(flags >> 8));
    put8(&q, (uint8_t)flags);
    if (p->n) putbuf(&q, p->d, p->n);
    box(out, t, &q);
    free(q.d);
}

/* ---------- hvcC / lhvC record ---------- */
typedef struct {
    int type;
    int count;
    const nal_t *nal[4];
} group_t;

static void hvc_record(buf_t *rec, const nal_t *vps, const group_t *groups,
                       int ngroups, int lhvc, int chroma, int bd)
{
    uint8_t *r = malloc(vps->n);
    size_t k = 0;
    for (size_t i = 2; i < vps->n; i++) {
        if (vps->d[i-2] == 0 && vps->d[i-1] == 0 && vps->d[i] == 3) continue;
        r[k++] = vps->d[i];
    }
    if (lhvc) {
        /* version, no segmentation limit, unknown parallelism and temporal
           layers, 4-byte lengths: the header CoreMedia writes. */
        put8(rec, 1); put16(rec, 0xF000); put8(rec, 0xFC); put8(rec, 0xC3);
        put8(rec, (uint8_t)ngroups);
    } else {
        put8(rec, 1);
        put8(rec, r[4]);
        putbuf(rec, r + 5, 4);
        put8(rec, (uint8_t)(r[9] & 0xF0));
        put32(rec, 0); put8(rec, 0);
        put8(rec, r[15]);
        put16(rec, 0xF000);
        put8(rec, 0xFC);
        put8(rec, (uint8_t)(0xFC | chroma));
        put8(rec, (uint8_t)(0xF8 | (bd - 8)));
        put8(rec, (uint8_t)(0xF8 | (bd - 8)));
        put16(rec, 0);       /* avgFrameRate: not stated */
        put8(rec, 0x0F);     /* one temporal layer, nested, 4-byte lengths */
        put8(rec, (uint8_t)ngroups);
    }
    free(r);
    for (int g = 0; g < ngroups; g++) {
        /* array_completeness: 1 for parameter sets, 0 for the SEI (ISO/IEC
           14496-15, 'hvc1'). */
        put8(rec, (uint8_t)((groups[g].type == 39 ? 0 : 0x80) | groups[g].type));
        put16(rec, (uint16_t)groups[g].count);
        for (int j = 0; j < groups[g].count; j++) {
            const nal_t *n = groups[g].nal[j];
            put16(rec, (uint16_t)n->n);
            putbuf(rec, n->d, n->n);
        }
    }
}

/* ---------- sample entry ---------- */
static void sample_entry(buf_t *stsd_payload, const char *fourcc, int w, int h,
                         const buf_t *hvcc, const buf_t *lhvc,
                         const int *colour, const buf_t *vexu,
                         int hfov_millideg)
{
    buf_t e = buf_new();
    put32(&e, 0); put16(&e, 0);
    put16(&e, 1);
    put16(&e, 0); put16(&e, 0);
    for (int i = 0; i < 12; i++) put8(&e, 0);
    put16(&e, (uint16_t)w); put16(&e, (uint16_t)h);
    put32(&e, 0x00480000); put32(&e, 0x00480000);
    put32(&e, 0);
    put16(&e, 1);
    for (int i = 0; i < 32; i++) put8(&e, 0);
    put16(&e, 0x0018); put16(&e, 0xFFFF);
    if (hvcc) {
        buf_t t = buf_new();
        putbuf(&t, hvcc->d, hvcc->n);
        box(&e, "hvcC", &t);
        free(t.d);
    }
    if (lhvc) {
        buf_t t = buf_new();
        putbuf(&t, lhvc->d, lhvc->n);
        box(&e, "lhvC", &t);
        free(t.d);
    }
    if (colour) {
        buf_t t = buf_new();
        puttag(&t, "nclc");
        for (int i = 0; i < 3; i++) put16(&t, (uint16_t)colour[i]);
        box(&e, "colr", &t);
        free(t.d);
    }
    if (vexu) {
        buf_t t = buf_new();
        putbuf(&t, vexu->d, vexu->n);
        box(&e, "vexu", &t);
        free(t.d);
    }
    if (hfov_millideg > 0) {
        buf_t t = buf_new();
        put32(&t, (uint32_t)hfov_millideg);
        box(&e, "hfov", &t);
        free(t.d);
    }
    box(stsd_payload, fourcc, &e);
    free(e.d);
}

/* ---------- vexu ---------- */
static buf_t build_vexu(int baseline_um, int dadj)
{
    buf_t blin_p = buf_new();
    put32(&blin_p, (uint32_t)baseline_um);
    buf_t cams_p = buf_new();
    fullbox(&cams_p, "blin", 0, 0, &blin_p);

    buf_t dadj_p = buf_new();
    put32(&dadj_p, (uint32_t)(int32_t)dadj);
    buf_t cmfy_p = buf_new();
    fullbox(&cmfy_p, "dadj", 0, 0, &dadj_p);

    buf_t stri_p = buf_new();
    put8(&stri_p, 0x03);
    buf_t hero_p = buf_new();
    put8(&hero_p, 1);
    buf_t must_s = buf_new();
    puttag(&must_s, "stri");
    buf_t eyes_p = buf_new();
    fullbox(&eyes_p, "must", 0, 0, &must_s);
    fullbox(&eyes_p, "stri", 0, 0, &stri_p);
    fullbox(&eyes_p, "hero", 0, 0, &hero_p);
    box(&eyes_p, "cams", &cams_p);
    box(&eyes_p, "cmfy", &cmfy_p);

    buf_t must_e = buf_new();
    puttag(&must_e, "eyes");
    buf_t vexu_p = buf_new();
    fullbox(&vexu_p, "must", 0, 0, &must_e);
    box(&vexu_p, "eyes", &eyes_p);
    buf_t prji_p = buf_new();
    puttag(&prji_p, "rect");
    buf_t proj_p = buf_new();
    fullbox(&proj_p, "prji", 0, 0, &prji_p);
    box(&vexu_p, "proj", &proj_p);

    free(blin_p.d); free(cams_p.d); free(dadj_p.d); free(cmfy_p.d);
    free(stri_p.d); free(hero_p.d); free(must_s.d); free(eyes_p.d);
    free(must_e.d); free(prji_p.d); free(proj_p.d);
    return vexu_p;
}

static long sps_ue(const uint8_t *r, size_t *bitp)
{
    int z = 0;
    for (;;) {
        int b = (r[*bitp / 8] >> (7 - (*bitp % 8))) & 1;
        (*bitp)++;
        if (b) break;
        z++;
        if (z > 31) die("bad SPS ue");
    }
    long v = 0;
    for (int i = 0; i < z; i++) {
        v = (v << 1) | ((r[*bitp / 8] >> (7 - (*bitp % 8))) & 1);
        (*bitp)++;
    }
    return (1L << z) - 1 + v;
}

static int write_mov(int alpha_mode, const char *in_p, const char *out_p,
                     int fps, int baseline_um, int dadj, int hfov_millideg,
                     const int *colour)
{
    if (fps <= 0 || 600 % fps != 0) die("fps must divide 600");
    size_t nn;
    nal_t *V = read_annexb(in_p, &nn);
    int iv = -1, is0 = -1, ip0 = -1, is1 = -1, ip1 = -1, isei = -1;
    int want_sei = alpha_mode ? 165 : 176;
    for (size_t i = 0; i < nn; i++) {
        if (V[i].type == 32 && V[i].layer == 0 && iv < 0) iv = (int)i;
        if (V[i].type == 33 && V[i].layer == 0 && is0 < 0) is0 = (int)i;
        if (V[i].type == 34 && V[i].layer == 0 && ip0 < 0) ip0 = (int)i;
        if (V[i].type == 33 && V[i].layer == 1 && is1 < 0) is1 = (int)i;
        if (V[i].type == 34 && V[i].layer == 1 && ip1 < 0) ip1 = (int)i;
        if (V[i].type == 39 && V[i].n >= 3 && V[i].d[2] == want_sei && isei < 0)
            isei = (int)i;
    }
    if (iv < 0 || is0 < 0 || ip0 < 0 || is1 < 0 || ip1 < 0)
        die("missing parameter sets for both layers");
    /* Both profiles require their message in hvcC; for stereo, readers map the
       layers to the eyes from it alone. */
    if (isei < 0)
        die(alpha_mode ? "missing alpha channel SEI (payload type 165)"
                       : "missing 3D reference displays SEI (payload type 176)");

    /* Dimensions from SPS0 (skip NAL header and EPB). */
    uint8_t *r = malloc(V[is0].n);
    size_t k = 0;
    for (size_t i = 2; i < V[is0].n; i++) {
        if (V[is0].d[i-2] == 0 && V[is0].d[i-1] == 0 && V[is0].d[i] == 3) continue;
        r[k++] = V[is0].d[i];
    }
    size_t bitp = 8 + 96;
    long sps_id = sps_ue(r, &bitp);
    long chroma = sps_ue(r, &bitp);
    long w = sps_ue(r, &bitp);
    long h = sps_ue(r, &bitp);
    (void)sps_id;
    int disp_w = (int)w, disp_h = (int)h;
    int conf = (int)((r[bitp / 8] >> (7 - (bitp % 8))) & 1);
    bitp++;
    if (conf) {
        long l = sps_ue(r, &bitp), rr = sps_ue(r, &bitp);
        long t = sps_ue(r, &bitp), b = sps_ue(r, &bitp);
        int sub = (chroma == 1 || chroma == 2) ? 2 : 1;
        disp_w = (int)(w - sub * (l + rr));
        disp_h = (int)(h - sub * (t + b));
    }
    free(r);

    int bd = 8;
    int nframes = 0;
    for (size_t i = 0; i < nn; i++)
        if (nal_is_vcl(V[i].type) && V[i].layer == 0) nframes++;

    /* Samples: one access unit = base slice + layer 1 slice. */
    buf_t mdat = buf_new();
    size_t *sizes = malloc((nframes ? (size_t)nframes : 1) * sizeof(size_t));
    size_t *keys = malloc((nframes ? (size_t)nframes : 1) * sizeof(size_t));
    int nkeys = 0;
    {
        size_t ib = 0, im = 0, f = 0;
        while (f < (size_t)nframes) {
            buf_t one = buf_new();
            while (ib < nn && !(nal_is_vcl(V[ib].type) && V[ib].layer == 0)) ib++;
            while (im < nn && !(nal_is_vcl(V[im].type) && V[im].layer == 1)) im++;
            if (ib >= nn || im >= nn) { free(one.d); break; }
            if (V[ib].type >= 16 && V[ib].type <= 23) keys[nkeys++] = f + 1;
            put32(&one, (uint32_t)V[ib].n);
            putbuf(&one, V[ib].d, V[ib].n);
            ib++;
            put32(&one, (uint32_t)V[im].n);
            putbuf(&one, V[im].d, V[im].n);
            im++;
            sizes[f++] = one.n;
            putbuf(&mdat, one.d, one.n);
            free(one.d);
        }
        nframes = (int)f;
        if (!nframes) die("no slices");
    }

    /* hvcC and lhvC with arrays grouped by NAL type. */
    buf_t hvcc = buf_new();
    buf_t lhvc = buf_new();
    int have_lhvc = 0;
    if (alpha_mode) {
        group_t g[4];
        g[0].type = 32; g[0].count = 1; g[0].nal[0] = &V[iv];
        g[1].type = 33; g[1].count = 2; g[1].nal[0] = &V[is0]; g[1].nal[1] = &V[is1];
        g[2].type = 34; g[2].count = 2; g[2].nal[0] = &V[ip0]; g[2].nal[1] = &V[ip1];
        g[3].type = 39; g[3].count = 1; g[3].nal[0] = &V[isei];
        hvc_record(&hvcc, &V[iv], g, 4, 0, (int)chroma, bd);
    } else {
        group_t gh[4];
        gh[0].type = 32; gh[0].count = 1; gh[0].nal[0] = &V[iv];
        gh[1].type = 33; gh[1].count = 1; gh[1].nal[0] = &V[is0];
        gh[2].type = 34; gh[2].count = 1; gh[2].nal[0] = &V[ip0];
        gh[3].type = 39; gh[3].count = 1; gh[3].nal[0] = &V[isei];
        hvc_record(&hvcc, &V[iv], gh, 4, 0, (int)chroma, bd);
        group_t gl[2];
        gl[0].type = 33; gl[0].count = 1; gl[0].nal[0] = &V[is1];
        gl[1].type = 34; gl[1].count = 1; gl[1].nal[0] = &V[ip1];
        hvc_record(&lhvc, &V[iv], gl, 2, 1, (int)chroma, bd);
        have_lhvc = 1;
    }

    buf_t vexu;
    int have_vexu = 0;
    if (!alpha_mode) {
        vexu = build_vexu(baseline_um, dadj);
        have_vexu = 1;
    }

    /* ftyp */
    buf_t ftyp = buf_new();
    puttag(&ftyp, "qt  ");
    put32(&ftyp, 0);
    puttag(&ftyp, "qt  ");
    if (alpha_mode) puttag(&ftyp, "muxa");

    /* stsd */
    buf_t stsd_entries = buf_new();
    put32(&stsd_entries, 1);
    sample_entry(&stsd_entries, "hvc1", disp_w, disp_h, &hvcc,
                 have_lhvc ? &lhvc : NULL, colour,
                 have_vexu ? &vexu : NULL,
                 alpha_mode ? 0 : hfov_millideg);

    int timescale = 600;
    int delta = timescale / fps;
    buf_t stts_p = buf_new();
    put32(&stts_p, 1);
    put32(&stts_p, (uint32_t)nframes);
    put32(&stts_p, (uint32_t)delta);
    buf_t stsc_p = buf_new();
    put32(&stsc_p, 1);
    put32(&stsc_p, 1);
    put32(&stsc_p, (uint32_t)nframes);
    put32(&stsc_p, 1);
    buf_t stsz_p = buf_new();
    put32(&stsz_p, 0);
    put32(&stsz_p, (uint32_t)nframes);
    for (int i = 0; i < nframes; i++) put32(&stsz_p, (uint32_t)sizes[i]);
    buf_t stss_p = buf_new();
    if (nkeys > 0) {
        put32(&stss_p, (uint32_t)nkeys);
        for (int i = 0; i < nkeys; i++) put32(&stss_p, (uint32_t)keys[i]);
    }

    size_t ftyp_size = ftyp.n + 8;
    uint32_t mdat_data_off = (uint32_t)(ftyp_size + 8);

    /* moov */
    buf_t moov = buf_new();
    buf_t mvhd_p = buf_new();
    put32(&mvhd_p, 0); put32(&mvhd_p, 0);
    put32(&mvhd_p, (uint32_t)timescale);
    put32(&mvhd_p, (uint32_t)(nframes * delta));
    put32(&mvhd_p, 0x00010000);
    put16(&mvhd_p, 0x0100);
    put16(&mvhd_p, 0); put32(&mvhd_p, 0); put32(&mvhd_p, 0);
    put32(&mvhd_p, 0x00010000); put32(&mvhd_p, 0); put32(&mvhd_p, 0);
    put32(&mvhd_p, 0); put32(&mvhd_p, 0x00010000); put32(&mvhd_p, 0);
    put32(&mvhd_p, 0); put32(&mvhd_p, 0); put32(&mvhd_p, 0x40000000);
    for (int i = 0; i < 6; i++) put32(&mvhd_p, 0);
    put32(&mvhd_p, 2);
    fullbox(&moov, "mvhd", 0, 0, &mvhd_p);

    buf_t trak = buf_new();
    buf_t tkhd_p = buf_new();
    put32(&tkhd_p, 0); put32(&tkhd_p, 0);
    put32(&tkhd_p, 1); put32(&tkhd_p, 0);
    put32(&tkhd_p, (uint32_t)(nframes * delta));
    put32(&tkhd_p, 0); put32(&tkhd_p, 0);
    put16(&tkhd_p, 0); put16(&tkhd_p, 0);
    put16(&tkhd_p, 0); put16(&tkhd_p, 0);
    put32(&tkhd_p, 0x00010000); put32(&tkhd_p, 0); put32(&tkhd_p, 0);
    put32(&tkhd_p, 0); put32(&tkhd_p, 0x00010000); put32(&tkhd_p, 0);
    put32(&tkhd_p, 0); put32(&tkhd_p, 0); put32(&tkhd_p, 0x40000000);
    put32(&tkhd_p, ((uint32_t)disp_w) << 16);
    put32(&tkhd_p, ((uint32_t)disp_h) << 16);
    fullbox(&trak, "tkhd", 0, 3, &tkhd_p);

    buf_t mdia = buf_new();
    buf_t mdhd_p = buf_new();
    put32(&mdhd_p, 0); put32(&mdhd_p, 0);
    put32(&mdhd_p, (uint32_t)timescale);
    put32(&mdhd_p, (uint32_t)(nframes * delta));
    put16(&mdhd_p, 0x55C4); put16(&mdhd_p, 0);
    fullbox(&mdia, "mdhd", 0, 0, &mdhd_p);
    buf_t hdlr_p = buf_new();
    put32(&hdlr_p, 0); puttag(&hdlr_p, "vide");
    for (int i = 0; i < 12; i++) put8(&hdlr_p, 0);
    putbuf(&hdlr_p, (const uint8_t *)"VideoHandler", 13);
    fullbox(&mdia, "hdlr", 0, 0, &hdlr_p);

    buf_t minf = buf_new();
    buf_t vmhd_p = buf_new();
    put16(&vmhd_p, 0); put16(&vmhd_p, 0x8000);
    put16(&vmhd_p, 0x8000); put16(&vmhd_p, 0x8000);
    fullbox(&minf, "vmhd", 0, 1, &vmhd_p);

    buf_t dinf = buf_new();
    buf_t urlb = buf_new();
    put32(&urlb, 12); puttag(&urlb, "url ");
    put8(&urlb, 0); put8(&urlb, 0); put8(&urlb, 0); put8(&urlb, 1);
    buf_t dref_p = buf_new();
    put32(&dref_p, 1); putbuf(&dref_p, urlb.d, urlb.n);
    fullbox(&dinf, "dref", 0, 0, &dref_p);
    box(&minf, "dinf", &dinf);

    buf_t stbl = buf_new();
    fullbox(&stbl, "stsd", 0, 0, &stsd_entries);
    fullbox(&stbl, "stts", 0, 0, &stts_p);
    fullbox(&stbl, "stsc", 0, 0, &stsc_p);
    fullbox(&stbl, "stsz", 0, 0, &stsz_p);
    if (nkeys > 0) fullbox(&stbl, "stss", 0, 0, &stss_p);
    buf_t stco_p = buf_new();
    put32(&stco_p, 1); put32(&stco_p, mdat_data_off);
    fullbox(&stbl, "stco", 0, 0, &stco_p);
    box(&minf, "stbl", &stbl);
    box(&mdia, "minf", &minf);
    box(&trak, "mdia", &mdia);
    box(&moov, "trak", &trak);
    buf_t moov_box = buf_new();
    box(&moov_box, "moov", &moov);

    FILE *o = fopen(out_p, "wb");
    if (!o) die("cannot open output");
    buf_t ftypb = buf_new();
    box(&ftypb, "ftyp", &ftyp);
    fwrite(ftypb.d, 1, ftypb.n, o);
    uint8_t mdat_hdr[8];
    uint32_t msz = (uint32_t)(mdat.n + 8);
    mdat_hdr[0] = msz >> 24; mdat_hdr[1] = msz >> 16;
    mdat_hdr[2] = msz >> 8; mdat_hdr[3] = msz;
    mdat_hdr[4] = 'm'; mdat_hdr[5] = 'd'; mdat_hdr[6] = 'a'; mdat_hdr[7] = 't';
    fwrite(mdat_hdr, 1, 8, o);
    fwrite(mdat.d, 1, mdat.n, o);
    fwrite(moov_box.d, 1, moov_box.n, o);
    fclose(o);
    printf("movwrite %s: %s -> %s (%d samples, %dx%d, %d fps)\n",
           alpha_mode ? "alpha" : "stereo", in_p, out_p, nframes,
           disp_w, disp_h, fps);
    return 0;
}

int mov_write_alpha(const char *in_hevc, const char *out_mov, int fps,
                    const int colour[3])
{
    return write_mov(1, in_hevc, out_mov, fps, 0, 0, 0, colour);
}

int mov_write_stereo(const char *in_hevc, const char *out_mov, int fps,
                     int baseline_um, int dadj, int hfov_millideg,
                     const int colour[3])
{
    return write_mov(0, in_hevc, out_mov, fps, baseline_um, dadj,
                     hfov_millideg, colour);
}

#ifndef VCNLAYERS_LIB
int main(int argc, char **argv)
{
    if (argc < 4) {
        fprintf(stderr, "usage: movwrite alpha|stereo in.hevc out.mov "
                        "[--fps=N] [--baseline=um] [--dadj=val] [--hfov=millideg] [--colour=p,t,m]\n");
        return 2;
    }
    int alpha_mode = !strcmp(argv[1], "alpha");
    const char *in_p = argv[2], *out_p = argv[3];
    int fps = alpha_mode ? 12 : 24;
    int baseline_um = 64000, dadj = 200, hfov_millideg = 90000;
    int colour[3] = {1, 1, 1};
    for (int i = 4; i < argc; i++) {
        if (!strncmp(argv[i], "--fps=", 6)) fps = atoi(argv[i] + 6);
        else if (!strncmp(argv[i], "--baseline=", 11)) baseline_um = atoi(argv[i] + 11);
        else if (!strncmp(argv[i], "--dadj=", 7)) dadj = atoi(argv[i] + 7);
        else if (!strncmp(argv[i], "--hfov=", 7)) hfov_millideg = atoi(argv[i] + 7);
        else if (!strncmp(argv[i], "--colour=", 9)) {
            if (sscanf(argv[i] + 9, "%d,%d,%d", &colour[0], &colour[1],
                       &colour[2]) != 3)
                die("--colour needs primaries,transfer,matrix");
        }
        else die("unknown option");
    }
    return alpha_mode ? mov_write_alpha(in_p, out_p, fps, colour)
                      : mov_write_stereo(in_p, out_p, fps, baseline_um,
                                         dadj, hfov_millideg, colour);
}
#endif
