#define HL_GC_WRITE_FAMILY "runtime/store"
#include "runtime.h"
#include "fs_system.h"

#ifdef HL_WIN
#include <windows.h>
#else
#include <errno.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <pthread.h>
#include <unistd.h>
#endif

/*
 * The checksum of a query store segment (compiler.query.QueryStore.SegmentChecksum, which mirrors it for runtimes without these
 * natives): eight lanes of 32-bit multiply-rotate rounds over little-endian words, folded into two words. It detects a damaged or
 * truncated segment; it is not a digest of what the segment holds. It is taken over pieces: the caller holds the lanes and the
 * bytes past the last whole round between them.
 */
#define STORE_P1 2654435761u
#define STORE_P2 2246822519u
#define STORE_P3 3266489917u

static inline uint32_t store_rotl(uint32_t value, int bits) {
	return (value << bits) | (value >> (32 - bits));
}

static inline uint32_t store_round(uint32_t lane, uint32_t word) {
	return store_rotl(lane + word * STORE_P2, 13) * STORE_P1;
}

static inline uint32_t store_word(const unsigned char *at) {
	return (uint32_t)at[0] | ((uint32_t)at[1] << 8) | ((uint32_t)at[2] << 16) | ((uint32_t)at[3] << 24);
}

static uint32_t store_fold(const uint32_t *lanes, uint32_t length) {
	uint32_t value = store_rotl(lanes[0], 1) + store_rotl(lanes[1], 7) + store_rotl(lanes[2], 12) + store_rotl(lanes[3], 18);
	value ^= length;
	value ^= value >> 15;
	value *= STORE_P2;
	value ^= value >> 13;
	value *= STORE_P3;
	value ^= value >> 16;
	return value;
}

/* Whole 32-byte rounds of `at`; the rest, fewer than 32 bytes, is the tail's. */
static void store_rounds(uint32_t *lanes, const unsigned char *at, size_t length) {
	for (size_t index = 0; index + 32 <= length; index += 32)
		for (int lane = 0; lane < 8; lane++) lanes[lane] = store_round(lanes[lane], store_word(at + index + lane * 4));
}

static void store_finish(uint32_t *lanes, const unsigned char *tail, size_t rest, uint32_t length, vbyte *output) {
	size_t index = 0;
	int lane = 0;
	for (; index + 4 <= rest; index += 4, lane++) lanes[lane] = store_round(lanes[lane], store_word(tail + index));
	if (index < rest) {
		uint32_t word = 0;
		for (int shift = 0; index < rest; index++, shift += 8) word |= (uint32_t)tail[index] << shift;
		lanes[lane] = store_round(lanes[lane], word);
	}
	uint32_t first = store_fold(lanes, length), second = store_fold(lanes + 4, length);
	for (int byte = 0; byte < 4; byte++) {
		output[byte] = (vbyte)(first >> (byte * 8));
		output[4 + byte] = (vbyte)(second >> (byte * 8));
	}
}

static void store_start(uint32_t *lanes) {
	for (int lane = 0; lane < 8; lane++) lanes[lane] = (uint32_t)(lane + 1) * STORE_P1;
}

static void store_load(uint32_t *lanes, const vbyte *from) {
	for (int lane = 0; lane < 8; lane++) lanes[lane] = store_word((const unsigned char *)from + lane * 4);
}

static void store_save(const uint32_t *lanes, vbyte *to) {
	for (int lane = 0; lane < 8; lane++)
		for (int byte = 0; byte < 4; byte++) to[lane * 4 + byte] = (vbyte)(lanes[lane] >> (byte * 8));
}

/* The rounds over `length` bytes of `input` from `offset`, a multiple of 32, on the lanes held as little-endian words. */
HL_PRIM void HL_NAME(__store_checksum_rounds)(vbyte *lanes, vbyte *input, int offset, int length) {
	if (lanes == NULL || offset < 0 || length < 0 || (length & 31) != 0 || (input == NULL && length != 0))
		hl_error("Invalid checksum buffer");
	uint32_t state[8];
	store_load(state, lanes);
	store_rounds(state, (const unsigned char *)input + offset, (size_t)length);
	store_save(state, lanes);
}
DEFINE_PRIM(_VOID,__store_checksum_rounds,_BYTES _BYTES _I32 _I32);

