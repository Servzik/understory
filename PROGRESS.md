# Progress

**Current phase:** Phase 3 (build), Part A networking. Pilot feedback: "proceed" (2026-11-17), no
corrections requested.

**Next exact step:** A14 (HTTP/1.1, HTTP/2, HTTP/3 and QUIC). Lab `a14-http.sh` (image
`http.Dockerfile`: Debian trixie nginx 1.26 with HTTP/3, curl 8.14 with HTTP/3) runs 7/7; its loss
section was just redesigned with no-loss baselines and an HTTP/1.1 x6 comparison. Next: read that run,
write `docs/01-foundations/14-http.md` around the output, wire it, review, bank, flashcards, commit.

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
| 3 | A13 TLS, PKI and mutual TLS | Chapter, lab **tested** (12/12; private root, intermediate, leaves, Python TLS servers), 4 bank entries + 5 in chapter, 24 flashcards, cheat sheet section. Reviewer findings (15) applied: s_client sends SNI by default, CN fallback differs by client, Firefox preloads intermediates instead of AIA fetching, public CAs dropping `clientAuth`. Measured: OpenSSL 3.5 defaults to X25519MLKEM768 (1,533-byte ClientHello); curl 7.87's `time_appconnect` is one round trip late (V-023) |

## Counts so far

| | Done | Target |
|---|---|---|
| Chapters written | 15 pages (A10 to A13, Part B ×10, F8) | about 165 |
| Interview entries (full format) | 78 | 600+ |
| Troubleshooting scenarios | 6 | 40 |
| Flashcards | 177 | about 1,500 |
| Labs tested | 3 lab folders (networking A10 to A13, life of a request, supply chain static + cluster) | 18 |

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
