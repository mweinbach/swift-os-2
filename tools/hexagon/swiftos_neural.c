/* Freestanding integer graph executor for the Hexagon CDSP. */
#include "swiftos_neural.h"

#define MAX_TENSORS 128
#define MAX_OPS 128
#define MAX_IO 16
#define MAX_DIM (1u << 20)
#define MAX_TENSOR_BYTES (64u << 20)
#define MAX_ARENA (256u << 20)
#define MAX_CONST (64u << 20)
#define MAX_SOFTMAX 65536u
#define MAX_WORK ((uint64_t)1 << 32)
#define NONE 0xffffu
#define REC 32u

enum { R_INPUT, R_OUTPUT, R_SCRATCH, R_CONST };
enum { OP_MATMUL = 1, OP_ADD, OP_RELU, OP_REQUANT, OP_SOFTMAX, OP_ARGMAX, OP_COPY };
enum { F_TRANSPOSE = 1 };

/* ---- Power interface of the DSP runtime. Enums are one byte there. ---- */
extern int HAP_power_set(void *context, void *request) __attribute__((weak));
extern int HAP_power_destroy_client(void *context) __attribute__((weak));

/* ---- Byte access ---- */
static uint32_t rd16(const uint8_t *p) { return (uint32_t)p[0] | (uint32_t)p[1] << 8; }
static uint32_t rd32(const uint8_t *p) { return rd16(p) | rd16(p + 2) << 16; }
static int32_t rds32(const uint8_t *p) { return (int32_t)rd32(p); }
static void wr32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v >> 16); p[3] = (uint8_t)(v >> 24);
}
static uint32_t align16(uint32_t v) { return (v + 15u) & ~15u; }
static void zero(uint8_t *p, uint32_t n) {
    volatile uint8_t *q = p; /* keeps the compiler from emitting memset */
    while (n--) *q++ = 0;
}

static uint32_t crc32(const uint8_t *p, uint32_t n) {
    uint32_t c = 0xffffffffu;
    while (n--) {
        c ^= *p++;
        for (int k = 0; k < 8; k++) c = (c >> 1) ^ (0xedb88320u & (0u - (c & 1u)));
    }
    return ~c;
}

/* ---- Graph views ---- */
typedef struct {
    uint32_t width, rank, role, dim[4], off, count;
} tensor;

typedef struct {
    uint32_t op, flags, out, a, b, c;
    int32_t p[5];
} operation;

typedef struct {
    const uint8_t *g;
    uint32_t nt, no, cbytes, abytes;
    uint32_t in_end, out_end;
    const uint8_t *consts;
} graph;

/* Records are decoded in place: struct copies would pull in memcpy. */
static void get_tensor(const graph *g, uint32_t i, tensor *t) {
    const uint8_t *r = g->g + REC + i * REC;
    t->width = r[0]; t->rank = r[1]; t->role = r[2]; t->off = rd32(r + 20);
    t->count = 1;
    for (uint32_t k = 0; k < 4; k++) {
        t->dim[k] = rd32(r + 4 + 4 * k);
        if (k < t->rank) t->count *= t->dim[k];
    }
}

static void get_op(const graph *g, uint32_t i, operation *o) {
    const uint8_t *r = g->g + REC + (g->nt + i) * REC;
    o->op = r[0]; o->flags = r[1]; o->out = rd16(r + 2);
    o->a = rd16(r + 4); o->b = rd16(r + 6); o->c = rd16(r + 8);
    for (int k = 0; k < 5; k++) o->p[k] = rds32(r + 12 + 4 * k);
}

static int same_dims(const tensor *x, const tensor *y) {
    if (x->rank != y->rank) return 0;
    for (uint32_t k = 0; k < x->rank; k++) if (x->dim[k] != y->dim[k]) return 0;
    return 1;
}
static int same_shape(const tensor *x, const tensor *y) { return x->width == y->width && same_dims(x, y); }
static int32_t lo_of(uint32_t w) { return w == 1 ? -128 : INT32_MIN; }
static int32_t hi_of(uint32_t w) { return w == 1 ? 127 : INT32_MAX; }

