# SNO used as a management hub (config/sno-hub.env): same VM as config/sno.env, smaller, so that a
# spoke cluster (16 vCPU / 48 GiB) can run next to it on a 128 GiB host. ACM, GitOps and TALM fit in
# 48 GiB on a lab hub that manages a few clusters.
vcpu       = 16
memory_mib = 49152
# /var/lib/containers: the hub reached 84% with 130 GiB (ACM/MCE images, operator catalogs, GPU drivers) and
# pods were evicted (DiskPressure). The running hub was grown to 250 GiB online (docs/16-gpu-passthrough.md).
containers_disk_gib = 250
