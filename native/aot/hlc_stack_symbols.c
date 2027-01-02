/* Binary image/debug-section mapping (ELF, Mach-O dSYM, PE), DWARF `.debug_line` decoding, MSVC PDB / DbgHelp queries, and
 * compiler IR inline-table (`hlc_inline_table`) resolution for ahead-of-time stack traces (`hlc_stack.c`). */
#include "hlc_stack_internal.h"

#if defined(HLC_STACK_DWARF) || defined(HLC_STACK_PDB)
#include "hlc_inflate.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef HLC_STACK_POSIX
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#ifdef HLC_STACK_ELF
#include <elf.h>
#include <link.h>
#else
#include <dirent.h>
#include <limits.h>
#include <mach-o/dyld.h>
#endif
#endif

/* IR-inlined frames. image.c defines the table when a function has inlined code; a C file written without it links against
 * this empty one. */
#if defined(_MSC_VER)
extern const unsigned long long hlc_inline_table[];
const unsigned long long hlc_inline_table_none[3] = { 0 };
#pragma comment(linker, "/alternatename:hlc_inline_table=hlc_inline_table_none")
#else
__attribute__((weak)) const unsigned long long hlc_inline_table[3] = { 0 };
#endif

#define HLC_INLINE_MAGIC 0x4E495848 // "HXIN"

typedef struct { int slot, name, first_row; } hlc_inline_function;

/* The table of `compiler.backend.c.CInlineTable`: its numbers inflated and undone into one array, which these point into.
 * `present` is whether there is one to read; it is read, by hlc_inline_load, when a frame is first named. */
static struct {
	bool present, loaded;
	const hlc_inline_function *functions;
	const int *files, *frame_names, *frame_files, *frame_lines, *frame_parents, *row_lines, *row_columns, *row_files, *row_frames;
	const char *strings;
	int function_count, frame_count, row_count;
} hlc_inline;

#define HLC_VIRTUAL_CHUNK 1024
static hlc_virtual **hlc_virtual_chunks;
static int hlc_virtual_chunk_count, hlc_virtual_used = HLC_VIRTUAL_CHUNK;
/* Each row's frames, made when first needed: they depend on nothing else. The array of them is made when the first is. */
static hlc_virtual **hlc_row_frames;

HLC_STACK_INTERNAL bool hlc_inline_is_present( void ) {
	return hlc_inline.present;
}

HLC_STACK_INTERNAL void hlc_inline_open( void ) {
	const int *volatile header = (const int*)hlc_inline_table; // volatile: the definition this one is weak for is not empty
	const int *words = header;
	hlc_inline.present = words[0] == HLC_INLINE_MAGIC && words[1] == 2; // little-endian, as every target
}

/* The next zigzag LEB128 number; `*p` is left past `end` when the bytes end first. */
static int hlc_inline_number( const unsigned char **p, const unsigned char *end ) {
	uint32_t value = 0;
	for(int shift=0;shift<32 && *p < end;shift+=7) {
		unsigned char byte = *(*p)++;
		value |= (uint32_t)(byte & 0x7F) << shift;
		if( !(byte & 0x80) ) return (int)(value >> 1) ^ -(int)(value & 1);
	}
	*p = end + 1;
	return 0;
}

static bool hlc_inline_read( void ) {
	const int *words = (const int*)hlc_inline_table;
	size_t packed = (size_t)words[2], size = (size_t)words[3];
	unsigned char *raw = (unsigned char*)malloc(size); // kept: the strings are in it
	if( !raw || !hlc_inflate_zlib((const unsigned char*)(words + 4), packed, raw, size) ) { free(raw); return false; }
	const unsigned char *p = raw, *end = raw + size;
	int functions = hlc_inline_number(&p, end), files = hlc_inline_number(&p, end), frames = hlc_inline_number(&p, end),
		rows = hlc_inline_number(&p, end);
	size_t count = 3 * (size_t)functions + (size_t)files + 4 * (size_t)frames + 4 * (size_t)rows;
	int *numbers = p <= end && count < size ? (int*)malloc(count * sizeof(int)) : NULL;
	if( !numbers ) { free(raw); return false; }
	for(size_t i=0;i<count;i++) numbers[i] = hlc_inline_number(&p, end);
	if( p > end ) { free(numbers); free(raw); return false; }
	hlc_inline.functions = (const hlc_inline_function*)numbers;
	hlc_inline.files = numbers + 3 * functions;
	hlc_inline.frame_names = hlc_inline.files + files;
	hlc_inline.frame_files = hlc_inline.frame_names + frames;
	hlc_inline.frame_lines = hlc_inline.frame_files + frames;
	int *parents = numbers + (hlc_inline.frame_lines - numbers) + frames, *lines = parents + frames, *columns = lines + rows,
		*row_files = columns + rows, *row_frames = row_files + rows;
	for(int i=0;i<frames;i++) parents[i] = parents[i] ? i - parents[i] : -1;
	for(int i=1;i<rows;i++) {
		lines[i] += lines[i - 1];
		row_frames[i] += row_frames[i - 1];
	}
	hlc_inline.frame_parents = parents;
	hlc_inline.row_lines = lines;
	hlc_inline.row_columns = columns;
	hlc_inline.row_files = row_files;
	hlc_inline.row_frames = row_frames;
	hlc_inline.strings = (const char*)p;
	hlc_inline.function_count = functions;
	hlc_inline.frame_count = frames;
	hlc_inline.row_count = rows;
	return true;
}

/* Whether there are rows to look in, reading the table the first time. Called with the DWARF/DbgHelp lock held. */
static bool hlc_inline_load( void ) {
	if( hlc_inline.present && !hlc_inline.loaded ) {
		hlc_inline.loaded = true;
		hlc_inline.present = hlc_inline_read();
	}
	return hlc_inline.present;
}

/* The row of the inlined code of the function in `slot` at `file`:`line` and C column `column`, or -1 for its own code: of
 * that line's rows, the last whose column is not past it. `*function` is the function's index in the table. */
