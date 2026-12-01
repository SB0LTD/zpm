# Contract compile scheduling observations

`database_compile_seconds.tsv` comes from the team's integration scheduling
experiment, commit `f44c2d1d6ff52af5a7c87aa10ef8f681649a9913`, using timings
from [run 46346553911](https://github.com/SB0LTD/zpm/actions/runs/46346553911).
That ReleaseSafe graph took about 4 hours 45 minutes in a single Linux job.

`tools/database_shards.py` uses these observations only to balance work. All
SQL contract membership comes from the current build graph, with rejection of
unrecognized membership syntax. A new contract gets the observed median weight
and remains mandatory. Each platform also runs the complete original non-SQL
database/native/CLI aggregates. No contract or benchmark threshold is selected
using these durations; they are not current runtime performance evidence.
