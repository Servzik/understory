# Progress

**Current phase:** Phase 3 (build), Part A networking. Pilot feedback: "proceed" (2026-11-17), no
corrections requested.

**Next exact step:** finish A10 by applying the sceptical-reviewer findings, commit, then start A11
(TCP in depth): extend `labs/03-networking-fundamentals` with an A11 script (netem delay and loss,
`ss -ti` congestion window, SYN and accept-queue overflow, refused vs dropped, TIME_WAIT and port
exhaustion, keepalive), run it, write the chapter around its output, review, bank entries, flashcards.

## Done

| Phase | Item | Notes |
|---|---|---|
| 0 | Environment check | Docker Desktop 29.9.3 + WSL2 installed by the user on 2026-11-17; Git, kubectl, helm, kind, Go, Terraform, make, Syft, Grype, Cosign, Kyverno CLI, crane, Python venv with MkDocs and Checkov |
| 1 | Scaffold, `CONTENT_PLAN.md`, tracking files | |
| 2 | Pilot (a): Part B, The Life of a Request | 10 pages; lab **tested** on kind; measured shutdown race and real nftables rules folded into B4 and B6 |
| 2 | Pilot (b): F8 Signed-image admission | Chapter; static and cluster labs **tested**; findings on Kyverno failure modes folded in |
| 2 | Site fixes | Includes resolve from any directory; `.claude/launch.json` serves the site in the app's browser pane |
| 3 | A10 IP, CIDR, ARP, routing and NAT | Chapter, namespace lab **tested** (11/11), 6 bank entries + 5 in chapter, 29 flashcards, cheat sheet section; sceptical-reviewer findings (16) applied |

## Counts so far

| | Done | Target |
|---|---|---|
| Chapters written | 12 pages (A10, Part B ×10, F8) | about 165 |
| Interview entries (full format) | 49 | 600+ |
| Troubleshooting scenarios | 6 | 40 |
| Flashcards | 105 | about 1,500 |
| Labs tested | 3 (networking A10, life of a request, supply chain static + cluster) | 18 |

## Build order from here

Part A networking (A11 TCP, A12 DNS, A13 TLS, A14 HTTP, A15 load balancing, A16 VPN and firewalls,
A17 packet capture, A18 numbers), then Part A Linux (A1 to A9), then Part C Kubernetes (P0 chapters),
then E, G, D, K, M, N, L, then P1 (rest of F, J, P1 chapters of C/D/E/G), then P2 (H, I).

## Known weak spots (read critically)

- F8 is long (about 55 minutes); splitting into F1 to F7 is planned when Part F is built out.
- The GitHub Actions keyless workflow is untested (needs a repository).
- Some Part B kernel defaults are from documentation rather than measurement (`VERIFY.md` V-003, V-005).
