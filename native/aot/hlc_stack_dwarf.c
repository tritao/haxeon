/* DWARF `.debug_info`, `.debug_abbrev`, `.debug_ranges` and `.debug_rnglists` inline-scope reader for ahead-of-time stack
 * traces (`hlc_stack.c`).
 *
 * Where the C compiler inlined a generated function into another (release builds; omitted when `HLC_EXACT_FRAMES` is defined),
 * the return address of a frame lies in the inlined code, and the DWARF inline records (`DW_TAG_inlined_subroutine`, with the
 * call's file and line) restore the frames the inlining removed. Each record is a scope: a function body at some address ranges,
 * inside its caller's scope; a subprogram's scope is the outermost. A compilation unit's scopes are read the first time a frame
 * is in it (an index of the units by address is read the first time any frame is captured), kept in DIE order, each with the
 * index past its subtree, so a lookup descends from the subprogram of an address through the children whose ranges hold it.
 * Scopes are stored in chunks that never move, so a captured frame can point at one. */
#include "hlc_stack_internal.h"

#if defined(HLC_STACK_DWARF) && !defined(HLC_EXACT_FRAMES)
#include <stdlib.h>
#include <string.h>

typedef struct {
	uint64 name, form;
	int64 implicit;
} hlc_abbrev_attr;

typedef struct {
	uint64 code, tag;
	bool children;
	hlc_abbrev_attr *attrs;
	int count;
} hlc_abbrev;

typedef struct {
	uintptr_t low, high;
	int tag; // a scope, or a unit
} hlc_range;

typedef struct {
	hlc_range *items;
	int count, capacity;
} hlc_ranges;

typedef struct {
	const unsigned char *header; // in .debug_info
	bool read;
	hlc_ranges subprograms; // its subprograms' ranges, sorted, once read
} hlc_unit_entry;

HLC_STACK_INTERNAL hlc_scope **hlc_scope_chunks;
static int hlc_scope_count, hlc_scope_chunk_count;
static hlc_ranges hlc_scope_ranges; // each scope's ranges, by first_range
static hlc_unit_entry *hlc_units;
static int hlc_unit_count;
static hlc_ranges hlc_unit_ranges; // the units' ranges in the generated code, sorted
static int hlc_units_state; // 0 not indexed, 1 indexed, -1 unavailable

typedef struct {
	const unsigned char *start, *end; // the unit, header included
	const unsigned char *first; // its first DIE
	int version, offset_size, address_size;
	hlc_abbrev *abbrevs;
	int abbrev_count;
	uint64 addr_base, rnglists_base, str_offsets_base, low_pc, stmt_list;
} hlc_unit;

enum { HLC_VALUE_NONE, HLC_VALUE_NUMBER, HLC_VALUE_ADDRESS, HLC_VALUE_ADDRX, HLC_VALUE_STRING, HLC_VALUE_STRX, HLC_VALUE_REF,
	HLC_VALUE_RNGLISTX, HLC_VALUE_OFFSET };

typedef struct {
	int kind;
	uint64 number;
	const char *text;
} hlc_value;

static hlc_abbrev *hlc_read_abbrevs( const hlc_debug_sections *d, uint64 offset, int *count ) {
	const unsigned char *p = d->abbrev + offset, *end = d->abbrev + d->abbrev_size;
	int capacity = 64;
	hlc_abbrev *abbrevs = (hlc_abbrev*)malloc(sizeof(hlc_abbrev) * (size_t)capacity);
	*count = 0;
	while( p < end ) {
		uint64 code = hlc_uleb(&p, end);
		if( code == 0 ) break;
		if( *count == capacity ) { capacity *= 2; abbrevs = (hlc_abbrev*)realloc(abbrevs, sizeof(hlc_abbrev) * (size_t)capacity); }
		hlc_abbrev *a = abbrevs + (*count)++;
		a->code = code;
		a->tag = hlc_uleb(&p, end);
		a->children = *p++ != 0;
		int attr_capacity = 8;
		a->attrs = (hlc_abbrev_attr*)malloc(sizeof(hlc_abbrev_attr) * (size_t)attr_capacity);
		a->count = 0;
		while( p < end ) {
			uint64 name = hlc_uleb(&p, end), form = hlc_uleb(&p, end);
			int64 implicit = form == 0x21 ? hlc_sleb(&p, end) : 0;
			if( name == 0 && form == 0 ) break;
			if( a->count == attr_capacity ) { attr_capacity *= 2; a->attrs = (hlc_abbrev_attr*)realloc(a->attrs, sizeof(hlc_abbrev_attr) * (size_t)attr_capacity); }
			a->attrs[a->count].name = name;
			a->attrs[a->count].form = form;
			a->attrs[a->count].implicit = implicit;
			a->count++;
		}
	}
	return abbrevs;
}

