"""Build the parity reference for test/import_parity_test.exs.

The live hub.db copy holds rows written by older hub code over time, so it is not what the current reducers produce.
This replays the copy's event log through the current Python reducers (eventlog.rebuild) into a separate file.

    cd ../polianka/hub && pixi run python ../../polianka-elixir/test/projection/rebuild_ref.py \
        ../../polianka-elixir/var/import/hub.db ../../polianka-elixir/var/import/hub.rebuilt.db
"""
import shutil
import sys
import time

from polianka_hub import eventlog
from polianka_hub.db import Database

src, dst = sys.argv[1], sys.argv[2]
shutil.copy(src, dst)
db = Database(dst, False)
t = time.time()
r = eventlog.rebuild(db)
print(f"rebuilt {r['events']} events in {time.time() - t:.1f}s -> {dst}")