static uint32_t check_tensor(const uint8_t *r) {
    uint32_t w = r[0], rank = r[1];
    if ((w != 1 && w != 4) || rank < 1 || rank > 4 || r[2] > R_CONST || r[3] || rd32(r + 24) || rd32(r + 28))
        return SN_G_TENSOR;
    uint64_t n = w;
    for (uint32_t k = 0; k < 4; k++) {
        uint32_t d = rd32(r + 4 + 4 * k);
        if (k >= rank) { if (d) return SN_G_TENSOR; continue; }
        if (d < 1 || d > MAX_DIM) return SN_G_TENSOR;
        n *= d;
        if (n > MAX_TENSOR_BYTES) return SN_G_TENSOR;
    }
    return SN_OK;
}

static uint32_t check_op(const graph *g, const operation *o, uint8_t *defined, uint64_t *work) {
    uint32_t need_b = 0, may_c = 0, nparams = 0, flags = 0;
    switch (o->op) {
    case OP_MATMUL: need_b = 1; may_c = 1; flags = F_TRANSPOSE; break;
    case OP_ADD: need_b = 1; break;
    case OP_RELU: nparams = 1; break;
    case OP_REQUANT: nparams = 5; break;
    case OP_SOFTMAX: nparams = 1; break;
    case OP_ARGMAX: case OP_COPY: break;
    default: return SN_G_OPCODE;
    }
    if (o->flags & ~flags) return SN_G_PARAM;
    for (uint32_t k = nparams; k < 5; k++) if (o->p[k]) return SN_G_PARAM;
    if (o->out >= g->nt || o->a >= g->nt) return SN_G_OPERAND;
    if (need_b ? o->b >= g->nt : o->b != NONE) return SN_G_OPERAND;
    if (o->c != NONE && (!may_c || o->c >= g->nt)) return SN_G_OPERAND;

    tensor out, a, b, c;
    get_tensor(g, o->out, &out);
    get_tensor(g, o->a, &a);
    get_tensor(g, need_b ? o->b : o->a, &b);
    get_tensor(g, o->c != NONE ? o->c : o->a, &c);
    if (out.role != R_OUTPUT && out.role != R_SCRATCH) return SN_G_OPERAND;
    if (!defined[o->a] || (need_b && !defined[o->b]) || (o->c != NONE && !defined[o->c]) || defined[o->out])
        return SN_G_FLOW;
    defined[o->out] = 1;
    uint64_t cost = out.count;

    switch (o->op) {
    case OP_MATMUL: {
        if (a.rank != 2 || b.rank != 2 || out.rank != 2 || a.width != b.width || out.width != 4) return SN_G_SHAPE;
        uint32_t k = (o->flags & F_TRANSPOSE) ? b.dim[1] : b.dim[0];
        uint32_t n = (o->flags & F_TRANSPOSE) ? b.dim[0] : b.dim[1];
        if (a.dim[1] != k || out.dim[0] != a.dim[0] || out.dim[1] != n) return SN_G_SHAPE;
        if (o->c != NONE && (c.width != 4 || c.rank != 1 || c.dim[0] != n)) return SN_G_SHAPE;
        cost *= k;
        break;
    }
    case OP_ADD:
        if (!same_shape(&a, &out) || b.width != a.width) return SN_G_SHAPE;
        if (!same_dims(&a, &b) && !(b.rank == 1 && b.dim[0] == a.dim[a.rank - 1])) return SN_G_SHAPE;
        break;
    case OP_RELU:
        if (!same_shape(&a, &out)) return SN_G_SHAPE;
        if (o->p[0] < 0 || o->p[0] > hi_of(a.width)) return SN_G_PARAM;
        break;
    case OP_REQUANT:
        if (a.width != 4 || !same_dims(&a, &out)) return SN_G_SHAPE;
        if (o->p[0] <= 0 || o->p[1] < 0 || o->p[1] > 62) return SN_G_PARAM;
        if (o->p[3] < lo_of(out.width) || o->p[4] > hi_of(out.width) || o->p[3] > o->p[4]) return SN_G_PARAM;
        break;
    case OP_SOFTMAX:
        if (!same_shape(&a, &out) || a.dim[a.rank - 1] > MAX_SOFTMAX) return SN_G_SHAPE;
        if (o->p[0] <= 0 || o->p[0] > (1 << 24)) return SN_G_PARAM;
        break;
    case OP_ARGMAX:
        if (out.width != 4) return SN_G_SHAPE;
        if (a.rank == 1) {
            if (out.rank != 1 || out.dim[0] != 1) return SN_G_SHAPE;
        } else {
            if (out.rank != a.rank - 1) return SN_G_SHAPE;
            for (uint32_t k = 0; k < out.rank; k++) if (out.dim[k] != a.dim[k]) return SN_G_SHAPE;
        }
        cost = a.count;
        break;
    default:
        if (!same_shape(&a, &out)) return SN_G_SHAPE;
        break;
    }
    *work += cost;
    return *work > MAX_WORK ? SN_G_WORK : SN_OK;
}