static int hlc_inline_row_at( int slot, const char *file, int line, int column, int *function ) {
	int low = 0, high = hlc_inline.function_count - 1, index = -1;
	while( low <= high ) {
		int middle = (low + high) >> 1, other = hlc_inline.functions[middle].slot;
		if( other == slot ) { index = middle; break; }
		if( other < slot ) low = middle + 1; else high = middle - 1;
	}
	if( index < 0 ) return -1;
	*function = index;
	low = hlc_inline.functions[index].first_row;
	int end = index + 1 < hlc_inline.function_count ? hlc_inline.functions[index + 1].first_row : hlc_inline.row_count;
	high = end;
	while( low < high ) {
		int middle = (low + high) >> 1;
		if( hlc_inline.row_lines[middle] < line ) low = middle + 1; else high = middle;
	}
	int found = -1;
	for(;low<end && hlc_inline.row_lines[low] == line;low++)
		if( hlc_inline.row_columns[low] <= column && strcmp(hlc_inline.strings + hlc_inline.files[hlc_inline.row_files[low]], file) == 0 )
			found = low;
	return found;
}

/* The frames row `row`, of an inlined chain, stands for, innermost first, ended by the function's own; `*count` of them. */
static hlc_virtual *hlc_inline_frames_of( int row, int function, int *count ) {
	int depth = 0;
	for(int frame = hlc_inline.row_frames[row];frame >= 0 && depth < 64;frame = hlc_inline.frame_parents[frame]) depth++;
	*count = depth + 1;
	if( !hlc_row_frames ) hlc_row_frames = (hlc_virtual**)calloc((size_t)hlc_inline.row_count, sizeof(hlc_virtual*));
	if( !hlc_row_frames ) return NULL;
	if( hlc_row_frames[row] ) return hlc_row_frames[row];
	if( hlc_virtual_used + depth + 1 > HLC_VIRTUAL_CHUNK ) {
		hlc_virtual **chunks = (hlc_virtual**)realloc(hlc_virtual_chunks, sizeof(hlc_virtual*) * (size_t)(hlc_virtual_chunk_count + 1));
		hlc_virtual *chunk = (hlc_virtual*)calloc(HLC_VIRTUAL_CHUNK, sizeof(hlc_virtual));
		if( chunks ) hlc_virtual_chunks = chunks;
		if( !chunks || !chunk ) { free(chunk); return NULL; }
		hlc_virtual_chunks[hlc_virtual_chunk_count++] = chunk;
		hlc_virtual_used = 0;
	}
	hlc_virtual *made = hlc_virtual_chunks[hlc_virtual_chunk_count - 1] + hlc_virtual_used;
	hlc_virtual_used += depth + 1;
	const char *file = hlc_inline.strings + hlc_inline.files[hlc_inline.row_files[row]];
	int line = hlc_inline.row_lines[row], frame = hlc_inline.row_frames[row];
	for(int i=0;i<=depth;i++) {
		made[i].name = i < depth ? hlc_inline.strings + hlc_inline.frame_names[frame] : NULL;
		made[i].slot = hlc_inline.functions[function].slot;
		made[i].file = file;
		made[i].line = line;
		if( i < depth ) {
			file = hlc_inline.frame_files[frame] < 0 ? NULL : hlc_inline.strings + hlc_inline.frame_files[frame];
			line = hlc_inline.frame_lines[frame];
			frame = hlc_inline.frame_parents[frame];
		}
	}
	return hlc_row_frames[row] = made;
}

/* One level of a captured frame: the function in `slot` at `file`:`line`, column `column`. Pushes the frames of the calls
 * inlined there and the function's, or `frame`, which names the level as it is, when none were. */
HLC_STACK_INTERNAL void hlc_push_level( void **out, int size, int *count, int slot, const char *file, int line, int column,
	void *frame ) {
	if( slot >= 0 && file && hlc_inline_load() ) {
		int function = 0, n = 0, row = hlc_inline_row_at(slot, file, line, column, &function);
		hlc_virtual *made = row >= 0 ? hlc_inline_frames_of(row, function, &n) : NULL;
		if( made ) {
			for(int i=0;i<n;i++) hlc_push_frame(out, size, count, made + i);
			return;
		}
	}
	hlc_push_frame(out, size, count, frame);
}

HLC_STACK_INTERNAL const hlc_virtual *hlc_virtual_at( void *address ) {
	for(int i=0;i<hlc_virtual_chunk_count;i++)
		if( (hlc_virtual*)address >= hlc_virtual_chunks[i] && (hlc_virtual*)address < hlc_virtual_chunks[i] + HLC_VIRTUAL_CHUNK )
			return (const hlc_virtual*)address;
	return NULL;
}

HLC_STACK_INTERNAL uchar *hlc_virtual_name( const hlc_virtual *v, uchar *out, int *outSize ) {
	return v->name ? hlc_format_frame(v->name, NULL, v->file, v->line, out, outSize)
		: hlc_frame_name(v->slot, v->file, v->line, out, outSize);
}

#ifdef HLC_STACK_DWARF
typedef struct {
	uintptr_t address;
	int file; // index in hlc_files; -1 ends a sequence
	int line;
	int column; // 0 for none
} hlc_line_row;

static hlc_line_row *hlc_rows;
static int hlc_row_count, hlc_row_capacity;
static const char **hlc_files;
static int hlc_file_count, hlc_file_capacity;
static int hlc_lines_state; // 0 not read, 1 read, -1 unavailable

/* A line program's file table, by the program's offset in `.debug_line` (a unit's DW_AT_stmt_list), for DW_AT_call_file. */
typedef struct {
	uint64 offset;
	int *files;
	int count;
} hlc_line_unit;

static hlc_line_unit *hlc_line_units;
static int hlc_line_unit_count, hlc_line_unit_capacity;

HLC_STACK_INTERNAL hlc_debug_sections hlc_debug;
#ifdef HLC_STACK_ELF
static const unsigned char *hlc_line_compressed; // a compressed .debug_line, inflated the first time a frame is named
static size_t hlc_line_compressed_size;
#endif
HLC_STACK_INTERNAL uintptr_t hlc_bias;
static int hlc_image_state; // 0 not mapped, 1 mapped, -1 unavailable

