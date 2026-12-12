#include "runtime.h"

/* The walk records of loops over the standard library's maps (std.collections.MapWalkRecord, ADR 0029): the VM's
   (std/maps.c in libhl). */
typedef struct hl_map_walk hl_map_walk;
extern hl_map_walk *hl_map_walk_alloc( void );
extern hl_map_walk *hl_map_walk_moved( hl_map_walk *walk, int ndrops );
extern void hl_map_walk_drop( hl_map_walk *walk, int index, int position );
extern hl_map_walk *hl_map_walk_cleared( hl_map_walk *walk );
extern int hl_map_walk_translate( hl_map_walk *walk, int position );
extern hl_map_walk *hl_map_walk_successor( hl_map_walk *walk );

HL_PRIM hl_map_walk *HL_NAME(__walk_new)( void ) { return hl_map_walk_alloc(); }
DEFINE_PRIM(_ABSTRACT(map_walk),__walk_new,_NO_ARG);
HL_PRIM hl_map_walk *HL_NAME(__walk_moved)( hl_map_walk *walk, int dropped ) { return hl_map_walk_moved(walk, dropped); }
DEFINE_PRIM(_ABSTRACT(map_walk),__walk_moved,_ABSTRACT(map_walk) _I32);
HL_PRIM void HL_NAME(__walk_drop)( hl_map_walk *walk, int index, int position ) { hl_map_walk_drop(walk, index, position); }
DEFINE_PRIM(_VOID,__walk_drop,_ABSTRACT(map_walk) _I32 _I32);
HL_PRIM hl_map_walk *HL_NAME(__walk_cleared)( hl_map_walk *walk ) { return hl_map_walk_cleared(walk); }
DEFINE_PRIM(_ABSTRACT(map_walk),__walk_cleared,_ABSTRACT(map_walk));
HL_PRIM int HL_NAME(__walk_translate)( hl_map_walk *walk, int position ) { return hl_map_walk_translate(walk, position); }
DEFINE_PRIM(_I32,__walk_translate,_ABSTRACT(map_walk) _I32);
HL_PRIM hl_map_walk *HL_NAME(__walk_successor)( hl_map_walk *walk ) { return hl_map_walk_successor(walk); }
DEFINE_PRIM(_ABSTRACT(map_walk),__walk_successor,_ABSTRACT(map_walk));
