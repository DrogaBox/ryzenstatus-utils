/*
 * layerjoin.c - join two single-layer HEVC elementary streams into one
 * two-layer HEVC stream: Apple HEVC with alpha (auxiliary layer, AuxId 1) or
 * MV-HEVC stereo (simulcast, no inter-layer prediction).
 *
 * Modes when built standalone:
 *   layerjoin alpha     color.hevc alpha.hevc out.hevc
 *   layerjoin simulcast left.hevc right.hevc out.hevc [--dep]
 *   layerjoin join      base.hevc mv.hevc out.hevc
 *   layerjoin split     in.hevc out_base.hevc out_l1.hevc
 *
 * Build with -DVCNLAYERS_LIB to use join_alpha_streams(),
 * join_stereo_streams() and split_layers() from another program.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

static void die(const char *m) { fprintf(stderr, "layerjoin: %s\n", m); exit(1); }


typedef struct { uint8_t *d; size_t n; int type, layer; } nal_t;


static int nal_is_vcl(int t) { return t <= 31; }

static uint8_t *slurp(const char *p, size_t *n)
{
    FILE *f = fopen(p, "rb");
    if (!f) { fprintf(stderr, "layerjoin: cannot open %s\n", p); exit(1); }
    fseek(f, 0, SEEK_END); long sz = ftell(f); rewind(f);
    uint8_t *b = malloc(sz);
    if (!b || fread(b, 1, sz, f) != (size_t)sz) die("read error");
    fclose(f);
    *n = (size_t)sz;
    return b;
}


static nal_t *read_annexb(const char *path, size_t *count)
{
    size_t sz;
    uint8_t *buf = slurp(path, &sz);
    size_t cap = 256, n = 0;
    nal_t *v = malloc(cap * sizeof(nal_t));
    size_t i = 0, start = 0;
    int have = 0;
    while (i + 3 <= sz) {
        if (buf[i] == 0 && buf[i+1] == 0 && buf[i+2] == 1) {
            if (have) { 
                if (n == cap) { cap *= 2; v = realloc(v, cap * sizeof(nal_t)); }
                v[n].d = buf + start;
                v[n].n = i - start;
                while (v[n].n && v[n].d[v[n].n-1] == 0) v[n].n--; 
                v[n].type = (v[n].d[0] >> 1) & 0x3F;
                v[n].layer = ((v[n].d[0] & 1) << 5) | (v[n].d[1] >> 3);
                n++;
            }
            start = i + 3; have = 1; i += 3;
        } else i++;
    }
    if (have) {
        if (n == cap) { cap++; v = realloc(v, cap * sizeof(nal_t)); }
        v[n].d = buf + start;
        v[n].n = sz - start;
        while (v[n].n && v[n].d[v[n].n-1] == 0) v[n].n--;
        if (v[n].n >= 2) {
            v[n].type = (v[n].d[0] >> 1) & 0x3F;
            v[n].layer = ((v[n].d[0] & 1) << 5) | (v[n].d[1] >> 3);
            n++;
        }
    }
    *count = n;
    return v;
}

static void write_sc(FILE *o, int irap)
{
    if (irap) fwrite("\0\0\0\1", 1, 4, o);
    else fwrite("\0\0\1", 1, 3, o);
}

static void put_nal(FILE *o, const nal_t *x, int first_of_stream)
{
    int irap = x->type >= 16 && x->type <= 23;
    write_sc(o, first_of_stream || irap);
    fwrite(x->d, 1, x->n, o);
}


typedef struct { const uint8_t *d; size_t n; size_t bp; int b; } br_t;
static int rb(br_t *r)
{
    if (r->bp >= r->n) return 0; 
    int v = (r->d[r->bp] >> (7 - r->b)) & 1;
    if (++r->b == 8) { r->b = 0; r->bp++; }
    return v;
}
static uint64_t ru(br_t *r, int n) { uint64_t v = 0; for (int i = 0; i < n; i++) v = (v << 1) | (uint64_t)rb(r); return v; }
static int64_t rue(br_t *r)
{
    int z = 0;
    while (rb(r) == 0 && z < 32) z++;
    if (z >= 32) return -1;
    int64_t v = 0;
    for (int i = 0; i < z; i++) v = (v << 1) | rb(r);
    return (1LL << z) - 1 + v;
}
static int clog2(int x) { int b = 0; while ((1 << b) < x) b++; return b; } 

typedef struct { uint8_t *d; size_t cap, n; int b; } bw_t; 
static void bput(bw_t *w, uint64_t v, int n)
{
    for (int i = n - 1; i >= 0; i--) {
        if (w->n + 1 >= w->cap) { w->cap *= 2; w->d = realloc(w->d, w->cap); }
        w->d[w->n] |= ((v >> i) & 1) << (7 - w->b);
        if (++w->b == 8) { w->b = 0; w->n++; w->d[w->n] = 0; }
    }
}
static void bwe(bw_t *w, int64_t v) 
{
    int64_t x = v + 1;
    int bits = 0;
    while ((x >> bits) > 1) bits++; 
    for (int i = 0; i < bits; i++) bput(w, 0, 1);
    bput(w, (uint64_t)x, bits + 1);
}
static void bwinit(bw_t *w) { w->cap = 4096; w->d = calloc(w->cap, 1); w->n = 0; w->b = 0; w->d[0] = 0; }
static size_t bwnbits(const bw_t *w) { return w->n * 8 + w->b; }


static uint8_t *to_rbsp(const uint8_t *d, size_t n, size_t *rn)
{
    uint8_t *b = malloc(n);
    size_t k = 0;
    for (size_t i = 2; i < n; i++) {
        if (i >= 2 && d[i-2] == 0 && d[i-1] == 0 && d[i] == 3) continue;
        b[k++] = d[i];
    }
    *rn = k;
    return b;
}


static nal_t from_rbsp(int type, int layer, const uint8_t *rbsp, size_t rn)
{
    uint8_t hdr[2];
    hdr[0] = (uint8_t)((type << 1) | 0); 
    hdr[0] |= (layer >> 5) & 1;
    hdr[1] = (uint8_t)(((layer & 0x1F) << 3) | 1); 
    uint8_t *out = malloc(rn + rn / 2 + 16);
    size_t k = 0;
    out[k++] = hdr[0]; out[k++] = hdr[1];
    int zeros = 0;
    for (size_t i = 0; i < rn; i++) {
        out[k++] = rbsp[i];
        if (rbsp[i] == 0) zeros++; else zeros = 0;
        if (zeros == 2 && (i + 1 >= rn || rbsp[i+1] <= 3)) {
            
            out[k++] = 3;
            zeros = 0;
        }
    }
    nal_t x = { out, k, type, layer };
    return x;
}


static void ptl_read(br_t *r, int present, int max_sub_minus1, int *idc_out, int *level_out)
{
    if (present) {
        ru(r, 2); ru(r, 1);
        int idc = (int)ru(r, 5);
        ru(r, 32); 
        ru(r, 4);  
        ru(r, 43); rb(r); 
        if (idc_out) *idc_out = idc;
    }
    int lv = (int)ru(r, 8);
    if (level_out) *level_out = lv;
    for (int i = 0; i < max_sub_minus1; i++) { rb(r); rb(r); }
    if (max_sub_minus1 > 0) ru(r, 2 * (8 - max_sub_minus1));
}


typedef struct {
    int vps_id;
    int max_layers;      
    int max_sub;         
    int nesting;
    int idc, level;      
    int soi;             
    int64_t dpb_minus1, reorder, latency; 
    uint8_t ptl[12];     /* general_profile_tier_level, 96 bits, as coded */
} vpsbody_t;

