#include "napi/native_api.h"
#include <string>

extern "C" {
void meow_init(const char *home, const char *version, int worker_threads);
void meow_start_ipc(const char *path);
int meow_start_tun(int fd);
void meow_stop_tun();
void meow_set_fd_map(int id);
char *meow_get_vpn_options();
void meow_start_listener();
void meow_stop_listener();
void meow_update_dns(const char *list);
char *meow_close_connections();
void meow_force_gc();
char *meow_get_proxies();
char *meow_get_traffic();
char *meow_get_total_traffic();
char *meow_version();
void meow_string_free(char *ptr);
}

static std::string ReadString(napi_env env, napi_value value)
{
    size_t len = 0;
    napi_get_value_string_utf8(env, value, nullptr, 0, &len);
    std::string out(len, '\0');
    napi_get_value_string_utf8(env, value, out.data(), len + 1, &len);
    return out;
}

static napi_value MakeString(napi_env env, char *owned)
{
    napi_value result;
    napi_create_string_utf8(env, owned == nullptr ? "" : owned, NAPI_AUTO_LENGTH, &result);
    meow_string_free(owned);
    return result;
}

static napi_value Undefined(napi_env env)
{
    napi_value result;
    napi_get_undefined(env, &result);
    return result;
}

static napi_value Resolved(napi_env env, napi_value value)
{
    napi_deferred deferred;
    napi_value promise;
    napi_create_promise(env, &deferred, &promise);
    napi_resolve_deferred(env, deferred, value);
    return promise;
}

static napi_value InitClash(napi_env env, napi_callback_info info)
{
    size_t argc = 3;
    napi_value args[3] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    auto home = ReadString(env, args[0]);
    auto version = argc > 1 ? ReadString(env, args[1]) : std::string("1.0.0");
    int worker_threads = 4;
    if (argc > 2) {
        napi_get_value_int32(env, args[2], &worker_threads);
    }
    meow_init(home.c_str(), version.c_str(), worker_threads);
    return Undefined(env);
}

static napi_value StartIpc(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    auto path = ReadString(env, args[0]);
    meow_start_ipc(path.c_str());
    return Undefined(env);
}

static napi_value StartTun(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int fd = -1;
    napi_get_value_int32(env, args[0], &fd);
    napi_value result;
    napi_create_int32(env, meow_start_tun(fd), &result);
    return result;
}

static napi_value StopTun(napi_env env, napi_callback_info info)
{
    meow_stop_tun();
    return Undefined(env);
}

static napi_value SetFdMap(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int id = 0;
    napi_get_value_int32(env, args[0], &id);
    meow_set_fd_map(id);
    return Undefined(env);
}

static napi_value GetVpnOptions(napi_env env, napi_callback_info info)
{
    return MakeString(env, meow_get_vpn_options());
}

static napi_value StartListener(napi_env env, napi_callback_info info)
{
    meow_start_listener();
    return Undefined(env);
}

static napi_value StopListener(napi_env env, napi_callback_info info)
{
    meow_stop_listener();
    return Undefined(env);
}

static napi_value UpdateDns(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    auto list = ReadString(env, args[0]);
    meow_update_dns(list.c_str());
    return Undefined(env);
}

static napi_value CloseConnections(napi_env env, napi_callback_info info)
{
    return MakeString(env, meow_close_connections());
}

static napi_value ForceGc(napi_env env, napi_callback_info info)
{
    meow_force_gc();
    return Undefined(env);
}

static napi_value GetProxies(napi_env env, napi_callback_info info)
{
    return MakeString(env, meow_get_proxies());
}

static napi_value GetTraffic(napi_env env, napi_callback_info info)
{
    return MakeString(env, meow_get_traffic());
}

static napi_value GetTotalTraffic(napi_env env, napi_callback_info info)
{
    return MakeString(env, meow_get_total_traffic());
}

static napi_value EmptyString(napi_env env, napi_callback_info info)
{
    napi_value result;
    napi_create_string_utf8(env, "", NAPI_AUTO_LENGTH, &result);
    return result;
}

static napi_value EmptyPromise(napi_env env, napi_callback_info info)
{
    napi_value result;
    napi_create_string_utf8(env, "", NAPI_AUTO_LENGTH, &result);
    return Resolved(env, result);
}

static napi_value EmptyArray(napi_env env, napi_callback_info info)
{
    napi_value result;
    napi_create_string_utf8(env, "[]", NAPI_AUTO_LENGTH, &result);
    return result;
}

static napi_value EmptyArrayPromise(napi_env env, napi_callback_info info)
{
    napi_value result;
    napi_create_string_utf8(env, "[]", NAPI_AUTO_LENGTH, &result);
    return Resolved(env, result);
}

static napi_value ResetTraffic(napi_env env, napi_callback_info info)
{
    return Undefined(env);
}

static napi_value Init(napi_env env, napi_value exports)
{
    napi_property_descriptor desc[] = {
        {"initClash", nullptr, InitClash, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startIpc", nullptr, StartIpc, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startTun", nullptr, StartTun, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopTun", nullptr, StopTun, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setFdMap", nullptr, SetFdMap, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getVpnOptions", nullptr, GetVpnOptions, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startListener", nullptr, StartListener, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopListener", nullptr, StopListener, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"updateDns", nullptr, UpdateDns, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"closeConnections", nullptr, CloseConnections, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"closeConnection", nullptr, EmptyString, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"forceGc", nullptr, ForceGc, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getProxies", nullptr, GetProxies, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getTraffic", nullptr, GetTraffic, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getTotalTraffic", nullptr, GetTotalTraffic, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"resetTraffic", nullptr, ResetTraffic, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"validateConfig", nullptr, EmptyPromise, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"updateConfig", nullptr, EmptyPromise, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getCountryCode", nullptr, EmptyPromise, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"changeProxy", nullptr, EmptyPromise, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"asyncTestDelay", nullptr, EmptyPromise, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getExternalProviders", nullptr, EmptyArray, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getExternalProvider", nullptr, EmptyString, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"updateExternalProvider", nullptr, EmptyPromise, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"sideLoadExternalProvider", nullptr, EmptyPromise, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"updateGeoData", nullptr, EmptyPromise, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getConnections", nullptr, EmptyArrayPromise, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getRequestList", nullptr, EmptyArray, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"clearRequestList", nullptr, EmptyString, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"registerMessage", nullptr, EmptyString, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startLog", nullptr, EmptyString, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopLog", nullptr, EmptyString, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

static napi_module meowModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "meow",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterMeowModule(void)
{
    napi_module_register(&meowModule);
}