/* Ends a checksum: the `rest` bytes of `tail` after the last whole round, of `total` bytes in all. */
HL_PRIM void HL_NAME(__store_checksum_end)(vbyte *lanes, vbyte *tail, int rest, int total, vbyte *output) {
	if (lanes == NULL || tail == NULL || output == NULL || rest < 0 || rest >= 32) hl_error("Invalid checksum buffer");
	uint32_t state[8];
	store_load(state, lanes);
	store_finish(state, (const unsigned char *)tail, (size_t)rest, (uint32_t)total, output);
}
DEFINE_PRIM(_VOID,__store_checksum_end,_BYTES _BYTES _I32 _I32 _BYTES);

/* The checksum of the file at `path`, read in pieces, as the rounds and the end give it of its bytes; false when it cannot be read. */
HL_PRIM bool HL_NAME(__store_file_checksum)(vstring *path, vbyte *output) {
	if (path == NULL || output == NULL) hl_error("Invalid checksum argument");
#ifdef HL_WIN
	FILE *file = _wfopen((const wchar_t *)hx_string_ustr(path), L"rb");
#else
	HX_UTF8_BEGIN(owned, path);
	FILE *file = fopen(owned, "rb");
	HX_UTF8_END(owned);
#endif
	if (file == NULL) return false;
	static const size_t piece = 1 << 16;
	unsigned char *buffer = malloc(piece);
	if (buffer == NULL) { fclose(file); hl_error("Out of memory"); }
	uint32_t lanes[8];
	store_start(lanes);
	size_t held = 0, total = 0;
	bool failed = false;
	for (;;) {
		size_t count = fread(buffer + held, 1, piece - held, file);
		held += count;
		total += count;
		size_t whole = held & ~(size_t)31;
		if (count == 0) {
			failed = ferror(file) != 0;
			break;
		}
		store_rounds(lanes, buffer, whole);
		memmove(buffer, buffer + whole, held - whole);
		held -= whole;
	}
	fclose(file);
	if (!failed) store_finish(lanes, buffer, held, (uint32_t)total, output);
	free(buffer);
	return !failed;
}
DEFINE_PRIM(_BOOL,__store_file_checksum,_STRING _BYTES);

/*
 * A mapped file: the collector finalizes it once no Bytes over it is left, which unmaps it. Every mapping is on one list, for a
 * server's pause to give all their pages back (`__store_evict_all`).
 */
typedef struct store_mapping {
	void (*finalize)(void *);
	void *data;
	size_t size;
	struct store_mapping *next, **link;
} store_mapping;

/*
 * The list and its lock, held for a few instructions or an eviction and never across an allocation or a safepoint: a finalizer
 * that waits for it, with the other threads stopped, waits on no thread that is stopped. The collector does not see the list,
 * which holds no mapping alive: a finalizer takes its mapping off first.
 */
static store_mapping *store_mappings = NULL;
#ifdef HL_WIN
static SRWLOCK store_lock = SRWLOCK_INIT;
#define STORE_LOCK() AcquireSRWLockExclusive(&store_lock)
#define STORE_UNLOCK() ReleaseSRWLockExclusive(&store_lock)
#else
static pthread_mutex_t store_lock = PTHREAD_MUTEX_INITIALIZER;
#define STORE_LOCK() pthread_mutex_lock(&store_lock)
#define STORE_UNLOCK() pthread_mutex_unlock(&store_lock)
#endif

/* The bytes of every segment mapped now, for the compile server to report beside the collector's census. */
static volatile int64 store_mapped = 0;

static void store_unmap(void *value) {
	store_mapping *mapping = value;
	if (mapping->data == NULL) return;
	STORE_LOCK();
	*mapping->link = mapping->next;
	if (mapping->next != NULL) mapping->next->link = mapping->link;
	STORE_UNLOCK();
#ifdef HL_WIN
	UnmapViewOfFile(mapping->data);
#else
	munmap(mapping->data, mapping->size);
#endif
	mapping->data = NULL;
#ifdef HL_WIN
	InterlockedAdd64((volatile LONG64 *)&store_mapped, -(LONG64)mapping->size);
#else
	__atomic_sub_fetch(&store_mapped, (int64)mapping->size, __ATOMIC_RELAXED);
#endif
}

