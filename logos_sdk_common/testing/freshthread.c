/* The fresh threads of logos_sdk/testing/freshthread (DECISIONS G466) [IMPL]:
 * a thread no Nim runtime started runs one call, then reads the probe. */

#include <errno.h>
#include <pthread.h>
#include <signal.h>

typedef void (*lcn_fresh_fn)(void *);
typedef int (*lcn_fresh_probe)(void);

typedef struct {
  lcn_fresh_fn fn;
  void *arg;
  lcn_fresh_probe probe;
  int entered;
} lcn_fresh_job;

static void *lcn_fresh_main(void *p) {
  lcn_fresh_job *j = (lcn_fresh_job *)p;
  j->fn(j->arg);
  j->entered = j->probe();
  return NULL;
}

/* Runs fn(arg) on a new thread, then probe() on it; joins it. 0, or the
 * pthread error that kept the thread from starting or being joined. */
int lcn_fresh_run(lcn_fresh_fn fn, void *arg, lcn_fresh_probe probe,
                  int *entered) {
  lcn_fresh_job j = {fn, arg, probe, -1};
  pthread_attr_t a;
  pthread_t t;
  int rc = pthread_attr_init(&a);
  if (rc != 0)
    return rc;
  /* Nim frames are deep in debug builds: as a Nim thread's default. */
  pthread_attr_setstacksize(&a, (size_t)8 << 20);
  rc = pthread_create(&t, &a, lcn_fresh_main, &j);
  pthread_attr_destroy(&a);
  if (rc != 0)
    return rc;
  rc = pthread_join(t, NULL);
  if (rc != 0)
    return rc;
  *entered = j.entered;
  return 0;
}

/* Fresh threads started together (Fable's chat-module-one-per-process
 * decision N3): each waits at a gate until all have started, then runs its
 * call, so the calls overlap as far as the scheduler lets them. */

#define LCN_FRESH_TOGETHER_MAX 16

typedef struct {
  pthread_mutex_t m;
  pthread_cond_t c;
  int arrived;
  int n; /* lowered to the threads made if one cannot start */
} lcn_fresh_gate;

typedef struct {
  lcn_fresh_fn fn;
  void *arg;
  lcn_fresh_gate *g;
} lcn_together_job;

static void *lcn_together_main(void *p) {
  lcn_together_job *j = (lcn_together_job *)p;
  pthread_mutex_lock(&j->g->m);
  j->g->arrived += 1;
  pthread_cond_broadcast(&j->g->c);
  while (j->g->arrived < j->g->n)
    pthread_cond_wait(&j->g->c, &j->g->m);
  pthread_mutex_unlock(&j->g->m);
  j->fn(j->arg);
  return NULL;
}

/* Runs fn(args[i]) for each i < n, each on a new thread, all released at
 * once; joins them all. 0, EINVAL for n outside 1..16, or the first pthread
 * error (the threads that started still run and are joined). */
int lcn_fresh_run_together(lcn_fresh_fn fn, void **args, int n) {
  lcn_fresh_gate g;
  lcn_together_job jobs[LCN_FRESH_TOGETHER_MAX];
  pthread_t ts[LCN_FRESH_TOGETHER_MAX];
  pthread_attr_t a;
  int made = 0, rc, first = 0;
  if (n < 1 || n > LCN_FRESH_TOGETHER_MAX)
    return EINVAL;
  pthread_mutex_init(&g.m, NULL);
  pthread_cond_init(&g.c, NULL);
  g.arrived = 0;
  g.n = n;
  rc = pthread_attr_init(&a);
  if (rc != 0) {
    pthread_cond_destroy(&g.c);
    pthread_mutex_destroy(&g.m);
    return rc;
  }
  pthread_attr_setstacksize(&a, (size_t)8 << 20);
  for (; made < n; made++) {
    jobs[made].fn = fn;
    jobs[made].arg = args[made];
    jobs[made].g = &g;
    rc = pthread_create(&ts[made], &a, lcn_together_main, &jobs[made]);
    if (rc != 0) {
      first = rc;
      pthread_mutex_lock(&g.m);
      g.n = made;
      pthread_cond_broadcast(&g.c);
      pthread_mutex_unlock(&g.m);
      break;
    }
  }
  pthread_attr_destroy(&a);
  for (int i = 0; i < made; i++) {
    rc = pthread_join(ts[i], NULL);
    if (rc != 0 && first == 0)
      first = rc;
  }
  pthread_cond_destroy(&g.c);
  pthread_mutex_destroy(&g.m);
  return first;
}

/* A child process that must die by a fault or an abort: the default actions,
 * so that neither Nim's handler (which allocates on that thread and hangs,
 * upstream drafts 12 and 190) nor anything else runs. */
void lcn_fresh_default_signals(void) {
  signal(SIGSEGV, SIG_DFL);
  signal(SIGBUS, SIG_DFL);
  signal(SIGABRT, SIG_DFL);
}