static uint32_t validate(const uint8_t *buf, size_t len, graph *g, uint32_t *index) {
    *index = 0;
    if (len < REC || rd32(buf) != SN_GRAPH_MAGIC) return SN_G_HEADER;
    if (rd16(buf + 4) != SN_GRAPH_VERSION) return SN_G_VERSION;
    if (rd16(buf + 6) != REC || rd32(buf + 28)) return SN_G_HEADER;
    g->g = buf;
    g->nt = rd16(buf + 12); g->no = rd16(buf + 14);
    g->cbytes = rd32(buf + 16); g->abytes = rd32(buf + 20);
    if (rd32(buf + 8) != len || g->nt < 1 || g->nt > MAX_TENSORS || g->no < 1 || g->no > MAX_OPS ||
        g->cbytes > MAX_CONST || g->abytes > MAX_ARENA)
        return SN_G_SIZE;
    uint32_t head = REC * (1 + g->nt + g->no);
    if ((uint64_t)head + g->cbytes != len) return SN_G_SIZE;
    if (crc32(buf + REC, (uint32_t)len - REC) != rd32(buf + 24)) return SN_G_CHECKSUM;
    g->consts = buf + head;

    uint8_t defined[MAX_TENSORS];
    uint32_t arena = 0, consts = 0, stage = 0, nin = 0, nout = 0;
    g->in_end = g->out_end = 0;
    for (uint32_t i = 0; i < g->nt; i++) {
        *index = i;
        uint32_t e = check_tensor(buf + REC + i * REC);
        if (e) return e;
        tensor t;
        get_tensor(g, i, &t);
        uint32_t s = t.role < R_SCRATCH ? t.role : R_SCRATCH;
        if (s < stage) return SN_G_LAYOUT;
        stage = s;
        uint32_t span = align16(t.count * t.width);
        if (t.role == R_CONST) {
            if (t.off != consts) return SN_G_LAYOUT;
            consts += span;
            if (consts > g->cbytes) return SN_G_LAYOUT;
        } else {
            if (t.off != arena) return SN_G_LAYOUT;
            arena += span;
            if (arena > g->abytes) return SN_G_LAYOUT;
        }
        if (t.role == R_INPUT) { nin++; g->in_end = g->out_end = arena; }
        if (t.role == R_OUTPUT) { nout++; g->out_end = arena; }
        if (nin > MAX_IO || nout > MAX_IO) return SN_G_LAYOUT;
        defined[i] = t.role == R_INPUT || t.role == R_CONST;
    }
    *index = 0;
    if (arena != g->abytes || consts != g->cbytes || nout == 0) return SN_G_LAYOUT;

    uint64_t work = 0;
    for (uint32_t i = 0; i < g->no; i++) {
        *index = i;
        if (rd16(buf + REC + (g->nt + i) * REC + 10)) return SN_G_PARAM;
        operation o;
        get_op(g, i, &o);
        uint32_t e = check_op(g, &o, defined, &work);
        if (e) return e;
    }
    for (uint32_t i = nin; i < nin + nout; i++) {
        *index = i;
        if (!defined[i]) return SN_G_FLOW;
    }
    *index = 0;
    return SN_OK;
}

/* ---- Execution ---- */
typedef struct { const uint8_t *in; uint8_t *out, *scratch; } regions;

static const uint8_t *src(const graph *g, const regions *r, const tensor *t) {
    switch (t->role) {
    case R_INPUT: return r->in + t->off;
    case R_OUTPUT: return r->out + (t->off - g->in_end);
    case R_SCRATCH: return r->scratch + (t->off - g->out_end);
    default: return g->consts + t->off;
    }
}
static uint8_t *dst(const graph *g, const regions *r, const tensor *t) {
    return t->role == R_OUTPUT ? r->out + (t->off - g->in_end) : r->scratch + (t->off - g->out_end);
}

