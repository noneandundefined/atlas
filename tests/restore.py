"""Verify the synthetic release probe with the normal worker after pg_restore."""
import os
import sys
import time

from integration import ENV, sql, worker


def main(job):
    database = os.environ["PGDATABASE"]
    assert database == "atlas_restore" and sql("SELECT current_user", database) == "atlas_test"
    ENV.update(TELEGRAM_BOT_ID="987650068", OWNER_TELEGRAM_ID="987650069",
               TELEGRAM_TRANSPORT="local", TRADING_MODE="off", PUBLISH_MODE="draft", EXTERNAL_WRITES="false")
    state = f"""SELECT state, attempt,
        (SELECT count(*) FROM outbox WHERE job_id=j.id AND kind='local.sendMessage'),
        (SELECT count(*) FROM external_operations WHERE job_id=j.id
         AND operation='local.sendMessage' AND state='simulated')
        FROM jobs j WHERE id={job} AND bot_id=987650068 AND update_id=1"""
    assert sql(state, database) == "queued|0|0|0"
    with worker():
        deadline = time.monotonic() + 12
        while sql(state, database) != "succeeded|1|1|1":
            if time.monotonic() >= deadline:
                raise RuntimeError("unexpected recovery state " + sql(state, database))
            time.sleep(0.1)
    assert sql("SELECT count(*) FROM claim_job(987650068,987650069,false,5,2)", database) == "0"
    assert sql(state, database) == "succeeded|1|1|1"


if __name__ == "__main__":
    main(int(sys.argv[1]))
