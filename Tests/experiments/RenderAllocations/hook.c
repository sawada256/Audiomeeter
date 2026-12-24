#include <stdint.h>
#include <stdatomic.h>
#include <pthread.h>
#include <execinfo.h>
#include <unistd.h>
typedef void (malloc_logger_t)(uint32_t type, uintptr_t arg1, uintptr_t arg2, uintptr_t arg3, uintptr_t result, uint32_t skip);
extern malloc_logger_t* malloc_logger;
static _Atomic long count, frees; static _Atomic int armed; static pthread_t owner; static int traced, traces;
static void logger(uint32_t type, uintptr_t a1, uintptr_t a2, uintptr_t a3, uintptr_t result, uint32_t skip) {
    if (!armed || !pthread_equal(pthread_self(), owner)) return;
    if (type & 2) { ++count; if (traces > 0 && !traced) { traced = 1; armed = 0; --traces; void* bt[24]; int n = backtrace(bt, 24); backtrace_symbols_fd(bt, n, 2); write(2, "--\n", 3); armed = 1; traced = 0; } }
    if (type & 4) ++frees;
}
void hook_install(void) { malloc_logger = logger; }
void hook_arm(int on) { owner = pthread_self(); armed = on; }
long hook_count(void) { return count; } long hook_frees(void) { return frees; }
void hook_clear(void) { count = 0; frees = 0; traces = 3; }
