/* The contract between std.fs's shared glue (fs_system.c) and its operating system halves (fs_posix.c, fs_win32.c),
   beside the operations fs_system.h declares, which each half defines. */
#ifndef HX_FS_PLATFORM_H
#define HX_FS_PLATFORM_H
#include "fs_system.h"

/* Records a failure that is the runtime's own, with no system code; answers false. */
HX_FS_API bool hx_fs_refuse( int kind );
/* Whether a root may reach `path`, normalized by std.fs.Path. */
HX_FS_API bool hx_fs_confined( const hx_fs_char *path );
/* Whether `path` names the root itself. */
HX_FS_API bool hx_fs_is_self( const hx_fs_char *path );
/* Each half: whether `c` in a path under a root could name something outside it. */
HX_FS_API bool hx_fs_forbidden_under_root( hx_fs_char c );

#endif
