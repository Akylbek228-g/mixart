// Offline only. Never invokes a database client or reads environment files.
import { createHash } from "node:crypto";
import { readFileSync, mkdirSync, writeFileSync } from "node:fs";

const source = name => readFileSync(new URL(name, import.meta.url), "utf8").replace(/\r\n/g, "\n");
const hash = sql => createHash("sha256").update(sql).digest("hex");
const pins = [
  ["20261217000100_schema.sql", "75b2caf7422c084496936af38380e9981a10cd7f550c4951a5b4288bb6c10103"],
  ["20261217000200_integrity.sql", "0e3f581485e81176b3465d0e9e681b0dc767d76324e65995c0e85353de1bbe2d"],
  ["20261217000300_access.sql", "38b94de0c0b5da4abf80b36d674884e2715bf5bb6524aa07a525a49e69c743fc"],
];
const storage = "insert into storage.buckets(id,name,public,file_size_limit)\nvalues ('mixart-documents','mixart-documents',false,50000000);";
const authGrants = "grant usage on schema auth to mixart_executor;\ngrant execute on function auth.uid() to mixart_executor;";
// The verified server adapter sets both transaction-local values in identity.sql.
// No managed-schema grants. Missing or inconsistent subjects cannot match staff.
const subject = `(user_id=nullif(pg_catalog.current_setting('request.jwt.claim.sub',true),'')::uuid
    and user_id=(nullif(pg_catalog.current_setting('request.jwt.claims',true),'')::jsonb->>'sub')::uuid)`;
const bodies = pins.map(([file, digest], i) => {
  const sql = source("../migrations/" + file);
  if (hash(sql) !== digest || !sql.startsWith("begin;\n") || !sql.endsWith("commit;\n"))
    throw Error("Review changed migration before generating a new candidate: " + file);
  let body = sql.slice(7, -8).trimEnd();
  if (i === 2) {
    if (!body.includes(storage) || !body.includes(authGrants)) throw Error("Unexpected managed-schema statements");
    body = body.replace(storage, "-- Create the private bucket separately through Storage after approval.")
      .replace(authGrants, "-- The executor needs no privileges on Auth.")
      .replace("successful COMMIT", "successful transaction");
  }
  const references = body.split("user_id=auth.uid()").length - 1;
  if (references !== [0,1,2][i]) throw Error("Unexpected staff identity checks");
  body = body.replaceAll("user_id=auth.uid()",subject);
  if (/^(begin|commit|rollback);/im.test(body) || /insert into storage\.|auth\.uid\(\)|grant .* on schema auth/i.test(body))
    throw Error("Unexpected transaction or Storage DML");
  return "-- " + file + "\n" + body;
});
const manifest = JSON.stringify({ variant: "mixart-cloud-1.2.4", sources: Object.fromEntries(pins),
  effective: bodies.map(hash) });
const coreChecks = source("./checks.sql");
const storageCheck = source("./storage-check.sql");
const checks = coreChecks + storageCheck;

// The Dashboard file is never used for installation. Only the transactional
// Storage policy probe may report a permission denial without aborting the core.
const split = bodies[2].indexOf("-- Restrictive policy");
if (split < 0 || !bodies[2].slice(split).includes("create policy mixart_no_browser_objects"))
  throw Error("Missing Storage policy");
const policyProbe = `do $probe$
begin
  begin
${bodies[2].slice(split)}
  exception when insufficient_privilege then
    perform set_config('mixart.rehearsal_storage','BLOCKED_42501',true);
    raise warning 'Storage policy blocked (42501). Do not install.';
    return;
  end;
  perform set_config('mixart.rehearsal_storage','DDL_OK',true);
end $probe$;`;
const dashboard = [
  "-- MIXART 1.2.4 / SQL Editor / mixart-dev only. Run the whole file, never a selection.",
  "-- Rehearsal only. Never change the final ROLLBACK.",
  "begin;", "set local search_path = pg_catalog;", source("./baseline.sql"),
  source("./dashboard-pre.sql"), ...bodies.slice(0,2), bodies[2].slice(0,split).trimEnd(),
  coreChecks, policyProbe,
  storageCheck.replace("  if not exists", "  if current_setting('mixart.rehearsal_storage')='DDL_OK' and not exists"),
  source("./dashboard-report.sql"), "rollback;\n",
].join("\n");
if (/^\s*\\|\b(commit|savepoint|abort)\b|\bend\s+transaction\b/im.test(dashboard)
    || dashboard.match(/^\s*begin;/gim)?.length !== 1
    || dashboard.match(/\brollback\s*;/gi)?.length !== 1 || !dashboard.endsWith("rollback;\n"))
  throw Error("Unsafe Dashboard transaction");
writeFileSync(new URL("./dashboard_rehearsal.sql",import.meta.url),dashboard);
console.log("dashboard_rehearsal.sql",hash(dashboard));
const trial = [source("./target.sql"), "begin;", source("./baseline.sql"), ...bodies, checks,
  "comment on schema mixart_private is '" + manifest + "';",
  "-- Only after a successful rehearsal and separate authorization may the owner replace the final line.",
  "rollback;\n"].join("\n");
const verify = [source("./target.sql"), "begin read only;", checks,
  `do $verify$
begin
  if obj_description('mixart_private'::regnamespace,'pg_namespace') is distinct from 'MANIFEST' then
    raise exception 'missing or different migration manifest'; end if;
  if not exists(select from storage.buckets where id='mixart-documents'
      and name=id and not public and file_size_limit=50000000) then
    raise exception 'check bucket privacy and byte limit'; end if;
end $verify$;
rollback;
`.replace("MANIFEST",manifest)].join("\n");
const output = new URL("../../.next/mixart-cloud/",import.meta.url);
mkdirSync(output,{recursive:true});
for (const [file, sql] of [["trial.sql",trial],["verify.sql",verify]]) {
  writeFileSync(new URL(file,output),sql);
  console.log(file,hash(sql));
}
