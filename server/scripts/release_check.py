"""Exercise the release in disposable Linux containers. No owner configuration or credentials."""
from datetime import datetime, timezone
import hashlib
from pathlib import Path
import os
import re
import subprocess
import uuid

import handoff_check
from profile import verify

ARTIFACTS = Path(os.environ.get("ATLAS_RELEASE_ARTIFACTS", "artifacts"))
REPORT = ARTIFACTS / "release/report.md"
PROJECT = "atlas-release-"+uuid.uuid4().hex[:12]
COMPOSE = ["docker", "compose", "--env-file", "/dev/null", "-p", PROJECT, "-f", "tests/compose.yaml"]
CHECK = "atlas-check:release"
RUNTIME = "atlas-runtime:release"
ENV = dict(os.environ, ATLAS_TEST_TAG="release", COMPOSE_PROFILES="", COMPOSE_ENV_FILES="/dev/null")
STEPS = []
VERSIONS = {}


def run(*args):
    result = subprocess.run(args, env=ENV, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if result.returncode:
        # Keep raw output out of the report. Only synthetic tests run here.
        print("\n".join(result.stdout.splitlines()[-24:]), flush=True)
        raise subprocess.CalledProcessError(result.returncode, args)
    return result.stdout.strip()


def step(title):
    print(f"release-check · {title}", flush=True)
    STEPS.append((title, "Ошибка"))


def passed(detail="Пройдено"):
    STEPS[-1] = (STEPS[-1][0], detail)
    render("Проверка продолжается")


def render(result):
    stamp = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
    lines = ["# Проверка выпуска Atlas", "", f"{result} · {stamp}", "",
             "Команда `make release-check` запускает чистую сборку приложения с кэшем зависимостей.",
             "Результаты получены локально в Linux-контейнерах. Удалённый статус GitHub Actions не запрашивался.",
             "", "## Окружение", ""]
    lines.extend(f"- {name} — `{value}`" for name, value in VERSIONS.items())
    lines.extend(["", "## Проверки", "", "| Этап | Результат |", "| --- | --- |"])
    lines.extend(f"| {name} | {detail} |" for name, detail in STEPS)
    lines.extend(["", "## Границы проверки", "",
                  "Код собирается на C17. Тесты Telegram, инструментов, публикаций и Walt используют локальные фикстуры.",
                  "Сквозной прогон работает во внутренней сети Docker. Прямой клиент и OAuth проверяются на loopback.",
                  "Реальные публикации, сделки и обращения к личным аккаунтам выключены.",
                  "Для проверки рабочих API нужны отдельные подключения и согласование владельца. macOS в этот прогон не входит.",
                  "Тест восстановления переносит синтетическую базу. Файлы ключей владельца не подключаются.", ""])
    REPORT.parent.mkdir(parents=True, exist_ok=True)
    temporary = REPORT.with_suffix(".tmp")
    temporary.write_text("\n".join(lines), encoding="utf-8")
    temporary.replace(REPORT)


def build():
    step("Конфигурация Compose и чистая сборка C17")
    run("docker", "compose", "--env-file", "/dev/null", "-f", "compose.legacy.yaml", "config", "-q")
    run(*COMPOSE, "config", "-q")
    verify()
    VERSIONS["Docker"] = run("docker", "version", "--format", "{{.Server.Version}}")
    VERSIONS["Compose"] = run("docker", "compose", "version", "--short")
    for stage, image in (("builder", CHECK), ("emulator", "atlas-emulator:release"), ("runtime", RUNTIME)):
        command = ["docker", "buildx", "build", "--load", "--target", stage, "-t", image]
        if stage == "builder":
            command.extend(["--no-cache-filter", "builder"])
        run(*command, ".")
    details = run("docker", "run", "--rm", "--network", "none", CHECK, "sh", "-ec",
                  "uname -sm; gcc -dumpfullversion; clang-format-19 --version; python3 --version; "
                  "git -C .deps/libchttpx rev-parse HEAD; pkg-config --modversion libcurl libpq jansson")
    labels = ["Платформа", "GCC", "Форматтер", "Python", "libchttpx", "libcurl", "libpq", "Jansson"]
    VERSIONS.update(zip(labels, details.splitlines(), strict=True))
    VERSIONS["Atlas"] = re.search(r"^VERSION := (.+)$", Path("Makefile").read_text(), re.M)[1]
    digest = hashlib.sha256()
    names = run("git", "ls-files", "--cached", "--others", "--exclude-standard", "--",
                "src", "include", "migrations", "scripts", "tests", "deploy", "examples", "Makefile",
                "windows.mk", "bootstrap.mk", "Dockerfile", ".dockerignore", "compose.legacy.yaml").splitlines()
    for name in sorted(names):
        digest.update(name.encode()+b"\0"+hashlib.sha256(Path(name).read_bytes()).digest())
    VERSIONS["Базовая ревизия"] = run("git", "rev-parse", "--short", "HEAD")
    VERSIONS["Исходники и тесты · SHA-256"] = digest.hexdigest()
    pinned = re.search(r"^CHTTPX_REV := (.+)$", Path("bootstrap.mk").read_text(), re.M)[1]
    if VERSIONS["libchttpx"] != pinned:
        raise RuntimeError("unexpected libchttpx revision")
    passed("Собраны builder, emulator и runtime. Проверены профили demo, personal, telegram и channel")

    step("Запуск от непривилегированного пользователя и безопасные режимы")
    run("docker", "run", "--rm", "--network", "none", "--read-only",
        "--env-file", "deploy/local.env.example", RUNTIME, "sh", "-ec",
        'test "$(id -u)" != 0; test "$TRADING_MODE" = off; test "$PUBLISH_MODE" = draft; '
        'test "$EXTERNAL_WRITES" = false; test "$TELEGRAM_TRANSPORT" = local; '
        'test ! -e /vault/keys.json; for binary in gateway worker scheduler trade-executor telegram-poll; do '
        'test -x "/usr/local/bin/$binary"; done')
    run("python3", "-B", "tests/telegram_profile.py", "--release")
    passed("Демо с внешней записью и торговлей в режиме off. Проверен запуск частного профиля в изолированной сети без подключения к Telegram")

    step("Форматирование, unit и smoke")
    run("docker", "run", "--rm", "--network", "none", CHECK, "make", "-s", "fmt-check", "test", "smoke")
    passed()
    step("TSan · unit, рынок, gateway и одновременные OAuth callback")
    log = run("docker", "run", "--rm", "--network", "none", CHECK, "make", "-s", "release-tsan")
    attempts = [int(n) for n in re.findall(r"entered main on attempt (\d+)", log)]
    if len(attempts) != 5:
        raise RuntimeError("incomplete TSan coverage")
    passed(f"Пройдено. Повторов до main — {sum(n-1 for n in attempts)}")


def db(*args):
    return run(*COMPOSE, "exec", "-T", "db", *args)


def query(database, sql):
    return db("psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-U", "atlas_test", "-d", database, "-c", sql)


def integration():
    step("Сквозные сценарии, обновление схемы, SDK, ASan и UBSan")
    run(*COMPOSE, "up", "-d", "--wait", "--no-build", "db", "emulator")
    VERSIONS["PostgreSQL"] = query("atlas_test", "SHOW server_version")
    log = run(*COMPOSE, "run", "--rm", "--no-deps", "-T", "check")
    if any(error in log for error in ("runtime error:", "ERROR: AddressSanitizer", "ERROR: LeakSanitizer")):
        raise RuntimeError("sanitizer diagnostic in integration suite")
    expected = ["upgrade: saved provider", "sdk: separate build", "transport: 5 model protocols",
                "A02: lesson retained", "materials: A03", "dialog: two tool results", "dialog: resumed second step",
                "dialog: typed project tools", "automations:", "channel:", "controls:", "market:", "simulation:",
                "A09: watch outage", "walt: cancelled before claim", "walt: E10 protection", "integration: filtering",
                "MCP: scoped prompts", "Walt: button to isolated executor", "OAuth: public registration", "Telegram: remote receipts"]
    for marker in expected:
        if marker not in log:
            raise RuntimeError("missing suite result "+marker)
    passed("Пройдены миграции, API, SDK, автоматизации, канал, рынок, виртуальные позиции и Walt")
    step("Миграции и повторный запуск после сбоя")
    version = query("atlas_test", "SELECT max(version) FROM atlas_migrations")
    sources = re.findall(r"^\\ir (\d+)_", Path("migrations/telegram/apply.sql").read_text(), re.M)
    if int(version) != int(sources[-1]) or int(query("atlas_test", "SELECT count(*) FROM atlas_migrations")) != len(sources):
        raise RuntimeError("incomplete migrations")
    if "restart: persisted update completed once" not in log:
        raise RuntimeError("restart was not verified")
    passed(f"Версия {version}, повторная миграция и восстановление заданий проверены")

    step("Резервная копия и восстановление в пустую БД")
    restore_check()
    passed("Счётчики и ID совпали. Восстановленный воркер выполнил контрольное задание один раз")


def restore_check():
    # Later suites start workers that can consume the capacity test's last
    # update. Seed an independent pending job after all workers have exited.
    pending = """SELECT enqueue(987650068,987650069,
        '{"kind":"text","topic_id":1,"update_id":1,"text":"restore check"}'::jsonb,1)"""
    if query("atlas_test", pending) != "t":
        raise RuntimeError("could not enqueue the restore test update")
    counts = ("SELECT (SELECT count(*) FROM atlas_migrations),count(*),"
              "count(*) FILTER(WHERE state='queued'),(SELECT count(*) FROM outbox),"
              "(SELECT count(*) FROM external_operations),"
              "count(*) FILTER(WHERE bot_id=987650068 AND update_id=1 AND state='queued') FROM jobs")
    probe = "SELECT id,state,attempt FROM jobs WHERE bot_id=987650068 AND update_id=1"
    before = query("atlas_test", counts)
    original = query("atlas_test", probe)
    if before.split("|")[-1] != "1" or not re.fullmatch(r"[1-9]\d*\|queued\|0", original):
        raise RuntimeError(f"probe missing before backup: counts={before}, job={original}")
    db("pg_dump", "-U", "atlas_test", "-Fc", "-f", "/tmp/atlas.dump", "atlas_test")
    db("pg_restore", "--list", "/tmp/atlas.dump")
    db("createdb", "-U", "atlas_test", "-T", "template0", "atlas_restore")
    db("pg_restore", "-U", "atlas_test", "--exit-on-error", "-d", "atlas_restore", "/tmp/atlas.dump")
    after = query("atlas_restore", counts)
    restored = query("atlas_restore", probe)
    print(f"restore · before={before} job={original}, after={after} job={restored}", flush=True)
    if before != after or original != restored:
        raise RuntimeError("restored counters or pending job differ from backup")
    run(*COMPOSE, "run", "--rm", "--no-deps", "-T", "-e", "PGDATABASE=atlas_restore",
        "check", "python3", "tests/restore.py", original.split("|")[0])
    if query("atlas_test", probe) != original:
        raise RuntimeError("restore worker changed the source database")


def main():
    render("Проверка начата")
    try:
        build()
        step("Сценарии владельца и анализ проекта через вебхук")
        handoff_check.check(release=True, output=ARTIFACTS / "handoff")
        for filename in ("dialogue.md", "notion.md", "lesson.pdf", "models.pdf", "bonds.pdf", "post.txt", "week.pdf"):
            if not (ARTIFACTS / "handoff" / filename).stat().st_size:
                raise RuntimeError("empty handoff artifact "+filename)
        passed("[Поручение, повтор шага после перезапуска, уроки, авторизация доски, два режима доставки и сверка](../handoff/README.md)")
        try:
            integration()
        finally:
            run(*COMPOSE, "down")
    except BaseException:
        render("Проверка не завершена")
        raise
    render("Проверка пройдена")
    print(f"release-check: ok · {REPORT}", flush=True)


if __name__ == "__main__":
    main()
