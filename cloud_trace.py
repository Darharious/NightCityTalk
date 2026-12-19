"""Local JSON-lines diagnostics; one writer shared by the worker and STT thread."""
import json
import re
import threading
import time
from datetime import datetime, timezone
from pathlib import Path

_lock = threading.Lock()


class CloudTrace:
    def __init__(self, path, turn, key):
        self.path, self.turn, self.key = Path(path), turn, key
        self.start = time.monotonic()

    def __call__(self, event, **fields):
        try:
            row = dict(time=datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
                       turn=self.turn, elapsed_ms=round((time.monotonic()-self.start)*1000),
                       event=event, **fields)
            line = json.dumps(row, ensure_ascii=False)
            if self.key:
                line = line.replace(json.dumps(self.key, ensure_ascii=False)[1:-1], "[redacted]")
            line = re.sub(r"(?i)\b(Api-Key|Bearer) +[A-Za-z0-9._+/=-]+", r"\1 [redacted]", line)
            with _lock:
                self.path.parent.mkdir(parents=True, exist_ok=True)
                with self.path.open("a", encoding="utf-8") as out:
                    out.write(line + "\n")
        except (OSError, ValueError, TypeError):
            pass


def quiet(event, **fields):
    pass
