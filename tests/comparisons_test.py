"""Exercise CSV calculations through the attachment reader, with synthetic inputs only."""
from base64 import b64encode
from io import BytesIO
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from materials import process


MONTHS = "Месяц,Расходы\nНоябрь,1000\nДекабрь,1250\n"
QUARTER = "Месяц,Расходы\nЯнварь,10\nФевраль,20\nМарт,40\nАпрель,50\n"


def ask(question, csv=MONTHS):
    part = dict(kind="document", caption=question, data=b64encode(csv.encode()).decode())
    return process(dict(files=[part]))["text"]


class ComparisonsTest(unittest.TestCase):
    def test_baseline(self):
        answer = ask("На сколько процентов выросли расходы?")
        self.assertIn("выросли на 25%, с 1 000 до 1 250. Разница — 250", answer)
        self.assertIn("строки 2 и 3", answer)

    def test_query_controls_order(self):
        data = "Месяц,Расходы\nДекабрь,1250\nНоябрь,1000\n"
        answer = ask("Как изменились расходы с ноября по декабрь?", data)
        self.assertIn("выросли на 25%", answer)
        self.assertIn("строки 3 и 2", answer)
        self.assertIn("снизились на 20%", ask("Сравни расходы с декабря по ноябрь", data))
        self.assertIn("выросли на 25%", ask("Как изменились расходы в декабре по сравнению с ноябрём?", data))

    def test_month_over_month(self):
        answer = ask("Как изменились расходы в феврале?", QUARTER)
        self.assertIn("выросли на 100%", answer)
        self.assertIn("Январь", answer)
        self.assertIn("Февраль", answer)
        self.assertIn("строки 2 и 3", answer)
        self.assertNotIn("%", ask("Как изменились расходы в январе?", QUARTER))
        self.assertNotIn("%", ask("Как изменились расходы в июле?", QUARTER))
        self.assertNotIn("%", ask("Как изменились расходы в феврале?", QUARTER+"Февраль,30\n"))

    def test_followup_base(self):
        data = "Месяц,Расходы\nМарт,100\nАпрель,110\nМай,150\n"
        self.assertIn("выросли на 50%", ask("А теперь сравни с мартом", data))
        self.assertIn("выросли на 10%", ask("Сравни расходы за март и апрель", data))

    def test_missing_metric(self):
        for question in ("На сколько процентов выросли доходы?", "Сравни выручку", "Сумма продаж за два месяца",
                         "Как изменилась аренда?"):
            result = ask(question)
            self.assertIn("столбц", result)
            self.assertNotIn("%", result)
            self.assertNotIn("250", result)
        data = "Месяц,Доходы,Расходы\nНоябрь,110,10\nДекабрь,100,20\n"
        self.assertIn("выросли на 100%", ask("Как изменились расходы в декабре?", data))
        self.assertNotIn("%", ask("Сравни доходы и расходы", data))

    def test_total_and_units(self):
        question = "Сколько потрачено за два месяца всего?"
        result = ask(question)
        self.assertIn("2 250", result)
        self.assertIn("строки 2 и 3", result)
        self.assertNotIn("₽", result)
        self.assertNotIn("120", ask(question, QUARTER))
        self.assertIn("120", ask("Сумма расходов с января по апрель", QUARTER))
        self.assertIn("2 250", ask(question, MONTHS+"Итого,2250\n"))
        data = "Месяц;Расходы\nНоябрь;10,36 ₽\nДекабрь;10,84 ₽\n"
        self.assertIn("21,2 ₽", ask(question, data))
        self.assertIn("не совпадают", ask(question, data.replace("10,36 ₽", "10,36 USD")))
        self.assertIn("не совпадают", ask("Сравни расходы", data.replace("10,36 ₽", "10,36")))

    def test_boundaries(self):
        self.assertIn("нулевой базе", ask("Сравни расходы", MONTHS.replace("1000", "0")))
        self.assertIn("отрицательная", ask("Сравни расходы", MONTHS.replace("1000", "-1")))
        self.assertNotIn("%", ask("Сравни расходы", MONTHS.replace("1250", "нет")))
        self.assertNotIn("%", ask("Сравни расходы", MONTHS.replace("1250", "=1250")))

    @patch("materials.ocr", return_value="Данные графика")
    def test_local_photo_hint(self, _ocr):
        image = BytesIO()
        Image.new("RGB", (4, 4), "white").save(image, "PNG")
        part = dict(kind="photo", caption="Что на графике?", data=b64encode(image.getvalue()).decode())
        local = process(dict(files=[part]))["text"]
        self.assertIn("модели не отправлял", local)
        self.assertNotIn("/vision", local)
        capable = process(dict(files=[part], vision_available=True))["text"]
        self.assertIn("Разрешаешь", capable)
        self.assertIn("/vision", capable)


if __name__ == "__main__":
    unittest.main()
