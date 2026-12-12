// Loaded only into the measured HashLink process. Read counters before VM teardown.
#include <stdio.h>
#include <stdlib.h>

typedef unsigned long long counter;
extern void hl_gc_profile_stats(counter *, counter *, counter *, counter *, counter *);

static void report(void) {
    counter bytes, allocations, heap, majors, mark_us;
    hl_gc_profile_stats(&bytes, &allocations, &heap, &majors, &mark_us);
    fprintf(stderr, "bytes=%llu allocations=%llu heap=%llu majors=%llu mark_us=%llu\n",
            bytes, allocations, heap, majors, mark_us);
}

__attribute__((constructor)) static void register_report(void) {
    atexit(report);
}
