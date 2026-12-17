// penn-vehicles: EXPERIMENTAL live train positions, fully separate from penn-collect.
// - Reads the collector's existing NJT token from penn.api_token. Never logs in, never refreshes it,
//   never calls rate-limited endpoints. Only calls getVehicleData.
// - Runs only when called with the private key in penn.vehicle_config (sent by its own cron job).
// - Stands down when switched off, when the departure collector has had any error in the last 10 min,
//   or for an hour after 3 failed fetches in a row.
// - Off switch: update penn.vehicle_config set enabled = false;
import postgres from "npm:postgres@3.4.4";

const NJT = "https://raildata.njtransit.com/api/TrainData/getVehicleData";

Deno.serve(async (req: Request) => {
  const sql = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 1 });
  let token = "";
  const scrub = (s: string) => (token ? s.split(token).join("***") : s);
  const status = async (ok: boolean, n: number | null, stored: number | null, msg: string | null) => {
    await sql`update penn.vehicle_fetch set fetched_at = now(), ok = ${ok}, n = ${n}, stored = ${stored},
              fails = case when ${ok} then 0 else fails + 1 end, message = ${msg} where id = 1`;
  };
  try {
    const [cfg] = await sql`select enabled, cron_key from penn.vehicle_config where id = 1`;
    if (!cfg || req.headers.get("x-penn-key") !== cfg.cron_key) return json({ ok: false, error: "forbidden" }, 403);
    if (!cfg.enabled) return json({ ok: true, skipped: "disabled" });

    const [h] = await sql`select
        exists(select 1 from penn.poll_log where not ok and polled_at > now() - interval '10 minutes') as collector_err,
        coalesce((select max(polled_at) from penn.poll_log where ok) > now() - interval '5 minutes', false) as collector_fresh,
        (select fails >= 3 and fetched_at > now() - interval '60 minutes' from penn.vehicle_fetch where id = 1) as backoff`;
    if (h.collector_err || !h.collector_fresh) { await sql`update penn.vehicle_fetch set message = 'skipped: departure collector not healthy' where id = 1`; return json({ ok: true, skipped: "collector" }); }
    if (h.backoff) return json({ ok: true, skipped: "backoff" });

    const [t] = await sql`select token from penn.api_token where id = 1`;
    token = t?.token ?? "";
    if (!token) { await status(false, null, null, "no token stored"); return json({ ok: false }); }

    const form = new FormData();
    form.append("token", token);
    const r = await fetch(NJT, { method: "POST", body: form, signal: AbortSignal.timeout(20000) });
    const text = await r.text();
    let data: unknown = null;
    try { data = JSON.parse(text); } catch { /* not json */ }
    if (!Array.isArray(data)) {
      await status(false, null, null, scrub(`HTTP ${r.status}: ${text.slice(0, 200)}`));
      return json({ ok: false });
    }
    const [res] = await sql`select penn.ingest_vehicles(${sql.json(data)}) as stored`;
    await status(true, data.length, res.stored, null);
    return json({ ok: true, n: data.length, stored: res.stored });
  } catch (e) {
    try { await status(false, null, null, scrub(String(e)).slice(0, 200)); } catch { /* ignore */ }
    return json({ ok: false }, 500);
  } finally {
    await sql.end();
  }
});

function json(o: unknown, code = 200) {
  return new Response(JSON.stringify(o), { status: code, headers: { "Content-Type": "application/json" } });
}
