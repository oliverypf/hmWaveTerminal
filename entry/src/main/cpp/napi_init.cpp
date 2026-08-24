/*
 * Copyright (c) 2024 hmWaveTerminal. All rights reserved.
 *
 * Native PTY session manager exposed to ArkTS via NAPI.
 * Module name: "entry" (libentry.so)
 */

#include <atomic>
#include <cerrno>
#include <csignal>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>

#include <fcntl.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <unistd.h>

#include "napi/native_api.h"
#include <hilog/log.h>

#undef LOG_DOMAIN
#define LOG_DOMAIN 0xF011
#undef LOG_TAG
#define LOG_TAG "PtyNative"

namespace {

constexpr size_t PTY_READ_BUF_SIZE = 4096;

struct PtySession {
    int masterFd = -1;
    pid_t pid = -1;
    std::string id;
    std::atomic<bool> tornDown{false}; // guards single-owner teardown
    std::thread reader;
    napi_threadsafe_function onDataFn = nullptr;
    napi_threadsafe_function onExitFn = nullptr;
};

// Owns a strong napi reference; freed by the threadsafe-function finalizer,
// which always runs on the JS thread. This keeps the JS callback alive even
// if the ArkTS side drops its own reference.
struct CallbackRefCtx {
    napi_env env = nullptr;
    napi_ref ref = nullptr;
};

std::mutex g_mutex;
std::unordered_map<std::string, std::shared_ptr<PtySession>> g_sessions;

// 最近一次 CreatePty 失败的步骤与 errno（供 ArkTS 通过 lastError() 读取）。
// 由 g_mutex 保护；errno 仅在失败返回前同线程读取。
std::string g_lastCreateError;

void RecordCreateFailure(const char* step)
{
    int err = errno;
    std::string msg = std::string(step) + ":errno=" + std::to_string(err);
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        g_lastCreateError = msg;
    }
    OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG,
                 "CreatePty failed at %{public}s", msg.c_str());
}

// Returns length of the longest UTF-8-complete prefix of s. Bytes belonging to
// a truncated multi-byte sequence at the tail are withheld (kept in the
// pending buffer) until more data arrives.
size_t Utf8CompletePrefixLength(const std::string& s)
{
    size_t i = 0;
    while (i < s.size()) {
        unsigned char c = static_cast<unsigned char>(s[i]);
        size_t seqLen = 1;
        if ((c & 0x80u) == 0x00u) {
            seqLen = 1;
        } else if ((c & 0xE0u) == 0xC0u) {
            seqLen = 2;
        } else if ((c & 0xF0u) == 0xE0u) {
            seqLen = 3;
        } else if ((c & 0xF8u) == 0xF0u) {
            seqLen = 4;
        } else {
            ++i; // invalid leading byte, resynchronize by skipping
            continue;
        }
        if (i + seqLen > s.size()) {
            break; // truncated tail sequence
        }
        i += seqLen;
    }
    return i;
}

void CallJsOnData(napi_env env, napi_value jsCallback, void* /*context*/, void* data)
{
    std::string* chunk = static_cast<std::string*>(data);
    if (env != nullptr && jsCallback != nullptr && chunk != nullptr) {
        napi_value undefined = nullptr;
        napi_value arg = nullptr;
        napi_create_string_utf8(env, chunk->c_str(), chunk->size(), &arg);
        napi_get_undefined(env, &undefined);
        napi_call_function(env, undefined, jsCallback, 1, &arg, nullptr);
    }
    delete chunk;
}

void CallJsOnExit(napi_env env, napi_value jsCallback, void* /*context*/, void* data)
{
    int32_t* code = static_cast<int32_t*>(data);
    if (env != nullptr && jsCallback != nullptr && code != nullptr) {
        napi_value undefined = nullptr;
        napi_value arg = nullptr;
        napi_create_int32(env, *code, &arg);
        napi_get_undefined(env, &undefined);
        napi_call_function(env, undefined, jsCallback, 1, &arg, nullptr);
    }
    delete code;
}

// Runs on the JS event loop when a threadsafe function is released and its
// last reference goes away. Frees the strong napi reference keeping the JS
// callback alive.
void FinalizeOnData(napi_env env, void* data, void* /*hint*/)
{
    CallbackRefCtx* ctx = static_cast<CallbackRefCtx*>(data);
    if (ctx != nullptr) {
        if (ctx->env != nullptr && ctx->ref != nullptr) {
            napi_delete_reference(ctx->env, ctx->ref);
        }
        delete ctx;
    }
}

