# Penn Track Odds

Live NJ Transit departures from New York Penn Station with predicted boarding tracks.

Departure data is obtained from NJ Transit and stored on this app's own server (Supabase). It updates about once a minute and may not be real time; check the station boards before you board. This app is not affiliated with or licensed by NJ Transit.

## How predictions improve

- Every minute the collector logs the odds shown for each train until its track is posted (`penn.prediction_log`).
- `penn.accuracy_daily` scores those logged odds against the posted tracks.
- Every Sunday `penn.tune()` replays weeks 2–4 of logged predictions with each setting nudged up and down, then checks the result on the most recent week (which it never tuned on). New settings are adopted only if the odds are clearly more accurate on both and the top pick is right at least as often. Every run is recorded in `penn.tuning_runs`; every settings version in `penn.model_params`.

The SQL for this is in `sql/`.
