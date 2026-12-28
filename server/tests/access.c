#include "integrations/access.h"

#include <assert.h>
#include <stdlib.h>
#include <string.h>

int main(void)
{
    const char* url = "https://tools.example.test/mcp";
    char* header = access_header("mcp", "remote", url);
    assert(header && !strcmp(header, "Authorization: Bearer synthetic"));
    access_release(header);
    assert(!access_header("mcp", "other", url));
    assert(!access_header("mcp", "remote", "https://tools.example.test/other"));
    assert(!access_header("mcp", "../remote", url));
    assert(!setenv("OWNER_TELEGRAM_ID", "12", 1));
    assert(!access_header("mcp", "remote", url));
    return 0;
}
