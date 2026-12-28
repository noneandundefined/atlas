#pragma once

#include "providers/local.h"
#include "storage/db.h"

#include <signal.h>

struct dialog_timer;

// Worker thread. Arguments are borrowed and non-null. The input/output total
// includes the initial routing call. The optional borrowed timer belongs to
// dialog_assistant. Optional public_query is the validated initial query.
// analysis_only marks a conditional private draft without verified sources.
// Release the returned object with json_decref.
// NULL means the job could not be completed.
json_t* research_dialog(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                        const volatile sig_atomic_t* stopping, json_t* intent, struct provider_turn* total,
                        struct dialog_timer* timer);
// Worker thread. Arguments are borrowed and non-null. Commits either one
// private notification or a silent receipt in the scope of the scheduled job.
bool research_monitor(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                      const volatile sig_atomic_t* stopping);
// Worker thread. Arguments are borrowed and non-null. Returns a private
// answer for the validated public symbols. Release it with json_decref.
// close_only omits comparison windows and the range commentary.
json_t* research_index_closes(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                              const volatile sig_atomic_t* stopping, const char* symbols, bool close_only,
                              struct dialog_timer* timer);

// Worker thread. Arguments are borrowed and non-null. plan must come from
// the scoped assistant context. total accumulates the public news call.
// Returns an owned assistant result or NULL on cancellation.
json_t* research_asset_brief(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                             const volatile sig_atomic_t* stopping, const json_t* plan, struct provider_turn* total,
                             struct dialog_timer* timer);
