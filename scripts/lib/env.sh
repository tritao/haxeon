# Shared setup for scripts that run this checkout's tools. Source it; it defines functions and four variables and runs nothing:
#
#   source "$root_dir/scripts/lib/env.sh"
#   haxeon_require_haxe                 # exit 1, saying how to fix it, unless the pinned stock Haxe is installed (only for comparisons with it)
#   haxeon_require_hashlink             # exit 1 unless the checkout-built HashLink ($haxeon_hl) is
#   haxeon_export_library_path [DIR...] # put out/, the HashLink directory and DIRs on the library path
#   haxeon_timeout SECONDS COMMAND...   # run COMMAND, stopped after SECONDS, like GNU timeout (macOS has none)
#   haxeon_shared_library NAME          # the file a CMake shared library NAME builds to here: libNAME.so, libNAME.dylib, NAME.dll
#   haxeon_native_test NAME            # the path of a GC or JIT test helper the native build made (tests/native)
#   haxeon_source_cli ARGUMENTS...      # run the CLI built from this checkout's sources (HAXEON_TEST_CLI_HL, else `haxeon dev
#                                       # tool-path cli.Cli`) on its VM, in the checkout, with the caller's environment:
#                                       # unlike scripts/haxeon, which names its own SDK, it keeps the caller's HAXEON_SDK
#
# haxeon_root is the repository root, haxeon_haxe the pinned Haxe and haxeon_hl the checkout's VM, wherever the sourcing script
# lives. haxeon_suite_out is where a test writes the files it reads back: HAXEON_SUITE_OUT, the directory of its own the suite runner
# gives each suite, else out/ (a run by hand). Tests that may run beside another suite write there, never to fixed paths under out/; tests/SuiteOutput.hx is the Haxe side.

haxeon_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
haxeon_haxe="$haxeon_root/.tools/haxe/haxe"
haxeon_hl="$haxeon_root/out/sdk/bin/hl"
haxeon_suite_out=${HAXEON_SUITE_OUT:-$haxeon_root/out}

haxeon_require_haxe() {
	if [[ ! -x $haxeon_haxe ]]; then
		echo "missing pinned Haxe: $haxeon_haxe; install it with: cmake -DHAXEON_BOOTSTRAP_STEP=haxe -P cmake/Bootstrap.cmake" >&2
		exit 1
	fi
}

haxeon_require_hashlink() {
	if [[ ! -x $haxeon_hl && ! -x $haxeon_hl.exe ]]; then
		echo "missing checkout-built HashLink: $haxeon_hl; run scripts/build-native.sh first" >&2
		exit 1
	fi
}

# Prepends to every variable a platform reads, so a script works unchanged on Linux (LD_LIBRARY_PATH), macOS
# (DYLD_LIBRARY_PATH) and Windows shells (PATH).
haxeon_export_library_path() {
	local directories directory
	directories="$haxeon_root/out:$("$haxeon_root/scripts/hashlink-path.sh")" || exit 1
	for directory in "$@"; do
		directories+=":$directory"
	done
	export LD_LIBRARY_PATH="$directories${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
	export DYLD_LIBRARY_PATH="$directories${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
	case "$(uname -s)" in
	MINGW* | MSYS* | CYGWIN*) export PATH="$directories:$PATH" ;;
	esac
}

# Runs COMMAND, stopped after SECONDS (a trailing s is allowed), with GNU timeout's statuses: COMMAND's own, 124 when the limit
# stopped it, 128+N when signal N ended it. macOS has no timeout(1), and Perl is on every host the tests run on. COMMAND runs in
# a process group of its own and the whole group is stopped, so a launcher's children (scripts/haxeon run starts hl) stop with
# it. COMMAND must be a program, not a shell function.
haxeon_timeout() {
	local limit=${1%s}
	shift
	perl -e '
		my $limit = shift;
		my $pid = fork() // die "haxeon_timeout: fork: $!\n";
		if ($pid == 0) {
			setpgrp(0, 0);
			exec { $ARGV[0] } @ARGV;
			print STDERR "haxeon_timeout: $ARGV[0]: $!\n";
			exit 127;
		}
		for my $signal (qw(HUP INT TERM)) {
			$SIG{$signal} = sub { kill $signal, -$pid; };
		}
		$SIG{ALRM} = sub {
			print STDERR "haxeon_timeout: $ARGV[0] still running after ${limit}s; stopping it\n";
			kill "TERM", -$pid;
			sleep 2;
			kill "KILL", -$pid;
			waitpid($pid, 0);
			exit 124;
		};
		alarm $limit;
		while (waitpid($pid, 0) != $pid) {}
		exit(($? & 127) ? 128 + ($? & 127) : $? >> 8);
	' "$limit" "$@"
}

# The file name a CMake shared library target builds to on this platform.
haxeon_shared_library() {
	case "$(uname -s)" in
	Darwin) printf 'lib%s.dylib' "$1" ;;
	MINGW* | MSYS* | CYGWIN*) printf '%s.dll' "$1" ;;
	*) printf 'lib%s.so' "$1" ;;
	esac
}

# The path of a GC or JIT test helper the native build made (tests/native/CMakeLists.txt): a program (gc_owner_pages) or a
# HashLink library (jitbox.hdll), in the checkout's CMake build directory (native-tests).
haxeon_native_test() {
	local directory path
	directory=$("$haxeon_root/scripts/hashlink-path.sh" --build-dir)/native-tests || exit 1
	path=$directory/$1
	if [[ $1 != *.hdll && -f $path.exe ]]; then
		path=$path.exe
	fi
	if [[ ! -f $path ]]; then
		echo "missing native test helper $path; build the native runtime first (scripts/build-native.sh)" >&2
		exit 1
	fi
	printf '%s\n' "$path"
}

haxeon_source_cli() {
	local cli=${HAXEON_TEST_CLI_HL:-}
	[[ -n $cli ]] || cli=$("$haxeon_root/scripts/haxeon" dev tool-path cli.Cli) || return 1
	(haxeon_export_library_path && cd "$haxeon_root" && "$haxeon_hl" "$cli" "$@")
}

# The arguments that let the compiler build the CLI or the language server from this checkout, run in its root: the packages they
# import, as build.CompilerSources.packageArguments lists them.
haxeon_package_arguments=()
for haxeon_package in document expression schema; do
	haxeon_package_arguments+=("--package-root=std.$haxeon_package=packages/$haxeon_package/src"
		"--escaping-closures=packages/$haxeon_package/src")
done
unset haxeon_package
