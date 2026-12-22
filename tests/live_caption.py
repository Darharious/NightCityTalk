"""Use a local gRPC recognizer to verify partials arrive before button release."""
import sqlite3
import sys
import time
import threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch
import grpc
from yandex.cloud.ai.stt.v3 import stt_pb2 as stt, stt_service_pb2_grpc as rpc

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import transcription


class Fixture(rpc.RecognizerServicer):
    language = "ru-RU"
    trailing = False
    delayed = False
    def RecognizeStreaming(self, requests, context):
        opts = next(requests).session_options
        assert list(opts.recognition_model.language_restriction.language_code)==[self.language]
        assert opts.recognition_model.audio_format.raw_audio.sample_rate_hertz == 16000
        assert next(requests).chunk.data
        if self.delayed:
            assert self.mic_closed.wait(2)
            time.sleep(0.25)
        yield stt.StreamingResponse(partial=stt.AlternativeUpdate(alternatives=[stt.Alternative(text="Привет")]))
        for request in requests:
            if request.HasField("eou"):
                yield stt.StreamingResponse(final=stt.AlternativeUpdate(alternatives=[stt.Alternative(text="Привет, Вик")]))
                if self.trailing:
                    yield stt.StreamingResponse(partial=stt.AlternativeUpdate(alternatives=[stt.Alternative(text="как дела")]))
                return


def hold(db, ident, feed):
    for _ in range(120):
        feed(bytes(1600))
        if db.execute("SELECT prompt FROM turns").fetchone()[0] == "Привет":
            return
        time.sleep(0.01)
    raise AssertionError("no partial before release")


with ThreadPoolExecutor(max_workers=2) as pool:
    server = grpc.server(pool)
    fixture = Fixture()
    rpc.add_RecognizerServicer_to_server(fixture, server)
    port = server.add_insecure_port("127.0.0.1:0")
    server.start()
    try:
        db = sqlite3.connect(":memory:")
        db.execute("CREATE TABLE turns(id INTEGER, status TEXT, prompt TEXT)")
        db.execute("INSERT INTO turns VALUES(1,'recording','')")
        with patch.object(grpc, "secure_channel", return_value=grpc.insecure_channel(f"127.0.0.1:{port}")):
            events = []
            assert transcription.recognize(db, 1, "fixture", hold, lambda event, **data: events.append((event,data))) == "Привет, Вик"
            assert dict(events)["stt.partial"]["alternatives"] == ["Привет"]
            assert dict(events)["stt.result"]["text"] == "Привет, Вик"
            assert dict(events)["stt.end_of_utterance"]["pcm_bytes"] > 0
        fixture.trailing = True
        fixture.language = "de-DE"
        db.execute("UPDATE turns SET prompt=''")
        with patch.object(grpc, "secure_channel", return_value=grpc.insecure_channel(f"127.0.0.1:{port}")):
            assert transcription.recognize(db, 1, "fixture", hold, language="de-DE") == "Привет, Вик как дела"
        fixture.language = "ru-RU"
        fixture.delayed, fixture.trailing, fixture.mic_closed = True, False, threading.Event()
        def release_before_cloud(db, ident, feed):
            feed(bytes(1600))
            db.execute("UPDATE turns SET status='mic_stop'")
            fixture.mic_closed.set()
        with patch.object(grpc, "secure_channel", return_value=grpc.insecure_channel(f"127.0.0.1:{port}")):
            assert transcription.recognize(db, 1, "fixture", release_before_cloud) == "Привет, Вик"
            assert db.execute("SELECT status FROM turns").fetchone()[0] == "recognizing"
        db.close()
    finally:
        server.stop(0).wait()
print("PASS: live partial before release, final after release via gRPC")
