#include <hl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern int hl_ptr_compare(vdynamic *a, vdynamic *b);
extern void *hl_hoalloc(void);
extern void hl_hoset(void *m, vdynamic *key, vdynamic *val);
extern vdynamic *hl_hoget(void *m, vdynamic *key);
extern bool hl_hoexists(void *m, vdynamic *key);
extern void *hl_hialloc(void);
extern void hl_hiset(void *m, int key, vdynamic *val);
extern vdynamic *hl_higet(void *m, int key);

static int check(int condition, const char *message) {
    if (!condition) fprintf(stderr, "FAIL: %s\n", message);
    return condition;
}

static hl_type *g_closure_args[1] = { &hlt_dyn };
static hl_type_fun g_closure_tf = { g_closure_args, &hlt_void, 1, NULL, {0} };
static hl_type g_closure_type = { .kind = HFUN, .fun = &g_closure_tf };

static void dummy_closure_fn(void *val) {
    (void)val;
}

/* Global root slots (exact roots updated by HL_GC_MOVE_STRESS, invisible to stack scan). */
static void *g_obj_map = NULL;
static void *g_int_map = NULL;
static void **g_ptr_arr = NULL;
static vdynobj *g_dynobj = NULL;
static vclosure *g_closure = NULL;
static vdynamic *g_pinned = NULL;
static vdynamic *g_key_a = NULL;
static vdynamic *g_key_b = NULL;

static int g_field_id = 0;

/* Separate noinline helper so temporary pointers are wiped from the C stack before hl_gc_major(). */
#if defined(__GNUC__) || defined(__clang__)
__attribute__((noinline))
#endif
static void build_graph(uintptr_t *orig_pinned_addr, int *orig_cmp, unsigned int *orig_ha, unsigned int *orig_hb) {
    g_obj_map = hl_hoalloc();
    g_int_map = hl_hialloc();

    /* Pointer array storage (hlt_array_storage): word 0 is &hlt_array_storage, words 1..64 are pointers. */
    const int n = 64;
    void **arr = (void **)hl_gc_alloc_gen(&hlt_array_storage, (n + 1) * (int)sizeof(void *), MEM_KIND_DYNAMIC | MEM_ZERO);
    arr[0] = &hlt_array_storage;
    for (int i = 0; i < n; i++) {
        vdynamic *k = hl_alloc_dynamic(&hlt_i32);
        vdynamic *v = hl_alloc_dynamic(&hlt_i32);
        k->v.i = 1000 + i;
        v->v.i = 2000 + i;
        arr[1 + i] = k;
        hl_hoset(g_obj_map, k, v);
        hl_hiset(g_int_map, i, v);
    }
    g_ptr_arr = arr;

    g_key_a = (vdynamic *)arr[1];
    g_key_b = (vdynamic *)arr[2];
    *orig_ha = hl_gc_identity_hash(g_key_a);
    *orig_hb = hl_gc_identity_hash(g_key_b);
    *orig_cmp = hl_ptr_compare(g_key_a, g_key_b);

    /* Dynamic object with both scalar and pointer fields */
    g_dynobj = hl_alloc_dynobj();
    g_field_id = hl_hash_utf8("payload");
    hl_dyn_setp((vdynamic *)g_dynobj, g_field_id, &hlt_dyn, arr[5]);
    hl_dyn_seti((vdynamic *)g_dynobj, hl_hash_utf8("tag"), &hlt_i32, 4242);

    /* Closure capturing a heap object */
    vdynamic *cap = hl_alloc_dynamic(&hlt_i32);
    cap->v.i = 7777;
    g_closure = hl_alloc_closure_ptr(&g_closure_type, (void *)dummy_closure_fn, cap);

    /* Explicitly pinned object: must NOT change address */
    g_pinned = hl_alloc_dynamic(&hlt_i32);
    g_pinned->v.i = 9999;
    hl_gc_pin(g_pinned);
    *orig_pinned_addr = (uintptr_t)g_pinned;
}

#if defined(__GNUC__) || defined(__clang__)
__attribute__((noinline))
#endif
static void scrub_stack(void) {
    volatile char pad[4096];
    memset((void *)pad, 0, sizeof(pad));
}

