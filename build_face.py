"""Build a native jaw input from the player's installed REDengine face graphs."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


def patch_graph(document):
    root = document["Data"]["RootChunk"]
    handles = {}
    def visit(value):
        if isinstance(value, dict):
            if "HandleId" in value and "Data" in value:
                handles[str(value["HandleId"])] = value["Data"]
            for item in value.values():
                visit(item)
        elif isinstance(value, list):
            for item in value:
                visit(item)
    visit(root)
    def nodes(kind):
        return [(key, data) for key, data in handles.items() if data.get("$type") == kind]
    def cname(value):
        return {"$type": "CName", "$storage": "string", "$value": value}
    (_, solver), = nodes("animAnimNode_Sermo")
    input_id, template = nodes("animAnimNode_FloatInput")[0]
    mod_id, modifier = nodes("animAnimNode_FloatTrackModifier")[0]
    n = max(map(int, handles)) + 1
    previous = solver["inputLink"]["node"]
    def track(name):
        return {"$type": "animNamedTrackIndex", "name": cname(name)}
    first = n
    wires = [("nct_speech", "source", "lipSyncEnvelope"),
             ("nct_speech", "direction", "jaw_mid_openLipsyncPoseOutput")]
    for field, poses in (("direction", ("lips_together_up", "lips_together_dn")),
                         ("source", ("lips_l_purse", "lips_r_purse")),
                         ("intensity", ("lips_l_funnel", "lips_r_funnel"))):
        wires.extend(("nct_lips", field, pose + "LipsyncPoseOutput") for pose in poses)
    for group, field, target in wires:
        driver = {"HandleId": str(n), "Data": dict(template, group=cname(group), name=cname(field))}
        previous = {"HandleId": str(n+1), "Data": dict(modifier,
            floatTrack=track(target), inputFloatTrack=track("None"),
            operationType="Add", floatInputNode={"$type": "animFloatLink", "node": driver},
            poseInputNode={"$type": "animPoseLink", "node": previous})}
        n += 2
    solver["inputLink"]["node"] = previous
    for group in ("nct_speech", "nct_lips"):
        root["animFeatures"].append(dict(root["animFeatures"][0],
            className=cname("animAnimFeature_Bump"), name=cname(group)))
    if any(str(i.get("HandleId", i.get("HandleRefId"))) in {input_id, mod_id} for i in root["nodesToInit"]):
        root["nodesToInit"].extend({"HandleRefId": str(i)} for i in range(first, n))


def build(cli, game):
    with tempfile.TemporaryDirectory() as work:
        work = Path(work)
        raw, package, output = (work / s for s in ("raw", "NightCityTalkFace", "out"))
        raw.mkdir()
        output.mkdir()
        def run(*args):
            subprocess.run([cli, *args], check=True)
        run("unbundle", game / "archive/pc/content", "-gp", game, "-w", "*_average_sermo.animgraph", "-o", raw)
        files = sorted(raw.rglob("*_average_sermo.animgraph"))
        if not files:
            raise RuntimeError("WolvenKit не извлёк лицевые графы. Проверьте путь игры и версию CLI.")
        for path in files:
            if "base" not in path.parts or path.parent.name != "_facial_graphs":
                continue
            stage = work / path.stem
            stage.mkdir()
            run("convert", "serialize", path, "-o", stage)
            source, = stage.rglob("*.json")
            doc = json.loads(source.read_text(encoding="utf-8-sig"))
            patch_graph(doc)
            source.write_text(json.dumps(doc, ensure_ascii=False), encoding="utf-8")
            restored = stage / "compiled"
            restored.mkdir()
            run("convert", "deserialize", source, "-o", restored)
            compiled, = restored.rglob("*.animgraph")
            target = package.joinpath(*path.parts[path.parts.index("base"):])
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(compiled, target)
        if not any(package.rglob("*.animgraph")):
            raise RuntimeError("Подходящие графы не найдены.")
        run("pack", package, "-o", output)
        archive, = output.glob("*.archive")
        if archive.stat().st_size == 0:
            raise RuntimeError("WolvenKit вернул пустой архив.")
        dest = game / "archive/pc/mod/NightCityTalkFace.archive"
        dest.parent.mkdir(parents=True, exist_ok=True)
        temp = dest.with_suffix(".tmp")
        shutil.copyfile(archive, temp)
        os.replace(temp, dest)
        print("Установлен", dest)


def choose_cli():
    name = "WolvenKit.CLI.exe"
    candidate = shutil.which(name)
    while True:
        if not candidate:
            candidate = input("Путь к WolvenKit.CLI.exe: ").strip().strip('"')
        path = Path(candidate)
        if candidate and path.is_dir():
            path = path / name
        if path.name.casefold() == name.casefold() and path.is_file():
            return path.resolve()
        if path.name.casefold() == "wolvenkit.exe":
            print("Вы выбрали графический редактор WolvenKit.exe.")
        print("Распакуйте WolvenKit.Console для Windows и укажите файл WolvenKit.CLI.exe.")
        candidate = None


if __name__ == "__main__":
    game = Path(__file__).resolve().parent.parents[5]
    build(choose_cli(), game)
