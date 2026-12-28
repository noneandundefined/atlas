#include "storage/db.h"

#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static volatile sig_atomic_t stopping;

static void stop_requested(int signal_number)
{
    (void)signal_number;
    stopping = 1;
}

int main(int argc, char** argv)
{
    bool once = argc == 2 && !strcmp(argv[1], "--once");
    struct atlas_config config;
    if ((argc != 1 && !once) || !atlas_config_load(&config) || config.disabled_reason)
    {
        fputs("{\"service\":\"scheduler\",\"event\":\"invalid_configuration\"}\n", stderr);
        return EXIT_FAILURE;
    }

    struct sigaction action = {.sa_handler = stop_requested};
    if (sigemptyset(&action.sa_mask) || sigaction(SIGTERM, &action, NULL) ||
        sigaction(SIGINT, &action, NULL) || signal(SIGPIPE, SIG_IGN) == SIG_ERR)
    {
        return EXIT_FAILURE;
    }

    PGconn* db = NULL;
    bool offline = false;
    while (!stopping)
    {
        if (!db)
        {
            db = db_open();
        }

        bool ok = db && db_schedule_tick(db, &config);
        if (ok && !db_heartbeat(db, &config, "scheduler"))
        {
            fputs("{\"service\":\"scheduler\",\"event\":\"heartbeat_failed\"}\n", stderr);
        }

        if (!ok)
        {
            if (!offline)
            {
                fputs("{\"service\":\"scheduler\",\"event\":\"tick_failed\"}\n", stderr);
            }

            PQfinish(db);
            db = NULL;
        }

        offline = !ok;
        if (once)
        {
            break;
        }

        struct timespec delay = {.tv_sec = offline ? 5 : 1};
        nanosleep(&delay, NULL);
    }

    PQfinish(db);
    return once && offline ? EXIT_FAILURE : EXIT_SUCCESS;
}
