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


class MicrophoneError(ValueError):
    pass


def input_devices(sd):
    hosts = sd.query_hostapis()
    return {i: (device["name"], hosts[device["hostapi"]]["name"])
            for i, device in enumerate(sd.query_devices()) if device["max_input_channels"] > 0}


def selected_input(sd):
    path = ROOT / "mic-input.json"
    if not path.exists():
        return None
    saved = json.loads(path.read_text(encoding="utf-8"))
    matches = [i for i, device in input_devices(sd).items()
               if device == (saved["name"], saved["host"])]
    if saved["index"] in matches:
        return saved["index"]
    if len(matches) == 1:
        return matches[0]
    raise MicrophoneError("Сохранённый микрофон недоступен. Выберите вход через microphone.cmd.")


def pcm_peak(block):
    samples = memoryview(block).cast("h")
    return max(abs(min(samples)), abs(max(samples))) if len(samples) else 0


def configure_microphone():
    import sounddevice as sd
    devices = input_devices(sd)
    if not devices:
        raise MicrophoneError("Устройства ввода не найдены.")
    for index, (name, host) in devices.items():
        print(f"{index}: {name} ({host})")
    choice = input("Введите номер микрофона или нажмите Enter для входа Windows по умолчанию: ").strip()
    index = int(choice) if choice else None
    if index is not None and index not in devices:
        raise MicrophoneError("Такого входа нет в списке.")
    with sd.RawInputStream(device=index, samplerate=16000, channels=1, dtype="int16", blocksize=800) as mic:
        print(f"Говорите три секунды. Проверяется {devices[mic.device][0]}.", flush=True)
        peak = max(pcm_peak(mic.read(800)[0]) for _ in range(60))
    print(f"Пик сигнала: {peak} из 32768.")
    if not peak:
        raise MicrophoneError("Записана тишина. Проверьте отключение микрофона или попробуйте другой вход. Настройка не изменена.")
    path = ROOT / "mic-input.json"
    if index is None:
        path.unlink(missing_ok=True)
    else:
        import tempfile
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=ROOT, delete=False) as tmp:
            json.dump(dict(index=index, name=devices[index][0], host=devices[index][1]), tmp)
        os.replace(tmp.name, path)
    print("Выбранный вход будет использован при следующей записи.")


def record(db, ident, feed, trace=quiet):
    import sounddevice as sd
    rate = 16000
    frames_read = 0
    peak = 0
    device = selected_input(sd)
    trace("mic.opening", sample_rate=rate, selected=device)
    with sd.RawInputStream(device=device, samplerate=rate, channels=1, dtype="int16", blocksize=800) as mic:
        trace("mic.opened", device=mic.device, name=sd.query_devices(mic.device)["name"])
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
                    peak = max(peak, pcm_peak(data))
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
            peak = max(peak, pcm_peak(data))
            feed(data)
            frames_read += 800
        else:
            db.execute("UPDATE turns SET status='mic_stop' WHERE id=? AND status='recording'", (ident,))
    trace("mic.signal", frames=frames_read, peak=peak)
    if frames_read and not peak:
        raise MicrophoneError("Микрофон передал тишину. Проверьте вход через microphone.cmd.")
    if frames_read == 0:
        raise ValueError("too short")


if __name__ == "__main__":
    if "--microphone" in sys.argv:
        try:
            configure_microphone()
        except (ValueError, OSError) as exc:
            raise SystemExit(str(exc))
    elif "--watch" in sys.argv:
        watch()
    else:
        setup()
