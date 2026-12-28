"""Opt-in synthetic check, separated from the offline renderer and all default targets."""

import json
import subprocess
import sys

from .planner import compile_plan, demo


def main():
    receipt = {}

    def model(prompt):
        try:
            result = subprocess.run([sys.argv[1], "--one-synthetic-request"], input=prompt, text=True,
                                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=90)
        except subprocess.TimeoutExpired:
            raise TimeoutError from None
        if result.returncode == 2:
            raise SystemExit("Запрос не отправлен. Проверьте согласованный лимит, профиль и тариф Tooken.")
        if result.returncode:
            raise OSError
        receipt.update(json.loads(result.stdout))
        return receipt.pop("answer")

    plan = compile_plan({**demo("R02"), "auto": True}, model=model, budget=1)
    if plan["choice"].get("reserved"):
        raise SystemExit("Исход запроса неизвестен. Сохраните резерв до сверки расходов, не повторяйте автоматически.")
    print(json.dumps({"decision": plan["choice"]["mode"], "mechanic": plan["mechanic"], "usage": receipt},
                     ensure_ascii=False))


if __name__ == "__main__":
    main()