static int hlc_compare_rows( const void *a, const void *b ) {
	const hlc_line_row *x = (const hlc_line_row*)a, *y = (const hlc_line_row*)b;
	if( x->address != y->address ) return x->address < y->address ? -1 : 1;
	// At one address a sequence's end goes before the next sequence's start.
	return (x->file >= 0) - (y->file >= 0);
}

/* Sorts the line rows by address, keeping the program order of rows at one address (the last of them is the address's line):
 * qsort is not stable everywhere (it is not in Windows' C runtime), so this is a merge sort. */
static void hlc_sort_rows( hlc_line_row *rows, int count ) {
	hlc_line_row *buffer = (hlc_line_row*)malloc(sizeof(hlc_line_row) * (size_t)(count ? count : 1)), *from = rows, *to = buffer;
	for(int width=1;width<count;width*=2) {
		for(int low=0;low<count;low+=2*width) {
			int middle = low + width < count ? low + width : count, high = low + 2 * width < count ? low + 2 * width : count;
			int a = low, b = middle, k = low;
			while( a < middle && b < high ) to[k++] = hlc_compare_rows(from + b, from + a) < 0 ? from[b++] : from[a++];
			while( a < middle ) to[k++] = from[a++];
			while( b < high ) to[k++] = from[b++];
		}
		hlc_line_row *swap = from; from = to; to = swap;
	}
	if( from != rows ) memcpy(rows, from, sizeof(hlc_line_row) * (size_t)count);
	free(buffer);
}

HLC_STACK_INTERNAL uint64 hlc_uleb( const unsigned char **p, const unsigned char *end ) {
	uint64 value = 0;
	int shift = 0;
	while( *p < end ) {
		unsigned char byte = *(*p)++;
		if( shift < 64 ) value |= (uint64)(byte & 0x7F) << shift;
		shift += 7;
		if( !(byte & 0x80) ) break;
	}
	return value;
}

HLC_STACK_INTERNAL int64 hlc_sleb( const unsigned char **p, const unsigned char *end ) {
	int64 value = 0;
	int shift = 0;
	unsigned char byte = 0;
	while( *p < end ) {
		byte = *(*p)++;
		if( shift < 64 ) value |= (int64)(byte & 0x7F) << shift;
		shift += 7;
		if( !(byte & 0x80) ) break;
	}
	if( shift < 64 && (byte & 0x40) ) value |= -((int64)1 << shift);
	return value;
}

HLC_STACK_INTERNAL uint64 hlc_fixed( const unsigned char **p, int size ) {
	uint64 value = 0;
	for(int i=0;i<size;i++) value |= (uint64)(*p)[i] << (8 * i);
	*p += size;
	return value;
}

typedef struct {
	const unsigned char *line_str, *str;
	size_t line_str_size, str_size;
} hlc_strings;

HLC_STACK_INTERNAL const char *hlc_section_string( const unsigned char *section, size_t size, uint64 offset ) {
	return section && offset < size ? (const char*)section + offset : NULL;
}

/* Reads one attribute of a version 5 directory or file entry: a string for DW_LNCT_path, a number for the others. */
static bool hlc_read_form( const unsigned char **p, const unsigned char *end, int form, int offset_size, hlc_strings *s,
	const char **text, uint64 *number ) {
	*text = NULL;
	*number = 0;
	switch( form ) {
	case 0x08: /* DW_FORM_string */
		*text = (const char*)*p;
		while( *p < end && **p ) (*p)++;
		(*p)++;
		return true;
	case 0x1f: /* DW_FORM_line_strp */
		*text = hlc_section_string(s->line_str, s->line_str_size, hlc_fixed(p, offset_size));
		return true;
	case 0x0e: /* DW_FORM_strp */
		*text = hlc_section_string(s->str, s->str_size, hlc_fixed(p, offset_size));
		return true;
	case 0x0f: *number = hlc_uleb(p, end); return true; /* DW_FORM_udata */
	case 0x0b: *number = hlc_fixed(p, 1); return true; /* DW_FORM_data1 */
	case 0x05: *number = hlc_fixed(p, 2); return true; /* DW_FORM_data2 */
	case 0x06: *number = hlc_fixed(p, 4); return true; /* DW_FORM_data4 */
	case 0x07: *number = hlc_fixed(p, 8); return true; /* DW_FORM_data8 */
	case 0x1e: *p += 16; return true; /* DW_FORM_data16 */
	case 0x09: { uint64 length = hlc_uleb(p, end); *p += length; return true; } /* DW_FORM_block */
	default: return false;
	}
}

static int hlc_add_file( const char *name ) {
	if( hlc_file_count == hlc_file_capacity ) {
		hlc_file_capacity = hlc_file_capacity ? hlc_file_capacity * 2 : 64;
		hlc_files = (const char**)realloc(hlc_files, sizeof(char*) * (size_t)hlc_file_capacity);
	}
	hlc_files[hlc_file_count] = name ? name : "?";
	return hlc_file_count++;
}

static void hlc_add_row( uintptr_t address, int file, int line, int column ) {
	if( address < (uintptr_t)hlc_text_begin || address > (uintptr_t)hlc_text_end ) return;
	if( hlc_row_count == hlc_row_capacity ) {
		hlc_row_capacity = hlc_row_capacity ? hlc_row_capacity * 2 : 4096;
		hlc_rows = (hlc_line_row*)realloc(hlc_rows, sizeof(hlc_line_row) * (size_t)hlc_row_capacity);
	}
	hlc_rows[hlc_row_count].address = address;
	hlc_rows[hlc_row_count].file = file;
	hlc_rows[hlc_row_count].line = line;
	hlc_rows[hlc_row_count].column = column;
	hlc_row_count++;
}

typedef struct {
	char *absolute;
	const char *path;
} hlc_source_path;

static hlc_source_path *hlc_sources;
static char *hlc_sources_base;

