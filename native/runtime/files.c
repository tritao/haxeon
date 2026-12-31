#include "runtime.h"
#include "hlprof.h"

extern vbyte *hl_sys_get_cwd( void );
extern void hl_sys_profile_span( int code, uchar *name );
extern void hl_sys_profile_event( int code, vbyte *data, int dataLen );
extern void hl_sys_profile_counter( uchar *name, double value );
extern void hl_sys_profile_frame( int kind, int frame_set );
extern vbyte *hl_sys_exe_path( void );
extern bool hl_sys_set_cwd( vbyte *path );

#ifdef HL_WIN
#include <wchar.h>
#else
#include <dirent.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

char *hx_utf8_copy( vstring *value ) {
	if( value == NULL || value->bytes == NULL ) {
		char *empty = (char *)malloc(1);
		if( empty == NULL ) hl_error("Could not allocate UTF-8 string");
		empty[0] = 0;
		return empty;
	}
	size_t length = (size_t)value->length;
	char *result = (char *)malloc(length + 1);
	if( result == NULL ) hl_error("Could not allocate UTF-8 string");
	memcpy(result,value->bytes,length);
	result[length] = 0;
	return result;
}

vbyte *hx_platform_argument( vstring *value, char **owned ) {
#ifdef HL_WIN
	*owned = NULL;
	return (vbyte *)hx_string_ustr(value);
#else
	*owned = hx_utf8_copy(value);
	return (vbyte *)*owned;
#endif
}

vstring *hx_string_from_platform( vbyte *value ) {
	if( value == NULL ) return NULL;
#ifdef HL_WIN
	return hx_string_of_ustr((const uchar *)value);
#else
	return hx_string_from_utf8((const char *)value);
#endif
}

/* The VM drops spans and counters while nothing records: checked here too, before the name is copied to the heap for it. */
HL_PRIM void HL_NAME(__sys_profile_span)( int code, vstring *name ) {
	if( !hl_prof_on ) return;
	hl_sys_profile_span(code,(uchar *)hx_string_ustr(name));
}
DEFINE_PRIM(_VOID,__sys_profile_span,_I32 _STRING);

HL_PRIM void HL_NAME(__sys_profile_counter)( vstring *name, double value ) {
	if( !hl_prof_on ) return;
	hl_sys_profile_counter((uchar *)hx_string_ustr(name),value);
}
DEFINE_PRIM(_VOID,__sys_profile_counter,_STRING _F64);

HL_PRIM void HL_NAME(__sys_profile_frame)( int kind, int frame_set ) {
	hl_sys_profile_frame(kind,frame_set);
}
DEFINE_PRIM(_VOID,__sys_profile_frame,_I32 _I32);

HL_PRIM void HL_NAME(__sys_thread_set_name)( vstring *name ) {
	hl_thread_set_name(hl_thread_current(),name == NULL ? "" : hx_string_utf8(name));
}
DEFINE_PRIM(_VOID,__sys_thread_set_name,_STRING);

HL_PRIM vstring *HL_NAME(__sys_get_cwd)( void ) {
	return hx_string_from_platform(hl_sys_get_cwd());
}
DEFINE_PRIM(_STRING,__sys_get_cwd,_NO_ARG);

HL_PRIM vstring *HL_NAME(__sys_exe_path)( void ) {
	return hx_string_from_platform(hl_sys_exe_path());
}
DEFINE_PRIM(_STRING,__sys_exe_path,_NO_ARG);

HL_PRIM bool HL_NAME(__sys_set_cwd)( vstring *path ) {
	char *owned;
	vbyte *argument = hx_platform_argument(path,&owned);
	bool result = hl_sys_set_cwd(argument);
	free(owned);
	return result;
}
DEFINE_PRIM(_BOOL,__sys_set_cwd,_STRING);

void hx_directory_entries_reserve( varray **array, vstring ***current, int *capacity, int needed, int used ) {
	if( needed <= *capacity ) return;
	int next_capacity = *capacity == 0 ? 32 : *capacity * 2;
	while( next_capacity < needed ) next_capacity *= 2;
	varray *next = hl_alloc_array(hl_string_type,next_capacity);
	vstring **storage = hl_aptr(next,vstring *);
	if( *current != NULL ) memcpy(storage,*current,(size_t)used * sizeof(vstring*));
	*array = next;
	*current = storage;
	*capacity = next_capacity;
}

/* A file's version, for telling whether it was written between two looks: eight 32-bit integers written to `out`, the size
   (low, high), the modification and status-change times (seconds, nanoseconds; on Windows the last write's FILETIME halves and
   zeroes), the inode and the device. `path` is UTF-8 with a terminating zero. False when there is no file. */
