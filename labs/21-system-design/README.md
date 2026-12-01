# Lab 21: system design estimates

**Status: tested.** `run-k0.sh` (3 checks) passed 3/3 on 2026-12-02 (Python 3 from the repository `.venv`, Git Bash).
**Time:** seconds. No Docker.

```bash
bash labs/21-system-design/run-k0.sh
python3 labs/21-system-design/estimate.py rate 2e8 3                 # 200 million a day, peak 3x average
python3 labs/21-system-design/estimate.py servers 7000 0.05 8 0.6 3  # peak rate, CPU s, cores, utilisation, zones
```

`estimate.py` is a back-of-the-envelope helper for Part K: rates from daily counts, storage, servers at a target
utilisation and with a zone's worth of spare capacity, Little's law, bandwidth, and device counts. Units are decimal.
Every result is **computed**, not measured. `run-k0.sh` checks the helper against arithmetic published elsewhere, so
that later chapters can use it:

| Section | Compared with | Result |
|---|---|---|
| 1. NALSD | Google SRE workbook, chapter 12: 86.4 TB a day, 2,500 disks, 1,563 machines | all three reproduced |
| 2. A18 | the handbook's worked example: about 2,300 a second, 350 cores, about 73 servers, about 110 to lose a zone, 700 in flight | reproduced; per-zone rounding gives 111 |
| 3. D10 | a load of 4 instances across 3 AZs: 6 | reproduced |

### Break it

1. Switch the helper to binary units and rerun section 1.
2. Size A18's example for four zones.
3. Give NALSD's machines 256 GB of RAM.

### What you should now be able to explain

- How to turn a daily count into a peak rate, and a peak rate into servers with a failure margin.
- Why NALSD's single machine fails on IOPS and RAM before the design is distributed.