static bool hlc_absolute( const char *path ) {
#ifdef HLC_STACK_PE
	if( path[0] == '\\' || (path[0] && path[1] == ':') ) return true;
#endif
	return path[0] == '/';
}

/* A copy of `path` to compare with others: on Windows, either separator is `/`. */
static char *hlc_comparable( char *path ) {
#ifdef HLC_STACK_PE
	for(char *c = path;*c;c++) if( *c == '\\' ) *c = '/';
#endif
	return path;
}

static char *hlc_join( const char *a, const char *b ) {
	size_t la = strlen(a), lb = strlen(b);
	char *r = (char*)malloc(la + lb + 2);
	memcpy(r, a, la);
	r[la] = '/';
	memcpy(r + la + 1, b, lb + 1);
	return r;
}

static int hlc_compare_sources( const void *a, const void *b ) {
	return strcmp(((const hlc_source_path*)a)->absolute, ((const hlc_source_path*)b)->absolute);
}

/* The path a `#line` directive wrote, for a file of a line table. The C compiler splits it into a directory and a name, and
 * keeps a path under its working directory (directory 0, `base`) relative to it, so `/work/Main.hx` and `Main.hx` read the
 * same: the file's absolute path is matched against the directives' paths made absolute from `base`. */
static const char *hlc_source_name( const char *base, const char *dir, int dir_index, const char *name ) {
	if( !name ) return NULL;
	const char *written = dir_index == 0 || !dir || hlc_absolute(name) ? name : hlc_join(dir, name);
	if( !base || !hlc_absolute(base) ) return written;
	if( !hlc_sources_base || strcmp(hlc_sources_base, base) != 0 ) {
		if( !hlc_sources ) hlc_sources = (hlc_source_path*)malloc(sizeof(hlc_source_path) * (size_t)(hlc_source_path_count ? hlc_source_path_count : 1));
		else for(int i=0;i<hlc_source_path_count;i++) free(hlc_sources[i].absolute);
		free(hlc_sources_base);
		hlc_sources_base = strdup(base);
		for(int i=0;i<hlc_source_path_count;i++) {
			const char *path = hlc_source_paths[i];
			hlc_sources[i].absolute = hlc_comparable(hlc_absolute(path) ? strdup(path) : hlc_join(base, path));
			hlc_sources[i].path = path;
		}
		qsort(hlc_sources, (size_t)hlc_source_path_count, sizeof(hlc_source_path), hlc_compare_sources);
	}
	hlc_source_path key;
	key.absolute = hlc_comparable(hlc_absolute(written) ? strdup(written) : hlc_join(base, written));
	hlc_source_path *found = (hlc_source_path*)bsearch(&key, hlc_sources, (size_t)hlc_source_path_count, sizeof(hlc_source_path), hlc_compare_sources);
	free(key.absolute);
	return found ? found->path : written;
}

/* Decodes every line program of `.debug_line` (DWARF 2 to 5), keeping the rows of the generated code, moved by `bias`. */
static void hlc_read_line_programs( const unsigned char *data, size_t size, hlc_strings *strings, uintptr_t bias ) {
	const unsigned char *p = data, *end = data + size;
	while( p + 4 <= end ) {
		uint64 unit_offset = (uint64)(p - data);
		int offset_size = 4;
		uint64 length = hlc_fixed(&p, 4);
		if( length == 0xffffffff ) { length = hlc_fixed(&p, 8); offset_size = 8; }
		const unsigned char *unit_end = p + length;
		if( unit_end > end || length < 2 ) return;
		int version = (int)hlc_fixed(&p, 2);
		int address_size = 8;
		if( version >= 5 ) { address_size = *p++; p++; }
		uint64 header_length = hlc_fixed(&p, offset_size);
		const unsigned char *program = p + header_length;
		int min_inst = *p++;
		if( version >= 4 ) p++; // maximum operations per instruction: 1 on the targets this reads
		int default_is_stmt = *p++;
		int line_base = (signed char)*p++;
		int line_range = *p++;
		int opcode_base = *p++;
		const unsigned char *opcode_lengths = p;
		p += opcode_base - 1;
		int *files = NULL, nfiles = 0;
		const char *dirs[256];
		int ndirs = 0;
		if( version >= 5 ) {
			for(int table=0;table<2;table++) {
				int nformats = *p++, types[16], forms[16];
				for(int i=0;i<nformats;i++) {
					uint64 type = hlc_uleb(&p, unit_end), form = hlc_uleb(&p, unit_end);
					if( i < 16 ) { types[i] = (int)type; forms[i] = (int)form; }
				}
				uint64 count = hlc_uleb(&p, unit_end);
				if( table == 1 ) files = (int*)malloc(sizeof(int) * (size_t)(count ? count : 1));
				for(uint64 e=0;e<count;e++) {
					const char *name = NULL;
					int dir = 0;
					for(int i=0;i<nformats && i<16;i++) {
						const char *text; uint64 number;
						if( !hlc_read_form(&p, unit_end, forms[i], offset_size, strings, &text, &number) ) { free(files); return; }
						if( types[i] == 1 ) name = text; // DW_LNCT_path
						else if( types[i] == 2 ) dir = (int)number; // DW_LNCT_directory_index
					}
					if( table == 0 ) { if( ndirs < 256 ) dirs[ndirs++] = name; }
					else files[nfiles++] = hlc_add_file(hlc_source_name(ndirs ? dirs[0] : NULL, dir < ndirs ? dirs[dir] : NULL, dir, name));
				}
			}
		} else {
			dirs[ndirs++] = NULL; // directory 0 is the compilation's, not in the table
			while( p < unit_end && *p ) {
				if( ndirs < 256 ) dirs[ndirs++] = (const char*)p;
				while( p < unit_end && *p ) p++;
				p++;
			}
			p++;
			files = (int*)malloc(sizeof(int) * 256);
			int capacity = 256;
			files[nfiles++] = hlc_add_file(NULL); // file numbers start at 1
			while( p < unit_end && *p ) {
				const char *name = (const char*)p;
				while( p < unit_end && *p ) p++;
				p++;
				int dir = (int)hlc_uleb(&p, unit_end);
				hlc_uleb(&p, unit_end); hlc_uleb(&p, unit_end);
				if( nfiles == capacity ) { capacity *= 2; files = (int*)realloc(files, sizeof(int) * (size_t)capacity); }
				files[nfiles++] = hlc_add_file(hlc_source_name(NULL, dir < ndirs ? dirs[dir] : NULL, dir, name));
			}
		}
		p = program;
		uint64 address = 0;
		// The file register starts at 1 in every version: in DWARF 5, whose file numbers start at 0, file 1 is the first file the
		// compiler entered, not always the unit's own (file 0), as when the first row comes after a `#line`.
		int file = 1, line = 1, column = 0;
		(void)default_is_stmt;
#define HLC_FILE (file >= 0 && file < nfiles ? files[file] : -1)
		while( p < unit_end ) {
			int op = *p++;
			if( op >= opcode_base ) {
				int adjusted = op - opcode_base;
				address += (uint64)(adjusted / line_range) * (uint64)min_inst;
				line += line_base + adjusted % line_range;
				hlc_add_row((uintptr_t)address + bias, HLC_FILE, line, column);
				continue;
			}
			switch( op ) {
			case 0: {
				uint64 len = hlc_uleb(&p, unit_end);
				const unsigned char *next = p + len;
				int sub = len ? *p++ : 0;
				if( sub == 1 ) {
					hlc_add_row((uintptr_t)address + bias, -1, 0, 0);
					address = 0; file = 1; line = 1; column = 0;
				} else if( sub == 2 )
					address = hlc_fixed(&p, address_size);
				p = next;
				break;
			}
			case 1: hlc_add_row((uintptr_t)address + bias, HLC_FILE, line, column); break;
			case 2: address += hlc_uleb(&p, unit_end) * (uint64)min_inst; break;
			case 3: line += (int)hlc_sleb(&p, unit_end); break;
			case 4: file = (int)hlc_uleb(&p, unit_end); break;
			case 5: column = (int)hlc_uleb(&p, unit_end); break;
			case 8: address += (uint64)((255 - opcode_base) / line_range) * (uint64)min_inst; break;
			case 9: address += hlc_fixed(&p, 2); break;
			default:
				for(int i=0;i<opcode_lengths[op - 1];i++) hlc_uleb(&p, unit_end);
				break;
			}
		}
#undef HLC_FILE
		if( hlc_line_unit_count == hlc_line_unit_capacity ) {
			hlc_line_unit_capacity = hlc_line_unit_capacity ? hlc_line_unit_capacity * 2 : 64;
			hlc_line_units = (hlc_line_unit*)realloc(hlc_line_units, sizeof(hlc_line_unit) * (size_t)hlc_line_unit_capacity);
		}
		hlc_line_units[hlc_line_unit_count].offset = unit_offset;
		hlc_line_units[hlc_line_unit_count].files = files;
		hlc_line_units[hlc_line_unit_count].count = nfiles;
		hlc_line_unit_count++;
		p = unit_end;
	}
}

