#pragma once

#include "providers/local.h"
#include "storage/db.h"

#include <signal.h>

struct dialog_timer;

// Worker thread. Arguments are borrowed and non-null. The input/output total
// includes the initial routing call. The optional borrowed timer belongs to
// dialog_assistant. Release the returned object with json_decref.
// NULL means the job could not be completed.
json_t* research_dialog(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                        const volatile sig_atomic_t* stopping, json_t* intent, struct provider_turn* total,
                        struct dialog_timer* timer);
// Worker thread. Arguments are borrowed and non-null. Commits either one
// private notification or a silent receipt in the scope of the scheduled job.
bool research_monitor(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                      const volatile sig_atomic_t* stopping);
