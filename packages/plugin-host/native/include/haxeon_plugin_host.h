#ifndef HAXEON_PLUGIN_HOST_H
#define HAXEON_PLUGIN_HOST_H

#if defined(__clang__)
#define HPH_BORROWED __attribute__((annotate("hxi:returns_borrowed_utf8")))
#define HPH_NULLABLE _Nullable
#define HPH_RETAINED __attribute__((annotate("hxi:retained")))
#else
#define HPH_BORROWED
#define HPH_NULLABLE
#define HPH_RETAINED
#endif

typedef const char *hxi_utf8;

/*
 * Message-passing host callback trampoline: (token, method, payload) -> response.
 * Returned text stays valid until the next invocation or callback closure.
 * Install/call/uninstall belong to the host thread. No platform initialization is required.
 */
typedef hxi_utf8 (*hph_dispatch)(hxi_utf8 token, hxi_utf8 method, hxi_utf8 payload);

void haxeon_plugin_host_install(HPH_RETAINED hph_dispatch HPH_NULLABLE dispatch);
hxi_utf8 haxeon_plugin_host_call(hxi_utf8 token, hxi_utf8 method, hxi_utf8 payload) HPH_BORROWED;

#endif
