/* The part of <mach-o/dyld.h> that hlc_stack.c reads (see loader.h). */
#include <stdint.h>

int _NSGetExecutablePath( char *buffer, uint32_t *size );