static vpsbody_t vps_parse(const nal_t *v)
{
    size_t rn; uint8_t *r = to_rbsp(v->d, v->n, &rn);
    br_t b = { r, rn, 0, 0 };
    vpsbody_t t;
    memset(&t, 0, sizeof(t));
    t.vps_id = (int)ru(&b, 4);
    ru(&b, 1); ru(&b, 1); 
    t.max_layers = (int)ru(&b, 6) + 1;
    t.max_sub = (int)ru(&b, 3);
    t.nesting = (int)rb(&b);
    ru(&b, 16);
    br_t raw = b;
    for (size_t i = 0; i < sizeof(t.ptl); i++) t.ptl[i] = (uint8_t)ru(&raw, 8);
    ptl_read(&b, 1, t.max_sub, &t.idc, &t.level);
    t.soi = (int)rb(&b);
    
    if (t.max_sub != 0) die("VPS temporal sub-layers not supported");
    t.dpb_minus1 = rue(&b);
    t.reorder = rue(&b);
    t.latency = rue(&b);
    free(r);
    return t;
}


typedef struct {
    int is_aux;          
    int dep10;           
    int w, h, chroma, bd;
    int idc, level;      
    int conf[4];         /* conformance window offsets, stereo rep_format */
} vpsext_t;

/*
 * profile_tier_level() of the second eye. Multiview Main (H.265 G.11.1.1):
 * profile 6 and compatibility flag 6, the 12/10/8-bit, 4:2:2, 4:2:0 and
 * lower-bit-rate constraint flags set. The source flags (progressive,
 * interlaced, non-packed, frame-only) and the level stay as encoded.
 */
static void put_multiview_ptl(bw_t *w, const uint8_t *base_ptl)
{
    bput(w, base_ptl[0] >> 5, 3);        /* profile_space, tier */
    bput(w, 6, 5);
    bput(w, 1u << (31 - 6), 32);
    bput(w, base_ptl[5] >> 4, 4);
    bput(w, 0x1F, 5);                    /* max 12/10/8 bit, 4:2:2, 4:2:0 */
    bput(w, 0, 3);                       /* monochrome, intra, one picture */
    bput(w, 1, 1);                       /* lower bit rate */
    bput(w, 0, 35);
    bput(w, base_ptl[11], 8);
}

static uint8_t *vps_build(const nal_t *base_vps, const vpsext_t *e, size_t *out_n)
{
    vpsbody_t t = vps_parse(base_vps);
    bw_t w; bwinit(&w);
    bput(&w, t.vps_id, 4);
    bput(&w, 1, 1);  
    bput(&w, 1, 1);  
    bput(&w, 2 - 1, 6); 
    bput(&w, t.max_sub, 3);
    bput(&w, t.nesting, 1);
    bput(&w, 0xffff, 16);
    
    if (e && !e->is_aux) {
        for (size_t i = 0; i < sizeof(t.ptl); i++) bput(&w, t.ptl[i], 8);
    } else {
        bput(&w, 0, 2);           
        bput(&w, 0, 1);           
        bput(&w, e ? e->idc : 1, 5);  
        bput(&w, 0x60000000, 32); 
        bput(&w, 1, 1);           
        bput(&w, 0, 1);           
        bput(&w, 0, 1);           
        bput(&w, 1, 1);           
        bput(&w, 0, 43); bput(&w, 0, 1); 
        bput(&w, (e && e->level) ? e->level : t.level, 8); 
    }
    bput(&w, 1, 1);           
    bwe(&w, t.dpb_minus1);
    bwe(&w, t.reorder);
    bwe(&w, t.latency);
    bput(&w, 1, 6);           
    bwe(&w, 1);               
    bput(&w, 1, 1);           
    bput(&w, 1, 1);           
    bput(&w, 0, 1);           
    bput(&w, 1, 1);           
    
    while (bwnbits(&w) % 8) bput(&w, 1, 1);
    
    bput(&w, (e && e->level) ? e->level : t.level, 8); 
    bput(&w, 0, 1);           
    
    if (e && e->is_aux) {
        
        for (int i = 0; i < 16; i++) bput(&w, (i == 2 || i == 3), 1);
        bput(&w, 1 - 1, 3); 
        bput(&w, 1 - 1, 3); 
        bput(&w, 1, 1);     
        bput(&w, 1, 6);     
        bput(&w, 1, 1);     
        bput(&w, 1, 1);     
        bput(&w, 0, 4);     
        bput(&w, 0, 1);     
        bwe(&w, 0);         
        bput(&w, 0, 1);     
        bput(&w, 0, 1);     
        bput(&w, 0, 1);     
        bwe(&w, 2);         
        bput(&w, 1, 1);     
        bput(&w, 0, 2); bput(&w, 0, 1); bput(&w, 1, 5); 
        bput(&w, 0x60000000, 32);
        bput(&w, 1, 1); bput(&w, 0, 1); bput(&w, 0, 1); bput(&w, 1, 1);
        bput(&w, 0, 43); bput(&w, 0, 1);
        bput(&w, (e && e->level) ? e->level : t.level, 8);
        bwe(&w, 0);         
        bput(&w, 0, 2);     
        bput(&w, 1, 2);     
        bput(&w, 2, 2);     
        bwe(&w, 0);         
        bput(&w, e->w, 16); bput(&w, e->h, 16);
        bput(&w, 1, 1);     
        bput(&w, e->chroma, 2);
        bput(&w, e->bd - 8, 4); bput(&w, e->bd - 8, 4);
        bput(&w, 0, 1);     
        bput(&w, 1, 1);     
        bput(&w, 0, 1);     
        bput(&w, 1, 1);     
        bput(&w, 0, 1);     
        bwe(&w, t.dpb_minus1); bwe(&w, t.reorder); bwe(&w, t.latency);
        bwe(&w, t.dpb_minus1); bwe(&w, t.reorder); bwe(&w, t.latency);
        bwe(&w, 0);         
        bput(&w, 0, 1);     
        bwe(&w, 0);         
        bput(&w, 0, 1);     
        bput(&w, 0, 1);     
    } else {
        /* MV-HEVC stereo, H.265 F.7.3.2.1.1. An independent second layer
           (dep 0) carries two syntax elements a dependent one does not:
           num_add_layer_sets and poc_lsb_not_present_flag. */
        int dep = e ? e->dep10 : 1;
        for (int i = 0; i < 16; i++) bput(&w, (i == 1), 1); /* ViewOrderIdx */
        bput(&w, 0, 3);     /* dimension_id_len_minus1 */
        bput(&w, 1, 1);     /* vps_nuh_layer_id_present_flag */
        bput(&w, 1, 6);     /* layer_id_in_nuh[1] */
        bput(&w, 1, 1);     /* dimension_id[1][0] */
        bput(&w, 1, 4);     /* view_id_len */
        bput(&w, 0, 1);     /* view_id_val[0], left */
        bput(&w, 1, 1);     /* view_id_val[1], right */
        bput(&w, (uint64_t)dep, 1); /* direct_dependency_flag[1][0] */
        if (!dep) bwe(&w, 0);       /* num_add_layer_sets */
        bput(&w, 0, 1);     /* vps_sub_layers_max_minus1_present_flag */
        bput(&w, 0, 1);     /* max_tid_ref_present_flag */
        bput(&w, 1, 1);     /* default_ref_layers_active_flag */
        bwe(&w, 2);         /* vps_num_profile_tier_level_minus1 */
        bput(&w, 1, 1);     /* vps_profile_present_flag[2] */
        put_multiview_ptl(&w, t.ptl);
        bwe(&w, 0);         /* num_add_olss */
        bput(&w, 0, 2);     /* default_output_layer_idc: output both */
        bput(&w, 1, 2);     /* profile_tier_level_idx[1][0] */
        bput(&w, 2, 2);     /* profile_tier_level_idx[1][1] */
        bwe(&w, 0);         /* vps_num_rep_formats_minus1 */
        bput(&w, e->w, 16); bput(&w, e->h, 16);
        bput(&w, 1, 1);     /* chroma_and_bit_depth_vps_present_flag */
        bput(&w, e->chroma, 2);
        bput(&w, e->bd - 8, 4); bput(&w, e->bd - 8, 4);
        int crop = e->conf[0] || e->conf[1] || e->conf[2] || e->conf[3];
        bput(&w, (uint64_t)crop, 1); /* conformance_window_vps_flag */
        if (crop) for (int i = 0; i < 4; i++) bwe(&w, e->conf[i]);
        bput(&w, 1, 1);     /* max_one_active_ref_layer_flag */
        bput(&w, 0, 1);     /* vps_poc_lsb_aligned_flag */
        if (!dep) bput(&w, 0, 1);    /* poc_lsb_not_present_flag[1] */
        bput(&w, 0, 1);     /* sub_layer_flag_info_present_flag */
        bwe(&w, t.dpb_minus1); bwe(&w, t.dpb_minus1); /* one per layer */
        bwe(&w, t.reorder); bwe(&w, t.latency);       /* one per set */
        bwe(&w, 0);         /* direct_dep_type_len_minus2 */
        bput(&w, (uint64_t)dep, 1); /* direct_dependency_all_layers_flag */
        if (dep) bput(&w, 2, 2);    /* sample and motion prediction */
        bwe(&w, 0);         /* vps_non_vui_extension_length */
        bput(&w, 0, 1);     /* vps_vui_present_flag */
        bput(&w, 0, 1);     /* vps_extension2_flag */
    }
    
    bput(&w, 1, 1);
    while (bwnbits(&w) % 8) bput(&w, 0, 1);
    size_t rn = w.n + (w.b ? 1 : 0);
    nal_t x = from_rbsp(32, 0, w.d, rn);
    free(w.d);
    uint8_t *out = x.d;
    *out_n = x.n;
    return out;
}


