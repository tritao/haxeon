/* What std::terminate prints in a program that has libstdc++ linked into it (cmake/static-link): the exception's type, by its mangled
 * name. libstdc++'s own handler, which this replaces in the link, prints it demangled and brings the demangler for it, 60 KB that
 * no other part of such a program uses. Libraries compiled without exceptions do not change that: libstdc++'s own objects throw. */
#include <cstdio>
#include <cstdlib>
#include <cxxabi.h>
#include <typeinfo>

#ifdef __GLIBCXX__
namespace __gnu_cxx {
void __verbose_terminate_handler() {
	std::type_info *type = abi::__cxa_current_exception_type();
	if( type != nullptr )
		std::fprintf(stderr, "terminate called after throwing an instance of '%s'\n", type->name());
	else
		std::fputs("terminate called without an active exception\n", stderr);
	std::abort();
}
}
#endif
