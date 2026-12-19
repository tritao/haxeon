/* Directory change notifications, as a plain C component with no dependency on the Haxeon runtime or HashLink: std.fs.Watcher
 * uses it through the runtime's __watch_* natives, and the watch loop of `haxeon run --watch` through its __dir_watch_*
 * ones (native/runtime/dir_watch.c).
 *
 * A wait consumes what happened since the last one: each path added, removed or modified, in order (a rename is the old
 * path removed and the new one added). When changes may have been lost (a kernel queue or buffer overflowed, a new
 * directory could not be watched), the wait says so, and the caller compares its own view of the tree again.
 *
 * Backends: Windows (ReadDirectoryChangesW), Linux (inotify) and macOS (FSEvents). Elsewhere create returns NULL.
 *
 * Paths are UTF-8 with '/' separators, reported under the path a directory was added with. A watch is used from one
 * thread at a time, except hx_watch_wake, which any thread may call. */
#ifndef HX_WATCH_H
#define HX_WATCH_H

#ifdef __cplusplus
extern "C" {
#endif

typedef struct hx_watch hx_watch;

/** What a wait observed. */
typedef enum hx_watch_result {
	/** Nothing changed before the timeout, or the wait was woken. */
	HX_WATCH_NONE = 0,
	/** Something under a watched directory changed: hx_watch_changes lists what. */
	HX_WATCH_CHANGED = 1,
	/** Changes may have been lost: compare everything again. hx_watch_changes lists those that were not. */
	HX_WATCH_RESCAN = 2
} hx_watch_result;

/** Why a directory could not be watched. */
typedef enum hx_watch_status {
	HX_WATCH_OK = 0,
	/** Nothing is at the path, or a directory on the way to it is missing. */
	HX_WATCH_NOT_FOUND = 1,
	/** Something other than a directory is at the path. */
	HX_WATCH_NOT_A_DIRECTORY = 2,
	/** The directory cannot be read. */
	HX_WATCH_PERMISSION_DENIED = 3,
	/** The system's limit on watched directories is reached. */
	HX_WATCH_LIMIT = 4,
	/** Any other failure. */
	HX_WATCH_FAILED = 5
} hx_watch_status;

/** What happened to a path. */
typedef enum hx_watch_change_kind {
	HX_WATCH_ADDED = 1,
	HX_WATCH_REMOVED = 2,
	HX_WATCH_MODIFIED = 3
} hx_watch_change_kind;

typedef struct hx_watch_change {
	hx_watch_change_kind kind;
	const char *path;
} hx_watch_change;

/** A watch with nothing added yet, or NULL where the platform has no backend or it could not start. */
hx_watch *hx_watch_create(void);

/**
 * Watches the directory at `path` and, when `recursive`, every directory under it, including those created there later
 * (symbolic links are not followed; a subdirectory that cannot be read is skipped). Watching a directory again is no
 * failure.
 */
hx_watch_status hx_watch_add(hx_watch *watch, const char *path, int recursive);

/** Stops watching the directory at `path`, added before, and what it watched under it. Returns 0, or -1 when it was not. */
int hx_watch_remove(hx_watch *watch, const char *path);

/**
 * Leaves the directory at `path`, and everything under it, out of the recursive registrations: directories there stop
 * being watched, and changes there are not reported. Returns 0, or -1 on failure.
 */
int hx_watch_exclude(hx_watch *watch, const char *path);

/** How many directories the watch follows: each one under a recursive root with inotify, each root elsewhere. */
int hx_watch_count(const hx_watch *watch);

/** Waits up to `timeout_ms` (negative: without limit) for a change, and consumes every change since the last wait. */
hx_watch_result hx_watch_wait(hx_watch *watch, int timeout_ms);

/** The changes the last wait consumed, in order: `*count` of them, valid until the next wait or destroy. */
const hx_watch_change *hx_watch_changes(const hx_watch *watch, int *count);

/** From any thread: makes a wait in progress, or the next one, return now. */
void hx_watch_wake(hx_watch *watch);

/** Stops watching and frees the watch. */
void hx_watch_destroy(hx_watch *watch);

/** The backend's name ("inotify", "ReadDirectoryChangesW", "FSEvents"), or NULL where there is none. */
const char *hx_watch_backend(void);

#ifdef __cplusplus
}
#endif

#endif
