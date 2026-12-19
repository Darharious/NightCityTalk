"""Windows setup, game lifecycle and microphone for NightCityTalk."""
import getpass
import json
import shutil
import os
from pathlib import Path
import subprocess
import sys
import time
from cloud_trace import quiet

ROOT = Path(__file__).resolve().parent
CREDENTIAL = "NightCityTalk/YandexCloud"


def credentials(interactive=False, replace=False):
    import win32cred
    import pywintypes
    try:
        saved = win32cred.CredRead(CREDENTIAL, win32cred.CRED_TYPE_GENERIC)
    except pywintypes.error as exc:
        if exc.winerror != 1168:
            raise
        saved = None
    if saved and not replace:
        blob = saved["CredentialBlob"]
        return saved["UserName"], blob if isinstance(blob, str) else blob.decode("utf-16-le")
    if not interactive:
        raise RuntimeError("Запустите setup.cmd для настройки доступа.")
    folder = (os.getenv("YC_FOLDER_ID") or input("ID каталога Yandex Cloud: ")).strip()
    key = (os.getenv("YC_API_KEY") or getpass.getpass("API-ключ: ")).strip()
    if not folder or not key:
        raise SystemExit("Нужны каталог и ключ.")
    win32cred.CredWrite(dict(Type=win32cred.CRED_TYPE_GENERIC, TargetName=CREDENTIAL,
                             UserName=folder, CredentialBlob=key,
                             Persist=win32cred.CRED_PERSIST_LOCAL_MACHINE), 0)
    return folder, key


def label_folder(folder):
    cli = shutil.which("yc.exe")
    if not cli:
        print("Метка каталога пропущена. Для автоматической установки нужен настроенный Yandex Cloud CLI (yc).")
        return
    base = [cli, "resource-manager", "folder"]
    options = ["--id", folder, "--format", "json"]
    def run(command):
        return subprocess.run(base + command + options, capture_output=True, timeout=30, check=True).stdout

    try:
        labels = json.loads(run(["get"])).get("labels") or {}
        if "app" in labels and labels["app"] != "nightcitytalk":
            print("Метка app уже используется в этом каталоге. Сохранено прежнее значение.")
            return
        if "app" not in labels:
            run(["add-labels", "--labels", "app=nightcitytalk"])
            labels = json.loads(run(["get"])).get("labels") or {}
        if labels.get("app") == "nightcitytalk":
            print("Подтверждена метка каталога app=nightcitytalk.")
        else:
            print("Не удалось подтвердить метку каталога app=nightcitytalk.")
    except (OSError, ValueError, subprocess.SubprocessError):
        print("Метка не подтверждена. Проверьте подключение, профиль yc и его права на указанный каталог.")


def setup():
    from win32com.client import Dispatch
    folder, _ = credentials(interactive=True, replace=True)
    label_folder(folder)
    pythonw = str(Path(sys.executable).with_name("pythonw.exe"))
    shell = Dispatch("WScript.Shell")
    link = shell.CreateShortcut(str(Path(shell.SpecialFolders("Startup")) / "NightCityTalk.lnk"))
    link.TargetPath = pythonw
    link.Arguments = subprocess.list2cmdline([str(ROOT / "desktop.py"), "--watch"])
    link.WorkingDirectory = str(ROOT)
    link.Save()
    subprocess.Popen([pythonw, str(ROOT / "desktop.py"), "--watch"], cwd=ROOT)
    print("Готово. Запускайте игру обычным способом.")


def start_engine_trace():
    try:
        subprocess.Popen([sys.executable, str(ROOT / "engine_trace.py"), str(os.getpid())],
                         cwd=ROOT, creationflags=subprocess.CREATE_NO_WINDOW)
    except OSError as exc:
        print(f"Не удалось запустить сбор игрового лога: {exc}", flush=True)


def watch():
    import psutil
    from service import worker_lock
    expected = os.path.normcase(str(ROOT.parents[3] / "Cyberpunk2077.exe"))
    child = None
    with worker_lock("watcher.lock"):
        try:
            while True:
                running = any(p.info["exe"] and os.path.normcase(os.path.abspath(p.info["exe"])) == expected
                              for p in psutil.process_iter(["exe"], ad_value=None))
                if running and (child is None or child.poll() is not None):
                    child = subprocess.Popen([sys.executable, str(ROOT / "service.py"), "--auto"], cwd=ROOT)
                elif not running and child is not None:
                    if child.poll() is None:
                        child.terminate()
                    child.wait()
                    child = None
                time.sleep(4)
        finally:
            if child is not None and child.poll() is None:
                child.terminate()


def record(db, ident, feed, trace=quiet):
    import sounddevice as sd
    rate = 16000
    frames_read = 0
    trace("mic.opening", sample_rate=rate)
    with sd.RawInputStream(samplerate=rate, channels=1, dtype="int16", blocksize=800) as mic:
        trace("mic.opened", device=mic.device)
        if not db.execute("UPDATE turns SET status='recording' WHERE id=? AND status='mic_start'", (ident,)).rowcount:
            raise ValueError("mic not armed")
        for _ in range(300):  # Up to 15 seconds at 800 frames per block.
            state = db.execute("SELECT status FROM turns WHERE id=?", (ident,)).fetchone()[0]
            if state == "mic_stop":
                # Read only frames already available, without waiting for more speech.
                remaining = min(mic.read_available, rate * 15 - frames_read)
                if remaining > 0:
                    data, overflow = mic.read(remaining)
                    if overflow:
                        raise RuntimeError("microphone overflow")
                    feed(data)
                    frames_read += remaining
                break
            if state != "recording":
                raise ValueError("recording cancelled")
            data, overflow = mic.read(800)
            if overflow:
                raise RuntimeError("microphone overflow")
            if not frames_read:
                trace("mic.firstBlock", pcm_bytes=len(data))
            feed(data)
            frames_read += 800
        else:
            db.execute("UPDATE turns SET status='mic_stop' WHERE id=? AND status='recording'", (ident,))
    if frames_read == 0:
        raise ValueError("too short")


if __name__ == "__main__":
    if "--watch" in sys.argv:
        watch()
    else:
        setup()
