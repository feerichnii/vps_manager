#!/usr/bin/env python3
"""Сверяет ServerBinaries/manifest.json с файлами rulesd для amd64 и arm64.

Код выхода 1, если нет архитектуры, файла или digest не совпадает.
`--self-test` собирает временный каталог, портит digest и проверяет, что сверка падает.
"""
import hashlib
import json
import pathlib
import sys
import tempfile


ARCHES = ("amd64", "arm64")


def verify(directory: pathlib.Path) -> None:
    manifest_path = directory / "manifest.json"
    if not manifest_path.is_file():
        raise SystemExit(f"нет {manifest_path}")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    files = manifest.get("files")
    if not isinstance(files, dict):
        raise SystemExit("в manifest нет files")
    for arch in ARCHES:
        entry = files.get(arch)
        if not isinstance(entry, dict):
            raise SystemExit(f"в manifest нет {arch}")
        name = entry.get("file")
        expected = str(entry.get("sha256", "")).lower()
        if not name or len(expected) != 64:
            raise SystemExit(f"неполная запись {arch}")
        path = directory / name
        if not path.is_file():
            raise SystemExit(f"нет файла {name}")
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise SystemExit(f"digest {name} не совпадает с manifest")
        size = entry.get("size")
        if size is not None and size != path.stat().st_size:
            raise SystemExit(f"размер {name} не совпадает с manifest")


def self_test() -> None:
    with tempfile.TemporaryDirectory() as raw:
        directory = pathlib.Path(raw)
        files = {}
        for arch in ARCHES:
            name = f"rulesd_linux_{arch}"
            data = f"binary-{arch}".encode()
            (directory / name).write_bytes(data)
            files[arch] = {"file": name, "sha256": hashlib.sha256(data).hexdigest(), "size": len(data)}
        (directory / "manifest.json").write_text(json.dumps({"rulesd": "test", "api": 1, "files": files}), encoding="utf-8")
        verify(directory)
        files["arm64"]["sha256"] = "0" * 64
        (directory / "manifest.json").write_text(json.dumps({"rulesd": "test", "api": 1, "files": files}), encoding="utf-8")
        try:
            verify(directory)
        except SystemExit:
            return
        raise SystemExit("испорченный manifest прошёл проверку")


def main() -> None:
    if sys.argv[1:] == ["--self-test"]:
        self_test()
        return
    if len(sys.argv) != 2:
        raise SystemExit("usage: verify_manifest.py DIR | --self-test")
    verify(pathlib.Path(sys.argv[1]))


if __name__ == "__main__":
    main()
