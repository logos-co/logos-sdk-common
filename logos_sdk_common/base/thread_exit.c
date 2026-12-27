/* Calls a function when the calling thread exits [IMPL].
 *
 * For threads the Nim runtime did not start: a C host's threads call module
 * code too (INTERFACE §2.8), and Nim runs no handler when they end. The
 * function runs before the thread's thread-local storage is freed, on the same
 * mechanism C++ `thread_local` destructors use: `__cxa_thread_atexit_impl`
 * (glibc, bionic), `_tlv_atexit` (Apple), a fiber-local slot's callback
 * (Windows; with mcfgthread its list of thread-exit functions too), or else a
 * POSIX thread-specific key's destructor.
 *
 * Returns 0 when the function is registered.
 *
 * Also says whether the calling thread is the process's main thread, whose
 * exit hooks run during process exit (`lcn_is_main_thread`).
 */

#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE /* syscall() and SYS_gettid */
#endif

typedef void (*lcn_thread_exit_fn)(void);

static void lcn_call_exit_fn(void *fn) { ((lcn_thread_exit_fn)fn)(); }

#if defined(_WIN32)
#include <windows.h>

static INIT_ONCE lcn_exit_once = INIT_ONCE_STATIC_INIT;
static DWORD lcn_exit_slot = FLS_OUT_OF_INDEXES;
static volatile LONG lcn_pinned;

/* [DECISIONS G1473] The slot, and mcfgthread's list, hold the address of a
 * function of this library until the thread ends. So the library stays loaded
 * from the first registration on: a host that freed it while such a thread
 * lives would end the process at that thread's end. Not in the slot's one-time
 * initialization: the call may take the loader's lock, which a thread that ends
 * holds while it waits for that initialization. */
static BOOL lcn_stay_loaded(void) {
  HMODULE self;
  if (InterlockedCompareExchange(&lcn_pinned, 0, 0) != 0) return TRUE;
  if (!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_PIN |
                              GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
                          (LPCWSTR)(void *)&lcn_exit_slot, &self))
    return FALSE;
  InterlockedExchange(&lcn_pinned, 1);
  return TRUE;
}

/* The slot holds the function until it has run. A slot belongs to a fiber, not
 * to a thread: a thread that runs fibers is not supported. */
static VOID WINAPI lcn_on_fls_exit(PVOID fn) {
  if (fn == NULL) return;
  FlsSetValue(lcn_exit_slot, NULL);
  lcn_call_exit_fn(fn);
}

#if defined(__USING_MCFGTHREAD__)
#include <mcfgthread/cxa.h>

extern void *__dso_handle;

/* GCC's thread-local storage belongs to mcfgthread there, which takes it down
 * when Windows tells the libraries that the thread ends: after the slots'
 * callbacks. A thread that mcfgthread started (`std::thread`) loses it earlier
 * with 2.5.1 (not with 2.1.1), at the end of the thread's own function: the
 * callback then read freed storage, and the process ended. And a slot set while
 * the libraries are told, by a destructor of a C++ `thread_local`, is not called
 * any more. mcfgthread's own list of exit functions runs before the storage goes
 * in each case. The callback stays, and comes first on every other thread: it
 * runs without the loader's lock, the list with it.
 *
 * The unload of another library does not call this function: `__MCF_cxa_finalize`
 * takes only what the unloaded library put into the list (2.1.1 and 2.5.1), and
 * the C runtime of the Windows programs leaves even that there. `exit` runs all
 * of the calling thread's list. */
static void lcn_on_mcf_exit(void *unused) {
  (void)unused;
  lcn_on_fls_exit(FlsGetValue(lcn_exit_slot));
}
#endif

static BOOL CALLBACK lcn_alloc_exit_slot(PINIT_ONCE once, PVOID arg, PVOID *ctx) {
  (void)once;
  (void)arg;
  (void)ctx;
  lcn_exit_slot = FlsAlloc(lcn_on_fls_exit);
  return lcn_exit_slot != FLS_OUT_OF_INDEXES;
}

int lcn_on_thread_exit(lcn_thread_exit_fn fn) {
  if (!lcn_stay_loaded()) return -1;
  if (!InitOnceExecuteOnce(&lcn_exit_once, lcn_alloc_exit_slot, NULL, NULL)) return -1;
  if (!FlsSetValue(lcn_exit_slot, (PVOID)fn)) return -1;
#if defined(__USING_MCFGTHREAD__)
  if (__MCF_cxa_thread_atexit(lcn_on_mcf_exit, NULL, &__dso_handle) != 0) {
    FlsSetValue(lcn_exit_slot, NULL);
    return -1;
  }
#endif
  return 0;
}

/* Not determined on Windows: every caller is treated as the main thread. */
int lcn_is_main_thread(void) { return 1; }

#elif defined(__APPLE__)
#include <pthread.h>

extern void _tlv_atexit(void (*fn)(void *), void *arg);

int lcn_on_thread_exit(lcn_thread_exit_fn fn) {
  _tlv_atexit(lcn_call_exit_fn, (void *)fn);
  return 0;
}

int lcn_is_main_thread(void) { return pthread_main_np() == 1; }

#else
#include <pthread.h>
#if defined(__linux__)
#include <sys/syscall.h>
#include <unistd.h>

int lcn_is_main_thread(void) { return syscall(SYS_gettid) == getpid(); }
#else
/* Elsewhere every caller is treated as the main thread. */
int lcn_is_main_thread(void) { return 1; }
#endif

extern int __cxa_thread_atexit_impl(void (*fn)(void *), void *arg, void *dso)
    __attribute__((weak));
extern void *__dso_handle __attribute__((visibility("hidden")));

static pthread_once_t lcn_exit_once = PTHREAD_ONCE_INIT;
static pthread_key_t lcn_exit_key;
static int lcn_have_exit_key;

static void lcn_make_exit_key(void) {
  lcn_have_exit_key = pthread_key_create(&lcn_exit_key, lcn_call_exit_fn) == 0;
}

int lcn_on_thread_exit(lcn_thread_exit_fn fn) {
  if (__cxa_thread_atexit_impl != NULL)
    return __cxa_thread_atexit_impl(lcn_call_exit_fn, (void *)fn, &__dso_handle);
  pthread_once(&lcn_exit_once, lcn_make_exit_key);
  if (!lcn_have_exit_key) return -1;
  return pthread_setspecific(lcn_exit_key, (void *)fn) == 0 ? 0 : -1;
}
#endif
