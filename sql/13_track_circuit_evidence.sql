-- Review follow-up 2027-01-01: use live train positions at Penn in the track odds.
-- Why: while an outbound NJ Transit train waits at Penn, the position feed (penn.vehicle_positions,
-- logged by penn-vehicles) reports the track circuit ('AA-...') it is sitting on. Each train's last
-- circuit before its track was posted matched the track it was given 613 of 614 times out of sample
-- (lookup learned Dec 17-24, tested Dec 25-Jan 1), usually ~15 min before posting.
-- Adds: penn.track_circuit_map (circuit -> track, rebuilt daily by cron penn-refresh-circuit-map),
-- penn.refresh_circuit_map(), penn.circuit_track(); score_cases_v2 gains optional setting ckt_weight
-- (default 0 = off; same signature); penn_board rows gain key at_track; new active settings version
-- with ckt_weight 0.95. Replay, 900 trains Dec 25-Jan 1: top pick 25.1% -> 72.1%, logloss 2.097 -> 0.826.
-- If the position logger stops, trains just have no reading and get the normal odds.

create table if not exists penn.track_circuit_map (
  track_ckt  text primary key,
  track      text not null,
  n          int not null,
  purity     numeric not null,
  updated_at timestamptz not null default now()
);
alter table penn.track_circuit_map enable row level security;

-- Learn which Penn track circuit ('AA-...') means which track, from outbound trains waiting at Penn:
-- each train's last circuit reading before its track was posted vs the track it was given.
-- Keeps circuits seen >= 3 times with >= 90% agreement. Leaves the old map alone if there is too little data.
create or replace function penn.refresh_circuit_map(p_until date default null, p_days int default 21)
returns int language plpgsql as $f$
declare n int; total int;
begin
  create temp table if not exists _ckt on commit drop as select null::text track_ckt, null::text track limit 0;
  truncate _ckt;
  insert into _ckt
  select distinct on (d.service_date, d.train_id) v.track_ckt, d.first_track
  from penn.vehicle_positions v
  join penn.departures d on d.train_id = v.train_id and d.sched_dep = v.sched_dep
  where not v.eastbound and v.next_stop = 'New York' and v.track_ckt like 'AA-%'
    and not d.is_amtrak and d.first_track is not null and d.posted_live
    and v.polled_at < d.track_posted_at
    and d.service_date >= coalesce(p_until, (now() at time zone 'America/New_York')::date) - p_days
    and (p_until is null or d.service_date <= p_until)
  order by d.service_date, d.train_id, v.polled_at desc;
  select count(*) into total from _ckt;
  if total < 200 then return -total; end if;
  delete from penn.track_circuit_map;
  insert into penn.track_circuit_map (track_ckt, track, n, purity)
  select track_ckt, top_track, cnt, round(top_n::numeric / cnt, 3)
  from (select track_ckt, count(*) cnt,
               mode() within group (order by track) top_track,
               max(c) top_n
        from (select track_ckt, track, count(*) over (partition by track_ckt, track) c from _ckt) z
        group by track_ckt) q
  where cnt >= 3 and top_n::numeric / cnt >= 0.9;
  get diagnostics n = row_count;
  return n;
end $f$;

-- Track a waiting outbound train is sitting on, from its latest Penn circuit reading at or before p_asof
-- (within 90 minutes). Null if no reading or the latest circuit is not in the map.
create or replace function penn.circuit_track(p_train text, p_sched timestamptz, p_asof timestamptz)
returns text language sql stable as $f$
  select m.track
  from (select v.track_ckt from penn.vehicle_positions v
        where v.train_id = p_train and v.sched_dep = p_sched
          and not v.eastbound and v.next_stop = 'New York' and v.track_ckt like 'AA-%'
          and v.polled_at <= p_asof and v.polled_at > p_asof - interval '90 minutes'
        order by v.polled_at desc limit 1) l
  join penn.track_circuit_map m on m.track_ckt = l.track_ckt
$f$;

-- score_cases_v2: new optional setting ckt_weight (default 0 = off). When a waiting train sits on a
-- mapped circuit, that track gets ckt_weight of the probability; the rest keeps the normal model's shape.
CREATE OR REPLACE FUNCTION penn.score_cases_v2(p_cases jsonb, p_params jsonb)
 RETURNS TABLE(case_id text, track text, probability numeric, history_n integer, occupied_by text)
 LANGUAGE sql
 STABLE