static int32_t load(const uint8_t *p, uint32_t w, uint32_t i) { return w == 1 ? (int8_t)p[i] : rds32(p + 4 * i); }
static void store(uint8_t *p, uint32_t w, uint32_t i, int32_t v) {
    if (w == 1) p[i] = (uint8_t)v; else wr32(p + 4 * i, (uint32_t)v);
}
static int32_t clamp(int64_t v, int32_t lo, int32_t hi) { return v < lo ? lo : v > hi ? hi : (int32_t)v; }
static int64_t sat_add(int64_t x, int64_t y) {
    int64_t s = (int64_t)((uint64_t)x + (uint64_t)y);
    if (((x ^ s) & (y ^ s)) < 0) return x < 0 ? INT64_MIN : INT64_MAX;
    return s;
}

/* 64/32-bit division without a runtime helper. n < 2^48. */
static uint32_t udiv(uint64_t n, uint32_t d) {
    uint32_t q = 0;
    uint64_t rem = 0;
    for (int i = 47; i >= 0; i--) {
        rem = rem << 1 | ((n >> i) & 1);
        q <<= 1;
        if (rem >= d) { rem -= d; q |= 1; }
    }
    return q;
}

static const uint16_t exp2_table[33] = {
    32768, 32066, 31379, 30706, 30048, 29405, 28774, 28158, 27554, 26964, 26386,
    25821, 25268, 24726, 24196, 23678, 23170, 22674, 22188, 21713, 21247, 20792,
    20347, 19911, 19484, 19066, 18658, 18258, 17867, 17484, 17109, 16743, 16384,
};

/* 2^(-t / 65536) in Q15. */
static uint32_t decay(uint64_t t) {
    uint64_t whole = t >> 16;
    if (whole >= 16) return 0;
    uint32_t i = (uint32_t)(t >> 11) & 31, f = (uint32_t)t & 2047;
    uint32_t hi = exp2_table[i], lo = exp2_table[i + 1];
    return (hi - (((hi - lo) * f) >> 11)) >> whole;
}

static void run_op(const graph *g, const regions *r, const operation *o) {
    tensor out, a;
    get_tensor(g, o->out, &out);
    get_tensor(g, o->a, &a);
    const uint8_t *pa = src(g, r, &a);
    uint8_t *po = dst(g, r, &out);
    uint32_t w = a.width, last = a.dim[a.rank - 1];

    switch (o->op) {
    case OP_MATMUL: {
        tensor b;
        get_tensor(g, o->b, &b);
        const uint8_t *pb = src(g, r, &b), *pc = 0;
        if (o->c != NONE) { tensor c; get_tensor(g, o->c, &c); pc = src(g, r, &c); }
        uint32_t m = a.dim[0], k = a.dim[1], n = out.dim[1];
        uint32_t sk = (o->flags & F_TRANSPOSE) ? 1 : n, sn = (o->flags & F_TRANSPOSE) ? k : 1;
        for (uint32_t i = 0; i < m; i++)
            for (uint32_t j = 0; j < n; j++) {
                int64_t acc = 0;
                for (uint32_t x = 0; x < k; x++) {
                    int64_t prod = (int64_t)load(pa, w, i * k + x) * load(pb, w, x * sk + j * sn);
                    acc = w == 1 ? acc + prod : sat_add(acc, prod);
                }
                if (pc) acc = sat_add(acc, rds32(pc + 4 * j));
                wr32(po + 4 * (i * n + j), (uint32_t)clamp(acc, INT32_MIN, INT32_MAX));
            }
        break;
    }
    case OP_ADD: {
        tensor b;
        get_tensor(g, o->b, &b);
        const uint8_t *pb = src(g, r, &b);
        for (uint32_t i = 0, j = 0; i < a.count; i++) {
            store(po, w, i, clamp((int64_t)load(pa, w, i) + load(pb, w, j), lo_of(w), hi_of(w)));
            if (++j == b.count) j = 0;
        }
        break;
    }
    case OP_RELU: {
        int32_t hi = o->p[0] ? o->p[0] : hi_of(w);
        for (uint32_t i = 0; i < a.count; i++) store(po, w, i, clamp(load(pa, w, i), 0, hi));
        break;
    }
    case OP_REQUANT: {
        int shift = o->p[1];
        int64_t half = shift ? (int64_t)1 << (shift - 1) : 0;
        for (uint32_t i = 0; i < a.count; i++) {
            int64_t v = (int64_t)rds32(pa + 4 * i) * o->p[0];
            v = ((v + half) >> shift) + o->p[2];
            store(po, out.width, i, clamp(v, o->p[3], o->p[4]));
        }
        break;
    }
    case OP_SOFTMAX: {
        uint32_t full = w == 1 ? 127 : 65536;
        for (uint32_t row = 0; row < a.count; row += last) {
            int32_t top = load(pa, w, row);
            for (uint32_t i = 1; i < last; i++) { int32_t v = load(pa, w, row + i); if (v > top) top = v; }
            uint64_t sum = 0;
            for (uint32_t i = 0; i < last; i++)
                sum += decay((uint64_t)((uint32_t)top - (uint32_t)load(pa, w, row + i)) * (uint32_t)o->p[0]);
            /* sum <= 2^31 */
            for (uint32_t i = 0; i < last; i++) {
                uint64_t e = decay((uint64_t)((uint32_t)top - (uint32_t)load(pa, w, row + i)) * (uint32_t)o->p[0]);
                store(po, w, row + i, (int32_t)udiv(e * full + sum / 2, (uint32_t)sum));
            }
        }
        break;
    }
    case OP_ARGMAX:
        for (uint32_t row = 0, n = 0; row < a.count; row += last, n++) {
            uint32_t best = 0;
            int32_t top = load(pa, w, row);
            for (uint32_t i = 1; i < last; i++) {
                int32_t v = load(pa, w, row + i);
                if (v > top) { top = v; best = i; }
            }
            wr32(po + 4 * n, best);
        }
        break;
    default:
        for (uint32_t i = 0; i < a.count; i++) store(po, w, i, load(pa, w, i));
        break;
    }
}

