// Offline only. The optional argument is the local entry point of PGlite.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const { PGlite } = await import(process.argv[2]
  ? pathToFileURL(process.argv[2]).href : "@electric-sql/pglite");
const read = path => readFileSync(new URL(path, import.meta.url), "utf8");
const seed = read("../seed.sql");
const db = new PGlite();
const rows = async sql => (await db.query(sql)).rows;
const catalog = () => rows("select * from mixart_private.services order by stable_code");
const events = () => rows("select * from mixart_private.admin_events order by service_id");

try {
  // Minimal Supabase objects required by the unchanged migrations.
  await db.exec(`
    create role anon;
    create role authenticated;
    create role service_role bypassrls;
    create schema auth;
    create table auth.users(id uuid primary key);
    create function auth.uid() returns uuid language sql as $$
      select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid
    $$;
    create schema storage;
    create table storage.buckets(id text primary key, name text, public boolean, file_size_limit bigint);
    create table storage.objects(bucket_id text);
    alter table storage.objects enable row level security;
  `);
  for (const file of ["20261217000100_schema", "20261217000200_integrity", "20261217000300_access"]) {
    await db.exec(read("../migrations/" + file + ".sql"));
  }

  // A conflicting code must roll back all other inserts and their audit records.
  await db.exec(`insert into mixart_private.services
    (stable_code, category, name_ru, name_kk, unit, pricing_mode, price_kzt)
    values ('EDIT','fixture','Test','Test','test','unit',1)`);
  await assert.rejects(db.exec(seed), /conflicting catalog identity/);
  await db.exec("rollback");
  assert.equal((await catalog()).length, 1);
  assert.equal((await events()).length, 0);
  await db.exec("delete from mixart_private.services where category='fixture'");

  await db.exec(seed);
  const services = await catalog();
  const audit = await events();
  assert.equal(services.length, 29);
  assert.equal(audit.length, services.length);
  assert.deepEqual(await rows("select * from mixart_private.settings"), []);
  const byCode = new Map(services.map(s => [s.stable_code,s]));
  assert.equal(byCode.size, services.length);
  assert.equal(new Set(services.map(s => s.sort_order)).size, services.length);

  // Compare to the approved price table, never use it as runtime input.
  const rules = read("../../docs/BUSINESS_RULES.md").split("## 2.")[0];
  const prices = [...rules.matchAll(/^\| ([A-Z][A-Z0-9_]+) \| [^|]+ \| (от )?(\d+) \|/gm)];
  assert.deepEqual(prices.map(m => m[1]).sort(), [...byCode.keys()]);
  for (const [,code,minimum,price] of prices) {
    const s = byCode.get(code);
    assert.equal(Number(s.price_kzt), Number(price), code);
    assert.equal(s.pricing_mode === "manual_from", Boolean(minimum), code);
    assert.ok(s.active && Number(s.version) === 1 && s.name_ru.trim() && s.name_kk.trim(),code);
    assert.notEqual(s.name_ru,s.name_kk);
    const log = audit.find(e => e.service_id === s.id);
    assert.equal(log.action,"bootstrap");
    assert.equal(log.reason_code,"catalog_v1");
    assert.equal(log.after_data.stable_code,code);
    assert.equal(log.after_data.price_kzt,Number(price));
    const offline = ["PHOTO_10_15","PHOTO_13_18","SCAN"].includes(code);
    assert.equal(s.online,!offline);
    assert.equal(s.capabilities.auto_price,!offline && code !== "EDIT");
    assert.equal(s.capabilities.requires_online_file,["side","special_sheet","photo_set"].includes(s.pricing_mode));
    if (offline) {
      assert.equal(s.unit,"unconfirmed");
      assert.equal(s.capabilities.manual_review,true);
    }
  }
  console.log("OK: atomic rollback, 29 prices, RU/KK, codes, availability and bootstrap audit");

  const group = category => services.filter(s => s.category === category);
  const get = code => byCode.get(code);
  assert.equal(group("print").length,6);
  assert.deepEqual(services.filter(s => s.capabilities.default).map(s => s.stable_code),["A4_BW"]);
  assert.equal(get("A4_BW").capabilities.default_sides,1);
  assert.equal(get("A4_BW").capabilities.default_copies,1);
  for (const s of group("print")) {
    const [format,color] = s.stable_code.split("_");
    assert.equal(s.format,format);
    assert.equal(s.unit,"printed_side");
    assert.equal(s.pricing_mode,"side");
    assert.equal(s.capabilities.color,color.toLowerCase());
    assert.equal(s.capabilities.duplex,format === "A4");
  }
  assert.equal(group("special").length,12);
  for (const s of group("special")) {
    const [format,paper,...gsm] = s.stable_code.split("_");
    const c = s.capabilities;
    assert.equal(s.format,format);
    assert.equal(s.pricing_mode,"special_sheet");
    assert.equal(s.unit,"sheet");
    assert.equal(c.paper,paper.toLowerCase());
    assert.deepEqual([c.gsm,c.gsm_min,c.gsm_max].filter(n => n !== undefined),gsm.map(Number));
    assert.equal(c.duplex,false);
    assert.equal(c.print_included,true);
    assert.ok(!("color" in c));
  }
  const base = get("PHOTO_3_4"), extra = get("PHOTO_3_4_EXTRA");
  assert.equal(base.pricing_mode,"photo_set");
  assert.equal(base.unit,"set");
  assert.equal(base.capabilities.min_photos,4);
  assert.equal(base.capabilities.included_photos,4);
  assert.equal(base.capabilities.editing_included,false);
  assert.equal(extra.pricing_mode,"photo_extra");
  assert.equal(extra.capabilities.requires_service,base.stable_code);
  assert.equal(extra.capabilities.standalone,false);
  assert.equal(extra.format,base.format);
  assert.equal(extra.unit,"photo");
  for (const format of ["A3","A4"]) {
    assert.equal(get("BIND_"+format).unit,"document_copy");
    assert.equal(get("LAM_"+format).unit,"sheet");
  }
  assert.equal(get("SLEEVE_A4").unit,"piece");
  assert.equal(get("SLEEVE_A4").capabilities.default_qty,0);
  assert.equal(get("EDIT").unit,"job");
  assert.equal(get("EDIT").capabilities.manual_review,true);
  await db.exec(seed);
  assert.deepEqual(await catalog(),services);
  assert.deepEqual(await events(),audit);
  console.log("OK: units, paper, defaults, dependent photos, manual pricing and no-op second run");

  // A later service outside V1 must remain untouched, without a synthetic audit record.
  await db.exec(`insert into mixart_private.services
    (stable_code, category, name_ru, name_kk, unit, pricing_mode, price_kzt)
    values ('TEST_OTHER','fixture','Test','Test','test','unit',1)`);
  const withOtherService = await catalog();
  await db.exec(seed);
  assert.deepEqual(await catalog(),withOtherService);
  assert.deepEqual(await events(),audit);

  // Synthetic walk-in order. The installed triggers must supply the actual tariff.
  await db.exec(`
    set search_path = mixart_private, pg_catalog;
    begin;
    insert into settings(version,effective_at,weekly_hours,limits) values(1,now(),'{}','{}');
    insert into orders(channel,locale,settings_id,current_quote_id,preferred_method)
      select 'walk_in','ru',id,gen_random_uuid(),'cash' from settings;
    insert into quotes(id,order_id,version,kind,total_kzt)
      select current_quote_id,id,1,'preliminary',
        (select 2*price_kzt from services where stable_code='A4_BW')+
        (select price_kzt+1 from services where stable_code='EDIT') from orders;
    insert into quote_items(order_id,quote_id,line_no,service_id,service_version,qty,
                            page_count,copies,sides,unit_price_kzt)
      select o.id,o.current_quote_id,1,s.id,s.version,2,2,1,2,1
      from orders o cross join services s where s.stable_code='A4_BW';
    insert into quote_items(order_id,quote_id,line_no,service_id,service_version,qty,unit_price_kzt)
      select o.id,o.current_quote_id,2,s.id,s.version,1,s.price_kzt+1
      from orders o cross join services s where s.stable_code='EDIT';
    commit;
  `);
  const items = () => rows("select * from quote_items order by line_no");
  const snapshot = await items();
  const total = await rows("select total_kzt from quotes");
  assert.equal(snapshot[0].unit_price_kzt,get("A4_BW").price_kzt);
  assert.equal(Number(snapshot[0].subtotal_kzt),2*Number(get("A4_BW").price_kzt));
  assert.equal(snapshot[1].options.minimum_kzt,Number(get("EDIT").price_kzt));
  assert.equal(Number(snapshot[1].unit_price_kzt),snapshot[1].options.minimum_kzt+1);

  await assert.rejects(db.exec(`insert into quote_items
    (order_id,quote_id,line_no,service_id,service_version,qty,unit_price_kzt)
    select o.id,o.current_quote_id,3,s.id,s.version,1,s.price_kzt-1
    from orders o cross join services s where s.stable_code='EDIT'`),/below minimum/);
  await assert.rejects(db.exec(`insert into quote_items
    (order_id,quote_id,line_no,service_id,service_version,qty,page_count,copies,sides)
    select o.id,o.current_quote_id,3,s.id,s.version,1,1,1,2
    from orders o cross join services s where s.stable_code='A4_GLOSS_200'`),/unsupported duplex/);

  // Simulate staff edits only inside this disposable database.
  await db.exec(`
    update services set price_kzt=price_kzt+1, version=version+1, updated_at=clock_timestamp()
      where stable_code='A4_BW';
    update services set active=false, online=false, version=version+1, updated_at=clock_timestamp()
      where stable_code='SLEEVE_A4';
  `);
  const edited = await catalog();
  await db.exec(seed);
  assert.deepEqual(await catalog(),edited);
  assert.deepEqual(await events(),audit);
  assert.deepEqual(await items(),snapshot);
  assert.deepEqual(await rows("select total_kzt from quotes"),total);
  await assert.rejects(db.exec(`insert into quote_items
    (order_id,quote_id,line_no,service_id,service_version,qty,page_count,copies,sides)
    select o.id,o.current_quote_id,3,s.id,1,1,1,1,1
    from orders o cross join services s where s.stable_code='A4_BW'`),/service unavailable or stale/);
  console.log("OK: price/version edits and deactivation preserved, original quote unchanged, stale version rejected");
} finally {
  await db.close();
}