/* The slot of debug section `name` if the stack traces read it, else NULL. */
static const unsigned char **hlc_debug_slot( const char *name, size_t **size ) {
	hlc_debug_sections *d = &hlc_debug;
#define HLC_SECTION(text, field) if( strcmp(name, text) == 0 ) { *size = &d->field##_size; return &d->field; }
	HLC_SECTION(".debug_line", line)
	HLC_SECTION(".debug_line_str", line_str)
	HLC_SECTION(".debug_str", str)
	HLC_SECTION(".debug_info", info)
	HLC_SECTION(".debug_abbrev", abbrev)
	HLC_SECTION(".debug_rnglists", rnglists)
	HLC_SECTION(".debug_ranges", ranges)
	HLC_SECTION(".debug_addr", addr)
	HLC_SECTION(".debug_str_offsets", str_offsets)
#undef HLC_SECTION
	return NULL;
}

/* Keeps a debug section the stack traces read. */
static void hlc_debug_section( const char *name, const unsigned char *data, size_t size ) {
	size_t *size_slot;
	const unsigned char **slot = hlc_debug_slot(name, &size_slot);
	if( slot ) { *slot = data; *size_slot = size; }
}

#ifdef HLC_STACK_ELF
static int hlc_find_bias( struct dl_phdr_info *info, size_t size, void *data ) {
	(void)size;
	*(uintptr_t*)data = (uintptr_t)info->dlpi_addr;
	return 1; // the first object is the executable
}

/* A compressed debug section's contents (SHF_COMPRESSED: an Elf64_Chdr, then the data), inflated; null for another codec or a
 * damaged section. Release builds compress their DWARF (`HlcBuild`), as gdb, perf and addr2line read it. */
static unsigned char *hlc_inflate_section( const unsigned char *data, size_t size, size_t *out_size ) {
	if( size < sizeof(Elf64_Chdr) ) return NULL;
	const Elf64_Chdr *header = (const Elf64_Chdr*)data;
	if( header->ch_type != ELFCOMPRESS_ZLIB || header->ch_size == 0 ) return NULL;
	unsigned char *out = (unsigned char*)malloc(header->ch_size);
	if( out == NULL ) return NULL;
	if( !hlc_inflate_zlib(data + sizeof(Elf64_Chdr), size - sizeof(Elf64_Chdr), out, header->ch_size) ) { free(out); return NULL; }
	*out_size = header->ch_size;
	return out;
}