/* The collected object for the mapping of `size` bytes at `data`, on the list. */
static store_mapping *store_mapping_make(void *data, size_t size) {
	store_mapping *mapping = (store_mapping *)hl_gc_alloc_finalizer(sizeof(store_mapping));
	mapping->finalize = store_unmap;
	mapping->data = data;
	mapping->size = size;
	STORE_LOCK();
	mapping->next = store_mappings;
	mapping->link = &store_mappings;
	if (store_mappings != NULL) store_mappings->link = &mapping->next;
	store_mappings = mapping;
	STORE_UNLOCK();
#ifdef HL_WIN
	InterlockedAdd64((volatile LONG64 *)&store_mapped, (LONG64)size);
#else
	__atomic_add_fetch(&store_mapped, (int64)size, __ATOMIC_RELAXED);
#endif
	return mapping;
}

/*
 * Opens and maps `path` read-only into a GC-finalized `store_mapping`, or returns NULL: setting `*is_empty` for 0-byte files, else
 * after recording why, as std.fs's natives do (`hx_fs_fail`).
 */
static store_mapping *store_map_open(vstring *path, bool *is_empty) {
	*is_empty = false;
	if (path == NULL) hl_error("Invalid segment path");
	void *data = NULL;
	size_t size = 0;
#ifdef HL_WIN
	HANDLE file = CreateFileW((const wchar_t *)hx_string_ustr(path), GENERIC_READ,
		FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
	if (file == INVALID_HANDLE_VALUE) {
		hx_fs_fail(GetLastError());
		return NULL;
	}
	LARGE_INTEGER file_size;
	bool sized = GetFileSizeEx(file, &file_size);
	if (!sized || file_size.QuadPart > 0x7fffffff) {
		hx_fs_fail(sized ? ERROR_FILE_TOO_LARGE : GetLastError());
		CloseHandle(file);
		return NULL;
	}
	if (file_size.QuadPart == 0) {
		CloseHandle(file);
		*is_empty = true;
		return NULL;
	}
	HANDLE mapping_handle = CreateFileMappingW(file, NULL, PAGE_READONLY, 0, 0, NULL);
	if (mapping_handle != NULL) data = MapViewOfFile(mapping_handle, FILE_MAP_READ, 0, 0, 0);
	if (data == NULL) hx_fs_fail(GetLastError());
	if (mapping_handle != NULL) CloseHandle(mapping_handle);
	CloseHandle(file);
	if (data == NULL) return NULL;
	size = (size_t)file_size.QuadPart;
#else
	HX_UTF8_BEGIN(owned, path);
	int descriptor = open(owned, O_RDONLY
#ifdef O_CLOEXEC
		| O_CLOEXEC
#endif
	);
	int error = errno;
	HX_UTF8_END(owned);
	if (descriptor < 0) {
		hx_fs_fail(error);
		return NULL;
	}
	struct stat status;
	error = fstat(descriptor, &status) != 0 ? errno
		: S_ISDIR(status.st_mode) ? EISDIR
		: !S_ISREG(status.st_mode) ? ENODEV
		: status.st_size < 0 || status.st_size > 0x7fffffff ? EFBIG : 0;
	if (error != 0) {
		close(descriptor);
		hx_fs_fail(error);
		return NULL;
	}
	if (status.st_size == 0) {
		close(descriptor);
		*is_empty = true;
		return NULL;
	}
	data = mmap(NULL, (size_t)status.st_size, PROT_READ, MAP_PRIVATE, descriptor, 0);
	error = errno;
	close(descriptor);
	if (data == MAP_FAILED) {
		hx_fs_fail(error);
		return NULL;
	}
	size = (size_t)status.st_size;
#endif
	return store_mapping_make(data, size);
}

/*
 * The segment file at `path` mapped read-only, as Bytes over the mapping (compiler.tools.QueryStoreFiles.segment); NULL when it
 * cannot be opened or mapped. A segment is never written in place, so what is read from it (a body, a section) can stay where it
 * lies: the mapping is held while the Bytes or any view of them is, and unmapped by the collector after. On Windows the file is
 * opened to let others delete it, which takes effect once no process maps it.
 */
HL_PRIM hx_bytes *HL_NAME(__store_map)(vstring *path) {
	bool is_empty = false;
	store_mapping *mapping = store_map_open(path, &is_empty);
	if (is_empty) return hx_bytes_make(0);
	if (mapping == NULL) return NULL;
	hx_bytes *bytes = hx_bytes_wrap((vbyte *)mapping->data, (int)mapping->size);
	bytes->owner = mapping;
	return bytes;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),__store_map,_STRING);

