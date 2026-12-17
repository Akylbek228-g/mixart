// Explicit cloud opt-in. Never log URLs, response bodies, tokens or credentials.
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { existsSync } from "node:fs";

const env = process.env;
const ref = env.MIXART_REF;
const mode = process.argv[2];
const id = /^[a-z0-9]{20}$/;
const scratch = ["operator","admin","fund","a","b","finish"].includes(mode);
const account = ["admin","b"].includes(mode) ? "b" : "a";
const valid = condition => { if (!condition) throw Error("failed"); };
let stage = "local safety checks";

async function run() {
  valid(["api","none","operator","admin","fund","a","b","finish"].includes(mode));
  valid(id.test(ref) && env.MIXART_ALLOW === mode + "@" + ref);
  valid(id.test(env.MIXART_DEV_REF));
  if (scratch) valid(ref === env.MIXART_SCRATCH_REF && ref !== env.MIXART_DEV_REF);
  else valid(ref === env.MIXART_DEV_REF || ref === env.MIXART_SCRATCH_REF);
  const key = env.MIXART_PUBLISHABLE_KEY;
  valid(key?.startsWith("sb_publishable_") && env.MIXART_TEST_PASSWORD);
  valid(env.NODE_TLS_REJECT_UNAUTHORIZED !== "0");
  if (mode !== "api") {
    valid(/^aws-[0-9]+-[a-z0-9-]+[.]pooler[.]supabase[.]com$/.test(env.MIXART_POOLER));
    valid(env.PGSSLROOTCERT==="system" || (env.PGSSLROOTCERT && existsSync(env.PGSSLROOTCERT)));
  }
  const email = "mixart-" + ref + "-" + account + "@example.com";
  async function call(path, token, body, headers={}) {
    const publicDownload = path.startsWith("/storage/v1/object/public/");
    const res = await fetch("https://" + ref + ".supabase.co" + path,{
      method: body === undefined ? "GET" : "POST",
      signal:AbortSignal.timeout(12000), redirect:"error",
      headers:publicDownload ? {} : {apikey:key, ...(token ? {Authorization:"Bearer "+token} : {}),
        "Content-Type":"application/json",...headers},
      body:body === undefined ? undefined : JSON.stringify(body)
    });
    const data = await res.json().catch(()=>null);
    return {status:res.status,data};
  }
  const prefix = "audit-"+ref;
  async function checkDownload(route, token) {
    stage = "Storage " + route + " download " + (token ? "signed-in" : "guest");
    const result = await call("/storage/v1/object/"+route+"/mixart-documents/"+prefix+"/probe.txt",token);
    valid([400,403,404].includes(result.status) &&
      /not.?found|not.?exist|unauthorized|access.?denied|no.?such.?(key|bucket)/i.test(
        [result.data?.message,result.data?.error,result.data?.code].join(" ")));
  }
  async function denied(token) {
    const actor = token ? "signed-in" : "guest";
    for (const name of ["orders","order_contacts","payments"]) {
      stage = "Data API private schema " + name + " " + actor;
      const r = await call("/rest/v1/"+name+"?select=*&limit=0",token,undefined,
        {"Accept-Profile":"mixart_private"});
      valid(r.status===406 && r.data?.code==="PGRST106");
    }
    stage = "private RPC " + actor;
    const rpc = await call("/rest/v1/rpc/check_admin",token,{},{"Content-Profile":"mixart_private"});
    valid(rpc.status===406 && rpc.data?.code==="PGRST106");
    stage = "Storage list " + actor;
    const list = await call("/storage/v1/object/list/mixart-documents",token,{prefix:prefix+"/",limit:1});
    valid(list.status===200 && Array.isArray(list.data) && list.data.length===0);
    await checkDownload("authenticated",token);
  }
  stage = "synthetic sign-in";
  const login=await call("/auth/v1/token?grant_type=password",null,{email,password:env.MIXART_TEST_PASSWORD});
  const token=login.data?.access_token;
  valid(login.status===200 && token);
  try {
    stage = "Auth user";
    const verified=await call("/auth/v1/user",token);
    const subject=verified.data?.id;
    valid(verified.status===200 && verified.data?.email===email &&
      /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(subject));
    if (mode==="api" || ["none","operator","admin"].includes(mode)) {
      await denied(null);
      await denied(token);
      await checkDownload("public",null);
      console.log("Auth and expected API denials OK. Confirm the canary separately.");
    }
    if (mode==="api") return;
    stage = "restricted SQL probe";
    const context=["none","operator","admin"].includes(mode);
    const file=fileURLToPath(new URL("./"+(context?"context":mode)+".sql",import.meta.url));
    const childEnv={PGSSLMODE:"verify-full",PGSSLROOTCERT:env.PGSSLROOTCERT,
      PGGSSENCMODE:"disable",PGCONNECT_TIMEOUT:"10",PGCLIENTENCODING:"UTF8"};
    for (const k of ["PATH","SystemRoot","USERPROFILE","HOME","TEMP","TMP","APPDATA","LANG"])
      if(env[k]) childEnv[k]=env[k];
    const result=spawnSync("psql",["-X","-W","-v","ON_ERROR_STOP=1","-v","VERBOSITY=terse",
      "-h",env.MIXART_POOLER,"-p",context?"6543":"5432","-U","mixart_probe."+ref,"-d","postgres",
      "-v","subject="+subject,"-v","expect="+mode,"-f",file],
      {stdio:"inherit",env:childEnv,shell:false});
    valid(result.status===0);
    console.log(mode+" SQL assertions OK");
  } finally {
    const logout=await call("/auth/v1/logout?scope=local",token,{}).catch(()=>null);
    if (!logout || ![200,204].includes(logout.status)) {
      console.error("Session cleanup not verified. Revoke the synthetic session separately.");
      process.exitCode=1;
    }
  }
}
run().catch(()=>{
  console.error("STOP:",stage,"failed or inconclusive. No automatic retry.");
  process.exitCode=1;
});
