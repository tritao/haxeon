/* Runs the Mach-O side of native/aot/hlc_stack*.c on Linux (../test-macho-stack.sh): it stands in for the loader, with the header
 * of the fixture's executable where the program's own would be, and prints the frames at the given addresses of the fixture. */
#include "hlc_stack_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* What the program and the VM give hlc_stack.c: nothing here calls into it. */
hl_setup_t hl_setup;
const hlc_function_name hlc_function_names[] = {{0, 0}};
const int hlc_function_name_count = 0;
const unsigned long long hlc_c_names[1];
const unsigned long long hlc_qualified_names[1];
const int hlc_qualified_name_starts[1];
const char *const hlc_source_paths[] = {"Main.hx"};
const int hlc_source_path_count = 1;
int hl_from_utf8( uchar *out, int outLen, const char *str ) { (void)out; (void)outLen; (void)str; return 0; }
int usprintf( uchar *out, int size, const uchar *format, ... ) { (void)out; (void)size; (void)format; return 0; }
hl_thread_info *hl_get_thread( void ) { return NULL; }
void hx_set_frame_expander( int (*expand)( void **frames, int count, void **out, int size ) ) { (void)expand; }

/* The fixture's header is copied here; the script places the section's bounds at their offsets from it. */
__asm__(".data\n.balign 16\n.globl _mh_execute_header\n_mh_execute_header:\n.zero 65536\n.text");
extern unsigned char header[65536] __asm__("_mh_execute_header");

static const char *program;

int _NSGetExecutablePath( char *buffer, uint32_t *size ) {
	snprintf(buffer, *size, "%s", program);
	return 0;
}

static const char *base_name( const char *path ) {
	const char *slash = path ? strrchr(path, '/') : NULL;
	return slash ? slash + 1 : path ? path : "?";
}

/* harness FIXTURE ADDRESS...: a line per address, `NAME FILE:LINE` for each frame from the innermost, joined by " < ". */
int main( int argc, char **argv ) {
	if( argc < 2 ) return 2;
	program = argv[1];
	FILE *file = fopen(program, "rb");
	if( !file || fread(header, 1, sizeof(header), file) < sizeof(struct mach_header_64) ) return 2;
	fclose(file);
	const struct segment_command_64 *text = (const struct segment_command_64*)
		hlc_macho_command(&_mh_execute_header, 65536, LC_SEGMENT_64, sizeof(*text), "__TEXT");
	if( !text ) return 2;
	uintptr_t slide = (uintptr_t)header - (uintptr_t)text->vmaddr;
	for(int i=2;i<argc;i++) {
		// A return address, just past the call.
		void *address = (void*)((uintptr_t)strtoull(argv[i], NULL, 16) + slide + 4);
		const char *path = NULL;
		int line = 0, column = 0;
		if( !hlc_line_of(address, &path, &line, &column) ) { printf("?\n"); continue; }
		for(int scope = hlc_scope_at(address);scope >= 0;scope = HLC_SCOPE(scope)->parent) {
			hlc_scope *s = HLC_SCOPE(scope);
			printf("%s %s:%d", s->name ? s->name : "?", base_name(path), line);
			if( s->parent >= 0 ) {
				printf(" < ");
				path = hlc_call_file(s);
				line = s->call_line;
			}
		}
		printf("\n");
	}
	return 0;
}
