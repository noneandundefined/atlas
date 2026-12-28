#pragma once

#include <jansson.h>
#include <stdbool.h>
#include <stdint.h>

// Pure calculations on the worker thread. Input JSON is borrowed for the
// call, required and must be normalized by market_normalize. Caller releases
// every returned object with json_decref. NULL means invalid arguments or OOM.
struct market_rules
{
    int fee_bps;
    int slippage_bps;
    int max_spread_bps;
    int min_interest;
    int max_funding_bps;
    int horizon;
    int delay_bars;
    bool cash_benchmark;
};

extern const struct market_rules market_default_rules;

// Use only candles [0, count). History never reads a contemporary order book.
json_t* market_decide(const json_t* snapshot, const struct market_rules* rules,
                      size_t count, bool historical);
// Worker thread, both arguments borrowed and non-NULL. Supply the output of
// market_mark_series with mark_ticks (current quote in whole ticks). Missing
// quotes cannot yield a candidate. Release the owned result with json_decref.
json_t* market_decide_mark(const json_t* snapshot, const struct market_rules* rules);
// Optional execution_events must be aligned with candles. Each element
// is null or {open: bool, parts: 0..10000, funding_bps: -1000..1000}.
// A positive rate is paid by a long at the opening boundary.
json_t* market_replay(const json_t* snapshot, const struct market_rules* rules);
