#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE
#endif

#include "integrations/walt/client.h"

#include <stdio.h>
#include <string.h>

json_int_t walt_time_ms(json_t* value)
{
    const char* text = json_string_value(value);
    size_t digits = text ? strspn(text, "0123456789") : 0;
    if (json_is_integer(value) || ((digits == 10 || digits == 13) && !text[digits]))
    {
        json_int_t stamp = json_integer_value(value);
        if (digits)
        {
            for (size_t i = 0; i < digits; i++)
            {
                stamp = stamp * 10 + (text[i] - '0');
            }
        }
        if (stamp >= 1000000000 && stamp <= 9999999999LL)
        {
            return stamp * 1000;
        }
        return stamp >= 1000000000000LL && stamp <= 9999999999999LL ? stamp : 0;
    }

    struct tm utc = {0};
    if (!text || strlen(text) < 20 || strlen(text) > 35 ||
        sscanf(text, "%4d-%2d-%2dT%2d:%2d:%2d", &utc.tm_year, &utc.tm_mon, &utc.tm_mday,
               &utc.tm_hour, &utc.tm_min, &utc.tm_sec) != 6)
    {
        return 0;
    }
    utc.tm_year -= 1900;
    utc.tm_mon--;
    time_t stamp = timegm(&utc);
    char normalized[20];
    if (stamp < 0 || strftime(normalized, sizeof(normalized), "%Y-%m-%dT%H:%M:%S", &utc) != 19 ||
        strncmp(text, normalized, 19))
    {
        return 0;
    }

    const char* suffix = text + 19;
    int millis = 0;
    if (*suffix == '.')
    {
        suffix++;
        size_t decimals = strspn(suffix, "0123456789");
        if (!decimals || decimals > 9)
        {
            return 0;
        }
        for (size_t i = 0; i < 3; i++)
        {
            millis = millis * 10 + (i < decimals ? suffix[i] - '0' : 0);
        }
        suffix += decimals;
    }
    if (strcmp(suffix, "Z") && strcmp(suffix, "+00:00"))
    {
        return 0;
    }
    return (json_int_t)stamp * 1000 + millis;
}
