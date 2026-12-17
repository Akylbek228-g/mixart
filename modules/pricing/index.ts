import type {
  AddOn, Breakdown, PricingDocument, PricingError, PricingLimits, PricingWarning,
  PrintRun, QuoteInput, QuoteLine, QuoteResult, Tariff,
} from "./types";

export type * from "./types";

const INT_MAX = 2_147_483_647; // PostgreSQL integer (qty, page_count, copies)
type Options = QuoteLine["options"];
type Rate = Tariff & { version: number; price_kzt: number };
type Interval = { first: number; last: number };
type Selection = Interval & { special: boolean; repeat: boolean; path: string };
type FormatTotals = { sheets: number; maxCopies: number; mixedCopies: boolean };
type Layout = Pick<QuoteLine, "page_range" | "page_count" | "copies" | "sides" | "physical_sheets">;

class Invalid extends Error {
  issue: PricingError;
  constructor(code: PricingError["code"], path: string) {
    super(code);
    this.issue = { code, path };
  }
}

function check(condition: unknown, code: PricingError["code"], path: string): asserts condition {
  if (!condition) throw new Invalid(code, path);
}

function record(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value) &&
    (Object.getPrototypeOf(value) === Object.prototype || Object.getPrototypeOf(value) === null);
}

// Keep the declared readonly element type while validating untrusted JSON at runtime.
function list(value: unknown): boolean {
  return Array.isArray(value);
}

// Only accept the request fields we actually use. In particular, no client quote rows.
function fields(value: unknown, allowed: string[], path: string) {
  check(record(value), "INVALID_INPUT", path);
  for (const key of Object.keys(value)) {
    check(allowed.includes(key), "UNEXPECTED_FIELD", path + "." + key);
  }
}

function identifier(value: unknown, path: string): asserts value is string {
  check(typeof value === "string" && value.length > 0 && value === value.trim(), "INVALID_INPUT", path);
}

function positive(value: unknown, path: string): number {
  check(typeof value === "number" && Number.isSafeInteger(value) && value > 0, "INVALID_QUANTITY", path);
  check(value <= INT_MAX, "OVERFLOW", path);
  return value;
}

function safe(value: number, path: string) {
  check(Number.isSafeInteger(value), "OVERFLOW", path);
  return value;
}

function limit(value: number, maximum: number | undefined, path: string) {
  check(maximum === undefined || value <= maximum, "LIMIT_EXCEEDED", path);
}

function decimal(value: unknown): number {
  if (typeof value === "string" && /^[1-9]\d*$/.test(value)) return Number(value);
  return typeof value === "number" ? value : NaN;
}

function catalogIndex(catalog: readonly Tariff[]) {
  const rates = new Map<string, Rate>();
  const ids = new Set<string>();
  check(list(catalog), "INVALID_CATALOG", "catalog");
  for (const row of catalog) {
    check(record(row) && typeof row.stable_code === "string" && /^[A-Z][A-Z0-9_]{0,63}$/.test(row.stable_code)
      && typeof row.id === "string" && row.id.trim() && !rates.has(row.stable_code) && !ids.has(row.id)
      && record(row.capabilities) && typeof row.active === "boolean" && typeof row.online === "boolean",
    "INVALID_CATALOG", "catalog");
    const price_kzt = decimal(row.price_kzt);
    const version = decimal(row.version);
    check(Number.isSafeInteger(price_kzt) && price_kzt > 0 && Number.isSafeInteger(version) && version > 0,
      "INVALID_CATALOG", row.stable_code);
    ids.add(row.id);
    rates.set(row.stable_code, { ...row, price_kzt, version });
  }
  return rates;
}

// Never expand intervals to individual pages. Preserve overlaps until after validation.
function pages(run: PrintRun, total: number | undefined, path: string) {
  const intervals: Interval[] = [];
  if (run.range === undefined) {
    check(total !== undefined, "INVALID_QUANTITY", path + ".totalPages");
    intervals.push({ first: 1, last: total });
  } else {
    check(typeof run.range === "string", "INVALID_RANGE", path);
    for (const token of run.range.split(",")) {
      const match = /^([1-9]\d*)(?:\s*[-‐‑‒–—−]\s*([1-9]\d*))?$/u.exec(token.trim());
      check(match, "INVALID_RANGE", path);
      const first = Number(match[1]);
      const last = Number(match[2] ?? match[1]);
      check(first <= last, "INVALID_RANGE", path);
      // int4multirange stores a finite exclusive upper bound.
      check(last < INT_MAX && (total === undefined || last <= total), "OUT_OF_BOUNDS", path);
      intervals.push({ first, last });
    }
  }
  intervals.sort((a, b) => a.first - b.first);
  let count = 0;
  let end = 0;
  for (const { first, last } of intervals) {
    check(first > end, "OVERLAP", path);
    count += last - first + 1;
    end = last;
  }
  if (run.pageCount !== undefined) {
    check(positive(run.pageCount, path + ".pageCount") === count, "PAGE_COUNT_MISMATCH", path);
  }
  const range = run.range === undefined ? null :
    "{" + intervals.map(i => "[" + i.first + "," + (i.last + 1) + ")").join(",") + "}";
  return { intervals, count, range };
}

