#!/usr/bin/env python3
"""Regenerates THIRD_PARTY_NOTICES.md from Package.resolved and the resolved checkouts.

Run `make project` (or `make resolve`) first so build.noindex/SourcePackages/checkouts exists, then `make notices`.
"""
import json
import pathlib
import sys

root = pathlib.Path(__file__).resolve().parent.parent
resolved = json.loads((root / "Package.resolved").read_text())
checkouts = root / "build.noindex" / "SourcePackages" / "checkouts"
if not checkouts.exists():
    sys.exit("build.noindex/SourcePackages/checkouts не найден: сначала выполните `make resolve`")

# Direct dependencies of the app; everything else is transitive.
DIRECT = {"citadel", "swiftterm", "swift-nio-ssh", "swift-nio", "swift-crypto"}
PURPOSE = {
    "swift-argument-parser": "только на этапе сборки (генератор данных SwiftTerm)",
    "h": "только на этапе сборки (инструменты SwiftTerm)",
    "swift-png": "только на этапе сборки (инструменты SwiftTerm)",
}


def find(directory: pathlib.Path, prefixes):
    for item in sorted(directory.iterdir()):
        if item.is_file() and any(item.name.upper().startswith(p) for p in prefixes):
            return item
    return None


def kind(text: str) -> str:
    return "Apache-2.0" if "Apache License" in text[:400] else "MIT"


packages = []
for pin in sorted(resolved["pins"], key=lambda p: p["identity"]):
    identity = pin["identity"]
    folder = next((d for d in checkouts.iterdir() if d.name.lower() == identity), None)
    if folder is None:
        continue
    license_file = find(folder, ("LICENSE", "LICENCE", "COPYING"))
    notice_file = find(folder, ("NOTICE",))
    license_text = license_file.read_text(errors="replace").strip() if license_file else ""
    packages.append({
        "identity": identity,
        "name": folder.name,
        "version": pin["state"].get("version", pin["state"].get("revision", "")[:8]),
        "url": pin["location"],
        "license": kind(license_text) if license_text else "?",
        "text": license_text,
        "notice": notice_file.read_text(errors="replace").strip() if notice_file else "",
        "direct": identity in DIRECT,
        "note": PURPOSE.get(identity, ""),
    })

out = []
out.append("# Лицензии сторонних компонентов\n")
out.append("VPS Manager распространяется по лицензии MIT (файл `LICENSE`). Приложение использует перечисленные ниже "
           "библиотеки. Файл создаётся скриптом `scripts/generate_notices.py` из `Package.resolved`; "
           "при обновлении зависимостей его нужно пересоздать (`make notices`).\n")
out.append("| Компонент | Версия | Лицензия | Использование |")
out.append("|---|---|---|---|")
for p in packages:
    use = p["note"] or ("прямая зависимость" if p["direct"] else "транзитивная зависимость")
    out.append(f"| [{p['name']}]({p['url'].removesuffix('.git')}) | {p['version']} | {p['license']} | {use} |")
out.append("")

apache_done = False
for p in packages:
    out.append(f"## {p['name']} {p['version']} ({p['license']})\n")
    out.append(f"Источник: {p['url']}\n")
    if p["license"] == "Apache-2.0":
        if not apache_done:
            out.append("Текст лицензии Apache-2.0 приведён один раз ниже, в конце файла (одинаков для всех компонентов с этой лицензией).\n")
        if p["notice"]:
            out.append("Уведомление (NOTICE):\n")
            out.append("```text\n" + p["notice"] + "\n```\n")
    else:
        out.append("```text\n" + p["text"] + "\n```\n")
    if p["license"] == "Apache-2.0":
        apache_done = True

apache = next((p["text"] for p in packages if p["license"] == "Apache-2.0"), "")
if apache:
    out.append("## Apache License 2.0\n")
    out.append("```text\n" + apache + "\n```\n")

(root / "THIRD_PARTY_NOTICES.md").write_text("\n".join(out))
print(f"THIRD_PARTY_NOTICES.md: {len(packages)} компонентов")
