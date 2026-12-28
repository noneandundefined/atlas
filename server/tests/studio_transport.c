#include "integrations/channel.h"

#include <assert.h>
#include <curl/curl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static bool running(void* context)
{
    return context != NULL;
}

int main(void)
{
    assert(getenv("TELEGRAM_TRANSPORT") && !strcmp(getenv("TELEGRAM_TRANSPORT"), "fixture"));
    assert(getenv("CHANNEL_ID") && !strcmp(getenv("CHANNEL_ID"), "-10011223344"));
    assert(curl_global_init(CURL_GLOBAL_DEFAULT) == CURLE_OK);
    PGconn* db = db_open();
    assert(db && !strcmp(PQdb(db), "atlas_test") && !strcmp(PQuser(db), "atlas_test"));

    struct channel_client client = {
        .id = -10011223344LL,
        .number = "-10011223344",
        .bot = 123456789,
        .running = running,
        .context = db,
        .video_db = db,
    };
    json_t* post = json_loadf(stdin, JSON_REJECT_DUPLICATES, NULL);
    assert(post);

    struct channel_receipt receipt = channel_delivery(&client, post, false);
    json_decref(post);
    printf("%lld %s %s\n", (long long)receipt.message_id, receipt.failure_code, receipt.detail);

    PQfinish(db);
    curl_global_cleanup();
    return 0;
}