static int run_stress(void) {
    hl_add_root(&g_obj_map);
    hl_add_root(&g_int_map);
    hl_add_root(&g_ptr_arr);
    hl_add_root(&g_dynobj);
    hl_add_root(&g_closure);
    hl_add_root(&g_pinned);
    hl_add_root(&g_key_a);
    hl_add_root(&g_key_b);

    uintptr_t orig_pinned_addr = 0;
    int orig_cmp = 0;
    unsigned int orig_ha = 0, orig_hb = 0;
    build_graph(&orig_pinned_addr, &orig_cmp, &orig_ha, &orig_hb);
    uintptr_t orig_arr_masked = ((uintptr_t)g_ptr_arr) ^ (uintptr_t)0x5A5A5A5A5A5A5A5AULL;
    uintptr_t orig_closure_masked = ((uintptr_t)g_closure) ^ (uintptr_t)0x5A5A5A5A5A5A5A5AULL;

    scrub_stack();

    /* Run 3 full collections under HL_GC_MOVE_STRESS=1 */
    for (int round = 0; round < 3; round++) {
        hl_gc_major();
        if (!check((uintptr_t)g_pinned == orig_pinned_addr && g_pinned->v.i == 9999,
                   "pinned block stayed at its original address")) return 1;
    }

    int64 total_moved = hl_gc_move_stress_moved_count();
    if (!check(total_moved > 100, "HL_GC_MOVE_STRESS actually moved > 100 blocks")) return 1;
    if (!check((((uintptr_t)g_ptr_arr) ^ (uintptr_t)0x5A5A5A5A5A5A5A5AULL) != orig_arr_masked, "pointer array moved to a new address")) return 1;
    if (!check((((uintptr_t)g_closure) ^ (uintptr_t)0x5A5A5A5A5A5A5A5AULL) != orig_closure_masked, "closure moved to a new address")) return 1;

    /* Verify ObjectMap and IntMap after multiple moves */
    for (int i = 0; i < 64; i++) {
        vdynamic *k = (vdynamic *)g_ptr_arr[1 + i];
        if (!check(k != NULL && k->v.i == 1000 + i, "pointer array element intact after moves")) return 1;
        if (!check(hl_hoexists(g_obj_map, k), "ObjectMap key lookup succeeds after moves")) return 1;
        vdynamic *v = hl_hoget(g_obj_map, k);
        if (!check(v != NULL && v->v.i == 2000 + i, "ObjectMap value intact after moves")) return 1;
        vdynamic *vi = hl_higet(g_int_map, i);
        if (!check(vi == v && vi->v.i == 2000 + i, "IntMap value matches moved ObjectMap value")) return 1;
    }

    /* Verify identity hash & hl_ptr_compare invariance */
    if (!check(hl_gc_identity_hash(g_key_a) == orig_ha && hl_gc_identity_hash(g_key_b) == orig_hb,
               "identity hashes preserved across multiple moves")) return 1;
    if (orig_ha != orig_hb) {
        if (!check(hl_ptr_compare(g_key_a, g_key_b) == orig_cmp,
                   "hl_ptr_compare order preserved across multiple moves")) return 1;
    }

    /* Verify vdynobj fields & closure capture */
    vdynamic *payload = (vdynamic *)hl_dyn_getp((vdynamic *)g_dynobj, g_field_id, &hlt_dyn);
    int tag = hl_dyn_geti((vdynamic *)g_dynobj, hl_hash_utf8("tag"), &hlt_i32);
    if (!check(payload == (vdynamic *)g_ptr_arr[5] && payload->v.i == 1004 && tag == 4242,
               "vdynobj pointer and scalar fields intact after moves")) return 1;
    vdynamic *cap = (vdynamic *)g_closure->value;
    if (!check(cap != NULL && cap->v.i == 7777, "closure captured value intact after moves")) return 1;

    hl_gc_unpin(g_pinned);
    hl_remove_root(&g_key_b);
    hl_remove_root(&g_key_a);
    hl_remove_root(&g_pinned);
    hl_remove_root(&g_closure);
    hl_remove_root(&g_dynobj);
    hl_remove_root(&g_ptr_arr);
    hl_remove_root(&g_int_map);
    hl_remove_root(&g_obj_map);

    printf("PASS: HL_GC_MOVE_STRESS moved %lld blocks across 3 collections (ObjectMap, IntMap, vdynobj, closure, array, pin)\n",
           (long long)total_moved);
    return 0;
}

int main(void) {
    int marker = 0;
    hl_global_init();
    hl_register_thread(&marker);
    int rc = run_stress();
    hl_global_free();
    return rc;
}
