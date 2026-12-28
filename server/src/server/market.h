#pragma once

#include "integrations/walt/client.h"
#include "server/api.h"

// Use alias s for market_signals. The latest scan must still confirm the
// same candle when listing, queuing or delivering an alert.
#define MARKET_SIGNAL_ACTIVE                                                                      \
    "s.expires_at>now() AND s.data#>>'{decision,version}'='2' "                                   \
    "AND s.data#>>'{decision,status}'='candidate' AND EXISTS ("                                   \
    "SELECT FROM market_contracts c JOIN market_access a USING(epoch) "                           \
    "WHERE c.symbol=s.symbol AND a.state='connected' AND c.observed_at=a.refreshed_at "           \
    "AND c.analysis#>>'{decision,version}'='2' AND c.analysis#>>'{decision,status}'='candidate' " \
    "AND c.analysis#>>'{snapshot,closed_ms}'=s.data#>>'{snapshot,closed_ms}' "                    \
    "AND c.analysis#>>'{decision,levels,side}'=s.data#>>'{decision,levels,side}') "

// All borrowed arguments are required. Only the single executor calls these
// functions except market_trading_enabled, which also runs on request threads.
bool market_trading_enabled(PGconn* db);
void market_trade_step(PGconn* db, struct walt_client* client,
                       const char* epoch);
void market_reconcile(PGconn* db, const char* epoch, const char* symbol);