/*
 * `size` bytes of a file of their own in `directory`, mapped to be written and read as memory is: for what a waiting process keeps
 * but seldom reads (compiler.core.ColdArena), whose pages the system can write out and take back where a heap's it cannot. The file
 * has no name once this returns, so it goes with the mapping or the process. Its blocks are allocated here, as a page the disk had
 * no room for would fail at the write to it. NULL where that cannot be done (and on Windows): the caller keeps what it has.
 */
HL_PRIM hx_bytes *HL_NAME(__store_scratch)(vstring *directory, int size) {
	if (directory == NULL || size <= 0) hl_error("Invalid scratch mapping");
#ifdef HL_WIN
	return NULL;
#else
	size_t length = directory->bytes == NULL ? 0 : (size_t)directory->length;
	static const char name[] = "/.cold-XXXXXX";
	char *path = malloc(length + sizeof(name));
	if (path == NULL)
		return NULL;
	if (length > 0)
		memcpy(path, directory->bytes, length);
	memcpy(path + length, name, sizeof(name));
	int descriptor = mkstemp(path);
	if (descriptor < 0) {
		free(path);
		return NULL;
	}
	unlink(path);
	free(path);
	fcntl(descriptor, F_SETFD, FD_CLOEXEC);
	bool allocated;
#ifdef __linux__
	allocated = posix_fallocate(descriptor, 0, size) == 0;
#else
	static const char zeros[1 << 16];
	size_t written = 0;
	while (written < (size_t)size) {
		size_t rest = (size_t)size - written;
		ssize_t count = write(descriptor, zeros, rest < sizeof(zeros) ? rest : sizeof(zeros));
		if (count < 0 && errno == EINTR) continue;
		if (count <= 0) break;
		written += (size_t)count;
	}
	allocated = written == (size_t)size;
#endif
	void *data = allocated ? mmap(NULL, (size_t)size, PROT_READ | PROT_WRITE, MAP_SHARED, descriptor, 0) : MAP_FAILED;
	close(descriptor);
	if (data == MAP_FAILED) return NULL;
	store_mapping *mapping = store_mapping_make(data, (size_t)size);
	hx_bytes *bytes = hx_bytes_wrap((vbyte *)data, size);
	bytes->owner = mapping;
	return bytes;
#endif
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),__store_scratch,_STRING _I32);

/* Whether `at` is in a mapping, whoever made it. */
HL_PRIM bool HL_NAME(__store_holds)(vbyte *at) {
	bool held = false;
	STORE_LOCK();
	for (store_mapping *mapping = store_mappings; mapping != NULL && !held; mapping = mapping->next)
		held = (char *)at >= (char *)mapping->data && (char *)at < (char *)mapping->data + mapping->size;
	STORE_UNLOCK();
	return held;
}
DEFINE_PRIM(_BOOL,__store_holds,_BYTES);

/*
 * Has `bytes` hold what it holds in `target` (`__store_scratch`) from `offset`, copied there, so its own block is the collector's to
 * free; every holder of `bytes` reads the same bytes as before. Nothing for Bytes over memory another object owns. No view of `bytes`
 * may be kept, as it would read the block that is gone.
 */
HL_PRIM bool HL_NAME(__store_move)(hx_bytes *bytes, hx_bytes *target, int offset) {
	if (bytes == NULL || bytes->owner != NULL || bytes->roots != NULL || bytes->length == 0) return false;
	hx_bytes_bounds(target, offset, bytes->length);
	vbyte *to = target->data + offset;
	memcpy(to, bytes->data, bytes->length);
	hl_gc_store_ref(&bytes->owner, target, &hlt_abstract);
	hl_gc_store_ref(&bytes->data, to, &hlt_bytes);
	return true;
}
DEFINE_PRIM(_BOOL,__store_move,_ABSTRACT(hx_bytes) _ABSTRACT(hx_bytes) _I32);

HL_PRIM int HL_NAME(__store_text_size)(vstring *text) {
	return hx_string_units(text);
}
DEFINE_PRIM(_I32,__store_text_size,_STRING);