typedef struct {
    int log2_poc_lsb, chroma_format, sao, temporal_mvp, nb_st_rps;
    int st_rps_numdelta[64]; 
    int long_term, separate_colour_plane;
    int mvrc; 
} spsinfo_t;

typedef struct {
    int output_flag, extra_bits, cabac_init_present;
    int l0, l1;              
    int weighted_pred, weighted_bipred;
    int chroma_offsets, chroma_qp_list, deblock_ctrl, deblock_override_en, seq_loop_filter;
    int tiles, wpp, she_ext, lists_mod;
} ppsinfo_t;


static int rps_parse(br_t *b, const spsinfo_t *s, int rps_idx, int is_slice)
{
    int predict = 0;
    if (is_slice && s->nb_st_rps > 0) predict = (int)rb(b);
    else if (!is_slice && rps_idx != 0) predict = (int)rb(b);
    if (predict) {
        int ref_idx;
        if (is_slice) {
            int64_t delta_idx = rue(b);
            if (delta_idx < 0 || delta_idx + 1 > s->nb_st_rps) die("invalid RPS delta_idx");
            ref_idx = s->nb_st_rps - (int)delta_idx - 1;
        } else ref_idx = rps_idx - 1;
        if (ref_idx < 0 || ref_idx >= s->nb_st_rps) die("predicted RPS without reference");
        int ref_n = s->st_rps_numdelta[ref_idx];
        rb(b);
        rue(b);
        int count = 0;
        for (int i = 0; i <= ref_n; i++) {
            int used = (int)rb(b);
            int use_delta = used ? 1 : (int)rb(b);
            if (used || use_delta) count++;
        }
        return count;
    }
    int64_t neg = rue(b), pos = rue(b);
    if (neg < 0 || pos < 0 || neg + pos > 64) die("RPS: too many pictures");
    for (int i = 0; i < neg; i++) { rue(b); rb(b); }
    for (int i = 0; i < pos; i++) { rue(b); rb(b); }
    return (int)(neg + pos);
}

static void sps_info(const nal_t *sps, spsinfo_t *o)
{
    memset(o, 0, sizeof(*o));
    size_t rn; uint8_t *r = to_rbsp(sps->d, sps->n, &rn);
    br_t b = { r, rn, 0, 0 };
    ru(&b, 4); 
    int max_sub = (int)ru(&b, 3);
    if (max_sub != 0) die("SPS temporal sub-layers not supported");
    rb(&b);       
    ptl_read(&b, 1, 0, NULL, NULL);
    rue(&b);      
    o->chroma_format = (int)rue(&b);
    if (o->chroma_format == 3) { rue(&b); o->separate_colour_plane = 1; die("4:4:4 not supported"); }
    if (rue(&b) < 0 || rue(&b) < 0) die("bad dimensions"); 
    if (rb(&b)) { rue(&b); rue(&b); rue(&b); rue(&b); } 
    rue(&b); rue(&b); 
    int64_t l = rue(&b);
    if (l < 0 || l + 4 > 16) die("log2_max_poc_lsb");
    o->log2_poc_lsb = (int)l + 4;
    rb(&b); 
    rue(&b); rue(&b); rue(&b);
    rue(&b); rue(&b); 
    rue(&b); rue(&b); 
    rue(&b); rue(&b); 
    if (rb(&b)) { 
        if (rb(&b)) die("scaling list data not supported");
    }
    rb(&b); 
    o->sao = (int)rb(&b);
    if (rb(&b)) die("PCM not supported");
    o->nb_st_rps = (int)rue(&b);
    if (o->nb_st_rps < 0 || o->nb_st_rps > 64) die("bad nb_st_rps");
    for (int i = 0; i < o->nb_st_rps; i++)
        o->st_rps_numdelta[i] = rps_parse(&b, o, i, 0);
    o->long_term = (int)rb(&b);
    if (o->long_term) die("long_term_ref_pics not supported");
    o->temporal_mvp = (int)rb(&b);
    free(r);
}

static void pps_info(const nal_t *pps, ppsinfo_t *o)
{
    memset(o, 0, sizeof(*o));
    size_t rn; uint8_t *r = to_rbsp(pps->d, pps->n, &rn);
    br_t b = { r, rn, 0, 0 };
    rue(&b); rue(&b); 
    rb(&b); 
    o->output_flag = (int)rb(&b);
    o->extra_bits = (int)ru(&b, 3);
    rb(&b); 
    o->cabac_init_present = (int)rb(&b);
    o->l0 = (int)rue(&b) + 1;
    o->l1 = (int)rue(&b) + 1;
    rue(&b); 
    rb(&b); 
    rb(&b); 
    if (rb(&b)) rue(&b); 
    rue(&b); rue(&b); 
    o->chroma_offsets = (int)rb(&b);
    o->weighted_pred = (int)rb(&b);
    o->weighted_bipred = (int)rb(&b);
    rb(&b); 
    o->tiles = (int)rb(&b);
    o->wpp = (int)rb(&b);
    if (o->tiles) die("tiles not supported");
    o->seq_loop_filter = (int)rb(&b);
    o->deblock_ctrl = (int)rb(&b);
    if (o->deblock_ctrl) {
        o->deblock_override_en = (int)rb(&b);
        if (!rb(&b)) { rue(&b); rue(&b); } 
    }
    if (rb(&b)) die("PPS scaling list not supported");
    o->lists_mod = (int)rb(&b);
    if (rue(&b) < 0) die("bad log2_parallel_merge");
    o->she_ext = (int)rb(&b);
    if (rb(&b)) die("pps_extension not supported");
    free(r);
}



