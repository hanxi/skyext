/* Internal configuration publication gate shared by all Lua services.
 * Callbacks must not yield or perform I/O. pcall releases the gate on errors.
 */
#define LUA_LIB
#include <lua.h>
#include <lauxlib.h>
#include <stdatomic.h>

static atomic_flag gate = ATOMIC_FLAG_INIT;

static int
run(lua_State *L) {
    luaL_checktype(L, 1, LUA_TFUNCTION);
    lua_settop(L, 1);
    while (atomic_flag_test_and_set_explicit(&gate, memory_order_acquire)) { }
    int status = lua_pcall(L, 0, LUA_MULTRET, 0);
    atomic_flag_clear_explicit(&gate, memory_order_release);
    if (status != LUA_OK) return lua_error(L);
    return lua_gettop(L);
}

LUAMOD_API int
luaopen_config_gate(lua_State *L) {
    luaL_Reg methods[] = {
        { "run", run },
        { NULL, NULL },
    };
    luaL_newlib(L, methods);
    return 1;
}
