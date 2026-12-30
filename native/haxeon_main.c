/* The haxeon command: the HashLink VM running the Haxeon CLI (tools.Cli), with the command line after it.
 *
 * `hl module.hl` runs any module; `haxeon ...` runs the CLI's bytecode, haxeon-cli.hl beside this executable. The executable
 * is bin/haxeon in Haxeon's SDK (docs/design/SDK_LAYOUT.md), a checkout's out/sdk or an unpacked release, which it finds from
 * its own path: the SDK is bin/.., whose manifest haxeon-sdk.toml it must hold. It sets HAXEON_SDK to the SDK, which is
 * Haxeon's home; the CLI reads the rest from the manifest (project.Sdk).
 *
 * When Haxeon is built ahead of time (AOT_EXECUTABLE in the VM's directory, build.AotCompiler), the launcher runs the CLI in it
 * instead, `haxeon-aot cli ARGUMENTS`, which starts without the JIT. Whether that executable is current, built from these
 * sources, is its own question to answer (tools.CompilerExecutable): when it is not, it runs the CLI's bytecode on the VM. To
 * run the CLI's bytecode while the executable is current, remove or rename the executable. */
/* No hl.h: its macros (_GUID) break <windows.h>, and the VM's entry point is all this needs of HashLink. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define SDK_MANIFEST "haxeon-sdk.toml"
#define CLI_BYTECODE "haxeon-cli.hl"
#define CLI_AOT_EXECUTABLE "haxeon-cli-aot"
#define AOT_EXECUTABLE "haxeon-aot"

#ifdef _WIN32
#	include <windows.h>
#	include <io.h>
#	include <wchar.h>

int hl_vm_main( int argc, wchar_t *argv[] );

/* `directory` + "/" + `name`, or NULL. */
static wchar_t *join( const wchar_t *directory, const wchar_t *name ) {
	size_t length = wcslen(directory) + wcslen(name) + 2;
	wchar_t *path = (wchar_t*)malloc(sizeof(wchar_t) * length);
	if( path != NULL ) swprintf(path,length,L"%ls/%ls",directory,name);
	return path;
}

/* The SDK this executable is in (the parent of its directory, which holds the manifest), with '/' separators as the SDK's
 * other paths have; NULL when it is in none. `bin` gets the executable's directory. */
static wchar_t *sdk_root( wchar_t **bin ) {
	DWORD capacity = 32768, length;
	wchar_t *path = (wchar_t*)malloc(sizeof(wchar_t) * capacity), *slash, *marker;
	if( path == NULL ) return NULL;
	length = GetModuleFileNameW(NULL,path,capacity);
	if( length == 0 || length >= capacity ) { free(path); return NULL; }
	for( wchar_t *c = path; *c; c++ ) if( *c == L'\\' ) *c = L'/';
	if( (slash = wcsrchr(path,L'/')) == NULL ) { free(path); return NULL; }
	*slash = 0;
	if( (*bin = _wcsdup(path)) == NULL || (slash = wcsrchr(path,L'/')) == NULL ) { free(path); return NULL; }
	*slash = 0;
	marker = join(path,L"" SDK_MANIFEST);
	if( marker == NULL || _waccess(marker,0) != 0 ) { free(marker); free(path); return NULL; }
	free(marker);
	return path;
}

/* Runs `program` with `prefix` and then this command's arguments, as typed (the command line after the program's name, which
 * Windows passes unsplit), waits for it and gives its exit code in `status`; 0 when it cannot start. */
