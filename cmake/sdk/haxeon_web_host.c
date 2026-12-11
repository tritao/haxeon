/*
 * The SDK's part of a web app's native host (HaxeonWebHost.cmake): the memory contract the host keeps with the app's program,
 * which haxeon-host.js reads through these exports and compares with the program's haxeon.memory.contract section before it
 * instantiates the program, and the module's entry. The program owns the application loop, so main returns at once and the
 * runtime stays alive (NO_EXIT_RUNTIME) for the program's calls.
 */
#include <emscripten/emscripten.h>
#include <stdint.h>

/* NativeKit's bounded host heap: 0 when it sits below its limit, which the contract's host_limit repeats. */
uint32_t nk_wasm_host_allocator_status(void);

EMSCRIPTEN_KEEPALIVE uint32_t haxeon_memory_contract_status(void) {
    return nk_wasm_host_allocator_status();
}

EMSCRIPTEN_KEEPALIVE uint32_t haxeon_memory_contract_version(void) {
    return 1;
}

EMSCRIPTEN_KEEPALIVE uint32_t haxeon_memory_contract_page_size(void) {
    return 65536;
}

EMSCRIPTEN_KEEPALIVE uint32_t haxeon_memory_contract_host_base(void) {
    return 0;
}

EMSCRIPTEN_KEEPALIVE uint32_t haxeon_memory_contract_host_limit(void) {
    return HAXEON_WEB_HOST_LIMIT;
}

EMSCRIPTEN_KEEPALIVE uint32_t haxeon_memory_contract_guest_base(void) {
    return HAXEON_WEB_HOST_LIMIT;
}

EMSCRIPTEN_KEEPALIVE uint32_t haxeon_memory_contract_guest_limit(void) {
    return HAXEON_WEB_MEMORY_SIZE;
}

EMSCRIPTEN_KEEPALIVE uint32_t haxeon_memory_contract_memory_size(void) {
    return HAXEON_WEB_MEMORY_SIZE;
}

int main(void) {
    return 0;
}
