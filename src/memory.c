/*
 * memory.c - Cross-platform memory tracking for janet-assay
 *
 * Provides functions to get process memory usage on Linux, BSD, and Windows.
 * Returns standardized table format with platform-specific extended info.
 *
 * Standard fields:
 *   :rss - Resident Set Size in bytes (main tracked metric)
 *   :vsize - Virtual memory size in bytes
 *
 * Linux extended fields:
 *   :shared - Shared memory in bytes
 *   :text - Text (code) segment size in bytes
 *   :data - Data + stack size in bytes
 *
 * BSD extended fields (when available):
 *   :maxrss - Maximum RSS from rusage
 *
 * Windows extended fields:
 *   :working-set - Working set size (similar to RSS)
 *   :peak-working-set - Peak working set size
 *   :pagefile-usage - Pagefile usage
 */
/*
 * Windows headers must be included BEFORE janet.h because:
 * 1. janet.h checks JANET_WINDOWS and uses void* for JanetHandle
 * 2. psapi.h requires HANDLE, LPVOID, etc. from windows.h
 * 3. We use _WIN32 here since JANET_WINDOWS is defined within janet.h
 */
#ifdef _WIN32
#include <windows.h>
#endif
/* Ensure the order though auto-formatters want to order it the other way */
#ifdef _WIN32
#include <psapi.h>
#endif

#include <errno.h>
#include <janet.h>
#include <string.h>

#if defined(JANET_LINUX)
#include <stdio.h>
#include <unistd.h>
#elif defined(JANET_BSD) || defined(JANET_APPLE)
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <sys/types.h>
#include <unistd.h>
#if defined(JANET_APPLE)
#include <mach/mach.h>
#include <mach/task.h>
#elif !defined(__NetBSD__)
/* FreeBSD, OpenBSD, DragonFlyBSD - need sys/user.h for kinfo_proc */
#include <sys/user.h>
#endif
/* NetBSD: kinfo_proc is already declared in sys/sysctl.h */
#endif

/* Get memory info - returns table with standardized format */
static Janet cfun_memory_info(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);

    JanetTable *result = janet_table(8);

#if defined(JANET_LINUX)
    /* Read from /proc/self/statm - most efficient method */
    FILE *f = fopen("/proc/self/statm", "r");
    if (f == NULL) {
        janet_panicf("failed to open /proc/self/statm: %s", strerror(errno));
    }

    unsigned long vsize_pages, rss_pages, shared_pages;
    unsigned long text_pages, lib_pages, data_pages, dirty_pages;
    int scanned = fscanf(f, "%lu %lu %lu %lu %lu %lu %lu", &vsize_pages,
                         &rss_pages, &shared_pages, &text_pages, &lib_pages,
                         &data_pages, &dirty_pages);
    fclose(f);

    if (scanned < 7) {
        janet_panic("failed to parse /proc/self/statm");
    }

    long page_size = sysconf(_SC_PAGESIZE);
    if (page_size < 0)
        page_size = 4096; /* fallback */

    /* Standard fields */
    janet_table_put(result, janet_ckeywordv("rss"),
                    janet_wrap_number((double)(rss_pages * page_size)));
    janet_table_put(result, janet_ckeywordv("vsize"),
                    janet_wrap_number((double)(vsize_pages * page_size)));

    /* Linux extended fields */
    janet_table_put(result, janet_ckeywordv("shared"),
                    janet_wrap_number((double)(shared_pages * page_size)));
    janet_table_put(result, janet_ckeywordv("text"),
                    janet_wrap_number((double)(text_pages * page_size)));
    janet_table_put(result, janet_ckeywordv("data"),
                    janet_wrap_number((double)(data_pages * page_size)));
    janet_table_put(result, janet_ckeywordv("page-size"),
                    janet_wrap_number((double)page_size));

#elif defined(JANET_APPLE)
    /* macOS - use mach task_info */
    struct task_basic_info info;
    mach_msg_type_number_t count = TASK_BASIC_INFO_COUNT;

    kern_return_t kr = task_info(mach_task_self(), TASK_BASIC_INFO,
                                 (task_info_t)&info, &count);
    if (kr != KERN_SUCCESS) {
        janet_panicf("task_info failed: %d", kr);
    }

    /* Standard fields */
    janet_table_put(result, janet_ckeywordv("rss"),
                    janet_wrap_number((double)info.resident_size));
    janet_table_put(result, janet_ckeywordv("vsize"),
                    janet_wrap_number((double)info.virtual_size));

    /* Extended: get maxrss from rusage */
    struct rusage ru;
    if (getrusage(RUSAGE_SELF, &ru) == 0) {
        /* On macOS, ru_maxrss is in bytes */
        janet_table_put(result, janet_ckeywordv("maxrss"),
                        janet_wrap_number((double)ru.ru_maxrss));
    }

#elif defined(JANET_BSD)
    /* BSD - use getrusage and sysctl for more info */
    struct rusage ru;
    if (getrusage(RUSAGE_SELF, &ru) != 0) {
        janet_panicf("getrusage failed: %s", strerror(errno));
    }

    /* On BSD, ru_maxrss is in kilobytes */
    long maxrss_bytes = ru.ru_maxrss * 1024;

    /* Standard fields - maxrss is our best RSS approximation */
    janet_table_put(result, janet_ckeywordv("rss"),
                    janet_wrap_number((double)maxrss_bytes));

#if defined(__NetBSD__)
    /* NetBSD: kinfo_proc is kernel-only, use 0 for vsize */
    janet_table_put(result, janet_ckeywordv("vsize"), janet_wrap_number(0.0));