HL_PRIM bool HL_NAME(__store_holds_text)(vstring *text) {
	return text != NULL && HL_NAME(__store_holds)((vbyte *)text->bytes);
}
DEFINE_PRIM(_BOOL,__store_holds_text,_STRING);

/*
 * Has the String `text` read its storage, and the NUL after it, in `target` (`__store_scratch`) from `offset`. A String has no owner
 * to hold the mapping by, so the caller keeps `target` for as long as any may hold the String. `over`, Bytes over the whole text
 * (`__bytes_over_string`) or NULL, follow it; other Bytes over the old block keep that.
 */
HL_PRIM void HL_NAME(__store_move_text)(vstring *text, hx_bytes *over, hx_bytes *target, int offset) {
	if (text == NULL) hl_error("Cannot move a null text");
	int size = hx_string_units(text) + 1;
	hx_bytes_bounds(target, offset, size);
	vbyte *to = target->data + offset;
	memcpy(to, hx_string_data(text), size);
	if (over != NULL && over->owner == text && over->data == (vbyte *)text->bytes)
		hl_gc_store_ref(&over->data, to, &hlt_bytes);
	hl_gc_store_ref(&text->bytes, to, &hlt_bytes);
}
DEFINE_PRIM(_VOID,__store_move_text,_STRING _ABSTRACT(hx_bytes) _ABSTRACT(hx_bytes) _I32);

/* `bytes` as the owner of a span over its memory (runtime.memory.Span.owner). */
HL_PRIM vbyte *HL_NAME(__store_owner)(hx_bytes *bytes) {
	return (vbyte *)bytes;
}
DEFINE_PRIM(_BYTES,__store_owner,_ABSTRACT(hx_bytes));

/*
 * Raw read-only mapping handle for stock-Haxe HL builds (`portable.StoreNatives.map`), where `haxe.io.Bytes` is a Haxe class
 * rather than `hx_bytes`. Returns NULL for empty files or when mapping fails so the caller can fall back cleanly.
 */
HL_PRIM store_mapping *HL_NAME(__store_map_raw)(vstring *path) {
	bool is_empty = false;
	return store_map_open(path, &is_empty);
}
DEFINE_PRIM(_ABSTRACT(store_mapping),__store_map_raw,_STRING);

HL_PRIM vbyte *HL_NAME(__store_mapping_data)(store_mapping *mapping) {
	return mapping == NULL ? NULL : (vbyte *)mapping->data;
}
DEFINE_PRIM(_BYTES,__store_mapping_data,_ABSTRACT(store_mapping));

HL_PRIM int HL_NAME(__store_mapping_size)(store_mapping *mapping) {
	return mapping == NULL ? 0 : (int)mapping->size;
}
DEFINE_PRIM(_I32,__store_mapping_size,_ABSTRACT(store_mapping));

/* The mapping `bytes` lies over, as `__store_map` made it, or NULL: not a view of such Bytes, whose owner is the Bytes viewed. */
static store_mapping *store_mapping_of(hx_bytes *bytes) {
	if (bytes == NULL || bytes->owner == NULL) return NULL;
	store_mapping *mapping = (store_mapping *)bytes->owner;
	return mapping->finalize == store_unmap && mapping->data != NULL ? mapping : NULL;
}

/*
 * Deterministically unmaps `bytes` if it is backed by a `store_mapping` (safe no-op otherwise). The Bytes is empty first, so a read
 * of it afterwards is out of bounds; a view made of it (`__bytes_view`) would read memory that is gone, so the caller has none.
 */
HL_PRIM void HL_NAME(__store_unmap)(hx_bytes *bytes) {
	store_mapping *mapping = store_mapping_of(bytes);
	if (mapping == NULL) return;
	bytes->length = 0;
	bytes->data = NULL;
	store_unmap(mapping);
	hl_gc_store_ref(&bytes->owner, NULL, &hlt_abstract);
}
DEFINE_PRIM(_VOID,__store_unmap,_ABSTRACT(hx_bytes));

static void store_evict_pages(store_mapping *mapping, size_t offset, size_t length);

/*
 * Ends the use of `bytes` while views of it (`__bytes_view`) are kept: its pages leave the resident set now, and it is empty, so a
 * read of it is out of bounds. It still holds the mapping, which the views keep through it and the collector unmaps after them.
 */
