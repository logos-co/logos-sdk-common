// What `base/thread_exit.c` registers for the end of a thread runs once, and while the thread still has its thread-local data,
// however the thread began. With GCC 16's thread runtime, mcfgthread 2.5.1, that data goes at another moment for a `std::thread`
// than for a thread of Windows: a process whose C++ code called a library from a `std::thread` ended with an access violation.
//
// Three more cases, each on both kinds of thread: a thread that uses the library again after that function ran; one on which
// another library is freed, which does not run our function; and a library that is freed while a thread that used it lives.
//
// A failure is a non-zero end of this program. An access violation is one too.
//
// With winpthreads, as in the MinGW of the `windows` job, the second row fails, and with GCC 11 the third: the tables of such a
// thread stay, and nothing ends. No program that is given out is built with it.

#include <windows.h>

#include <atomic>
#include <cstdio>
#include <thread>

extern "C" int lcn_on_thread_exit(void (*fn)());

namespace {

constexpr int kThreads = 200;
constexpr int kMine = 42;

using Report = void (*)(int);

thread_local int t_mine = 0;
thread_local int t_runs = 0;
std::atomic<int> g_seen{0};
std::atomic<int> g_runs{0};

void report(int seen) {
    if (seen) ++g_seen;
    ++g_runs;
}

void atEnd() {
    ++t_runs;
    report(t_mine == kMine ? 1 : 0);
}

void use() {
    t_mine = kMine;
    if (lcn_on_thread_exit(atEnd) != 0) std::puts("not registered");
}

struct UsesAtItsEnd {
    bool here = false;
    ~UsesAtItsEnd() {
        if (here) use();
    }
};
thread_local UsesAtItsEnd t_late;

DWORD WINAPI windowsThread(LPVOID) {
    use();
    return 0;
}

DWORD WINAPI lateThread(LPVOID) {
    t_late.here = true;
    return 0;
}

// The object is made before the first call, so that it goes after the function that this call registers.
void useTwice() {
    t_late.here = true;
    use();
}

DWORD WINAPI twiceThread(LPVOID) {
    useTwice();
    return 0;
}

std::atomic<int> g_early{0};

void useAroundAnother() {
    use();
    const HMODULE other = LoadLibraryW(L"thread_end_other.dll");
    const bool freed = other && FreeLibrary(other) && !GetModuleHandleW(L"thread_end_other.dll");
    if (!freed || t_runs != 0 || t_mine != kMine) ++g_early;
}

DWORD WINAPI aroundThread(LPVOID) {
    useAroundAnother();
    return 0;
}

HANDLE g_used = nullptr;
HANDLE g_end = nullptr;

void useTheLibrary() {
    const HMODULE library = GetModuleHandleW(L"thread_end_user.dll");
    auto* use = library ? reinterpret_cast<int (*)(Report)>(reinterpret_cast<void*>(GetProcAddress(library, "useLibrary"))) : nullptr;
    if (!use || use(report) != 0) std::puts("not registered");
    SetEvent(g_used);
    WaitForSingleObject(g_end, INFINITE);
}

DWORD WINAPI libraryThread(LPVOID) {
    useTheLibrary();
    return 0;
}

void freeTheLibrary(HMODULE library) {
    WaitForSingleObject(g_used, INFINITE);
    FreeLibrary(library);
    SetEvent(g_end);
}

void ofWindows(LPTHREAD_START_ROUTINE routine) {
    HANDLE t = CreateThread(nullptr, 0, routine, nullptr, 0, nullptr);
    if (!t) return;
    WaitForSingleObject(t, INFINITE);
    CloseHandle(t);
}

template <typename F> bool check(const char* what, F thread, int each = 1, int threads = kThreads) {
    std::printf("%s: ", what);
    std::fflush(stdout);
    g_seen = 0;
    g_runs = 0;
    g_early = 0;
    for (int i = 0; i < threads; ++i) thread();
    // join() may answer before Windows has ended the thread; a second run would come in this time too.
    Sleep(300);
    const int wanted = threads * each;
    const bool ok = g_seen == wanted && g_runs == wanted && g_early == 0;
    std::printf("%d runs, %d with the thread's own data, of %d%s\n", g_runs.load(), g_seen.load(), wanted, ok ? "" : "  FAILED");
    return ok;
}

}  // namespace

int main() {
    bool ok = check("a thread of Windows", [] { ofWindows(windowsThread); });
    ok &= check("the first call in the destructor of a thread_local", [] { ofWindows(lateThread); });
    ok &= check("a std::thread", [] { std::thread(use).join(); });
    ok &= check("a thread of Windows that uses it again at its end", [] { ofWindows(twiceThread); }, 2);
    ok &= check("a std::thread that uses it again at its end", [] { std::thread(useTwice).join(); }, 2);
    ok &= check("a thread of Windows that frees another library", [] { ofWindows(aroundThread); });
    ok &= check("a std::thread that frees another library", [] { std::thread(useAroundAnother).join(); });
    // The first of the two keeps the library loaded, so the second one is there for the kind of thread only.
    g_used = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    g_end = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    ok &= check(
        "a thread of Windows whose library is freed while it lives",
        [] {
            const HMODULE library = LoadLibraryW(L"thread_end_user.dll");
            HANDLE t = CreateThread(nullptr, 0, libraryThread, nullptr, 0, nullptr);
            if (!t) return;
            freeTheLibrary(library);
            WaitForSingleObject(t, INFINITE);
            CloseHandle(t);
        },
        1, 1);
    ok &= check(
        "a std::thread whose library is freed while it lives",
        [] {
            const HMODULE library = LoadLibraryW(L"thread_end_user.dll");
            std::thread t(useTheLibrary);
            freeTheLibrary(library);
            t.join();
        },
        1, 1);
    std::puts(ok ? "thread_end: ALL PASSED" : "thread_end: FAILED");
    return ok ? 0 : 1;
}
