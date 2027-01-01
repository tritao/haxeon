/* The parts of <mach-o/loader.h> that hlc_stack.c reads, for the Mach-O reader's test on Linux (../../test-macho-stack.sh). */
#include <stdint.h>

#define MH_MAGIC_64 0xfeedfacfu
#define LC_SEGMENT_64 0x19u
#define LC_UUID 0x1bu

struct mach_header_64 {
	uint32_t magic;
	int32_t cputype, cpusubtype;
	uint32_t filetype, ncmds, sizeofcmds, flags, reserved;
};

struct load_command {
	uint32_t cmd, cmdsize;
};

struct segment_command_64 {
	uint32_t cmd, cmdsize;
	char segname[16];
	uint64_t vmaddr, vmsize, fileoff, filesize;
	int32_t maxprot, initprot;
	uint32_t nsects, flags;
};

struct section_64 {
	char sectname[16], segname[16];
	uint64_t addr, size;
	uint32_t offset, align, reloff, nreloc, flags, reserved1, reserved2, reserved3;
};

struct uuid_command {
	uint32_t cmd, cmdsize;
	uint8_t uuid[16];
};
