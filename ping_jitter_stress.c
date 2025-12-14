#define _GNU_SOURCE
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <time.h>
#include <errno.h>
#include <string.h>

typedef struct {
    int cpu_id;
    int duration_sec;
} worker_arg_t;

void *worker(void *arg)
{
    worker_arg_t *w = (worker_arg_t *)arg;
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(w->cpu_id, &set);

    // Pin this thread to a specific CPU core
    if (pthread_setaffinity_np(pthread_self(), sizeof(set), &set) != 0) {
        perror("pthread_setaffinity_np");
    }

    struct timespec start, now;
    if (clock_gettime(CLOCK_MONOTONIC, &start) != 0) {
        perror("clock_gettime");
        return NULL;
    }

    volatile unsigned long long x = 0;

    // Tight busy loop to create CPU contention
    while (1) {
        for (int i = 0; i < 1000000; i++) {
            x += i;
        }

        if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) {
            perror("clock_gettime");
            break;
        }

        if ((now.tv_sec - start.tv_sec) >= w->duration_sec) {
            break;
        }
    }

    return NULL;
}

int main(int argc, char **argv)
{
    int duration = 60;  // default: 60 seconds
    int nthreads = 0;

    if (argc >= 2) {
        duration = atoi(argv[1]);
        if (duration <= 0) {
            duration = 60;
        }
    }

    long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
    if (ncpu < 1) {
        ncpu = 1;
    }

    if (argc >= 3) {
        nthreads = atoi(argv[2]);
        if (nthreads <= 0) {
            nthreads = (int)ncpu;
        }
    } else {
        nthreads = (int)ncpu;
    }

    printf("Running %d busy threads for %d seconds on %ld CPUs\n",
           nthreads, duration, ncpu);

    pthread_t *threads = calloc(nthreads, sizeof(pthread_t));
    worker_arg_t *args = calloc(nthreads, sizeof(worker_arg_t));
    if (!threads || !args) {
        perror("calloc");
        return 1;
    }

    for (int i = 0; i < nthreads; i++) {
        args[i].cpu_id = i % (int)ncpu;
        args[i].duration_sec = duration;

        int ret = pthread_create(&threads[i], NULL, worker, &args[i]);
        if (ret != 0) {
            fprintf(stderr, "pthread_create failed: %s\n", strerror(ret));
            threads[i] = 0;
        }
    }

    for (int i = 0; i < nthreads; i++) {
        if (threads[i]) {
            pthread_join(threads[i], NULL);
        }
    }

    free(threads);
    free(args);

    return 0;
}

