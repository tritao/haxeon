#include "runtime.h"

/* std.fs on the operating system: files and directories by path, either as the process sees them or confined to a
   directory (a root) that nothing reached through it can leave. Plain C over the system's own calls, so it builds and is
   tested without HashLink; fs.c binds it for std.fs. This file holds what every system shares; fs_posix.c and
   fs_win32.c hold the operations, and the build compiles one of them.

   Both kinds of resolution share every operation. An operation opens what it acts on through `hx_fs_open`, or
   names it as a place (a directory and a name in it) through `hx_fs_place_of`; only those two differ:

   - for the process's own view (`root` NULL), a path is the system's: absolute, or against the working directory, with
     `..` and symbolic links followed;
   - for a root, a path is relative to it, and `..` is refused. Linux resolves it with openat2 and RESOLVE_BENEATH, macOS
     with O_RESOLVE_BENEATH, both in the kernel, so a symbolic link is followed only while it stays beneath the root.
     Windows opens by path and keeps the handle only when its final path is still beneath the root; it creates, deletes
     and renames by name relative to such a handle (NtCreateFile, SetFileInformationByHandle), so no path is walked
     again after the check. Other systems answer Unsupported for a root.

   Each operation answers true, or false after recording why (`hx_fs_kind`, `hx_fs_code`) on its thread. */

#include "fs_platform.h"

HX_FS_TLS int hx_fs_kind;
HX_FS_TLS int hx_fs_code;

bool hx_fs_succeed( void ) {
	hx_fs_kind = HX_FS_OK;
	hx_fs_code = 0;
	return true;
}

bool hx_fs_refuse( int kind ) {
	hx_fs_kind = kind;
	hx_fs_code = 0;
	return false;
}

/* Whether a root may reach `path`, normalized by std.fs.Path: "." or names joined by "/", none of them ".." (nor, on
   Windows, holding ":", which names a drive or a stream). */
bool hx_fs_confined( const hx_fs_char *path ) {
	if( path[0] == '/' ) return false;
	const hx_fs_char *start = path;
	for( const hx_fs_char *at = path;; at++ ) {
		if( *at == '/' || *at == 0 ) {
			if( at - start == 2 && start[0] == '.' && start[1] == '.' ) return false;
			if( *at == 0 ) return true;
			start = at + 1;
		}
		if( hx_fs_forbidden_under_root(*at) ) return false;
	}
}

bool hx_fs_is_self( const hx_fs_char *path ) {
	return path[0] == '.' && path[1] == 0;
}
