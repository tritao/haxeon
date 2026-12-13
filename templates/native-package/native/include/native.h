#ifndef HAXEON_NATIVE_H
#define HAXEON_NATIVE_H

#if defined(_WIN32)
#define NATIVE_API __declspec(dllexport)
#else
#define NATIVE_API __attribute__((visibility("default")))
#endif

NATIVE_API int {{c_name}}_add(int a, int b);

#endif
