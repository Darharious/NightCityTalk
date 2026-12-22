"""Developer integration check. Run with lupa installed."""
import io
import json
from array import array
import types
import base64
from pathlib import Path
import sqlite3
import sys
import tempfile
from unittest.mock import patch
from lupa import LuaRuntime

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import service


def attach(path):
    db = sqlite3.connect(path, isolation_level=None)
    db.row_factory = sqlite3.Row
    lua = LuaRuntime(unpack_returned_tuples=True)
    lua.globals().package.path = str(ROOT / "?.lua") + ";" + lua.globals().package.path
    (Path(path).parent / "traces").mkdir(exist_ok=True)
    lua.globals().modRoot = str(Path(path).parent)
    lua.execute('local open=io.open; io.open=function(p,m) if p:match("^traces/") then tracePath=modRoot.."/"..p; return open(tracePath,m) end return open(p,m) end')
    lua.globals().execute = lambda sql: db.execute(sql) and 0
    lua.globals().rows = lambda sql: lua.table_from(
        [lua.table_from(dict(r)) for r in db.execute(sql)])
    lua.globals().last = lambda *_: db.execute("SELECT last_insert_rowid()").fetchone()[0]
    lua.execute("""
      events, lines = {}, {}
      function registerForEvent(n, f) events[n] = f end
      function registerHotkey(id, label, f)
        if id=="nightcitytalk_select" then pick=f elseif id=="nightcitytalk_test_money" then giveTestMoney=f else faceTest=f end
      end
      function registerInput(_, label, f) mic = f end
      handlers, overrides = {}, {}
      function Override(class,event,f) overrides[class.."."..event]=f end
      function Observe(class,event,f) if class=="PlayerPuppet" then handlers[class.."."..event]=f; return end; if class=="gameLootBag" and event=="OnGameAttached" then bagAttached=f end; handlers[event]=f; if event=="OnDamageReceived" then damageReceived=f elseif event=="OnGameAttached" then onNpcAttach=f elseif event=="OnDetach" then onNpcDetach=f elseif event=="OnInitialize" then
        f({GetWidget=function() return {RemoveChild=function() end,SetVisible=function() end} end,
           SpawnFromLocal=function() return {SetVisible=function(_,v) lineVisible=v end,GetController=function() return {
               SetLineData=function(_,line) caption=line.text; speaker=line.speakerName end} end} end,
           OnSubCreated=function() end,GetRootWidget=function() return {SetVisible=function() end} end})
      end end
      ObserveAfter=Observe
      scnDialogLineData={new=function() return {} end}
      db = {exec=function(_,s) return execute(s) end, last_insert_rowid=last,
        nrows=function(_,s) local a=rows(s); local i=0; return function() i=i+1; return a[i] end end}
      function noop() end
      local scenes = {IsEntityInDialogue=function() return nativeBusy end,
        IsEntityInScene=function() return inScene end}
      local manager = {AreSceneInteractionsBlocked=function() return blocked end,
        SetBlockAllInteractions=function(_,v) blocked=v end}
      Game={GetInteractionManager=function() return manager end,
        GetSceneSystem=function() return {GetScriptInterface=function() return scenes end} end,
        GetPlayer=function() return {GetEntityID=noop,GetWorldTransform=noop,GetWorldPosition=function() return {x=0,y=0,z=0} end} end,
        GetCameraSystem=function() return {GetActiveCameraForward=function() return {x=0,y=1,z=0} end} end,GetTargetingSystem=function()
        return {GetLookAtObject=function() local name=target; return {GetEntityID=function() return {hash=name=="Misty" and 8 or 7} end,IsNPC=function() return true end,
          GetWorldPosition=function() return {x=2,y=0,z=0} end,GetDisplayName=function() return name end} end} end}
      function NewObject(_) return {} end
      saveFacts={}
      Game.GetQuestsSystem=function() return {
        SetFactStr=function(_,k,v) saveFacts[k]=v end,
        GetFactStr=function(_,k) return saveFacts[k] or 0 end} end
      AnimationControllerComponent={ApplyFeature=function(_,group,feat)
        if group=="nct_speech" then jawLevel=feat.direction end
      end}
      ImGuiWindowFlags={AlwaysAutoResize=1,NoTitleBar=2,NoInputs=4}
      ImGui={Begin=noop,End=noop,Text=noop,TextWrapped=function(s) table.insert(lines,s) end,
        InputText=function(label,_) if label=="Прохождение" then return slot else return prompt end end,
        Button=function(label) return label=="Отправить" and sending end}
    """)
    lua.execute((ROOT / "init.lua").read_text(encoding="utf-8"))
    lua.eval("events.onInit")()
    return db, lua


def turn(db, lua, npc, slot, prompt, provider):
    g = lua.globals()
    name = "Мисти" if "47054" in npc or npc in ("Misty","Мисти") else "Вик"
    g.target, g.slot, g.prompt, g.sending = npc, slot, name + ", " + prompt, True
    g.pick()
    g.events.onDraw()
    g.sending = False
    assert service.process_one(db, provider), list(g.lines.values())
    g.events.onUpdate(0.5)
    g.events.onDraw()
    row = db.execute("SELECT * FROM turns ORDER BY id DESC LIMIT 1").fetchone()
    if row["answer"]:
        assert row["answer"] == g.caption
    assert not g.blocked
    return row


