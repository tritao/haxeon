/* Exercise block lookup through exact roots, and heap edges that
 * point inside a block, which keep nothing. Sizes cover fixed/variable classes and
 * dedicated large allocations. */
#ifdef _WIN32
#include <windows.h>
#else
#include <pthread.h>
#endif
#include <hl.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
HL_API void hl_gc_enable(bool);
static const int sizes[]={8,16,24,32,40,64,128,192,8192,1048568,1048576,1114112};
#define COUNT ((int)(sizeof(sizes)/sizeof(sizes[0])))
static void *roots[COUNT];
static void **invalid_holder;
static int finalized, verified;
static void finalize(void *p) { (void)p; finalized++; }
static void *setup(void *unused) {
 int marker; (void)unused; hl_register_thread(&marker);
 for(int i=0;i<COUNT;i++) {
  void **object=hl_gc_alloc_gen(NULL,sizes[i],MEM_KIND_RAW|MEM_ZERO);
  void **target=hl_gc_alloc_gen(NULL,3*sizeof(void*),MEM_KIND_FINALIZER|MEM_ZERO);
  target[0]=(void*)finalize; target[2]=(void*)(uintptr_t)(i+42);
  hl_gc_store_ref(object,target,&hlt_dyn);
  roots[i]=object;
 }
 invalid_holder=hl_gc_alloc_gen(NULL,8*sizeof(void*),MEM_KIND_RAW|MEM_ZERO);
 void **invalid=hl_gc_alloc_gen(NULL,3*sizeof(void*),MEM_KIND_FINALIZER|MEM_ZERO);
 invalid[0]=(void*)finalize;
 hl_gc_store_ref(invalid_holder,(char*)invalid+1,&hlt_dyn); // Unaligned interior heap edge.
 hl_gc_store_ref(invalid_holder+1,(char*)invalid+sizeof(void*),&hlt_dyn); // Aligned interior, same cached page.
 hl_unregister_thread(); return NULL;
}
static void *verify(void *unused) {
 int marker; (void)unused; hl_register_thread(&marker);
 verified=1;
 for(int i=0;i<COUNT;i++) {
  void **object=(void**)roots[i], **target=object[0];
  if(target[2]!=(void*)(uintptr_t)(i+42)) verified=0;
 }
 hl_unregister_thread(); return NULL;
}
static void worker(void *(*fn)(void*)) {
#ifdef _WIN32
 HANDLE t=CreateThread(NULL,0,(LPTHREAD_START_ROUTINE)fn,NULL,0,NULL); if(!t) hl_fatal("worker");
 hl_blocking(true); WaitForSingleObject(t,INFINITE); CloseHandle(t); hl_blocking(false);
#else
 pthread_t t; if(pthread_create(&t,NULL,fn,NULL)) hl_fatal("worker");
 hl_blocking(true); pthread_join(t,NULL); hl_blocking(false);
#endif
}
/* Allocate over 64 KiB for each small size. Check every byte, including
 * aligned interior addresses and the last byte before the next block. */
static void check_starts(int size, int count) {
 for(int n=0;n<count;n++) {
  unsigned char *ptr=hl_gc_alloc_gen(NULL,size,MEM_KIND_NOPTR|MEM_ZERO);
  for(int offset=0;offset<size;offset++) {
   if(hl_is_gc_ptr(ptr+offset)!=(offset==0))
    hl_fatal2("incorrect block start for size %d at offset %d",size,offset);
  }
 }
}
int main(void) {
 int marker; hl_global_init(); hl_register_thread(&marker); hl_gc_enable(false);
 for(int i=0;i<COUNT;i++) hl_add_root(&roots[i]);
 hl_add_root(&invalid_holder); worker(setup);
 // Heap fields and explicit roots take exact starts: the target reached only inside is finalized.
 hl_gc_major();
 if(finalized!=1) return 3;
 worker(verify); if(!verified) return 4;
 for(int i=0;i<COUNT;i++) roots[i]=NULL;
 invalid_holder=NULL;
 for(int i=0;i<6;i++) hl_gc_major();
 if(finalized!=COUNT+1) return 6;
 for(int i=0;i<COUNT;i++) hl_remove_root(&roots[i]);
 hl_remove_root(&invalid_holder);
 for(int size=8;size<=256;size+=8) check_starts(size,65536/size+1);
 check_starts(513,128);
 check_starts(8193,8);
 check_starts(1114112,1);
 hl_unregister_thread(); hl_global_free();
 puts("PASS: block lookup across size classes, exact roots and heap edges");
 return 0;
}