static nal_t sps_remap_range(const nal_t *s, int new_layer, int new_id,
                             int full_range, int force_range)
{
    size_t rn; uint8_t *r = to_rbsp(s->d, s->n, &rn);
    br_t b = { r, rn, 0, 0 };
    ru(&b, 4);
    int max_sub = (int)ru(&b, 3);
    if (max_sub != 0) die("SPS max_sub_layers != 1 not supported");
    rb(&b);
    ptl_read(&b, 1, 0, NULL, NULL);
    size_t sps_id_start = b.bp * 8 + b.b;
    rue(&b);
    size_t sps_id_end = b.bp * 8 + b.b;
    int64_t chroma = rue(&b);
    if (chroma == 3) { rb(&b); die("4:4:4 not supported"); }
    rue(&b); rue(&b);
    if (rb(&b)) { rue(&b); rue(&b); rue(&b); rue(&b); }
    rue(&b); rue(&b);
    int64_t l = rue(&b);
    if (l < 0 || l + 4 > 16) die("bad log2_max_poc_lsb");
    rb(&b);
    rue(&b); rue(&b); rue(&b);
    rue(&b); rue(&b);
    rue(&b); rue(&b);
    rue(&b); rue(&b);
    if (rb(&b)) { if (rb(&b)) die("scaling list data not supported"); }
    rb(&b);
    rb(&b);
    if (rb(&b)) {
        ru(&b, 4); ru(&b, 4); rue(&b); rue(&b); rb(&b);
    }
    int nb_st_rps = (int)rue(&b);
    if (nb_st_rps < 0 || nb_st_rps > 64) die("bad nb_st_rps");
    spsinfo_t tmp;
    memset(&tmp, 0, sizeof(tmp));
    tmp.nb_st_rps = nb_st_rps;
    for (int i = 0; i < nb_st_rps; i++)
        tmp.st_rps_numdelta[i] = rps_parse(&b, &tmp, i, 0);
    if (rb(&b)) die("long_term_ref_pics not supported");
    rb(&b);
    rb(&b);
    size_t vui_flag_pos = b.bp * 8 + b.b;
    int vui_present = (int)rb(&b);
    size_t vui_start = b.bp * 8 + b.b;
    size_t vsig_pos = 0;
    int vsig_present = 0;
    if (vui_present) {
        if (rb(&b)) {
            int idc = (int)ru(&b, 8);
            if (idc == 255) { ru(&b, 16); ru(&b, 16); }
        }
        if (rb(&b)) rb(&b);
        vsig_pos = b.bp * 8 + b.b;
        vsig_present = (int)rb(&b);
    }
    bw_t w; bwinit(&w);
    for (size_t i = 0; i < sps_id_start; i++)
        bput(&w, (r[i / 8] >> (7 - (i % 8))) & 1, 1);
    bwe(&w, new_id);
    if (!vui_present) {
        if (!force_range) {
            for (size_t i = sps_id_end; i < rn * 8; i++)
                bput(&w, (r[i / 8] >> (7 - (i % 8))) & 1, 1);
        } else {
            for (size_t i = sps_id_end; i < vui_flag_pos; i++)
                bput(&w, (r[i / 8] >> (7 - (i % 8))) & 1, 1);
            bput(&w, 1, 1);
            bput(&w, 0, 1);
            bput(&w, 0, 1);
            bput(&w, 1, 1);
            bput(&w, 5, 3);
            bput(&w, full_range ? 1 : 0, 1);
            bput(&w, 0, 1);
            bput(&w, 0, 1);
            bput(&w, 0, 1);
            bput(&w, 0, 1);
            bput(&w, 0, 1);
            bput(&w, 0, 1);
            bput(&w, 0, 1);
            bput(&w, 0, 1);
            bput(&w, 1, 1);
            while (bwnbits(&w) % 8) bput(&w, 0, 1);
        }
    } else {
        if (!force_range) {
            for (size_t i = sps_id_end; i < rn * 8; i++)
                bput(&w, (r[i / 8] >> (7 - (i % 8))) & 1, 1);
        } else {
            for (size_t i = sps_id_end; i < vui_flag_pos; i++)
                bput(&w, (r[i / 8] >> (7 - (i % 8))) & 1, 1);
            bput(&w, 1, 1);
            for (size_t i = vui_start; i < vsig_pos; i++)
                bput(&w, (r[i / 8] >> (7 - (i % 8))) & 1, 1);
            if (vsig_present) {
                for (size_t i = vsig_pos; i < vsig_pos + 4; i++)
                    bput(&w, (r[i / 8] >> (7 - (i % 8))) & 1, 1);
                bput(&w, full_range ? 1 : 0, 1);
                for (size_t i = vsig_pos + 5; i < rn * 8; i++)
                    bput(&w, (r[i / 8] >> (7 - (i % 8))) & 1, 1);
            } else {
                bput(&w, 1, 1);
                bput(&w, 5, 3);
                bput(&w, full_range ? 1 : 0, 1);
                bput(&w, 0, 1);
                for (size_t i = vsig_pos + 1; i < rn * 8; i++)
                    bput(&w, (r[i / 8] >> (7 - (i % 8))) & 1, 1);
                while (bwnbits(&w) % 8) bput(&w, 0, 1);
            }
        }
    }
    size_t on = w.n + (w.b ? 1 : 0);
    nal_t x = from_rbsp(33, new_layer, w.d, on);
    free(w.d); free(r);
    return x;
}

static nal_t remap_sps(const nal_t *s, int new_layer, int new_id)
{
    return sps_remap_range(s, new_layer, new_id, 0, 0);
}

/* ---------- stereo SPS ---------- */

/* Bit positions of the parts of an SPS that change between layers. */
typedef struct {
    int ext_form;               /* MultiLayerExtSpsFlag */
    size_t rep, poc, dpb, tools; /* chroma..bit depth, POC length, DPB, rest */
    size_t vui_flag;
    int vui;
    size_t sig, sig_end;        /* video_signal_type_present_flag and body */
    size_t ext_flag;            /* sps_extension_present_flag */
    int sig_present, video_format, full_range, colour_present;
    int colour[3];
    int w, h, chroma, bd, conf[4], ctb_log2;
} spsmap_t;

static size_t brpos(const br_t *b) { return b->bp * 8 + (size_t)b->b; }

static void sps_map(const uint8_t *r, size_t rn, int layer, spsmap_t *m)
{
    memset(m, 0, sizeof(*m));
    br_t b = { r, rn, 0, 0 };
    ru(&b, 4);
    int sub = (int)ru(&b, 3);
    m->ext_form = layer > 0 && sub == 7;
    if (!m->ext_form) {
        if (sub != 0) die("SPS temporal sub-layers not supported");
        rb(&b);
        ptl_read(&b, 1, 0, NULL, NULL);
    }
    rue(&b);
    m->rep = brpos(&b);
    if (m->ext_form) {
        if (rb(&b)) ru(&b, 8);
        m->poc = brpos(&b);
        rue(&b);
        m->dpb = m->tools = brpos(&b);
    } else {
        m->chroma = (int)rue(&b);
        if (m->chroma == 3) die("4:4:4 not supported");
        m->w = (int)rue(&b); m->h = (int)rue(&b);
        if (rb(&b)) for (int i = 0; i < 4; i++) m->conf[i] = (int)rue(&b);
        m->bd = (int)rue(&b) + 8;
        rue(&b);
        m->poc = brpos(&b);
        rue(&b);
        m->dpb = brpos(&b);
        rb(&b); rue(&b); rue(&b); rue(&b);
        m->tools = brpos(&b);
    }
    m->ctb_log2 = 3 + (int)rue(&b);
    m->ctb_log2 += (int)rue(&b);
    rue(&b); rue(&b);
    rue(&b); rue(&b);
    if (rb(&b)) die("SPS scaling lists not supported");
    rb(&b); rb(&b);
    if (rb(&b)) die("PCM not supported");
    spsinfo_t rps;
    memset(&rps, 0, sizeof(rps));
    rps.nb_st_rps = (int)rue(&b);
    if (rps.nb_st_rps < 0 || rps.nb_st_rps > 64) die("bad nb_st_rps");
    for (int i = 0; i < rps.nb_st_rps; i++)
        rps.st_rps_numdelta[i] = rps_parse(&b, &rps, i, 0);
    if (rb(&b)) die("long_term_ref_pics not supported");
    rb(&b); rb(&b);
    m->vui_flag = brpos(&b);
    m->vui = rb(&b);
    m->video_format = 5;
    if (m->vui) {
        if (rb(&b) && ru(&b, 8) == 255) ru(&b, 32);
        if (rb(&b)) rb(&b);
        m->sig = brpos(&b);
        m->sig_present = rb(&b);
        if (m->sig_present) {
            m->video_format = (int)ru(&b, 3);
            m->full_range = rb(&b);
            m->colour_present = rb(&b);
            if (m->colour_present)
                for (int i = 0; i < 3; i++) m->colour[i] = (int)ru(&b, 8);
        }
        m->sig_end = brpos(&b);
        if (rb(&b)) { rue(&b); rue(&b); }
        ru(&b, 3);
        if (rb(&b)) for (int i = 0; i < 4; i++) rue(&b);
        if (rb(&b)) {
            ru(&b, 32); ru(&b, 32);
            if (rb(&b)) rue(&b);
            if (rb(&b)) die("SPS HRD parameters not supported");
        }
        if (rb(&b)) { ru(&b, 3); for (int i = 0; i < 5; i++) rue(&b); }
    }
    m->ext_flag = brpos(&b);
    if (m->ext_flag >= rn * 8) die("SPS too short");
}