#else
    /* FreeBSD/OpenBSD/DragonFlyBSD: Try to get vsize from sysctl */
    pid_t pid = getpid();
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    struct kinfo_proc kp;
    size_t len = sizeof(kp);

    if (sysctl(mib, 4, &kp, &len, NULL, 0) == 0) {
#if defined(__DragonFly__)
        janet_table_put(result, janet_ckeywordv("vsize"),
                        janet_wrap_number((double)kp.kp_vm_map_size));
#else
        janet_table_put(result, janet_ckeywordv("vsize"),
                        janet_wrap_number((double)kp.ki_size));
#endif
    } else {
        /* Fallback - vsize not available */
        janet_table_put(result, janet_ckeywordv("vsize"),
                        janet_wrap_number(0.0));
    }
#endif

    /* Extended */
    janet_table_put(result, janet_ckeywordv("maxrss"),
                    janet_wrap_number((double)maxrss_bytes));

#elif defined(JANET_WINDOWS)
    /* Windows - use GetProcessMemoryInfo from psapi */
    HANDLE hProcess = GetCurrentProcess();
    PROCESS_MEMORY_COUNTERS pmc;

    if (GetProcessMemoryInfo(hProcess, &pmc, sizeof(pmc))) {
        /* Standard fields */
        janet_table_put(result, janet_ckeywordv("rss"),
                        janet_wrap_number((double)pmc.WorkingSetSize));
        janet_table_put(result, janet_ckeywordv("vsize"),
                        janet_wrap_number((double)pmc.PagefileUsage));

        /* Windows extended fields */
        janet_table_put(result, janet_ckeywordv("working-set"),
                        janet_wrap_number((double)pmc.WorkingSetSize));
        janet_table_put(result, janet_ckeywordv("peak-working-set"),
                        janet_wrap_number((double)pmc.PeakWorkingSetSize));
        janet_table_put(result, janet_ckeywordv("pagefile-usage"),
                        janet_wrap_number((double)pmc.PagefileUsage));
    } else {
        /* GetProcessMemoryInfo failed */
        janet_table_put(result, janet_ckeywordv("rss"), janet_wrap_number(0.0));
        janet_table_put(result, janet_ckeywordv("vsize"),
                        janet_wrap_number(0.0));
        janet_table_put(result, janet_ckeywordv("error"), janet_wrap_true());
    }

#else
    /* Unsupported platform - return zeros */
    janet_table_put(result, janet_ckeywordv("rss"), janet_wrap_number(0.0));
    janet_table_put(result, janet_ckeywordv("vsize"), janet_wrap_number(0.0));
    janet_table_put(result, janet_ckeywordv("unsupported"), janet_wrap_true());
#endif

    return janet_wrap_table(result);
}

/*
 * Note: Janet heap tracking would require access to Janet internals
 * which violates our C API constraints. If Janet exposes gc-info
 * in a future public C API, we can add it here. For now, heap
 * tracking should be done from Janet side using (gcinterval) etc.
 */

/* Sample memory - convenience function that returns rss only as a number */
static Janet cfun_memory_sample(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);

#if defined(JANET_LINUX)
    FILE *f = fopen("/proc/self/statm", "r");
    if (f == NULL) {
        return janet_wrap_number(0.0);
    }

    unsigned long vsize_pages, rss_pages;
    int scanned = fscanf(f, "%lu %lu", &vsize_pages, &rss_pages);
    fclose(f);

    if (scanned < 2) {
        return janet_wrap_number(0.0);
    }

    long page_size = sysconf(_SC_PAGESIZE);
    if (page_size < 0)
        page_size = 4096;

    return janet_wrap_number((double)(rss_pages * page_size));

#elif defined(JANET_APPLE)
    struct task_basic_info info;
    mach_msg_type_number_t count = TASK_BASIC_INFO_COUNT;

    if (task_info(mach_task_self(), TASK_BASIC_INFO, (task_info_t)&info,
                  &count) == KERN_SUCCESS) {
        return janet_wrap_number((double)info.resident_size);
    }
    return janet_wrap_number(0.0);

#elif defined(JANET_BSD)
    struct rusage ru;
    if (getrusage(RUSAGE_SELF, &ru) == 0) {
        return janet_wrap_number((double)(ru.ru_maxrss * 1024));
    }
    return janet_wrap_number(0.0);

#elif defined(JANET_WINDOWS)
    HANDLE hProcess = GetCurrentProcess();
    PROCESS_MEMORY_COUNTERS pmc;

    if (GetProcessMemoryInfo(hProcess, &pmc, sizeof(pmc))) {
        return janet_wrap_number((double)pmc.WorkingSetSize);
    }
    return janet_wrap_number(0.0);

#else
    return janet_wrap_number(0.0);
#endif
}

static const JanetReg cfuns[] = {
    {"info", cfun_memory_info,
     "(memory/info)\n\n"
     "Get detailed memory information for the current process.\n"
     "Returns a table with standard fields:\n"
     "  :rss - Resident Set Size in bytes\n"
     "  :vsize - Virtual memory size in bytes\n"
     "And platform-specific extended fields."},
    {"sample", cfun_memory_sample,
     "(memory/sample)\n\n"
     "Quick sample of RSS memory usage.\n"
     "Returns RSS in bytes as a number, or 0 if unavailable.\n"
     "More efficient than (get (memory/info) :rss) for repeated sampling."},
    {NULL, NULL, NULL}};

JANET_MODULE_ENTRY(JanetTable *env) { janet_cfuns(env, "memory", cfuns); }
