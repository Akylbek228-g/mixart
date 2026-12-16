# PostgreSQL — логическая модель
Это проект схемы, не готовая миграция. Codex должен предложить SQL и проверить ограничения/индексы/права, прежде чем применять. Существующий Supabase Auth сохраняется. Учебная test_orders удалена пользователем. Использовать UUID, timestamptz, integer/bigint для KZT (проверки пределов), FK, CHECK, unique, индексы. Не использовать float для денег. Поля ниже минимальны, допустима нормализация.

| Таблица | Назначение и ключевые поля |
|---|---|
| staff | user_id → auth.users, role (operator/business_admin), active, display_name, created_at; отдельно технический доступ к инфраструктуре |
| services | id, stable_code unique, category, name_ru, name_kk, format, unit, pricing_mode, price_kzt, active, sort_order, capabilities, updated_at |
| settings | версия настроек, часы/исключения, лимиты, расписание очистки, контакты, остановка приёма; типизированные настройки |
| orders | id, pickup_code (строка), board_code (случайный), channel (online/walk_in/whatsapp/telegram), locale, status, current_quote_id, accepted_quote_id, version, created_at, requested_pickup_at/ASAP, confirmed_pickup_at, scheduled_print_at, payment_due_at, approval_due_at, issued_at, cancelled_at, cleanup_hold_until/reason, assigned_staff_id |
| order_contacts | order_id, name, normalized_phone, consent_version, consent_at; отделить от финансовых данных для обезличивания |
| order_access | order_id, token_hash unique, created_at, expires_at, revoked_at; токен только при выдаче, не логировать |
| order_files | id, order_id, generated object_key unique, original_name (временно), size, mime, kind original/edited, scan_state, delete_after, deleted_at, deletion_state; закрытый bucket |
| upload_sessions | id, expiry, quota, session binding, idempotency key, state; манифест/резервирование отдельных объектов; удаление незавершённых |
| quotes | id, order_id, version, total_kzt, state (proposed/accepted/superseded), created_by, created_at, accepted_at, acceptance_channel, reason; immutable после публикации |
| quote_items | id, quote_id, file_id nullable, service_id, service snapshot/code/name/unit/price, qty, page_range, page_count, copies, sides, subtotal, comment; допуслуга без файла возможна |
| payments | id, order_id, quote_id nullable, event (payment/refund), amount_kzt positive, method, recorded_by, recorded_at, external_ref nullable, reason, idempotency_key unique; не удалять |
| order_events | id, order_id, actor_type/id, event_type, time, minimal structured detail (без файлов/токенов); версии и причины, не хранить лишние PII |
| notification_tasks | id, order_id, event/version, type, locale, due_at, state, sent_at, sent_by; уникальность по событию; не сохранять токен в тексте |
| cleanup_jobs | id/object reference, due_at, state, attempts, error_code, completed_at; повторяемое удаление, без личных данных в логах |

## Инварианты
- Уникальный код выдачи для активных заказов с суффиксом, выдавать в транзакции с блокировкой/уникальным ограничением и повтором. Board code — независимый случайный уникальный код. UUID не заменяет проверку доступа.
- Сметы и денежные операции не переписываются задним числом. Суммы строк валидируются, сумма сметы совпадает с суммой строк. Статус оплаты вычисляется из журнала и текущей согласованной суммы (отдельная ручная отметка счёта). Нельзя печатать без достаточной оплаты. Защита от переплаты/возврата сверх поступлений и двойных записей, требовать причины исключений. Обязательная атомарность состояния, аудита и финансовых операций.
- Optimistic locking `version` или блокировки транзакции при изменениях. Идемпотентность создания заказа и записи оплаты. После повторной отправки вернуть исходный результат, если параметры совпали; иначе конфликт.
- Ссылка сметы должна принадлежать тому же заказу; ссылка файла позиции — тому же заказу. Проверять принадлежность в БД/сервере. Не каскадировать удаление файлов на деньги; сохранять необходимые обезличенные данные.
- Индексы: status + confirmed/requested pickup, created_at, active pickup_code, token_hash, order_id у дочерних таблиц, payment recorded_at, notification/cleanup due_at. Запросы очереди с пагинацией.
- Прямой доступ anon/authenticated к приватным таблицам по умолчанию запрещён. Явные grants + RLS при необходимости, никакого `USING(true)` для заказов. Сотрудники только по active staff role; клиент через проверенный серверный токен/ограниченный endpoint. SECURITY DEFINER только при необходимости: фиксированный search_path, квалифицированные имена, отозвать PUBLIC execute, узкие grants. Не раскрывать private schema через Data API.

## Миграции и seed
001 schema/constraints; 002 grants/RLS/storage; 003 транзакционные функции; 004 каталог/настройки (идемпотентный seed или миграция). Конкретное разбиение уточнить после ревизии репозитория. Не выполнять удалённо автоматически. Начальное назначение роли сотруднику — вручную по подтверждённому auth UUID (не hardcode email/пароли). Синтетические данные отдельно от каталога; не добавлять в production. План отката и проверка миграций на пустой тестовой БД.
