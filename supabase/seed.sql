-- Mixart V1. Run the whole file once as the database owner on a verified project.
-- Only new stable codes and their bootstrap audit events are inserted.
begin;
set local search_path = pg_catalog, mixart_private, pg_temp;
set local lock_timeout = '4s';
set local statement_timeout = '30s';

do $catalog$
declare
  expected integer;
  distinct_codes integer;
  added integer;
  logged integer;
  incompatible integer;
begin
  if current_user <> 'postgres' or exists (
    select from pg_class where oid in ('mixart_private.services'::regclass,
      'mixart_private.admin_events'::regclass) and not (relrowsecurity and relforcerowsecurity)
  ) then
    raise exception 'STOP: check the migration owner and Mixart RLS';
  end if;

  -- Serialize short catalog writes. Readers can continue using the prior snapshot.
  lock table mixart_private.services in share row exclusive mode;
  with initial (position, code, category, name_ru, name_kk, format, unit, mode, kzt, online, attributes) as (
    values
    (10, 'A4_BW', 'print', 'A4 · чёрно-белая печать', 'A4 · ақ-қара басып шығару',
     'A4', 'printed_side', 'side', 50, true, '{"paper":"standard","color":"bw","duplex":true,"default":true,"default_sides":1,"default_copies":1}'),
    (20, 'A4_COLOR', 'print', 'A4 · цветная печать', 'A4 · түрлі түсті басып шығару',
     'A4', 'printed_side', 'side', 100, true, '{"paper":"standard","color":"color","duplex":true}'),
    (30, 'A3_BW', 'print', 'A3 · чёрно-белая печать', 'A3 · ақ-қара басып шығару',
     'A3', 'printed_side', 'side', 250, true, '{"paper":"standard","color":"bw","duplex":false}'),
    (40, 'A3_COLOR', 'print', 'A3 · цветная печать', 'A3 · түрлі түсті басып шығару',
     'A3', 'printed_side', 'side', 250, true, '{"paper":"standard","color":"color","duplex":false}'),
    (50, 'A5_BW', 'print', 'A5 · чёрно-белая печать', 'A5 · ақ-қара басып шығару',
     'A5', 'printed_side', 'side', 50, true, '{"paper":"standard","color":"bw","duplex":false}'),
    (60, 'A5_COLOR', 'print', 'A5 · цветная печать', 'A5 · түрлі түсті басып шығару',
     'A5', 'printed_side', 'side', 100, true, '{"paper":"standard","color":"color","duplex":false}'),

    (110, 'A4_GLOSS_200', 'special', 'A4 · глянцевая бумага 200 г/м²', 'A4 · жылтыр қағаз 200 г/м²',
     'A4', 'sheet', 'special_sheet', 300, true, '{"paper":"gloss","gsm":200}'),
    (120, 'A4_GLOSS_240', 'special', 'A4 · глянцевая бумага 240 г/м²', 'A4 · жылтыр қағаз 240 г/м²',
     'A4', 'sheet', 'special_sheet', 400, true, '{"paper":"gloss","gsm":240}'),
    (130, 'A4_GLOSS_300', 'special', 'A4 · глянцевая бумага 300 г/м²', 'A4 · жылтыр қағаз 300 г/м²',
     'A4', 'sheet', 'special_sheet', 500, true, '{"paper":"gloss","gsm":300}'),
    (140, 'A4_MATTE_180_200', 'special', 'A4 · матовая бумага 180–200 г/м²', 'A4 · күңгірт қағаз 180–200 г/м²',
     'A4', 'sheet', 'special_sheet', 300, true, '{"paper":"matte","gsm_min":180,"gsm_max":200}'),
    (150, 'A4_MATTE_260', 'special', 'A4 · матовая бумага 260 г/м²', 'A4 · күңгірт қағаз 260 г/м²',
     'A4', 'sheet', 'special_sheet', 400, true, '{"paper":"matte","gsm":260}'),
    (160, 'A4_MATTE_300', 'special', 'A4 · матовая бумага 300 г/м²', 'A4 · күңгірт қағаз 300 г/м²',
     'A4', 'sheet', 'special_sheet', 500, true, '{"paper":"matte","gsm":300}'),
    (170, 'A4_STICKER_115', 'special', 'A4 · самоклеящаяся бумага 115 г/м²', 'A4 · өздігінен жабысатын қағаз 115 г/м²',
     'A4', 'sheet', 'special_sheet', 400, true, '{"paper":"sticker","gsm":115}'),
    (180, 'A4_STICKER_135', 'special', 'A4 · самоклеящаяся бумага 135 г/м²', 'A4 · өздігінен жабысатын қағаз 135 г/м²',
     'A4', 'sheet', 'special_sheet', 500, true, '{"paper":"sticker","gsm":135}'),
    (190, 'A3_GLOSS', 'special', 'A3 · глянцевая бумага', 'A3 · жылтыр қағаз',
     'A3', 'sheet', 'special_sheet', 800, true, '{"paper":"gloss"}'),
    (200, 'A3_MATTE', 'special', 'A3 · матовая бумага', 'A3 · күңгірт қағаз',
     'A3', 'sheet', 'special_sheet', 800, true, '{"paper":"matte"}'),
    (210, 'A3_STICKER', 'special', 'A3 · самоклеящаяся бумага', 'A3 · өздігінен жабысатын қағаз',
     'A3', 'sheet', 'special_sheet', 900, true, '{"paper":"sticker"}'),
    (220, 'A5_GLOSS', 'special', 'A5 · глянцевая бумага', 'A5 · жылтыр қағаз',
     'A5', 'sheet', 'special_sheet', 300, true, '{"paper":"gloss"}'),

    (310, 'PHOTO_10_15', 'photo', 'Фото 10×15', '10×15 фотосурет',
     '10x15', 'unconfirmed', 'unit', 100, false, '{"manual_review":true}'),
    (320, 'PHOTO_13_18', 'photo', 'Фото 13×18', '13×18 фотосурет',
     '13x18', 'unconfirmed', 'unit', 250, false, '{"manual_review":true}'),
    (330, 'PHOTO_3_4', 'photo', 'Фото 3×4 · комплект из 4', '3×4 фотосурет · 4 данадан тұратын жиынтық',
     '3x4', 'set', 'photo_set', 1000, true, '{"included_photos":4,"min_photos":4,"editing_included":false}'),
    (340, 'PHOTO_3_4_EXTRA', 'photo', 'Дополнительное фото 3×4', 'Қосымша 3×4 фотосурет',
     '3x4', 'photo', 'photo_extra', 100, true, '{"requires_service":"PHOTO_3_4","standalone":false}'),

    (410, 'LAM_A4', 'lamination', 'Ламинирование A4', 'A4 парағын ламинаттау',
     'A4', 'sheet', 'unit', 500, true, '{}'),
    (420, 'LAM_A3', 'lamination', 'Ламинирование A3', 'A3 парағын ламинаттау',
     'A3', 'sheet', 'unit', 800, true, '{}'),
    (430, 'BIND_A4', 'binding', 'Переплёт A4', 'A4 құжатын түптеу',
     'A4', 'document_copy', 'unit', 1000, true, '{}'),
    (440, 'BIND_A3', 'binding', 'Переплёт A3', 'A3 құжатын түптеу',
     'A3', 'document_copy', 'unit', 2000, true, '{}'),
    (450, 'SCAN', 'scanning', 'Сканирование', 'Сканерлеу',
     null, 'unconfirmed', 'unit', 50, false, '{"manual_review":true}'),
    (460, 'EDIT', 'editing', 'Редактирование документов', 'Құжаттарды өңдеу',
     null, 'job', 'manual_from', 100, true, '{"manual_review":true}'),
    (470, 'SLEEVE_A4', 'accessory', 'Прозрачный файл A4', 'A4 мөлдір файл-қапшығы',
     'A4', 'piece', 'unit', 100, true, '{"default_qty":0}')
  ), inserted as (
    insert into mixart_private.services
      (stable_code, category, name_ru, name_kk, format, unit, pricing_mode, price_kzt,
       active, online, sort_order, capabilities)
    select code, category, name_ru, name_kk, format, unit, mode, kzt, true, online, position,
      jsonb_build_object(
        'requires_online_file', mode in ('side','special_sheet','photo_set'),
        'auto_price', online and mode <> 'manual_from'
      ) || case when mode='special_sheet' then '{"duplex":false,"print_included":true}'::jsonb
                else '{}'::jsonb end || attributes::jsonb
    from initial
    on conflict (stable_code) do nothing
    returning *
  ), audit as (
    insert into mixart_private.admin_events (action, service_id, after_data, reason_code)
    select 'bootstrap', s.id, to_jsonb(s), 'catalog_v1' from inserted s
    returning service_id
  )
  select count(*), count(distinct i.code), (select count(*) from inserted),
         (select count(*) from audit),
         count(*) filter (where s.id is not null and
           (s.category,s.format,s.unit,s.pricing_mode) is distinct from (i.category,i.format,i.unit,i.mode))
    into expected, distinct_codes, added, logged, incompatible
    from initial i left join mixart_private.services s on s.stable_code=i.code;

  if expected <> 29 or distinct_codes <> expected or added <> logged or incompatible <> 0 then
    raise exception 'STOP: invalid seed, conflicting catalog identity or incomplete audit';
  end if;
  raise notice 'Mixart catalog: inserted %, preserved %, bootstrap events %', added, expected-added, logged;
end $catalog$;

select stable_code, name_ru, name_kk, format, unit, pricing_mode, price_kzt, active, online, version
from mixart_private.services order by sort_order, stable_code;
commit;