/* Maps the executable and finds its debug sections, inflating the compressed ones; nothing is read until a frame needs it. */
HLC_STACK_INTERNAL bool hlc_open_image( void ) {
	if( hlc_image_state ) return hlc_image_state > 0;
	hlc_image_state = -1;
	int fd = open("/proc/self/exe", O_RDONLY);
	if( fd < 0 ) return false;
	struct stat st;
	if( fstat(fd, &st) != 0 || st.st_size < (off_t)sizeof(Elf64_Ehdr) ) { close(fd); return false; }
	const unsigned char *image = (const unsigned char*)mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
	close(fd);
	if( image == MAP_FAILED ) return false;
	const Elf64_Ehdr *header = (const Elf64_Ehdr*)image;
	if( memcmp(header->e_ident, ELFMAG, SELFMAG) != 0 || header->e_ident[EI_CLASS] != ELFCLASS64 ) return false;
	const Elf64_Shdr *sections = (const Elf64_Shdr*)(image + header->e_shoff);
	const char *names = (const char*)image + sections[header->e_shstrndx].sh_offset;
	for(int i=0;i<header->e_shnum;i++) {
		const unsigned char *data = image + sections[i].sh_offset;
		size_t size = sections[i].sh_size;
		const char *name = names + sections[i].sh_name;
		if( sections[i].sh_flags & SHF_COMPRESSED ) {
			// Only the sections the traces read are inflated; one that cannot be leaves frames without lines. The line table, the
			// largest, waits until a frame is named, as an uncompressed one is read then.
			size_t *unused;
			if( hlc_debug_slot(name, &unused) == NULL ) continue;
			if( strcmp(name, ".debug_line") == 0 ) { hlc_line_compressed = data; hlc_line_compressed_size = size; continue; }
			data = hlc_inflate_section(data, size, &size);
			if( data == NULL ) continue;
		}
		hlc_debug_section(name, data, size);
	}
	dl_iterate_phdr(hlc_find_bias, &hlc_bias);
	hlc_image_state = 1; // the mapping stays: file and function names point into it
	return true;
}
#elif defined(HLC_STACK_MACHO)
/* The first load command of type `type` in the Mach-O image at `header`, `size` bytes long, that is at least `least` bytes and,
 * with a `segment`, is that segment's; NULL without one. */
HLC_STACK_INTERNAL const void *hlc_macho_command( const struct mach_header_64 *header, size_t size, uint32_t type,
	size_t least, const char *segment ) {
	if( size < sizeof(*header) || header->magic != MH_MAGIC_64 || header->sizeofcmds > size - sizeof(*header) ) return NULL;
	const unsigned char *p = (const unsigned char*)(header + 1), *end = p + header->sizeofcmds;
	for(uint32_t i=0;i<header->ncmds && (size_t)(end - p) >= sizeof(struct load_command);i++) {
		const struct load_command *command = (const struct load_command*)p;
		if( command->cmdsize < sizeof(*command) || command->cmdsize > (size_t)(end - p) ) break;
		if( command->cmd == type && command->cmdsize >= least
			&& (!segment || strncmp(((const struct segment_command_64*)command)->segname, segment, 16) == 0) )
			return command;
		p += command->cmdsize;
	}
	return NULL;
}

/* Maps the file at `path` if it is the dSYM of the executable whose LC_UUID is `uuid`, and finds its debug sections: those of its
 * `__DWARF` segment, named `__debug_*` in the 16 bytes a Mach-O section name has. */
static bool hlc_macho_map( const char *path, const uint8_t *uuid ) {
	int fd = open(path, O_RDONLY);
	if( fd < 0 ) return false;
	struct stat st;
	if( fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < (off_t)sizeof(struct mach_header_64) ) { close(fd); return false; }
	size_t size = (size_t)st.st_size;
	unsigned char *image = (unsigned char*)mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
	close(fd);
	if( image == MAP_FAILED ) return false;
	const struct mach_header_64 *header = (const struct mach_header_64*)image;
	const struct uuid_command *id = (const struct uuid_command*)hlc_macho_command(header, size, LC_UUID, sizeof(*id), NULL);
	const struct segment_command_64 *dwarf = (const struct segment_command_64*)
		hlc_macho_command(header, size, LC_SEGMENT_64, sizeof(*dwarf), "__DWARF");
	// A dSYM left from another link has another UUID, and its addresses are not this program's.
	if( !id || !dwarf || memcmp(id->uuid, uuid, 16) != 0 || dwarf->nsects > (dwarf->cmdsize - sizeof(*dwarf)) / sizeof(struct section_64) ) {
		munmap(image, size);
		return false;
	}
	const struct section_64 *sections = (const struct section_64*)(dwarf + 1);
	for(uint32_t i=0;i<dwarf->nsects;i++) {
		const struct section_64 *section = sections + i;
		if( strncmp(section->sectname, "__debug_", 8) != 0 || section->offset > size || section->size > size - section->offset ) continue;
		char name[32];
		if( strncmp(section->sectname, "__debug_str_offs", 16) == 0 ) strcpy(name, ".debug_str_offsets");
		else snprintf(name, sizeof(name), ".%.14s", section->sectname + 2);
		hlc_debug_section(name, image + section->offset, (size_t)section->size);
	}
	return true; // the mapping stays: file and function names point into it
}

/* Maps the DWARF of `bundle`.dSYM, where `dsymutil` puts it. The file in it keeps the name the executable was linked as, which
 * the UUID makes no matter. */
static bool hlc_macho_dsym( const char *bundle, const uint8_t *uuid ) {
	char directory[PATH_MAX], path[PATH_MAX];
	if( snprintf(directory, sizeof(directory), "%s.dSYM/Contents/Resources/DWARF", bundle) >= (int)sizeof(directory) ) return false;
	DIR *entries = opendir(directory);
	if( !entries ) return false;
	bool found = false;
	struct dirent *entry;
	while( !found && (entry = readdir(entries)) != NULL )
		if( entry->d_name[0] != '.' && snprintf(path, sizeof(path), "%s/%s", directory, entry->d_name) < (int)sizeof(path) )
			found = hlc_macho_map(path, uuid);
	closedir(entries);
	return found;
}

/* Finds the dSYM beside the executable (beside its bundle, for an app) and maps its debug sections. Its DWARF addresses are
 * those the executable was linked at; the bias is how far from them the loader put it. */
