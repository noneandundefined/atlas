#pragma once

#include "storage/db.h"

#include <signal.h>

bool dialog_should_generate(const struct atlas_job* job);
// Synchronous, thread-local parsing of one complete model response. Borrow
// length bytes from data. Release the object with json_decref, NULL on failure.
json_t* dialog_read_object(const char* data, size_t length);
// Synchronous on the worker. On success, *next is either NULL (reply committed)
// or an owned object with a validated event and task_profiles. Release with json_decref.
bool dialog_assistant(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                      const volatile sig_atomic_t* stopping, json_t** next);

struct dialog_timer;

// Worker thread only. All arguments are borrowed. The timer belongs to the
// current dialog_assistant call, or is NULL when no preview is requested.
// Stage is a non-null static label, never model or user text.
// Returns false on cancellation or loss of the job lease.
bool dialog_thinking(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                     const volatile sig_atomic_t* stopping, struct dialog_timer* timer, const char* stage);

// The caller initializes next_draft to zero and keeps it for this job only.
// Stage is a borrowed, fixed label. Scheduled jobs never create chat drafts.
bool dialog_stage(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                  const volatile sig_atomic_t* stopping, int64_t* next_draft, const char* stage);
bool dialog_generate(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                     const volatile sig_atomic_t* stopping);
