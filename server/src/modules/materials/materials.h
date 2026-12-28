#pragma once

#include "storage/db.h"

#include <signal.h>

bool materials_handles(const struct atlas_job* job);
// Worker thread, after Studio authorization. All three inputs are borrowed.
// Returns owned {studio_pcm: base64} (mono S16LE, 16000 Hz, 1..480000 samples)
// or {text: error}. NULL on allocation failure. Release with json_decref.
json_t* materials_studio_audio(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);

// Worker thread, borrowed arguments. Adds local visual features to archive
// when available. Telegram file handles and pixels remain local.
void materials_channel_style(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                             const volatile sig_atomic_t* stopping, json_t* archive);
// Worker thread only. Arguments are borrowed. Release the reply with json_decref.
json_t* materials_reply(PGconn* db, const struct atlas_config* config,
                        const struct atlas_job* job, const volatile sig_atomic_t* stopping);
// Same lifetime as materials_reply. The internal rendering request is borrowed.
json_t* materials_render(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                         const volatile sig_atomic_t* stopping, json_t* request);
