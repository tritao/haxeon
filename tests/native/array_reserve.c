#include <hlmodule.h>
#include <stdio.h>

extern int realtime___array_push_i32(varray *, int);
extern int realtime___array_push_ref(varray *, vdynamic *);
extern void realtime___array_reserve(varray *, int);
extern varray *realtime___value_array_alloc(int, hl_type *, int, int, int, bool);

#define CHECK(expr) do { if( !(expr) ) { fprintf(stderr,"FAIL line %d: %s\n",__LINE__,#expr); return 1; } } while(0)

static int check_reserve(varray *array) {
	CHECK(array->size == 2 && array->capacity < 100);
	realtime___array_reserve(array,100);
	CHECK(array->capacity >= 100 && array->size == 2);
	vbyte *data = array->data;
	int capacity = array->capacity;
	realtime___array_reserve(array,capacity);
	realtime___array_reserve(array,3);
	realtime___array_reserve(array,-1);
	CHECK(array->size == 2 && array->capacity == capacity && array->data == data);
	return 0;
}

static int check_empty(void) {
	varray *ints = hl_alloc_array(&hlt_i32,0);
	varray *refs = hl_alloc_array(&hlt_dyn,0);
	CHECK(ints != refs && ints->capacity == 0 && refs->capacity == 0);
	CHECK(ints->data != NULL && ints->data == refs->data);
	realtime___array_reserve(ints,0);
	hl_gc_major();
	CHECK(ints->data == refs->data && ints->size == 0);
	CHECK(realtime___array_push_i32(ints,42) == 1);
	CHECK(ints->data != refs->data && refs->size == 0 && refs->capacity == 0);
	realtime___array_reserve(refs,16);
	CHECK(refs->size == 0 && refs->capacity >= 16);
	CHECK(realtime___array_push_ref(refs,(vdynamic*)ints) == 1);
	hl_gc_major();
	CHECK(hl_aptr(refs,varray*)[0] == ints && hl_aptr(ints,int)[0] == 42);
	return 0;
}

int main(void) {
	int marker = 0;
	hl_global_init();
	hl_register_thread(&marker);
	CHECK(check_empty() == 0);
	varray *ints = hl_alloc_array(&hlt_i32,2);
	hl_aptr(ints,int)[1] = 42;
	CHECK(check_reserve(ints) == 0);
	CHECK(hl_aptr(ints,int)[1] == 42);
	hl_type element = { .kind = HSTRUCT };
	CHECK(check_reserve(realtime___value_array_alloc(2,&element,32,1,64,true)) == 0);
	puts("PASS: capacity hints reserve ordinary and inline array storage without resizing");
	return 0;
}