AS $function$
with prm as (
  select coalesce((p_params->>'base_window')::numeric::int, 28)  as base_window,
         coalesce((p_params->>'base_decay')::numeric, 21)       as base_decay,
         coalesce((p_params->>'smooth')::numeric, 0.5)          as smooth,
         coalesce((p_params->>'line_k')::numeric, 20)           as line_k,
         coalesce((p_params->>'tod_k')::numeric, 15)            as tod_k,
         coalesce((p_params->>'own_k')::numeric, 8)             as own_k,
         coalesce((p_params->>'own_decay')::numeric, 45)        as own_decay,
         coalesce((p_params->>'own_window')::numeric::int, 120) as own_window,
         coalesce((p_params->>'daytype_mismatch')::numeric, .35) as daytype_mismatch,
         coalesce((p_params->>'block_near')::numeric, .03)      as block_near,
         coalesce((p_params->>'block_far')::numeric, .5)        as block_far,
         coalesce((p_params->>'near_window')::numeric, 10)      as near_window,
         least(greatest(coalesce((p_params->>'ckt_weight')::numeric, 0), 0), 0.999) as ckt_weight
),
c as (
  select x.case_id, x.train_id, x.line_code, x.sched_dep, x.asof,
         coalesce(x.blockers, '{}'::jsonb) as blockers,
         (x.asof at time zone 'America/New_York')::date as asof_date,
         extract(isodow from x.sched_dep at time zone 'America/New_York') in (6, 7) as weekend,
         penn.tod_bucket(x.sched_dep) as tod,
         case when (select ckt_weight from prm) > 0
              then penn.circuit_track(x.train_id, x.sched_dep, x.asof) end as ckt_track
  from jsonb_to_recordset(p_cases) as x(case_id text, train_id text, line_code text, destination text,
                                        sched_dep timestamptz, eff_dep timestamptz, asof timestamptz, blockers jsonb)
),
recent as (
  select d.service_date, d.track, d.line_code, penn.tod_bucket(d.sched_dep) as tod, d.track_posted_at
  from penn.departures d
  where not d.is_amtrak and d.track is not null
    and d.service_date >= (select min(asof_date) from c) - (select base_window from prm)
),
hist as (
  select c.case_id, r.track,
         exp(-(c.asof_date - r.service_date)::numeric / prm.base_decay) as w,
         (r.line_code = c.line_code) as same_line,
         (r.line_code = c.line_code and r.tod = c.tod) as same_line_tod
  from c cross join prm
  join recent r on r.service_date >= c.asof_date - prm.base_window
   and (r.service_date < c.asof_date or r.track_posted_at < c.asof)
),
own as (
  select c.case_id, d.track,
         sum(exp(-(c.asof_date - d.service_date)::numeric / prm.own_decay)
             * case when (extract(isodow from d.service_date) in (6, 7)) = c.weekend then 1 else prm.daytype_mismatch end) as w,
         count(*)::int as n
  from c cross join prm
  join penn.departures d on d.train_id = c.train_id and d.track is not null and not d.is_amtrak
   and d.service_date < c.asof_date and d.service_date >= c.asof_date - prm.own_window
  group by 1, 2
),
agg as (
  select case_id, track,
         sum(w) as w_st,
         coalesce(sum(w) filter (where same_line), 0) as w_ln,
         coalesce(sum(w) filter (where same_line_tod), 0) as w_lt
  from hist group by 1, 2
),
universe as (
  select a.case_id, a.track from agg a
  union select o.case_id, o.track from own o
),
j as (
  select u.case_id, u.track,
         coalesce(a.w_st, 0) as w_st, coalesce(a.w_ln, 0) as w_ln, coalesce(a.w_lt, 0) as w_lt,
         coalesce(o.w, 0) as w_own, coalesce(o.n, 0) as n_own,
         count(*) over (partition by u.case_id) as nu
  from universe u
  left join agg a on a.case_id = u.case_id and a.track = u.track
  left join own o on o.case_id = u.case_id and o.track = u.track
),
tot as (
  select j.*,
         sum(w_st)  over (partition by case_id) as t_st,
         sum(w_ln)  over (partition by case_id) as t_ln,
         sum(w_lt)  over (partition by case_id) as t_lt,
         sum(w_own) over (partition by case_id) as t_own
  from j
),
p_station as (
  select t.*, (t.w_st + prm.smooth) / (t.t_st + prm.smooth * t.nu) as p_st from tot t cross join prm
),
p_line as (
  select p.*, (p.w_ln + prm.line_k * p.p_st) / (p.t_ln + prm.line_k) as p_ln from p_station p cross join prm
),
p_time as (
  select p.*, (p.w_lt + prm.tod_k * p.p_ln) / (p.t_lt + prm.tod_k) as p_lt from p_line p cross join prm
),
p_train as (
  select p.*,
         case when p.t_own > 0
              then (1 - p.t_own / (p.t_own + prm.own_k)) * p.p_lt + (p.t_own / (p.t_own + prm.own_k)) * (p.w_own / p.t_own)
              else p.p_lt end as p_tr
  from p_time p cross join prm
),
blk as (
  select c.case_id, b.key as track, (b.value->>'gap')::numeric as gap, b.value->>'who' as who
  from c cross join lateral jsonb_each(c.blockers) b
),
scored as (
  select p.case_id, p.track, p.n_own,
         p.p_tr * case when bl.gap is null then 1
                       when bl.gap >= -prm.near_window then prm.block_near
                       else prm.block_far end as score,
         bl.who
  from p_train p cross join prm
  left join blk bl on bl.case_id = p.case_id and bl.track = p.track
),
norm as (
  select s.case_id, s.track, s.score / nullif(sum(s.score) over (partition by s.case_id), 0) as p, s.n_own, s.who
  from scored s
),
ck as (
  select c.case_id, c.ckt_track from c where c.ckt_track is not null
),
allr as (
  select * from norm
  union all
  select ck.case_id, ck.ckt_track, 0::numeric, 0, null::text
  from ck where not exists (select 1 from norm n where n.case_id = ck.case_id and n.track = ck.ckt_track)
)
select a.case_id, a.track,
       round(case when ck.ckt_track is null then a.p
                  else (1 - prm.ckt_weight) * coalesce(a.p, 0) + prm.ckt_weight * (a.track = ck.ckt_track)::int end, 4),
       a.n_own, a.who