with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as temp:
    path = Path(temp) / "db.sqlite3"
    db, lua = attach(path)
    demo = service.Demo()
    g = lua.globals()
    db.execute("INSERT OR REPLACE INTO voice_service VALUES(1,strftime('%s','now'),'ready')")
    g.events.onUpdate(1.0)
    g.events.onDraw()
    assert "Голосовой ввод готов" not in list(g.lines.values())
    g.slot, g.prompt = "V-1", ""
    g.pick()
    g.events.onDraw()
    assert "Голосовой ввод готов" in list(g.lines.values())
    db.execute("UPDATE voice_service SET stamp=0")
    g.events.onUpdate(1.1)
    g.events.onDraw()
    assert "Ожидаю голосовой сервис…" in list(g.lines.values())
    g.target, g.nativeBusy = "Viktor", True
    g.mic(True)
    g.pick()
    g.sending = True
    g.events.onDraw()
    assert not g.blocked and db.execute("SELECT COUNT(*) FROM turns").fetchone()[0] == 0
    g.nativeBusy, g.sending = False, False
    g.mic(True)
    assert g.blocked
    g.nativeBusy = True
    g.events.onUpdate(0.1)
    assert not g.blocked and db.execute("SELECT status FROM turns").fetchone()[0] == "cancelled"
    g.nativeBusy = False
    g.faceTest()
    assert g.jawLevel == 0.8
    g.events.onUpdate(2.1)
    assert g.jawLevel == 0 and not g.blocked
    for phrase in ("Меня зовут Ви.", "Привет, я Ви. А ты?", "Зови меня V"):
        assert service.introduced(phrase), phrase
    for phrase in ("Ты знаешь Ви?", "Я не Ви", "Меня зовут Ви?", "Он сказал: «Меня зовут Ви»"):
        assert not service.introduced(phrase), phrase

    def name_turn(npc, campaign, phrase, state="pending", reply=""):
        ident = db.execute("INSERT INTO turns(npc,campaign,prompt,status,answer) VALUES(?,?,?,?,?)",
                           (npc,campaign,phrase,state,reply)).lastrowid
        assert service.process_one(db,demo)
        return db.execute("SELECT answer FROM turns WHERE id=?", (ident,)).fetchone()[0]

    for _ in range(2):
        assert name_turn("npc:11:Офицер","test","Привет","action_ack","Слушаю, Ви.")=="Слушаю."
    name_turn("npc:11:Офицер","test","Меня зовут Ви.")
    for _ in range(10):
        name_turn("npc:11:Офицер","test","Как дела?")
    for npc,campaign,expected in [("npc:11:Офицер","test","Слушаю, Ви."),
                                  ("npc:12:Офицер","test","Слушаю."),
                                  ("npc:11:Офицер","other","Слушаю.")]:
        assert name_turn(npc,campaign,"Привет","action_ack","Слушаю, Ви.")==expected
    fact = "Мой позывной O'Brien"
    assert turn(db, lua, "Виктор Вектор", "A", fact, demo)["status"] == "done"
    assert fact not in turn(db, lua, "Мисти", "A", "Привет", demo)["answer"]
    db.close()
    first_log = Path(lua.globals().tracePath)
    first_bytes = first_log.read_bytes()
    db, lua = attach(path)
    assert Path(lua.globals().tracePath) != first_log and first_log.read_bytes() == first_bytes
    assert fact in turn(db, lua, "Viktor", "A", "Помнишь?", demo)["answer"]
    assert fact not in turn(db, lua, "Viktor", "B", "Привет", demo)["answer"]
    for label in ("LocKey# 47082", "LocKey#47082"):
        row = turn(db, lua, label, "A", "Привет, Вик", demo)
        assert row["npc"] == "viktor" and row["status"] == "done"
    for label in ("locKey#47054", "LocKey# 47054"):
        row = turn(db, lua, label, "A", "Привет", demo)
        assert row["npc"] == "misty" and "Привет" in row["answer"]
    service.ROOT = Path(temp)
    cloud = service.Alice("test", "unused")
    db.execute("INSERT OR REPLACE INTO speech_settings VALUES(1,'en-US')")
    english_turn=db.execute("INSERT INTO turns(npc,campaign,prompt,status) VALUES('viktor','lang','Hello','pending')").lastrowid
    with patch.object(cloud,"complete",side_effect=[{"text":"Привет"},{"text":"Hi there."}]), \
            patch.object(cloud,"reply",return_value=("Привет.","","none")) as dialogue, \
            patch.object(cloud,"speak",return_value=([], "")) as spoken, patch.object(service,"play_voice",return_value=True):
        assert service.process_one(db,cloud)
        assert dialogue.call_args.args[1]=="Привет" and spoken.call_args.args[1]=="Hi there."
        assert spoken.call_args.args[3][1]=="john"
        assert tuple(db.execute("SELECT prompt,answer,status FROM turns WHERE id=?",(english_turn,)).fetchone())==("Hello","Hi there.","done")
    db.execute("DELETE FROM speech_settings")
    cloud.language="ru-RU"
    previous = [{"prompt": "Пойдём со мной", "answer": "Иду.", "memory": "Ви позвал Вика с собой."}]
    karen_loot = "подбор #1: ДБ-4 «Игла» (Wea_Shotgun, 2.1 м)"
    for phrase, action, result, expected in (
            ("возьми на всякий случай ружье", "pickup", {"item": "1"}, "pickup:1"),
            ("ты что возьмешь его", "pickup", {"item": 1}, "pickup:1"),
            ("возьми ружье", "pickup", {"item": 0, "reply": "Оставлю здесь."}, "none"),
            ("ты видишь дробовик", "none", {"reply": "Да, вот он."}, "none")):
        with patch.object(cloud, "complete", side_effect=[{"action":action,"quote":phrase},result]):
            assert cloud.reply("npc:7:Карен Данн", phrase, [], "follow", activity=karen_loot)[2] == expected
    for index, expected in ((1, "pickup:1"), (2, "none")):
        with patch.object(cloud, "complete", side_effect=[{"action":"none"},
                {"reply":"Ладно, возьму буррито."}, {"decision":"pickup","item":index}]):
            assert cloud.reply("viktor", "бери бурито угощайся", [], "follow",
                               activity="подбор #1: Буррито XXL (Con_Edible, 2 м)")[2] == expected
    for consent, spoken, expected in ((True, "Ладно, веди.", "follow"), (False, "У меня смена.", "none")):
        with patch.object(cloud, "complete", side_effect=[
                {"action": "follow", "quote": "пойдём со мной"},
                {"reply": "Не пойду без чёткой команды.", "consent": False},
                {"reply": spoken, "consent": consent}]):
            assert cloud.reply("viktor", "Ну так пойдем со мной", []) == (spoken, "", expected)
    for spoken, verdict, expected in (("Ладно, веди.", True, "follow"),
                                      ("Сначала скажи, куда.", False, "none"),
                                      ("Ладно, веди.", "true", "none")):
        with patch.object(cloud, "complete", side_effect=[
                {"action":"follow","quote":"пойдем"}, {"reply":spoken,"memory":"Обсудили дорогу."},
                {"consent":verdict}]) as model:
            answer, memory, action = cloud.reply("viktor","Принято, ну че пойдем?",[])
            assert action == expected and spoken in model.call_args.args[0][-1]["content"]
            if type(verdict) is bool:
                assert (answer, memory) == (spoken,"Обсудили дорогу.")
            else:
                assert answer.endswith("?") and not memory
    for history in ([], previous):
        line = "Не знаю, кто там хочет гулять и наказывать, но мне свои дела надо делать. Не пойду."
        with patch.object(cloud, "complete", side_effect=[{"action":"follow","quote":"прогуляться"},
                          {"reply":line,"consent":False,"memory":""}]):
            assert cloud.reply("viktor","Хочешь прогуляться?",history)==(line,history[-1]["memory"] if history else "", "none")
    with patch.object(cloud,"complete",side_effect=[{"action":"none"},{"reply":" ","memory":"Есть заметка."}]):
        try:
            cloud.reply("viktor","Привет",[])
        except service.DialogueError as exc:
            assert "текст реплики" in service.error_detail(exc)
        else:
            raise AssertionError("an empty spoken line must not reach synthesis")
    for decision in ({"action": "none"}, {"action": "follow", "quote": "Пойдём со мной"}):
        dialogue = {"reply": "Хорошо, Ви.", "memory": "Ви спросил о здоровье.", "action": "follow"}
        with patch.object(cloud, "complete", side_effect=[decision, dialogue]) as model:
            assert cloud.reply("viktor", "Как здоровье?", previous, "wait")[2] == "none"
            intent_messages = model.call_args_list[0].args[0]
            assert len(intent_messages) == 2 and intent_messages[-1]["content"] == "Как здоровье?"
            assert len(model.call_args_list[1].args[0]) > 2
    expected_model = "gpt://test/aliceai-llm-flash"
    def fake_post(url, data, key, content_type):
        if "stt:recognize" in url:
            assert data == bytes(3200)
            return json.dumps({"result": "Привет из микрофона"}).encode()
        if "chat/completions" in url:
            body = json.loads(data)
            assert body["model"] == expected_model
            return json.dumps({"choices": [{"message": {"content": json.dumps(
                {"reply": "Привет, Ви.", "memory": "Ви зашёл.", "action": "none"})}}]}).encode()
        body = json.loads(data)
        assert url.endswith("/tts/v3/utteranceSynthesis") and content_type=="application/json"
        assert body["outputAudioSpec"]["rawAudio"]=={"audioEncoding":"LINEAR16_PCM","sampleRateHertz":"48000"}
        hints = {k:v for h in body["hints"] for k,v in h.items()}
        assert 0.9 <= hints["speed"] <= 1.2
        if hints["voice"]=="ermil":
            assert body["model"]=="general" and hints["speed"]==0.92
        else:
            assert body["model"]=="livetts"
        chunk = base64.b64encode(array("h", [1000]*2000).tobytes()).decode()
        frame = json.dumps({"result":{"audioChunk":{"data":chunk}}}).encode()
        return b"\n".join((frame,b'{"result":{"textChunk":{}}}',frame))
    testroot = Path(temp) / "bin/x64/plugins/cyber_engine_tweaks/mods/NightCityTalk"
    testroot.mkdir(parents=True, exist_ok=True)
    cloud.trace = service.CloudTrace(testroot / "cloud-trace.log", 4321, cloud.key)
    error = service.urllib.error.HTTPError("https://example.invalid",400,"fixture",{"x-request-id":"fixture-id"},
                                          io.BytesIO(b'{"error":{"message":"bad role, Api-Key unused"}}'))
    with patch.object(service,"post",side_effect=error):
        try:
            cloud.synthesize_v3("Test",("livetts","denis","invalid",1.0))
        except service.urllib.error.HTTPError:
            pass
    trace_text = (testroot / "cloud-trace.log").read_text("utf8")
    rows = [json.loads(line) for line in trace_text.splitlines()]
    assert rows[-1]["turn"]==4321 and rows[-1]["status"]==400 and rows[-1]["request_id"]=="fixture-id"
    assert "bad role" in rows[-1]["message"] and "unused" not in trace_text
    class Output:
        def __init__(self, **settings):
            assert settings["channels"] == 2 and settings["samplerate"] == 48000
        def __enter__(self): return self
        def __exit__(self, *exc): pass
        def abort(self): lua.globals().aborted = True
        def write(self, stereo):
            if lua.globals().forceScene:
                lua.globals().nativeBusy = True
                lua.globals().events.onUpdate(0.1)
                return
            lua.globals().lineVisible = False
            lua.globals().events.onUpdate(0.1)
            assert lua.globals().lineVisible
            blocks.append(stereo)
    blocks = []
    with patch.object(service, "post", fake_post), patch.object(service, "ROOT", testroot), patch.dict(
            sys.modules, sounddevice=types.SimpleNamespace(RawOutputStream=Output)):
        lua.execute("""local button,input=ImGui.Button,ImGui.InputText
          ImGui.Button=function(label) return label=="YandexGPT Lite" or label=="Сохранить модель" end
          ImGui.InputText=function(_,value) return value end
          events.onOverlayOpen(); events.onDraw(); events.onOverlayClose()
          ImGui.Button,ImGui.InputText=button,input""")
        expected_model = "gpt://test/yandexgpt-lite/latest"
        reply = turn(db, lua, "Misty", "C", "Привет", cloud)
        db.execute("DELETE FROM llm_settings")
        expected_model = "gpt://test/aliceai-llm-flash"
        assert reply["answer"] == "Привет, Ви." and lua.globals().speaker == "Misty"
        assert list(blocks[-1][:2]) == [0, 2000]
        assert service.lip_shapes("ам", "444") == "AAM"
        assert service.lip_shapes("а", "000") == "---"
        assert all(a <= b for a, b in zip(service.VOICE_GAIN, service.VOICE_GAIN[1:]))
        assert turn(db, lua, "Viktor", "C", "Привет", cloud)["status"] == "done"
        assert service.CHARACTERS["viktor"][2] == "ermil"
        lua.globals().target = "Misty"
        lua.execute("knownMisty=Game.GetTargetingSystem():GetLookAtObject(); onNpcAttach(knownMisty); Game.FindEntityByID=function(id) if id.hash==8 then return knownMisty end end")
        lua.globals().mic(True)
        lua.globals().target = "Viktor"
        def capture(conn, ident):
            conn.execute("UPDATE turns SET status='recording' WHERE id=?", (ident,))
            lua.execute("""local exec=db.exec; db.exec=function(self,q)
              if q:find("mic_early",1,true) then db.exec=exec; return 5 end
              return exec(self,q) end""")
            lua.globals().mic(False)
            assert conn.execute("SELECT status FROM turns WHERE id=?", (ident,)).fetchone()[0] == "recording"
            lua.globals().events.onUpdate(0.1)
            assert conn.execute("SELECT status FROM turns WHERE id=?", (ident,)).fetchone()[0] == "mic_stop"
            return "Мисти, привет из микрофона"
        with patch.object(cloud, "recognize", capture):
            assert service.process_one(db, cloud)
            lua.globals().events.onUpdate(0.1)
            assert lua.globals().speaker == "Ви" and lua.globals().caption == "Мисти, привет из микрофона"
            assert lua.globals().lineVisible
            assert service.process_one(db, cloud)
        lua.globals().events.onUpdate(0.5)
        assert lua.globals().speaker == "Misty"
        assert lua.globals().caption == "Привет, Ви."
        assert db.execute("SELECT prompt FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0] == "Мисти, привет из микрофона"
        lua.execute('handlers.ShowDialogLines(nil,{{id=34,speaker=Game.GetPlayer(),duration=15},{id=35,speaker=Game.GetTargetingSystem():GetLookAtObject(),duration=15}})')
        lua.globals().mic(True)
        lua.execute("""
          local aimed=Game.GetTargetingSystem():GetLookAtObject()
          assert(require("speech_gate").owns(aimed))
          handlers.ShowDialogLines(nil,{{id=33,speaker=aimed,duration=15}})
        """)
        with patch.object(cloud, "recognize", lambda conn, ident: capture(conn, ident) and "бейджи ты тут рядом"):
            assert service.process_one(db, cloud)
        lua.globals().events.onUpdate(0.1)
        assert lua.globals().speaker == "Ви" and lua.globals().caption == "бейджи ты тут рядом"
        row = db.execute("SELECT status,detail FROM turns ORDER BY id DESC LIMIT 1").fetchone()
        assert row["status"] == "pending"
        assert db.execute("SELECT npc FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0] == "viktor"
        assert service.process_one(db, cloud)
        lua.globals().events.onUpdate(0.1)
        lua.execute('assert(not require("speech_gate").owns(Game.GetTargetingSystem():GetLookAtObject())); handlers.HideDialogLine(nil,{33})')
        lua.globals().mic(True)
        lua.globals().mic(False)
        with patch.object(cloud, "recognize", side_effect=AssertionError("late microphone start")) as rec:
            assert service.process_one(db, cloud) and not rec.called
        assert "до включения" in db.execute("SELECT detail FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0]
        lua.globals().events.onUpdate(0.1)
        # Resolve final speech through the game's normal address handler.
        g = lua.globals()
        lua.execute("""
          local original = Game.GetTargetingSystem
          local function resident(id, name)
            return {GetEntityID=function() return {hash=id} end, IsNPC=function() return true end,
              GetWorldPosition=function() return {x=residentDistance or 3,y=0,z=0} end,
              GetDisplayName=function() return name end}
          end
          neighbor=resident(91,"Лутало Зване")
          twin=resident(92,"Лутало Стил")
          onNpcAttach(neighbor)
          Game.FindEntityByID=function(id)
            if id.hash==91 then return neighbor elseif id.hash==8 then return knownMisty
            elseif id.hash==92 and withTwin then return twin end
          end
          Game.GetTargetingSystem=function()
            if lookingAway then return {GetLookAtObject=noop} end
            return original()
          end
        """)
        def route(phrase, aim, rotate=False):
            g.lookingAway, g.target = aim is None, aim
            g.mic(True)
            g.mic(False)
            if rotate:
                g.lookingAway, g.target = False, "Viktor"
            ident = db.execute("SELECT max(id) FROM turns").fetchone()[0]
            db.execute("UPDATE turns SET status='address', prompt=? WHERE id=?", (phrase, ident))
            g.events.onUpdate(0.1)
            row = db.execute("SELECT npc,status FROM turns WHERE id=?", (ident,)).fetchone()
            db.execute("UPDATE turns SET status='done' WHERE id=?", (ident,))
            g.events.onUpdate(0.1)
            return tuple(row)
        lutalo = ("npc:91:Лутало Зване", "pending")
        assert route("Лутало, видишь Мисти?", "Misty") == lutalo
        assert route("Луталло, видишь Мисти?", "Misty") == lutalo
        for typo in ("Лутала", "Утало", "Лутао", "Луталов"):
            assert route(typo + ", привет", "Misty") == lutalo
        assert route("Ты идёшь?", "Misty") == lutalo
        assert route("Подожди", None, rotate=True) == lutalo
        assert route("Ты здесь?", "Misty") == ("misty", "pending")
        g.withTwin = True
        lua.execute("onNpcAttach(twin)")
        assert route("Лутала, привет", None)[1] == "error"
        g.withTwin = False
        assert route("Лутало Зване, привет", None) == lutalo
        g.residentDistance = 30
        assert route("Пойдём", None) == lutalo
        g.residentDistance = 31
        assert route("Пойдём", None)[1] == "error"
        g.lookingAway = False
        with patch.object(cloud, "speak", side_effect=RuntimeError()):
            row = turn(db, lua, "Misty", "C", "Ещё?", cloud)
        assert row["status"] == "done" and "озвучки" in row["detail"]
        g = lua.globals()
        g.target, g.sending, g.forceScene, g.prompt = "Viktor", True, True, "Вик, привет"
        g.pick()
        g.events.onDraw()
        assert g.blocked and service.process_one(db, cloud)
        assert g.aborted and not g.blocked
        assert db.execute("SELECT status FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0] == "cancelled"
        g.nativeBusy, g.forceScene, g.sending = False, False, False
    with patch.object(service, "post", side_effect=TimeoutError()):
        assert turn(db, lua, "Misty", "C", "Ты тут?", cloud)["status"] == "error"
    lua.execute("""
      pos = {x=0,y=0,z=0}
      moveMovementType={Walk=1}
      AICommandState={Executing=2,Enqueued=1,Failure=6,Interrupted=4,Cancelled=3,Success=5}
      WorldTransform={GetWorldPosition=function(_,p) return pos end}
      interactionOn=true
      local component={IsEnabled=function() return interactionOn end,Toggle=function(_,v) interactionOn=v end}
      local ai={SendCommand=function(_,c) lastCommand=c.kind; issued=c; return not reject end,
        GetCommandState=function(_,c) if c and c.completed then return 5 end; return queued and 1 or 2 end,CancelCommand=function() return true end,
        GetAIRole=function() return currentRole end, IsPlayerCompanion=function() return currentRole and currentRole.kind=="AIFollowerRole" end,
        StopExecutingCommand=function(_,c,completed)
          c.completed=completed; stoppedCommand=c
          return true
        end}
      actor={IsCrowd=function() return crowdActor==true end,IsActive=function() return true end,GetDisplayName=function() return actorName or "Viktor" end,IsNPC=function() return true end,
        GetEntityID=function() return {hash=7} end,IsAttached=function() return not detached end,
        GetWorldPosition=function() return pos end,GetWorldTransform=function() return {} end,
        GetAIControllerComponent=function() return ai end,FindComponentByName=function() return component end}
      door={GetEntityID=function() return {hash=42} end}
      Game.GetTargetingSystem=function() return {GetLookAtObject=function() return lookDoor and door or actor end} end
      seated=true
      Vector3={new=function(x,y,z) return {x=x,y=y,z=z} end}
      Game.FindEntityByID=function(id) if id.hash==7 and not detached then return actor end end
      Game.GetWorkspotSystem=function() return {IsActorInWorkspot=function() return seated end,
        HasExitNodes=function(_,npc,fast,slow,check) assert(npc==actor and check); return (slow and slowNode==true) or (fast and fastNode==true) end,
        SendSlowExitSignal=function(_,npc,_,exitNow) assert(npc==actor and exitNow); exitRequested=true end,
        SendForwardSignal=function() advanced=(advanced or 0)+1 end,
        GetExtendedInfo=function() return {exiting=exiting} end,
        SendFastExitSignal=function(_,npc,dir,stay,slow,instant,blend)
          assert(npc==actor and dir.y==1 and stay and slow and not instant and blend)
          chairRetries=(chairRetries or 0)+1
          exiting=not ignoreFast
        end,
        StopInDevice=function(_,npc)
          assert(npc==actor and issued~=beforeRise and issued.kind=="AIFollowTargetCommand")
          forced=(forced or 0)+1
          seated=false
        end} end
      originalRole={kind="patrol"}; currentRole=originalRole
      AIHumanComponent={SetCurrentRole=function(_,role) currentRole=role end}
      NewObject=function(k) return {kind=k,movementTarget={},facingTarget={},SetFollowTarget=function(_,who) assert(who) end} end
    """)
    for phrase,mode,expected in [("Ну что ты там идёшь или нет","follow","none"),
                                 ("Ты идёшь или нет?", "wait","none"),
                                 ("Ждать больше не надо","wait","follow"),
                                 ("Не жди, иди за мной","wait","follow")]:
        with patch.object(cloud,"complete",side_effect=AssertionError("unexpected cloud call")):
            answer,_,action = cloud.reply("npc:7:Лука",phrase,[{"prompt":"Что делаешь?", "answer":"Жду по заданию.", "memory":"Ждал здесь."}],mode)
            assert action == expected
            if expected == "none":
                assert answer == ("Я с тобой." if mode=="follow" else "Жду здесь, как договаривались.")
    lua.execute("actor.IsCharacterCivilian=function() return crowdActor==true end; actor.GetRecord=function() return {IsCrowd=function() return false end} end")
    def command(phrase, action, decision=None, amount=None, expect_action=True, address_name=None):
        phrase = (address_name or g.actorName or "Вик") + ", " + phrase
        g.prompt, g.sending = phrase, True
        g.pick()
        g.events.onDraw()
        g.sending = False
        def model(url, data, key, content_type):
            assert not any(word in phrase.lower() for word in ("куки", "пика")), "Test word should bypass the LLM"
            messages = json.loads(data)["messages"]
            assert messages[-1]["content"] == phrase
            if json.loads(data)["temperature"] == 0:
                assert len(messages) == 2
                content = {"action": action, "quote": phrase, "combat_scope": "duel_now" if action == "fight" else "third_party_now"}
            else:
                content = {"consent": True, "reply": "Слушаю.", "memory": "Ви обратился к Вику.", "action": "follow"}
                content.update(decision=decision, amount=amount)
                if decision == 'pickup': content['item'] = amount
            return json.dumps({"choices": [{"message": {"content": json.dumps(content)}}]}).encode()
        with patch.object(service, "post", model):
            assert service.process_one(db, cloud)
        g.events.onUpdate(0.1)
        if expect_action:
            assert service.process_one(db, demo)
            g.events.onUpdate(0.1)
        return db.execute("SELECT answer FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0]
    assert "не сражаюсь" in command("ПИКА!", "none", expect_action=False)
    assert "Если смогу" in command("КУКИ!", "none") and g.exitRequested and g.interactionOn
    g.events.onUpdate(0.6)
    assert g.lastCommand is None
    g.seated = False
    g.events.onUpdate(0.6)
    assert g.lastCommand == "AIFollowTargetCommand" and g.issued.teleport is False
    assert g.blocked
    lua.execute("lookDoor=true; pos={x=1.5,y=0,z=0}")
    g.events.onUpdate(0.6)
    assert g.blocked
    g.lookDoor = False
    g.prompt, g.sending = "Вик, как давно ты здесь живёшь?", True
    g.pick()
    g.events.onDraw()
    g.sending = False
    assert db.execute("SELECT status FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0] == "pending"
    lua.execute("""
      guards=0; policeGuards=0
      Game.GetReactionSystem=function() return {UnmarkDespawnCandidate=function(_,id)
        assert(id.hash==7); guards=guards+1 end} end
      Game.GetScriptableSystemsContainer=function() return {Get=function(_,name)
        assert(name=="PreventionSystem"); return {TrySetNPCMarkedForDespawnAI=function(_,id,flag)
          assert(id.hash==7 and flag==false); policeGuards=policeGuards+1; return true end} end} end
    """)
    g.events.onUpdate(1.1)
    assert g.guards == 1 and g.policeGuards == 1
    g.onNpcDetach(g.actor)
    assert db.execute("SELECT status FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0] == "cancelled"
    g.detached = True
    for _ in range(24):
        g.events.onUpdate(0.5)
    assert not g.blocked
    g.detached = False
    lua.execute("priorCommand=issued; currentRole=originalRole; interactionOn=true; onNpcAttach(actor)")
    g.events.onUpdate(0.6)
    assert lua.eval("issued==priorCommand")
    g.events.onUpdate(0.6)
    assert not g.blocked and g.interactionOn and lua.eval('issued==priorCommand and require("companion").mode()=="inactive"')
    for _ in range(10):
        g.events.onUpdate(0.5)
    assert lua.eval('require("companion").mode()=="follow" and issued~=priorCommand')
    command("Снова пойдём вместе", "follow")
    g.events.onUpdate(0.6)
    assert g.blocked and g.interactionOn and lua.eval("issued~=priorCommand and stoppedCommand~=priorCommand")
    fact = "nightcitytalk_companion_snapshot"
    following = g.saveFacts[fact]
    command("Подожди здесь", "wait")
    waiting = g.saveFacts[fact]
    assert following and waiting and following != waiting
    command("Вернись к работе", "home")
    assert g.saveFacts[fact] == 0
    g.actorName = "Абдул Сони"
    command("Идём", "follow")
    named = g.saveFacts[fact]
    assert db.execute("SELECT profile FROM companion_snapshots WHERE id=?", (named,)).fetchone()[0] == "npc:7:Абдул Сони"
    lua.execute("""local button=ImGui.Button
      ImGui.Button=function(label) return label=="Принудительно отпустить спутника" end
      events.onOverlayOpen(); events.onDraw(); events.onOverlayClose()
      ImGui.Button=button""")
    assert g.saveFacts[fact]==0 and lua.eval('require("companion").mode()')=="inactive"
    g.actorName = "Житель Найт-Сити"
    for snapshot, expected in [(named, "follow"), (waiting, "wait"), (0, "inactive"), (following, "follow")]:
        g.handlers["PlayerPuppet.OnDetach"]()
        lua.execute("currentRole=originalRole; interactionOn=true; blocked=false")
        g.saveFacts[fact] = snapshot
        g.handlers["PlayerPuppet.OnGameAttached"]()
        g.events.onUpdate(3)
        assert lua.eval('require("companion").mode()') == "inactive"
        g.onNpcAttach(g.actor)
        g.events.onUpdate(2)
        g.events.onUpdate(2)
        assert lua.eval('require("companion").mode()') == expected
        if snapshot == named:
            g.prompt, g.sending = "Абдул, ты тут?", True
            g.pick()
            g.events.onDraw()
            g.sending = False
            row = db.execute("SELECT npc FROM turns ORDER BY id DESC LIMIT 1").fetchone()
            assert row[0] == "npc:7:Абдул Сони"
            db.execute("UPDATE turns SET status='done' WHERE id=(SELECT MAX(id) FROM turns)")
            g.events.onUpdate(0.1)
            g.actorName = None
    g.lookDoor = False
    lua.execute("pos={x=12,y=0,z=0}")
    g.inScene = True
    g.events.onUpdate(0.6)
    assert g.interactionOn and not g.blocked and lua.eval('require("companion").mode()=="inactive"')
    lua.execute("""
      local mod=require("companion")
      local rules=require("interactions")
      local oldPlayerPuppet=PlayerPuppet
      PlayerPuppet={GetSceneTier=function() return 1 end}
      nativeBusy=false
      assert(not rules.questReason(actor,true))
      PlayerPuppet.GetSceneTier=function() return 2 end
      for _,profile in ipairs({"viktor","misty"}) do
        assert(not rules.questReason(actor,profile))
        nativeBusy=true
        assert(rules.questReason(actor,profile):find("диалог"))
        nativeBusy=false
      end
      assert(rules.questReason(actor,true):find("сценой"))
      assert(rules.questReason(actor):find("сценой"))
      nativeBusy=true
      assert(rules.questReason(actor,true):find("диалог"))
      nativeBusy=false
      PlayerPuppet.GetSceneTier=function() return 3 end
      assert(rules.questReason(actor,true):find("сценой"))
      PlayerPuppet=oldPlayerPuppet
      assert(mod.act("follow",actor:GetEntityID()):find("сценой"))
      assert(require("interactions").addTestMoney(actor):find("сценой"))
      inScene=false
      actor.m_markAsQuest=true
      actor:GetAIControllerComponent().IsCommandActive=function(_,name) return name=="AIPatrolCommand" end
      assert(mod.act("follow",actor:GetEntityID()):find("задания"))
      actor:GetAIControllerComponent().IsCommandActive=function() return false end
    """)
    command("Снова пойдём", "follow")
    g.actor.m_markAsQuest = False
    assert "подожду" in command("Я за машиной, побудь тут минутку", "wait")
    assert g.lastCommand == "AIHoldPositionCommand" and g.issued.duration == -1
    g.hold = g.issued
    for _ in range(24):
        g.events.onUpdate(0.5)
    assert g.blocked and lua.eval("issued == hold")
    assert "ожидание" in command("Снова за мной", "follow")
    assert g.lastCommand == "AIHoldPositionCommand" and g.hold.completed
    g.events.onUpdate(0.6)
    assert g.lastCommand == "AIFollowTargetCommand"
    g.follow = g.issued
    assert "к своим делам" in command("Вернись к работе", "home")
    assert lua.eval("issued == follow and stoppedCommand == follow") and g.interactionOn
    lua.execute("pos={x=1.5,y=0,z=0}")
    g.events.onUpdate(0.6)
    assert g.interactionOn and not g.blocked
    command("Пойдём", "follow")
    g.queued = True
    assert "Пытаюсь остановиться" in command("Подожди", "wait")
    g.queuedHold = g.issued
    assert "Пока не получается остановиться" in command("Снова за мной", "follow")
    for _ in range(10):
        g.events.onUpdate(0.5)
    assert lua.eval('issued==queuedHold and require("companion").mode()=="inactive"')
    assert not g.blocked and g.saveFacts[fact] == 0
    g.queued = False
    command("Пойдём", "follow")
    lua.execute("pos={x=12,y=0,z=0}")
    command("Подожди", "wait")
    g.hold = g.issued
    command("Вернись к работе", "home")
    assert lua.eval("issued == hold and stoppedCommand == hold") and g.interactionOn
    g.returnCommand = g.issued
    g.onNpcDetach(g.actor)
    for detached in (True, False):
        g.detached = detached
        g.events.onUpdate(0.6)
        assert not g.blocked and g.interactionOn and lua.eval("issued == returnCommand")
    command("Пойдём", "follow")
    command("Подожди", "wait")
    g.hold = g.issued
    for detached in (True, False, True, False):
        g.detached = detached
        if not detached:
            g.interactionOn = True  # newly streamed component
        g.events.onUpdate(0.6)
        assert not g.blocked and lua.eval("issued == hold")
    g.seated = True
    g.beforeRise = g.issued
    g.exiting = True
    g.slowNode = True
    g.fastNode = True
    assert "Заканчиваю" in command("Можешь пойти за мной, Вик?", "follow")
    assert g.chairRetries == 1
    for _ in range(16):
        g.events.onUpdate(0.5)
    assert g.chairRetries == 1 and lua.eval("issued == beforeRise")
    g.exiting = False
    g.events.onUpdate(0.2)
    assert lua.eval("issued == beforeRise")
    g.events.onUpdate(0.7)
    assert g.seated and g.blocked and lua.eval("issued ~= beforeRise") and g.lastCommand == "AIFollowTargetCommand"
    assert g.forced is None
    command("Вернись к работе", "home")
    g.beforeRise = g.issued
    g.fastNode = False
    g.slowNode = False
    g.actorName = "Торговец"
    lua.execute('actor.GetResolvedGenderName=function() return {value="Female"} end; actor.GetCurrentWorkspotTags=function() return {{value="Sitting"}} end')
    lua.execute("""
      actor.IsCharacterPolice=function() return true end
      actor.GetAffiliation=function() return "NCPD" end
      actor.GetNPCRarity=function() return "Elite" end
      actor.GetStanceStateFromBlackboard=function() return "Crouch" end
      actor.GetHighLevelStateFromBlackboard=function() return "Fear" end
      actor.GetStimReactionComponent=function() return {GetReactionBehaviorName=function() return reaction or "Ignore" end} end
      GameObject={GetActiveWeapon=function() return {GetItemID=function() return "Пистолет" end} end}
      ItemID={GetTDBID=function(id) return id end}
      TweakDBInterface={GetItemRecord=function(id) return {DisplayName=function() return id end} end}
      GetLocalizedTextByKey=function(id) return id end
      TweakDBID={new=function(id) return id end}
      Game.GetTransactionSystem=function() return {GetItemInSlot=function(_,_,slot)
        if slot=="AttachmentSlots.Torso" then return {GetItemID=function() return "Куртка" end} end
      end} end
      local player=Game.GetPlayer()
      player.GetEntityID=function() return {hash=10} end
      Game.GetPlayer=function() return player end
      TargetSearchQuery={new=function() return {} end}
      TargetingSet={Complete=1}
      TS_TargetPartInfo={GetComponent=function(part) return part end}
      local targeting=Game.GetTargetingSystem()
      targeting.GetTargetParts=function(_,owner,query)
        if owner~=actor then return true,{} end
        assert(query.maxDistance==30)
        return true,{{GetEntity=function() return knownMisty end}}
      end
      Game.GetTargetingSystem=function() return targeting end
    """)
    lua.execute("""
      Game.GetTimeSystem=function() return {GetGameTime=function() return 1 end} end
      GameTime={Hours=function() return 23 end,Minutes=function() return 7 end}
      Game.GetWeatherSystem=function() return {GetWeatherState=function() return {name={value="24h_weather_sunny"}} end} end
    """)
    lua.execute('handlers.SendJumpToAnimEnt(nil,actor,{value="test_boxing_idle"})')
    command("Пойдём", "follow")
    context = db.execute("SELECT npc_gender,npc_activity FROM turns ORDER BY id DESC LIMIT 1").fetchone()
    assert "Уровень полицейского розыска собеседника неизвестен" in context[1]
    assert "23:07, ночь" in context[1] and "ясная ночь" in context[1] and "weather_sunny" not in context[1]
    assert "test_boxing_idle" in context[1]
    assert all(fact in context[1] for fact in ("Пригнулся","Испуган","Куртка","Пистолет","Рядом: Misty"))
    # Exercise the actual CET update, SQLite worker and subtitle path.
    lua.execute("""
      local comp=require("companion")
      oldWorldTarget,oldWorldUpdate=comp.target,comp.update
      comp.target=function() return actor end
      comp.update=function() end
      local player=Game.GetPlayer()
      oldHeat,oldCombat=player.GetPreventionSystem,player.IsInCombat
      stars,worldCombat=0,false
      player.GetPreventionSystem=function() return {GetHeatStage=function() return stars end} end
      player.IsInCombat=function() return worldCombat end
    """)
    def advance_world(seconds):
        for _ in range(seconds*4):
            g.events.onUpdate(0.25)
    def world_count():
        return db.execute("SELECT COUNT(*) FROM turns WHERE status='world_event'").fetchone()[0]
    advance_world(2)
    assert world_count()==0
    lua.execute('handlers.ShowDialogLines(nil,{{id=91,speaker=Game.GetPlayer(),duration=30},{id=92,speaker=actor,duration=30}})')
    g.stars,g.worldCombat=2,True
    advance_world(2)
    event = db.execute("SELECT * FROM turns WHERE status='world_event'").fetchone()
    assert event and event["prompt"]=="" and "с 0 до 2" in event["detail"] and "вступил в бой" in event["detail"]
    with (patch.object(cloud,"complete",return_value={"reply":"Похоже, нас ищут!","action":"fight"}) as llm,
          patch.object(cloud,"speak",return_value=(b"", 16000)),
          patch.object(service,"play_voice",return_value=True)):
        assert service.process_one(db,cloud)
        assert llm.call_count==1 and event["detail"] in llm.call_args.args[0][-1]["content"]
    g.events.onUpdate(0.25)
    assert g.caption=="Похоже, нас ищут!"
    advance_world(6)
    assert world_count()==0
    g.stars,g.worldCombat=0,False
    advance_world(2)
    event=db.execute("SELECT * FROM turns WHERE status='world_event'").fetchone()
    assert event and "с 2 до 0" in event["detail"] and "вышел из боя" in event["detail"]
    assert service.process_one(db,demo)
    g.events.onUpdate(0.25)
    lua.execute("""
      local comp=require("companion")
      savedPathRead,savedPathAck=comp.pathEvent,comp.pathEventSubmitted
      comp.pathEvent=function() return testPathEvent end
      comp.pathEventSubmitted=function(event) assert(event==testPathEvent); testPathEvent=nil end
    """)
    for event_name, instruction, reply in (
        ("path_blocked","подождёшь здесь","Дальше не пройду. Дождусь тебя у лестницы."),
        ("path_reunited","как у него всё прошло","Ну как ты там?")):
        g.testPathEvent=event_name
        advance_world(8)
        row=db.execute("SELECT id,detail FROM turns WHERE status='world_event'").fetchone()
        assert row and row["detail"]==event_name and g.testPathEvent is None
        with (patch.object(cloud,"complete",return_value={"reply":reply}) as llm,
              patch.object(cloud,"speak",return_value=(b"",16000)),
              patch.object(service,"play_voice",return_value=True)):
            assert service.process_one(db,cloud)
            assert instruction in llm.call_args.args[0][0]["content"]
        g.events.onUpdate(0.25)
        assert g.caption==reply
        advance_world(6)
        assert world_count()==0
    lua.execute('local c=require("companion"); c.pathEvent,c.pathEventSubmitted=savedPathRead,savedPathAck')
    lua.execute("""
      local player=Game.GetPlayer()
      player.GetPreventionSystem,player.IsInCombat=oldHeat,oldCombat
      local comp=require("companion")
      comp.target,comp.update=oldWorldTarget,oldWorldUpdate
    """)
    base = ("livetts", "denis", "casual", 1.0)
    assert service.delivery_profile(base, context[1]) == ("испуг", ("livetts", "denis", "casual", 1.2))
    assert service.delivery_profile(base, "Подача реплики: боевое напряжение")[1] == ("livetts", "denis", "formal", 1.16)
    for mood, base_speed, requested, sent in (("ослабленно", 1, 0.82, 0.9), ("боевое напряжение", 1.04, 1.206, 1.2)):
        record = {}
        _, profile = service.delivery_profile(("livetts", "sergey", "", base_speed), "Подача реплики: " + mood,
                                              lambda event, **fields: record.update(fields))
        assert profile[3] == record["speed"] == sent and record["requested_speed"] == requested
    assert service.delivery_profile(base, "Подача реплики: спокойно")[1] == base
    assert context[0] == "Female" and "Sitting" in context[1]
    with patch.object(cloud, "complete", side_effect=[{"action":"none"}, {"reply":"Сижу.","memory":"Ви заходил."}]) as llm:
        cloud.reply("npc:7:Торговец", "Что делаешь?", [], "inactive", *context)
        instructions = llm.call_args_list[-1].args[0][0]["content"]
        assert "Действие собеседника сейчас:" in instructions and "сидишь" in instructions
        assert all(x in instructions for x in ("женский","Sitting","Организация или группировка: NCPD","Полицейский","Игровой ранг: Elite"))
        assert all(not service.PLAYER_NAME.search(msg["content"])
                   for call in llm.call_args_list for msg in call.args[0])
    lua.execute("""
      local orig=actor.GetDisplayName
      actor.GetDisplayName=function() return "" end
      actor.GetTweakDBFullDisplayName=function() return "Оу Сун" end
      restoreIdentity=function() actor.GetDisplayName=orig; actor.GetTweakDBFullDisplayName=nil end
    """)
    command("Кто ты?", "none", expect_action=False)
    assert db.execute("SELECT npc FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0].endswith(":Оу Сун")
    lua.execute("restoreIdentity()")
    assert "Манера общения:" not in context[1]
    lua.execute("""
      local oldJournal,oldText=Game.GetJournalManager,GetLocalizedText
      local oldContext,oldFilter=JournalRequestContext,JournalRequestStateFilter
      actor.GetAffiliation=function() return "MaelstromAndroid" end
      actor.GetBounty=function() return {m_transgressions={},m_moneyAmount=250} end
      actor.GetPuppetPS=function() return {GetTransgressions=function() return {11,12,11} end} end
      TweakDBInterface.GetTransgressionRecord=function(id)
        return {LocalizedDescription=function() return id==11 and "LocKey#101" or "LocKey#102" end}
      end
      JournalRequestContext={new=function() return {} end}; JournalRequestStateFilter=JournalRequestContext
      local category,group={},{}
      local entry={GetId=function() return "maelstrom" end,GetTitle=function() return "Мальстрём" end}
      local desc={GetTextContent=function() return "LocKey#100" end}
      GetLocalizedText=function(v) return ({["LocKey#100"]="Описание из журнала.",["LocKey#101"]="Угон",["LocKey#102"]="Вымогательство"})[v] or v end
      Game.GetJournalManager=function() return {
        GetCodexCategories=function(_,ctx) assert(ctx.stateFilter.active);return {category} end,
        GetChildren=function(_,e,f) assert(f.active);return ({[category]={group},[group]={entry},[entry]={desc}})[e] end} end
      local player=Game.GetPlayer()
      player.GetPreventionSystem=function() return {GetHeatStage=function() return 'EPreventionHeatStage : Heat_3 (3)' end,GetCurrentDistrict=function() return {GetDistrictID=function() return 77 end} end} end
      TweakDBInterface.GetDistrictRecord=function(id) assert(id==77);return {EnumName=function() return "Northside" end,
        GetGangsCount=function() return 1 end,GetGangsItem=function() return {EnumName=function() return "Maelstrom" end} end} end
      restoreGang=function() Game.GetJournalManager=oldJournal;GetLocalizedText=oldText;JournalRequestContext=oldContext
        actor.GetBounty=nil;actor.GetPuppetPS=nil;TweakDBInterface.GetTransgressionRecord=nil
        JournalRequestStateFilter=oldFilter;player.GetPreventionSystem=nil;TweakDBInterface.GetDistrictRecord=nil
        actor.GetAffiliation=function() return "NCPD" end end
    """)
    command("Кто вы?", "none", expect_action=False)
    activity = db.execute("SELECT npc_activity FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0]
    with patch.object(cloud, "complete", side_effect=[{"action":"none"}, {"reply":"Чего тебе?","memory":""}]) as llm:
        cloud.reply("npc:7:Торговец","Кто вы?",[],activity=activity)
        system = llm.call_args.args[0][0]["content"]
        assert "Обвинения в полицейском досье собеседника: Угон; Вымогательство" in system
        assert "Полицейский розыск собеседника: 3/5" in system
        assert system.count("Угон") == 1 and "250 евродолларов" in system
        assert all(x in system for x in ("Говори отрывисто и жёстко","Northside","Группировки на карте района: Maelstrom",
                                         "Из игровой базы о группировке: Описание из журнала.","Манера общения:","Испуган"))
    for heat in (0,5):
        lua.execute("Game.GetPlayer().GetPreventionSystem=function() return {GetHeatStage=function() return " + str(heat) + " end} end")
        command("Сколько звёзд?", "none", expect_action=False)
        activity = db.execute("SELECT npc_activity FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0]
        assert f"Полицейский розыск собеседника: {heat}/5" in activity
    lua.execute("restoreGang()")
    lua.execute("""
      savedHighState = actor.GetHighLevelStateFromBlackboard
      savedTracker = actor.GetTargetTrackerComponent
      actor.GetHighLevelStateFromBlackboard = function() return "Combat" end
      actor.GetTargetTrackerComponent = function() return {GetTopHostileThreat=function()
        return mockThreat ~= nil, {entity=mockThreat} end} end
    """)
    for target, expected in [("Game.GetPlayer()", "твой противник — собеседник"),
                             ("knownMisty", "твоя текущая цель — другой участник"),
                             ("nil", "противник пока неизвестен")]:
        lua.execute("mockThreat = " + target)
        command("Что происходит?", "none", expect_action=False)
        activity = db.execute("SELECT npc_activity FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0]
        assert "Ты сейчас в бою: " + expected in activity and "Подача реплики: боевое напряжение" in activity
    lua.execute("actor.GetHighLevelStateFromBlackboard=savedHighState; actor.GetTargetTrackerComponent=savedTracker")

    for gender in ("Female","Male"):
        profile = service.voice_profile(db,"voice-test","npc:7:Торговец",gender)
        assert (profile[1],profile[2]) in service.LIVE_VOICES[gender]
        assert service.voice_profile(db,"voice-test","npc:7:Новое имя","Unknown")==profile
        with patch.object(service,"post",side_effect=fake_post):
            samples,_=cloud.speak("npc:7:Торговец","Привет.",123,profile)
            assert len(samples)==4000
    with patch.object(service,"post",side_effect=[b'{"result":{"audioChunk":null}}', bytes(400)]) as calls:
        samples,_ = cloud.speak("npc:7:Торговец","Привет.",123,("livetts","denis","casual",1.04))
        assert len(samples)==200 and "v1" in cloud.voice_status
        assert b"voice=zahar" in calls.call_args.args[1] and b"speed=1.04" in calls.call_args.args[1]
    with patch.object(service,"post",side_effect=[b'{"error":{"code":3}}', b""]):
        try:
            cloud.speak("npc:7:Торговец","Привет.",123,profile)
        except service.SynthesisError as exc:
            assert "v3" in str(exc) and "v1" in str(exc) and "3" in str(exc)
        else:
            raise AssertionError("both synthesis attempts failed")
    for _ in range(10):
        g.events.onUpdate(0.5)
    assert g.advanced == 1 and lua.eval("issued == beforeRise")
    g.slowNode = True
    g.events.onUpdate(2.1)
    assert lua.eval("issued == beforeRise")
    g.exiting = True
    g.events.onUpdate(0.2)
    g.exiting = False
    g.events.onUpdate(0.6)
    g.events.onUpdate(0.3)
    assert lua.eval("issued ~= beforeRise") and g.lastCommand == "AIFollowTargetCommand"
    g.seated = False
    command("Вернись к работе", "home")
    assert db.execute("SELECT npc FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0] == "npc:7:Торговец"
    with patch.object(cloud, "complete", side_effect=[{"action":"follow","quote":"Пойдём"}, {"reply":"Я занят.","memory":"Ви заходил.","consent":False}]):
        assert cloud.reply("npc:7:Торговец", "Пойдём", [])[2] == "none"
    command("Иди за мной", "follow")
    g.reaction = "gamedataOutput : Flee (1)"
    g.events.onUpdate(0.6)
    assert lua.eval('require("companion").mode(actor)=="follow"')
    lua.execute("""
      local mark=overrides["ReactionSystem.MarkDespawnCandidate"]
      local police=overrides["PreventionSystem.TrySetNPCMarkedForDespawnAI"]
      local function original() return "original" end
      assert(mark({},actor:GetEntityID(),original)==nil)
      assert(mark({},{hash=1221},original)=="original")
      assert(police({},actor:GetEntityID(),true,original)==false)
      assert(police({},actor:GetEntityID(),false,function(id,mark,...)
        assert(id.hash==actor:GetEntityID().hash and mark==false and select("#",...)==0)
        return "original"
      end)=="original")
      local crowd=overrides["ReactionManagerComponent.OnCrowdReaction"]
      local trigger=overrides["ReactionManagerComponent.TriggerBehaviorReaction"]
      local self={GetOwner=function() return actor end}
      local other={GetOwner=function() return Game.GetPlayer() end}
      local function original() return "original" end
      assert(crowd(self,{},original)==false and crowd(other,{},original)=="original")
      assert(trigger(self,{reactionBehavior="Panic"},{},{},original)==nil)
      assert(trigger(self,{reactionBehavior="Combat"},{},{},original)=="original")
    """)
    command("Вернись к работе", "home")
    assert lua.eval('overrides["ReactionSystem.MarkDespawnCandidate"]({},actor:GetEntityID(),function() return true end)')
    assert lua.eval('overrides["ReactionManagerComponent.OnCrowdReaction"]({GetOwner=function() return actor end},{},function() return true end)')
    assert "Сейчас не могу" in command("Иди за мной", "follow")
    assert "убегает" in db.execute("SELECT npc_activity FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0]
    g.reaction = None
    g.seated, g.fastNode, g.slowNode, g.ignoreFast = True, True, True, True
    g.exitRequested = False
    command("Пойдём", "follow")
    assert not g.exitRequested
    for _ in range(13):
        g.events.onUpdate(0.5)
    assert g.exitRequested
    g.seated = False
    g.events.onUpdate(0.5)
    command("Возвращайся", "home")
    lua.execute("""seated=true; slowNode=true; fastNode=false; exiting=false
      local old=Game.GetWorkspotSystem
      local ws=old(); slowStops=0
      ws.StopNpcInWorkspot=function(_,n) assert(n==actor); slowStops=slowStops+1; seated=false end
      Game.GetWorkspotSystem=function() return ws end
      restoreWorkspot=function() Game.GetWorkspotSystem=old end""")
    command("Пойдём", "follow")
    for _ in range(28):
        g.events.onUpdate(0.5)
    assert g.slowStops == 1 and g.lastCommand == "AIFollowTargetCommand"
    command("Возвращайся", "home")
    lua.execute("restoreWorkspot()")
    g.reject = True
    assert "Не получилось" in command("Иди за мной", "follow") and g.interactionOn
    g.reject = False
    lua.execute("""
      wallet,cash,transfers=10,120,0
      local player=Game.GetPlayer()
      player.IsPlayer=function() return true end
      actor.IsActive=function() return true end
      actor.IsAggressive=function() return capable end
      actor.GetHighLevelStateFromBlackboard=function() return fighting and "Combat" or "Relaxed" end
      local agent={GetAttitudeTowards=function() return 0 end,SetAttitudeTowards=noop}
      EAIAttitude={AIA_Hostile=1}
      actor.GetAttitudeAgent=function() return agent end
      player.GetAttitudeAgent=actor.GetAttitudeAgent
      foe={GetEntityID=function() return {hash=77} end,IsActive=actor.IsActive,IsNPC=actor.IsNPC,
           GetWorldPosition=actor.GetWorldPosition,GetAttitudeAgent=actor.GetAttitudeAgent}
      actor.GetTargetTrackerComponent=function() return {AddThreat=function(_,target) victim=target; fighting=true end} end
      TargetTrackingExtension={IsThreatInThreatList=function(_,target) return target==victim end}
      local gun={GetID=function() return "gun" end,GetItemID=function() return "gun" end}
      RPGManager={GetItemType=function(id) if id=="gun" then return "Wea_Handgun" end end}
      MarketSystem={Money=function() return "money" end}
      Game.GetTransactionSystem=function() return {
        GetItemList=function() return true,{gun} end,
        GetItemQuantity=function(_,owner,id)
          if id=="gun" then return 1 end
          return owner==player and wallet or cash
        end,
        GiveItem=function(_,owner,id,n) assert(owner==actor and id=="money" and n==5); cash=cash+n; return true end,
        TransferItem=function(_,owner,dest,id,n)
          assert(owner==actor and dest==player and id=="money" and n<=cash)
          cash,wallet,transfers=cash-n,wallet+n,transfers+1
          return true
        end,
        GetItemInSlot=function(_,owner,slot)
          if owner==actor and slot=="AttachmentSlots.WeaponRight" and issued.kind=="AIEquipCommand" then return gun end
        end
      } end
      function hit(target, damage)
        damageReceived(player,{totalDamageReceived=damage,hitEvent={attackData={GetInstigator=function() return target end}}})
      end
    """)
    g.cash = 0
    g.lookDoor = True
    g.giveTestMoney()
    assert g.cash == 0
    g.lookDoor = False
    g.giveTestMoney()
    assert (g.cash,g.wallet)==(5,10)
    assert "5 евродолларов" in command("Дай пять", "pay", "pay", 5)
    assert (g.cash,g.wallet)==(0,15)
    g.cash,g.wallet,g.transfers = 120,10,0
    assert "50 евродолларов" in command("Дай пятьдесят", "pay", "pay", 50)
    assert (g.cash,g.wallet,g.transfers)==(70,60,1)
    assert "столько нет" in command("Дай сто", "pay", "pay", 100)
    assert g.transfers==1
    lua.execute("""
      local base=Game.GetTransactionSystem()
      local record=ItemID.GetTDBID
      ItemID.GetTDBID=function(id) if id=="cash-stack" then return "money" end return record(id) end
      local count,move=base.GetItemQuantity,base.TransferItem
      base.GetItemList=function() return true,{{GetID=function() return "cash-stack" end},{GetID=function() return "gun" end}} end
      base.GetItemQuantity=function(self,owner,id)
        if owner==actor and id=="money" then return 0 end
        return count(self,owner,id)
      end
      base.TransferItem=function(self,source,dest,id,n)
        assert(id=="cash-stack")
        return move(self,source,dest,"money",n)
      end
      Game.GetTransactionSystem=function() return base end
    """)
    assert "10 евродолларов" in command("Дай десять", "pay", "pay", 10)
    assert (g.cash,g.wallet,g.transfers)==(60,70,2)
    assert [r[0] for r in db.execute("SELECT amount FROM payment_receipts ORDER BY turn")]==[5,50,10]
    for intent,context,expected in [
        ("pay","Личные евродоллары: 0","нет евродолларов"),
        ("payment_status","Последний подтверждённый перевод Ви: 10","10 евродолларов"),
        ("payment_status","Последний подтверждённый перевод Ви: 0","Подтверждённого перевода тебе у меня нет"),
        ("none","Личные евродоллары: 0","Подтверждённого перевода тебе у меня нет"),
    ]:
        phrase = "Вот и всё, давай переводи"
        model_reply = [{"action":intent,"quote":phrase},{"reply":"Перевожу двадцать евродолларов.","memory":"Деньги переведены.","decision":"pay","amount":20}]
        with patch.object(cloud,"complete",side_effect=model_reply):
            answer,memory,action = cloud.reply("npc:7:Торговец",phrase,[],activity=context)
        assert expected in answer and action=="none" and "переведены" not in memory

    # Feed the same subtitle callbacks as the HUD; a second speaker stays independent.
    lua.execute("""
      local gate=require("speech_gate")
      gate.reset()
      local c={IsEnabled=function() return voiceEnabled end,Toggle=function(_,v) voiceEnabled=v end}
      actor.FindComponentByType=function(_,kind) assert(kind=="scnVoicesetComponent"); return c end
      voiceEnabled=true
      handlers.ShowDialogLines(nil,{{id=11,speaker=actor,duration=3},{id=12,speaker=foe,duration=8}})
      assert(gate.busy(actor) and gate.busy(foe))
      handlers.HideDialogLine(nil,{11})
      assert(not gate.busy(actor) and gate.busy(foe))
      gate.hold(actor)
      assert(not voiceEnabled)
      local hook=overrides["ChatterHelper.PlayVoiceOver"]
      local calls=0
      local function original(npc,line) assert(line=="hello"); calls=calls+1 end
      hook(actor,"hello",original); hook(foe,"hello",original); assert(calls==1)
      gate.release(); hook(actor,"hello",original)
      assert(voiceEnabled and calls==2)
      voiceEnabled=false; gate.hold(actor); gate.release(); assert(not voiceEnabled)
      voiceEnabled=true
      gate.tick(9); assert(not gate.busy(foe))
      actor.GetResolvedGenderName=function() return {value="None"} end
      actor.GetCurrentAppearanceName=function() return {value="service__sexworker_wa_doll_02"} end
    """)
    assert "Оружие в руке" in command("Достань оружие", "draw", "draw")
    assert db.execute("SELECT npc_gender FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0]=="Female"
    lua.execute('actor.GetCurrentAppearanceName=function() return {value="service__vendor_ma_vendor_caribbean_02"} end')
    g.capable = True
    assert "Держись" in command("Давай подерёмся", "fight", "fight")
    assert db.execute("SELECT npc_gender FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0]=="Male"
    lua.execute("assert(victim==Game.GetPlayer()); fighting=false; victim=nil")
    # Combat survives cancellation, changed display name and return to Relaxed.
    db.execute("UPDATE turns SET status='cancelled' WHERE id=(SELECT MAX(id) FROM turns)")
    g.actorName = "Юрий Дмитриев"
    lua.execute("hit(actor,10); damageReceived(actor,{totalDamageReceived=2,hitEvent={attackData={GetInstigator=Game.GetPlayer}}})")
    for mode in ("follow","wait"):
        command("Пойдём", "follow")
        activity = db.execute("SELECT npc_activity FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0]
        assert all(fact in activity for fact in ("вступил в бой именно с Ви","Ты нанёс Ви урон","Ви нанёс тебе урон"))
        if mode=="wait":
            command("Подожди", "wait")
        lua.execute("hit(actor,10); hit(foe,0); assert(victim==nil)")
        g.capable = False
        lua.execute("""
          local previous=GameObject.GetActiveWeapon
          local originalType=RPGManager.GetItemType
          local originalTracker=actor.GetTargetTrackerComponent
          GameObject.GetActiveWeapon=function() return {GetItemID=function() return "katana" end} end
          RPGManager.GetItemType=function(id) if id=="katana" then return "Wea_Katana" end;return originalType(id) end
          actor.GetTargetTrackerComponent=function() return {} end
          assert(not require("interactions").canFight(actor) and require("interactions").canTryDefense(actor))
          local prior=issued
          hit(foe,10)
          assert(not victim and issued==prior and not require("companion").isDefending(actor))
          actor.GetTargetTrackerComponent=originalTracker
          RPGManager.GetItemType=originalType
          GameObject.GetActiveWeapon=previous
        """)
        g.capable = True
        lua.execute("hit(foe,10); assert(victim==foe and lastCommand=='AIEquipCommand')")
        g.events.onUpdate(0.6)
        g.fighting = False
        g.events.onUpdate(0.6)
        assert g.lastCommand == ("AIFollowTargetCommand" if mode=="follow" else "AIHoldPositionCommand")
        lua.execute("""
          local previous=GameObject.GetActiveWeapon
          local originalTS=Game.GetTransactionSystem
          local gun={GetItemID=function() return "gun" end,GetEntityID=function() return {hash=42} end}
          local active=gun
          local removed=0
          local ts=setmetatable({}, {__index=originalTS()})
          ts.GetItemInSlot=function() return active end
          ts.RemoveItemFromSlot=function(_,owner,slot,destroy)
            assert(owner==actor and slot=="AttachmentSlots.WeaponRight" and destroy)
            removed=removed+1
            active=nil
            return true
          end
          Game.GetTransactionSystem=function() return ts end
          Game.GetPlayer().IsInCombat=function() return false end
          GameObject.GetActiveWeapon=function() return active end
          events.onUpdate(0.6); events.onUpdate(0.6)
          assert(lastCommand=="AIUnequipCommand" and issued.slotId=="AttachmentSlots.WeaponRight")
          local requested=issued
          events.onUpdate(0.6)
          assert(issued==requested and removed==0)
          for i=1,16 do events.onUpdate(0.6) end
          assert(removed==1 and not active)
          Game.GetTransactionSystem=originalTS
          GameObject.GetActiveWeapon=previous
        """)
        command("Возвращайся", "home")
        lua.execute("victim=nil; hit(foe,10); assert(victim==nil)")
    command("Пойдём", "follow")
    lua.execute("""
      local p=Game.GetPlayer()
      p.IsInCombat=function() return true end
      p.GetTargetTrackerComponent=function() return {GetHostileThreats=function() return {{entity=foe}} end} end
      local original=TargetTrackingExtension.IsThreatInThreatList
      TargetTrackingExtension.IsThreatInThreatList=function(n,t) return (n==foe and t==p) or original(n,t) end
      local oldFind=Game.FindEntityByID
      Game.FindEntityByID=function(id) if id.hash==77 then return foe end; return oldFind(id) end
      local starts=0
      local controller=actor:GetAIControllerComponent()
      local savedContext=controller.GetScriptContext
      local context={}
      controller.GetScriptContext=function() return true,context end
      ScriptExecutionContext={
        GetArgumentObject=function(ctx,k) return ctx[k] end,
        SetArgumentObject=function(ctx,k,v) ctx[k]=v end}
      AIActionHelper={TryStartCombatWithTarget=function(owner,target)
        assert(owner==actor and target==foe); victim=target; starts=starts+1; return true
      end}
      AIActionHelper.SetCommandCombatTarget=function(ctx,target)
        ctx.CommandCombatTarget=target; return true
      end
      events.onUpdate(0.6)
      assert(context.CommandCombatTarget==foe)
      fighting=true; events.onUpdate(0.6)
      fighting=false
      for i=1,12 do events.onUpdate(0.6) end
      assert(victim==foe and starts==1 and require("companion").isDefending(actor))
      inScene=true
      events.onUpdate(0.6)
      assert(require("companion").isDefending(actor) and starts==1)
      inScene=false
      events.onUpdate(0.6)
      assert(require("companion").isDefending(actor) and starts==2)
      fighting=true
      events.onUpdate(0.6)
      controller.GetScriptContext=savedContext
      AIActionHelper=nil
      Game.FindEntityByID=oldFind
      p.IsInCombat=function() return false end
      TargetTrackingExtension.IsThreatInThreatList=original
      foe.IsAttached=function() return true end
      local find=Game.FindEntityByID
      Game.FindEntityByID=function(id) if id.hash==77 then return foe end; return find(id) end
      local reply,check=require("companion").attack({entityID=actor:GetEntityID(),attackId=foe:GetEntityID()})
      assert(not reply and check.target.hash==77)
      assert(select(2,require("interactions").confirm(check,actor)))
      -- The police actor still reports Combat while the player is already out.
      inScene=true
      for i=1,7 do events.onUpdate(0.6) end
      assert(require("companion").isDefending(actor))
      inScene=false
      events.onUpdate(0.6)
      assert(not require("companion").isDefending(actor) and lastCommand=="AIFollowTargetCommand")
      Game.FindEntityByID=find
      fighting=false; victim=nil
    """)
    command("Возвращайся", "home")
    with patch.object(cloud,"complete",return_value={"action":"drive","quote":"куда едем"}):
        assert cloud.intent("куда едем товарищ полицейский","follow")=="none"
    for phrase,scope,expected in (("веди аккуратнее а то все столбы собрала","start_route","none"),
                                  ("аккуратнее води аккуратнее","take_wheel","none"),
                                  ("садись за руль","take_wheel","drive"),
                                  ("поехали к метке","start_route","drive")):
        with patch.object(cloud,"complete",return_value={"action":"drive","quote":phrase,"drive_scope":scope}):
            assert cloud.intent(phrase,"follow")==expected
    for phrase in ("Не хочешь пойти с одного чижика скальп снять?", "Я не предлагаю тебе нападать"):
        with patch.object(cloud, "complete", return_value={"action":"attack_target","quote":phrase,"combat_scope":"third_party_now"}):
            assert cloud.intent(phrase, "follow") == "none"
    with patch.object(cloud, "complete", return_value={"action":"attack_target","quote":"положим","combat_scope":"third_party_now"}):
        assert cloud.intent("Мы их положим и шмот поделим", "inactive") == "none"
    for activity, expected in [("attack_target: нет активного боевого ИИ", "не смогу прикрыть"),
                               ("attack_target: нужна другая активная цель под прицелом", "Покажи")]:
        with patch.object(cloud, "complete", return_value={"action":"attack_target","quote":"атакуй","combat_scope":"third_party_now"}):
            reply, _, action = cloud.reply("viktor", "атакуй Дакоту", [], "follow", activity=activity)
            assert action == "none" and expected in reply
    with patch.object(cloud,"complete",side_effect=[{"action":"none"}, {"reply":"Я ещё повоюю!", "memory":""}]):
        assert cloud.reply("viktor", "Что скажешь?", [], activity="Выведен из боя")[0] == "Всё, с меня хватит. Я больше не дерусь."
    with patch.object(service,"post",side_effect=service.urllib.error.URLError(TimeoutError())):
        try:
            cloud.complete([], 0, 100)
        except service.DialogueError as exc:
            assert "модель не ответила вовремя" in str(exc)
        else:
            raise AssertionError("Expected LLM timeout")
    with patch.object(cloud, "complete", side_effect=[{"action":"pickup","quote":"видишь рядом тут рассаку"},
                     {"reply":"Рядом Лука Лобанов из Арасаки.", "decision":"pickup","item":1}]):
        assert cloud.reply("npc:7:Абдул", "видишь рядом тут рассаку", [], "follow",
                           activity=karen_loot + ", Рядом: Лука Лобанов (Arasaka) (4 м)")[2] == "none"
    with patch.object(cloud, "complete", side_effect=[{"action":"attack_target","quote":"атакуй","combat_scope":"third_party_now"},
                     {"decision":"none","reply":"Покажи мне его — тогда и атакуем."}, {"decision":"none"}]):
        line, _, action = cloud.reply("npc:7:Абдул","Абдул, атакуй его",[], "follow",
                                      activity="доступно attack_target: цель под прицелом — Лука Лобанов")
        assert "Лука Лобанов" in line and "Покажи" not in line and action == "none"
    with patch.object(cloud, "complete", side_effect=[{"action":"attack_target","quote":"атакуй","combat_scope":"third_party_now"},
                     {"decision":"none","reply":"Покажи мне его."}, {"decision":"attack_target"}]):
        assert cloud.reply("npc:7:Абдул", "Абдул, атакуй его", [], "follow",
                           activity="доступно attack_target: цель под прицелом — Лука Лобанов")[2] == "attack_target"
    with patch.object(cloud,"complete",side_effect=[{"action":"attack_target","quote":"атакуй","combat_scope":"third_party_now"},
                     {"reply":"Ладно, атакуем. Готовься к драке!","memory":""},{"decision":"attack_target"}]):
        assert cloud.reply("npc:7:Хью Райли","Хью, атакуй его",[],"follow",
                           activity="доступно attack_target: цель под прицелом — Юрий Голубев")[2]=="attack_target"
    for decision,available,expected in [("none",True,"none"),("attack_target",True,"attack_target"),("attack_target",False,"none")]:
        phrase="Вик, атакуй его"
        with patch.object(cloud,"complete",side_effect=[{"action":"attack_target","quote":"атакуй","combat_scope":"third_party_now"},
                          {"decision":decision,"reply":"Слышу.","memory":"Просьба о помощи."}]):
            assert cloud.reply("viktor",phrase,[],"follow",activity="доступно attack_target: цель" if available else "")[2]==expected
    g.queued = True
    assert "Пытаюсь" in command("Идём", "follow")
    assert lua.eval("currentRole.kind=='AIFollowerRole'")
    lua.execute('pos={x=10,y=0,z=0}')
    for _ in range(24):
        g.events.onUpdate(0.5)
    assert lua.eval("currentRole==originalRole") and g.interactionOn
    g.crowdActor = True
    lua.execute('pos={x=2,y=0,z=0}')
    lua.execute("""trafficStops=0; actor.GetCrowdMemberComponent=function()
      return {IsInCrowd=function() return crowdActor end, CheckIsMoving=function() return trafficMoving end,
        TryStopTrafficMovement=function() trafficStops=trafficStops+1 end}
    end""")
    command("Идём", "follow")
    assert lua.eval('require("companion").reportedMode(actor)=="follow_pending"')
    assert "Пока не получается" in lua.eval('require("companion").act("follow",{hash=7})')
    for _ in range(24):
        lua.execute("pos={x=pos.x+0.7,y=0,z=0}")
        g.events.onUpdate(0.5)
    assert g.trafficStops==1 and g.interactionOn and lua.eval('require("companion").mode()=="inactive"')
    g.trafficMoving = False
    lua.execute('pos={x=2,y=0,z=0}')
    command("Идём", "follow")
    for _ in range(4):
        g.events.onUpdate(0.5)
    assert lua.eval('require("companion").reportedMode(actor)=="follow_pending"')
    for _ in range(4):
        g.events.onUpdate(0.5)
    assert lua.eval('currentRole==originalRole and require("companion").mode()=="inactive"')
    g.queued = False
    assert lua.eval("currentRole==originalRole")
    g.trafficMoving, g.queued = None, True
    lua.execute('pos={x=2,y=0,z=0}')
    command("Идём", "follow")
    g.queued = False
    g.events.onUpdate(0.6)
    assert lua.eval('require("companion").reportedMode(actor)=="follow" and currentRole==originalRole')
    lua.execute("""
      local ai=actor:GetAIControllerComponent()
      local previousState=ai.GetCommandState
      local first=issued
      ai.GetCommandState=function(self,c)
        if c==first then return AICommandState.Interrupted end
        return previousState(self,c)
      end
      events.onUpdate(0.6)
      local p=Game.GetPlayer()
      local combat=p.IsInCombat
      p.IsInCombat=function() return true end
      for i=1,10 do events.onUpdate(0.6) end
      assert(issued==first and require("companion").mode(actor)=="follow")
      p.IsInCombat=function() return false end
      for i=1,8 do events.onUpdate(0.6) end
      assert(issued~=first and lastCommand=="AIFollowTargetCommand" and require("companion").mode(actor)=="follow")
      ai.GetCommandState=previousState
      p.IsInCombat=combat
    """)
    command("Возвращайся", "home")
    lua.execute('detached=true; assert(require("companion").act("follow",{hash=7})=="Сейчас не могу, Ви."); detached=false')
    lua.execute("""
      local new=NewObject
      NewObject=function(kind)
        if kind=="movePolicies" then return setmetatable({}, {__index=function() return function() end end}) end
        return new(kind)
      end
      actor.GetMovePolicesComponent=function() return {
        AddPolicies=function(_,p) activePolicy=p end, PopPolicies=function(_,p) assert(p==activePolicy);activePolicy=nil end,
        IsPathfindingFailed=function() return false end} end
      restoreMove=function() NewObject=new; actor.GetMovePolicesComponent=nil end
    """)
    g.crowdActor, g.queued = True, False
    lua.execute('pos={x=2,y=0,z=0}')
    command("Идём", "follow")
    for _ in range(24):
        g.events.onUpdate(0.5)
    assert not g.activePolicy
    for i in range(24):
        lua.execute(f"pos={{x=16,y={i%2},z=0}}")
        g.events.onUpdate(0.5)
    assert g.activePolicy and lua.eval('require("companion").reportedMode(actor)=="follow_pending"')
    lua.execute('pos={x=12,y=0,z=0}')
    g.events.onUpdate(0.5)
    assert lua.eval('require("companion").reportedMode(actor)=="follow"')
    command("Возвращайся", "home")
    assert not g.activePolicy
    lua.execute('pos={x=2,y=0,z=0}')
    for is_crowd in (True, False):
        g.crowdActor = is_crowd
        g.queued = True
        command("Идём", "follow")
        for _ in range(24 if is_crowd else 12):
            g.events.onUpdate(0.5)
        assert g.activePolicy and lua.eval('require("companion").reportedMode(actor)=="follow_pending"')
        command("Возвращайся", "home")
        assert not g.activePolicy and g.interactionOn
    g.reject = True
    assert "Пытаюсь" in command("Идём", "follow") and g.activePolicy
    g.reject = False
    command("Возвращайся", "home")
    assert not g.activePolicy
    lua.execute("""interactionLookups=0; local find=actor.FindComponentByName
      actor.FindComponentByName=function(self,n)
        if n=="Interaction" then interactionLookups=interactionLookups+1 end
        return find(self,n)
      end""")
    lua.execute('pos={x=6,y=0,z=0}')
    command("Снова пойдём вместе", "follow")
    for i in range(28):
        lua.execute(f"pos={{x=36,y={i%2},z=0}}")
        g.events.onUpdate(0.5)
    assert not g.activePolicy and g.saveFacts[fact] and lua.eval('require("companion").mode()=="follow"')
    assert g.interactionLookups == 0
    lua.execute('pos={x=2,y=0,z=0}')
    g.events.onUpdate(0.6)
    assert "follow.pathResume" in Path(g.tracePath).read_text(encoding="utf-8")
    command("возвращайся", "home", address_name="Напарник")
    assert "via=companion_alias" in Path(g.tracePath).read_text(encoding="utf-8")
    assert g.saveFacts[fact] == 0
    lua.execute('pos={x=2,y=0,z=0}')
    lua.execute("restoreMove()")
    g.crowdActor = False
    g.queued = False
    command("Идём", "follow")
    g.nativeBusy = True
    g.events.onUpdate(0.6)
    assert lua.eval("currentRole==originalRole")
    g.nativeBusy = False
    g.events.onUpdate(0.6)
    assert lua.eval("currentRole.kind=='AIFollowerRole'") and g.lastCommand=="AIFollowTargetCommand"
    command("Возвращайся", "home")
    phrase = "Одолжишь двадцать?"
    with patch.object(cloud,"complete",side_effect=[
        {"action":"pay","quote":phrase},{"reply":"Могу помочь.","memory":"Ви попросил о займе."},
        {"decision":"pay","amount":18}
    ]):
        assert cloud.reply("viktor",phrase,[],activity="Личные евродоллары: 18, доступно pay")[2]=="pay:18"
    for phrase, wrong, correct in [("Вы не защищаете граждан пока у них денег нет. Давайте решим проблему", "pay", "none"),
                                   ("Тигриные когти денег должны давать деньги","payment_status","none"),
                                   ("Я тысячу дам тебе после дела","pay","offer_payment"),
                                   ("Смотрю ты нормально боксируешь научи меня","fight","none"),("Я тебе заплачу","pay","offer_payment"),
                                   ("Ствол клади на пол","draw","drop"),
                                   ("Дай аптечку","pay","none"),("Не бросай оружие","draw","none")]:
        with patch.object(cloud,"complete",return_value={"action":wrong,"quote":phrase}):
            assert cloud.intent(phrase,"inactive")==correct
    with patch.object(cloud,"complete",side_effect=[{"action":"none","quote":""},
                     {"reply":"Но бой ещё не закончен.","memory":"Мы сражаемся."}]):
        assert cloud.reply("viktor","Я забрал твое оружие",[],activity="Выведен из боя")[0]=="Всё, с меня хватит. Я больше не дерусь."
    with patch.object(cloud,"complete",side_effect=[{"action":"truce","quote":"сдавайся"},
                     {"decision":"truce","reply":"Хватит.","memory":""}]):
        assert cloud.reply("npc:7:Кэн","сдавайся",[],activity="Здоровье: 9%, Рядом: Лю — Выведен из боя (TygerClaws), доступно truce")[2] == "truce"
    lua.execute("""
      local old=RPGManager.HasStatFlag
      local oldTypes=gamedataStatType
      gamedataStatType={CanCloseCombat=1}; capable=false
      RPGManager.HasStatFlag=function(npc,flag) return npc==actor and flag==1 end
      assert(require("interactions").canFight(actor))
      RPGManager.HasStatFlag=old; gamedataStatType=oldTypes; capable=true
    """)
    lua.execute("""
      local api=require("interactions")
      local active=GameObject.GetActiveWeapon
      local loot={GetEntityID=function() return {hash=777} end}
      loot.GetConnectedItemDrop=function() return {IsEmpty=function() return false end,GetItemObject=function() return loot end} end
      GameObject.GetActiveWeapon=function() return loot end
      assert(not api.activeWeapon(actor))
      GameObject.GetActiveWeapon=function() return {GetItemID=function() return "gun" end} end
      actor.DropWeapons=function() GameObject.GetActiveWeapon=function() return nil end end
      local player=Game.GetPlayer()
      victim=player
      local tracker={MapThreat=function(_,p) assert(p==player); return 42 end,
                     RemoveThreat=function(_,id) assert(id==42); victim=nil end}
      actor.GetTargetTrackerComponent=function() return tracker end
      EAIAttitude.AIA_Neutral=0
      local reply,check=api.act("truce",{entity=actor,offer={truce=true}})
      assert(not reply and check.kind=="truce" and check.disarm and not GameObject.GetActiveWeapon(actor)); check.age=1
      fighting=true; assert(not select(2,api.confirm(check,actor))); fighting=false
      assert(select(2,api.confirm(check,actor)))
      local originalState=actor.GetHighLevelStateFromBlackboard
      local oldPuppet,oldStates=NPCPuppet,gamedataNPCHighLevelState
      local detection,state=100,"Alerted"
      actor.GetHighLevelStateFromBlackboard=function() return state end
      actor.GetSensesComponent=function() return {
        GetDetection=function() return detection end,
        ResetDetection=function(_,id) assert(id.hash==player:GetEntityID().hash); detection=0 end} end
      tracker.GetHostileThreats=function() return {} end
      gamedataNPCHighLevelState={Relaxed="Relaxed"}
      NPCPuppet={ChangeHighLevelState=function(n,v) assert(n==actor);state=v end}
      victim=player
      local exits=0
      local oldQueue=actor.QueueEvent
      actor.QueueEvent=function(_,ev) assert(ev.name=="ExitReaction"); exits=exits+1 end
      reply,check=api.act("truce",{entity=actor,offer={truce=true}})
      assert(exits==1 and not victim and state=="Relaxed" and detection==0)
      check.age=1
      assert(select(2,api.confirm(check,actor)) and not api.hasTruce(actor))
      state="Relaxed"; detection=75
      local oldReaction=actor.GetStimReactionComponent
      local investigate=true
      actor.GetStimReactionComponent=function() return {
        GetActiveOrDesiredReactionData=function() if investigate then return {reactionBehaviorName="BodyInvestigate"} end end,
        GetReactionBehaviorName=function() return investigate and "BodyInvestigate" or "Ignore" end} end
      actor.QueueEvent=function() exits=exits+1; investigate=false end
      local offer=api.observe(actor,false)
      assert(offer.truce)
      reply,check=api.act("truce",{entity=actor,offer=offer}); check.age=1
      assert(select(2,api.confirm(check,actor)) and exits==2 and detection==0)
      actor.GetStimReactionComponent=oldReaction
      victim=player; state="Combat"; detection=100
      events.onUpdate(0.6)
      assert(exits==2 and victim==player and state=="Combat" and detection==100)
      actor.QueueEvent=oldQueue
      victim=nil
      NPCPuppet,gamedataNPCHighLevelState=oldPuppet,oldStates
      tracker.GetHostileThreats=nil
      actor.GetSensesComponent=nil
      actor.GetHighLevelStateFromBlackboard=originalState
      GameObject.GetActiveWeapon=function() return {GetItemID=function() return "gun" end} end
      actor.DropWeapons=function() GameObject.GetActiveWeapon=function() return nil end end
      reply,check=api.act("drop",{entity=actor,offer={drop="Wea_Handgun"}})
      assert(not reply and check.kind=="drop" and select(2,api.confirm(check,actor)))
    """)
    lua.execute("""
      victim=Game.GetPlayer(); fighting=true
      actor.QueueEvent=function() end
      gamedataNPCHighLevelState={Relaxed="Relaxed"}
      NPCPuppet={ChangeHighLevelState=function() end}
    """)
    command("Пики!", "none", expect_action=False)
    assert db.execute("SELECT status,detail FROM turns ORDER BY id DESC LIMIT 1").fetchone()[:] == ("action_request","truce")
    g.fighting = False
    g.events.onUpdate(1.2)
    assert service.process_one(db, demo)
    assert "прекращаю бой" in db.execute("SELECT answer FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0]
    g.events.onUpdate(0.1)
    command("Идём", "follow")
    lua.execute("""
      lootCount=0; lootAvailable=true
      local med={GetItemID=function() return "Аптечка" end,GetEntityID=function() return {hash=902} end}
      local drop={IsA=function(_,c) return c=="gameItemDropObject" end,
        GetWorldPosition=actor.GetWorldPosition,GetEntityID=function() return {hash=901} end,
        GetItemObject=function() if lootAvailable then return med end end,IsEmpty=function() return not lootAvailable end,
        IsNPC=function() return false end,GetDisplayName=function() return "Аптечка" end}
      local ts=Game.GetTransactionSystem()
      local count=ts.GetItemQuantity
      ts.GetItemQuantity=function(self,n,id) if id=="Аптечка" and n==actor then return lootCount end;return count(self,n,id) end
      ts.TakeItem=function(_,n,item) assert(n==actor and item==med and lootAvailable); lootAvailable=false; lootCount=lootCount+1; return true end
      local originalTS=Game.GetTransactionSystem
      Game.GetTransactionSystem=function() return ts end
      local find=Game.FindEntityByID
      Game.FindEntityByID=function(id) if id.hash==901 and lootAvailable then return drop end;return find(id) end
      local targeting=Game.GetTargetingSystem()
      local parts=targeting.GetTargetParts
      targeting.GetTargetParts=function(self,owner,q)
        if owner==actor and lootAvailable then return true,{{GetEntity=function() return drop end}} end
        return parts(self,owner,q)
      end
      local originalTarget=Game.GetTargetingSystem
      Game.GetTargetingSystem=function() return targeting end
      restoreLoot=function() Game.GetTargetingSystem=originalTarget; targeting.GetTargetParts=parts;
        Game.FindEntityByID=find; Game.GetTransactionSystem=originalTS; ts.GetItemQuantity=count end
    """)
    assert "инвентаре" in command("Подбери аптечку","pickup","pickup",1) and g.lootCount==1
    assert "нет доступного" in command("Подбери аптечку","pickup","pickup",1,expect_action=False) and g.lootCount==1
    lua.execute("restoreLoot()")
    command("Вернись к работе","home")
    lua.execute("""
      local bag={IsA=function(_,c) return c=="gameLootBag" end,
        GetWorldPosition=actor.GetWorldPosition,GetEntityID=function() return {hash=903} end}
      local ts=Game.GetTransactionSystem()
      local find,provider=Game.FindEntityByID,Game.GetTransactionSystem
      local list,count,transfer=ts.GetItemList,ts.GetItemQuantity,ts.TransferItem
      bagLeft=1; bagTaken=0
      ts.GetItemList=function(self,n)
        if n==bag then return true,{{GetID=function() return "Параллакс" end},{GetID=function() return "Ружьё" end}} end
        return list(self,n)
      end
      ts.GetItemQuantity=function(self,n,id)
        if id=="Параллакс" then return n==bag and bagLeft or bagTaken end
        return count(self,n,id)
      end
      ts.TransferItem=function(_,src,dst,id,n)
        assert(src==bag and dst==actor and id=="Параллакс" and n==1)
        bagLeft=0;bagTaken=1;return true
      end
      Game.FindEntityByID=function(id) if id.hash==903 then return bag end;return find(id) end
      Game.GetTransactionSystem=function() return ts end
      bagAttached(bag)
      restoreBag=function() ts.GetItemList=list;ts.GetItemQuantity=count;ts.TransferItem=transfer
        Game.FindEntityByID=find;Game.GetTransactionSystem=provider end
    """)
    assert "сопровождении" in command("Подбери параллакс","pickup","pickup",1,expect_action=False)
    activity = db.execute("SELECT npc_activity FROM turns ORDER BY id DESC LIMIT 1").fetchone()[0]
    assert "На земле: Параллакс" in activity and "На земле: Ружьё" in activity and "подбор #" not in activity
    command("Идём","follow")
    assert "инвентаре" in command("Подбери параллакс","pickup","pickup",1) and g.bagTaken==1
    command("Возвращайся","home")
    lua.execute("restoreBag()")
    # Reproduce the trace: stale Stand/Combat flags alongside defeat or death.
    lua.execute("""
      actor.GetHighLevelStateFromBlackboard=function() return physicalState end
      actor.IsRagdolling=function() return fallen end
      ScriptedPuppet=ScriptedPuppet or {}
      ScriptedPuppet.IsUnconscious=function(n) return n==actor and asleep end
      ScriptedPuppet.IsDefeated=function(n) return n==actor and defeated end
    """)
    for flag in ("asleep","defeated","fallen","deadState"):
        g.physicalState="Relaxed"
        command("Пойдём","follow")
        assert lua.eval('require("companion").target()~=nil')
        if flag=="deadState": g.physicalState="Dead"
        else: setattr(g,flag,True)
        g.events.onUpdate(0.6)
        assert not lua.eval('require("companion").target()') and g.saveFacts["nightcitytalk_companion_snapshot"]==0
        setattr(g,flag,False)
    def address_actor():
        g.mic(True)
        g.mic(False)
        ident = db.execute("SELECT max(id) FROM turns").fetchone()[0]
        db.execute("UPDATE turns SET status='address',prompt='Ты меня слышишь?' WHERE id=?",(ident,))
        g.events.onUpdate(0.1)
        return db.execute("SELECT * FROM turns WHERE id=?",(ident,)).fetchone()
    for state, asleep in [("Dead",False),("Combat",True)]:
        g.physicalState,g.asleep = state,asleep
        assert address_actor()["status"]=="error"
        g.events.onUpdate(0.1)
    g.physicalState,g.asleep,g.defeated = "Combat",False,True
    lua.execute("""
      AISquadType={Combat=1}; gamedataStatPoolType={Health=1}
      Game.GetStatPoolsSystem=function() return {GetStatPoolValue=function() return 7 end} end
      actor.GetSquadMemberComponent=function() return {MySquad=function() return {
        ListMembersWeak=function() return {actor,foe} end} end} end
      local find=Game.FindEntityByID
      Game.FindEntityByID=function(id) if id.hash==77 then return foe end; return find(id) end
      foe.IsAttached=function() return true end; foe.IsDead=function() return true end
      StatusEffectSystem={ObjectHasStatusEffect=function(_,id) return id=="BaseStatusEffect.DismemberedArmLeft" end}
    """)
    injured=address_actor()
    assert all(x in injured["npc_activity"] for x in ("Здоровье: 7%","Утрачена левая рука","замечено 1, сейчас боеспособны 0"))
    assert injured["status"]=="pending" and "Выведен из боя" in injured["npc_activity"]
    assert all(text not in injured["npc_activity"] for text in ("Состояние: Combat","Поза: Stand","доступно fight"))
    g.physicalState="Dead"
    db.execute("UPDATE turns SET status='action_request',detail='fight' WHERE id=?",(injured["id"],))
    g.events.onUpdate(0.1)
    assert db.execute("SELECT status FROM turns WHERE id=?",(injured["id"],)).fetchone()[0]=="cancelled"
    with patch.object(cloud,"complete",return_value={"action":"passenger","quote":"из машины"}):
        assert cloud.reply("viktor","Выходи из машины",[],"follow")[2]=="exit_vehicle"
    trace = Path(g.tracePath).read_text(encoding="utf-8")
    run = Path(g.tracePath).name.removesuffix("_companion.txt")
    cloud_file = service.ROOT / "traces" / (run + "_cloud.txt")
    logged = {json.loads(line)["turn"] for line in cloud_file.read_text("utf-8").splitlines()}
    assert any(row[0] in logged for row in db.execute("SELECT id FROM turns WHERE trace_run=?", (run,)))
    for method in ("TakeItem", "TransferItem"):
        call = next(line for line in trace.splitlines() if "engine.call turn=" in line and "method=" + method in line)
        turn_id = call.split("turn=")[1].split()[0]
        assert turn_id.isdigit()
        assert f"engine.return turn={turn_id} method={method}" in trace
        assert f"action.result turn={turn_id} action=pickup:" in trace
        assert f"interaction.confirm pickup observed=true turn={turn_id}" in trace
    start = trace.index("mod.returnToRoutine from=wait")
    assert start < trace.index("mod.release mode=wait", start) < trace.index("engine.OnDetach id=7 mode=inactive", start)
    assert "mod.send home" not in trace
    for event in ("turn.phrase", "turn.action", "engine.chair", "engine.commandState", "poll.position", "mod.returnToRoutine from=follow"):
        assert event in trace, event
    db.close()

# Restoring a seated gang member must repair allegiance before the ride's early return.
restore = LuaRuntime()
restore.globals().package.path = str(ROOT / "?.lua") + ";" + restore.globals().package.path
restore.execute("""
  local disposition, threats = "hostile", {player=true, enemy=true}
  EAIAttitude={AIA_Friendly="friendly"}
  local agent={GetAttitudeTowards=function() return disposition end,
    SetAttitudeTowards=function(_,other,value) assert(other=="player"); disposition=value end}
  local player={GetAttitudeAgent=function() return "player" end,GetEntityID=function() return {hash=1} end}
  local npc={IsActive=function() return true end,IsAttached=function() return true end,
    GetAttitudeAgent=function() return agent end,GetEntityID=function() return {hash=7} end,
    GetWorldPosition=function() return {} end,GetAIControllerComponent=function() return {} end,
    GetSensesComponent=function() end,GetTargetTrackerComponent=function() return {
      MapThreat=function(_,p) assert(p==player); return "player" end,
      RemoveThreat=function(_,id) threats[id]=nil end} end}
  TargetTrackingExtension={IsThreatInThreatList=function(n,p) return n==npc and p==player and threats.player end}
  Game={GetPlayer=function() return player end,FindEntityByID=function() return npc end}
  package.loaded.trace={write=function() end}; package.loaded.interactions={questReason=function() end}
  package.loaded.rides={cancel=function() end,restoreSeat=function()
    assert(disposition=="friendly" and not threats.player and threats.enemy); return true end}
  local companion=require("companion")
  companion.act("follow",{hash=7},nil,true)
  assert(companion.mode()=="follow")
  companion.release(); assert(disposition=="hostile" and threats.enemy)
""")

# Boarding may remain queued while a street NPC is too far for an animated mount.
hud = LuaRuntime()
hud.globals().package.path = str(ROOT / "?.lua") + ";" + hud.globals().package.path
hud.execute("""
  package.loaded.companion={mode=function() return "follow" end}
  package.loaded.interactions={questReason=function() return "busy" end}
  package.loaded.trace={write=function(event) assert(event~="hud.targetError") end}
  local vision,queries,visible=0,0,false
  local actor={GetWorldPosition=function() return {x=0,y=0,z=0} end,
    GetPlayerStateMachineBlackboard=function() return {GetInt=function() return vision end} end}
  local noop=function() end
  local widget=setmetatable({SetVisible=function(_,value) visible=value end},
    {__index=function() return noop end})
  Game={GetPlayer=function() return actor end,GetAllBlackboardDefs=function() return {PlayerStateMachine={Vision=1}} end,
    GetInkSystem=function() return {GetLayer=function() return {GetVirtualWindow=function()
      return {GetWidget=function() return widget end} end} end} end}
  CName={new=function(v) return v end}; HDRColor=CName; NewObject=function() return widget end
  inkEAnchor={CenterLeft=1}; inkEHorizontalAlign={Left=1}
  local function tick() require("target_hud").update(0.5,function() queries=queries+1; return 7,actor end,
    function() return {name="Test"} end,noop,30) end
  tick(); assert(queries==0 and not visible)
  vision=1; tick(); assert(queries==1 and visible)
  vision=0; tick(); assert(queries==1 and not visible)
""")

weapons = LuaRuntime()
weapons.globals().package.path = str(ROOT / "?.lua") + ";" + weapons.globals().package.path
weapons.execute("""
  package.loaded.trace={write=function() end}
  local api=require("interactions")
  local left
  local rifle={GetItemID=function() return "Wea_Rifle" end}
  GameObject={GetActiveWeapon=function() end}
  RPGManager={GetItemType=function(id) return id end}
  TweakDBID={new=function(v) return v end}
  local ts={GetItemList=function() return true,{} end,
    GetItemInSlot=function(_,_,slot) if slot=="AttachmentSlots.WeaponLeft" then return left end end}
  Game={GetTransactionSystem=function() return ts end}
  local emptyNpc={GetRecordID=function() return 7 end}
  TweakDBInterface={GetCharacterRecord=function() end}
  assert(not api.vehicleWeapon(emptyNpc) and api.prepareVehicleWeapon(emptyNpc)=="no firearm in inventory snapshot")
  ts.GetItemList=function() return false end
  assert(api.prepareVehicleWeapon(emptyNpc)=="inventory unavailable")
  assert(api.prepareVehicleWeapon({}):find("body lookup failed",1,true))
  left=rifle
  assert(api.vehicleWeapon({})=="WeaponLeft Wea_Rifle")
  left=nil
  local body=nil
  local cmd
  local npc={GetRecordID=function() return 7 end,GetAIControllerComponent=function() return {
    SendCommand=function(_,c) cmd=c; return true end} end}
  TweakDBInterface={GetCharacterRecord=function() return {PrimaryEquipment=function() return "primary" end} end}
  AIActionTransactionSystem={CalculateEquipmentItems=function(n,g,level)
    assert(n==npc and g=="primary" and level==-1)
    return {{Item=function() return {GetID=function() return "rifle" end} end,
      OnBodySlot=function() return {GetID=function() return "back" end} end}}
  end}
  ts.GetItemInSlot=function(_,n,slot) if slot=="back" then return body end end
  ItemID={GetTDBID=function(id) return id end}; NewObject=function() return {} end
  assert(api.prepareVehicleWeapon(npc)=="inventory unavailable" and not cmd)
  body=rifle
  assert(api.prepareVehicleWeapon(npc)=="requested from body Wea_Rifle" and cmd.failIfItemNotFound)
  body=nil
  ItemID.FromTDBID=function(record) assert(record=="rifle"); return "Wea_Rifle" end
  local ride={}
  assert(api.prepareVehicleWeapon(npc,ride)=="requested from loadout Wea_Rifle" and not cmd.failIfItemNotFound)
  cmd=nil
  assert(api.prepareVehicleWeapon(npc,ride)=="awaiting loadout Wea_Rifle" and not cmd)
  local placements=0
  ts.AddItemToSlot=function(_,owner,slot,id,priority)
    assert(owner==npc and slot=="AttachmentSlots.WeaponRight" and id=="Wea_Rifle" and priority)
    placements=placements+1; return true
  end
  assert(api.prepareVehicleWeapon(npc,ride,true)=="window slot accepted Wea_Rifle")
  assert(api.prepareVehicleWeapon(npc,ride,true)=="window slot accepted Wea_Rifle" and placements==1)
  -- A stock weapon may exist only in the character record until the first draw.
  local quantity,grants=0,0
  ts.GetItemQuantity=function() return quantity end
  ts.GiveItem=function(_,owner,id,count)
    assert(owner==npc and id=="Wea_Rifle" and count==1); quantity=1; grants=grants+1; return true
  end
  ts.GetItemList=function() return true,quantity==0 and {} or {{GetID=function() return "Wea_Rifle" end}} end
  ts.AddItemToSlot=function() return quantity==1 end
  local passenger={}
  assert(api.prepareVehicleWeapon(npc,passenger,true)=="window slot accepted Wea_Rifle")
  assert(api.prepareVehicleWeapon(npc,passenger,true)=="window slot accepted Wea_Rifle" and grants==1)
  npc.GetEntityID=function() return {hash=42} end
  Game.FindEntityByID=function() end
  ts.GetItemQuantity=function() return 1 end
  local smg={GetID=function() return "Wea_SubmachineGun" end}
  local nova={GetID=function() return "Wea_Revolver" end}
  ts.GetItemList=function() return true,{smg,nova} end
  local _,picked=api.confirm({kind="pickup",age=1,before=0,sourceCount=1,
    drop={id=1,bag=true,item=nova:GetID(),name="Nova"}},npc)
  assert(picked and api.prepareVehicleWeapon(npc)=="requested Wea_Revolver" and cmd.itemId==nova:GetID())
  ts.GetItemList=function() return true,{smg} end
  assert(api.prepareVehicleWeapon(npc)=="requested Wea_SubmachineGun")
  assert(api.prepareVehicleWeapon(npc,{asDriver=true},true)=="no driver sidearm found")
  ts.GetItemList=function() return true,{smg,nova} end
  ts.AddItemToSlot=function(_,owner,slot,id) assert(owner==npc and id==nova:GetID()); return true end
  assert(api.prepareVehicleWeapon(npc,{asDriver=true},true)=="window slot accepted Wea_Revolver")

""")

boarding = LuaRuntime()
boarding.globals().package.path = str(ROOT / "?.lua") + ";" + boarding.globals().package.path
boarding.execute("""
  local events={}
  package.loaded.trace={write=function(event) events[event]=true end}
  local ride=require("rides")
  local gap, mount, request=12,nil,nil
  local function position(x) return {x=x,y=0,z=0} end
  local ai={GetCommandState=function() return "queued" end,CancelCommand=function() end,
    ReleaseSeatReservedBy=function() end,IsSeatReserved=function() return false end,
    SendCommand=function(_,cmd) assert(cmd.target and not cmd.teleport); return true end}
  local car={GetEntityID=function() return {hash=42} end,GetAIComponent=function() return ai end,
    GetWorldPosition=function() return position(0) end,GetCurrentSpeed=function() return 0 end}
  local npc={GetWorldPosition=function() return position(gap) end,GetEntityID=function() return {hash=7} end}
  local facility={GetMountingInfoSingleWithObjects=function(_,actor) return actor==npc and mount or {} end,
    GetMountingInfoSingleWithIds=function() return {} end,Mount=function(_,req) request=req end}
  Game={FindEntityByID=function() return car end,GetMountingFacility=function() return facility end}
  AICommandState={Enqueued="queued"}; moveMovementType={Walk="walk"}
  EntityID={new=function() return {} end,IsDefined=function(id) return id~=nil end}
  MountingSlotId={new=function() return {} end}; NewObject=function() return {} end
  local player={GetMountedVehicle=function() end}
  -- The passenger reaches the door at two seconds and the engine seats them later.
  gap=3
  local boardingPassenger={npc=npc,ai=ai,ride={id=car:GetEntityID(),slot="passenger",age=0,
    waitForPlayer=true,seatCommand={}}}
  gamedataNPCStanceState={Vehicle="vehicle"}
  npc.GetStanceStateFromBlackboard=function() return mount and "vehicle" or "stand" end
  assert(ride.update(boardingPassenger,player,2) and boardingPassenger.ride.seatCommand and not request)
  assert(ride.update(boardingPassenger,player,3) and boardingPassenger.ride.seatCommand and not request)
  mount={parentId=car:GetEntityID(),slotId={id="passenger"}}
  assert(ride.update(boardingPassenger,player,1) and boardingPassenger.ride.seated)
  for _,slot in ipairs({"driver","passenger"}) do
    gap,mount,request=12,nil,nil
    gamedataNPCStanceState={Vehicle="vehicle"}
    CName={new=function(v) return v end}
    npc.QueueEvent=function(_,evt) assert(evt.name=="Mount"); request=evt end
    npc.GetStanceStateFromBlackboard=function() return mount and "vehicle" or "stand" end
    local s={npc=npc,ai=ai,entityID=npc:GetEntityID(),ride={id=car:GetEntityID(),slot=slot,
      asDriver=slot=="driver",waitForPlayer=true,age=7,seatCommand={},boardGap=12,boardProgressAt=0}}
    assert(ride.update(s,player,1) and s.ride.approach and not request)
    gap=4
    assert(ride.update(s,player,1) and request and not s.ride.seated)
    assert(request.data.isInstant==false and request.data.slotName==slot)
    mount={parentId=request.data.mountParentEntityId,slotId={id=request.data.slotName}}
    assert(mount.slotId.id==slot)
    assert(ride.update(s,player,1) and s.ride.seated)
  end
  assert(events["ride.approach"] and events["ride.animatedMount"] and events["ride.seated"])
  local oldSend=ai.SendCommand
  local target
  Vector4={new=function(x,y,z) return {x=x,y=y,z=z} end}
  WorldPosition={new=function() return {} end,SetVector4=function(w,p) w.point=p end}
  AIPositionSpec={new=function() return {} end,SetWorldPosition=function(s,w) s.point=w.point end}
  AIActionHelper={GetTargetSlotPosition=function(_,slot) assert(slot=="seat_front_right"); return true,position(1) end}
  car.GetWorldRight=function() return position(1) end
  ai.SendCommand=function(_,cmd) target=cmd.movementTarget.point; return true end
  local approach={npc=npc,ai=ai,entityID=npc:GetEntityID(),ride={id=car:GetEntityID(),slot="seat_front_right",
    waitForPlayer=true,age=8,seatCommand={},boardGap=3.9,boardProgressAt=0}}
  gap,mount,request=4,nil,nil
  assert(ride.update(approach,player,1) and target.x==2 and events["ride.doorApproach"] and not request)
  gap=2
  assert(ride.update(approach,player,1) and request and request.data.slotName=="seat_front_right")
  ai.SendCommand=oldSend

  VehicleComponent={GetDriverSlotName=function() return "driver" end}
  gamedataMappinVariant={CustomPositionVariant=1}
  gamedataNPCStanceState={Vehicle="vehicle"}
  Vector3={new=function(x,y,z) return {x=x,y=y,z=z} end}
  local x,pose=20,"vehicle"
  Game.GetMappinSystem=function() return {GetManuallyTrackedMappinID=function() return 1 end,
    GetMappin=function() return {GetVariant=function() return 1 end,GetWorldPosition=function() return position(x) end} end} end
  local sent={}
  AICommandState.Executing="running"; AICommandState.Success="success"
  ai.GetCommandState=function(_,cmd) return cmd.state end
  ai.StopExecutingCommand=function(_,cmd) cmd.state="stopped"; return true end
  ai.SendCommand=function(_,cmd) sent[#sent+1]=cmd; cmd.state="running"; return true end
  npc.GetStanceStateFromBlackboard=function() return pose end
  mount={parentId=car:GetEntityID(),slotId={id="driver"}}
  player.GetMountedVehicle=function() return car end
  local s={npc=npc,ai=ai}
  mount.slotId.id="passenger"
  assert(ride.restoreSeat(s,player) and s.ride.seated and not s.ride.asDriver and #sent==0)
  local speed=10
  car.GetCurrentSpeed=function() return speed end
  mount={parentId=car:GetEntityID()}
  assert(ride.update(s,player,1) and s.ride and #sent==0)
  mount=nil
  assert(ride.update(s,player,6) and events["ride.seatLostMoving"] and #sent==0)
  mount={parentId=car:GetEntityID(),slotId={id="passenger"}}
  assert(ride.update(s,player,1) and s.ride.seated and #sent==0)
  speed=0
  mount.slotId.id="driver"
  player.GetMountedVehicle=function() end
  assert(ride.restoreSeat(s,player) and s.ride.asDriver and not s.ride.playerBoarded)
  player.GetMountedVehicle=function() return car end
  assert(ride.restoreSeat(s,player) and s.ride.asDriver and #sent==0)
  assert(ride.update(s,player,1) and sent[1].targetPosition.x==20)
  x=80
  assert(ride.update(s,player,1) and sent[1].state=="stopped" and sent[2].targetPosition.x==80)
  sent[2].state="success"
  assert(ride.update(s,player,1) and #sent==2)
  x=45
  assert(ride.update(s,player,1) and sent[3].targetPosition.x==45)
  local shots=0
  local enemy={IsNPC=function() return true end,IsActive=function() return true end,GetEntityID=function() return {hash=88} end}
  local armed,allyCombat=false,false
  local combatRequests=0
  NPCPuppet={ChangeHighLevelState=function(n,state)
    assert(n==npc and state=="combat"); combatRequests=combatRequests+1
  end}
  gamedataNPCHighLevelState={Combat="combat"}
  npc.GetTargetTrackerComponent=function() return {GetHostileThreats=function() return {} end} end
  player.GetEntityID=function() return {hash=123} end
  package.loaded.interactions={canFight=function() return true end,hasTruce=function() return false end,
    questReason=function() end,inCombat=function(n) return n~=npc or allyCombat end,
    vehicleWeapon=function() return armed and "WeaponRight Wea_Rifle" or nil end,
    prepareVehicleWeapon=function() shots=shots+1; return "requested Wea_Rifle" end}
  Game.GetVehicleSystem=function() return {CanDriverShootInCarChase=function() return true end,
    CanPassengersShootInCarChase=function() return false end} end
  player.GetTargetTrackerComponent=function() return {GetHostileThreats=function() return {{entity=enemy}} end} end
  TargetTrackingExtension={IsThreatInThreatList=function(target,p) return target==enemy and p==player end}
  AIActionHelper={TryStartCombatWithTarget=function(n,t) return n==npc and t==enemy end}
  player.IsInCombat=function() return true end
  assert(ride.update(s,player,1) and sent[4].ignoreTickets and not sent[4].targetPosition)
  assert(ride.update(s,player,1) and #sent==4 and shots==1 and s.ride.seated)
  assert(combatRequests==0 and s.ride.fireStatus:find("driving target=",1,true))
  x=65
  assert(ride.update(s,player,1) and #sent==4)
  player.IsInCombat=function() return false end
  player.GetPreventionSystem=function() return {GetHeatStage=function() return "Heat_2" end} end
  assert(ride.update(s,player,1) and #sent==4)
  player.GetPreventionSystem=function() return {GetHeatStage=function() return "Heat_0" end} end
  assert(ride.update(s,player,1) and sent[5].maxSpeed==12 and sent[5].targetPosition.x==65)
  player.GetMountedVehicle=function() end
  assert(ride.update(s,player,1) and not s.ride.exitCommand)
  player.GetMountedVehicle=function() return car end
  assert(ride.update(s,player,1) and not s.ride.exitCommand)
  player.GetMountedVehicle=function() end
  assert(ride.update(s,player,1) and not s.ride.exitCommand)
  assert(ride.update(s,player,1) and s.ride.exitCommand)
  mount=nil
  assert(ride.update(s,player,2) and s.ride)
  pose="stand"
  local busy,ended=ride.update(s,player,1)
  assert(not busy and ended and not s.ride and events["ride.exitConfirmed"])
  mount={parentId=car:GetEntityID(),slotId={id="passenger"}}
  player.GetMountedVehicle=function() return car end
  player.IsInCombat=function() return true end
  s.ride={id=car:GetEntityID(),slot="passenger",age=0,seated=true}
  gamedataNPCStanceState.VehicleWindow="window"; pose="window"
  AIActionHelper.TryStartCombatWithTarget=function() return false end
  package.loaded.interactions.threat=function(n,t) assert(n==npc and t==enemy); return true end
  local before=combatRequests
  assert(ride.update(s,player,1) and s.ride.seated and shots==1 and #sent==6)
  assert(combatRequests==before+1 and s.ride.fireStatus:find("viaCombat=tracker",1,true))
  player.IsInCombat=function() return false end
  player.GetTargetTrackerComponent=function() return {GetHostileThreats=function() return {} end} end
  npc.GetTargetTrackerComponent=function() return {GetHostileThreats=function() return {{entity=enemy}} end} end
  TargetTrackingExtension.IsThreatInThreatList=function(target,owner) return target==enemy and owner==npc end
  allyCombat,armed=true,true
  pose=gamedataNPCStanceState.Vehicle
  car.GetRecordID=function() return "car" end
  TweakDBInterface={GetVehicleRecord=function(id) assert(id=="car"); return {
    VehDataPackage=function() return {WindowsRollDown=function() return true end} end} end}
  NPCPuppet.ChangeStanceState=function(n,state) assert(n==npc); pose=state end
  local gun={IsAttached=function() return true end, GetCurrentTriggerMode=function() return {Type=function() return "auto" end} end}
  package.loaded.interactions.vehicleWeapon=function() if armed then return "WeaponRight Wea_Rifle",gun end end
  Game.GetTargetingSystem=function() return {IsVisibleTarget=function(_,who,t) return who==npc and t==enemy end} end
  enemy.GetWorldPosition=function() return {x=10} end
  local point={x=10,z=1.3}
  gun.GetWorldPosition=function() return {} end
  gun.GetWorldForward=function() return {} end
  Matrix={GetTranslation=function(m) return m.translation end}
  TargetComponentFilterType={Shooting=1}
  Game.GetTargetingSystem=function() return {
    IsVisibleTarget=function(_,who,t) return who==npc and t==enemy end,
    GetBestComponentOnTargetObject=function(_,start,forward,t,filter)
      assert(t==enemy and filter==1); return {GetLocalToWorld=function() return {translation=point} end}
    end} end
  AIActionHelper.ShouldShootDirectlyAtTarget=function(_,_,pos) return pos==point end
  AIWeapon={Fire=function(who,w,time,coeff,mode,pos,t) assert(who==npc and w==gun and mode=="auto" and pos==point and t==enemy) end}
  local retries=0
  AIActionHelper.TryStartCombatWithTarget=function(n,t) assert(n==npc and t==enemy); retries=retries+1; return true end
  assert(ride.update(s,player,2) and retries==1 and shots==1)
  assert(pose=="window" and events["ride.windowCombat"])
  assert(events["ride.fireRequest"])
  AIActionHelper.ShouldShootDirectlyAtTarget=function() return false end
  events["ride.fireRequest"]=nil
  assert(ride.update(s,player,2) and s.ride.fireStatus:find("aim=waiting",1,true) and not events["ride.fireRequest"])
  AIActionHelper.ShouldShootDirectlyAtTarget=function() return true end
  assert(s.ride.fireStatus:find("via=companion",1,true) and s.ride.fireStatus:find("held=WeaponRight Wea_Rifle",1,true))
  armed=false
  npc.GetTargetTrackerComponent=player.GetTargetTrackerComponent
  npc.GetAIControllerComponent=function() return {GetScriptContext=function() return true,77 end} end
  ScriptExecutionContext={GetArgumentObject=function(ctx,key) assert(ctx==77 and key=="CombatTarget"); return enemy end}
  package.loaded.interactions.prepareVehicleWeapon=function(n,r,window)
    assert(n==npc and window); shots=shots+1; return "window slot accepted Wea_Rifle"
  end
  s.ride.nextEquip=s.ride.age+6
  assert(ride.update(s,player,2) and shots==2 and s.ride.fireStatus:find("via=npc_combat_target",1,true))
  package.loaded.interactions.questReason=function(actor,ambient) if actor==enemy and not ambient then return "background scene" end end
  armed=true
  allyCombat=false
  s.ride.attackerId,s.ride.hitUntil,s.ride.victim=enemy:GetEntityID(),s.ride.age+6,"companion"
  Game.FindEntityByID=function(id) return id.hash==88 and enemy or car end
  assert(ride.update(s,player,2) and s.ride.fireStatus:find("via=hit_companion",1,true))
  assert(ride.exitVehicle(s,player) and s.ride.leaveRequested)
  assert(ride.update(s,player,1) and s.ride.exitCommand and s.boardAttempt==42)
  mount=nil; pose="stand"
  local busy,ended=ride.update(s,player,2)
  assert(ended and not busy and not s.ride and s.boardAttempt==42)
""")
print("PASS: Lua UI + SQLite + companion, trace, restart, two NPCs, two playthroughs, mocked AI and WAV, boarding, failures")
