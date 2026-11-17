# Lab: networking fundamentals with network namespaces

**Status: tested.** Part A10 (`run-a10.sh`) ran end to end on 2026-11-17 with all 11 checks passing
(Docker Desktop 29.9.3, WSL2 kernel 6.18, `nicolaka/netshoot:v0.9`, iptables 1.8.9 legacy backend).
Parts for A11 to A17 are added with those chapters.
**Time:** 30 minutes to run and read; 1 hour with the break-it exercises. **Teaches:** A10.

## Goal

Build a small network out of Linux network namespaces and watch each mechanism from chapter A10 work
and fail: CIDR arithmetic, ARP, the routing decision and longest-prefix match, IP forwarding,
masquerade (SNAT), port forwarding (DNAT), duplicate addresses and asymmetric routing.

## Prerequisites

Docker. Nothing else: everything runs inside one throwaway privileged container, so your own
machine's network configuration is never touched.

## Topology

```text
  client1 10.0.1.10 ─┐                           ┌─ server 10.0.2.20 (HTTP :8080)
                     ├─ br-lan ── router ────────┤
  client2 10.0.1.11 ─┘  10.0.1.1   10.0.2.1      └─
                                   192.0.2.1 ─── inet 192.0.2.254
                                                  service 198.51.100.7:8080
```

`inet` plays the internet: it only knows `192.0.2.0/24`, so it cannot answer private addresses unless
the router translates them. All addresses come from documentation or private ranges.

## Run it

```bash
bash labs/03-networking-fundamentals/run-a10.sh
```

The script is `a10-routing-nat.sh`; `run-a10.sh` starts the container and runs it. Each section prints
real command output and PASS or FAIL lines. The run ends with `passed: 11  failed: 0`.

## What each section shows (with excerpts from the tested run)

| Section | You should see |
|---|---|
| 1. CIDR arithmetic | `10.0.1.96/27`: 32 addresses, usable `.97` to `.126`, broadcast `.127` |
| 2. ARP | `d6:1b:... > ff:ff:ff:ff:ff:ff ... Request who-has 10.0.1.1 tell 10.0.1.10`, a unicast reply, and the **same request captured by client2**, which was not involved |
| 3. Routing decision | `10.0.1.11 dev eth0` (on-link) vs `10.0.2.20 via 10.0.1.1` (gateway); a blackhole `/8` loses to the connected `/24`; an unused LAN address ends `FAILED` in the neighbour table |
| 4. Forwarding | Server unreachable with `ip_forward=0`, reachable with `1`; traceroute shows one hop; the server sees TTL 63 |
| 5. No NAT | The internet side receives SYNs from `10.0.1.10` (retransmitted after 1 s) and has `Network unreachable` back to it |
| 6. Masquerade | The service logs callers as `192.0.2.1`; conntrack shows original and reply tuples |
| 7. DNAT | The internet reaches the private server through `192.0.2.1:80`; the server logs the real caller |
| 8. Duplicate IP | `arping -D` gets `Unicast reply from 10.0.1.10`; a gratuitous ARP from client2 flips the router's neighbour entry to client2's MAC |
| 9. Asymmetric path | Strict `rp_filter` drops replies that arrive on the "wrong" interface; loose mode passes them; restoring a symmetric path fixes strict mode |

## Break it yourself

The script already breaks sections 4, 5, 8 and 9. To explore further, start an interactive container
and run the script's setup part by hand:

```bash
docker run --rm -it --privileged -v "$PWD/labs/03-networking-fundamentals:/lab:ro" nicolaka/netshoot:v0.9 bash
sed -n '1,/^section "1\./p' /lab/a10-routing-nat.sh | head -n -1 > /tmp/setup.sh && bash /tmp/setup.sh
```

Then try, predicting each result first:

1. Delete client1's default route. What exactly does `curl http://198.51.100.7:8080/` print, and how
   fast?
2. Give client1 the wrong gateway (`10.0.1.99`). Which state does the neighbour entry reach, and what
   error does ping print?
3. Add a more specific route on the router, `10.0.2.0/25 via 192.0.2.254`. Which server addresses
   still work?
4. Remove the masquerade rule while a `curl` loop is running from client1. Do established connections
   keep working? Why (hint: conntrack)?
5. From client1, try `curl http://192.0.2.1/` (the DNAT address). Does hairpin NAT work here? What would
   you add to make it work?

## Teardown

Nothing to do: the container and every namespace in it are removed when the script ends.

## What you should now be able to explain

- Why the destination MAC is the gateway's, and the destination IP never changes.
- How `ip route get` predicts the kernel's decision, and why the longest prefix wins.
- Why the ARP request reached a host that was not involved.
- Why private addresses cannot get replies from the internet without SNAT, and what conntrack stores.
- How DNAT publishes a private server, and how that relates to a Kubernetes ClusterIP.
- Why a duplicate IP causes flapping, and why failover needs gratuitous ARP.
- Why asymmetric return paths break under strict reverse-path filtering.
