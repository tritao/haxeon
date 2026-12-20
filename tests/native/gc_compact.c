/* hl_gc_compact: gives back the pages a phase's survivors lie scattered over, keeps what it moves, moves nothing when those
   pages would give back less than it is asked to, and moves nothing in a process that hashed an object by its address. */
#include <hl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern void *hl_hoalloc(void);
extern void hl_hoset(void *m, vdynamic *key, vdynamic *val);
extern vdynamic *hl_hoget(void *m, vdynamic *key);
extern double hl_gc_heap_bytes(void);

#define SURVIVORS 4000
#define EVERY 50
#define MEGABYTE (1024.0 * 1024.0)

static void **g_kept = NULL;   /* pointer array: the survivors, boxed integers */
static void **g_bytes = NULL;  /* pointer array: a pointer-free block per survivor, some of them of several blocks */
static void *g_map = NULL;     /* object map: survivor to survivor */
static unsigned int g_hashes[SURVIVORS];

#if defined(__GNUC__) || defined(__clang__)
#define NOINLINE __attribute__((noinline))
#else
#define NOINLINE
#endif

static int check(int condition, const char *message) {
    if (!condition) fprintf(stderr, "FAIL: %s\n", message);
    return condition;
}

static int bytes_of(int i) {
    return 16 + (i * 37) % 900;
}

static void **pointer_array(void) {
    void **made = (void **)hl_gc_alloc_gen(&hlt_array_storage, (SURVIVORS + 1) * (int)sizeof(void *), MEM_KIND_DYNAMIC | MEM_ZERO);
    made[0] = &hlt_array_storage;
    return made;
}

/* One phase: `EVERY` blocks are allocated for each that survives it. */
static NOINLINE void phase(int round) {
    g_kept = pointer_array();
    g_bytes = pointer_array();
    g_map = hl_hoalloc();
    for (int i = 0; i < SURVIVORS; i++) {
        vdynamic *kept = NULL;
        unsigned char *bytes = NULL;
        for (int j = 0; j < EVERY; j++) {
            kept = hl_alloc_dynamic(&hlt_i32);
            kept->v.i = -1;
            bytes = (unsigned char *)hl_gc_alloc_noptr(bytes_of(i));
        }
        kept->v.i = round * SURVIVORS + i;
        memset(bytes, i & 0xFF, bytes_of(i));
        g_kept[1 + i] = kept;
        g_bytes[1 + i] = bytes;
        hl_hoset(g_map, kept, kept);
        g_hashes[i] = hl_gc_identity_hash(kept);
    }
}

static NOINLINE void scrub_stack(void) {
    volatile char pad[16384];
    memset((void *)pad, 0, sizeof(pad));
}

static NOINLINE int intact(int round) {
    for (int i = 0; i < SURVIVORS; i++) {
        vdynamic *kept = (vdynamic *)g_kept[1 + i];
        unsigned char *bytes = (unsigned char *)g_bytes[1 + i];
        if (!check(kept->t == &hlt_i32 && kept->v.i == round * SURVIVORS + i, "a survivor kept its value")) return 0;
        for (int b = 0; b < bytes_of(i); b++)
            if (!check(bytes[b] == (i & 0xFF), "a pointer-free survivor kept its bytes")) return 0;
        if (!check(hl_gc_identity_hash(kept) == g_hashes[i], "a survivor kept its hash")) return 0;
        if (!check(hl_hoget(g_map, kept) == kept, "the map finds a survivor by identity")) return 0;
    }
    return 1;
}

static NOINLINE int moved_from(void **before) {
    int moved = 0;
    for (int i = 0; i < SURVIVORS; i++)
        if (before[i] != (void *)~(uintptr_t)g_kept[1 + i]) moved++;
    return moved;
}

/* Addresses complemented, so the stack and this array name no block. */
static void *g_before[SURVIVORS];

static NOINLINE void note_addresses(void) {
    for (int i = 0; i < SURVIVORS; i++) g_before[i] = (void *)~(uintptr_t)g_kept[1 + i];
}

static int compacts(void) {
    if (!check(hl_gc_allow_moving(), "a process that hashed nothing may move")) return 1;
    for (int round = 0; round < 4; round++) {
        phase(round);
        scrub_stack();
        hl_gc_major();
        double scattered = hl_gc_heap_bytes();
        note_addresses();
        scrub_stack();
        if (!check(!hl_gc_compact(0, 0, 0), "with nothing to copy it only collects")) return 1;
        if (!check(moved_from(g_before) == 0, "nothing moved beyond the copy limit")) return 1;
        scrub_stack();
        if (!check(!hl_gc_compact(64 * MEGABYTE, 2 * scattered, 0), "pages freeing less than the floor stay")) return 1;
        scrub_stack();
        if (!check(!hl_gc_compact(64 * MEGABYTE, 0, 1), "pages freeing less than that part of the heap stay")) return 1;
        if (!check(moved_from(g_before) == 0, "nothing moved for a give-back under what was asked")) return 1;
        scrub_stack();
        if (!check(hl_gc_compact(64 * MEGABYTE, 0, 0), "compacts")) return 1;
        hl_gc_trim();
        double compacted = hl_gc_heap_bytes();
        if (!check(moved_from(g_before) > SURVIVORS / 2, "the survivors moved")) return 1;
        if (!check(compacted < scattered / 2, "the pages they left went back")) {
            fprintf(stderr, "%.1f MB before, %.1f MB after\n", scattered / MEGABYTE, compacted / MEGABYTE);
            return 1;
        }
        if (!intact(round)) return 1;
        /* What the copies left of their runs is handed out again. */
        for (int i = 0; i < 100000; i++) memset(hl_gc_alloc_noptr(24 + (i % 200)), 0xEE, 24 + (i % 200));
        if (!intact(round)) return 1;
        scrub_stack();
        hl_gc_major();
        if (!intact(round)) return 1;
        if (round == 3)
            printf("PASS: compaction gave back %.1f of %.1f MB and kept every survivor\n",
                   (scattered - compacted) / MEGABYTE, scattered / MEGABYTE);
    }
    return 0;
}

static int refuses(void) {
    phase(0);
    hl_gc_obj_hash(g_kept[1]);
    note_addresses();
    scrub_stack();
    if (!check(!hl_gc_allow_moving(), "an object hashed by its address forbids moving")) return 1;
    if (!check(!hl_gc_compact(64 * MEGABYTE, 0, 0), "compaction says it only collected")) return 1;
    if (!check(moved_from(g_before) == 0, "nothing moved")) return 1;
    if (!intact(0)) return 1;
    printf("PASS: nothing moves once an object was hashed by its address\n");
    return 0;
}

int main(int argc, char **argv) {
    int marker = 0, rc;
    hl_global_init();
    hl_register_thread(&marker);
    hl_add_root(&g_kept);
    hl_add_root(&g_bytes);
    hl_add_root(&g_map);
    rc = argc > 1 && strcmp(argv[1], "refuse") == 0 ? refuses() : compacts();
    hl_remove_root(&g_map);
    hl_remove_root(&g_bytes);
    hl_remove_root(&g_kept);
    hl_global_free();
    return rc;
}
