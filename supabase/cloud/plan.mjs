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
const bodies = pins.map(([file, digest], i) => {
  const sql = source("../migrations/" + file);
  if (hash(sql) !== digest || !sql.startsWith("begin;\n") || !sql.endsWith("commit;\n"))
    throw Error("Review changed migration before generating a new candidate: " + file);
  let body = sql.slice(7, -8);
  if (i === 2) {
    if (body.split(storage).length !== 2) throw Error("Unexpected Storage statement");
    body = body.replace(storage, "-- Create the private bucket separately through Storage after approval.");
  }
  if (/^(begin|commit|rollback);/im.test(body) || /insert into storage\./i.test(body))
    throw Error("Unexpected transaction or Storage DML");
  return "-- " + file + "\n" + body;
});
const manifest = JSON.stringify({ variant: "mixart-cloud-1.2.2", sources: Object.fromEntries(pins),
  effective: bodies.map(hash) });
const checks = source("./checks.sql");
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
