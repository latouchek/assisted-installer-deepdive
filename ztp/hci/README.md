# hci-cluster: what Argo CD applies, in the cluster itself

No ACM, no policy: `apps/` are Applications of the Argo CD of `hci-cluster`, in sync waves, on the branch `main`. They use the manifests of `../policies/source-crs`,
the ones of the spokes. Started by `scripts/hci-day2.sh`; what comes next: `scripts/hci-next.sh`. Plan and graph: `docs/18-compact-three-hosts.md`.
Not here, because a script must look or hold a secret: storage and registry (`scripts/day2.sh`), GPU operators (`scripts/hub-gpu.sh` finds the maker),
passwords, keys of the buckets.
