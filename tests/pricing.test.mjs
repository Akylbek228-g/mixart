import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { calculateQuote, recalculateQuote } from "../modules/pricing/index.ts";

// Test fixture only: read the V1 VALUES rows, never ship the seed with the application.
const seed = readFileSync(new URL("../supabase/seed.sql", import.meta.url), "utf8");
const values = seed.split("    values")[1].split("), inserted as")[0];
const catalog = [...values.matchAll(/\((\d+), '([^']+)', '([^']+)', '([^']+)', '([^']+)',\s+(null|'[^']+'), '([^']+)', '([^']+)', (\d+), (true|false), '(\{[^']+\}|\{\})'\)/g)]
  .map(([, id, stable_code, category, name_ru, name_kk, format, unit, pricing_mode, price, online, attributes]) => ({
    id: "00000000-0000-4000-8000-" + id.padStart(12,"0"), version: 1, stable_code,
    name_ru, name_kk, category, format: format === "null" ? null : format.slice(1,-1),
    unit, pricing_mode, price_kzt: Number(price), active: true, online: online === "true",
    capabilities: {
      auto_price: online === "true" && pricing_mode !== "manual_from",
      ...(pricing_mode === "special_sheet" ? { print_included: true, duplex: false } : {}),
      ...JSON.parse(attributes),
    },
  }));
assert.equal(catalog.length, 29, "Check seed fixture format");
const changed = (code, patch) => catalog.map(s => s.stable_code === code ? { ...s, ...patch } : s);
const order = (...documents) => ({ documents });
const service = (code, qty) => qty === undefined ? { code } : { code, qty };
const print = (totalPages, runs, services = [], id = "doc") => ({ kind: "print", id, totalPages, runs, services });
const run = (code, options = {}) => ({ code, ...options });
const simple = (pages, options = {}, services = []) => order(print(pages, [run("A4_BW",options)],services));
const photo = (...counts) => ({
  kind: "photo", id: "image", sets: counts.map((count, i) => ({ id: "set-" + i, count })),
});
const invalid = (result, code) => {
  assert.equal(result.ok, false);
  assert.equal(result.errors[0].code, code);
  assert.ok(result.errors[0].path);
  assert.ok(!("total_kzt" in result));
};
function good(input, price, rates = catalog) {
  const result = calculateQuote(input, rates);
  assert.equal(result.ok, true, JSON.stringify(result.errors));
  assert.equal(result.total_kzt, price);
  assert.equal(result.kind, "preliminary");
  const lines = result.breakdown.flatMap(d => d.items);
  assert.equal(lines.reduce((sum, item) => sum + item.subtotal_kzt, 0), price);
  assert.deepEqual(lines.map(i => i.line_no), lines.map((_,i) => i+1));
  assert.deepEqual(recalculateQuote(input, rates, result.versions), result);
  return result;
}

for (const [name, input, price, sides, sheets] of [
  ["P01", simple(18), 900, 18, 18],
  ["P02", order(print(10,[run("A4_COLOR")])), 1000, 10, 10],
  ["P03", simple(20,{sides:2}), 1000, 20, 10],
  ["P04", simple(15,{copies:3,sides:2}), 2250, 45, 24],
  ["15 pages simplex", simple(15,{copies:3}), 2250, 45, 45],
  ["P05", order(print(2,[run("A4_GLOSS_200")])), 600, 2, 2],
  ["P06", simple(20,{},[service("BIND_A4")]), 2000, 20, 20],
  ["P07", order(print(1,[run("A4_COLOR")],[service("LAM_A4")])), 600, 1, 1],
  ["P08", simple(10,{},[service("EDIT")]), 600, 10, 10],
  ["P09", order(photo(4)), 1000, 0, 0],
  ["P10", order(photo(6)), 1200, 0, 0],
  ["P11", order(print(3,[run("A3_COLOR")])), 750, 3, 3],
  ["P12", simple(18,{},[service("SLEEVE_A4",2)]), 1100, 18, 18],
  ["P13", order(
    print(15,[run("A4_BW",{copies:2})],[],"a"),
    print(8,[run("A4_COLOR")],[],"b"),
    print(1,[run("A4_COLOR")],[],"c"),
  ), 2400, 39, 39],
  ["P14", order(print(40,[run("A4_BW",{range:"1–9,13–40"}),run("A4_COLOR",{range:"10-12"})])), 2150, 40, 40],
  ["P15", order(print(2,[run("A3_MATTE")]),print(1,[run("A5_GLOSS")],[],"other")), 1900, 3, 3],
  ["P17", simple(20,{range:"1–18, 20"}), 950, 19, 19],
  ["P21", simple(15,{sides:2,copies:3},[service("LAM_A4")]), 14250, 45, 24],
  ["duplex rounds each copy", simple(5,{copies:2,sides:2}), 500, 10, 6],
]) {
  test(name, () => {
    const result = good(input, price);
    assert.equal(result.printed_sides,sides);
    assert.equal(result.physical_sheets,sheets);
    assert.equal(result.price_kind,name === "P08" ? "from" : "estimate");
  });
}

test("P08: manual price remains a lower bound", () => {
  const r = good(order({...photo(4), services:[service("EDIT")]}),1100);
  assert.equal(r.requires_review,true);
  assert.equal(r.price_kind,"from");
  assert.equal(r.warnings[0].code,"MANUAL_PRICE");
  assert.deepEqual(r.breakdown[0].items[1].options,{minimum_kzt:100,from:true});
});

test("P13: group totals, tariff identity, ranges and page count", () => {
  const r = good(order(
    print(20,[run("A4_BW",{range:"10 — 12, 8, 1–5",pageCount:9})]),
    print(1,[run("A4_COLOR")],[],"b"),
  ),550);
  assert.deepEqual(r.breakdown.map(d => d.subtotal_kzt),[450,100]);
  const [item] = r.breakdown[0].items;
  assert.equal(item.page_range,"{[1,6),[8,9),[10,13)}");
  assert.equal(item.service_id,catalog[0].id);
  assert.equal(item.service_version,1);
  assert.equal(item.page_count,9);
  assert.equal(item.qty,9);
  assert.equal(item.unit_price_kzt,50);
  assert.equal(item.document_id,"doc");
});

test("ordinary A3/A5 color and BW, duplex comes from the catalog", () => {
  for (const code of ["A3_BW","A3_COLOR","A5_BW","A5_COLOR"]) {
    good(order(print(1,[run(code)])),catalog.find(s => s.stable_code === code).price_kzt);
    invalid(calculateQuote(order(print(1,[run(code,{sides:2})])),catalog),"DUPLEX_UNAVAILABLE");
  }
});

const specials = catalog.filter(s => s.pricing_mode === "special_sheet");
assert.equal(specials.length,12);
for (const s of specials) {
  test("P20: " + s.stable_code + " includes printing", () => {
    const r = good(order(print(3,[run(s.stable_code,{copies:2})])),6*s.price_kzt);
    const [item] = r.breakdown[0].items;
    assert.equal(item.qty,6);
    assert.equal(item.options.print_included,true);
    assert.ok(!("color" in item.options));
    assert.equal(item.options.gsm,s.capabilities.gsm);
    assert.equal(item.options.gsm_min,s.capabilities.gsm_min);
    assert.equal(item.options.gsm_max,s.capabilities.gsm_max);
    invalid(calculateQuote(order(print(1,[run(s.stable_code,{sides:2})])),catalog),"DUPLEX_UNAVAILABLE");
  });
}

test("P16/P28: positive integers only", () => {
  for (const n of [0,-1,1.5,NaN,Infinity,-Infinity,"2",null]) {
    for (const input of [simple(n),simple(1,{copies:n}),order(photo(n)),simple(1,{},[service("LAM_A4",n)])]) {
      invalid(calculateQuote(input,catalog),"INVALID_QUANTITY");
    }
  }
  for (const n of [1,2,3]) invalid(calculateQuote(order(photo(n)),catalog),"PHOTO_MINIMUM");
});

test("P18/P19: strict range validation, contradictions and repeats", () => {
  for (const range of [""," ",",1","1,","1,,3","5–1","0","-1","1.5","1 2","1e3","1:2","1--2",null]) {
    invalid(calculateQuote(simple(10,{range}),catalog),"INVALID_RANGE");
  }
  for (const range of ["1–5,3","1-2,2-3","8,8","3-9,1-4"]) {
    invalid(calculateQuote(simple(10,{range}),catalog),"OVERLAP");
  }
  invalid(calculateQuote(simple(20,{range:"1-21"}),catalog),"OUT_OF_BOUNDS");
  invalid(calculateQuote(simple(50,{range:"1-50",pageCount:5}),catalog),"PAGE_COUNT_MISMATCH");
  invalid(calculateQuote(simple(4,{pageCount:3}),catalog),"PAGE_COUNT_MISMATCH");
  const r = good(simple(undefined,{range:"1,3"}),100);
  assert.equal(r.requires_review,true);
  assert.equal(r.warnings[0].code,"UNKNOWN_PAGE_COUNT");
});

test("P20: never combine special and ordinary rates for the same pages", () => {
  const paper = run("A4_MATTE_260",{range:"2-3"});
  for (const repeatConfirmed of [true,false]) {
    invalid(calculateQuote(order(print(5,[run("A4_BW",{repeatConfirmed}),paper])),catalog),"DOUBLE_CHARGE");
  }
  invalid(calculateQuote(order(print(1,[run("A4_GLOSS_200",{color:"bw"})])),catalog),"UNEXPECTED_FIELD");
  good(order(print(3,[run("A4_BW",{range:"1"}),paper])),850);
});

test("between runs: intersection requires explicit reprint, mixed duplex is manual", () => {
  const first = run("A4_BW",{range:"1-3",sides:2});
  const second = run("A4_COLOR",{range:"3–4"});
  invalid(calculateQuote(order(print(4,[first,second])),catalog),"OVERLAP");
  const r = good(order(print(4,[first,{...second,repeatConfirmed:true}])),350);
  assert.equal(r.requires_review,true);
  assert.equal(r.warnings[0].code,"MIXED_DUPLEX");
  assert.equal(r.breakdown[0].items[1].options.repeat_confirmed,true);
});

test("binding per copy, lamination selected by physical sheet, sleeves default to zero", () => {
  const addons = [service("BIND_A4"),service("LAM_A4",3),service("SLEEVE_A4"),service("SLEEVE_A4",0)];
  const r = good(simple(5,{copies:2,sides:2},addons),4000);
  assert.deepEqual(r.breakdown[0].items.map(i => i.qty),[10,2,3]);
  assert.ok(!("SLEEVE_A4" in r.versions));
  good(order(print(2,[run("A3_BW")],[service("LAM_A3"),service("BIND_A3")])),4100);
  const handover = good({documents:[],services:[service("BIND_A4",1)]},1000);
  assert.equal(handover.breakdown[0].document_id,null);
  assert.equal(handover.warnings[0].code,"PHYSICAL_HANDOVER");
});

test("format and available quantities are checked across add-ons", () => {
  for (const services of [
    [service("LAM_A3")], [service("BIND_A3")], [service("LAM_A4",4)], [service("BIND_A4",2)],
    [service("LAM_A4",2),service("LAM_A4",2)], [service("A4_BW")],
  ]) invalid(calculateQuote(simple(5,{sides:2},services),catalog),"INCOMPATIBLE");
  invalid(calculateQuote(order({...photo(4),services:[service("LAM_A4",1)]}),catalog),"INCOMPATIBLE");
  invalid(calculateQuote(simple(1,{},[service("SLEEVE_A4",-1)]),catalog),"INVALID_QUANTITY");
});

test("P22: malformed requests and browser money fields are rejected", () => {
  for (const input of [null,{},[],{documents:[null]},order(print(1,[null])),{documents:[],services:[null]}]) {
    invalid(recalculateQuote(input,catalog,{}),"INVALID_INPUT");
  }
  for (const input of [
    {...simple(1),total_kzt:1},simple(1,{unit_price_kzt:1}),simple(1,{subtotal:1}),
    simple(1,{service_version:1}),simple(1,{},[{code:"EDIT",price:1}]),
    {...simple(1),catalog:[]},
  ]) invalid(recalculateQuote(input,catalog,{A4_BW:1,EDIT:1}),"UNEXPECTED_FIELD");
  invalid(calculateQuote(order(),catalog),"EMPTY_QUOTE");
  invalid(calculateQuote(order(print(1,[run("A4_BW")]),print(2,[run("A4_BW")])),catalog),"DUPLICATE_ID");
});

test("P23: independent snapshots, authoritative prices, stale/missing versions", () => {
  const input = simple(2);
  const before = good(input,100);
  const rates = changed("A4_BW",{price_kzt:"75",version:"2"});
  for (const versions of [undefined,null,{},before.versions,{A4_BW:2,EDIT:1},{A4_BW:"2.0"}]) {
    invalid(recalculateQuote(input,rates,versions),"STALE_VERSION");
  }
  const after = good(input,150,rates);
  assert.equal(after.breakdown[0].items[0].service_version,2);
  assert.equal(before.total_kzt,100);
  const adjusted = changed("EDIT",{price_kzt:160});
  good(simple(1,{},[service("EDIT")]),210,adjusted);
  const recalculated = recalculateQuote(input,changed("A4_BW",{price_kzt:65}),before.versions);
  assert.equal(recalculated.total_kzt,130);
  assert.deepEqual(calculateQuote(input,catalog),before);
});

test("P24: unconfirmed photo formats, scanning, inactive and unknown services", () => {
  for (const code of ["SCAN","PHOTO_10_15","PHOTO_13_18"]) {
    invalid(calculateQuote(order(print(1,[run(code)])),catalog),"OFFLINE");
    invalid(calculateQuote(simple(1,{},[service(code,1)]),catalog),"OFFLINE");
  }
  invalid(calculateQuote(simple(2),changed("A4_BW",{active:false})),"INACTIVE");
  invalid(calculateQuote(simple(2),changed("A4_BW",{online:false})),"OFFLINE");
  invalid(calculateQuote(order(print(1,[run("OTHER")])),catalog),"UNKNOWN_SERVICE");
  invalid(calculateQuote(simple(1),[...catalog,catalog[0]]),"INVALID_CATALOG");
  for (const price_kzt of [0,1.1,NaN,Infinity,"50.0",Number.MAX_SAFE_INTEGER+1]) {
    invalid(calculateQuote(simple(1),changed("A4_BW",{price_kzt})),"INVALID_CATALOG");
  }
});

test("P25/P27: each set owns its extras in the same document", () => {
  const r = good(order(photo(4,5,6)),3300);
  assert.deepEqual(r.breakdown[0].items.map(i => [i.options.set_id,i.qty,i.options.base_line_no]),[
    ["set-0",1,undefined],["set-1",1,undefined],["set-1",1,2],
    ["set-2",1,undefined],["set-2",2,4],
  ]);
  good(order(photo(4,4)),2000);
  good(order(photo(5)),1100);
  good(order(photo(6)),1260,changed("PHOTO_3_4_EXTRA",{price_kzt:130}));
  invalid(recalculateQuote(order(photo(5)),catalog,{PHOTO_3_4:1}),"STALE_VERSION");
  invalid(calculateQuote(order(photo(5)),changed("PHOTO_3_4_EXTRA",{active:false})),"INACTIVE");
  good(order(photo(4)),1000,changed("PHOTO_3_4_EXTRA",{active:false}));
});

test("P26/P27: no standalone supplement, forged attachment or duplicate set ID", () => {
  const extra = service("PHOTO_3_4_EXTRA",4);
  invalid(calculateQuote({documents:[],services:[extra]},catalog),"EXTRA_WITHOUT_SET");
  invalid(calculateQuote(order(photo(4),print(1,[run("A4_BW")],[extra])),catalog),"EXTRA_WITHOUT_SET");
  const set = {id:"one",count:4};
  invalid(calculateQuote(order({...photo(),sets:[set,set]}),catalog),"DUPLICATE_ID");
  for (const key of ["file_id","base_line_no","quote_id","order_id","version","extras"]) {
    invalid(calculateQuote(order({...photo(),sets:[{...set,[key]:1}]}),catalog),"UNEXPECTED_FIELD");
  }
});

test("P27: the same local set ID in two files cannot cross-link supplements", () => {
  const input = order(photo(5), { ...photo(6), id: "second-image" });
  const result = good(input,2300);
  for (const group of result.breakdown) {
    const [base, extra] = group.items;
    assert.equal(extra.options.base_line_no,base.line_no);
    assert.equal(extra.document_id,base.document_id);
    assert.equal(extra.options.set_id,base.options.set_id);
  }
  const updated = changed("PHOTO_3_4_EXTRA",{version:2,price_kzt:125});
  invalid(recalculateQuote(input,updated,result.versions),"STALE_VERSION");
  good(input,2375,updated);
});

test("separate ranges do not multiply bindings, sheets follow the selected format", () => {
  const runs = [
    run("A4_BW",{range:"1-4",copies:2,sides:2}),
    run("A4_COLOR",{range:"5",copies:2}),
    run("A3_BW",{range:"6"}),
  ];
  const services = [service("LAM_A4"),service("BIND_A4"),service("LAM_A3")];
  const r = good(order(print(6,runs,services)),6650);
  assert.deepEqual(r.breakdown[0].items.map(item=>item.qty),[8,2,1,6,2,1]);
  assert.equal(r.physical_sheets,7);
  assert.equal(r.printed_sides,11);
});

const splitPrint = (copies, services) => order(print(20, [
  run("A4_BW", { range: "1-10", copies: copies[0] }),
  run("A4_BW", { range: "11-20", copies: copies[1] }),
], services));

test("P29: mixed copy counts require explicit binding quantity in either order", () => {
  for (const copies of [[3, 1], [1, 3]]) {
    const input = splitPrint(copies, [service("BIND_A4")]);
    for (const result of [calculateQuote(input, catalog),
      recalculateQuote(input, catalog, { A4_BW: 1, BIND_A4: 1 })]) {
      invalid(result, "BINDING_QTY_REQUIRED");
      assert.equal(result.errors[0].path, "documents.0.services.0.qty");
    }
  }
});

test("P30: explicit binding quantity still respects the cumulative copy limit", () => {
  const bind = qty => service("BIND_A4", qty);
  good(splitPrint([3, 1], [bind(1)]), 3000);
  good(splitPrint([3, 1], [bind(3)]), 5000);
  invalid(calculateQuote(splitPrint([3, 1], [bind(4)]), catalog), "INCOMPATIBLE");
  invalid(calculateQuote(splitPrint([3, 1], [bind(2), bind(2)]), catalog), "INCOMPATIBLE");
  invalid(calculateQuote(splitPrint([3, 1], [bind(0)]), catalog), "INVALID_QUANTITY");
});

test("P31: uniform copies keep automatic binding, mixed copies still allow lamination", () => {
  good(splitPrint([2, 2], [service("BIND_A4")]), 4000);
  good(splitPrint([3, 1], [service("LAM_A4")]), 22000);
});

test("P32: mixed copies affect only binding for that document format", () => {
  const runs = [
    run("A3_BW", { range: "1", copies: 2 }),
    run("A3_COLOR", { range: "2" }),
    run("A4_BW", { range: "3" }),
  ];
  good(order(print(3, runs, [service("BIND_A4")])), 1800);
  invalid(calculateQuote(order(print(3, runs, [service("BIND_A3")])), catalog), "BINDING_QTY_REQUIRED");
});

const selection = (range, repeatConfirmed = false) => run("A4_BW", { range, repeatConfirmed });

test("P33: confirmation on the earlier run cannot authorize a later overlap", () => {
  for (const [first, second] of [["1-5", "3-7"], ["3-7", "1-5"], ["3-7", "3-7"]]) {
    const input = order(print(7, [selection(first, true), run("A4_BW", { range: second })]));
    const result = calculateQuote(input, catalog);
    invalid(result, "OVERLAP");
    assert.equal(result.errors[0].path, "documents.0.runs.1");
  }
});

test("P34: confirmation belongs to the later run even when it starts on a lower page", () => {
  good(order(print(7, [selection("3-7"), selection("1-5", true)])), 500);
});

test("P35: every repeat needs its own confirmation, including overlaps only with another repeat", () => {
  const previous = [selection("7-9"), selection("4-7", true)];
  const result = calculateQuote(order(print(9, [...previous, selection("1-4")])), catalog);
  invalid(result, "OVERLAP");
  assert.equal(result.errors[0].path, "documents.0.runs.2");
  good(order(print(9, [...previous, selection("1-4", true)])), 550);
});

test("P36: repeat cannot bypass internal duplicates or mixing print and special paper", () => {
  invalid(calculateQuote(order(print(7, [selection("1-5,5", true)])), catalog), "OVERLAP");
  const special = run("A4_GLOSS_200", { range: "1-3", repeatConfirmed: true });
  for (const runs of [[special, selection("3-7", true)], [selection("3-7", true), special]]) {
    invalid(calculateQuote(order(print(7, runs)), catalog), "DOUBLE_CHARGE");
  }
});

test("P37: sparse intervals stay separate even with a very large enclosing range", () => {
  const first = selection("1-2,1000000000-2000000000", true);
  good(order(print(2000000000, [first, selection("3-5")])), 50000000300);
  invalid(calculateQuote(order(print(2000000000, [first, selection("4,1999999999")])), catalog), "OVERLAP");
});

test("PostgreSQL bounds, safe KZT arithmetic, optional limits", () => {
  const large = changed("A4_BW",{price_kzt:Number.MAX_SAFE_INTEGER});
  invalid(calculateQuote(simple(2),large),"OVERFLOW");
  invalid(calculateQuote(simple(1,{},[service("EDIT")]),large),"OVERFLOW");
  invalid(calculateQuote(simple(2147483647,{copies:2}),catalog),"OVERFLOW");
  invalid(calculateQuote(simple(2147483647,{range:"2147483647"}),catalog),"OUT_OF_BOUNDS");
  invalid(calculateQuote(simple(10,{copies:3}),catalog,{maxPrintedSides:29}),"LIMIT_EXCEEDED");
  invalid(calculateQuote(simple(1),catalog,{maxTotalKzt:49}),"LIMIT_EXCEEDED");
  invalid(calculateQuote(simple(2),catalog,{maxPagesPerRun:1}),"LIMIT_EXCEEDED");
  invalid(calculateQuote(simple(1,{copies:2}),catalog,{maxCopiesPerRun:1}),"LIMIT_EXCEEDED");
  invalid(calculateQuote(order(...Array.from({length:11},(_,i)=>print(1,[run("A4_BW")],[],String(i)))),catalog),"LIMIT_EXCEEDED");
  good(simple(1001,{copies:101}),5055050);
});