function checkOverlap(selections: Selection[]) {
  // Sort only endpoint coordinates. The selections stay in request order.
  const endpoints = [...new Set(selections.flatMap(s => [s.first, s.last]))].sort((a, b) => a - b);
  const rank = new Map(endpoints.map((page, i) => [page, i + 1]));
  const standard = new Array<number>(endpoints.length + 1).fill(0);
  const special = new Array<number>(endpoints.length + 1).fill(0);

  // Fenwick prefix maximum: among earlier intervals starting at or before
  // this interval's last page, does any end at or after its first page?
  function intersects(ends: number[], first: number, last: number) {
    for (let i = last; i > 0; i -= i & -i) {
      if (ends[i] >= first) return true;
    }
    return false;
  }

  for (const s of selections) {
    const first = rank.get(s.first)!;
    const last = rank.get(s.last)!;
    const same = s.special ? special : standard;
    const other = s.special ? standard : special;
    check(!intersects(other, first, last), "DOUBLE_CHARGE", s.path);
    check(s.repeat || !intersects(same, first, last), "OVERLAP", s.path);
    // Confirmed repeats also constrain every subsequent run.
    for (let i = first; i < same.length; i += i & -i) {
      same[i] = Math.max(same[i], last);
    }
  }
}

function calculate(
  raw: unknown, catalog: readonly Tariff[], limits: PricingLimits,
  comparison?: { versions: unknown },
): QuoteResult {
  const warnings: PricingWarning[] = [];
  try {
    fields(raw, ["documents", "services"], "input");
    const input = raw as QuoteInput;
    check(list(input.documents), "INVALID_INPUT", "documents");
    limit(input.documents.length, 10, "documents");
    for (const [key, value] of Object.entries(limits)) {
      check(Number.isSafeInteger(value) && value > 0, "INVALID_INPUT", "limits." + key);
    }
    const rates = catalogIndex(catalog);
    const versions: Record<string, number> = {};
    const breakdown: Breakdown[] = [];
    let total = 0, printed = 0, sheets = 0, line = 0, from = false;

    function rate(code: string, path: string) {
      identifier(code, path);
      const s = rates.get(code);
      check(s, "UNKNOWN_SERVICE", path);
      check(s.active, "INACTIVE", path);
      check(s.online && s.unit !== "unconfirmed", "OFFLINE", path);
      check(s.capabilities.auto_price === true || s.pricing_mode === "manual_from", "INCOMPATIBLE", path);
      return s;
    }

    function add(group: Breakdown, s: Rate, qty: number, path: string, options: Options, layout?: Layout) {
      positive(qty, path);
      if (comparison) {
        const seen = comparison.versions;
        check(record(seen) && Object.hasOwn(seen, s.stable_code) && decimal(seen[s.stable_code]) === s.version,
          "STALE_VERSION", path);
      }
      versions[s.stable_code] = s.version;
      const subtotal = safe(qty * s.price_kzt, path);
      const sides = layout ? qty : 0;
      const physical = layout?.physical_sheets ?? 0;
      total = safe(total + subtotal, path);
      printed = safe(printed + sides, path);
      sheets = safe(sheets + physical, path);
      limit(total, limits.maxTotalKzt, path);
      limit(printed, limits.maxPrintedSides, path);
      group.subtotal_kzt += subtotal;
      group.printed_sides += sides;
      group.physical_sheets += physical;
      group.items.push({
        line_no: ++line, document_id: group.document_id, service_id: s.id,
        service_version: s.version, stable_code: s.stable_code, name_ru: s.name_ru, name_kk: s.name_kk,
        format: s.format, unit: s.unit, pricing_mode: s.pricing_mode, unit_price_kzt: s.price_kzt,
        qty, subtotal_kzt: subtotal, printed_sides: sides, physical_sheets: physical,
        page_count: layout?.page_count ?? null, page_range: layout?.page_range ?? null,
        copies: layout?.copies ?? null, sides: layout?.sides ?? null, options,
      });
    }

    function print(doc: Extract<PricingDocument, { kind: "print" }>, group: Breakdown, path: string) {
      check(list(doc.runs) && doc.runs.length, "INVALID_INPUT", path + ".runs");
      if (doc.totalPages !== undefined) positive(doc.totalPages, path + ".totalPages");
      else warnings.push({ code: "UNKNOWN_PAGE_COUNT", path });
      const selections: Selection[] = [];
      const formats = new Map<string, FormatTotals>();
      const colors = new Set<string>();
      let duplex = false;
      for (const [i, run] of doc.runs.entries()) {
        const at = path + ".runs." + i;
        fields(run, ["code", "copies", "sides", "range", "pageCount", "repeatConfirmed"], at);
        const s = rate(run.code, at);
        const special = s.pricing_mode === "special_sheet";
        check(s.pricing_mode !== "photo_extra", "EXTRA_WITHOUT_SET", at);
        check((special || s.pricing_mode === "side") && s.format, "INCOMPATIBLE", at);
        const c = s.capabilities;
        const copies = run.copies === undefined ? 1 : positive(run.copies, at + ".copies");
        const sides = run.sides === undefined ? 1 : run.sides;
        check(sides === 1 || sides === 2, "INVALID_INPUT", at + ".sides");
        check(sides === 1 || (!special && c.duplex === true), "DUPLEX_UNAVAILABLE", at);
        check(run.repeatConfirmed === undefined || typeof run.repeatConfirmed === "boolean", "INVALID_INPUT", at);
        const { intervals, count, range } = pages(run, doc.totalPages, at);
        limit(count, limits.maxPagesPerRun, at);
        limit(copies, limits.maxCopiesPerRun, at);
        const repeat = run.repeatConfirmed === true;
        for (const interval of intervals) selections.push({ ...interval, special, repeat, path: at });

        check(typeof c.paper === "string", "INVALID_CATALOG", at);
        const options: Options = { paper: c.paper, repeat_confirmed: repeat };
        if (special) {
          check(c.print_included === true, "INVALID_CATALOG", at);
          options.print_included = true;
          for (const key of ["gsm", "gsm_min", "gsm_max"]) {
            if (typeof c[key] === "number") options[key] = c[key];
          }
        } else {
          check(typeof c.color === "string", "INVALID_CATALOG", at);
          colors.add(c.color);
          options.color = c.color;
          if (sides === 2) duplex = true;
        }
        const physical = Math.ceil(count / sides) * copies;
        add(group, s, count * copies, at, options, {
          page_range: range, page_count: count, copies, sides, physical_sheets: physical,
        });
        const format = formats.get(s.format) ?? { sheets: 0, maxCopies: copies, mixedCopies: false };
        format.sheets += physical;
        if (format.maxCopies !== copies) format.mixedCopies = true;
        format.maxCopies = Math.max(format.maxCopies, copies);
        formats.set(s.format, format);
      }
      checkOverlap(selections);
      if (duplex && colors.size > 1) warnings.push({ code: "MIXED_DUPLEX", path });
      return formats;
    }

    function photos(doc: Extract<PricingDocument, { kind: "photo" }>, group: Breakdown, path: string) {
      check(list(doc.sets) && doc.sets.length, "INVALID_INPUT", path + ".sets");
      const base = rate("PHOTO_3_4", path);
      const included = positive(base.capabilities.included_photos, path);
      const minimum = positive(base.capabilities.min_photos, path);
      check(base.pricing_mode === "photo_set" && included === minimum, "INVALID_CATALOG", path);
      const ids = new Set<string>();
      for (const [i, set] of doc.sets.entries()) {
        const at = path + ".sets." + i;
        fields(set, ["id", "count"], at);
        identifier(set.id, at);
        check(!ids.has(set.id), "DUPLICATE_ID", at);
        ids.add(set.id);
        const count = positive(set.count, at);
        check(count >= minimum, "PHOTO_MINIMUM", at);
        add(group, base, 1, at, { set_id: set.id, included_photos: included });
        if (count > included) {
          const extra = rate("PHOTO_3_4_EXTRA", at);
          check(extra.pricing_mode === "photo_extra" && extra.format === base.format &&
            extra.capabilities.standalone === false && extra.capabilities.requires_service === base.stable_code,
          "INVALID_CATALOG", at);
          add(group, extra, count - included, at, { set_id: set.id, base_line_no: line });
        }
      }
    }

    function extras(
      entries: readonly AddOn[] | undefined, group: Breakdown, path: string,
      formats?: Map<string, FormatTotals>,
    ) {
      if (entries === undefined) return;
      check(list(entries), "INVALID_INPUT", path);
      const allocated = new Map<string, number>();
      for (const [i, entry] of entries.entries()) {
        const at = path + "." + i;
        fields(entry, ["code", "qty"], at);
        const s = rate(entry.code, at);
        check(s.pricing_mode !== "photo_extra", "EXTRA_WITHOUT_SET", at);
        const options: Options = {};
        if (s.pricing_mode === "manual_from") {
          const qty = entry.qty === undefined ? 1 : positive(entry.qty, at);
          from = true;
          warnings.push({ code: "MANUAL_PRICE", path: at });
          add(group, s, qty, at, { minimum_kzt: s.price_kzt, from: true });
          continue;
        }
        check(s.pricing_mode === "unit" && s.format, "INCOMPATIBLE", at);
        const available = formats?.get(s.format);
        check(group.document_id === null || available, "INCOMPATIBLE", at);
        if (s.stable_code === "SLEEVE_A4") {
          const qty = entry.qty === undefined ? s.capabilities.default_qty : entry.qty;
          if (qty !== 0) add(group, s, positive(qty, at), at, options);
          continue;
        }
        check(s.category === "lamination" || s.category === "binding", "INCOMPATIBLE", at);
        if (s.category === "binding" && available?.mixedCopies && entry.qty === undefined) {
          throw new Invalid("BINDING_QTY_REQUIRED", at + ".qty");
        }
        const maximum = s.category === "lamination" ? available?.sheets : available?.maxCopies;
        const qty = positive(entry.qty === undefined ? maximum : entry.qty, at);
        if (maximum !== undefined) {
          const used = (allocated.get(s.stable_code) ?? 0) + qty;
          check(used <= maximum, "INCOMPATIBLE", at);
          allocated.set(s.stable_code, used);
        } else {
          options.handover = "physical";
          warnings.push({ code: "PHYSICAL_HANDOVER", path: at });
        }
        warnings.push({ code: "CHECK_MATERIAL", path: at });
        add(group, s, qty, at, options);
      }
    }

    function newGroup(document_id: string | null): Breakdown {
      return { document_id, items: [], subtotal_kzt: 0, printed_sides: 0, physical_sheets: 0 };
    }

    const documentIds = new Set<string>();
    for (const [i, doc] of input.documents.entries()) {
      const path = "documents." + i;
      check(doc?.kind === "print" || doc?.kind === "photo", "INVALID_INPUT", path);
      fields(doc, doc.kind === "print" ? ["id", "kind", "totalPages", "runs", "services"]
        : ["id", "kind", "sets", "services"], path);
      identifier(doc.id, path + ".id");
      check(!documentIds.has(doc.id), "DUPLICATE_ID", path);
      documentIds.add(doc.id);
      const group = newGroup(doc.id);
      let formats: Map<string, FormatTotals> | undefined;
      if (doc.kind === "print") formats = print(doc, group, path);
      else photos(doc, group, path);
      extras(doc.services, group, path + ".services", formats);
      breakdown.push(group);
    }
    const standalone = newGroup(null);
    extras(input.services, standalone, "services");
    if (standalone.items.length) breakdown.push(standalone);
    check(line > 0, "EMPTY_QUOTE", "input");
    if (comparison) {
      check(record(comparison.versions) && Object.keys(comparison.versions).length === Object.keys(versions).length,
        "STALE_VERSION", "versions");
    }
    return {
      ok: true, kind: "preliminary", price_kind: from ? "from" : "estimate",
      requires_review: warnings.length > 0, total_kzt: total,
      printed_sides: printed, physical_sheets: sheets, breakdown, versions, warnings, errors: [],
    };
  } catch (error) {
    if (!(error instanceof Invalid)) throw error;
    return { ok: false, errors: [error.issue], warnings };
  }
}

export function calculateQuote(
  input: QuoteInput, catalog: readonly Tariff[], limits: PricingLimits = {},
): QuoteResult {
  return calculate(input, catalog, limits);
}

/** Supply the current catalog and limits independently of the untrusted submission. */
export function recalculateQuote(
  input: unknown, trustedCatalog: readonly Tariff[], expectedVersions: unknown, limits: PricingLimits = {},
): QuoteResult {
  return calculate(input, trustedCatalog, limits, { versions: expectedVersions });
}
