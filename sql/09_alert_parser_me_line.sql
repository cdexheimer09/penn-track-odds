-- Review 2026-12-15: alert parser fix (penn.ingest_alerts).
-- Why: NJ Transit writes Morris & Essex alerts as "M and E train #..." or "Morris and Essex Line ...",
-- which the line-code regex did not recognise, so ~96 of ~430 real-time alerts (about 22%) were stored
-- with line_code = null. "Correction:" prefixes were also missed, and delays written as
-- "up to 1 hour and 10 minutes" / "up to 1 hour 05 min" got minutes_late = null.
-- Change: same signature; recognise "M and E" / "M & E" / "Morris and Essex" -> ME, accept
-- "Correction:" like "Update:", and parse hour-based delays. Replayed over all stored alerts:
-- no existing line_code changed; 98 null line codes would now parse (96 ME, 1 ML, 1 NC); 9 delays gain minutes.
-- Only new alerts are affected (existing rows are not rewritten). The model does not use alerts yet.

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
              when x.description ~* 'train #?\s*\d+' and x.description ~* '\mlate\M|delay' then 'train_delay'
              when x.description ~* 'delay' then 'line_delay'
              else 'other' end,
         case when lm.m is null then null
              when lm.m ~* '^(NJCL|North Jersey Coast)$' then 'NC'
              when lm.m ~* '^(NEC|Northeast Corridor)$' then 'NE'
              when lm.m ~* '^(M\s*(&|and)\s*E|Morris\s*(&|and)\s*Essex)$' then 'ME'
              when lm.m ~* '^(MOBO|Montclair-Boonton)$' then 'MC'
              when lm.m ~* '^(RVL|Raritan Valley)$' then 'RV'
              when lm.m ~* '^PVL$' then 'PV'
              when lm.m ~* '^ACRL$' then 'AC'
              when lm.m ~* '^MBPJ$' then 'ML'
              when lm.m ~* '^BCL$' then 'BC'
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
    select substring(x.description from '(?i)^\s*(?:(?:update|correction)\s*\d*\s*:\s*)?(NJCL|NEC|M\s*(?:&|and)\s*E|MOBO|RVL|PVL|ACRL|MBPJ|BCL|GSL|Gladstone|Montclair-Boonton|Morris\s*(?:&|and)\s*Essex|North Jersey Coast|Northeast Corridor|Raritan Valley)\M') as m
  ) lm
  where x.guid is not null and x.description is not null
  on conflict (guid) do update set last_seen = now(), description = excluded.description;
  get diagnostics n = row_count;
  insert into penn.alert_fetch (feed, fetched_at, ok, message) values (p_feed, now(), true, n || ' items')
  on conflict (feed) do update set fetched_at = now(), ok = true, message = excluded.message;
  return n;
end $function$;