HLC_STACK_INTERNAL bool hlc_open_image( void ) {
	if( hlc_image_state ) return hlc_image_state > 0;
	hlc_image_state = -1;
	const struct mach_header_64 *self = &_mh_execute_header;
	size_t size = sizeof(*self) + self->sizeofcmds;
	const struct uuid_command *id = (const struct uuid_command*)hlc_macho_command(self, size, LC_UUID, sizeof(*id), NULL);
	const struct segment_command_64 *text = (const struct segment_command_64*)
		hlc_macho_command(self, size, LC_SEGMENT_64, sizeof(*text), "__TEXT");
	if( !id || !text ) return false;
	char executable[PATH_MAX], path[PATH_MAX];
	uint32_t length = sizeof(executable);
	if( _NSGetExecutablePath(executable, &length) != 0 || !realpath(executable, path) ) return false;
	bool found = hlc_macho_dsym(path, id->uuid);
	char *bundle = found ? NULL : strstr(path, ".app/Contents/MacOS/");
	if( bundle ) {
		bundle[4] = 0;
		found = hlc_macho_dsym(path, id->uuid);
	}
	if( !found ) return false;
	hlc_bias = (uintptr_t)self - (uintptr_t)text->vmaddr;
	hlc_image_state = 1;
	return true;
}
#else
/* Maps the executable's file and finds its debug sections. Their names are longer than a PE section name's 8 bytes, so they are
 * `/N`: offset N in the COFF string table, after the symbol table. DWARF addresses are virtual addresses at the image's
 * preferred base; the bias is where the loader put it instead. */
HLC_STACK_INTERNAL bool hlc_open_image( void ) {
	if( hlc_image_state ) return hlc_image_state > 0;
	hlc_image_state = -1;
	wchar_t path[MAX_PATH * 4];
	DWORD length = GetModuleFileNameW(NULL, path, MAX_PATH * 4);
	if( length == 0 || length >= MAX_PATH * 4 ) return false;
	HANDLE file = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, 0, NULL);
	if( file == INVALID_HANDLE_VALUE ) return false;
	LARGE_INTEGER size;
	HANDLE mapping = GetFileSizeEx(file, &size) ? CreateFileMappingW(file, NULL, PAGE_READONLY, 0, 0, NULL) : NULL;
	CloseHandle(file);
	if( !mapping ) return false;
	const unsigned char *image = (const unsigned char*)MapViewOfFile(mapping, FILE_MAP_READ, 0, 0, 0);
	CloseHandle(mapping);
	if( !image ) return false;
	const IMAGE_DOS_HEADER *dos = (const IMAGE_DOS_HEADER*)image;
	if( dos->e_magic != IMAGE_DOS_SIGNATURE || dos->e_lfanew <= 0 || dos->e_lfanew > size.QuadPart - (LONGLONG)sizeof(IMAGE_NT_HEADERS64) ) return false;
	const IMAGE_NT_HEADERS64 *nt = (const IMAGE_NT_HEADERS64*)(image + dos->e_lfanew);
	if( nt->Signature != IMAGE_NT_SIGNATURE || nt->OptionalHeader.Magic != IMAGE_NT_OPTIONAL_HDR64_MAGIC ) return false;
	const IMAGE_SECTION_HEADER *sections = IMAGE_FIRST_SECTION(nt);
	const char *strings = nt->FileHeader.PointerToSymbolTable
		? (const char*)image + nt->FileHeader.PointerToSymbolTable + nt->FileHeader.NumberOfSymbols * 18 : NULL;
	for(int i=0;i<nt->FileHeader.NumberOfSections;i++) {
		char shortName[IMAGE_SIZEOF_SHORT_NAME + 1];
		const char *name = shortName;
		memcpy(shortName, sections[i].Name, IMAGE_SIZEOF_SHORT_NAME);
		shortName[IMAGE_SIZEOF_SHORT_NAME] = 0;
		if( shortName[0] == '/' ) {
			if( !strings ) continue;
			name = strings + atoi(shortName + 1);
		}
		DWORD raw = sections[i].SizeOfRawData, virtualSize = sections[i].Misc.VirtualSize;
		if( (LONGLONG)sections[i].PointerToRawData + raw > size.QuadPart ) continue;
		// The raw size is rounded up to the file alignment; the virtual size is the section's own.
		hlc_debug_section(name, image + sections[i].PointerToRawData, virtualSize && virtualSize < raw ? virtualSize : raw);
	}
	hlc_bias = (uintptr_t)GetModuleHandleW(NULL) - (uintptr_t)nt->OptionalHeader.ImageBase;
	hlc_image_state = 1; // the mapping stays: file and function names point into it
	return true;
}
#endif

/* Reads the executable's line table, the first time a frame is named. */
static void hlc_read_lines( void ) {
	hlc_lines_state = -1;
	if( !hlc_open_image() ) return;
#ifdef HLC_STACK_ELF
	if( !hlc_debug.line && hlc_line_compressed )
		hlc_debug.line = hlc_inflate_section(hlc_line_compressed, hlc_line_compressed_size, &hlc_debug.line_size);
#endif
	if( !hlc_debug.line ) return;
	hlc_strings strings = { hlc_debug.line_str, hlc_debug.str, hlc_debug.line_str_size, hlc_debug.str_size };
	hlc_read_line_programs(hlc_debug.line, hlc_debug.line_size, &strings, hlc_bias);
	hlc_sort_rows(hlc_rows, hlc_row_count);
	hlc_lines_state = 1;
}

/* The Haxe file, line and C column of the call before return address `address`. */
HLC_STACK_INTERNAL bool hlc_line_of( void *address, const char **file, int *line, int *column ) {
	if( hlc_lines_state == 0 ) hlc_read_lines();
	if( hlc_lines_state < 0 ) return false;
	uintptr_t target = (uintptr_t)address - 1;
	int low = 0, high = hlc_row_count - 1, found = -1;
	while( low <= high ) {
		int middle = (low + high) >> 1;
		if( hlc_rows[middle].address <= target ) { found = middle; low = middle + 1; } else high = middle - 1;
	}
	if( found < 0 || hlc_rows[found].file < 0 ) return false;
	*file = hlc_files[hlc_rows[found].file];
	*line = hlc_rows[found].line;
	*column = hlc_rows[found].column;
	return true;
}

