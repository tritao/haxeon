#include <hl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern int hl_ptr_compare(vdynamic *a, vdynamic *b);

static int check(int condition, const char *message) {
    if (!condition) fprintf(stderr, "FAIL: %s\n", message);
    return condition;
}

static void dummy_finalizer(void *ptr) {
    (void)ptr;
}

/* Allocates a block, pins it, and returns an obfuscated pointer so conservative
   stack scanning cannot keep it alive without the pin table's root marking. */
static uintptr_t alloc_and_pin_hidden(uint32_t magic) {
    uint32_t *block = (uint32_t *)hl_gc_alloc_gen(NULL, 64, MEM_KIND_NOPTR | MEM_ZERO);
    block[0] = magic;
    block[15] = magic ^ 0xA5A5A5A5u;
    hl_gc_pin(block);
    return ((uintptr_t)block) ^ (uintptr_t)0x5A5A5A5A5A5A5A5AULL;
}

static void *reveal_hidden(uintptr_t hidden) {
    return (void *)(hidden ^ (uintptr_t)0x5A5A5A5A5A5A5A5AULL);
}

typedef struct {
    void **shared;
    int shared_count;
    int ok;
} thread_ctx;

static void *pin_hash_worker(void *arg) {
    thread_ctx *ctx = (thread_ctx *)arg;
    int stack_marker = 0;
    hl_register_thread(&stack_marker);
    ctx->ok = 1;
    for (int round = 0; round < 50; round++) {
        for (int i = 0; i < ctx->shared_count; i++) {
            void *p = ctx->shared[i];
            unsigned int h1 = hl_gc_identity_hash(p);
            hl_gc_pin(p);
            if (!hl_gc_is_pinned(p)) ctx->ok = 0;
            unsigned int h2 = hl_gc_identity_hash((char *)p + 8);
            if (h1 == 0 || h1 != h2) ctx->ok = 0;
            hl_gc_unpin(p);
        }
    }
    hl_unregister_thread();
    return NULL;
}

