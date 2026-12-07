-- Switch the live app to model v2 (tuned on Dec 2–5, checked on Dec 6–7).
-- To roll back: update penn.model_params set active = (version = 1);

-- Live predictions go through the dispatcher, which picks the model from the active settings.
create or replace function penn.score_cases(p_cases jsonb, p_params jsonb)
returns table (case_id text, track text, probability numeric, history_n int, occupied_by text)
language sql stable as $$
  select * from penn.score_any(p_cases, p_params)
$$;

update penn.model_params set active = false where active;
insert into penn.model_params (params, active, note)
values ('{"model": "v2", "base_window": 28, "base_decay": 21, "smooth": 0.5,
          "line_k": 300, "tod_k": 80, "own_k": 8, "own_decay": 45, "own_window": 120,
          "daytype_mismatch": 0.35, "block_near": 0.03, "block_far": 0.5, "near_window": 10}'::jsonb,
        true,
        'Model v2 (base rates + shrunk train history). Replay on Dec 6-7: top pick 24% vs 14% for v1, shown confidence 25% vs actual 24%');

-- Accuracy on the pages covers only the settings now in use, so old-model misses don't linger.
create or replace function penn.accuracy_summary(p_days int default 7)
returns json language sql stable as $$
  select json_build_object(
    'days', p_days,
    'n', count(*),
    'top1', round(avg(coalesce(l.top_track = d.track, false)::int), 3),
    'top2', round(avg(coalesce(d.track in (l.probs->0->>'t', l.probs->1->>'t'), false)::int), 3),
    'version', penn.active_version())
  from penn.prediction_log l
  join penn.departures d on d.service_date = l.service_date and d.train_id = l.train_id
  where d.track is not null and l.top_track is not null
    and l.params_version = penn.active_version()
    and l.service_date >= (now() at time zone 'America/New_York')::date - p_days;
$$;

-- Weekly tuner: nudge whichever settings the active model uses, within sensible ranges.
create or replace function penn.tune(p_days int default 28, p_limit int default 1500, p_min_cases int default 300)
returns json language plpgsql as $$
declare
  cur      jsonb := penn.active_params();
  cur_ver  int   := penn.active_version();
  best     jsonb;
  base     record;
  best_r   record;
  chk_base record;
  chk_best record;
  r        record;
  k        text;
  m        numeric;
  v        numeric;
  cand     jsonb;
  new_ver  int;
  adopted  boolean := false;
  keys     text[];
begin
  select array_agg(key order by key) into keys
  from jsonb_each(cur) where jsonb_typeof(value) = 'number';

  select * into base     from penn.eval_model(cur, p_days, p_limit, 7);
  select * into chk_base from penn.eval_model(cur, 6, p_limit, 0);
  if base.cases < p_min_cases or chk_base.cases < 100 then
    insert into penn.tuning_runs (cases, from_version, base_top1, base_logloss, adopted, note)
    values (base.cases, cur_ver, base.top1, base.logloss, false,
            format('Not enough finished predictions yet (%s tuning + %s check; need %s + 100)',
                   base.cases, chk_base.cases, p_min_cases));
    return json_build_object('adopted', false, 'cases', base.cases, 'check_cases', chk_base.cases, 'note', 'not enough data');
  end if;

  best := cur; best_r := base;
  foreach k in array keys loop
    foreach m in array array[0.5, 0.75, 1.33, 2.0] loop
      v := (best->>k)::numeric * m;
      if k in ('daytype_mismatch','block_near','block_far') then v := least(v, 1); end if;
      if k in ('own_window','sim_window') then v := least(greatest(round(v), 7), 365); end if;
      if k = 'base_window' then v := least(greatest(round(v), 7), 90); end if;
      if k in ('sim_minutes','near_window') then v := least(greatest(round(v), 2), 180); end if;
      if k in ('own_decay','sim_decay','base_decay') then v := least(greatest(round(v, 1), 3), 365); end if;
      if k in ('line_k','tod_k','own_k') then v := least(greatest(round(v, 2), 0.5), 1000000); end if;
      if k = 'smooth' then v := least(greatest(v, 0.05), 10); end if;
      v := round(v, 4);
      if v = (best->>k)::numeric then continue; end if;
      cand := jsonb_set(best, array[k], to_jsonb(v));
      select * into r from penn.eval_model(cand, p_days, p_limit, 7);
      if r.logloss < best_r.logloss then best := cand; best_r := r; end if;
    end loop;
  end loop;

  select * into chk_best from penn.eval_model(best, 6, p_limit, 0);
  if best_r.logloss < base.logloss * 0.995 and chk_best.logloss < chk_base.logloss * 0.995
     and chk_best.top1 >= chk_base.top1 then
    update penn.model_params set active = false where active;
    insert into penn.model_params (params, active, note)
    values (best, true, format('Tuned on %s trains, checked on %s more: top pick %s%% -> %s%% on the check week',
            base.cases, chk_base.cases, round(chk_base.top1 * 100, 1), round(chk_best.top1 * 100, 1)))
    returning version into new_ver;
    adopted := true;
  end if;

  insert into penn.tuning_runs (cases, from_version, base_top1, base_logloss, best_top1, best_logloss,
                                check_cases, check_base_top1, check_base_logloss, check_best_top1, check_best_logloss,
                                adopted, new_version, best_params, note)
  values (base.cases, cur_ver, base.top1, base.logloss, best_r.top1, best_r.logloss,
          chk_base.cases, chk_base.top1, chk_base.logloss, chk_best.top1, chk_best.logloss,
          adopted, new_ver, best,
          case when adopted then 'Adopted new settings'
               when best_r.logloss < base.logloss * 0.995 then 'Kept current settings (gain did not hold up on the check week, or top pick got worse)'
               else 'Kept current settings (no clear improvement)' end);

  return json_build_object('adopted', adopted, 'cases', base.cases, 'check_cases', chk_base.cases,
    'check_top1_before', chk_base.top1, 'check_top1_after', chk_best.top1,
    'check_logloss_before', chk_base.logloss, 'check_logloss_after', chk_best.logloss, 'new_version', new_ver);
end $$;
