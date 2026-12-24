"""Exercise the release in disposable Linux containers. No owner configuration or credentials."""
from datetime import datetime, timezone
from pathlib import Path
import os
import re
import subprocess
import uuid

import handoff_check
from profile import verify

REPORT = Path("artifacts/release/report.md")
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
    run("docker", "compose", "--env-file", "/dev/null", "-f", "compose.yaml", "config", "-q")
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
    pinned = re.search(r"^CHTTPX_REV := (.+)$", Path("bootstrap.mk").read_text(), re.M)[1]
    if VERSIONS["libchttpx"] != pinned:
        raise RuntimeError("unexpected libchttpx revision")
    passed("Собраны builder, emulator и runtime. Проверены профили demo, personal и channel")

    step("Запуск от непривилегированного пользователя и безопасные режимы")
    run("docker", "run", "--rm", "--network", "none", "--read-only",
        "--env-file", "deploy/local.env.example", RUNTIME, "sh", "-ec",
        'test "$(id -u)" != 0; test "$TRADING_MODE" = off; test "$PUBLISH_MODE" = draft; '
        'test "$EXTERNAL_WRITES" = false; test "$TELEGRAM_TRANSPORT" = local; '
        'test ! -e /vault/keys.json; for binary in gateway worker scheduler trade-executor; do '
        'test -x "/usr/local/bin/$binary"; done')
    passed("off, draft, local, внешние записи выключены")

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
                "automations:", "channel:", "controls:", "market:", "simulation:",
                "walt: cancelled before claim", "walt: E10 protection", "integration: filtering"]
    for marker in expected:
        if marker not in log:
            raise RuntimeError("missing suite result "+marker)
    passed("Пройдены миграции, API, SDK, автоматизации, канал, рынок, виртуальные позиции и Walt")
    step("Миграции и повторный запуск после сбоя")
    version = query("atlas_test", "SELECT max(version) FROM atlas_migrations")
    sources = re.findall(r"^\\ir (\d+)_", Path("migrations/apply.sql").read_text(), re.M)
    if int(version) != int(sources[-1]) or int(query("atlas_test", "SELECT count(*) FROM atlas_migrations")) != len(sources):
        raise RuntimeError("incomplete migrations")
    if "restart: persisted update completed once" not in log:
        raise RuntimeError("restart was not verified")
    passed(f"Версия {version}, повторная миграция и восстановление заданий проверены")

    step("Резервная копия и восстановление в пустую БД")
    db("pg_dump", "-U", "atlas_test", "-Fc", "-f", "/tmp/atlas.dump", "atlas_test")
    db("pg_restore", "--list", "/tmp/atlas.dump")
    db("createdb", "-U", "atlas_test", "-T", "template0", "atlas_restore")
    db("pg_restore", "-U", "atlas_test", "--exit-on-error", "-d", "atlas_restore", "/tmp/atlas.dump")
    counts = ("SELECT (SELECT count(*) FROM atlas_migrations),count(*),"
              "count(*) FILTER(WHERE state='queued'),(SELECT count(*) FROM outbox),"
              "(SELECT count(*) FROM external_operations) FROM jobs")
    before = query("atlas_test", counts)
    if before != query("atlas_restore", counts) or int(before.split("|")[2]) < 1:
        raise RuntimeError("restore mismatch")
    passed("Совпали количества миграций, заданий, ожидающих заданий, ответов и внешних операций")


def main():
    render("Проверка начата")
    try:
        build()
        step("Сценарии владельца и анализ проекта через вебхук")
        handoff_check.check(release=True)
        passed("[Урок, доска, одобрение, отчёт, свой шлюз, вопросы модели и предложения задач](../handoff/README.md)")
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