static int run_tests(void) {
    int local_var = 0;

    /* 1. Identity hash basics: NULL, non-heap, heap, interior pointer, stability across GC */
    if (!check(hl_gc_identity_hash(NULL) == 0, "NULL identity hash is 0")) return 1;
    unsigned int stack_h1 = hl_gc_identity_hash(&local_var);
    unsigned int stack_h2 = hl_gc_identity_hash(&local_var);
    if (!check(stack_h1 != 0 && stack_h1 == stack_h2, "non-heap identity hash is stable and non-zero")) return 1;

    vdynamic *a = hl_alloc_dynamic(&hlt_i32);
    vdynamic *b = hl_alloc_dynamic(&hlt_i32);
    vdynamic *c = hl_alloc_dynamic(&hlt_i32);
    void *buf = hl_gc_alloc_gen(NULL, 64, MEM_KIND_NOPTR | MEM_ZERO);
    unsigned int ha = hl_gc_identity_hash(a);
    unsigned int hb = hl_gc_identity_hash(b);
    unsigned int hbuf = hl_gc_identity_hash(buf);
    if (!check(ha != 0 && hb != 0 && hbuf != 0, "heap identity hashes are non-zero")) return 1;
    if (!check(hl_gc_identity_hash(a) == ha, "repeated identity hash is stable")) return 1;
    if (!check(hl_gc_identity_hash((char *)buf + 24) == hbuf, "interior pointer shares block identity hash")) return 1;

    /* 2. Simulated single and double relocation preserves identity hash and hl_ptr_compare order */
    int cmp_orig = hl_ptr_compare(a, b);
    if (!check(cmp_orig != 0 && cmp_orig == -hl_ptr_compare(b, a), "hl_ptr_compare is antisymmetric")) return 1;
    if (!check(hl_ptr_compare(a, a) == 0, "hl_ptr_compare reflexive")) return 1;

    vdynamic *a_moved1 = hl_alloc_dynamic(&hlt_i32);
    vdynamic *a_moved2 = hl_alloc_dynamic(&hlt_i32);
    vdynamic *b_moved = hl_alloc_dynamic(&hlt_i32);
    hl_gc_move_record_relocation(a, a_moved1);
    if (!check(hl_gc_identity_hash(a_moved1) == ha, "single relocation preserves identity hash")) return 1;
    hl_gc_move_record_relocation(a_moved1, a_moved2);
    if (!check(hl_gc_identity_hash(a_moved2) == ha, "double relocation preserves identity hash")) return 1;
    hl_gc_move_record_relocation(b, b_moved);
    if (!check(hl_gc_identity_hash(b_moved) == hb, "second object relocation preserves identity hash")) return 1;
    if (ha != hb) {
        if (!check(hl_ptr_compare(a_moved2, b_moved) == cmp_orig,
                   "hl_ptr_compare order is invariant across relocation")) return 1;
    }

    /* Unhashed object relocation is a no-op */
    vdynamic *unhashed_src = hl_alloc_dynamic(&hlt_i32);
    vdynamic *unhashed_dst = hl_alloc_dynamic(&hlt_i32);
    hl_gc_move_record_relocation(unhashed_src, unhashed_dst);
    if (!check(hl_gc_identity_hash(unhashed_dst) != 0, "unhashed relocation leaves destination hashable")) return 1;

    /* Relocated hashes survive full GC */
    hl_add_root(&a_moved2);
    hl_add_root(&b_moved);
    hl_gc_major();
    if (!check(hl_gc_identity_hash(a_moved2) == ha && hl_gc_identity_hash(b_moved) == hb,
               "relocated identity hashes survive full GC")) return 1;
    hl_remove_root(&b_moved);
    hl_remove_root(&a_moved2);
    (void)c;

    /* 3. Pinning contract: NULL/non-heap no-ops, refcount, interior pointers, root liveness */
    hl_gc_pin(NULL);
    hl_gc_unpin(NULL);
    hl_gc_pin(&local_var);
    hl_gc_unpin(&local_var);
    if (!check(!hl_gc_is_pinned(NULL) && !hl_gc_is_pinned(&local_var), "NULL and non-heap are never pinned")) return 1;

    if (!check(!hl_gc_is_pinned(buf), "fresh block is not pinned")) return 1;
    hl_gc_pin(buf);
    hl_gc_pin((char *)buf + 32); /* interior pointer increments same block's refcount */
    if (!check(hl_gc_is_pinned(buf) && hl_gc_is_pinned((char *)buf + 16), "pin visible from start and interior")) return 1;
    hl_gc_unpin((char *)buf + 8);
    if (!check(hl_gc_is_pinned(buf), "refcount > 0 keeps block pinned after first unpin")) return 1;
    hl_gc_unpin(buf);
    if (!check(!hl_gc_is_pinned(buf), "block unpinned when refcount reaches 0")) return 1;
    hl_gc_unpin(buf); /* extra unpin is a safe no-op */

    /* Pinned block with no stack/root reference survives full GC */
    uintptr_t hidden = alloc_and_pin_hidden(0xCAFEBABEu);
    /* Churn heap to force collection and reuse of dead blocks */
    for (int i = 0; i < 4096; i++)
        hl_gc_alloc_gen(NULL, 64, MEM_KIND_NOPTR | MEM_ZERO);
    hl_gc_major();
    uint32_t *revealed = (uint32_t *)reveal_hidden(hidden);
    if (!check(hl_gc_is_pinned(revealed), "hidden pinned block still in pin table after GC")) return 1;
    if (!check(revealed[0] == 0xCAFEBABEu && revealed[15] == (0xCAFEBABEu ^ 0xA5A5A5A5u),
               "hidden pinned block payload survived GC intact")) return 1;
    hl_gc_unpin(revealed);
    if (!check(!hl_gc_is_pinned(revealed), "hidden block unpinned cleanly")) return 1;

    /* Bulk pin table growth & tombstone compaction */
    const int nbulk = 2048;
    void **bulk = (void **)calloc((size_t)nbulk, sizeof(void *));
    if (!bulk) return 2;
    for (int i = 0; i < nbulk; i++) {
        bulk[i] = hl_gc_alloc_gen(NULL, 32, MEM_KIND_NOPTR | MEM_ZERO);
        hl_gc_pin(bulk[i]);
    }
    for (int i = 0; i < nbulk; i += 2) hl_gc_unpin(bulk[i]);
    hl_gc_major();
    for (int i = 0; i < nbulk; i++) {
        bool expected = (i & 1) != 0;
        if (!check(hl_gc_is_pinned(bulk[i]) == expected, "bulk pin state after half-unpin + GC")) return 1;
    }
    for (int i = 1; i < nbulk; i += 2) hl_gc_unpin(bulk[i]);
    for (int i = 0; i < nbulk; i++)
        if (!check(!hl_gc_is_pinned(bulk[i]), "bulk pin table drained cleanly")) return 1;
    free(bulk);

    /* 4. Movability classification (hl_gc_can_move) */
    void *noptr_small = hl_gc_alloc_gen(NULL, 32, MEM_KIND_NOPTR | MEM_ZERO);
    vdynamic *dyn_small = hl_alloc_dynamic(&hlt_i32);
    void *raw_block = hl_gc_alloc_raw(64);
    void **fin_block = (void **)hl_gc_alloc_finalizer(32);
    fin_block[0] = (void *)dummy_finalizer;
    void *large_block = hl_gc_alloc_gen(NULL, 2 * 1024 * 1024, MEM_KIND_NOPTR | MEM_ZERO);

    hl_type_virtual tv;
    memset(&tv, 0, sizeof(tv));
    tv.nfields = 0;
    tv.dataSize = 16;
    hl_type vt;
    memset(&vt, 0, sizeof(vt));
    vt.kind = HVIRTUAL;
    vt.virt = &tv;
    vvirtual *virt_block = hl_alloc_virtual(&vt);

    if (!check(!hl_gc_can_move(NULL) && !hl_gc_can_move(&local_var), "NULL/non-heap are non-movable")) return 1;
    if (!check(hl_gc_can_move(noptr_small), "small NOPTR block is movable")) return 1;
    if (!check(hl_gc_can_move(dyn_small), "small DYNAMIC block is movable")) return 1;
    hl_gc_pin(dyn_small);
    if (!check(!hl_gc_can_move(dyn_small), "pinned block is non-movable")) return 1;
    hl_gc_unpin(dyn_small);
    if (!check(hl_gc_can_move(dyn_small), "unpinned block is movable again")) return 1;
    if (!check(!hl_gc_can_move(fin_block), "MEM_KIND_FINALIZER block is non-movable")) return 1;
    if (!check(!hl_gc_can_move(raw_block), "MEM_KIND_RAW block is non-movable")) return 1;
    if (!check(!hl_gc_can_move(large_block), "large block is non-movable")) return 1;
    if (!check(!hl_gc_can_move(virt_block), "HVIRTUAL block is non-movable")) return 1;

    /* 5. Multi-threaded concurrent pin/unpin/identity-hash stress */
    const int nshared = 64;
    void *shared[64];
    for (int i = 0; i < nshared; i++) {
        shared[i] = hl_gc_alloc_gen(NULL, 48, MEM_KIND_NOPTR | MEM_ZERO);
        hl_gc_pin(shared[i]);
    }
    pthread_t threads[4];
    thread_ctx ctxs[4];
    for (int t = 0; t < 4; t++) {
        ctxs[t].shared = shared;
        ctxs[t].shared_count = nshared;
        ctxs[t].ok = 0;
        if (pthread_create(&threads[t], NULL, pin_hash_worker, &ctxs[t]) != 0) return 2;
    }
    for (int i = 0; i < 4; i++) hl_gc_major();
    for (int t = 0; t < 4; t++) {
        pthread_join(threads[t], NULL);
        if (!check(ctxs[t].ok, "concurrent thread pin/unpin/identity_hash")) return 1;
    }
    for (int i = 0; i < nshared; i++) hl_gc_unpin(shared[i]);

    puts("PASS: GC moving prerequisites (identity hash, relocation, pin table, movability, MT stress)");
    return 0;
}

int main(void) {
    int marker = 0;
    hl_global_init();
    hl_register_thread(&marker);
    int rc = run_tests();
    hl_global_free();
    return rc;
}
