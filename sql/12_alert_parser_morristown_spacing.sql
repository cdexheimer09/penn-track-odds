-- Review 2027-01-01: alert parser fix (penn.ingest_alerts).
-- Why: NJ Transit often writes Morris & Essex alerts as "Morristown Line train #...", which the
-- line-code regex did not recognise (107 stored real-time alerts with line_code = null, 65 of them
-- train delays on a line that serves Penn). "Pascack Valley Line", "Bergen County line", "Main Line",
-- "Port Jervis line" and "Atlantic City" were also missed (~56 alerts). Separately, "train  #645"
-- (two spaces) failed the train-delay test ('train #?\s*\d+'), so 6 delay alerts were stored as 'other'
-- and hidden from the board's alert list; delays written only as "is up to 35 minutes due to..." were missed too.
-- Change: same signature; add Morristown -> ME, Pascack Valley -> PV, Bergen County -> BC,
-- Main Line / Port Jervis -> ML, Atlantic City -> AC; train-delay test now 'train\s*#?\s*\d+' and
-- also accepts "up to N min". Replayed over all stored alerts: no existing line_code changed,
-- 172 null line codes would now parse, 6 'other' -> 'train_delay'. Existing rows are not rewritten.
-- Does not affect the model (alerts are only logged / shown).

CREATE OR REPLACE FUNCTION penn.ingest_alerts(p_feed text, p_items jsonb)
 RETURNS integer
 LANGUAGE plpgsql
AS $function$
declare n int;
begin
  insert into penn.alerts as a (guid, feed, published_at, description, is_advisory, kind, line_code, train_id, minutes_late, psny)
  select distinct on (x.guid)
         x.guid, p_feed,
         coalesce(penn.parse_njt_time(x."pubDate"), penn.parse_njt_time(x.title)),
         x.description,
         p_feed = 'notices' or coalesce(x.advisory, '') <> '0',
         case when x.description ~* 'cancel' then 'cancel'
              when x.description ~* 'suspend' then 'suspension'
              when x.description ~* 'train\s*#?\s*\d+' and x.description ~* '\mlate\M|delay|up to\s*\d{1,3}\s*min' then 'train_delay'
              when x.description ~* 'delay' then 'line_delay'
              else 'other' end,
         case when lm.m is null then null
              when lm.m ~* '^(NJCL|North Jersey Coast)$' then 'NC'
              when lm.m ~* '^(NEC|Northeast Corridor)$' then 'NE'
              when lm.m ~* '^(M\s*(&|and)\s*E|Morris\s*(&|and)\s*Essex|Morristown)$' then 'ME'
              when lm.m ~* '^(MOBO|Montclair-Boonton)$' then 'MC'
              when lm.m ~* '^(RVL|Raritan Valley)$' then 'RV'
              when lm.m ~* '^(PVL|Pascack Valley)$' then 'PV'
              when lm.m ~* '^(ACRL|Atlantic City)$' then 'AC'
              when lm.m ~* '^(MBPJ|Main Line|Port Jervis)$' then 'ML'
              when lm.m ~* '^(BCL|Bergen County)$' then 'BC'
              when lm.m ~* '^(GSL|Gladstone)$' then 'GS' end,
         substring(x.description from '(?i)train\s*#\s*(\d{1,5})'),
         coalesce(
           (select hm[1]::int * 60 + coalesce(hm[2]::int, 0)
              from regexp_match(x.description, '(?i)up to\s*(\d{1,2})\s*hours?(?:\s*(?:and\s*)?(\d{1,2})\s*min)?') hm
             where hm is not null),
           nullif(substring(x.description from '(?i)up to\s*(\d{1,3})\s*min'), '')::int),
         case when x.description ~* '(arrival|arriving)\s+(into|in|at)\s+(PSNY|NY Penn|New York|Penn Station New York)' then 'arrival'
              when x.description ~* '(departure|departing)\s+(from)\s+(PSNY|NY Penn|New York|Penn Station New York)' then 'departure' end
  from jsonb_to_recordset(p_items) as x(guid text, title text, description text, "pubDate" text, advisory text)
  cross join lateral (
    select substring(x.description from '(?i)^\s*(?:(?:update|correction)\s*\d*\s*:\s*)?(NJCL|NEC|M\s*(?:&|and)\s*E|MOBO|RVL|PVL|ACRL|MBPJ|BCL|GSL|Gladstone|Montclair-Boonton|Morris\s*(?:&|and)\s*Essex|Morristown|North Jersey Coast|Northeast Corridor|Raritan Valley|Pascack Valley|Bergen County|Main Line|Port Jervis|Atlantic City)\M') as m
  ) lm
  where x.guid is not null and x.description is not null
  on conflict (guid) do update set last_seen = now(), description = excluded.description;
  get diagnostics n = row_count;
  insert into penn.alert_fetch (feed, fetched_at, ok, message) values (p_feed, now(), true, n || ' items')
  on conflict (feed) do update set fetched_at = now(), ok = true, message = excluded.message;
  return n;
end $function$;