/* Looks up a `DW_AT_call_file` index in the line program at `stmt_list` in `.debug_line`. */
HLC_STACK_INTERNAL const char *hlc_line_unit_file( uint64 stmt_list, int call_file ) {
	if( hlc_lines_state == 0 ) hlc_read_lines();
	if( call_file < 0 ) return NULL;
	for(int i=0;i<hlc_line_unit_count;i++)
		if( hlc_line_units[i].offset == stmt_list )
			return call_file < hlc_line_units[i].count ? hlc_files[hlc_line_units[i].files[call_file]] : NULL;
	return NULL;
}
#endif

#ifdef HLC_STACK_PDB
/* MSVC writes no DWARF: the line tables and inline records are in the PDB the link writes beside the executable, read through
 * DbgHelp. It is initialized when first needed (a release build's first expanded stack, a development build's first named frame), and
 * finds the PDB by the path the link recorded or in the executable's directory; without it, frames are named from
 * image.c alone (no file and line, no inlined frames). DbgHelp is single-threaded, so callers hold `hlc_dbghelp_lock`. */
static HANDLE hlc_process;
static int hlc_dbghelp_state; // 0 not initialized, 1 initialized, -1 unavailable

HLC_STACK_INTERNAL bool hlc_dbghelp( void ) {
	if( hlc_dbghelp_state ) return hlc_dbghelp_state > 0;
	hlc_dbghelp_state = -1;
	wchar_t directory[MAX_PATH * 4];
	DWORD length = GetModuleFileNameW(NULL, directory, MAX_PATH * 4);
	if( length == 0 || length >= MAX_PATH * 4 ) return false;
	wchar_t *slash = wcsrchr(directory, L'\\');
	if( slash ) *slash = 0;
	hlc_process = GetCurrentProcess();
	SymSetOptions(SymGetOptions() | SYMOPT_DEFERRED_LOADS | SYMOPT_LOAD_LINES | SYMOPT_FAIL_CRITICAL_ERRORS | SYMOPT_NO_PROMPTS);
	if( !SymInitializeW(hlc_process, directory, TRUE) ) return false;
	hlc_dbghelp_state = 1;
	return true;
}

/* How many functions are inlined at the call before return address `pc` + 1, and the inline context of the innermost: the
 * contexts of the chain are consecutive, from the innermost inlined function out to the function the code is in. */
HLC_STACK_INTERNAL DWORD hlc_inline_chain( DWORD64 pc, DWORD *context ) {
	*context = 0;
#ifdef HLC_EXACT_FRAMES
	(void)pc;
	return 0;
#else
	DWORD inlined = SymAddrIncludeInlineTrace(hlc_process, pc), index = 0;
	if( inlined == 0 || !SymQueryInlineTrace(hlc_process, pc, 0, pc, pc, context, &index) ) return 0;
	return inlined;
#endif
}

/* The slot of the generated function at level `depth` of the inline chain at `pc` (0 the innermost), or -1 for any other (an
 * inlined runtime helper, or no symbol). */
HLC_STACK_INTERNAL int hlc_slot_in_chain( DWORD64 pc, DWORD inlined, DWORD context, DWORD depth ) {
	struct { SYMBOL_INFO info; char name[256]; } symbol;
	DWORD64 displacement = 0;
	memset(&symbol, 0, sizeof(symbol.info));
	symbol.info.SizeOfStruct = sizeof(symbol.info);
	symbol.info.MaxNameLen = sizeof(symbol.name);
	BOOL found = inlined ? SymFromInlineContext(hlc_process, pc, context + depth, &displacement, &symbol.info)
		: SymFromAddr(hlc_process, pc, &displacement, &symbol.info);
	return found ? hlc_function_named(symbol.info.Name) : -1;
}

/* The `#line` path that the PDB's `path` records: the compiler may have made a relative one absolute from its working
 * directory, so the longest directive path that ends it, by component, with either separator and in any case, as Windows
 * paths compare. */
static const char *hlc_directive_path( const char *path ) {
	size_t length = strlen(path), best = 0;
	const char *found = NULL;
	for(int i=0;i<hlc_source_path_count;i++) {
		const char *candidate = hlc_source_paths[i];
		size_t n = strlen(candidate);
		if( n > length || n <= best ) continue;
		const char *tail = path + length - n;
		if( tail != path && tail[-1] != '/' && tail[-1] != '\\' ) continue;
		bool same = true;
		for(size_t k=0;k<n && same;k++) {
			char a = tail[k], b = candidate[k];
			if( a == '\\' ) a = '/';
			if( b == '\\' ) b = '/';
			if( a >= 'A' && a <= 'Z' ) a += 'a' - 'A';
			if( b >= 'A' && b <= 'Z' ) b += 'a' - 'A';
			same = a == b;
		}
		if( same ) { best = n; found = candidate; }
	}
	return found;
}

/* The file and line at level `depth` of the inline chain at `pc`: where the code is for the innermost level, else where the
 * level calls the one inside it. The file is the `#line` path, or NULL. */
HLC_STACK_INTERNAL const char *hlc_line_in_chain( DWORD64 pc, DWORD inlined, DWORD context, DWORD depth, int *line ) {
	IMAGEHLP_LINEW64 record;
	DWORD displacement = 0;
	memset(&record, 0, sizeof(record));
	record.SizeOfStruct = sizeof(record);
	BOOL found = inlined ? SymGetLineFromInlineContextW(hlc_process, pc, context + depth, 0, &displacement, &record)
		: SymGetLineFromAddrW64(hlc_process, pc, &displacement, &record);
	if( !found || !record.FileName ) return NULL;
	char path[MAX_PATH * 4];
	if( !WideCharToMultiByte(CP_UTF8, 0, record.FileName, -1, path, sizeof(path), NULL, NULL) ) return NULL;
	*line = (int)record.LineNumber;
	return hlc_directive_path(path);
}
#endif

#else
typedef int hlc_stack_symbols_unused;
#endif
