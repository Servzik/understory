# Progress

**Current phase:** Phase 3 (build), Part A networking. Pilot feedback: "proceed" (2026-11-17), no
corrections requested.

**Next exact step:** apply the A15 sceptical-review findings (14 items + 5 missing topics, received
2026-11-17, not yet applied). Key fixes: the single curl `000` in section 3 is a probe artefact (HAProxy
default `retries 3` to the same dead server, ~1 s apart, outlasted `--max-time 2`), so reword "one
failed request" everywhere and change break-it 2 to `option redispatch` only; drop "54" from random(2)
(only 81 measured) and say its p95 did not improve; retries "3 layers x 3 retries" is 64 attempts
(4^3), not 27; kube-proxy random only in iptables/nftables modes (IPVS rr, deprecated); `private` vs
`no-store`; cache key and `Vary` vary by CDN; `externalTrafficPolicy: Local`; "many" not "most"
platforms use anycast; Maglev trades a little disruption for balance; drain still accepts sticky
traffic; ECS (1.1.1.1 does not send it); hands-on grep anchors; health-check worst case for a hung
backend ~ fall x (timeout + inter). Add: L4 fleets (ECMP + Maglev/Katran, DSR), deregistration delay
(AWS 300 s) and readiness vs liveness, zone-aware routing, named knobs (Envoy outlier_detection,
HAProxy slowstart, hash-balance-factor), upstream keep-alive (`http-reuse`, nginx `keepalive`).
Then commit A15. Then A16: `a16-vpn-fw.sh` + `vpn.Dockerfile` written; first run hung in section 2
because a bare `wait` also waits for the background servers. Track the tcpdump PID and `wait $pid`
(same lesson as A11), rerun, write the chapter.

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
| 3 | A15 Load balancing, proxies, CDNs and anycast (review fixes pending) | Chapter, lab **tested** (9/9; HAProxy 3.0.11 and nginx in a local Debian image), 4 bank entries + 5 in chapter, 20 flashcards, cheat sheet section |
| 3 | A14 HTTP/1.1, HTTP/2, HTTP/3 and QUIC | Chapter, lab **tested** (7/7 plus a recorded loss section; local Debian image with nginx 1.26.3 HTTP/3 and curl 8.14.1 HTTP/3), 4 bank entries + 5 in chapter, 24 flashcards, cheat sheet section. Measured: first byte 0.20 / 0.30 / 0.20 s for h1 plain / h2+TLS / h3; one HTTP/2 connection under 2% loss 5.9 to 22.6 s vs 0.8 to 3.1 s for six HTTP/1.1 connections; nginx HTTP/3 slower than HTTP/2 without loss (V-024). Reviewer findings (19) applied: CUBIC cuts to 0.7x, SETTINGS window semantics, HPACK frame vs block length, curl experimental OpenSSL QUIC, gRPC pick_first, GOAWAY two-step, hop-by-hop headers |

## Counts so far

| | Done | Target |
|---|---|---|
| Chapters written | 17 pages (A10 to A15, Part B ×10, F8) | about 165 |
| Interview entries (full format) | 96 | 600+ |
| Troubleshooting scenarios | 6 | 40 |
| Flashcards | 221 | about 1,500 |
| Labs tested | 3 lab folders (networking A10 to A14, life of a request, supply chain static + cluster) | 18 |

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