static hlc_abbrev *hlc_find_abbrev( hlc_unit *u, uint64 code ) {
	// Codes are usually numbered from 1 in order.
	if( code >= 1 && code <= (uint64)u->abbrev_count && u->abbrevs[code - 1].code == code ) return u->abbrevs + code - 1;
	for(int i=0;i<u->abbrev_count;i++) if( u->abbrevs[i].code == code ) return u->abbrevs + i;
	return NULL;
}

/* Reads one attribute value of form `form`; false for a form this reader does not know, which ends the unit. */
static bool hlc_read_value( const unsigned char **p, const unsigned char *end, hlc_unit *u, const hlc_debug_sections *d, uint64 form,
	int64 implicit, hlc_value *v ) {
	v->kind = HLC_VALUE_NONE;
	v->number = 0;
	v->text = NULL;
	switch( form ) {
	case 0x01: v->kind = HLC_VALUE_ADDRESS; v->number = hlc_fixed(p, u->address_size); return true;
	case 0x03: *p += hlc_fixed(p, 2); return true;
	case 0x04: *p += hlc_fixed(p, 4); return true;
	case 0x05: v->kind = HLC_VALUE_NUMBER; v->number = hlc_fixed(p, 2); return true;
	case 0x06: v->kind = HLC_VALUE_NUMBER; v->number = hlc_fixed(p, 4); return true;
	case 0x07: v->kind = HLC_VALUE_NUMBER; v->number = hlc_fixed(p, 8); return true;
	case 0x08: v->kind = HLC_VALUE_STRING; v->text = (const char*)*p; while( *p < end && **p ) (*p)++; (*p)++; return true;
	case 0x09: case 0x18: { uint64 length = hlc_uleb(p, end); *p += length; return true; }
	case 0x0a: *p += hlc_fixed(p, 1); return true;
	case 0x0b: v->kind = HLC_VALUE_NUMBER; v->number = hlc_fixed(p, 1); return true;
	case 0x0c: *p += 1; return true;
	case 0x0d: v->kind = HLC_VALUE_NUMBER; v->number = (uint64)hlc_sleb(p, end); return true;
	case 0x0e: v->kind = HLC_VALUE_STRING; v->text = hlc_section_string(d->str, d->str_size, hlc_fixed(p, u->offset_size)); return true;
	case 0x0f: v->kind = HLC_VALUE_NUMBER; v->number = hlc_uleb(p, end); return true;
	case 0x10: *p += u->version <= 2 ? u->address_size : u->offset_size; return true; // ref_addr: another unit's, not followed
	case 0x11: v->kind = HLC_VALUE_REF; v->number = hlc_fixed(p, 1); return true;
	case 0x12: v->kind = HLC_VALUE_REF; v->number = hlc_fixed(p, 2); return true;
	case 0x13: v->kind = HLC_VALUE_REF; v->number = hlc_fixed(p, 4); return true;
	case 0x14: v->kind = HLC_VALUE_REF; v->number = hlc_fixed(p, 8); return true;
	case 0x15: v->kind = HLC_VALUE_REF; v->number = hlc_uleb(p, end); return true;
	case 0x16: { uint64 actual = hlc_uleb(p, end); return hlc_read_value(p, end, u, d, actual, implicit, v); }
	case 0x17: v->kind = HLC_VALUE_OFFSET; v->number = hlc_fixed(p, u->offset_size); return true;
	case 0x19: return true;
	case 0x1a: case 0x1f02: v->kind = HLC_VALUE_STRX; v->number = hlc_uleb(p, end); return true;
	case 0x1b: case 0x1f01: v->kind = HLC_VALUE_ADDRX; v->number = hlc_uleb(p, end); return true;
	case 0x1c: *p += 4; return true;
	case 0x1d: case 0x1f20: case 0x1f21: *p += u->offset_size; return true;
	case 0x1e: *p += 16; return true;
	case 0x1f: v->kind = HLC_VALUE_STRING; v->text = hlc_section_string(d->line_str, d->line_str_size, hlc_fixed(p, u->offset_size)); return true;
	case 0x20: *p += 8; return true;
	case 0x21: v->kind = HLC_VALUE_NUMBER; v->number = (uint64)implicit; return true;
	case 0x22: hlc_uleb(p, end); return true;
	case 0x23: v->kind = HLC_VALUE_RNGLISTX; v->number = hlc_uleb(p, end); return true;
	case 0x24: *p += 8; return true;
	case 0x25: v->kind = HLC_VALUE_STRX; v->number = hlc_fixed(p, 1); return true;
	case 0x26: v->kind = HLC_VALUE_STRX; v->number = hlc_fixed(p, 2); return true;
	case 0x27: v->kind = HLC_VALUE_STRX; v->number = hlc_fixed(p, 3); return true;
	case 0x28: v->kind = HLC_VALUE_STRX; v->number = hlc_fixed(p, 4); return true;
	case 0x29: v->kind = HLC_VALUE_ADDRX; v->number = hlc_fixed(p, 1); return true;
	case 0x2a: v->kind = HLC_VALUE_ADDRX; v->number = hlc_fixed(p, 2); return true;
	case 0x2b: v->kind = HLC_VALUE_ADDRX; v->number = hlc_fixed(p, 3); return true;
	case 0x2c: v->kind = HLC_VALUE_ADDRX; v->number = hlc_fixed(p, 4); return true;
	default: return false;
	}
}

