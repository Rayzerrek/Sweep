#include <lua.h>
#include <lauxlib.h>
#include <stdlib.h>

static void *limited_alloc(void *userdata, void *ptr, size_t old_size, size_t new_size) {
    const size_t limit = 2 * 1024 * 1024;
    size_t *used = userdata;
    // For new allocations Lua uses old_size to pass a type tag, not a size.
    const size_t base = *used - (ptr ? old_size : 0);
    if (new_size == 0) {
        free(ptr);
        *used = base;
        return NULL;
    }
    if (new_size > limit - base) return NULL;
    void *result = realloc(ptr, new_size);
    if (result) *used = base + new_size;
    return result;
}

lua_State *sweep_lua_new(size_t *used) {
    *used = 0;
    return lua_newstate(limited_alloc, used);
}

static char instruction_limit;

static void stop_execution(lua_State *state, lua_Debug *debug) {
    (void)debug;
    lua_pushlightuserdata(state, &instruction_limit);
    lua_error(state);
}

// Use a C hook so Lua's error unwind never crosses a Zig callback.
int sweep_lua_eval(lua_State *state, const char *source, size_t size) {
    int status = luaL_loadbufferx(state, source, size, "@config.lua", "t");
    if (status != LUA_OK) return status;
    // Do not open any standard libraries (including the base library).
    lua_sethook(state, stop_execution, LUA_MASKCOUNT, 100000);
    status = lua_pcall(state, 0, 1, 0);
    if (status == LUA_ERRRUN && lua_touserdata(state, -1) == &instruction_limit) return -1;
    return status;
}
