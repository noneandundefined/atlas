#pragma once

#include <jansson.h>
#include <stdbool.h>

// The sending thread borrows a mutable request until return. Only the copy
// of reply_markup on this request changes. Release the body with json_decref.
bool telegram_buttons(json_t* body);