HL_PRIM void HL_NAME(__store_close)(hx_bytes *bytes) {
	store_mapping *mapping = store_mapping_of(bytes);
	if (mapping == NULL) return;
	bytes->length = 0;
	bytes->data = NULL;
	store_evict_pages(mapping, 0, mapping->size);
}
DEFINE_PRIM(_VOID,__store_close,_ABSTRACT(hx_bytes));

/* Deterministically unmaps a raw `store_mapping` handle (safe no-op if already unmapped). */
HL_PRIM void HL_NAME(__store_unmap_raw)(store_mapping *mapping) {
	if (mapping == NULL) return;
	store_unmap(mapping);
}
DEFINE_PRIM(_VOID,__store_unmap_raw,_ABSTRACT(store_mapping));

/*
 * Gives the pages of a mapping that `length` bytes from `offset` touch back to the system: they leave the resident set now, and the
 * next read of one brings it back from the file, or from the page cache, where it most often still is. A mapping is read-only or
 * shared with its file, so a page written, or partly outside the range, loses nothing.
 */
static void store_evict_pages(store_mapping *mapping, size_t offset, size_t length) {
	if (length == 0) return;
#ifdef HL_WIN
	/* Unlocking pages that are not locked takes them out of the working set (and fails with ERROR_NOT_LOCKED, as documented);
	   DiscardVirtualMemory takes private pages only. */
	VirtualUnlock((char *)mapping->data + offset, length);
#else
	size_t page = (size_t)sysconf(_SC_PAGESIZE), start = offset & ~(page - 1);
	madvise((char *)mapping->data + start, offset + length - start, MADV_DONTNEED);
#endif
}

/* `length` bytes of mapped `bytes` from `offset` out of the resident set; nothing for Bytes that `__store_map` did not make. */
HL_PRIM void HL_NAME(__store_evict)(hx_bytes *bytes, int offset, int length) {
	hx_bytes_bounds(bytes, offset, length);
	store_mapping *mapping = store_mapping_of(bytes);
	if (mapping != NULL) store_evict_pages(mapping, (size_t)offset, (size_t)length);
}
DEFINE_PRIM(_VOID,__store_evict,_ABSTRACT(hx_bytes) _I32 _I32);

/* Every mapping of the process out of the resident set, whoever holds it. */
HL_PRIM void HL_NAME(__store_evict_all)(void) {
	STORE_LOCK();
	for (store_mapping *mapping = store_mappings; mapping != NULL; mapping = mapping->next)
		store_evict_pages(mapping, 0, mapping->size);
	STORE_UNLOCK();
}
DEFINE_PRIM(_VOID,__store_evict_all,_NO_ARG);

/* How mapped `bytes` will be read, for the system's read-ahead: 1 in order, 2 anywhere, else as it reads by default. */
HL_PRIM void HL_NAME(__store_advise)(hx_bytes *bytes, int access) {
#ifndef HL_WIN
	store_mapping *mapping = store_mapping_of(bytes);
	if (mapping != NULL)
		madvise(mapping->data, mapping->size, access == 1 ? MADV_SEQUENTIAL : access == 2 ? MADV_RANDOM : MADV_NORMAL);
#endif
}
DEFINE_PRIM(_VOID,__store_advise,_ABSTRACT(hx_bytes) _I32);

/* How many bytes of segments are mapped now (`__store_map`), until the collector finalizes their mappings. */
HL_PRIM double HL_NAME(__store_mapped_bytes)(void) {
#ifdef HL_WIN
	return (double)InterlockedAdd64((volatile LONG64 *)&store_mapped, 0);
#else
	return (double)__atomic_load_n(&store_mapped, __ATOMIC_RELAXED);
#endif
}
DEFINE_PRIM(_F64,__store_mapped_bytes,_NO_ARG);

/* Provided by vendor/hashlink/include/lz4/lz4.c (linked into libhl, hl, libhl-aot, and libhaxeon-app). */
extern int LZ4_decompress_safe(const char *src, char *dst, int compressedSize, int dstCapacity);

/*
 * Decompresses the LZ4 block at `source[offset, offset + length)` into `target[0, capacity)` (portable.Lz4.decompress).
 * Returns the decoded byte count (>= 0) on success, or a negative value when the input is malformed or exceeds `capacity`.
 */