static int run_program( const wchar_t *program, const wchar_t *prefix, DWORD *status ) {
	const wchar_t *line = GetCommandLineW();
	wchar_t *command;
	size_t length;
	STARTUPINFOW startup;
	PROCESS_INFORMATION process;
	/* The program's name ends at its closing quote when quoted, else at the first blank (the C runtime's rule for it). */
	if( *line == L'"' ) {
		line++;
		while( *line && *line != L'"' ) line++;
		if( *line ) line++;
	} else
		while( *line && *line != L' ' && *line != L'\t' ) line++;
	length = wcslen(program) + wcslen(prefix) + wcslen(line) + 3;
	command = (wchar_t*)malloc(sizeof(wchar_t) * length);
	if( command == NULL ) return 0;
	swprintf(command,length,L"\"%ls\"%ls%ls",program,prefix,line);
	memset(&startup,0,sizeof(startup));
	startup.cb = sizeof(startup);
	if( !CreateProcessW(program,command,NULL,NULL,TRUE,0,NULL,NULL,&startup,&process) ) {
		free(command);
		return 0;
	}
	free(command);
	/* Ctrl+C reaches the CLI too, which decides what it means; this process only waits for it. */
	SetConsoleCtrlHandler(NULL,TRUE);
	WaitForSingleObject(process.hProcess,INFINITE);
	*status = 1;
	GetExitCodeProcess(process.hProcess,status);
	CloseHandle(process.hThread);
	CloseHandle(process.hProcess);
	return 1;
}

/* `directory` + "/" + `name` + ".exe", or NULL. */
static wchar_t *executable( const wchar_t *directory, const wchar_t *name ) {
	size_t length = wcslen(directory) + wcslen(name) + 6;
	wchar_t *path = (wchar_t*)malloc(sizeof(wchar_t) * length);
	if( path != NULL ) swprintf(path,length,L"%ls/%ls.exe",directory,name);
	return path;
}

/* Runs `CLI_AOT_EXECUTABLE ARGUMENTS` when the CLI-only ahead-of-time executable is beside the VM and no older than the CLI's
 * bytecode (CMakeLists.txt); 0 when HAXEON_CLI_AOT=0, absent, stale, or it cannot start. */
static int run_cli_ahead_of_time( const wchar_t *directory, const wchar_t *bytecode, DWORD *status ) {
	const wchar_t *enabled = _wgetenv(L"HAXEON_CLI_AOT");
	wchar_t *program;
	WIN32_FILE_ATTRIBUTE_DATA built, source;
	int ran = 0;
	if( directory == NULL || bytecode == NULL ) return 0;
	if( enabled != NULL && wcscmp(enabled,L"0") == 0 ) return 0;
	program = executable(directory,L"" CLI_AOT_EXECUTABLE);
	if( program != NULL && GetFileAttributesExW(program,GetFileExInfoStandard,&built)
		&& GetFileAttributesExW(bytecode,GetFileExInfoStandard,&source)
		&& CompareFileTime(&built.ftLastWriteTime,&source.ftLastWriteTime) >= 0 )
		ran = run_program(program,L"",status);
	free(program);
	return ran;
}

/* Runs `AOT_EXECUTABLE cli ARGUMENTS` when that executable is beside the VM; 0 when it is not, or cannot start. */
static int run_ahead_of_time( const wchar_t *directory, DWORD *status ) {
	wchar_t *program;
	int ran = 0;
	if( directory == NULL ) return 0;
	program = executable(directory,L"" AOT_EXECUTABLE);
	if( program != NULL && _waccess(program,0) == 0 ) ran = run_program(program,L" cli",status);
	free(program);
	return ran;
}

static int enable_windows_vt( DWORD which, FILE *stream ) {
	HANDLE handle = GetStdHandle(which);
	DWORD mode = 0;
	if( handle == NULL || handle == INVALID_HANDLE_VALUE ) return 0;
	if( !_isatty(_fileno(stream)) || !GetConsoleMode(handle,&mode) ) return 0;
	return SetConsoleMode(handle,mode | 0x0004 /* ENABLE_VIRTUAL_TERMINAL_PROCESSING */) != 0;
}

