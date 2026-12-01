# Part K cheat sheet: system design

Sections are added as each Part K chapter is written. Written so far: K0.

## K0 Method and scoring rubric

**The 60-second version.** Restate, agree the top three requirements and SLOs, then only the numbers that change a
decision. A simple working design, scaled step by step (NALSD: possible, better, feasible, resilient). Deep dives on
the crux, chosen by you, each with a decision. Failure analysis by domain. Finish with rollout, observability and
cost. Scored on navigation, design, depth and communication, not on final numbers.

| | |
|---|---|
| 45 minutes | clarify 5 · numbers 5 · interface 5 · high level 12 · deep dives 10 · failures 5 · operations 3 |
| Numbers | only when they decide; assumptions aloud; powers of ten; peak; every binding resource |
| Conversions | 86,400 s a day; 1M a day is about 12/s; 1 KB x 1B = 1 TB |
| Sizing | cores = rate x CPU s / utilisation; servers x N/(N-1) for zones; in flight = rate x latency |
| Failure domains | process, node, zone, Region, dependency, bad change, overload, control plane |
| Staff | crux early, cut complexity, decide, depth from experience, operating the system |
| NALSD figures | 86.4 TB/day; 2,500 disks; 1,563 machines (reproduced) |