HL_PRIM int HL_NAME(__store_lz4_decompress)(vbyte *source, int offset, int length, vbyte *target, int capacity) {
	if (source == NULL || offset < 0 || length < 0 || capacity < 0 || (target == NULL && capacity > 0)) return -1;
	return LZ4_decompress_safe((const char *)source + offset, (char *)target, length, capacity);
}
DEFINE_PRIM(_I32,__store_lz4_decompress,_BYTES _I32 _I32 _BYTES _I32);

static inline uint32_t store_zigzag_encode(uint32_t word) {
	return (word << 1) ^ (0u - (word >> 31));
}

static inline uint32_t store_zigzag_decode(uint32_t value) {
	return (value >> 1) ^ (0u - (value & 1u));
}

static void store_transpose4_raw(const unsigned char *src, unsigned char *dst, int word_count, bool zigzag) {
	unsigned char *p0 = dst;
	unsigned char *p1 = dst + word_count;
	unsigned char *p2 = dst + word_count * 2;
	unsigned char *p3 = dst + word_count * 3;
	if (zigzag) {
		for (int i = 0; i < word_count; i++) {
			uint32_t w = store_word(src + i * 4);
			uint32_t v = store_zigzag_encode(w);
			p0[i] = (unsigned char)(v & 0xFFu);
			p1[i] = (unsigned char)((v >> 8) & 0xFFu);
			p2[i] = (unsigned char)((v >> 16) & 0xFFu);
			p3[i] = (unsigned char)(v >> 24);
		}
	} else {
		for (int i = 0; i < word_count; i++) {
			const unsigned char *at = src + i * 4;
			p0[i] = at[0];
			p1[i] = at[1];
			p2[i] = at[2];
			p3[i] = at[3];
		}
	}
}

static void store_untranspose4_raw(const unsigned char *src, unsigned char *dst, int word_count, bool zigzag) {
	const unsigned char *p0 = src;
	const unsigned char *p1 = src + word_count;
	const unsigned char *p2 = src + word_count * 2;
	const unsigned char *p3 = src + word_count * 3;
	if (zigzag) {
		for (int i = 0; i < word_count; i++) {
			uint32_t v = (uint32_t)p0[i] | ((uint32_t)p1[i] << 8) | ((uint32_t)p2[i] << 16) | ((uint32_t)p3[i] << 24);
			uint32_t w = store_zigzag_decode(v);
			unsigned char *out = dst + i * 4;
			out[0] = (unsigned char)(w & 0xFFu);
			out[1] = (unsigned char)((w >> 8) & 0xFFu);
			out[2] = (unsigned char)((w >> 16) & 0xFFu);
			out[3] = (unsigned char)(w >> 24);
		}
	} else {
		for (int i = 0; i < word_count; i++) {
			unsigned char *out = dst + i * 4;
			out[0] = p0[i];
			out[1] = p1[i];
			out[2] = p2[i];
			out[3] = p3[i];
		}
	}
}

static void store_transpose8_raw(const unsigned char *src, unsigned char *dst, int quad_count) {
	unsigned char *p0 = dst;
	unsigned char *p1 = dst + quad_count;
	unsigned char *p2 = dst + quad_count * 2;
	unsigned char *p3 = dst + quad_count * 3;
	unsigned char *p4 = dst + quad_count * 4;
	unsigned char *p5 = dst + quad_count * 5;
	unsigned char *p6 = dst + quad_count * 6;
	unsigned char *p7 = dst + quad_count * 7;
	for (int i = 0; i < quad_count; i++) {
		const unsigned char *at = src + i * 8;
		p0[i] = at[0];
		p1[i] = at[1];
		p2[i] = at[2];
		p3[i] = at[3];
		p4[i] = at[4];
		p5[i] = at[5];
		p6[i] = at[6];
		p7[i] = at[7];
	}
}

static void store_untranspose8_raw(const unsigned char *src, unsigned char *dst, int quad_count) {
	const unsigned char *p0 = src;
	const unsigned char *p1 = src + quad_count;
	const unsigned char *p2 = src + quad_count * 2;
	const unsigned char *p3 = src + quad_count * 3;
	const unsigned char *p4 = src + quad_count * 4;
	const unsigned char *p5 = src + quad_count * 5;
	const unsigned char *p6 = src + quad_count * 6;
	const unsigned char *p7 = src + quad_count * 7;
	for (int i = 0; i < quad_count; i++) {
		unsigned char *out = dst + i * 8;
		out[0] = p0[i];
		out[1] = p1[i];
		out[2] = p2[i];
		out[3] = p3[i];
		out[4] = p4[i];
		out[5] = p5[i];
		out[6] = p6[i];
		out[7] = p7[i];
	}
}