/* ---- Power ---- */
enum { PWR_APPTYPE = 3, PWR_DCVS_V2 = 7, PWR_DCVS_V3 = 12, PWR_COMPUTE = 4 };
enum { C_SVS2 = 1, C_SVS = 2, C_NOM = 4, C_NOM_PLUS = 5, C_TURBO = 6, C_MAX = 255 };
enum { D_UPDOWN = 1, D_SAVER = 4, D_PERF = 0x10 };

typedef struct { uint8_t enable, option, target, lo, hi, awake; uint16_t latency; } profile;
static const profile profiles[4] = {
    {1, D_SAVER, C_SVS, C_SVS2, C_NOM, 0, 10000},
    {1, D_UPDOWN, C_NOM, C_SVS, C_TURBO, 0, 1000},
    {0, 0, C_MAX, C_MAX, C_MAX, 1, 40},
    {1, D_PERF, C_TURBO, C_NOM_PLUS, C_TURBO, 1, 100},
};

typedef struct {
    uint32_t open, voted;
    union { uint64_t align; uint8_t b[256]; } req;
} instance;
static instance instances[4];

static int set_power(instance *s, uint32_t hint) {
    const profile *p = &profiles[hint];
    uint8_t *q = s->req.b, *d = q + 8;
    if (!s->voted) {
        zero(q, sizeof s->req.b);
        q[0] = PWR_APPTYPE; d[0] = PWR_COMPUTE;
        HAP_power_set(s, q); /* advisory */
        s->voted = 1;
    }
    zero(q, sizeof s->req.b);
    q[0] = PWR_DCVS_V3;
    d[0] = 1; d[1] = p->enable; d[2] = p->option;
    d[3] = 1; wr32(d + 4, p->latency);
    d[8] = 1; d[12] = p->target; d[13] = p->lo; d[14] = p->hi;
    d[28] = 1; d[32] = p->target; d[33] = p->lo; d[34] = p->hi;
    d[76] = 1; d[77] = p->awake;
    int rc = HAP_power_set(s, q);
    if (rc == 0) return 0;
    zero(q, sizeof s->req.b);
    q[0] = PWR_DCVS_V2;
    d[0] = p->enable; d[1] = p->option;
    d[2] = 1; wr32(d + 4, p->latency);
    d[8] = 1; d[12] = p->target; d[13] = p->lo; d[14] = p->hi;
    return HAP_power_set(s, q);
}