void FinalizeOnExit(napi_env env, void* data, void* /*hint*/)
{
    CallbackRefCtx* ctx = static_cast<CallbackRefCtx*>(data);
    if (ctx != nullptr) {
        if (ctx->env != nullptr && ctx->ref != nullptr) {
            napi_delete_reference(ctx->env, ctx->ref);
        }
        delete ctx;
    }
}

int NormalizeExitCode(int status)
{
    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    if (WIFSIGNALED(status)) {
        return 128 + WTERMSIG(status);
    }
    return -1;
}

// Full teardown executed exactly once (either by the reader thread on natural
// exit, or by ptyKill on the JS thread). Always called with no lock held.
void Teardown(const std::shared_ptr<PtySession>& s)
{
    int status = 0;
    int code = -1;
    if (s->pid > 0 && ::waitpid(s->pid, &status, 0) == s->pid) {
        code = NormalizeExitCode(status);
    }

    if (s->masterFd >= 0) {
        ::close(s->masterFd);
        s->masterFd = -1;
    }

    {
        std::lock_guard<std::mutex> lock(g_mutex);
        g_sessions.erase(s->id);
    }

    if (s->onExitFn != nullptr) {
        int32_t* codePtr = new int32_t(code);
        napi_call_threadsafe_function(s->onExitFn, codePtr, napi_tsfn_blocking);
    }

    // Detach our own reader thread before the session object can die.
    if (s->reader.joinable() && s->reader.get_id() == std::this_thread::get_id()) {
        s->reader.detach();
    }

    if (s->onDataFn != nullptr) {
        napi_release_threadsafe_function(s->onDataFn, napi_tsfn_release);
    }
    if (s->onExitFn != nullptr) {
        napi_release_threadsafe_function(s->onExitFn, napi_tsfn_release);
    }
}

void ReaderLoop(std::shared_ptr<PtySession> s)
{
    std::string pending;
    char buf[PTY_READ_BUF_SIZE];

    for (;;) {
        ssize_t n = ::read(s->masterFd, buf, sizeof(buf));
        if (n > 0) {
            pending.append(buf, static_cast<size_t>(n));
            size_t sendLen = Utf8CompletePrefixLength(pending);
            if (sendLen > 0) {
                std::string* chunk = new std::string(pending, 0, sendLen);
                pending.erase(0, sendLen);
                napi_call_threadsafe_function(s->onDataFn, chunk, napi_tsfn_blocking);
            }
        } else if (n == 0) {
            break; // EOF
        } else {
            if (errno == EINTR) {
                continue;
            }
            break; // EIO etc: child side closed
        }
    }

    if (!s->tornDown.exchange(true, std::memory_order_acq_rel)) {
        Teardown(s); // natural exit: we own teardown
    }
}

bool ParseArgs(napi_env env, napi_callback_info info, size_t expectArgc, napi_value* argv)
{
    size_t argc = expectArgc;
    napi_value thisArg = nullptr;
    void* data = nullptr;
    if (napi_get_cb_info(env, info, &argc, argv, &thisArg, &data) != napi_ok) {
        return false;
    }
    return argc >= expectArgc;
}

bool GetStringArg(napi_env env, napi_value value, std::string& out)
{
    size_t len = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &len) != napi_ok) {
        return false;
    }
    out.assign(len, '\0');
    size_t copied = 0;
    if (napi_get_value_string_utf8(env, value, &out[0], len + 1, &copied) != napi_ok) {
        return false;
    }
    out.resize(copied);
    return true;
}

napi_value BooleanResult(napi_env env, bool value)
{
    napi_value result = nullptr;
    napi_get_boolean(env, value, &result);
    return result;
}

