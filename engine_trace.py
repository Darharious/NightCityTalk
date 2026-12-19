"""Collect bounded local game diagnostics independently of the dialogue worker."""
import os
import re
import sys
import time
from datetime import datetime
from pathlib import Path

MOD = Path(__file__).resolve().parent
MARKERS = re.compile(r"^\d+ \+\S+ (?:turn\.action|engine\.|mod\.|native\.|workspot\.|follow\.|defense\.|action\.|ride\.)")
SECRETS = re.compile(r"(?i)\b(Bearer|Api-Key)\s+[\w.+/=-]+")
RUN = re.compile(r"\d{4}-\d\d-\d\d_\d\d-\d\d-\d\d_[0-9a-f]{12}_companion\.txt")


def tail(path, limit=96 * 1024):
    with path.open("rb") as stream:
        size = stream.seek(0, 2)
        stream.seek(max(0, size-limit))
        data = stream.read(limit)
    if size > limit:
        data = data.partition(b"\n")[2]
    return SECRETS.sub(r"\1 [redacted]", data.decode("utf-8-sig", "replace")).splitlines()


def snapshot(companion, game, reports, start, end=None, saved=None):
    if saved is None:
        saved = {}
    sections = [f"Запуск игры: {datetime.fromtimestamp(start).astimezone().isoformat(timespec='seconds')}"]
    if end:
        sections.append(f"Выход игры обнаружен: {datetime.fromtimestamp(end).astimezone().isoformat(timespec='seconds')}")
    def add(label, paths, markers=False, crash=False):
        cache = saved.setdefault(label, {})
        for path in sorted(paths):
            try:
                stamp = path.stat().st_mtime
                if stamp < start or (end and not crash and not markers and stamp > end):
                    continue
                lines = tail(path)
                if markers:
                    lines = [line for line in lines if MARKERS.match(line)]
                cache[path] = lines[-180:]
            except OSError:
                continue
        for path, lines in cache.items():
            sections.extend([f"\n[{label} / {path.name}]", *lines])
        if not cache:
            sections.append(f"\n[{label}] Нет доступных записей текущего запуска.")
    add("NightCityTalk", [companion], markers=True)
    cet = game / "bin/x64/plugins/cyber_engine_tweaks"
    add("CET", [cet / "cyber_engine_tweaks.log", cet / "scripting.log"])
    add("RED4ext", (game/"red4ext/logs").glob("red4ext-*.log"))
    add("redscript", [game/"r6/logs/redscript_rCURRENT.log"])
    stacks = [path for path in reports.glob("Cyberpunk2077-*/stacktrace.txt")
              if path.parent.stat().st_ctime >= start and (not end or path.parent.stat().st_ctime <= end + 45)]
    add("REDengine", stacks, crash=True)
    return "\n".join(sections) + "\n"


def collect():
    import psutil
    watcher = psutil.Process(int(sys.argv[1]))
    expected = MOD.parents[3] / "Cyberpunk2077.exe"
    reports = Path(os.environ["LOCALAPPDATA"]) / "REDEngine/ReportQueue"
    while watcher.is_running():
        game = next((p for p in psutil.process_iter(["exe"], ad_value=None)
                     if p.info["exe"] and Path(p.info["exe"]) == expected), None)
        if game is None:
            time.sleep(2)
            continue
        start = game.create_time()
        end = companion = previous = None
        saved = {}
        while True:
            if not game.is_running() and end is None:
                end = time.time()
            try:
                if not end or companion is None:
                    candidates = [p for p in (MOD/"traces").glob("*_companion.txt")
                                  if RUN.fullmatch(p.name) and start <= p.stat().st_ctime <= (end or time.time())]
                    if candidates:
                        latest = max(candidates, key=lambda p:p.stat().st_ctime)
                        if latest != companion:
                            saved = {}
                        companion = latest
                if companion:
                    data = snapshot(companion, MOD.parents[5], reports, start, end, saved)
                    if data != previous:
                        output = companion.with_name(companion.name.replace("_companion.txt","_engine.txt"))
                        tmp = output.with_suffix(f".{os.getpid()}.tmp")
                        tmp.write_text(data, encoding="utf-8")
                        tmp.replace(output)
                        previous = data
            except OSError:
                pass
            if end and time.time() >= end + 45:
                break
            time.sleep(2)


if __name__ == "__main__":
    collect()
