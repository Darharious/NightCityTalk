"""Incremental SpeechKit captions for one push-to-talk session."""
from concurrent.futures import ThreadPoolExecutor
from queue import Empty, Queue
from cloud_trace import quiet


def recognize(db, ident, key, record, trace=quiet, language="ru-RU"):
    import grpc
    from yandex.cloud.ai.stt.v3 import stt_pb2 as stt, stt_service_pb2_grpc as rpc

    frames, captions = Queue(), Queue()

    trace("stt.request", language=language, format="LINEAR16_PCM", sample_rate=16000, channels=1)

    def requests():
        yield stt.StreamingRequest(session_options=stt.StreamingOptions(
            recognition_model=stt.RecognitionModelOptions(
                audio_format=stt.AudioFormatOptions(raw_audio=stt.RawAudio(
                    audio_encoding=stt.RawAudio.LINEAR16_PCM, sample_rate_hertz=16000, audio_channel_count=1)),
                language_restriction=stt.LanguageRestrictionOptions(
                    restriction_type=stt.LanguageRestrictionOptions.WHITELIST, language_code=[language]),
                audio_processing_type=stt.RecognitionModelOptions.REAL_TIME),
            eou_classifier=stt.EouClassifierOptions(external_classifier=stt.ExternalEouClassifier())))
        total = 0
        for frame in iter(frames.get, None):
            total += len(frame)
            yield stt.StreamingRequest(chunk=stt.AudioChunk(data=frame))
        trace("stt.end_of_utterance", pcm_bytes=total)
        yield stt.StreamingRequest(eou=stt.Eou())

    def receive(channel):
        fixed, partial = [], ""
        for event in rpc.RecognizerStub(channel).RecognizeStreaming(
                requests(), metadata=(("authorization", "Api-Key " + key),), timeout=45):
            kind = event.WhichOneof("Event")
            if kind not in ("partial", "final"):
                trace("stt.event", kind=kind)
                continue
            alternatives = getattr(event, kind).alternatives
            if not alternatives:
                continue
            trace("stt." + kind, alternatives=[alt.text for alt in alternatives])
            partial = alternatives[0].text.strip()
            if kind == "final" and partial:
                fixed.append(partial)
                partial = ""
            captions.put(" ".join(filter(None, [*fixed, partial])))
        # A cleanly closed stream can still have an unfinalized last segment.
        return " ".join(filter(None, [*fixed, partial]))

    with ThreadPoolExecutor(max_workers=1) as pool, grpc.secure_channel(
            "stt.api.cloud.yandex.net:443", grpc.ssl_channel_credentials()) as channel:
        def stream():
            try:
                text = receive(channel)
            except grpc.RpcError as exc:
                trace("stt.error", code=exc.code().name, message=(exc.details() or "")[:1200])
                raise
            trace("stt.result", text=text)
            return text
        result = pool.submit(stream)
        def feed(frame):
            if result.done():
                result.result()
                raise RuntimeError("speech stream closed during recording")
            frames.put(bytes(frame))
            latest = None
            while True:
                try:
                    latest = captions.get_nowait()
                except Empty:
                    break
            if latest is not None:
                db.execute("UPDATE turns SET prompt=? WHERE id=? AND status='recording'", (latest, ident))
        try:
            record(db, ident, feed)
        finally:
            frames.put(None)
        db.execute("UPDATE turns SET status='recognizing' WHERE id=? AND status='mic_stop'", (ident,))
        return result.result(timeout=25)
