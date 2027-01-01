// penn-gtfs: loads NJ Transit's published rail timetable (static GTFS, https://www.njtransit.com/rail_data.zip)
// into penn.gtfs_* tables for the Station page. Separate from the departure collector and the position logger;
// it never uses the NJT RailData login.
// - Runs only when called with the private key in penn.gtfs_config (sent by its own weekly cron job).
// - Skips the reload when the file hasn't changed, unless called with ?force=1.
// - Replaces the tables in one transaction, so the Station page never sees a half-loaded timetable.
import postgres from "npm:postgres@3.4.4";
import { unzipSync, strFromU8 } from "npm:fflate@0.8.2";

const FEED = "https://www.njtransit.com/rail_data.zip";

function parseCsv(text: string): Record<string, string>[] {
  const rows: string[][] = [];
  let row: string[] = [], field = "", q = false;
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (q) {
      if (c === '"') { if (text[i + 1] === '"') { field += '"'; i++; } else q = false; }
      else field += c;
    } else if (c === '"') q = true;
    else if (c === ",") { row.push(field); field = ""; }
    else if (c === "\n" || c === "\r") {
      if (c === "\r" && text[i + 1] === "\n") i++;
      row.push(field); field = "";
      if (row.length > 1 || row[0] !== "") rows.push(row);
      row = [];
    } else field += c;
  }
  if (field !== "" || row.length) { row.push(field); rows.push(row); }
  const head = (rows.shift() ?? []).map(h => h.trim().replace(/^\uFEFF/, ""));
  return rows.map(r => Object.fromEntries(head.map((h, i) => [h, (r[i] ?? "").trim()])));
}

const nz = (s: string | undefined) => (s === undefined || s === "" ? null : s);
const int = (s: string | undefined) => (s === undefined || s === "" || isNaN(+s) ? null : +s);

Deno.serve(async (req: Request) => {
  const sql = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 1 });
  const note = async (msg: string) => { await sql`update penn.gtfs_config set message = ${msg} where id = 1`; };
  try {
    const [cfg] = await sql`select cron_key, feed_stamp from penn.gtfs_config where id = 1`;
    if (!cfg || req.headers.get("x-penn-key") !== cfg.cron_key) return json({ ok: false, error: "forbidden" }, 403);
    const force = new URL(req.url).searchParams.get("force") === "1";

    const r = await fetch(FEED, { signal: AbortSignal.timeout(60000) });
    if (!r.ok) { await note(`download failed: HTTP ${r.status}`); return json({ ok: false, status: r.status }); }
    const buf = new Uint8Array(await r.arrayBuffer());
    const stamp = `${r.headers.get("last-modified") ?? ""}|${buf.length}`;
    if (!force && stamp === cfg.feed_stamp) { await note("unchanged"); return json({ ok: true, skipped: "unchanged" }); }

    const files = unzipSync(buf, { filter: (f) => /^(stops|routes|trips|stop_times|calendar_dates)\.txt$/i.test(f.name.split("/").pop() ?? "") });
    const get = (name: string) => {
      const key = Object.keys(files).find(k => (k.split("/").pop() ?? "").toLowerCase() === name);
      return key ? parseCsv(strFromU8(files[key])) : [];
    };
    const stops = get("stops.txt").map(s => ({ stop_id: s.stop_id, stop_code: nz(s.stop_code), stop_name: s.stop_name, lat: nz(s.stop_lat), lon: nz(s.stop_lon) }));
    const routes = get("routes.txt").map(x => ({ route_id: x.route_id, short_name: nz(x.route_short_name), long_name: nz(x.route_long_name), color: nz(x.route_color) }));
    const trips = get("trips.txt").map(t => ({ trip_id: t.trip_id, route_id: nz(t.route_id), service_id: nz(t.service_id), headsign: nz(t.trip_headsign),
      direction_id: int(t.direction_id), block_id: nz(t.block_id), short_name: nz(t.trip_short_name), raw: t }));
    const times = get("stop_times.txt").map(s => ({ trip_id: s.trip_id, stop_sequence: int(s.stop_sequence), stop_id: s.stop_id,
      arr: nz(s.arrival_time), dep: nz(s.departure_time), pickup: int(s.pickup_type), dropoff: int(s.drop_off_type) }));
    const cal = get("calendar_dates.txt").map(c => ({ service_id: c.service_id,
      date: `${c.date.slice(0, 4)}-${c.date.slice(4, 6)}-${c.date.slice(6, 8)}`, exception_type: int(c.exception_type) }));
    if (!stops.length || !trips.length || !times.length) { await note("file missing expected tables"); return json({ ok: false }); }

    const batch = async (tx: postgres.TransactionSql, table: string, rows: Record<string, unknown>[], cols: string[]) => {
      for (let i = 0; i < rows.length; i += 2000) await tx`insert into ${tx("penn." + table)} ${tx(rows.slice(i, i + 2000), cols)}`;
    };
    await sql.begin(async (tx) => {
      await tx`delete from penn.gtfs_stop_times`; await tx`delete from penn.gtfs_trips`;
      await tx`delete from penn.gtfs_stops`; await tx`delete from penn.gtfs_routes`; await tx`delete from penn.gtfs_calendar_dates`;
      await batch(tx, "gtfs_stops", stops, ["stop_id", "stop_code", "stop_name", "lat", "lon"]);
      await batch(tx, "gtfs_routes", routes, ["route_id", "short_name", "long_name", "color"]);
      await batch(tx, "gtfs_trips", trips, ["trip_id", "route_id", "service_id", "headsign", "direction_id", "block_id", "short_name", "raw"]);
      await batch(tx, "gtfs_stop_times", times, ["trip_id", "stop_sequence", "stop_id", "arr", "dep", "pickup", "dropoff"]);
      await batch(tx, "gtfs_calendar_dates", cal, ["service_id", "date", "exception_type"]);
      const counts = { stops: stops.length, routes: routes.length, trips: trips.length, stop_times: times.length, calendar_dates: cal.length };
      await tx`update penn.gtfs_config set loaded_at = now(), feed_stamp = ${stamp}, counts = ${tx.json(counts)}, message = 'loaded' where id = 1`;
    });
    return json({ ok: true, stops: stops.length, trips: trips.length, stop_times: times.length });
  } catch (e) {
    try { await note(String(e).slice(0, 200)); } catch { /* ignore */ }
    return json({ ok: false, error: String(e).slice(0, 200) }, 500);
  } finally {
    await sql.end();
  }
});

function json(o: unknown, code = 200) {
  return new Response(JSON.stringify(o), { status: code, headers: { "Content-Type": "application/json" } });
}