static uint64 hlc_address( hlc_unit *u, const hlc_debug_sections *d, uint64 index ) {
	uint64 offset = u->addr_base + index * (uint64)u->address_size;
	if( !d->addr || offset + (uint64)u->address_size > d->addr_size ) return 0;
	const unsigned char *p = d->addr + offset;
	return hlc_fixed(&p, u->address_size);
}

static const char *hlc_string( hlc_unit *u, const hlc_debug_sections *d, const hlc_value *v ) {
	if( v->kind == HLC_VALUE_STRING ) return v->text;
	if( v->kind != HLC_VALUE_STRX || !d->str_offsets ) return NULL;
	uint64 offset = u->str_offsets_base + v->number * (uint64)u->offset_size;
	if( offset + (uint64)u->offset_size > d->str_offsets_size ) return NULL;
	const unsigned char *p = d->str_offsets + offset;
	return hlc_section_string(d->str, d->str_size, hlc_fixed(&p, u->offset_size));
}

/* The attributes of a DIE this reader uses. */
typedef struct {
	hlc_value name, low, high, ranges, origin, call_file, call_line, call_column;
	bool has_name, has_low, has_high, has_ranges, has_origin, has_call;
	uint64 stmt_list;
	bool has_stmt_list;
} hlc_die;

/* Reads the DIE at `*p` with abbreviation `a`; false when a form is unknown. */
static bool hlc_read_die( const unsigned char **p, const unsigned char *end, hlc_unit *u, const hlc_debug_sections *d, hlc_abbrev *a,
	hlc_die *die ) {
	memset(die, 0, sizeof(*die));
	for(int i=0;i<a->count;i++) {
		hlc_value v;
		if( !hlc_read_value(p, end, u, d, a->attrs[i].form, a->attrs[i].implicit, &v) ) return false;
		switch( a->attrs[i].name ) {
		case 0x03: die->name = v; die->has_name = true; break; // DW_AT_name
		case 0x6e: case 0x2007: if( !die->has_name ) { die->name = v; die->has_name = true; } break; // linkage names
		case 0x11: die->low = v; die->has_low = true; break;
		case 0x12: die->high = v; die->has_high = true; break;
		case 0x55: die->ranges = v; die->has_ranges = true; break;
		case 0x31: case 0x47: if( v.kind == HLC_VALUE_REF ) { die->origin = v; die->has_origin = true; } break; // abstract_origin, specification
		case 0x58: die->call_file = v; die->has_call = true; break;
		case 0x59: die->call_line = v; break;
		case 0x57: die->call_column = v; break;
		case 0x10: die->stmt_list = v.number; die->has_stmt_list = true; break;
		case 0x73: u->addr_base = v.number; break;
		case 0x74: u->rnglists_base = v.number; break;
		case 0x72: u->str_offsets_base = v.number; break;
		}
	}
	return true;
}