from allr a cross join prm
left join ck on ck.case_id = a.case_id;
$function$;

-- Board feed: new key at_track (track a waiting train is sitting on, when known). Existing keys unchanged.
CREATE OR REPLACE FUNCTION public.penn_board()
 RETURNS json
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'penn', 'pg_temp'
AS $function$
  select json_build_object(
    'rows', coalesce((select json_agg(u order by u.sched_dep) from (
              select u.train_id, u.line_name, u.destination, u.sched_dep, u.sec_late, u.status, u.track,
                     u.top_track, u.top_prob, u.second_track, u.second_prob, b.line_code,
                     tc.usual_track, tc.top_n as usual_n, tc.trips, tc.consistency, tc.daytype,
                     case when u.track is null then penn.circuit_track(u.train_id, u.sched_dep, now()) end as at_track
              from penn.upcoming() u
              join penn.board b using (train_id)
              left join penn.train_consistency tc
                on tc.train_id = u.train_id
               and tc.daytype = case when extract(isodow from u.sched_dep at time zone 'America/New_York') in (6, 7) then 'weekend' else 'weekday' end
            ) u), '[]'::json),
    'last_ok', (select max(polled_at) from penn.poll_log where ok),
    'feed_state', (select case
                     when message like 'NJT_USERNAME%' then 'no_login'
                     when message like 'NJT login failed%' or message like 'Waiting to retry%' then 'login_failed'
                     else 'error' end
                   from penn.poll_log where not ok
                     and polled_at > coalesce((select max(polled_at) from penn.poll_log where ok), '-infinity')
                   order by id desc limit 1),
    'days', (select count(distinct service_date) from penn.departures),
    'trains_seen', (select count(*) from penn.departures),
    'accuracy', penn.accuracy_summary(7),
    'disruption', penn.disruption_now(),
    'alerts', coalesce((select json_agg(x order by x.published_at desc) from (
                select published_at, description, kind, line_code
                from penn.alerts
                where not is_advisory and kind <> 'other' and published_at > now() - interval '60 minutes'
                order by published_at desc limit 4) x), '[]'::json),
    'inbound', penn.inbound_now(),
    'inbound_updated', (select max(polled_at) from penn.vehicle_positions where polled_at > now() - interval '6 minutes')
  );
$function$;

-- Build the lookup now, and rebuild it daily at 09:05 UTC.
select penn.refresh_circuit_map() as circuits_mapped;
select cron.schedule('penn-refresh-circuit-map', '5 9 * * *', $$select penn.refresh_circuit_map()$$);

-- Switch it on: new active settings version = current settings + ckt_weight 0.95
-- (only if the lookup has at least 10 circuits; otherwise nothing changes).
do $$
declare cur jsonb := penn.active_params();
begin
  if (select count(*) from penn.track_circuit_map) >= 10 and coalesce((cur->>'ckt_weight')::numeric, 0) = 0 then
    update penn.model_params set active = false where active;
    insert into penn.model_params (params, active, note)
    values (cur || '{"ckt_weight": 0.95}'::jsonb, true,
      'Review 2027-01-01: added track-circuit evidence (a train waiting at Penn on a known circuit gets 95% on that track). Replay Dec 25-Jan 1, 900 trains, lookup learned Dec 17-24 only: top pick 25.1% -> 72.1%, top two 43.0% -> 75.7%, logloss 2.097 -> 0.826.');
  end if;
end $$;

select version, active, params->>'ckt_weight' ckt_weight from penn.model_params order by version desc limit 2;
