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
	realtime_watch *watch;
	bool lock_ready;
#if defined(_WIN32)
	CRITICAL_SECTION lock;
#else
	pthread_mutex_t lock;
#endif
} realtime_watcher;

static void realtime_watcher_lock( realtime_watcher *watcher ) {
	if( !watcher->lock_ready ) return;
#if defined(_WIN32)
	EnterCriticalSection(&watcher->lock);
#else
	pthread_mutex_lock(&watcher->lock);
#endif
}

static void realtime_watcher_unlock( realtime_watcher *watcher ) {
	if( !watcher->lock_ready ) return;
#if defined(_WIN32)
	LeaveCriticalSection(&watcher->lock);
#else
	pthread_mutex_unlock(&watcher->lock);
#endif
}

static void realtime_watcher_close( realtime_watcher *watcher ) {
	if( watcher == NULL ) return;
	realtime_watch *watch = NULL;
	realtime_watcher_lock(watcher);
	watch = watcher->watch;
	watcher->watch = NULL;
	realtime_watcher_unlock(watcher);
	if( watch != NULL ) realtime_watch_destroy(watch);
}

static void realtime_watcher_finalize( void *value ) {
	realtime_watcher *watcher = (realtime_watcher *)value;
	realtime_watcher_close(watcher);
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
HL_PRIM realtime_watcher *HL_NAME(__watch_open)( void ) {
	realtime_watch *watch = realtime_watch_create();
	if( watch == NULL ) return NULL;
	realtime_watcher *watcher = (realtime_watcher *)hl_gc_alloc_finalizer(sizeof(realtime_watcher));
	memset(watcher, 0, sizeof(*watcher));
	watcher->finalize = realtime_watcher_finalize;
	watcher->watch = watch;
#if defined(_WIN32)
	InitializeCriticalSection(&watcher->lock);
	watcher->lock_ready = true;
#else
	if( pthread_mutex_init(&watcher->lock, NULL) != 0 ) {
		watcher->watch = NULL;
		realtime_watch_destroy(watch);
		return NULL;
	}
	watcher->lock_ready = true;
#endif
	return watcher;
}
DEFINE_PRIM(_ABSTRACT(realtime_watcher),__watch_open,_NO_ARG);

/* Watches a directory, and everything under it when `recursive`: a realtime_watch_status, 0 when it is watched. */
HL_PRIM int HL_NAME(__watch_add)( realtime_watcher *watcher, vstring *path, bool recursive ) {
	const char *utf8 = realtime_string_utf8(path);
	if( watcher->watch == NULL || utf8 == NULL ) return REALTIME_WATCH_FAILED;
	return (int)realtime_watch_add(watcher->watch,utf8,recursive ? 1 : 0);
}
DEFINE_PRIM(_I32,__watch_add,_ABSTRACT(realtime_watcher) _STRING _BOOL);

/* Stops watching a directory added before; false when it was not. */
HL_PRIM bool HL_NAME(__watch_remove)( realtime_watcher *watcher, vstring *path ) {
	const char *utf8 = realtime_string_utf8(path);
	return watcher->watch != NULL && utf8 != NULL && realtime_watch_remove(watcher->watch,utf8) == 0;
}
DEFINE_PRIM(_BOOL,__watch_remove,_ABSTRACT(realtime_watcher) _STRING);

/* Leaves a directory and everything under it out of the recursive registrations. */
HL_PRIM bool HL_NAME(__watch_exclude)( realtime_watcher *watcher, vstring *path ) {
	const char *utf8 = realtime_string_utf8(path);
	return watcher->watch != NULL && utf8 != NULL && realtime_watch_exclude(watcher->watch,utf8) == 0;
}
DEFINE_PRIM(_BOOL,__watch_exclude,_ABSTRACT(realtime_watcher) _STRING);

/* Waits up to `milliseconds` (negative: without limit): 0 nothing, 1 changes, 2 changes may have been lost. */
HL_PRIM int HL_NAME(__watch_wait)( realtime_watcher *watcher, int milliseconds ) {
	if( watcher->watch == NULL ) return REALTIME_WATCH_RESCAN;
	hl_blocking(true);
	realtime_watch_result result = realtime_watch_wait(watcher->watch,milliseconds);
	hl_blocking(false);
	return (int)result;
}
DEFINE_PRIM(_I32,__watch_wait,_ABSTRACT(realtime_watcher) _I32);

/* How many changes the last wait consumed. */
HL_PRIM int HL_NAME(__watch_change_count)( realtime_watcher *watcher ) {
	int count = 0;
	if( watcher->watch != NULL ) realtime_watch_changes(watcher->watch,&count);
	return count;
}
DEFINE_PRIM(_I32,__watch_change_count,_ABSTRACT(realtime_watcher));

/* Change `index`'s kind: 1 added, 2 removed, 3 modified. */
HL_PRIM int HL_NAME(__watch_change_kind)( realtime_watcher *watcher, int index ) {
	int count = 0;
	const realtime_watch_change *changes = watcher->watch == NULL ? NULL : realtime_watch_changes(watcher->watch,&count);
	return index >= 0 && index < count ? (int)changes[index].kind : 0;
}
DEFINE_PRIM(_I32,__watch_change_kind,_ABSTRACT(realtime_watcher) _I32);

/* Change `index`'s path. */
HL_PRIM vstring *HL_NAME(__watch_change_path)( realtime_watcher *watcher, int index ) {
	int count = 0;
	const realtime_watch_change *changes = watcher->watch == NULL ? NULL : realtime_watch_changes(watcher->watch,&count);
	return index >= 0 && index < count ? realtime_string_from_utf8(changes[index].path) : NULL;
}
DEFINE_PRIM(_STRING,__watch_change_path,_ABSTRACT(realtime_watcher) _I32);

/* From any thread: makes a wait in progress, or the next one, return. */
HL_PRIM void HL_NAME(__watch_wake)( realtime_watcher *watcher ) {
	if( watcher == NULL ) return;
	realtime_watcher_lock(watcher);
	realtime_watch *watch = watcher->watch;
	if( watch != NULL ) realtime_watch_wake(watch);
	realtime_watcher_unlock(watcher);
}
DEFINE_PRIM(_VOID,__watch_wake,_ABSTRACT(realtime_watcher));

HL_PRIM void HL_NAME(__watch_close)( realtime_watcher *watcher ) {
	realtime_watcher_close(watcher);
}
DEFINE_PRIM(_VOID,__watch_close,_ABSTRACT(realtime_watcher));
