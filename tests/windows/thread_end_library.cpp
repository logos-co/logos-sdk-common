// A library for thread_end.cpp, which loads two copies of it: one is used on threads, and one is only loaded and freed on them.
// It has no thread_local with a destructor: on Windows a thread that made such an object ends the process when the object's
// library was freed before, since the C runtime leaves the destructor in the thread's list.

#include <windows.h>

extern "C" int lcn_on_thread_exit(void (*fn)());

namespace {

constexpr int kMine = 42;

using Report = void (*)(int);

thread_local int t_mine = 0;
thread_local Report t_report = nullptr;

void atEnd() {
    if (t_report) t_report(t_mine == kMine ? 1 : 0);
}

}  // namespace

// `report` is called at the thread's end, with 1 while the thread's own data is there. 0 when that is registered.
extern "C" __declspec(dllexport) int useLibrary(Report report) {
    t_mine = kMine;
    t_report = report;
    return lcn_on_thread_exit(atEnd);
}