/* ---- Entry ---- */
#define EXPORT __attribute__((visibility("default")))
#define SC(m, i, o) ((uint32_t)(m) << 24 | (uint32_t)(i) << 16 | (uint32_t)(o) << 8)

EXPORT uint32_t swiftos_neural_skel_handle_invoke_qaic_version = 10048;
EXPORT char swiftos_neural_skel_handle_invoke_uri[] =
    "file:///libswiftos_neural_skel.so?swiftos_neural_skel_handle_invoke&_modver=1.0";

static instance *find(uint64_t h) {
    for (int i = 0; i < 4; i++)
        if (h == (uint64_t)(uintptr_t)&instances[i] && instances[i].open) return &instances[i];
    return 0;
}

static int present(const sn_arg *a, size_t n) { return a->buf.len >= n && (a->buf.len == 0 || a->buf.pv); }

EXPORT int swiftos_neural_skel_handle_invoke(uint64_t handle, uint32_t sc, sn_arg *args) {
    if (!args) return SN_E_BADPARM;
    sc &= 0x1fffffffu;
    if (sc == 0x00020001u) {
        if (!present(&args[0], 4) || !present(&args[1], rd32(args[0].buf.pv))) return SN_E_BADPARM;
        for (int i = 0; i < 4; i++)
            if (!instances[i].open) {
                instances[i].open = 1; instances[i].voted = 0;
                args[2].h64 = (uint64_t)(uintptr_t)&instances[i];
                return 0;
            }
        return SN_E_BUSY;
    }
    if (sc == 0x01000010u) {
        instance *s = find(args[0].h64);
        if (!s) return SN_E_BADHANDLE;
        if (s->voted && HAP_power_destroy_client) HAP_power_destroy_client(s);
        s->open = 0;
        return 0;
    }
    instance *s = find(handle);
    if (!s) return SN_E_BADHANDLE;

    graph g;
    uint32_t index;
    switch (sc) {
    case SC(SN_M_INFO, 0, 1): {
        if (!present(&args[0], 32)) return SN_E_BADSIZE;
        uint8_t *o = args[0].buf.pv;
        zero(o, 32);
        wr32(o, SN_ABI_MAGIC); wr32(o + 4, SN_ABI_VERSION); wr32(o + 8, SN_GRAPH_VERSION);
        wr32(o + 12, MAX_TENSORS); wr32(o + 16, MAX_OPS);
        wr32(o + 20, HAP_power_set ? SN_FEATURE_POWER : 0);
        return 0;
    }
    case SC(SN_M_CHECK, 1, 1): {
        if (!present(&args[0], 0) || !present(&args[1], 8)) return SN_E_BADSIZE;
        uint32_t e = validate(args[0].buf.pv, args[0].buf.len, &g, &index);
        wr32(args[1].buf.pv, e);
        wr32((uint8_t *)args[1].buf.pv + 4, index);
        return 0;
    }
    case SC(SN_M_RUN, 2, 2): {
        for (int i = 0; i < 4; i++) if (!present(&args[i], 0)) return SN_E_BADPARM;
        if (validate(args[0].buf.pv, args[0].buf.len, &g, &index)) return SN_E_BADPARM;
        if (args[1].buf.len != g.in_end || args[2].buf.len != g.out_end - g.in_end ||
            args[3].buf.len != g.abytes - g.out_end)
            return SN_E_BADSIZE;
        regions r;
        r.in = args[1].buf.pv; r.out = args[2].buf.pv; r.scratch = args[3].buf.pv;
        for (uint32_t i = 0; i < g.no; i++) {
            operation o;
            get_op(&g, i, &o);
            run_op(&g, &r, &o);
        }
        return 0;
    }
    case SC(SN_M_POWER, 1, 1): {
        if (!present(&args[0], 4) || !present(&args[1], 4)) return SN_E_BADSIZE;
        uint32_t hint = rd32(args[0].buf.pv);
        if (hint > SN_HINT_SUSTAINED) return SN_E_BADPARM;
        if (!HAP_power_set) return SN_E_UNSUPPORTED;
        /* The raw result travels in the output so the host can report it. */
        wr32(args[1].buf.pv, (uint32_t)set_power(s, hint));
        return 0;
    }
    }
    return SN_E_UNSUPPORTED;
}