/* The name of the function a DIE is a body of: its own, or its abstract origin's or specification's, in the same unit. */
static const char *hlc_die_name( hlc_unit *u, const hlc_debug_sections *d, const hlc_die *die ) {
	hlc_die current = *die;
	for(int depth=0;depth<4;depth++) {
		if( current.has_name ) return hlc_string(u, d, &current.name);
		if( !current.has_origin ) return NULL;
		const unsigned char *p = u->start + current.origin.number, *end = u->end;
		if( p >= end ) return NULL;
		hlc_abbrev *a = hlc_find_abbrev(u, hlc_uleb(&p, end));
		if( !a || !hlc_read_die(&p, end, u, d, a, &current) ) return NULL;
	}
	return NULL;
}

static void hlc_push_range( hlc_ranges *v, uintptr_t low, uintptr_t high, int tag ) {
	if( high <= low ) return;
	if( v->count == v->capacity ) {
		v->capacity = v->capacity ? v->capacity * 2 : 64;
		v->items = (hlc_range*)realloc(v->items, sizeof(hlc_range) * (size_t)v->capacity);
	}
	v->items[v->count].low = low;
	v->items[v->count].high = high;
	v->items[v->count].tag = tag;
	v->count++;
}

/* Adds the address ranges of a DIE to `out`, moved by the executable's bias and tagged `tag`. */
static void hlc_die_ranges( hlc_unit *u, const hlc_debug_sections *d, hlc_die *die, hlc_ranges *out, int tag ) {
	uintptr_t bias = hlc_bias;
	if( die->has_low && die->has_high ) {
		uint64 low = die->low.kind == HLC_VALUE_ADDRX ? hlc_address(u, d, die->low.number) : die->low.number;
		uint64 high = die->high.kind == HLC_VALUE_ADDRX ? hlc_address(u, d, die->high.number)
			: die->high.kind == HLC_VALUE_ADDRESS ? die->high.number : low + die->high.number;
		hlc_push_range(out, (uintptr_t)low + bias, (uintptr_t)high + bias, tag);
		return;
	}
	if( !die->has_ranges ) return;
	uint64 base = u->low_pc;
	if( u->version >= 5 ) {
		uint64 offset = die->ranges.number;
		if( die->ranges.kind == HLC_VALUE_RNGLISTX ) {
			const unsigned char *q = d->rnglists + u->rnglists_base + offset * (uint64)u->offset_size;
			if( !d->rnglists || q + u->offset_size > d->rnglists + d->rnglists_size ) return;
			offset = u->rnglists_base + hlc_fixed(&q, u->offset_size);
		}
		if( !d->rnglists || offset >= d->rnglists_size ) return;
		const unsigned char *p = d->rnglists + offset, *end = d->rnglists + d->rnglists_size;
		while( p < end ) {
			int kind = *p++;
			uint64 a, b;
			switch( kind ) {
			case 0: return; // DW_RLE_end_of_list
			case 1: base = hlc_address(u, d, hlc_uleb(&p, end)); break;
			case 2: a = hlc_address(u, d, hlc_uleb(&p, end)); b = hlc_address(u, d, hlc_uleb(&p, end));
				hlc_push_range(out, (uintptr_t)a + bias, (uintptr_t)b + bias, tag); break;
			case 3: a = hlc_address(u, d, hlc_uleb(&p, end)); b = a + hlc_uleb(&p, end);
				hlc_push_range(out, (uintptr_t)a + bias, (uintptr_t)b + bias, tag); break;
			case 4: a = base + hlc_uleb(&p, end); b = base + hlc_uleb(&p, end);
				hlc_push_range(out, (uintptr_t)a + bias, (uintptr_t)b + bias, tag); break;
			case 5: base = hlc_fixed(&p, u->address_size); break;
			case 6: a = hlc_fixed(&p, u->address_size); b = hlc_fixed(&p, u->address_size);
				hlc_push_range(out, (uintptr_t)a + bias, (uintptr_t)b + bias, tag); break;
			case 7: a = hlc_fixed(&p, u->address_size); b = a + hlc_uleb(&p, end);
				hlc_push_range(out, (uintptr_t)a + bias, (uintptr_t)b + bias, tag); break;
			default: return;
			}
		}
	} else {
		if( !d->ranges || die->ranges.number >= d->ranges_size ) return;
		const unsigned char *p = d->ranges + die->ranges.number, *end = d->ranges + d->ranges_size;
		uint64 all = u->address_size == 8 ? ~(uint64)0 : 0xffffffffu;
		while( p + 2 * u->address_size <= end ) {
			uint64 a = hlc_fixed(&p, u->address_size), b = hlc_fixed(&p, u->address_size);
			if( a == 0 && b == 0 ) return;
			if( a == all ) { base = b; continue; }
			hlc_push_range(out, (uintptr_t)(base + a) + bias, (uintptr_t)(base + b) + bias, tag);
		}
	}
}

