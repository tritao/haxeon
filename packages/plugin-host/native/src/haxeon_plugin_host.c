#include "haxeon_plugin_host.h"
#include <stddef.h>

static hph_dispatch host_dispatch;

void haxeon_plugin_host_install(hph_dispatch dispatch) {
  host_dispatch = dispatch;
}

hxi_utf8 haxeon_plugin_host_call(hxi_utf8 token, hxi_utf8 method, hxi_utf8 payload) {
  if (!host_dispatch) return "";
  hxi_utf8 result = host_dispatch(token, method, payload);
  return result ? result : "";
}