static void copy_bits(bw_t *w, const uint8_t *r, size_t from, size_t to)
{
    for (size_t i = from; i < to; i++)
        bput(w, (r[i / 8] >> (7 - (i % 8))) & 1, 1);
}

enum { SPS_BASE, SPS_MULTIVIEW, SPS_MULTIVIEW_EXT };

/*
 * Rewrite an SPS for one layer of a stereo stream, or back.
 *   SPS_BASE           single-layer SPS, profile from ptl
 *   SPS_MULTIVIEW      full SPS with the Multiview Main profile: the form
 *                      H.265 F.7.4.3.2.1 requires for an independent layer
 *   SPS_MULTIVIEW_EXT  sps_ext_or_max_sub_layers_minus1 = 7: the form it
 *                      requires for a layer that depends on another; size,
 *                      crop and DPB come from the VPS
 * base supplies the size and DPB fields when s has the short form. With
 * colour set, the VUI states a colour description (BT.709 when s has none)
 * and colour returns it.
 */
static nal_t stereo_sps(const nal_t *s, const nal_t *base, int layer, int id,
                        int form, int *colour)
{
    size_t rn, bn; uint8_t *r = to_rbsp(s->d, s->n, &rn);
    uint8_t *q = to_rbsp(base->d, base->n, &bn);
    spsmap_t m, bm;
    sps_map(r, rn, s->layer, &m);
    sps_map(q, bn, base->layer, &bm);
    if (bm.ext_form) die("base layer SPS expected");
    const uint8_t *g = m.ext_form ? q : r;
    const spsmap_t *gm = m.ext_form ? &bm : &m;
    uint8_t ptl[12];
    for (size_t i = 0; i < sizeof(ptl); i++) ptl[i] = q[1 + i];

    bw_t w; bwinit(&w);
    copy_bits(&w, r, 0, 4);
    if (form == SPS_MULTIVIEW_EXT) {
        bput(&w, 7, 3);
        bwe(&w, id);
        bput(&w, 0, 1);      /* update_rep_format_flag */
        copy_bits(&w, r, m.poc, m.dpb);
    } else {
        copy_bits(&w, q, 4, 8);
        if (form == SPS_MULTIVIEW) put_multiview_ptl(&w, ptl);
        else for (size_t i = 0; i < sizeof(ptl); i++) bput(&w, ptl[i], 8);
        bwe(&w, id);
        copy_bits(&w, g, gm->rep, gm->poc);
        copy_bits(&w, r, m.poc, m.dpb);
        copy_bits(&w, g, gm->dpb, gm->tools);
    }
    copy_bits(&w, r, m.tools, m.vui_flag);
    if (!colour) {
        copy_bits(&w, r, m.vui_flag, m.ext_flag);
    } else {
        for (int i = 0; i < 3; i++)
            colour[i] = m.colour_present ? m.colour[i] : 1;
        colour[3] = m.full_range;
        bput(&w, 1, 1);
        if (m.vui) copy_bits(&w, r, m.vui_flag + 1, m.sig);
        else bput(&w, 0, 2); /* no aspect ratio, no overscan info */
        bput(&w, 1, 1);
        bput(&w, (uint64_t)m.video_format, 3);
        bput(&w, (uint64_t)m.full_range, 1);
        bput(&w, 1, 1);
        for (int i = 0; i < 3; i++) bput(&w, (uint64_t)colour[i], 8);
        if (m.vui) copy_bits(&w, r, m.sig_end, m.ext_flag);
        else bput(&w, 0, 7);
    }
    if (form == SPS_BASE) {
        bput(&w, 0, 1);
    } else {
        /* sps_multilayer_extension with inter_view_mv_vert_constraint_flag,
           which G.11.1.1 requires to be 1 for the second view. */
        bput(&w, 1, 1);
        bput(&w, 0x40, 8);
        bput(&w, 1, 1);
    }
    bput(&w, 1, 1);
    size_t on = w.n + (w.b ? 1 : 0);
    nal_t x = from_rbsp(33, layer, w.d, on);
    free(w.d); free(r); free(q);
    return x;
}

static nal_t remap_pps(const nal_t *p, int new_layer, int new_id, int new_sps_id)
{
    size_t rn; uint8_t *r = to_rbsp(p->d, p->n, &rn);
    br_t b = { r, rn, 0, 0 };
    int64_t pps_id = rue(&b);
    int64_t sps_id = rue(&b);
    (void)pps_id; (void)sps_id;
    size_t bits_consumed = b.bp * 8 + b.b;
    bw_t w; bwinit(&w);
    bwe(&w, new_id);
    bwe(&w, new_sps_id);
    for (size_t i = bits_consumed; i < rn * 8; i++) {
        int bit = (r[i / 8] >> (7 - (i % 8))) & 1;
        bput(&w, bit, 1);
    }
    size_t on = w.n + (w.b ? 1 : 0);
    nal_t x = from_rbsp(34, new_layer, w.d, on);
    free(w.d); free(r);
    return x;
}