static int hlc_new_scope( int parent ) {
	if( hlc_scope_count == hlc_scope_chunk_count * HLC_SCOPE_CHUNK ) {
		hlc_scope_chunks = (hlc_scope**)realloc(hlc_scope_chunks, sizeof(hlc_scope*) * (size_t)(hlc_scope_chunk_count + 1));
		hlc_scope_chunks[hlc_scope_chunk_count++] = (hlc_scope*)malloc(sizeof(hlc_scope) * HLC_SCOPE_CHUNK);
	}
	hlc_scope *s = HLC_SCOPE(hlc_scope_count);
	memset(s, 0, sizeof(*s));
	s->parent = parent;
	s->next = hlc_scope_count + 1;
	s->first_range = hlc_scope_ranges.count;
	s->slot = -2;
	return hlc_scope_count++;
}

/* Reads a unit's header at `p`; false for a unit this reader does not read (type and split units, unknown versions). */
static bool hlc_read_unit_header( const unsigned char *p, hlc_unit *u ) {
	const hlc_debug_sections *d = &hlc_debug;
	const unsigned char *end = d->info + d->info_size;
	memset(u, 0, sizeof(*u));
	u->start = p;
	u->offset_size = 4;
	uint64 length = hlc_fixed(&p, 4);
	if( length == 0xffffffff ) { length = hlc_fixed(&p, 8); u->offset_size = 8; }
	u->end = p + length;
	if( u->end > end || length < 2 ) { u->end = end; return false; }
	u->version = (int)hlc_fixed(&p, 2);
	uint64 abbrev_offset;
	int unit_type = 1;
	if( u->version >= 5 ) {
		unit_type = *p++;
		u->address_size = *p++;
		abbrev_offset = hlc_fixed(&p, u->offset_size);
		if( unit_type == 2 || unit_type == 6 ) p += 8 + u->offset_size; // type units: signature and type offset
		else if( unit_type == 4 || unit_type == 5 ) p += 8; // skeleton and split units: the DWO id
	} else {
		abbrev_offset = hlc_fixed(&p, u->offset_size);
		u->address_size = *p++;
	}
	if( (unit_type != 1 && unit_type != 3) || abbrev_offset >= d->abbrev_size || u->version < 2 || u->version > 5 ) return false;
	u->first = p;
	u->abbrevs = hlc_read_abbrevs(d, abbrev_offset, &u->abbrev_count);
	return true;
}

static void hlc_free_unit( hlc_unit *u ) {
	for(int i=0;i<u->abbrev_count;i++) free(u->abbrevs[i].attrs);
	free(u->abbrevs);
}

/* Reads a unit's own DIE, the first; returns it in `die`. */
static bool hlc_read_unit_die( hlc_unit *u, hlc_die *die, const unsigned char **next ) {
	const unsigned char *p = u->first;
	hlc_abbrev *a = hlc_find_abbrev(u, hlc_uleb(&p, u->end));
	if( !a || a->tag != 0x11 || !hlc_read_die(&p, u->end, u, &hlc_debug, a, die) ) return false; // DW_TAG_compile_unit
	u->low_pc = die->has_low ? (die->low.kind == HLC_VALUE_ADDRX ? hlc_address(u, &hlc_debug, die->low.number) : die->low.number) : 0;
	u->stmt_list = die->stmt_list;
	*next = p;
	return a->children;
}

static int hlc_compare_ranges( const void *a, const void *b ) {
	uintptr_t x = ((const hlc_range*)a)->low, y = ((const hlc_range*)b)->low;
	return x < y ? -1 : x > y ? 1 : 0;
}