static bool hx_file_version( const char *path, vbyte *out ) {
	int values[8];
	memset(values, 0, sizeof(values));
#ifdef HL_WIN
	int length = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0);
	if( length <= 0 ) return false;
	wchar_t *wide = (wchar_t *)malloc(sizeof(wchar_t) * length);
	if( wide == NULL ) hl_error("Could not allocate path");
	MultiByteToWideChar(CP_UTF8, 0, path, -1, wide, length);
	WIN32_FILE_ATTRIBUTE_DATA data;
	BOOL found = GetFileAttributesExW(wide, GetFileExInfoStandard, &data);
	free(wide);
	if( !found ) return false;
	values[0] = (int)data.nFileSizeLow;
	values[1] = (int)data.nFileSizeHigh;
	values[2] = (int)data.ftLastWriteTime.dwHighDateTime;
	values[3] = (int)data.ftLastWriteTime.dwLowDateTime;
#else
	struct stat info;
	if( stat(path, &info) != 0 ) return false;
	values[0] = (int)((unsigned long long)info.st_size & 0xFFFFFFFFu);
	values[1] = (int)((unsigned long long)info.st_size >> 32);
#ifdef __APPLE__
	values[2] = (int)info.st_mtimespec.tv_sec;
	values[3] = (int)info.st_mtimespec.tv_nsec;
	values[4] = (int)info.st_ctimespec.tv_sec;
	values[5] = (int)info.st_ctimespec.tv_nsec;
#else
	values[2] = (int)info.st_mtim.tv_sec;
	values[3] = (int)info.st_mtim.tv_nsec;
	values[4] = (int)info.st_ctim.tv_sec;
	values[5] = (int)info.st_ctim.tv_nsec;
#endif
	values[6] = (int)info.st_ino;
	values[7] = (int)info.st_dev;
#endif
	memcpy(out, values, sizeof(values));
	return true;
}

HL_PRIM bool HL_NAME(__sys_file_version)( vbyte *path, vbyte *out ) {
	return hx_file_version((const char *)path, out);
}
DEFINE_PRIM(_BOOL,__sys_file_version,_BYTES _BYTES);

HL_PRIM bool HL_NAME(__sys_file_version_string)( vstring *path, vbyte *out ) {
	return path != NULL && hx_file_version(hx_string_utf8(path), out);
}
DEFINE_PRIM(_BOOL,__sys_file_version_string,_STRING _BYTES);

extern void hl_gc_dump_memory( const char *filename );
extern void hl_gc_census_dump( const char *filename );
extern void hl_gc_census( vbyte *label );

/*
 * The collector takes a NUL-terminated UTF-8 path on every platform; taking a String here keeps that out of every caller.
 *
 * The three natives that walk the heap copy it with hx_utf8_copy, not HX_UTF8_BEGIN: their frame is live while the walk
 * scans the stack, and the unwritten rest of a buffer on it keeps whatever pointers earlier calls left there, so the walk
 * reports, as held by the stack, objects the program released.
 */
HL_PRIM void HL_NAME(__gc_dump_memory)( vstring *path ) {
	char *native_path = hx_utf8_copy(path);
	hl_gc_dump_memory(native_path);
	free(native_path);
}
DEFINE_PRIM(_VOID,__gc_dump_memory,_STRING);

extern void hl_gc_stats( double *total_allocated, double *allocation_count, double *current_memory );

/* HashLink's GC counters, as hl.Gc.stats reads them: bytes allocated in total, allocations made, and current heap bytes. */
HL_PRIM varray *HL_NAME(__gc_stats)( void ) {
	double total = 0, count = 0, memory = 0;
	hl_gc_stats(&total, &count, &memory);
	varray *result = hl_alloc_array(&hlt_f64, 3);
	double *values = hl_aptr(result, double);
	values[0] = total;
	values[1] = count;
	values[2] = memory;
	return result;
}
DEFINE_PRIM(_ARR,__gc_stats,_NO_ARG);

HL_PRIM void HL_NAME(__gc_census_dump)( vstring *path ) {
	char *native_path = hx_utf8_copy(path);
	hl_gc_census_dump(native_path);
	free(native_path);
}
DEFINE_PRIM(_VOID,__gc_census_dump,_STRING);

/* The census collects first: it sees what a full collection keeps (__collector_collect_fully), so it clears the dead stack too. */
HL_PRIM void HL_NAME(__gc_census)( vstring *label ) {
	char *native_label = hx_utf8_copy(label);
	hx_clear_dead_stack();
	hl_gc_census((vbyte *)native_label);
	free(native_label);
}
DEFINE_PRIM(_VOID,__gc_census,_STRING);

extern vbyte *hl_sys_hl_file(void);
HL_PRIM vstring *HL_NAME(__sys_program_path)(void) {
  return hx_string_from_platform(hl_sys_hl_file());
}
DEFINE_PRIM(_STRING,__sys_program_path,_NO_ARG);

/* The build id linked into a program compiled ahead of time, which its start (native/aot/hlc_main.c) gives before anything
 * runs; NULL for a module the VM runs. */
static const char *program_build_id = NULL;

HL_PRIM void hx_set_program_build_id(const char *id) {
  program_build_id = id;
}

HL_PRIM vstring *HL_NAME(__sys_program_build_id)(void) {
  return program_build_id == NULL ? NULL : hx_string_from_utf8(program_build_id);
}
DEFINE_PRIM(_STRING,__sys_program_build_id,_NO_ARG);