napi_value CreatePty(napi_env env, napi_callback_info info)
{
    napi_value argv[3] = {nullptr, nullptr, nullptr};
    if (!ParseArgs(env, info, 3, argv)) {
        RecordCreateFailure("parseArgs");
        return BooleanResult(env, false);
    }

    std::string id;
    napi_valuetype cbType = napi_undefined;
    napi_valuetype exitType = napi_undefined;
    napi_typeof(env, argv[1], &cbType);
    napi_typeof(env, argv[2], &exitType);
    if (!GetStringArg(env, argv[0], id) || cbType != napi_function || exitType != napi_function ||
        id.empty()) {
        RecordCreateFailure("badArgs");
        return BooleanResult(env, false);
    }

    {
        std::lock_guard<std::mutex> lock(g_mutex);
        if (g_sessions.find(id) != g_sessions.end()) {
            RecordCreateFailure("duplicateId");
            return BooleanResult(env, false);
        }
    }

    int master = ::posix_openpt(O_RDWR | O_NOCTTY);
    if (master < 0) {
        RecordCreateFailure("posix_openpt");
        return BooleanResult(env, false);
    }
    char slaveName[256] = {0};
    if (::grantpt(master) != 0 || ::unlockpt(master) != 0 ||
        ::ptsname_r(master, slaveName, sizeof(slaveName)) != 0) {
        RecordCreateFailure("grantpt/unlockpt/ptsname");
        ::close(master);
        return BooleanResult(env, false);
    }

    pid_t pid = ::fork();
    if (pid < 0) {
        RecordCreateFailure("fork");
        ::close(master);
        return BooleanResult(env, false);
    }

    if (pid == 0) {
        // Child: new session -> opening the slave makes it our controlling tty.
        ::setsid();
        int slave = ::open(slaveName, O_RDWR | O_NOCTTY);
        if (slave < 0) {
            _exit(127);
        }
        ::ioctl(slave, TIOCSCTTY, nullptr);
        ::dup2(slave, STDIN_FILENO);
        ::dup2(slave, STDOUT_FILENO);
        ::dup2(slave, STDERR_FILENO);
        if (slave > STDERR_FILENO) {
            ::close(slave);
        }
        ::close(master);
        ::setenv("TERM", "xterm-256color", 1);
        ::execlp("/bin/sh", "sh", static_cast<char*>(nullptr));
        ::execlp("/system/bin/sh", "sh", static_cast<char*>(nullptr));
        ::execlp("sh", "sh", static_cast<char*>(nullptr));
        _exit(127);
    }

    auto session = std::make_shared<PtySession>();
    session->masterFd = master;
    session->pid = pid;
    session->id = id;

    // Strong references keep the callbacks alive; each tsfn finalizer frees
    // its own context (and thereby the reference) on the JS thread.
    CallbackRefCtx* dataCtx = new CallbackRefCtx{env, nullptr};
    CallbackRefCtx* exitCtx = new CallbackRefCtx{env, nullptr};
    napi_value resourceName = nullptr;
    napi_create_string_utf8(env, "ptyOnData", NAPI_AUTO_LENGTH, &resourceName);
    if (napi_create_reference(env, argv[1], 1, &dataCtx->ref) != napi_ok ||
        napi_create_threadsafe_function(env, argv[1], nullptr, resourceName, 0, 1,
                                        dataCtx, FinalizeOnData, nullptr, CallJsOnData,
                                        &session->onDataFn) != napi_ok) {
        session->onDataFn = nullptr;
    }
    napi_create_string_utf8(env, "ptyOnExit", NAPI_AUTO_LENGTH, &resourceName);
    if (napi_create_reference(env, argv[2], 1, &exitCtx->ref) != napi_ok ||
        napi_create_threadsafe_function(env, argv[2], nullptr, resourceName, 0, 1,
                                        exitCtx, FinalizeOnExit, nullptr, CallJsOnExit,
                                        &session->onExitFn) != napi_ok) {
        session->onExitFn = nullptr;
    }

    {
        std::lock_guard<std::mutex> lock(g_mutex);
        g_sessions[id] = session;
    }
    session->reader = std::thread(ReaderLoop, session);

    return BooleanResult(env, true);
}

napi_value PtyWrite(napi_env env, napi_callback_info info)
{
    napi_value argv[2] = {nullptr, nullptr};
    if (!ParseArgs(env, info, 2, argv)) {
        return nullptr;
    }
    std::string id;
    std::string data;
    if (!GetStringArg(env, argv[0], id) || !GetStringArg(env, argv[1], data)) {
        return nullptr;
    }

    std::lock_guard<std::mutex> lock(g_mutex);
    auto it = g_sessions.find(id);
    if (it == g_sessions.end() || it->second->tornDown.load(std::memory_order_acquire) ||
        it->second->masterFd < 0 || data.empty()) {
        return nullptr;
    }
    size_t offset = 0;
    while (offset < data.size()) {
        ssize_t n = ::write(it->second->masterFd, data.data() + offset, data.size() - offset);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        offset += static_cast<size_t>(n);
    }
    return nullptr;
}