/* The index of the units by the addresses of the generated code they hold: one DIE of each. */
static void hlc_index_units( void ) {
	hlc_units_state = -1;
	if( !hlc_open_image() || !hlc_debug.info || !hlc_debug.abbrev ) return;
	const unsigned char *p = hlc_debug.info, *end = p + hlc_debug.info_size;
	int capacity = 0;
	while( p + 4 <= end ) {
		hlc_unit u;
		bool readable = hlc_read_unit_header(p, &u);
		hlc_die die;
		const unsigned char *next;
		if( readable && hlc_read_unit_die(&u, &die, &next) ) {
			int first = hlc_unit_ranges.count;
			hlc_die_ranges(&u, &hlc_debug, &die, &hlc_unit_ranges, hlc_unit_count);
			int kept = first;
			for(int i=first;i<hlc_unit_ranges.count;i++) {
				hlc_range *r = hlc_unit_ranges.items + i;
				if( r->high > (uintptr_t)hlc_text_begin && r->low < (uintptr_t)hlc_text_end ) hlc_unit_ranges.items[kept++] = *r;
			}
			hlc_unit_ranges.count = kept;
			if( kept > first ) {
				if( hlc_unit_count == capacity ) {
					capacity = capacity ? capacity * 2 : 256;
					hlc_units = (hlc_unit_entry*)realloc(hlc_units, sizeof(hlc_unit_entry) * (size_t)capacity);
				}
				memset(hlc_units + hlc_unit_count, 0, sizeof(hlc_unit_entry));
				hlc_units[hlc_unit_count++].header = u.start;
			}
		}
		if( readable ) hlc_free_unit(&u);
		p = u.end;
	}
	qsort(hlc_unit_ranges.items, (size_t)hlc_unit_ranges.count, sizeof(hlc_range), hlc_compare_ranges);
	hlc_units_state = 1;
}

/* Reads the scopes of a unit: its subprograms in the generated code and the bodies inlined within them. */
static void hlc_read_unit_scopes( hlc_unit_entry *entry ) {
	enum { MAX_DEPTH = 256 };
	entry->read = true;
	hlc_unit unit, *u = &unit;
	const hlc_debug_sections *d = &hlc_debug;
	hlc_die die;
	const unsigned char *p;
	if( !hlc_read_unit_header(entry->header, u) ) return;
	if( !hlc_read_unit_die(u, &die, &p) ) { hlc_free_unit(u); return; }
	int scope_at[MAX_DEPTH]; // the scope a DIE at each depth is in; -2 inside a subprogram outside the generated code
	int opened[MAX_DEPTH]; // the scope a DIE with children opened at each depth, or -1
	int depth = 1;
	scope_at[1] = -1;
	opened[0] = opened[1] = -1;
	while( p < u->end && depth > 0 ) {
		uint64 code = hlc_uleb(&p, u->end);
		if( code == 0 ) {
			depth--;
			if( opened[depth] >= 0 ) HLC_SCOPE(opened[depth])->next = hlc_scope_count;
			continue;
		}
		hlc_abbrev *a = hlc_find_abbrev(u, code);
		if( !a || !hlc_read_die(&p, u->end, u, d, a, &die) ) break;
		int current = scope_at[depth], made = -1, inner = current;
		if( a->tag == 0x2e && current == -1 && (die.has_low || die.has_ranges) ) { // DW_TAG_subprogram
			made = hlc_new_scope(-1);
			hlc_die_ranges(u, d, &die, &hlc_scope_ranges, made);
			hlc_scope *s = HLC_SCOPE(made);
			s->range_count = hlc_scope_ranges.count - s->first_range;
			bool generated = false;
			for(int i=0;i<s->range_count;i++) {
				hlc_range *r = hlc_scope_ranges.items + s->first_range + i;
				if( r->low >= (uintptr_t)hlc_text_begin && r->low < (uintptr_t)hlc_text_end ) generated = true;
			}
			if( generated ) {
				s->name = hlc_die_name(u, d, &die);
				for(int i=0;i<s->range_count;i++)
					hlc_push_range(&entry->subprograms, hlc_scope_ranges.items[s->first_range + i].low,
						hlc_scope_ranges.items[s->first_range + i].high, made);
				inner = made;
			} else {
				hlc_scope_ranges.count = s->first_range;
				hlc_scope_count--;
				made = -1;
				inner = -2;
			}
		} else if( a->tag == 0x1d && current >= 0 ) { // DW_TAG_inlined_subroutine
			made = hlc_new_scope(current);
			hlc_die_ranges(u, d, &die, &hlc_scope_ranges, made);
			hlc_scope *s = HLC_SCOPE(made);
			s->range_count = hlc_scope_ranges.count - s->first_range;
			s->name = hlc_die_name(u, d, &die);
			s->stmt_list = u->stmt_list;
			s->call_file = die.has_call ? (int)die.call_file.number : -1;
			s->call_line = (int)die.call_line.number;
			s->call_column = (int)die.call_column.number;
			inner = made;
		}
		if( a->children ) {
			if( depth + 1 >= MAX_DEPTH ) break;
			opened[depth] = made;
			depth++;
			scope_at[depth] = inner;
			opened[depth] = -1;
		}
	}
	// A unit cut short leaves its open scopes ending at the last one read.
	for(int i=depth;i>=0;i--) if( opened[i] >= 0 ) HLC_SCOPE(opened[i])->next = hlc_scope_count;
	qsort(entry->subprograms.items, (size_t)entry->subprograms.count, sizeof(hlc_range), hlc_compare_ranges);
	hlc_free_unit(u);
}