static nal_t remap_slice(const nal_t *s, int new_layer, int new_pps_id,
                          const spsinfo_t *sp, const ppsinfo_t *pp,
                          int src_idr_poc, int dst_idr_poc)
{
    size_t rn; uint8_t *r = to_rbsp(s->d, s->n, &rn);
    br_t b = { r, rn, 0, 0 };
    int irap = s->type >= 16 && s->type <= 23;
    int is_idr = s->type == 19 || s->type == 20;
    int first = (int)rb(&b);
    if (!first) die("multi-slice first=0 not supported");
    if (irap) rb(&b); 
    size_t pps_end_bit = b.bp * 8 + b.b;
    int64_t pps_id = rue(&b);
    if (pps_id != 0 && pps_id != new_pps_id) {
        
    }
    size_t after_pps_bit = b.bp * 8 + b.b;
    
    for (int i = 0; i < pp->extra_bits; i++) rb(&b);
    int64_t st = rue(&b);
    if (st != 0 && st != 1 && st != 2) die("invalid slice_type");
    if (pp->output_flag) rb(&b);
    size_t poc_pos_bit = b.bp * 8 + b.b; 
    int slice_temporal_mvp = 0, sao_l = 0, sao_c = 0, disable_dbf = 0;
    if (is_idr) {
        if (src_idr_poc) ru(&b, sp->log2_poc_lsb); 
    } else {
        ru(&b, sp->log2_poc_lsb); 
        int st_flag = (int)rb(&b);
        if (!st_flag) rps_parse(&b, sp, sp->nb_st_rps, 1);
        else if (sp->nb_st_rps > 1) ru(&b, clog2(sp->nb_st_rps));
        if (sp->temporal_mvp) slice_temporal_mvp = (int)rb(&b);
    }
    
    if (sp->sao) {
        sao_l = (int)rb(&b);
        if (sp->chroma_format) sao_c = (int)rb(&b);
    }
    if (st != 2) { 
        int l0 = pp->l0, l1 = pp->l1;
        if (rb(&b)) { 
            l0 = (int)rue(&b) + 1;
            if (st == 0) l1 = (int)rue(&b) + 1;
        }
        int nb_refs = (st == 0) ? l0 + l1 : l0;
        if (st == 0) die("B slices not supported");
        if (pp->lists_mod && nb_refs > 1) {
            if (rb(&b)) for (int i = 0; i < l0; i++) ru(&b, clog2(nb_refs));
        }
        if (pp->cabac_init_present) rb(&b);
        if (slice_temporal_mvp) {
            if (l0 > 1) rue(&b); 
        }
        if ((pp->weighted_pred && st != 0) || (pp->weighted_bipred && st == 0)) {
            
            int64_t lden = rue(&b); 
            if (lden < 0 || lden > 7) die("bad luma_log2_weight_denom");
            if (sp->chroma_format) {  rue(&b); }
            int lw[16], cw[16];
            for (int i = 0; i < l0; i++) lw[i] = (int)rb(&b);
            if (sp->chroma_format) { for (int i = 0; i < l0; i++) cw[i] = (int)rb(&b); }
            else { for (int i = 0; i < l0; i++) cw[i] = 0; }
            for (int i = 0; i < l0; i++) {
                if (lw[i]) { rue(&b); rue(&b); } 
                if (cw[i]) for (int j = 0; j < 2; j++) { rue(&b); rue(&b); } 
            }
            
        }
        rue(&b); 
        if (sp->mvrc == 2) rb(&b); 
    }
    rue(&b); 
    if (pp->chroma_offsets) { rue(&b); rue(&b); }
    if (pp->chroma_qp_list) rb(&b);
    if (pp->deblock_ctrl) {
        int ovr = 0;
        if (pp->deblock_override_en) ovr = (int)rb(&b);
        if (ovr) {
            disable_dbf = (int)rb(&b);
            if (!disable_dbf) { rue(&b); rue(&b); }
        }
    }
    if (pp->seq_loop_filter && (sao_l || sao_c || !disable_dbf)) rb(&b);
    if (pp->tiles || pp->wpp) {
        int64_t n = rue(&b);
        if (n > 0) {
            int len = (int)rue(&b) + 1;
            for (int i = 0; i < n; i++) ru(&b, len);
        }
    }
    if (pp->she_ext) {
        int64_t len = rue(&b);
        for (int i = 0; i < len; i++) ru(&b, 8);
    }
    size_t hdr_end_bit = b.bp * 8 + b.b; 
    
    size_t cabac_byte = hdr_end_bit / 8 + 1;
    if (cabac_byte > rn) die("slice without CABAC");
    if (((r[(hdr_end_bit) / 8] >> (7 - (hdr_end_bit % 8))) & 1) != 1)
        die("slice header alignment bit is not 1");
    
    bw_t w; bwinit(&w);
    for (size_t i = 0; i < pps_end_bit; i++)
        bput(&w, (r[i / 8] >> (7 - (i % 8))) & 1, 1);
    bwe(&w, new_pps_id);
    size_t poc_from = after_pps_bit;
    if (is_idr) {
        if (dst_idr_poc && !src_idr_poc) {
            
            for (size_t i = after_pps_bit; i < poc_pos_bit; i++)
                bput(&w, (r[i / 8] >> (7 - (i % 8))) & 1, 1);
            bput(&w, 0, sp->log2_poc_lsb);
            poc_from = poc_pos_bit;
        } else if (!dst_idr_poc && src_idr_poc) {
            
            for (size_t i = after_pps_bit; i < poc_pos_bit; i++)
                bput(&w, (r[i / 8] >> (7 - (i % 8))) & 1, 1);
            poc_from = poc_pos_bit + sp->log2_poc_lsb;
        }
    }
    for (size_t i = poc_from; i < hdr_end_bit; i++)
        bput(&w, (r[i / 8] >> (7 - (i % 8))) & 1, 1);
    bput(&w, 1, 1); 
    while (bwnbits(&w) % 8) bput(&w, 0, 1);
    for (size_t i = cabac_byte; i < rn; i++) {
        bput(&w, r[i], 8);
    }
    size_t on = w.n + (w.b ? 1 : 0);
    nal_t x = from_rbsp(s->type, new_layer, w.d, on);
    free(w.d); free(r);
    return x;
}


static nal_t alpha_sei_build(void)
{
    bw_t w; bwinit(&w);
    bput(&w, 165, 8);  
    bput(&w, 4, 8);    
    bput(&w, 0, 1);    
    bput(&w, 0, 3);    
    bput(&w, 0, 3);    
    bput(&w, 0, 9);    
    bput(&w, 255, 9);  
    bput(&w, 0, 1);    
    bput(&w, 0, 1);    
    bput(&w, 1, 1);    
    while (bwnbits(&w) % 8) bput(&w, 0, 1);
    bput(&w, 1, 1);    
    while (bwnbits(&w) % 8) bput(&w, 0, 1);
    size_t on = w.n + (w.b ? 1 : 0);
    nal_t x = from_rbsp(39, 0, w.d, on); 
    free(w.d);
    return x;
}


/* three_dimensional_reference_displays_info, H.265 G.14.2.3. The HEVC payload
   type is 176; 51 is the number of the H.264 message. */
static nal_t tdrdi_sei_build(int left_view, int right_view)
{
    bw_t w; bwinit(&w);
    bput(&w, 176, 8);
    bw_t p; bwinit(&p);
    bwe(&p, 31);
    bput(&p, 0, 1);
    bwe(&p, 0);
    bwe(&p, left_view);
    bwe(&p, right_view);
    bput(&p, 0, 6);
    bput(&p, 0, 1);
    bput(&p, 0, 1);
    bput(&p, 0, 1);
    if (bwnbits(&p) % 8) bput(&p, 1, 1); /* payload_bit_equal_to_one */
    size_t pn = p.n + (p.b ? 1 : 0);
    bput(&w, (uint64_t)pn, 8);
    for (size_t i = 0; i < pn; i++) bput(&w, p.d[i], 8);
    bput(&w, 1, 1);
    while (bwnbits(&w) % 8) bput(&w, 0, 1);
    size_t on = w.n + (w.b ? 1 : 0);
    nal_t x = from_rbsp(39, 0, w.d, on);
    free(w.d); free(p.d);
    return x;
}

static int find_first(const nal_t *v, size_t n, int type, int layer, int from)
{
    for (size_t i = from; i < n; i++)
        if (v[i].type == type && v[i].layer == layer) return (int)i;
    return -1;
}

static void check_same_gop(const nal_t *a, size_t an, const nal_t *b, size_t bn)
{
    size_t ia = 0, ib = 0;
    for (;;) {
        while (ia < an && !nal_is_vcl(a[ia].type)) ia++;
        while (ib < bn && !nal_is_vcl(b[ib].type)) ib++;
        if (ia >= an || ib >= bn) {
            if (ia < an || ib < bn) die("layers have different frame counts");
            break;
        }
        if (a[ia].type != b[ib].type)
            die("layers have different frame types");
        ia++; ib++;
    }
}


static void sps_get(const nal_t *v, size_t n, int *w, int *h, int *chroma, int *bd)
{
    int i = find_first(v, n, 33, 0, 0);
    if (i < 0) die("layer 0 SPS not found");
    size_t rn; uint8_t *r = to_rbsp(v[i].d, v[i].n, &rn);
    br_t b = { r, rn, 0, 0 };
    ru(&b, 4); ru(&b, 3); rb(&b);
    ptl_read(&b, 1, 0, NULL, NULL);
    rue(&b); 
    int64_t c = rue(&b);
    if (c == 3) rue(&b);
    *w = (int)rue(&b); *h = (int)rue(&b);
    if (rb(&b)) { rue(&b); rue(&b); rue(&b); rue(&b); } 
    *bd = (int)rue(&b) + 8; rue(&b);
    *chroma = (int)c;
    free(r);
}

static int vps_level(const nal_t *v, size_t n)
{
    int i = find_first(v, n, 32, 0, 0);
    if (i < 0) die("VPS not found");
    vpsbody_t t = vps_parse(&v[i]);
    return t.level;
}


static void write_param_sets(FILE *o, const nal_t *vps, const nal_t *sps0,
                             const nal_t *sps1, const nal_t *pps0, const nal_t *pps1,
                             const nal_t *base, size_t bn, int *first)
{
    put_nal(o, vps, !*first);
    *first = 0;
    put_nal(o, sps0, 0);
    if (sps1) put_nal(o, sps1, 0);
    put_nal(o, pps0, 0);
    if (pps1) put_nal(o, pps1, 0);
    
    for (size_t i = 0; i < bn; i++) {
        if ((base[i].type == 39 || base[i].type == 40) && base[i].layer == 0)
            put_nal(o, &base[i], 0);
    }
}


