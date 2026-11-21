# Part E cheat sheet: IaC, CI/CD, GitOps, release engineering

Sections are added as each Part E chapter is written. Written so far: E1.

## E1 Terraform core

**The 60-second version.** Plan refreshes state from the real objects, then diffs configuration against
it; values decided at create time are unknown and spread through references. Apply walks the graph,
10 at a time; replacement destroys first unless `create_before_destroy`. `count` addresses by index,
`for_each` by key. Providers are plugin processes over gRPC, pinned by the lock file's hashes.

| | |
|---|---|
| Drift (measured) | container deleted by hand: `-refresh=false` no changes; plan `has been deleted`; `-refresh-only` reports drift alone (and a spurious provider change); detect with `plan -refresh-only -detailed-exitcode` |
| Unknown (measured) | 41 `(known after apply)` lines: create-time values, unset computed attributes, and what is computed from them |
| Graph (measured) | 6 references, 4 drawn edges; 10 independent 2 s jobs 2.7 to 2.8 s, 20 jobs 4.8 s, `-parallelism=1` or chained 20.8 to 21.0 s; a reverse-written chain ran in order |
| count vs for_each (measured) | remove the middle item: count replaces the next index and destroys the last; for_each destroys one |
| Replacement (measured) | `-/+` destroy first; `+/-` create first, old one deposed, its destroy provisioner skipped |
| Saved plan (measured) | fresh: applied; after another apply: `Saved plan is stale`; not refreshed again; contains secrets |
| Lock file (measured) | 1 `h1:` + 12 to 13 `zh:` per provider; `providers lock -platform=...` adds `h1:` per platform; a wrong hash fails init |
| Plugins (measured) | 3 processes per provider per plan, Unix socket and mTLS, 9 to 36 ms each; protocol 6 (docker) and 5 (local, random) |

```text
terraform plan -detailed-exitcode   plan -refresh-only   plan -out=p && show -json p (after_unknown)   graph   state list
terraform providers lock -platform=linux_amd64 -platform=darwin_arm64 -platform=windows_amd64   TF_LOG=DEBUG terraform plan
```
