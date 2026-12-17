-- 2026-12-16: EXPERIMENT - live train positions from NJT getVehicleData.
-- Why: an outbound train's delay at Penn usually comes from the late inbound train whose equipment it uses.
-- Logging inbound trains (and the Penn track circuits they arrive on / outbounds leave from) lets us learn
-- which inbound turns into which outbound, and later test "late inbound" as a model feature.
-- Fully separate from penn-collect: its own edge function (functions/penn-vehicles), tables and cron job.
-- It reuses the collector's stored token read-only (no logins: NJT allows only 5 new tokens a day) and stands
-- down if the departure collector has had any error in the last 10 minutes.
-- Off switch:  update penn.vehicle_config set enabled = false;
-- Remove:      select cron.unschedule('penn-vehicles-every-2-min'); select cron.unschedule('penn-trim-vehicle-positions');

create table if not exists penn.vehicle_config (
  id int primary key default 1 check (id = 1),
  enabled boolean not null default true,
  cron_key text not null default encode(gen_random_bytes(18), 'hex')
);
insert into penn.vehicle_config (id) values (1) on conflict do nothing;
alter table penn.vehicle_config enable row level security;

create table if not exists penn.vehicle_fetch (
  id int primary key default 1 check (id = 1),
  fetched_at timestamptz, ok boolean, n int, stored int, fails int not null default 0, message text
);
insert into penn.vehicle_fetch (id) values (1) on conflict do nothing;
alter table penn.vehicle_fetch enable row level security;

create table if not exists penn.vehicle_positions (
  polled_at     timestamptz not null default now(),
  train_id      text not null,
  line          text,
  eastbound     boolean,
  track_ckt     text,
  last_modified timestamptz,
  sched_dep     timestamptz,
  sec_late      int,
  next_stop     text,
  lat           real,
  lon           real
);
create index if not exists vehicle_positions_train_idx on penn.vehicle_positions (train_id, polled_at);
create index if not exists vehicle_positions_time_idx on penn.vehicle_positions (polled_at);
alter table penn.vehicle_positions enable row level security;

create or replace function penn.parse_njt_dt(s text)
 returns timestamptz language plpgsql immutable as $$
begin
  return (to_timestamp(s, 'DD-Mon-YYYY HH12:MI:SS AM')::timestamp at time zone 'America/New_York');
exception when others then return null;
end $$;

-- Keeps every eastbound train plus any train in the Secaucus-to-Penn area.
create or replace function penn.ingest_vehicles(p_items jsonb)
 returns int language plpgsql as $$
declare n int;
begin
  insert into penn.vehicle_positions (train_id, line, eastbound, track_ckt, last_modified, sched_dep, sec_late, next_stop, lat, lon)
  select x."ID", x."TRAIN_LINE", x."DIRECTION" = 'Eastbound', x."ICS_TRACK_CKT",
         penn.parse_njt_dt(x."LAST_MODIFIED"), penn.parse_njt_dt(x."SCHED_DEP_TIME"),
         case when x."SEC_LATE" ~ '^-?\d+$' then x."SEC_LATE"::int end,
         x."NEXT_STOP",
         case when x."LATITUDE"  ~ '^-?[0-9.]+$' then x."LATITUDE"::real end,
         case when x."LONGITUDE" ~ '^-?[0-9.]+$' then x."LONGITUDE"::real end
  from jsonb_to_recordset(p_items) as x("ID" text, "TRAIN_LINE" text, "DIRECTION" text, "ICS_TRACK_CKT" text,
       "LAST_MODIFIED" text, "SCHED_DEP_TIME" text, "SEC_LATE" text, "NEXT_STOP" text, "LATITUDE" text, "LONGITUDE" text)
  where x."ID" is not null
    and (x."DIRECTION" = 'Eastbound'
         or (x."LONGITUDE" ~ '^-?[0-9.]+$' and x."LATITUDE" ~ '^-?[0-9.]+$'
             and x."LONGITUDE"::real > -74.09 and x."LATITUDE"::real between 40.735 and 40.775));
  get diagnostics n = row_count;
  return n;
end $$;

-- Scheduled (key is read from penn.vehicle_config at run time, never stored in the job text):
-- select cron.schedule('penn-vehicles-every-2-min', '*/2 * * * *', $c$
--   select net.http_post(url := 'https://<project>.supabase.co/functions/v1/penn-vehicles', body := '{}'::jsonb,
--     headers := jsonb_build_object('Content-Type','application/json','Authorization','Bearer <anon key>',
--       'x-penn-key', (select cron_key from penn.vehicle_config where id = 1)), timeout_milliseconds := 30000)
--   where (select enabled from penn.vehicle_config where id = 1) $c$);
-- select cron.schedule('penn-trim-vehicle-positions', '55 8 * * *',
--   $$delete from penn.vehicle_positions where polled_at < now() - interval '21 days'$$);