int wmain( int argc, wchar_t *argv[] ) {
	wchar_t *bin = NULL, *sdk = sdk_root(&bin), *cli;
	wchar_t **arguments = (wchar_t**)malloc(sizeof(wchar_t*) * (size_t)(argc + 3));
	SetConsoleOutputCP(CP_UTF8);
	if( sdk == NULL ) {
		fwprintf(stderr,L"This haxeon is not in a Haxeon SDK: no " L"" SDK_MANIFEST L" beside its directory\n");
		return 1;
	}
	_wputenv_s(L"HAXEON_SDK",sdk);
	cli = join(bin,L"" CLI_BYTECODE);
	if( cli == NULL || arguments == NULL ) return 1;
	{
		/* The CLI colours output only for a terminal, which the VM cannot ask about; a console also needs ANSI turned on. */
		int stdout_terminal = enable_windows_vt(STD_OUTPUT_HANDLE,stdout);
		int stderr_terminal = enable_windows_vt(STD_ERROR_HANDLE,stderr);
		_putenv_s("HAXEON_STDOUT_TERMINAL",stdout_terminal ? "1" : "0");
		_putenv_s("HAXEON_STDERR_TERMINAL",stderr_terminal ? "1" : "0");
	}
	{
		/* The exit code of a crash is above INT_MAX, so whether the program ran is a result of its own. */
		DWORD status;
		if( run_cli_ahead_of_time(bin,cli,&status) || run_ahead_of_time(bin,&status) ) return (int)status;
	}
	if( _waccess(cli,0) != 0 ) {
		fwprintf(stderr,L"Missing the Haxeon CLI bytecode %ls; build the native runtime (scripts\\build-native.ps1)\n",cli);
		return 1;
	}
	arguments[0] = argv[0];
	arguments[1] = L"--gc-full-only"; /* as build.HashLinkPath.compilerVm runs the compiler's programs */
	arguments[2] = cli;
	memcpy(arguments + 3,argv + 1,sizeof(wchar_t*) * (size_t)(argc - 1));
	arguments[argc + 2] = NULL;
	return hl_vm_main(argc + 2,arguments);
}
#else
#	include <sys/stat.h>
#	include <unistd.h>
#	ifdef __APPLE__
#		include <mach-o/dyld.h>
#		include <stdint.h>
#		define HAXEON_MODIFIED(status) ((status).st_mtimespec)
#	else
#		define HAXEON_MODIFIED(status) ((status).st_mtim)
#	endif

int hl_vm_main( int argc, char *argv[] );

/* `directory` + "/" + `name`, or NULL. */
static char *join( const char *directory, const char *name ) {
	size_t length = strlen(directory) + strlen(name) + 2;
	char *path = (char*)malloc(length);
	if( path != NULL ) snprintf(path,length,"%s/%s",directory,name);
	return path;
}

/* The SDK this executable is in (the parent of its directory, which holds the manifest), with symbolic links resolved; NULL
 * when it is in none. `bin` gets the executable's directory. */
static char *sdk_root( char **bin ) {
	char *path = NULL, *slash, *marker;
#	if defined(__APPLE__)
	uint32_t size = 0;
	char *raw;
	_NSGetExecutablePath(NULL,&size);
	if( (raw = (char*)malloc(size)) == NULL ) return NULL;
	if( _NSGetExecutablePath(raw,&size) == 0 ) path = realpath(raw,NULL);
	free(raw);
#	elif defined(__linux__)
	path = realpath("/proc/self/exe",NULL);
#	endif
	if( path == NULL || (slash = strrchr(path,'/')) == NULL ) { free(path); return NULL; }
	*slash = 0;
	if( (*bin = strdup(path)) == NULL || (slash = strrchr(path,'/')) == NULL ) { free(path); return NULL; }
	*slash = 0;
	marker = join(path,SDK_MANIFEST);
	if( marker == NULL || access(marker,R_OK) != 0 ) { free(marker); free(path); return NULL; }
	free(marker);
	return path;
}

/* Becomes `CLI_AOT_EXECUTABLE ARGUMENTS` when the CLI-only ahead-of-time executable is beside the VM and no older than the
 * CLI's bytecode (CMakeLists.txt); returns when HAXEON_CLI_AOT=0, absent, stale, or it cannot start. */