napi_value PtyResize(napi_env env, napi_callback_info info)
{
    napi_value argv[3] = {nullptr, nullptr, nullptr};
    if (!ParseArgs(env, info, 3, argv)) {
        return nullptr;
    }
    std::string id;
    if (!GetStringArg(env, argv[0], id)) {
        return nullptr;
    }
    int32_t rows = 0;
    int32_t cols = 0;
    napi_get_value_int32(env, argv[1], &rows);
    napi_get_value_int32(env, argv[2], &cols);

    std::lock_guard<std::mutex> lock(g_mutex);
    auto it = g_sessions.find(id);
    if (it != g_sessions.end() && !it->second->tornDown.load(std::memory_order_acquire) &&
        it->second->masterFd >= 0 && rows > 0 && cols > 0) {
        winsize ws{};
        ws.ws_row = static_cast<unsigned short>(rows);
        ws.ws_col = static_cast<unsigned short>(cols);
        ws.ws_xpixel = 0;
        ws.ws_ypixel = 0;
        ::ioctl(it->second->masterFd, TIOCSWINSZ, &ws);
    }
    return nullptr;
}

napi_value PtyKill(napi_env env, napi_callback_info info)
{
    napi_value argv[1] = {nullptr};
    if (!ParseArgs(env, info, 1, argv)) {
        return nullptr;
    }
    std::string id;
    if (!GetStringArg(env, argv[0], id)) {
        return nullptr;
    }

    std::shared_ptr<PtySession> session;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        auto it = g_sessions.find(id);
        if (it == g_sessions.end()) {
            return nullptr;
        }
        session = it->second;
        g_sessions.erase(it);
    }

    if (session->tornDown.exchange(true, std::memory_order_acq_rel)) {
        return nullptr; // reader thread is already tearing it down
    }

    if (session->pid > 0) {
        ::kill(session->pid, SIGKILL);
    }
    // Close master to unblock read() in the reader thread, then join it.
    if (session->masterFd >= 0) {
        ::close(session->masterFd);
        session->masterFd = -1;
    }
    if (session->reader.joinable()) {
        session->reader.join();
    }

    int status = 0;
    int code = -1;
    if (session->pid > 0 && ::waitpid(session->pid, &status, 0) == session->pid) {
        code = NormalizeExitCode(status);
    }
    if (session->onExitFn != nullptr) {
        int32_t* codePtr = new int32_t(code);
        napi_call_threadsafe_function(session->onExitFn, codePtr, napi_tsfn_blocking);
    }
    if (session->onDataFn != nullptr) {
        napi_release_threadsafe_function(session->onDataFn, napi_tsfn_release);
    }
    if (session->onExitFn != nullptr) {
        napi_release_threadsafe_function(session->onExitFn, napi_tsfn_release);
    }
    return nullptr;
}

// 返回最近一次 CreatePty 失败的原因（如 "fork:errno=11"），无失败记录时返回空串
napi_value LastError(napi_env env, napi_callback_info info)
{
    (void)info;
    std::lock_guard<std::mutex> lock(g_mutex);
    napi_value result = nullptr;
    napi_create_string_utf8(env, g_lastCreateError.c_str(), g_lastCreateError.size(), &result);
    return result;
}

// 用函数返回版本，避免 ArkTS 动态 native 模块对普通 value 属性访问不一致
napi_value NativeVersion(napi_env env, napi_callback_info info)
{
    (void)info;
    napi_value result = nullptr;
    napi_create_string_utf8(env, "3", NAPI_AUTO_LENGTH, &result);
    return result;
}

napi_value Init(napi_env env, napi_value exports)
{
    // 版本戳：DIAG 显示 so=3 即最新构建；旧 .so 无此函数则 ArkTS 侧显示 stale
    napi_value version = nullptr;
    napi_create_string_utf8(env, "3", NAPI_AUTO_LENGTH, &version);
    napi_property_descriptor desc[] = {
        {"createPty", nullptr, CreatePty, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"lastError", nullptr, LastError, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"version", nullptr, NativeVersion, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"ptyVersion", version, nullptr, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"ptyWrite", nullptr, PtyWrite, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"ptyResize", nullptr, PtyResize, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"ptyKill", nullptr, PtyKill, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

napi_module g_ptyModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "entry",
    .nm_priv = nullptr,
    .reserved = {0},
};

} // namespace

extern "C" __attribute__((constructor)) void RegisterEntryPtyModule(void)
{
    napi_module_register(&g_ptyModule);
}
