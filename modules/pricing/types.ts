/** A projection of mixart_private.services. bigint may arrive as decimal text. */
export type Tariff = Readonly<{
  id: string;
  stable_code: string;
  version: number | string;
  category: string;
  name_ru: string;
  name_kk: string;
  format: string | null;
  unit: string;
  pricing_mode: "side" | "special_sheet" | "photo_set" | "photo_extra" | "unit" | "manual_from";
  price_kzt: number | string;
  active: boolean;
  online: boolean;
  capabilities: Readonly<Record<string, unknown>>;
}>;

export type PrintRun = {
  code: string;
  range?: string;
  pageCount?: number;
  copies?: number;
  sides?: 1 | 2;
  repeatConfirmed?: boolean;
};

export type AddOn = { code: string; qty?: number };

export type PricingDocument = {
  /** Logical file reference within this request, not proof of file ownership. */
  id: string;
  services?: readonly AddOn[];
} & (
  | { kind: "print"; totalPages?: number; runs: readonly PrintRun[] }
  | { kind: "photo"; sets: readonly { id: string; count: number }[] }
);

export type QuoteInput = {
  documents: readonly PricingDocument[];
  /** Independent services, e.g. binding material supplied in person. */
  services?: readonly AddOn[];
};

export type PricingLimits = {
  maxPagesPerRun?: number;
  maxCopiesPerRun?: number;
  maxPrintedSides?: number;
  maxTotalKzt?: number;
};

export type QuoteLine = {
  line_no: number;
  document_id: string | null;
  service_id: string;
  service_version: number;
  stable_code: string;
  name_ru: string;
  name_kk: string;
  format: string | null;
  unit: string;
  pricing_mode: Tariff["pricing_mode"];
  unit_price_kzt: number;
  qty: number;
  subtotal_kzt: number;
  page_range: string | null;
  page_count: number | null;
  copies: number | null;
  sides: 1 | 2 | null;
  printed_sides: number;
  physical_sheets: number;
  options: Record<string, string | number | boolean>;
};

export type Breakdown = {
  document_id: string | null;
  items: QuoteLine[];
  subtotal_kzt: number;
  printed_sides: number;
  physical_sheets: number;
};

export type PricingError = {
  path: string;
  code:
    | "INVALID_INPUT" | "UNEXPECTED_FIELD" | "EMPTY_QUOTE" | "DUPLICATE_ID"
    | "INVALID_QUANTITY" | "LIMIT_EXCEEDED" | "OVERFLOW"
    | "INVALID_RANGE" | "OUT_OF_BOUNDS" | "OVERLAP" | "PAGE_COUNT_MISMATCH"
    | "INVALID_CATALOG" | "UNKNOWN_SERVICE" | "INACTIVE" | "OFFLINE"
    | "INCOMPATIBLE" | "DUPLEX_UNAVAILABLE" | "DOUBLE_CHARGE" | "BINDING_QTY_REQUIRED"
    | "PHOTO_MINIMUM" | "EXTRA_WITHOUT_SET" | "STALE_VERSION";
};

export type PricingWarning = {
  path: string;
  code: "UNKNOWN_PAGE_COUNT" | "MIXED_DUPLEX" | "MANUAL_PRICE" | "CHECK_MATERIAL" | "PHYSICAL_HANDOVER";
};

export type QuoteResult =
  | { ok: false; errors: PricingError[]; warnings: PricingWarning[] }
  | {
      ok: true;
      kind: "preliminary";
      price_kind: "estimate" | "from";
      requires_review: boolean;
      total_kzt: number;
      printed_sides: number;
      physical_sheets: number;
      breakdown: Breakdown[];
      versions: Record<string, number>;
      errors: [];
      warnings: PricingWarning[];
    };
