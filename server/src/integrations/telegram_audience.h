#pragma once

#include "integrations/telegram.h"

// Synchronous, thread-safe. Arguments are borrowed and required. Only ACCEPT
// transfers a new reference to *event, to be released with json_decref.
enum telegram_result telegram_discussion(json_t* message, json_t* update, json_t** event);
enum telegram_result telegram_reactions(json_t* sample, json_t* update, json_t** event);
enum telegram_result telegram_poll_tally(json_t* poll, json_t* update, json_t** event);