static void interleave(FILE *o, const nal_t *b, size_t bn, const nal_t *m, size_t mn,
                       int m_layer, int first)
{
    size_t ib = 0, im = 0;
    size_t fb = 0, fm = 0;
    while (1) {
        
        while (ib < bn && !nal_is_vcl(b[ib].type)) ib++;
        
        while (im < mn && !(nal_is_vcl(m[im].type) && m[im].layer == m_layer)) im++;
        if (ib >= bn || im >= mn) break;
        put_nal(o, &b[ib], first); first = 0;
        put_nal(o, &m[im], 0);
        ib++; im++; fb++; fm++;
    }
    if (fb != fm || ib < bn || im < mn)
        fprintf(stderr, "layerjoin: WARNING: %zu base slices vs %zu layer %d slices\n", fb, fm, m_layer);
}


static int vps_ext_is_aux(const nal_t *v)
{
    size_t rn; uint8_t *r = to_rbsp(v->d, v->n, &rn);
    br_t b = { r, rn, 0, 0 };
    ru(&b, 4); ru(&b, 1); ru(&b, 1); ru(&b, 6); 
    int max_sub = (int)ru(&b, 3);
    ru(&b, 1); ru(&b, 16);
    ptl_read(&b, 1, max_sub, NULL, NULL);
    rb(&b); 
    rue(&b); rue(&b); rue(&b);
    ru(&b, 6); 
    int nls = (int)rue(&b);
    for (int i = 1; i <= nls; i++) ru(&b, 2);
    rb(&b); 
    if (!rb(&b)) { free(r); return -1; } 
    while ((b.bp * 8 + b.b) % 8) rb(&b); 
    ru(&b, 8); 
    rb(&b); 
    int aux = 0;
    for (int i = 0; i < 16; i++) if (rb(&b) && i == 3) aux = 1;
    free(r);
    return aux;
}


static int mode_join(const char *base_p, const char *mv_p, const char *out_p)
{
    size_t bn, mn;
    nal_t *base = read_annexb(base_p, &bn);
    nal_t *mv = read_annexb(mv_p, &mn);
    FILE *o = fopen(out_p, "wb");
    if (!o) die(out_p);
    
    int iv = find_first(mv, mn, 32, 0, 0);
    int is0 = find_first(base, bn, 33, 0, 0);
    int ip0 = find_first(base, bn, 34, 0, 0);
    int is1 = find_first(mv, mn, 33, 1, 0);
    int ip1 = find_first(mv, mn, 34, 1, 0);
    if (iv < 0 || is0 < 0 || ip0 < 0 || is1 < 0 || ip1 < 0)
        die("missing parameter sets");
    int first = 1;
    write_param_sets(o, &mv[iv], &base[is0], &mv[is1], &base[ip0], &mv[ip1], base, bn, &first);
    interleave(o, base, bn, mv, mn, 1, first);
    fclose(o);
    printf("layerjoin join: VPS(mv)+SPS0(base)+SPS1(mv)+PPS0(base)+PPS1(mv), VCL interleaved\n");
    return 0;
}

static int mode_simulcast(const char *l_p, const char *r_p, const char *out_p, int dep,
                          int *colour)
{
    size_t ln, rn;
    nal_t *L = read_annexb(l_p, &ln);
    nal_t *R = read_annexb(r_p, &rn);
    check_same_gop(L, ln, R, rn);
    spsinfo_t si; ppsinfo_t pi;
    sps_info(&R[find_first(R, rn, 33, 0, 0)], &si);
    pps_info(&R[find_first(R, rn, 34, 0, 0)], &pi);
    FILE *o = fopen(out_p, "wb");
    if (!o) die(out_p);
    int w, h, chroma, bd;
    sps_get(L, ln, &w, &h, &chroma, &bd);
    int lv = vps_level(L, ln);
    
    int ris = find_first(R, rn, 33, 0, 0);
    int rip = find_first(R, rn, 34, 0, 0);
    int ris0 = find_first(L, ln, 33, 0, 0);
    int rip0 = find_first(L, ln, 34, 0, 0);
    if (ris < 0 || rip < 0 || ris0 < 0 || rip0 < 0) die("missing parameter sets");
    spsmap_t ml, mr;
    {
        size_t xn; uint8_t *x = to_rbsp(L[ris0].d, L[ris0].n, &xn);
        sps_map(x, xn, 0, &ml);
        free(x);
        x = to_rbsp(R[ris].d, R[ris].n, &xn);
        sps_map(x, xn, 0, &mr);
        free(x);
    }
    if (ml.w != mr.w || ml.h != mr.h || ml.chroma != mr.chroma ||
        ml.bd != mr.bd || ml.ctb_log2 != mr.ctb_log2 ||
        memcmp(ml.conf, mr.conf, sizeof(ml.conf)))
        die("the two eyes differ in size, crop, bit depth or CTB size");
    int cl[4], cr[4];
    nal_t sps0 = stereo_sps(&L[ris0], &L[ris0], 0, 0, SPS_BASE, cl);
    nal_t sps1 = stereo_sps(&R[ris], &L[ris0], 1, 1,
                            dep ? SPS_MULTIVIEW_EXT : SPS_MULTIVIEW, cr);
    if (memcmp(cl, cr, sizeof(cl)))
        die("the two eyes differ in colour description or range");
    if (colour) memcpy(colour, cl, sizeof(cl));
    nal_t pps1 = remap_pps(&R[rip], 1, 1, 1);
    
    vpsext_t e;
    memset(&e, 0, sizeof(e));
    e.is_aux = 0;
    e.dep10 = dep;
    e.w = w; e.h = h; e.chroma = chroma; e.bd = bd;
    e.level = lv; e.idc = 1;
    memcpy(e.conf, ml.conf, sizeof(e.conf));
    size_t vn;
    uint8_t *vps = vps_build(&L[find_first(L, ln, 32, 0, 0)], &e, &vn);
    nal_t vps_nal = { vps, vn, 32, 0 };
    int first = 1;
    put_nal(o, &vps_nal, 1); first = 0;
    put_nal(o, &sps0, 0);
    put_nal(o, &sps1, 0);
    put_nal(o, &L[rip0], 0);
    put_nal(o, &pps1, 0);
    nal_t tdrdi = tdrdi_sei_build(0, 1);
    put_nal(o, &tdrdi, 0);
    free(tdrdi.d);
    
    for (size_t i = 0; i < ln; i++)
        if ((L[i].type == 39 || L[i].type == 40) && L[i].layer == 0)
            put_nal(o, &L[i], 0);
    
    size_t ib = 0, im = 0;
    while (1) {
        while (ib < ln && !nal_is_vcl(L[ib].type)) ib++;
        while (im < rn && !nal_is_vcl(R[im].type)) im++;
        if (ib >= ln || im >= rn) break;
        put_nal(o, &L[ib], first); first = 0;
        nal_t s1 = remap_slice(&R[im], 1, 1, &si, &pi, 0, 1);
        put_nal(o, &s1, 0);
        free(s1.d);
        ib++; im++;
    }
    fclose(o);
    printf("layerjoin simulcast: VPS(ext, dep=%d) + SPS0/PPS0 left + SPS1/PPS1 right + SEI 176 + VCL interleaved\n", dep);
    return 0;
}

