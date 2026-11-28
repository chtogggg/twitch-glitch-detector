# Инструменты разработки

| Файл | Зачем |
|---|---|
| `md2page.py` | страница артефакта claude.ai из Markdown (README, CHANGELOG, ALERTS): одна колонка, полоса с навигацией, светлая и тёмная тема |
| `build_pages.sh` | все три страницы разом: `bash tools/build_pages.sh <папка>` (и проверка, что секретов на страницах нет) |
| `yolo/` | разметка кадров ИИ и обучение классификатора «игра / не игра» (`tools/yolo/README.md`) |
| `history_backfill.py` | перенос прошлых событий из журнала сервиса в учёт `history.csv` (`TECHDOC.md`, раздел 16). Из папки сервиса: `python3 -I tools/history_backfill.py --dry-run` - сводка, без `--dry-run` - дописать. Повторный запуск безопасен |
| `history_report.py` | отчёт по каналам из учёта `history.csv`: пять таблиц JSON за последние 30 дней (`TECHDOC.md`, раздел 16). `python3 -I tools/history_report.py --history detectors/.supervisor/history.csv --out <папка>` |
| `history_report_page.html` | исходник страницы отчёта с графиками - панели на claude.ai (ссылка - `local/links.json`, ключ `report`). Таблицы на ней - файлы из `history_report.py` |
| `techdoc_check.py` | `TECHDOC.md` соответствует коду: все промпты vision дословно, версия в шапке. `python3 -I tools/techdoc_check.py` |

Страницы публикует Claude инструментом Artifact - каждую по её url из `CLAUDE.md`
(раздел «Артефакты на claude.ai»). Без url создаётся новый артефакт с новой ссылкой.