/* Splits `word_count` little-endian 32-bit words into 4 contiguous byte planes (optionally zigzag-encoded first). */
HL_PRIM void HL_NAME(__store_transpose4)(vbyte *source, int offset, vbyte *target, int target_offset, int word_count, bool zigzag) {
	if (source == NULL || target == NULL || offset < 0 || target_offset < 0 || word_count <= 0) return;
	store_transpose4_raw((const unsigned char *)source + offset, (unsigned char *)target + target_offset, word_count, zigzag);
}
DEFINE_PRIM(_VOID,__store_transpose4,_BYTES _I32 _BYTES _I32 _I32 _BOOL);

/*
 * Decompresses an LZ4 block of `prefix_bytes + word_count * 4` bytes, copies `prefix_bytes` verbatim into `target`, and
 * untransposes the trailing `word_count` 32-bit words from 4 byte planes directly into `target + prefix_bytes` with no GC allocation.
 */
HL_PRIM int HL_NAME(__store_lz4_decompress_transpose4)(vbyte *source, int offset, int length, vbyte *target, int prefix_bytes, int word_count, bool zigzag) {
	if (source == NULL || offset < 0 || length < 0 || prefix_bytes < 0 || word_count < 0) return -1;
	if (word_count > (INT32_MAX - prefix_bytes) / 4) return -1;
	int total = prefix_bytes + word_count * 4;
	if (total == 0) return 0;
	if (target == NULL) return -1;
	unsigned char stack_buf[32768];
	unsigned char *tmp = total <= (int)sizeof(stack_buf) ? stack_buf : (unsigned char *)malloc((size_t)total);
	if (tmp == NULL) return -1;
	int decoded = LZ4_decompress_safe((const char *)source + offset, (char *)tmp, length, total);
	if (decoded == total) {
		if (prefix_bytes > 0) memcpy(target, tmp, (size_t)prefix_bytes);
		if (word_count > 0) store_untranspose4_raw(tmp + prefix_bytes, (unsigned char *)target + prefix_bytes, word_count, zigzag);
	}
	if (tmp != stack_buf) free(tmp);
	return decoded;
}
DEFINE_PRIM(_I32,__store_lz4_decompress_transpose4,_BYTES _I32 _I32 _BYTES _I32 _I32 _BOOL);

/* Splits `quad_count` little-endian 64-bit values into 8 contiguous byte planes. */
HL_PRIM void HL_NAME(__store_transpose8)(vbyte *source, int offset, vbyte *target, int target_offset, int quad_count) {
	if (source == NULL || target == NULL || offset < 0 || target_offset < 0 || quad_count <= 0) return;
	store_transpose8_raw((const unsigned char *)source + offset, (unsigned char *)target + target_offset, quad_count);
}
DEFINE_PRIM(_VOID,__store_transpose8,_BYTES _I32 _BYTES _I32 _I32);

/* Decompresses an LZ4 block of `quad_count * 8` bytes and untransposes 8 byte planes directly into `target` with no GC allocation. */
HL_PRIM int HL_NAME(__store_lz4_decompress_transpose8)(vbyte *source, int offset, int length, vbyte *target, int quad_count) {
	if (source == NULL || offset < 0 || length < 0 || quad_count < 0 || quad_count > INT32_MAX / 8) return -1;
	int total = quad_count * 8;
	if (total == 0) return 0;
	if (target == NULL) return -1;
	unsigned char stack_buf[32768];
	unsigned char *tmp = total <= (int)sizeof(stack_buf) ? stack_buf : (unsigned char *)malloc((size_t)total);
	if (tmp == NULL) return -1;
	int decoded = LZ4_decompress_safe((const char *)source + offset, (char *)tmp, length, total);
	if (decoded == total) {
		store_untranspose8_raw(tmp, (unsigned char *)target, quad_count);
	}
	if (tmp != stack_buf) free(tmp);
	return decoded;
}
DEFINE_PRIM(_I32,__store_lz4_decompress_transpose8,_BYTES _I32 _I32 _BYTES _I32);