static int mode_alpha(const char *c_p, const char *a_p, const char *out_p)
{
    size_t cn, an;
    nal_t *C = read_annexb(c_p, &cn);
    nal_t *A = read_annexb(a_p, &an);
    check_same_gop(C, cn, A, an);
    spsinfo_t si; ppsinfo_t pi;
    sps_info(&A[find_first(A, an, 33, 0, 0)], &si);
    pps_info(&A[find_first(A, an, 34, 0, 0)], &pi);
    FILE *o = fopen(out_p, "wb");
    if (!o) die(out_p);
    int w, h, chroma, bd;
    sps_get(C, cn, &w, &h, &chroma, &bd);
    int lv = vps_level(C, cn);
    int ais = find_first(A, an, 33, 0, 0);
    int aip = find_first(A, an, 34, 0, 0);
    int cis = find_first(C, cn, 33, 0, 0);
    int cip = find_first(C, cn, 34, 0, 0);
    if (ais < 0 || aip < 0 || cis < 0 || cip < 0) die("missing parameter sets");
    nal_t sps0 = sps_remap_range(&C[cis], 0, 0, 0, 1);
    nal_t sps1 = sps_remap_range(&A[ais], 1, 1, 1, 1);
    nal_t pps1 = remap_pps(&A[aip], 1, 1, 1);
    vpsext_t e;
    memset(&e, 0, sizeof(e));
    e.is_aux = 1;   
    e.dep10 = 0;    
    e.w = w; e.h = h; e.chroma = chroma; e.bd = bd;
    e.level = lv; e.idc = 1;
    size_t vn;
    uint8_t *vps = vps_build(&C[find_first(C, cn, 32, 0, 0)], &e, &vn);
    nal_t vps_nal = { vps, vn, 32, 0 };
    nal_t sei = alpha_sei_build();
    int first = 1;
    put_nal(o, &vps_nal, 1); first = 0;
    put_nal(o, &sps0, 0);
    put_nal(o, &sps1, 0);
    put_nal(o, &C[cip], 0);
    put_nal(o, &pps1, 0);
    put_nal(o, &sei, 0); 
    for (size_t i = 0; i < cn; i++)
        if ((C[i].type == 39 || C[i].type == 40) && C[i].layer == 0)
            put_nal(o, &C[i], 0);
    size_t ib = 0, im = 0;
    while (1) {
        while (ib < cn && !nal_is_vcl(C[ib].type)) ib++;
        while (im < an && !nal_is_vcl(A[im].type)) im++;
        if (ib >= cn || im >= an) break;
        put_nal(o, &C[ib], first); first = 0;
        nal_t s1 = remap_slice(&A[im], 1, 1, &si, &pi, 0, 0);
        put_nal(o, &s1, 0);
        free(s1.d);
        ib++; im++;
    }
    fclose(o);
    printf("layerjoin alpha: VPS(ext aux, AuxId=1) + SPS0/PPS0 color + SPS1/PPS1 alpha + SEI 165 + VCL interleaved\n");
    return 0;
}

static int mode_split(const char *in_p, const char *ob_p, const char *ol_p)
{
    size_t n;
    nal_t *V = read_annexb(in_p, &n);
    FILE *ob = fopen(ob_p, "wb"), *ol = fopen(ol_p, "wb");
    if (!ob || !ol) die("cannot open split outputs");
    
    int have_l1 = 0;
    for (size_t i = 0; i < n; i++)
        if (V[i].type == 33 && V[i].layer == 1) have_l1 = 1;
    if (!have_l1) { fclose(ob); fclose(ol); die("input has no layer 1 SPS"); }
    
    int firstb = 1;
    for (size_t i = 0; i < n; i++) {
        if (V[i].layer == 0) { put_nal(ob, &V[i], firstb); firstb = 0; }
    }
    
    spsinfo_t si; ppsinfo_t pi;
    int is1 = find_first(V, n, 33, 1, 0);
    int ip1 = find_first(V, n, 34, 1, 0);
    if (is1 < 0 || ip1 < 0) die("split: missing layer 1 SPS/PPS");
    int aux = vps_ext_is_aux(&V[find_first(V, n, 32, 0, 0)]);
    int is0 = find_first(V, n, 33, 0, 0);
    if (is0 < 0) die("split: missing layer 0 SPS");
    nal_t own1 = aux == 0 ? stereo_sps(&V[is1], &V[is0], 0, 0, SPS_BASE, NULL)
                          : remap_sps(&V[is1], 0, 0);
    sps_info(&own1, &si);
    pps_info(&V[ip1], &pi);
    
    int src_idr_poc = (aux == 0) ? 1 : 0;
    int iv = find_first(V, n, 32, 0, 0);
    if (iv < 0) die("missing VPS");
    vpsbody_t t = vps_parse(&V[iv]);
    bw_t w; bwinit(&w);
    bput(&w, t.vps_id, 4);
    bput(&w, 1, 1); bput(&w, 1, 1);
    bput(&w, 1 - 1, 6); 
    bput(&w, t.max_sub, 3);
    bput(&w, t.nesting, 1);
    bput(&w, 0xffff, 16);
    bput(&w, 0, 2); bput(&w, 0, 1); bput(&w, 1, 5);
    bput(&w, 0x60000000, 32);
    bput(&w, 1, 1); bput(&w, 0, 1); bput(&w, 0, 1); bput(&w, 1, 1);
    bput(&w, 0, 43); bput(&w, 0, 1);
    bput(&w, t.level, 8);
    bput(&w, 1, 1);
    bwe(&w, t.dpb_minus1); bwe(&w, t.reorder); bwe(&w, t.latency);
    bput(&w, 0, 6); 
    bwe(&w, 0);     
    bput(&w, 0, 1); 
    bput(&w, 0, 1); 
    bput(&w, 1, 1); 
    while (bwnbits(&w) % 8) bput(&w, 0, 1);
    size_t vn = w.n + (w.b ? 1 : 0);
    nal_t vps1 = from_rbsp(32, 0, w.d, vn);
    free(w.d);
    put_nal(ol, &vps1, 1);
    for (size_t i = 0; i < n; i++) {
        if (V[i].layer != 1) continue;
        if (V[i].type == 33) put_nal(ol, &own1, 0);
        else if (V[i].type == 34) { nal_t x = remap_pps(&V[i], 0, 0, 0); put_nal(ol, &x, 0); free(x.d); }
        else if (nal_is_vcl(V[i].type)) { nal_t x = remap_slice(&V[i], 0, 0, &si, &pi, src_idr_poc, 0); put_nal(ol, &x, 0); free(x.d); }
        else put_nal(ol, &V[i], 0);
    }
    free(own1.d);
    fclose(ob); fclose(ol);
    printf("layerjoin split: layer 0 -> %s; layer 1 (single layer) -> %s\n", ob_p, ol_p);
    return 0;
}

#ifndef VCNLAYERS_LIB
int main(int argc, char **argv)
{
    if (argc < 2) goto usage;
    if (!strcmp(argv[1], "join") && argc == 5)
        return mode_join(argv[2], argv[3], argv[4]);
    if (!strcmp(argv[1], "simulcast") && (argc == 5 || (argc == 6 && !strcmp(argv[5], "--dep"))))
        return mode_simulcast(argv[2], argv[3], argv[4], argc == 6, NULL);
    if (!strcmp(argv[1], "alpha") && argc == 5)
        return mode_alpha(argv[2], argv[3], argv[4]);
    if (!strcmp(argv[1], "split") && argc == 5)
        return mode_split(argv[2], argv[3], argv[4]);
usage:
    fprintf(stderr,
        "usage: layerjoin join      base.hevc mv.hevc out.hevc\n"
        "       layerjoin simulcast left.hevc right.hevc out.hevc [--dep]\n"
        "       layerjoin alpha     color.hevc alpha.hevc out.hevc\n"
        "       layerjoin split     in.hevc out_base.hevc out_l1.hevc\n");
    return 2;
}
#else
int join_alpha_streams(const char *color_hevc, const char *alpha_hevc, const char *out_hevc)
{
    return mode_alpha(color_hevc, alpha_hevc, out_hevc);
}
int join_stereo_streams(const char *left_hevc, const char *right_hevc, const char *out_hevc, int dep,
                        int colour[4])
{
    return mode_simulcast(left_hevc, right_hevc, out_hevc, dep, colour);
}
int split_layers(const char *in_hevc, const char *out_base, const char *out_layer1)
{
    return mode_split(in_hevc, out_base, out_layer1);
}
int join_multiview_streams(const char *base_hevc, const char *mv_hevc, const char *out_hevc)
{
    return mode_join(base_hevc, mv_hevc, out_hevc);
}
#endif
