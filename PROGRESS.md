# Progress

**Current phase:** Phase 3 (build), Part A networking. Pilot feedback: "proceed" (2026-11-17), no
corrections requested.

**Next exact step:** A13 (TLS, PKI and mTLS). Lab `a13-tls.sh` + `tls_server.py` passes 12/12 and the
chapter `docs/01-foundations/13-tls-pki.md` is drafted around it. Remaining: wire it into nav, Part A
index, lab README, LABS, cheat sheet, flashcards, bank entries; run a sceptical-reviewer pass; fix;
commit. Then A14 (HTTP/1.1, HTTP/2, HTTP/3 and QUIC).

## Done

| Phase | Item | Notes |
|---|---|---|
| 0 | Environment check | Docker Desktop 29.9.3 + WSL2 installed by the user on 2026-11-17; Git, kubectl, helm, kind, Go, Terraform, make, Syft, Grype, Cosign, Kyverno CLI, crane, Python venv with MkDocs and Checkov |
| 1 | Scaffold, `CONTENT_PLAN.md`, tracking files | |
| 2 | Pilot (a): Part B, The Life of a Request | 10 pages; lab **tested** on kind; measured shutdown race and real nftables rules folded into B4 and B6 |
| 2 | Pilot (b): F8 Signed-image admission | Chapter; static and cluster labs **tested**; findings on Kyverno failure modes folded in |
| 2 | Site fixes | Includes resolve from any directory; `.claude/launch.json` serves the site in the app's browser pane |
| 3 | A10 IP, CIDR, ARP, routing and NAT | Chapter, namespace lab **tested** (11/11), 6 bank entries + 5 in chapter, 29 flashcards, cheat sheet section; sceptical-reviewer findings (16) applied |
| 3 | A11 TCP in depth | Chapter, lab **tested** (14/14), 5 bank entries + 6 in chapter, 19 flashcards, cheat sheet section; reviewer findings (17) applied. Measurements corrected B2: Linux 6.5+ retries SYNs 1 s apart five times before doubling, a full accept queue drops new SYNs, and a fresh 200 KB transfer was partly receive-window limited |
| 3 | A12 UDP and DNS in depth | Chapter, lab **tested** (15/15; BIND, Unbound, glibc in a local Debian image), 4 bank entries + 5 in chapter, 21 flashcards, cheat sheet section. Measured three "dead nameserver" behaviours: silent 5.0 s, unknown address on the subnet 3.1 s, ICMP refusal 0 s. Reviewer findings (15) applied, including corrections to B1 and B6 (`single-request-reopen` does not serialise queries) |

## Counts so far

| | Done | Target |
|---|---|---|
| Chapters written | 14 pages (A10 to A12, Part B ×10, F8) | about 165 |
| Interview entries (full format) | 69 | 600+ |
| Troubleshooting scenarios | 6 | 40 |
| Flashcards | 153 | about 1,500 |
| Labs tested | 3 lab folders (networking A10 to A12, life of a request, supply chain static + cluster) | 18 |

## Build order from here

Part A networking (A13 TLS, A14 HTTP, A15 load balancing, A16 VPN and firewalls, A17 packet capture,
A18 numbers), then Part A Linux (A1 to A9), then Part C Kubernetes (P0 chapters), then E, G, D, K, M,
N, L, then P1 (rest of F, J, P1 chapters of C/D/E/G), then P2 (H, I).

## Lessons that apply to every later chapter

- Measure before asserting. Real runs overturned three handbook claims so far (SYN retry timing, what
  a full accept queue drops, Kyverno's behaviour when stopped).
- Check that a passing test is passing for the right reason: the first A11 run had three false passes.
- Avoid long shell heredocs for content: write files with the editor tool, then run scripts.

## Known weak spots (read critically)

- F8 is long (about 55 minutes); splitting into F1 to F7 is planned when Part F is built out.
- The GitHub Actions keyless workflow is untested (needs a repository).
- Some Part B kernel defaults are from documentation rather than measurement (`VERIFY.md` V-003, V-005).
