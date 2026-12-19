#include "runtime.h"
#if !defined(_WIN32)
#include <pthread.h>
#endif

/* The directory watcher's natives (native/watch/watch.h), used by both std.fs.Watcher and tools.DirectoryWatcher:
   they hold the watch in a finalized handle and report each changed path as a Haxe String. */
#include "../watch/watch.h"

/* std.fs.Watcher's watch: closed when the watcher is, or when it is collected.
   The lock is an OS mutex embedded in the finalizer block (not a GC-allocated hl_mutex) because
   hl_gc_alloc_finalizer blocks are not scanned for GC pointers. */
typedef struct {
	void (*finalize)( void * );
	hx_watch *watch;
	bool lock_ready;
#if defined(_WIN32)
	CRITICAL_SECTION lock;
#else
	pthread_mutex_t lock;
#endif
} hx_watcher;

static void hx_watcher_lock( hx_watcher *watcher ) {
	if( !watcher->lock_ready ) return;
#if defined(_WIN32)
	EnterCriticalSection(&watcher->lock);
#else
	pthread_mutex_lock(&watcher->lock);
#endif
}

static void hx_watcher_unlock( hx_watcher *watcher ) {
	if( !watcher->lock_ready ) return;
#if defined(_WIN32)
	LeaveCriticalSection(&watcher->lock);
#else
	pthread_mutex_unlock(&watcher->lock);
#endif
}

static void hx_watcher_close( hx_watcher *watcher ) {
	if( watcher == NULL ) return;
	hx_watch *watch = NULL;
	hx_watcher_lock(watcher);
	watch = watcher->watch;
	watcher->watch = NULL;
	hx_watcher_unlock(watcher);
	if( watch != NULL ) hx_watch_destroy(watch);
}

static void hx_watcher_finalize( void *value ) {
	hx_watcher *watcher = (hx_watcher *)value;
	hx_watcher_close(watcher);
	if( watcher->lock_ready ) {
		watcher->lock_ready = false;
#if defined(_WIN32)
		DeleteCriticalSection(&watcher->lock);
#else
		pthread_mutex_destroy(&watcher->lock);
#endif
	}
}

/* A watcher with nothing added, or null where the platform has no backend. */
HL_PRIM hx_watcher *HL_NAME(__watch_open)( void ) {
	hx_watch *watch = hx_watch_create();
	if( watch == NULL ) return NULL;
	hx_watcher *watcher = (hx_watcher *)hl_gc_alloc_finalizer(sizeof(hx_watcher));
	memset(watcher, 0, sizeof(*watcher));
	watcher->finalize = hx_watcher_finalize;
	watcher->watch = watch;
#if defined(_WIN32)
	InitializeCriticalSection(&watcher->lock);
	watcher->lock_ready = true;
#else
	if( pthread_mutex_init(&watcher->lock, NULL) != 0 ) {
		watcher->watch = NULL;
		hx_watch_destroy(watch);
		return NULL;
	}
	watcher->lock_ready = true;
#endif
	return watcher;
}
DEFINE_PRIM(_ABSTRACT(hx_watcher),__watch_open,_NO_ARG);

/* Watches a directory, and everything under it when `recursive`: a hx_watch_status, 0 when it is watched. */
HL_PRIM int HL_NAME(__watch_add)( hx_watcher *watcher, vstring *path, bool recursive ) {
	const char *utf8 = hx_string_utf8(path);
	if( watcher->watch == NULL || utf8 == NULL ) return HX_WATCH_FAILED;
	return (int)hx_watch_add(watcher->watch,utf8,recursive ? 1 : 0);
}
DEFINE_PRIM(_I32,__watch_add,_ABSTRACT(hx_watcher) _STRING _BOOL);

/* Stops watching a directory added before; false when it was not. */
HL_PRIM bool HL_NAME(__watch_remove)( hx_watcher *watcher, vstring *path ) {
	const char *utf8 = hx_string_utf8(path);
	return watcher->watch != NULL && utf8 != NULL && hx_watch_remove(watcher->watch,utf8) == 0;
}
DEFINE_PRIM(_BOOL,__watch_remove,_ABSTRACT(hx_watcher) _STRING);

/* Leaves a directory and everything under it out of the recursive registrations. */
HL_PRIM bool HL_NAME(__watch_exclude)( hx_watcher *watcher, vstring *path ) {
	const char *utf8 = hx_string_utf8(path);
	return watcher->watch != NULL && utf8 != NULL && hx_watch_exclude(watcher->watch,utf8) == 0;
}
DEFINE_PRIM(_BOOL,__watch_exclude,_ABSTRACT(hx_watcher) _STRING);

/* Waits up to `milliseconds` (negative: without limit): 0 nothing, 1 changes, 2 changes may have been lost. */
HL_PRIM int HL_NAME(__watch_wait)( hx_watcher *watcher, int milliseconds ) {
	if( watcher->watch == NULL ) return HX_WATCH_RESCAN;
	hl_blocking(true);
	hx_watch_result result = hx_watch_wait(watcher->watch,milliseconds);
	hl_blocking(false);
	return (int)result;
}
DEFINE_PRIM(_I32,__watch_wait,_ABSTRACT(hx_watcher) _I32);

/* How many changes the last wait consumed. */
HL_PRIM int HL_NAME(__watch_change_count)( hx_watcher *watcher ) {
	int count = 0;
	if( watcher->watch != NULL ) hx_watch_changes(watcher->watch,&count);
	return count;
}
DEFINE_PRIM(_I32,__watch_change_count,_ABSTRACT(hx_watcher));

/* Change `index`'s kind: 1 added, 2 removed, 3 modified. */
HL_PRIM int HL_NAME(__watch_change_kind)( hx_watcher *watcher, int index ) {
	int count = 0;
	const hx_watch_change *changes = watcher->watch == NULL ? NULL : hx_watch_changes(watcher->watch,&count);
	return index >= 0 && index < count ? (int)changes[index].kind : 0;
}
DEFINE_PRIM(_I32,__watch_change_kind,_ABSTRACT(hx_watcher) _I32);

/* Change `index`'s path. */
HL_PRIM vstring *HL_NAME(__watch_change_path)( hx_watcher *watcher, int index ) {
	int count = 0;
	const hx_watch_change *changes = watcher->watch == NULL ? NULL : hx_watch_changes(watcher->watch,&count);
	return index >= 0 && index < count ? hx_string_from_utf8(changes[index].path) : NULL;
}
DEFINE_PRIM(_STRING,__watch_change_path,_ABSTRACT(hx_watcher) _I32);

/* From any thread: makes a wait in progress, or the next one, return. */
HL_PRIM void HL_NAME(__watch_wake)( hx_watcher *watcher ) {
	if( watcher == NULL ) return;
	hx_watcher_lock(watcher);
	hx_watch *watch = watcher->watch;
	if( watch != NULL ) hx_watch_wake(watch);
	hx_watcher_unlock(watcher);
}
DEFINE_PRIM(_VOID,__watch_wake,_ABSTRACT(hx_watcher));

HL_PRIM void HL_NAME(__watch_close)( hx_watcher *watcher ) {
	hx_watcher_close(watcher);
}
DEFINE_PRIM(_VOID,__watch_close,_ABSTRACT(hx_watcher));
