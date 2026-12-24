#pragma once

#include "storage/db.h"
#include "core/registry.h"

bool automation_handles(const struct atlas_job* job);
// On the registry worker, borrow all arguments for one turn. Caller releases the reply with json_decref.
json_t* automation_reply(struct registry* active, struct registry_call* call, PGconn* db,
                         const struct atlas_config* config, const struct atlas_job* job);
