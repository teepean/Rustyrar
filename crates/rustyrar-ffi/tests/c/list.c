/* Lists the archive given as the argument, and prints the replies. Built and run by `ffi.rs`. */

#include "rustyrar.h"
#include "rustyrar.h"

#include <stdio.h>
#include <string.h>

static void count_event(void *ctx, const char *event_json) {
    if (strstr(event_json, "\"operation\":\"test\"") != NULL) {
        ++*(int *)ctx;
    }
}

static bool may_replace(void *ctx, const char *path) {
    return ctx != NULL && path[0] != 0;
}

static int call(const char *op, const char *path, rr_job *job, int *events) {
    char request[4096];
    snprintf(request, sizeof request, "{\"path\": \"%s\"}", path);
    char *reply = rr_call(op, request, job, count_event, NULL, events);
    int ok = strncmp(reply, "{\"ok\":", 6) == 0;
    puts(reply);
    rr_string_free(reply);
    return ok;
}

int main(int argc, char **argv) {
    if (argc != 2) {
        return 2;
    }
    int events = 0;
    rr_job *job = rr_job_new();
    int ok = call("list", argv[1], job, &events) && call("test", argv[1], job, &events);
    int fails = !call("list", "/no/such.zip", NULL, &events);
    rr_job_set_paused(job, true);
    rr_job_cancel(job);
    char *reply = rr_call_checked("list", "{}", NULL, NULL, NULL, may_replace, NULL);
    fails = fails && strstr(reply, "invalid_request") != NULL;
    rr_string_free(reply);
    int is_cancelled = !call("test", argv[1], job, &events);
    rr_job_free(job);
    rr_job_free(NULL);
    rr_string_free(NULL);
    return ok && fails && is_cancelled && events > 0 ? 0 : 1;
}
