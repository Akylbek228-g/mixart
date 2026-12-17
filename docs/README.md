# Документация Mixart V1
Пакет подготовлен 17.12.2026 на основе «Основная информация полиграфия.docx» и последующих уточнений в чате. Не заменяет текущий Next.js starter. Содержит требования, не готовый код.

- [REQUIREMENTS.md](REQUIREMENTS.md) — цели, объём V1, функции и критерии пилота.
- [BUSINESS_RULES.md](BUSINESS_RULES.md) — полный тарифный каталог, формулы, состояния, сроки.
- [CATALOG.md](CATALOG.md) — первоначальное заполнение услуг, параметры тарифов и локальные проверки.
- [PRICING.md](PRICING.md) — расчёт предварительной сметы, форматы входа и результата, повторная проверка на сервере.
- [ARCHITECTURE.md](ARCHITECTURE.md) — модули и размещение.
- [DATABASE.md](DATABASE.md) — логическая схема, инварианты и миграции.
- [ACCESS_MATRIX.md](ACCESS_MATRIX.md) — права сотрудников, клиентов и процессов.
- [STATE_MACHINE.md](STATE_MACHINE.md) — переходы, деньги и хранение документов.
- [MIGRATIONS.md](MIGRATIONS.md) — изолированная проверка SQL и восстановление тестовой среды.
- [CLOUD_TESTING.md](CLOUD_TESTING.md) — подготовка проверки на облачном Supabase без Docker, границы разрешений и порядок очистки.
- [DESIGN.md](DESIGN.md) — клиент, оператор, табло, RU/KK.
- [SECURITY.md](SECURITY.md) — доступ, загрузки, очистка, условия запуска.
- [TEST_CASES.md](TEST_CASES.md) — ожидаемые сценарии для тестов, не результаты.
- [ROADMAP.md](ROADMAP.md) — последовательность и открытые решения.
- [AGENT_RULES.md](AGENT_RULES.md) — постоянные правила для Codex, дополняют корневой AGENTS.md.
- [CODEX_START.md](CODEX_START.md) — первый мастер-промпт.
- [CHANGELOG.md](CHANGELOG.md) — история фактических изменений.

## Как начать
Распакуй архив так, чтобы эта папка docs оказалась непосредственно внутри существующего `C:\Users\Akylbek\Projects\mixart`. Не перезаписывай корневой AGENTS.md, README.md, .env.local или другие файлы приложения. Проверь `git status` и `git check-ignore .env.local` в терминале проекта; открой docs/CODEX_START.md, отправь первый промпт Codex. Оставь стандартные разрешения на рабочую папку. После ревизии проверь diff. Не публикуй сайт и не загружай реальные документы.