static void run_cli_ahead_of_time( const char *directory, const char *bytecode, char *argv[] ) {
	const char *enabled = getenv("HAXEON_CLI_AOT");
	char *program, *own_name;
	size_t length;
	struct stat built, source;
	if( directory == NULL || bytecode == NULL ) return;
	if( enabled != NULL && strcmp(enabled,"0") == 0 ) return;
	length = strlen(directory) + sizeof("/" CLI_AOT_EXECUTABLE);
	program = (char*)malloc(length);
	if( program != NULL ) {
		snprintf(program,length,"%s/" CLI_AOT_EXECUTABLE,directory);
		if( stat(program,&built) == 0 && stat(bytecode,&source) == 0
			&& (HAXEON_MODIFIED(built).tv_sec > HAXEON_MODIFIED(source).tv_sec
				|| (HAXEON_MODIFIED(built).tv_sec == HAXEON_MODIFIED(source).tv_sec
					&& HAXEON_MODIFIED(built).tv_nsec >= HAXEON_MODIFIED(source).tv_nsec))
			&& access(program,X_OK) == 0 ) {
			own_name = argv[0];
			argv[0] = program;
			execv(program,argv);
			argv[0] = own_name;
		}
	}
	free(program);
}

/* Becomes `AOT_EXECUTABLE cli ARGUMENTS` when that executable is beside the VM; returns only when it is not, or cannot start. */
static void run_ahead_of_time( const char *directory, int argc, char *argv[] ) {
	char *program, **arguments;
	size_t length;
	if( directory == NULL ) return;
	length = strlen(directory) + sizeof("/" AOT_EXECUTABLE);
	program = (char*)malloc(length);
	arguments = (char**)malloc(sizeof(char*) * (size_t)(argc + 2));
	if( program != NULL && arguments != NULL ) {
		snprintf(program,length,"%s/" AOT_EXECUTABLE,directory);
		arguments[0] = program;
		arguments[1] = "cli";
		memcpy(arguments + 2,argv + 1,sizeof(char*) * (size_t)(argc - 1));
		arguments[argc + 1] = NULL;
		if( access(program,X_OK) == 0 ) execv(program,arguments);
	}
	free(arguments);
	free(program);
}

int main( int argc, char *argv[] ) {
	char *bin = NULL, *sdk = sdk_root(&bin);
	const char *cli;
	char **arguments = (char**)malloc(sizeof(char*) * (size_t)(argc + 3));
	if( sdk == NULL ) {
		fprintf(stderr,"This haxeon is not in a Haxeon SDK: no " SDK_MANIFEST " beside its directory\n");
		return 1;
	}
	setenv("HAXEON_SDK",sdk,1);
	cli = join(bin,CLI_BYTECODE);
	if( cli == NULL || arguments == NULL ) return 1;
	/* The CLI colours output only for a terminal, which the VM cannot ask about. */
	setenv("HAXEON_STDOUT_TERMINAL",isatty(STDOUT_FILENO) ? "1" : "0",1);
	setenv("HAXEON_STDERR_TERMINAL",isatty(STDERR_FILENO) ? "1" : "0",1);
	run_cli_ahead_of_time(bin,cli,argv);
	run_ahead_of_time(bin,argc,argv);
	if( access(cli,R_OK) != 0 ) {
		fprintf(stderr,"Missing the Haxeon CLI bytecode %s; build the native runtime (scripts/build-native.sh)\n",cli);
		return 1;
	}
	arguments[0] = argv[0];
	arguments[1] = "--gc-full-only"; /* as build.HashLinkPath.compilerVm runs the compiler's programs */
	arguments[2] = (char*)cli;
	memcpy(arguments + 3,argv + 1,sizeof(char*) * (size_t)(argc - 1));
	arguments[argc + 2] = NULL;
	return hl_vm_main(argc + 2,arguments);
}
#endif