static const hlc_range *hlc_range_at( const hlc_ranges *v, uintptr_t target ) {
	int low = 0, high = v->count - 1, found = -1;
	while( low <= high ) {
		int middle = (low + high) >> 1;
		if( v->items[middle].low <= target ) { found = middle; low = middle + 1; } else high = middle - 1;
	}
	return found < 0 || target >= v->items[found].high ? NULL : v->items + found;
}

static bool hlc_scope_holds( int scope, uintptr_t target ) {
	hlc_scope *s = HLC_SCOPE(scope);
	for(int i=0;i<s->range_count;i++) {
		hlc_range *r = hlc_scope_ranges.items + s->first_range + i;
		if( target >= r->low && target < r->high ) return true;
	}
	return false;
}

/* The innermost scope at the call before return address `address`, or -1. */
HLC_STACK_INTERNAL int hlc_scope_at( void *address ) {
	if( hlc_units_state == 0 ) hlc_index_units();
	if( hlc_units_state < 0 ) return -1;
	uintptr_t target = (uintptr_t)address - 1;
	const hlc_range *unit = hlc_range_at(&hlc_unit_ranges, target);
	if( !unit ) return -1;
	hlc_unit_entry *entry = hlc_units + unit->tag;
	if( !entry->read ) hlc_read_unit_scopes(entry);
	const hlc_range *subprogram = hlc_range_at(&entry->subprograms, target);
	if( !subprogram ) return -1;
	int scope = subprogram->tag;
	for(;;) {
		int child = scope + 1, inner = -1;
		while( child < HLC_SCOPE(scope)->next ) {
			if( hlc_scope_holds(child, target) ) { inner = child; break; }
			child = HLC_SCOPE(child)->next;
		}
		if( inner < 0 ) return scope;
		scope = inner;
	}
}

/* The scope a captured frame points at, or -1 for a return address. */
HLC_STACK_INTERNAL int hlc_scope_of_frame( void *address ) {
	for(int i=0;i<hlc_scope_chunk_count;i++) {
		hlc_scope *chunk = hlc_scope_chunks[i];
		if( (hlc_scope*)address >= chunk && (hlc_scope*)address < chunk + HLC_SCOPE_CHUNK ) return i * HLC_SCOPE_CHUNK + (int)((hlc_scope*)address - chunk);
	}
	return -1;
}

/* The slot of the generated function a scope is a body of, or -1 for any other (an inlined runtime helper). */
HLC_STACK_INTERNAL int hlc_scope_slot( int scope ) {
	hlc_scope *s = HLC_SCOPE(scope);
	if( s->slot == -2 ) s->slot = s->name ? hlc_function_named(s->name) : -1;
	return s->slot;
}

/* The file of the call of an inlined scope. */
HLC_STACK_INTERNAL const char *hlc_call_file( hlc_scope *s ) {
	return hlc_line_unit_file(s->stmt_list, s->call_file);
}

#else
typedef int hlc_stack_dwarf_unused;
#endif
