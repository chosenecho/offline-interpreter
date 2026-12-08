#pragma once

#if defined(__OHOS__) || defined(__MUSL__)
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <stddef.h>

static inline int pthread_setaffinity_np(pthread_t tid, size_t cpusetsize, const cpu_set_t *cpuset) {
    (void)tid;
    return sched_setaffinity(0, cpusetsize, cpuset) < 0 ? errno : 0;
}
#endif
