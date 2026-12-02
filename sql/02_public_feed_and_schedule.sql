-- Public read-only feed now also carries recent accuracy.
create or replace function public.penn_board()
returns json
language sql stable security definer
set search_path = penn, pg_temp
as $$
  select json_build_object(
    'rows', coalesce((select json_agg(u order by u.sched_dep) from (
              select u.train_id, u.line_name, u.destination, u.sched_dep, u.sec_late, u.status, u.track,
                     u.top_track, u.top_prob, u.second_track, u.second_prob, b.line_code
              from penn.upcoming() u join penn.board b using (train_id)) u), '[]'::json),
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
    'accuracy', penn.accuracy_summary(7)
  );
$$;
revoke all on function public.penn_board() from public;
grant execute on function public.penn_board() to anon, authenticated;

-- Weekly self-tuning: Sundays 3:20am Eastern (08:20 UTC), with no statement time limit.
select cron.unschedule(jobid) from cron.job where jobname = 'penn-weekly-tune';
select cron.schedule('penn-weekly-tune', '20 8 * * 0', $$set statement_timeout = 0; select penn.tune();$$);

-- Keep the poll log from growing forever (prediction and departure history are kept).
select cron.unschedule(jobid) from cron.job where jobname = 'penn-trim-poll-log';
select cron.schedule('penn-trim-poll-log', '40 8 * * *', $$delete from penn.poll_log where polled_at < now() - interval '14 days'$$);
